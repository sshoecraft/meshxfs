#!/bin/bash
# resv_ahead_recovery_lap.sh -- a node dies (power cut) or is cut off from the lock network
# (partition) while both nodes create files with inode-number reserve-ahead on, so the dead node
# holds reserves it has not used; the survivor must recover it without losing an acknowledged file
# and without handing one inode to two files.
#
# Reserve-ahead (resv_ahead=K, docs/rulings/d0349-batched-reserve-ahead.md) takes durable EX grants
# on up to K free inode numbers ahead of the creates.  Its ruling asks for recovery laps "where
# unused reserves exist at the creator's death" before it may be on by default.  This is that lap.
#
# Per lap:
#   1. the VMs are held (vmhold_take; the pool shuts an unheld VM off 600 s after the last run.sh),
#      and run.sh --pool (or --group <g>) prep_cluster forms a fresh pair with MXFS_EXTRA_MODARGS=resv_ahead=RA
#      (read back on both nodes);
#   2. each node runs two stampio churn writers (bench/cmpbench/node/stampio.py churn: create with
#      O_EXCL, write, fsync, acknowledge; delete; read others' files), one in its own directory and
#      one in a directory both share, every acknowledgement streamed to a ledger here on clyde;
#   3. CUT_AT_S in, the victim's reserve-ahead counters are read (granted - consumed = the unused
#      reserves it holds at most; the lap is VACUOUS with RA > 0 if that is 0), then
#        MODE=powercut   the victim (B) is virsh-destroyed;
#        MODE=partition  B drops every packet to and from A's lock-network address (the LUN stays
#                        reachable); whichever node keeps the filesystem is the survivor;
#   4. the writers run on to CHURN_S; the survivor is the node whose bounded create probe succeeds;
#   5. the survivor creates in the dead node's own directory for POST_S (a third writer, node id 3),
#      allocating where the dead node held reserves;
#   6. the survivor verifies every directory against the ledgers (tests/churn_verify_crash.py: the
#      dead node's un-fsynced unlinks and unacknowledged creates may go either way; every
#      acknowledged file, the dead node's included, must be whole and its own);
#   7. the survivor's kernel log from the lap mark is graded (no shutdown, corruption, oops, hung
#      task); the cut is healed, both nodes unmounted, and tools/chk_mxfs -n on the survivor must
#      exit 0 (8 = a journal slice no mount replayed: the recovery did not finish).
# The victim is left powered off (powercut) or unmounted; the next lap's prep power-cycles it.
#
#   PASS      exposure shown, exactly one survivor, the survivor's writers exited 0, every verify
#             counted nothing bad, no fault line, chk_mxfs clean
#   FAIL      otherwise, naming what failed
#   VACUOUS   RA > 0 and the victim held no unused reserve at the cut
#   ABORT     the VMs could not be held, the pair could not be formed, or a knob did not read back
#
# Bound (derived, per lap): hold 15 + prep_cluster 37-84 s measured (+90 a power cycle) + knob reads
# 2 x 20 + CHURN_S 90 + writer drain 120 + probes 2 x 60 + POST_S 20 + 60 + verify 3 x 60 + kernel
# log 30 + unmounts 2 x 30 + chk 120 = ~1025 s worst case; a healthy lap is ~6 min.
#
# EXTRA_MODARGS="name=value ..." are loaded with the module after resv_ahead (a fix's same-build
# control, e.g. unl_bucket_resolve=0).
#
# Usage: [MODE=powercut|partition] [RA=32] [EXTRA_MODARGS="..."] [GROUP=pool] [CONFIG=2/net/mesh/direct] [CUT_AT_S=20]
#        [CHURN_S=90] [POST_S=20] tests/resv_ahead_recovery_lap.sh <label> [laps]
# Exit: 0 every lap PASS, 1 any FAIL or VACUOUS, 2 ABORT.
set -u
LABEL=${1:?label}; LAPS=${2:-1}
MODE=${MODE:-powercut}; RA=${RA:-32}
GROUP=${GROUP:-pool}; CONFIG=${CONFIG:-2/net/mesh/direct}
CUT_AT_S=${CUT_AT_S:-20}; CHURN_S=${CHURN_S:-90}; POST_S=${POST_S:-20}
case "$MODE" in powercut|partition) ;; *) echo "MODE is powercut or partition"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
SSH=tools/mxfs_sshpass.sh
. tools/mxfs_lab.sh
. tests/lib/rig.sh
. tests/lib/runlock.sh
# GROUP=pool (the default): the two nodes a lap queue took from the VM pool for its life
# ('#@pool 2', tests/lap_queue.sh), handed over in MXFS_POOL_NODES (A first); run.sh runs --pool
# on them.  A named rig group is the old form, kept so an old queue line still parses.
if [ "$GROUP" = pool ]; then
    [ -n "${MXFS_POOL_NODES:-}" ] || { echo "ABORT: no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
    IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
    [ -z "${extra:-}" ] || { echo "ABORT: the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
    RUNSEL=(--pool)
else
    read -r A B <<<"$(lab_group "$GROUP" | tr ',' ' ')"
    RUNSEL=(--group "$GROUP")
fi
[ -n "${A:-}" ] && [ -n "${B:-}" ] || { echo "ABORT: group $GROUP is not two nodes"; exit 2; }
export MXFS_NODE_LIST="$A,$B"
AIP=$(lab_addr "$A")
MNT=/mnt/shared
NR=/src/$(basename "$REPO")
ST="python3 $NR/integrity/node/stampio.py"
VF="python3 $NR/tests/churn_verify_crash.py"
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_resvahead_recovery_$LABEL
mkdir -p "$OUT"
SUM=$OUT/summary.txt
say() { echo "[$(date -u +%T)] $*" | tee -a "$SUM"; }
say "resv_ahead_recovery $LABEL: MODE=$MODE RA=$RA extra='${EXTRA_MODARGS:-}' $CONFIG group $GROUP (A=$A B=$B), $LAPS lap(s), cut at +${CUT_AT_S}s, churn ${CHURN_S}s, post ${POST_S}s"
vmhold_take "resv_ahead_recovery_lap $LABEL" "$A" "$B" || { say "ABORT: cannot hold $A $B in the VM pool"; exit 2; }
npass=0; nfail=0; nvac=0
for ((lap = 1; lap <= LAPS; lap++)); do
    L=$OUT/lap$lap; mkdir -p "$L"
    t0=$SECONDS
    MXFS_FORCE_PREP=1 MXFS_EXTRA_MODARGS="resv_ahead=$RA${EXTRA_MODARGS:+ $EXTRA_MODARGS}" ./run.sh "$CONFIG" "${RUNSEL[@]}" prep_cluster < /dev/null > "$L/prep.log" 2>&1 \
        || { say "lap $lap: ABORT prep_cluster failed: $(tail -2 "$L/prep.log" | tr '\n' ' ' | cut -c1-240)"; exit 2; }
    MARK="RAREC-$LABEL-$lap-$$"; RUN="rarec-$LABEL-$lap-$$"
    KL=/root/rarec.$LABEL.$$.kmsg
    for n in "$A" "$B"; do
        rs 20 "$n" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & echo started" > /dev/null
    done
    sleep 1
    for n in "$A" "$B"; do
        v=$(rs 20 "$n" "echo '$MARK' > /dev/kmsg; echo m=\$(grep -c ' mxfs ' /proc/mounts) ra=\$(cat $P/resv_ahead); cat /sys/module/mxfs/srcversion")
        echo "$v" > "$L/${n}_start.txt"
        grep -q "^m=1 ra=$RA\$" <<<"$v" || { say "lap $lap: ABORT $n after prep: $(echo "$v" | tr '\n' ' ')"; exit 2; }
    done
    say "lap $lap: prep $((SECONDS - t0))s module $(sed -n 2p "$L/${A}_start.txt")"
    rs 20 "$A" "mkdir -p $MNT/ra/n1 $MNT/ra/n2 $MNT/ra/shared && echo ok" > /dev/null
    rs 20 "$B" "ls -d $MNT/ra/n2 $MNT/ra/shared" > /dev/null
    # two writers a node: own directory (node id 1|2) and the shared one (same id, other ledger)
    pids=()
    for spec in "$A:1:n1" "$A:1:shared" "$B:2:n2" "$B:2:shared"; do
        IFS=: read -r n id d <<<"$spec"
        ( timeout $((CHURN_S + 120)) "$SSH" "$n" "$ST churn --dir $MNT/ra/$d --node $id --run $RUN --seconds $CHURN_S; echo CHURN_RC=\$?" \
            < /dev/null 2>/dev/null > "$L/ledger.$d.$id" ) &
        pids+=($!)
    done
    sleep "$CUT_AT_S"
    expo=$(rs 20 "$B" "echo granted=\$(cat $P/resv_ahead_granted) consumed=\$(cat $P/resv_ahead_consumed) queued=\$(cat $P/resv_ahead_queued) denied=\$(cat $P/resv_ahead_denied)")
    gr=$(grep -o 'granted=[0-9]*' <<<"$expo" | cut -d= -f2); co=$(grep -o 'consumed=[0-9]*' <<<"$expo" | cut -d= -f2)
    unused=$(( ${gr:-0} - ${co:-0} ))
    say "lap $lap: victim $B at the cut: $expo unused<=$unused"
    tcut=$(date +%s)
    if [ "$MODE" = powercut ]; then
        virsh -c qemu:///system destroy "$B" > "$L/virsh_destroy.txt" 2>&1 || { say "lap $lap: ABORT virsh destroy $B failed: $(cat "$L/virsh_destroy.txt")"; exit 2; }
    else
        rs 20 "$B" "iptables -I INPUT -s $AIP -j DROP && iptables -I OUTPUT -d $AIP -j DROP && echo CUT_OK" | grep -q CUT_OK \
            || { say "lap $lap: ABORT the cut was not applied"; exit 2; }
    fi
    wait "${pids[@]}"
    # the survivor: the node whose create probe succeeds (a powered-off node cannot)
    alive=()
    for n in "$A" "$B"; do
        [ "$MODE" = powercut ] && [ "$n" = "$B" ] && continue
        p0=$(date +%s)
        pout=$(rs 60 "$n" "touch $MNT/ra/.probe.$n && sync -f $MNT/ra && echo PROBE_OK")
        echo "PROBE $n waited=$(( $(date +%s) - p0 ))s since_cut=$(( $(date +%s) - tcut ))s $(grep -o PROBE_OK <<<"$pout" || echo "${pout:-no-answer}" | tail -1 | cut -c1-120)" >> "$L/probe.txt"
        grep -q PROBE_OK <<<"$pout" && alive+=("$n")
    done
    fail=""
    [ "${#alive[@]}" = 1 ] || fail="$fail survivors=${#alive[@]} (${alive[*]:-none});"
    S=${alive[0]:-$A}
    if [ "$S" = "$A" ]; then D=$B; did=2; else D=$A; did=1; fi
    sid=$(( 3 - did ))
    for d in n$sid shared; do
        lf=$L/ledger.$d.$sid
        grep -q '^CHURN_RC=0$' "$lf" || fail="$fail survivor $S writer in $d: $(grep -a -E '^CHURN_RC|Error|error' "$lf" | tail -2 | tr '\n' ' ' | cut -c1-200);"
    done
    say "lap $lap: survivor $S, dead $D; ledgers: $(for f in "$L"/ledger.*; do echo -n "$(basename "$f")=$(grep -c '^ACK' "$f")ack/$(grep -c '^DEL' "$f")del "; done)"
    if [ -n "${alive[0]:-}" ]; then
        timeout $((POST_S + 60)) "$SSH" "$S" "$ST churn --dir $MNT/ra/n$did --node 3 --run $RUN --seconds $POST_S; echo CHURN_RC=\$?" \
            < /dev/null 2>/dev/null > "$L/ledger.n$did.3"
        grep -q '^CHURN_RC=0$' "$L/ledger.n$did.3" || fail="$fail survivor's writer in the dead node's directory: $(tail -2 "$L/ledger.n$did.3" | tr '\n' ' ' | cut -c1-200);"
        # the ledgers are on clyde and the verifier reads the mount on the survivor: copy them there
        for f in "$L"/ledger.*; do timeout 20 "$SSH" "$S" "cat > /root/rarec.$(basename "$f")" < "$f" 2>/dev/null; done
        rs 30 "$S" "sync; echo 3 > /proc/sys/vm/drop_caches; echo dropped" > /dev/null
        for spec in "n1:/root/rarec.ledger.n1.1" "n2:/root/rarec.ledger.n2.2" "shared:/root/rarec.ledger.shared.1 /root/rarec.ledger.shared.2"; do
            d=${spec%%:*}; lg=${spec#*:}
            [ "$d" = "n$did" ] && lg="$lg /root/rarec.ledger.n$did.3"
            v=$(rs 60 "$S" "$VF --run $RUN --dir $MNT/ra/$d --crashed-node $did $lg; echo VRC=\$?")
            echo "$v" > "$L/verify.$d.txt"
            say "lap $lap: verify $d: $(grep -a '^INTEG_CHURN_CRASH' <<<"$v") $(grep -a '^VRC' <<<"$v")"
            grep -q '^VRC=0$' <<<"$v" || fail="$fail verify $d: $(grep -a -E '^INTEG|^PROBLEM|^VRC' <<<"$v" | head -3 | tr '\n' ' ' | cut -c1-240);"
        done
        rs 20 "$S" "rm -f /root/rarec.ledger.*" > /dev/null
    fi
    # the survivor's kernel log from the mark (the cut-off node's too; a powered-off one has none)
    for n in "$A" "$B"; do
        [ "$MODE" = powercut ] && [ "$n" = "$B" ] && continue
        rs 20 "$n" "echo '$MARK-END' > /dev/kmsg" > /dev/null
        sleep 1
        rs 30 "$n" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid" > "$L/${n}_kmsg.txt"
    done
    say "lap $lap: survivor probes: $(for p in P-UNLPRE-BUCKET-UNKNOWN P84-UNL-BUCKET-UNSET P103-RELOAD-REUSE-ADOPT P71-INSTR P-UNLPRE-NOTFOUND P-UNLPRE-PREVMISMATCH P-ADOPT-OVER-POISON P-OPEN-ESTALE P-REVOKE-REINCARNATED; do echo -n "$p=$(grep -a -c "$p" "$L/${S}_kmsg.txt") "; done)"
    grep -aq "$MARK-END" "$L/${S}_kmsg.txt" || fail="$fail the survivor's kernel log read holds $(wc -l < "$L/${S}_kmsg.txt") line(s) and not both marks;"
    fault=$(grep -ah 'BUG:\|Oops\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption\|corruption' "$L/${S}_kmsg.txt" | head -3)
    [ -z "$fault" ] || fail="$fail survivor fault line: $(echo "$fault" | tr '\n' ' ' | cut -c1-240);"
    [ "$MODE" = partition ] && rs 20 "$B" "iptables -D INPUT -s $AIP -j DROP; iptables -D OUTPUT -d $AIP -j DROP; echo healed" > /dev/null
    dev=$(rs 20 "$S" "awk '\$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
    [ "$MODE" = partition ] && rs 30 "$D" "timeout 25 umount $MNT; echo urc=\$?" > "$L/umount_$D.txt"
    rs 30 "$S" "timeout 25 umount $MNT; echo urc=\$?" > "$L/umount_$S.txt"
    grep -q '^urc=0$' "$L/umount_$S.txt" || fail="$fail survivor umount: $(cat "$L/umount_$S.txt" | tr '\n' ' ');"
    if [ -n "$dev" ]; then
        rs 130 "$S" "timeout 120 $NR/tools/chk_mxfs -n $dev; echo CHKRC=\$?" > "$L/chk.txt"
        crc=$(grep -o '^CHKRC=[0-9]*' "$L/chk.txt" | cut -d= -f2)
        say "lap $lap: chk_mxfs -n $dev on $S rc=${crc:-none}"
        [ "${crc:-x}" = 0 ] || fail="$fail chk_mxfs rc=${crc:-none} ($(grep -a -i -E 'error|slice|corrupt' "$L/chk.txt" | head -2 | tr '\n' ' ' | cut -c1-200));"
    else
        fail="$fail no mxfs mount on the survivor to check;"
    fi
    if [ -n "$fail" ]; then
        nfail=$((nfail + 1)); say "lap $lap: FAIL:$fail evidence=$L"
    elif [ "$RA" -gt 0 ] && [ "$unused" -le 0 ]; then
        nvac=$((nvac + 1)); say "lap $lap: VACUOUS -- the victim held no unused reserve at the cut ($expo)"
    else
        npass=$((npass + 1)); say "lap $lap: PASS survivor=$S unused<=$unused"
    fi
done
say "RESULT resv_ahead_recovery $LABEL MODE=$MODE RA=$RA: pass=$npass fail=$nfail vacuous=$nvac of $LAPS evidence=$OUT"
[ "$nfail" = 0 ] && [ "$nvac" = 0 ] && exit 0
exit 1
