#!/bin/bash
# open_unlink_race_lap.sh -- open() racing a peer's unlink must answer ENOENT, never ESTALE
# (D-OPEN-OF-A-FILE-A-PEER-DELETED-RETURNS-ESTALE-NOT-ENOENT).
#
# On a freshly formed pair, B creates and unlinks files in one directory as fast as it can
# (tests/open_unlink_race.py churn) while A lists it and opens every name it saw
# (tests/open_unlink_race.py open), for SECS seconds.  Each node's /dev/kmsg is followed from a
# start mark to an end mark, and the open-path probes that answer ESTALE are counted:
#   P95-OPEN-STALE-INCARNATION     open's acquire adopted a peer-freed image (mode 0)
#   P95-OPEN-POISONED-INCARNATION  open's acquire found a dead incarnation
#   P-DREVAL-STALEFLAG             d_revalidate dropped a flagged dentry on the re-walk
#   P34H                           an incarnation poison
#   P-OPEN-ESTALE                  an open returned ESTALE (name, site)          [0.90.135]
#   P-DREVAL-REVAL                 a LOOKUP_REVAL re-walk's revalidation verdict  [0.90.135]
# Some of them are ratelimited, so a count is a floor, not a total.
#
# MODE=churn runs instead what found the defect: the integrity suite's churn writer
# (integrity/node/stampio.py churn) on both nodes in the one directory -- creates, deletes and
# O_DIRECT reads of the other node's files, so inode numbers are reused under cached shells -- and
# grades every class of its live reads stampio counts as bad (INTEG_CHURN_LIVE missing, torn,
# stale, foreign, future, gone, error, stall: a foreign block is another file's data, as
# D-CMPBENCH-CAW-LIVE-READ-RETURNS-ANOTHER-FILES-BLOCKS-AFTER-PEER-UNLINK measured; the PROBLEM
# lines name the errno, the inode and a CLOCK_MONOTONIC time to match against the kernel log).
# PROCS=k runs k writers on each node (node ids 1..k on A, k+1..2k on B), all in the one directory.
# Then both nodes unmount and tools/chk_mxfs -n runs cold on A: no crash happened, so any error it
# finds (an orphan on no unlinked bucket, D-CHURN-DEFERRED-FREE-ZOMBIE-LEFT-ON-NO-UNLINKED-BUCKET-
# ORPHAN-LEAK) is the churn's own.
#
#   PASS      estale=0, other=0, foreign=0, badcontent=0 (every file names itself in its data, so
#             an open that reached another file than its name reads that file's name), and the
#             race was met (enoent > 0); MODE=churn: every bad count 0 in every writer, every
#             writer exited 0, and the cold chk_mxfs -n exited 0
#   FAIL      any ESTALE or other errno on A, any open of A that read another file's data or data
#             naming no file, or a churn error on B, or a fault line
#   VACUOUS   no open lost the race (enoent=0)
#   ABORT     the VMs could not be held, the pair could not be formed, a knob or a dynamic-debug
#             format did not read back
#
# DYNDBG="fmt1;fmt2" turns those probe formats on (dynamic debug, +p) on both nodes before the run;
# each must match at least one site in the loaded module.
# NETEM_MS=<ms> delays every packet each node sends on its route to the iSCSI portal by that much
# for the workload (tc netem inside the guest; nothing on clyde's target is touched), so every
# I/O, CAW and flush takes longer, as on a slower LUN: the comparison bench's v-sata LUN (one
# SATA SSD) produced the foreign reads, the rig's faster LUN did not.  A job inside each guest
# removes the delay SECS + 60 s later even if nothing here reaches the guest again.
#
# Bound: hold 15 + prep_cluster 37-84 s measured + knobs 2 x 20 + SECS (60) + drain 60 + kernel
# logs 2 x 30 = ~320 s; MODE=churn adds the unmounts 2 x 30 and the cold check 130 = ~510 s.
#
# Usage: [MODE=race|churn] [GROUP=g2e, or two pool nodes from a lap queue] [CONFIG=2/net/mesh/direct4k] [SECS=60] [BATCH=16] [PROCS=1]
#        [KNOBS="..."] [DYNDBG="..."] tests/open_unlink_race_lap.sh <label>
# Exit: 0 PASS, 1 FAIL or VACUOUS, 2 ABORT.  Leaves the pair mounted.
set -u
LABEL=${1:?label}
GROUP=${GROUP:-g2e}; CONFIG=${CONFIG:-2/net/mesh/direct4k}
SECS=${SECS:-60}; BATCH=${BATCH:-16}; MODE=${MODE:-race}; PROCS=${PROCS:-1}
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
SSH=tools/mxfs_sshpass.sh
. tools/mxfs_lab.sh
. tests/lib/rig.sh
. tests/lib/runlock.sh
# A lap queue that took its VMs from the pool ('#@pool 2') names them in MXFS_POOL_NODES: the pair is those two, and
# GROUP is not read.
if [ -n "${MXFS_POOL_NODES:-}" ]; then
    IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
    GROUP=pool RUN_ON=(--pool)
    [ -z "${extra:-}" ] || { echo "LAP open_unlink_race ABORT: more than two pool nodes ($MXFS_POOL_NODES)"; exit 2; }
else
    read -r A B <<<"$(lab_group "$GROUP" | tr ',' ' ')"
    RUN_ON=(--group "$GROUP")
fi
[ -n "${A:-}" ] && [ -n "${B:-}" ] || { echo "LAP open_unlink_race ABORT: group $GROUP is not two nodes"; exit 2; }
export MXFS_NODE_LIST="$A,$B"
MNT=/mnt/shared
NR=/src/$(basename "$REPO")
PY="python3 $NR/tests/open_unlink_race.py"
ST="python3 $NR/integrity/node/stampio.py"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_openunlink_$LABEL
mkdir -p "$OUT"
echo "LAP open_unlink_race start $(date -u +%FT%TZ) label=$LABEL at=$CONFIG group=$GROUP A=$A B=$B secs=$SECS batch=$BATCH knobs='${KNOBS:-}' out=$OUT"
vmhold_take "open_unlink_race_lap $LABEL" "$A" "$B" || { echo "LAP open_unlink_race ABORT: cannot hold $A $B"; exit 2; }
t0=$SECONDS
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" "${RUN_ON[@]}" prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 \
    || { echo "LAP open_unlink_race ABORT: prep_cluster failed: $(tail -2 "$OUT/prep.log" | tr '\n' ' ' | cut -c1-240)"; exit 2; }
echo "  prep_cluster rc=0 in $((SECONDS - t0)) s"
MARK="OPENUNLINK-$LABEL-$$"
KL=/root/openunlink.$LABEL.$$.kmsg
for n in "$A" "$B"; do
    rs 20 "$n" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & echo started" > /dev/null
done
sleep 1
for n in "$A" "$B"; do
    v=$(rs 20 "$n" "echo '$MARK' > /dev/kmsg; echo m=\$(grep -c ' mxfs ' /proc/mounts)")
    [ "$v" = "m=1" ] || { echo "LAP open_unlink_race ABORT: $n is not mounted after the prep ($v)"; exit 2; }
    for kv in ${KNOBS:-}; do
        k=${kv%%=*}; val=${kv#*=}
        got=$(rs 20 "$n" "echo '$val' > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k")
        [ "$got" = "$val" ] || { echo "LAP open_unlink_race ABORT: $n did not take $k=$val (reads '$got')"; exit 2; }
    done
    if [ -n "${DYNDBG:-}" ]; then
        IFS=';' read -r -a fmts <<<"$DYNDBG"
        for f in "${fmts[@]}"; do
            [ -n "$f" ] || continue
            got=$(rs 20 "$n" "echo 'module mxfs format \"$f\" +p' > /proc/dynamic_debug/control && grep -F -- '$f' /proc/dynamic_debug/control | grep -c ' =p '")
            [ "${got:-0}" -ge 1 ] 2>/dev/null || { echo "LAP open_unlink_race ABORT: $n has no enabled dynamic-debug site for '$f' (reads '$got')"; exit 2; }
        done
    fi
    rs 20 "$n" "cat /sys/module/mxfs/srcversion" > "$OUT/${n}_srcversion.txt"
done
echo "  module $(cat "$OUT/${A}_srcversion.txt")"
rs 20 "$A" "mkdir -p $MNT/race && echo ok" > /dev/null
rs 20 "$B" "ls -d $MNT/race" > /dev/null
if [ -n "${NETEM_MS:-}" ]; then
    for n in "$A" "$B"; do
        # the portal of the node's iSCSI session, and the device its route leaves by
        nd=$(rs 20 "$n" "p=\$(iscsiadm -m session 2>/dev/null | awk '{print \$3}' | cut -d: -f1 | cut -d, -f1 | head -1); [ -n \"\$p\" ] && ip -o route get \$p | grep -o 'dev [^ ]*' | awk '{print \$2}' | head -1")
        [ -n "$nd" ] || { echo "LAP open_unlink_race ABORT: no iSCSI portal route on $n"; exit 2; }
        rs 20 "$n" "tc qdisc del dev $nd root 2>/dev/null; nohup sh -c 'tc qdisc add dev $nd root netem delay ${NETEM_MS}ms limit 100000 && echo NETEM_ON; sleep $((SECS + 60)); tc qdisc del dev $nd root 2>/dev/null; echo NETEM_OFF' > /root/openunlink_netem.log 2>&1 < /dev/null & sleep 1; tc qdisc show dev $nd" > "$OUT/${n}_netem_on.txt"
        grep -q "netem.*delay ${NETEM_MS}" "$OUT/${n}_netem_on.txt" || { echo "LAP open_unlink_race ABORT: $n did not take netem delay ${NETEM_MS}ms on $nd ($(tr '\n' ' ' < "$OUT/${n}_netem_on.txt"))"; exit 2; }
        echo "  $n: netem delay ${NETEM_MS}ms on $nd (portal route)"
        eval "NETEM_DEV_$n=$nd"
    done
fi
if [ "$MODE" = churn ]; then
    CHURNS=""
    for p in $(seq 1 "$PROCS"); do
        for spec in "$A:$p" "$B:$((PROCS + p))"; do
            n=${spec%%:*}; id=${spec#*:}
            CHURNS="$CHURNS $OUT/churn.$n.$id.txt"
            # stderr kept per writer: a writer that dies prints no tally, only a traceback
            ( timeout $((SECS + 60)) "$SSH" "$n" "$ST churn --dir $MNT/race --node $id --run ou-$LABEL-$$ --seconds $SECS; echo RC=\$?" < /dev/null 2>"$OUT/churn.$n.$id.err" > "$OUT/churn.$n.$id.txt" ) &
        done
    done
    wait
    # shellcheck disable=SC2086
    grep -a -E '^INTEG_CHURN_LIVE|^PROBLEM|^CHURN_DONE|^RC=' $CHURNS | head -40 | sed 's/^/  /'
else
    ( timeout $((SECS + 60)) "$SSH" "$B" "$PY churn $MNT/race $SECS $BATCH; echo RC=\$?" < /dev/null 2>/dev/null > "$OUT/churn.$B.txt" ) & pb=$!
    ( timeout $((SECS + 60)) "$SSH" "$A" "$PY open $MNT/race $SECS; echo RC=\$?" < /dev/null 2>/dev/null > "$OUT/open.$A.txt" ) & pa=$!
    wait "$pa" "$pb"
    grep -a -h -E '^RACE_|^RC=' "$OUT/churn.$B.txt" "$OUT/open.$A.txt" | sed 's/^/  /'
    grep -a -h -E '^FOREIGN|^BADCONTENT' "$OUT/open.$A.txt" | head -6 | sed 's/^/  /'
fi
if [ -n "${NETEM_MS:-}" ]; then
    for n in "$A" "$B"; do
        eval "nd=\${NETEM_DEV_$n}"
        rs 20 "$n" "tc qdisc del dev $nd root 2>/dev/null; tc qdisc show dev $nd | grep -c netem" > "$OUT/${n}_netem_off.txt"
        echo "  $n: netem removed from $nd (netem qdiscs left: $(tr -d '\n' < "$OUT/${n}_netem_off.txt"))"
    done
fi
unread=""
for n in "$A" "$B"; do
    rs 20 "$n" "echo '$MARK-END' > /dev/kmsg" > /dev/null
    sleep 1
    rs 30 "$n" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid" > "$OUT/${n}_kmsg.txt"
    grep -aq "$MARK-END" "$OUT/${n}_kmsg.txt" || unread="$unread $n;"
    echo "  $n probes: $(for p in P95-OPEN-STALE-INCARNATION P95-OPEN-POISONED-INCARNATION P-DREVAL-STALEFLAG P34H P-OPEN-ESTALE P-DREVAL-REVAL P-ADOPT-OVER-POISON P-STALE-DIR-OP 'DLM reload BAIL' P173-RELOAD-SELFREAD P5D-STALE-SERVED P-RELOAD-XINCARN-POISON P977-RELOAD-EXPOSED P-DIR-OWED-UNLANDED P-DIR-OWED-SELFHELD-ARM P-DIR-OWED-SLOW P212-RDRETRY-SKIP XFS_DABUF_MAP_HOLE_OK 'P-LKUP-REBIND ' P-LKUP-REBIND-CHANGED P-LKUP-REBIND-AGREED P-LKUP-REBIND-EXHAUSTED; do echo -n "${p// /_}=$(grep -a -c "$p" "$OUT/${n}_kmsg.txt") "; done)"
    rs 20 "$n" "cat /sys/module/mxfs/parameters/stale_dir_op_n 2>/dev/null || echo none" > "$OUT/${n}_stale_dir_op_n.txt"
    echo "  $n stale_dir_op_n=$(cat "$OUT/${n}_stale_dir_op_n.txt")"
    # the owed-reload gate's and the lookup rebind check's own counters (absent on a module
    # without them)
    rs 20 "$n" "cd /sys/module/mxfs/parameters 2>/dev/null && for k in dir_owed_reload_gate dir_owed_n dir_owed_landed_n dir_owed_refused_n dir_owed_unlanded_n dir_owed_selfheld_gate_n dir_owed_selfheld_excl_n dir_owed_selfheld_shared_n dbg_dir_reload_bail_n lookup_rebind_verify lookup_rebind_agree lookup_rebind_n lookup_rebind_changed_n lookup_rebind_agreed_n lookup_rebind_exhausted_n dbg_lookup_bind_delay_n dir_lookup_one_lock dir_lookup_one_lock_n dir_lookup_epoch_moved_n acq_recall_check acq_recall_spent_n acq_recall_shared_n caw_turns; do [ -r \$k ] && echo -n \"\$k=\$(cat \$k) \"; done; echo" > "$OUT/${n}_owed.txt"
    echo "  $n $(cat "$OUT/${n}_owed.txt")"
done
fail=""
if [ "$MODE" = churn ]; then
    en=1
    for f in $CHURNS; do
        w=$(basename "$f" .txt)
        tl=$(grep -a '^INTEG_CHURN_LIVE ' "$f" | tail -1)
        [ -n "$tl" ] || { fail="$fail $w printed no tally ($(tail -1 "$f" | cut -c1-120); stderr: $(grep -a -v '^Warning: Permanently\|^Unauthorized\|^If you are not\|^$' "${f%.txt}.err" 2>/dev/null | tail -1 | cut -c1-160));"; continue; }
        for k in missing torn stale foreign future gone error stall; do
            v=$(echo "$tl" | grep -o " $k=[0-9]*" | cut -d= -f2)
            [ "${v:-x}" = 0 ] || fail="$fail $w $k=${v:-unreadable};"
        done
        grep -q '^RC=0$' "$f" || fail="$fail $w writer $(grep -a '^RC=' "$f");"
    done
    dev=$(rs 20 "$A" "awk '\$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
    rs 30 "$B" "timeout 25 umount $MNT; echo urc=\$?" > "$OUT/umount_$B.txt"
    rs 30 "$A" "timeout 25 umount $MNT; echo urc=\$?" > "$OUT/umount_$A.txt"
    if [ -n "$dev" ] && grep -q '^urc=0$' "$OUT/umount_$A.txt" && grep -q '^urc=0$' "$OUT/umount_$B.txt"; then
        rs 130 "$A" "timeout 120 $NR/tools/chk_mxfs -n $dev; echo CHKRC=\$?" > "$OUT/chk.txt"
        crc=$(grep -o '^CHKRC=[0-9]*' "$OUT/chk.txt" | cut -d= -f2)
        echo "  chk_mxfs -n $dev on $A rc=${crc:-none} $(grep -a 'ERROR' "$OUT/chk.txt" | head -2 | tr '\n' ' ' | cut -c1-200)"
        [ "${crc:-x}" = 0 ] || fail="$fail cold chk_mxfs rc=${crc:-none} ($(grep -a 'ERROR' "$OUT/chk.txt" | head -2 | tr '\n' ' ' | cut -c1-200));"
    else
        fail="$fail the cold check could not run (dev='$dev' $(cat "$OUT/umount_$A.txt" "$OUT/umount_$B.txt" | tr '\n' ' '));"
    fi
else
    tl=$(grep -a '^RACE_OPEN ' "$OUT/open.$A.txt" | tail -1)
    st=$(echo "$tl" | grep -o ' estale=[0-9]*' | cut -d= -f2)
    ot=$(echo "$tl" | grep -o ' other=[0-9]*' | cut -d= -f2)
    en=$(echo "$tl" | grep -o ' enoent=[0-9]*' | cut -d= -f2)
    fo=$(echo "$tl" | grep -o ' foreign=[0-9]*' | cut -d= -f2)
    bc=$(echo "$tl" | grep -o ' badcontent=[0-9]*' | cut -d= -f2)
    ce=$(grep -a '^RACE_CHURN ' "$OUT/churn.$B.txt" | tail -1 | grep -o ' errors=[0-9]*' | cut -d= -f2)
    [ -n "$st" ] && [ -n "$fo" ] && [ -n "$ce" ] || fail="$fail a tally line is missing (open: '$(tail -1 "$OUT/open.$A.txt")', churn: '$(tail -1 "$OUT/churn.$B.txt")');"
    [ "${st:-0}" = 0 ] || fail="$fail estale=$st;"
    [ "${ot:-0}" = 0 ] || fail="$fail other=$ot;"
    [ "${fo:-0}" = 0 ] || fail="$fail foreign=$fo;"
    [ "${bc:-0}" = 0 ] || fail="$fail badcontent=$bc;"
    [ "${ce:-0}" = 0 ] || fail="$fail churn errors=$ce;"
fi
fault=$(grep -ah 'BUG:\|Oops\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption' "$OUT/${A}_kmsg.txt" "$OUT/${B}_kmsg.txt" | head -3)
[ -z "$fault" ] || fail="$fail fault line: $(echo "$fault" | tr '\n' ' ' | cut -c1-200);"
[ -z "$unread" ] || fail="$fail kernel log without both marks:$unread"
if [ -n "$fail" ]; then echo "LAP open_unlink_race FAIL:$fail evidence=$OUT"; exit 1; fi
if [ "${en:-0}" = 0 ]; then echo "LAP open_unlink_race VACUOUS: no open lost the race (enoent=0) evidence=$OUT"; exit 1; fi
echo "LAP open_unlink_race PASS enoent=$en evidence=$OUT"
exit 0
