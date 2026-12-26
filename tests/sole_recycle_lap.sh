#!/bin/bash
# tests/sole_recycle_lap.sh <configuration>
#
# The reach lap of D-SOLE-SURVIVOR-RECYCLES-A-POISONED-SHELL-WITHOUT-THE-PLATTER-REREAD.  A reload that finds
# another incarnation on the platter under an inode this node caches poisons the cached shell
# (MXFS_IF_INCARN_STALE); a later lookup that recycles the shell from reclaim must re-read the platter, and
# recycle_poisoned_reread makes it do so.  The record: on a mount that is single-node again after its peer
# departed, the recycle skipped that re-read, handed the dead incarnation out and cleared the poison.  The
# switch's single-node arm re-reads there too.  This lap reaches that recycle: shells poisoned while the peer
# was a member, still in reclaim when the survivor, alone, looks their names up.
#
# WHY NOT tests/noino_reclaim_lap.sh VERIFY_SOLE.  Its four lapq_ssv1 laps were all exposed=0: no recycle of a
# poisoned shell on the survivor after the departure.  Two things free every such shell first.  (1) Its
# survivor drops its caches before the stat pass.  (2) Background reclaim runs every xfssyncd_centisecs / 6
# (5 s by default, xfs/xfs_icache.c xfs_reclaim_work_queue), and the soak's end, the counters, the departure
# and the single-node wait take longer than that.  A shell is poisoned only while the peer is a member (the
# reload's poison is gated on multi-node), and the soak's lookups recycle it within moments while the soak
# runs, so the shells that can reach the single-node path are the ones poisoned in the soak's last seconds.
#
# The lap: a fresh prep of the pool's two nodes at <configuration>, a kernel-log follower and a mark on both,
# evict_noino_honor=1 (so the eviction record's class-2 shutdown stays out) and the recycle counters zeroed on
# both, then integ-soak's workload (integrity/node/stampio.py soak) on both nodes for SECS seconds.  SOLE_HOLD_S
# seconds before the soak ends, the survivor (B) sets the module's test-only dbg_reclaim_defer_s to 7200, which
# defers its background inode reclaim past the lap (the module registers no fs.mxfs sysctls, so
# xfssyncd_centisecs cannot be set); the two-node phase runs at the default before that.  At the soak's end, at once: the survivor writes a mark, reads its recycle_poisoned_* counters
# and sets recycle_poisoned_reread to SOLE_REREAD; A unmounts cleanly; the survivor waits (a readdir once a
# second, at most 60) for P-SOLE-SURVIVOR after the mark; then, alone and with no cache dropped, it stats every
# name under the soak's directory (ls -lR), reads its counters again, runs verify-soak, drops its caches and
# runs verify-soak again (what is on the platter), and sets dbg_reclaim_defer_s back to 0.  Then both kernel
# logs from the mark, the survivor's unmount and a cold chk_mxfs -n.
#
# The module's arguments come from MXFS_EXTRA_MODARGS through the prep (run.sh), as for every lap: the two-node
# phase runs whatever recycle_poisoned_reread they give; SOLE_REREAD sets only the survivor's single-node phase.
#
# Prints NCL_ lines (the measures) and one verdict:
#   exposed = the survivor went single-node (P-SOLE-SURVIVOR after the mark) and its recycle counters moved over
#     the stat pass and the first verify (kept + adopted + refused + current > 0).
#   SOLE_REREAD=1 (the fix):
#     RESULT: PASS      exposed; kept moved 0 and no P-RECYCLE-POISONED outcome=kept line after the mark; no
#                       P55C-FREE-FOREIGN, P-DIALLOC-DISKLIVE or P3-SKIP-DBLFREE after the mark; no shutdown, BUG,
#                       Oops or hung-task line on either node; the soak tallies and both of the survivor's
#                       verify-soaks clean (stale within the counter's duplicates and the unrenamed temps,
#                       missing within its gaps, as tests/noino_reclaim_lap.sh grades them); the cold chk rc 0
#     RESULT: FAIL      exposed and any of those not met (the reasons follow)
#   SOLE_REREAD=0 (the control):
#     RESULT: SUPPORTED exposed and kept moved > 0: a poisoned shell handed out as the dead incarnation on a
#                       single-node mount, the record's claim
#     RESULT: FALSIFIED exposed and kept moved 0: the single-node recycle did not hand the dead copy out
#   RESULT: VACUOUS     not exposed (single and the counts are printed)
#   RESULT: INVALID <why>  the lap could not measure (no pool nodes, a knob missing, a node unmounted early,
#                       the departure failed, a kernel log without both marks)
# Exit: 0 PASS or SUPPORTED, 1 any other verdict, 3 the prep failed, 4 INVALID, 2 usage.
#
# Bound for a lap queue line (derived, each step's own bound): run.sh's prep_cluster budget 300 s; the
# followers 2 x 20 s and the marks and knobs 2 x 20 s; soak-init 60 s; the soak SECS + 120 s; the survivor's
# mark and counters 20 s; A's unmount 40 s; the single-node wait 70 s; the stat pass 60 s; the counters 20 s;
# verify-soak 120 s; dropped caches 60 s; verify-soak 120 s; the deferral's reset 20 s; the end marks 2 x 20 s;
# the kernel-log pulls 2 x 60 s; the survivor's unmount 40 s; A's mount check 20 s; the cold check 130 s.
# 300 + 80 + 60 + 120 + 20 + 40 + 70 + 60 + 20 + 120 + 60 + 120 + 20 + 40 + 120 + 40 + 20 + 130 = 1440 s + SECS
# (SECS=600: 2040 s).  A failed departure skips the stat pass, the counters and both verifies.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration> (its two nodes are the pool's, MXFS_POOL_NODES)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
eval "$(python3 tools/configuration.py shell "$CONFIG")" || { echo "RESULT: INVALID not a configuration: $CONFIG"; exit 2; }
[ "$CFG_NODES" = 2 ] || { echo "RESULT: INVALID $CONFIG is not a 2-node configuration"; exit 2; }
SOLE_REREAD=${SOLE_REREAD:-}
case $SOLE_REREAD in 0|1) ;; *) echo "RESULT: INVALID SOLE_REREAD must be 0 (control) or 1 (fix), not '$SOLE_REREAD'"; exit 2 ;; esac
SECS=${SECS:-600}; SOLE_HOLD_S=${SOLE_HOLD_S:-60}
case $SECS in ''|*[!0-9]*|0) echo "RESULT: INVALID SECS must be a positive whole number of seconds: $SECS"; exit 2 ;; esac
case $SOLE_HOLD_S in ''|*[!0-9]*) echo "RESULT: INVALID SOLE_HOLD_S must be a whole number of seconds: $SOLE_HOLD_S"; exit 2 ;; esac
[ "$SOLE_HOLD_S" -lt "$SECS" ] || { echo "RESULT: INVALID SOLE_HOLD_S ($SOLE_HOLD_S) must be less than SECS ($SECS)"; exit 2; }
STALL=$(python3 -c "import json; print(json.load(open('data/release_policy.json'))['stall_limit_s'])") \
    || { echo "RESULT: INVALID no stall_limit_s in data/release_policy.json"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
ST="python3 /src/mxfs/integrity/node/stampio.py"
DEFER=/sys/module/mxfs/parameters/dbg_reclaim_defer_s
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/sole_recycle/${stamp}_${CONFIG//\//-}_r${SOLE_REREAD}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="SRL-$stamp-$$"
KL=/root/srl_$stamp.kmsg
DIR="$MNT/srl_$stamp"
RUN="srl-$stamp"
echo "NCL_LAP_START config=$CONFIG sole_reread=$SOLE_REREAD secs=$SECS sole_hold_s=$SOLE_HOLD_S stall_s=$STALL A=$A B=$B survivor=B modargs='${MXFS_EXTRA_MODARGS:-}' evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
ncl() {  # <file>: the lap's own lines, never the ssh client's chatter
    grep -a '^NCL_' "$1" | tr '\n' ' ' | sed 's/ $//'
}
addr_of() { if [ "$1" = A ]; then echo "$AA"; else echo "$BA"; fi; }

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

SOLE_CTRS="recycle_poisoned_kept recycle_poisoned_adopted recycle_poisoned_refused recycle_poisoned_current"
KNOBS="evict_noino_honor=1 dbg_reuse_reclaim_hold_n=0 dbg_reclaim_defer_s=0"
for k in $SOLE_CTRS; do KNOBS="$KNOBS $k=0"; done
NKNOBS=$(echo $KNOBS | wc -w)
for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 20 "$EV/follow_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo NCL_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
    grep -aq '^NCL_FOLLOW pid=[0-9]' "$EV/follow_$n.txt" || { echo "RESULT: INVALID no kernel-log follower on $n: $(tail -1 "$EV/follow_$n.txt")"; exit 4; }
    rcmd "$addr" 20 "$EV/dev_$n.txt" "echo '$MARK' > /dev/kmsg; echo NCL_DEV=\$(findmnt -n -o SOURCE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion) cluster_plock=\$(cat /sys/module/mxfs/parameters/cluster_plock 2>/dev/null || echo absent) reread=\$(cat /sys/module/mxfs/parameters/recycle_poisoned_reread 2>/dev/null || echo absent); cd /sys/module/mxfs/parameters && for kv in $KNOBS; do k=\${kv%%=*}; v=\${kv#*=}; if [ -w \$k ]; then echo \$v > \$k; echo NCL_KNOB \$k=\$(cat \$k) want=\$v; else echo NCL_KNOB \$k=absent want=\$v; fi; done"
done
echo "NCL_DEVICES A: $(ncl "$EV/dev_A.txt" | cut -c1-260) B: $(ncl "$EV/dev_B.txt" | cut -c1-260)"
for n in A B; do
    grep -aq '^NCL_DEV=/' "$EV/dev_$n.txt" || { echo "RESULT: INVALID $n had no mount after the prep"; exit 4; }
    bad=$(grep -a '^NCL_KNOB ' "$EV/dev_$n.txt" | awk '{split($2, kv, "="); w = substr($3, 6); if (kv[2] != w) print kv[1] "=" kv[2] "(want " w ")"}' | tr '\n' ' ')
    [ -z "$bad" ] || { echo "RESULT: INVALID $n did not take the knobs: $bad"; exit 4; }
    [ "$(grep -a -c '^NCL_KNOB ' "$EV/dev_$n.txt")" = "$NKNOBS" ] || { echo "RESULT: INVALID $n printed $(grep -a -c '^NCL_KNOB ' "$EV/dev_$n.txt") of the $NKNOBS knob lines"; exit 4; }
done
PLOCK=$(grep -a -o 'cluster_plock=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)
SRCV=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)
SRCVB=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_B.txt" | head -1 | cut -d= -f2)
[ -n "$SRCV" ] && [ "$SRCV" = "$SRCVB" ] || { echo "RESULT: INVALID the nodes run different modules ($SRCV, $SRCVB)"; exit 4; }
DEV=$(grep -a -o '^NCL_DEV=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)

rcmd "$AA" 60 "$EV/soak_init.txt" "$ST soak-init --dir $DIR --node 1 --run $RUN"
grep -aq '^SOAK_INIT_DONE' "$EV/soak_init.txt" || { echo "RESULT: INVALID soak-init on A: $(tail -2 "$EV/soak_init.txt" | tr '\n' ' ')"; exit 4; }
echo "NCL_SOAK_START $(date -u +%FT%TZ) secs=$SECS"
pids=()
for n in A B; do
    addr=$(addr_of $n); id=1; [ "$n" = B ] && id=2
    ( timeout $((SECS + 120)) "$SSH" "$addr" "$ST soak --dir $DIR --node $id --run $RUN --seconds $SECS --stall-s $STALL; echo NCL_SOAK_RC=\$?" < /dev/null > "$EV/soak_$n.txt" 2> "$EV/soak_$n.err"; echo "NCL_SOAK_SSH_RC=$?" >> "$EV/soak_$n.txt" ) &
    pids+=($!)
done
# the survivor's background reclaim deferred for the soak's last SOLE_HOLD_S seconds (the header)
( sleep $((SECS - SOLE_HOLD_S)); rcmd "$BA" 20 "$EV/hold_B.txt" "echo 7200 > $DEFER; echo NCL_HOLD dbg_reclaim_defer_s=\$(cat $DEFER) at=\$(date -u +%FT%TZ)" ) &
hpid=$!
for p in "${pids[@]}"; do wait "$p"; done
wait "$hpid"
echo "NCL_SOAK_END $(date -u +%FT%TZ) $(ncl "$EV/hold_B.txt")"

# At once: the survivor's mark, counters and single-node setting; A departs; the survivor waits until single.
rcmd "$BA" 20 "$EV/sole_pre_B.txt" "echo '$MARK-SOLE' > /dev/kmsg; echo NCL_MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts); cd /sys/module/mxfs/parameters && for k in $SOLE_CTRS; do echo NCL_SOLE_PRE \$k=\$(cat \$k 2>/dev/null || echo absent); done; echo $SOLE_REREAD > recycle_poisoned_reread; echo NCL_SOLE_REREAD=\$(cat recycle_poisoned_reread 2>/dev/null || echo absent)"
rcmd "$AA" 40 "$EV/umount_A.txt" "echo NCL_MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts); timeout 35 umount $MNT; echo NCL_UMOUNT_RC=\$?"
rcmd "$BA" 70 "$EV/sole_wait_B.txt" "for i in \$(seq 1 60); do ls $DIR > /dev/null 2>&1; if awk '/$MARK-SOLE\$/{f=1} f && /P-SOLE-SURVIVOR/{s=1} END{exit !s}' $KL; then echo NCL_SOLE_SINGLE=1 after_s=\$i; exit 0; fi; sleep 1; done; echo NCL_SOLE_SINGLE=0 after_s=60"
echo "NCL_SOLE survivor=B departed=A $(ncl "$EV/sole_pre_B.txt" | grep -o 'NCL_MOUNTED=[0-9]*\|NCL_SOLE_REREAD=[^ ]*' | tr '\n' ' ') A: $(ncl "$EV/umount_A.txt") $(ncl "$EV/sole_wait_B.txt")"
# A lap that cannot measure still collects its evidence (both kernel logs, the survivor's unmount, the cold
# audit) before it says INVALID: a departure that failed is itself something to read.
INVALID=""
grep -aq '^NCL_MOUNTED=1' "$EV/sole_pre_B.txt" || INVALID="the survivor was not mounted at the soak's end"
[ -n "$INVALID" ] || grep -aq "^NCL_SOLE_REREAD=$SOLE_REREAD\$" "$EV/sole_pre_B.txt" || INVALID="the survivor did not take recycle_poisoned_reread=$SOLE_REREAD"
[ -n "$INVALID" ] || grep -aq '^NCL_UMOUNT_RC=0' "$EV/umount_A.txt" || INVALID="the departure failed: $(ncl "$EV/umount_A.txt")"

if [ -z "$INVALID" ]; then
    # Alone, no cache dropped: the stat pass, the counters, verify-soak; then dropped caches and verify-soak again.
    rcmd "$BA" 60 "$EV/sole_stat_B.txt" "ls -lR $DIR > /dev/null 2> /root/srl_stat.err; echo NCL_SOLE_STAT_RC=\$? errors=\$(wc -l < /root/srl_stat.err); head -5 /root/srl_stat.err; rm -f /root/srl_stat.err"
    rcmd "$BA" 120 "$EV/verify_B.txt" "$ST verify-soak --dir $DIR --run $RUN $EV/soak_A.txt $EV/soak_B.txt; echo NCL_VERIFY_RC=\$?"
    rcmd "$BA" 20 "$EV/sole_post_B.txt" "cd /sys/module/mxfs/parameters && for k in $SOLE_CTRS; do echo NCL_SOLE_POST \$k=\$(cat \$k 2>/dev/null || echo absent); done"
    rcmd "$BA" 60 "$EV/drop_B.txt" "sync; echo 3 > /proc/sys/vm/drop_caches; echo NCL_DROP_OK"
    rcmd "$BA" 120 "$EV/verify2_B.txt" "$ST verify-soak --dir $DIR --run $RUN $EV/soak_A.txt $EV/soak_B.txt; echo NCL_VERIFY_RC=\$?"
    for v in verify verify2; do
        echo "NCL_VERIFY B $v: $(grep -a -E '^INTEG_SOAK |^NCL_VERIFY_RC' "$EV/${v}_B.txt" | tr '\n' ' ')"
        grep -a '^PROBLEM' "$EV/${v}_B.txt" | head -4 | sed 's/^/    /'
    done
fi
rcmd "$BA" 20 "$EV/defer_B.txt" "echo 0 > $DEFER; echo NCL_DEFER_RESTORED=\$(cat $DEFER)"
echo "NCL_DEFER B: $(ncl "$EV/defer_B.txt")"

unread=""
for n in A B; do
    rcmd "$(addr_of $n)" 20 "$EV/end_$n.txt" "echo '$MARK-END' > /dev/kmsg; echo NCL_END_OK"
done
sleep 1
for n in A B; do
    rcmd "$(addr_of $n)" 60 "$EV/kmsg_$n.txt" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid"
    grep -aq "$MARK-END" "$EV/kmsg_$n.txt" || unread="$unread $n"
done
rcmd "$BA" 40 "$EV/umount_B.txt" "timeout 35 umount $MNT; echo NCL_UMOUNT_RC=\$?"
echo "NCL_UMOUNT A: $(ncl "$EV/umount_A.txt") B: $(ncl "$EV/umount_B.txt")"
chk_rc=none
# the cold audit runs on A, so only when A's mount is gone too (a departure that ran past its bound may not be)
rcmd "$AA" 20 "$EV/a_gone.txt" "echo NCL_A_MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
if grep -aq '^NCL_UMOUNT_RC=0' "$EV/umount_B.txt" && grep -aq '^NCL_A_MOUNTED=0' "$EV/a_gone.txt" && [ -n "$DEV" ]; then
    rcmd "$AA" 130 "$EV/chk.txt" "timeout 120 /src/mxfs/tools/chk_mxfs -n $DEV; echo NCL_CHK_RC=\$?"
    chk_rc=$(grep -a -o '^NCL_CHK_RC=[0-9]*' "$EV/chk.txt" | cut -d= -f2)
    echo "NCL_CHK $DEV on A rc=${chk_rc:-none} $(grep -a 'ERROR\|clean' "$EV/chk.txt" | head -2 | tr '\n' ' ' | cut -c1-200)"
fi
[ -z "$unread" ] || { echo "RESULT: INVALID a kernel log without both marks:$unread (evidence=$EV)"; exit 4; }
if [ -n "$INVALID" ]; then
    for n in A B; do
        echo "NCL_KMSG $n fault_lines=$(grep -a -c -E 'Shutting down filesystem|Corruption of in-memory data|xfs_do_force_shutdown|P-SESSION-POISON|BUG:|Oops|hung_task|blocked for more than' "$EV/kmsg_$n.txt")"
    done
    echo "NCL_GOODBYE A: $(grep -a -o 'P-GOODBYE-SENT.*' "$EV/kmsg_A.txt" | tail -1 | cut -c1-240)"
    echo "RESULT: INVALID $INVALID (chk_rc=${chk_rc:-none} evidence=$EV)"; exit 4
fi

# The measures.
FAULTS=""
for n in A B; do
    f=$(grep -a -c -E 'Shutting down filesystem|Corruption of in-memory data|xfs_do_force_shutdown|P-SESSION-POISON|BUG:|Oops|hung_task|blocked for more than' "$EV/kmsg_$n.txt")
    echo "NCL_KMSG $n fault_lines=$f"
    [ "$f" = 0 ] || FAULTS="$FAULTS $n:$f"
done
sdelta=""; stot=0; kept=0
for k in $SOLE_CTRS; do
    a=$(grep -a -o "^NCL_SOLE_PRE $k=[0-9]*" "$EV/sole_pre_B.txt" | cut -d= -f2)
    b=$(grep -a -o "^NCL_SOLE_POST $k=[0-9]*" "$EV/sole_post_B.txt" | cut -d= -f2)
    if [ -n "$a" ] && [ -n "$b" ]; then d=$((b - a)); stot=$((stot + d)); else d="?"; fi
    [ "$k" = recycle_poisoned_kept ] && kept=$d
    sdelta="$sdelta ${k#recycle_poisoned_}=$d"
done
SKL=$(awk -v m="$MARK-SOLE" '
    $0 ~ (m "$") { f = 1; next }
    !f { next }
    /P-RECYCLE-POISONED ino=/ { lines++; for (i = 1; i <= NF; i++) if ($i ~ /^outcome=/) o[substr($i, 9)]++ }
    /P55C-FREE-FOREIGN/ { ff++ }
    /P-DIALLOC-DISKLIVE ino=/ { dl++ }
    /P3-SKIP-DBLFREE/ { df++ }
    END { printf "lines=%d kept=%d adopted=%d refused=%d current=%d error=%d free_foreign=%d disklive=%d dblfree=%d",
          lines, o["kept"], o["adopted"], o["refused"], o["current"], o["error"], ff, dl, df }' "$EV/kmsg_B.txt")
skv() { echo " $SKL" | grep -o " $1=[0-9]*" | cut -d= -f2; }
single=$(grep -a -o '^NCL_SOLE_SINGLE=[01]' "$EV/sole_wait_B.txt" | cut -d= -f2)
exposed=0; [ "${single:-0}" = 1 ] && [ "$stot" -gt 0 ] && exposed=1
echo "NCL_SOLE_RECYCLE survivor=B single=${single:-0} exposed=$exposed ctr_delta:$sdelta kmsg_after_mark: $SKL $(ncl "$EV/sole_stat_B.txt")"
LSTAT=$(cat "$EV/soak_A.txt" "$EV/soak_B.txt" 2>/dev/null | awk '
    /^INC [0-9]+$/ { n++; c[$2]++ }
    /^ACK [0-9]/ { ack++ }
    /^REN [0-9]/ { ren++ }
    END { d = 0; for (v in c) if (c[v] > 1) d++; g = 0; for (i = 1; i <= n; i++) if (!(i in c)) g++
          printf "incs=%d dups=%d gaps=%d ack=%d ren=%d unrenamed=%d\n", n, d, g, ack, ren, ack - ren }')
lv() { local v; v=$(echo " $LSTAT" | grep -o " $1=[0-9-]*" | cut -d= -f2); echo "${v:-0}"; }
echo "NCL_LEDGER $LSTAT"
SUMMARY="sole_reread=$SOLE_REREAD srcversion=$SRCV single=${single:-0} exposed=$exposed ctr_delta:$sdelta chk_rc=${chk_rc:-none} cluster_plock=${PLOCK:-absent}"

if [ "$exposed" = 0 ]; then
    echo "RESULT: VACUOUS no recycle of a poisoned shell on the survivor alone $SUMMARY evidence=$EV"; exit 1
fi
if [ "$SOLE_REREAD" = 0 ]; then
    if [ "$kept" != "?" ] && [ "$kept" -gt 0 ]; then
        echo "RESULT: SUPPORTED $SUMMARY evidence=$EV"; exit 0
    fi
    echo "RESULT: FALSIFIED exposed with kept=$kept at recycle_poisoned_reread=0 $SUMMARY evidence=$EV"; exit 1
fi

fail=""
[ "$kept" = 0 ] || fail="$fail kept=$kept;"
[ "$(skv kept)" = 0 ] || fail="$fail P-RECYCLE-POISONED outcome=kept after the mark: $(skv kept);"
for k in free_foreign disklive dblfree; do [ "$(skv $k)" = 0 ] || fail="$fail $k=$(skv $k) after the mark;"; done
[ -z "$FAULTS" ] || fail="$fail fault lines$FAULTS;"
for n in A B; do
    grep -aq '^SOAK_DONE' "$EV/soak_$n.txt" || { fail="$fail soak on $n did not finish;"; continue; }
    line=$(grep -a "^INTEG_SOAK_NAMES " "$EV/soak_$n.txt" | tail -1)
    if [ -z "$line" ] || grep -qE ' (missing|torn|stale|foreign|future|gone|stall)=[1-9]' <<<"$line"; then
        fail="$fail soak-names on $n: ${line:-no tally};"
    fi
    other=$(grep -a '^PROBLEM error ' "$EV/soak_$n.txt" | grep -av 'Errno 116\]' | head -1)
    [ -z "$other" ] || fail="$fail soak on $n failed an operation with an error other than ESTALE: $other;"
    line=$(grep -a "^INTEG_SOAK_COUNTER " "$EV/soak_$n.txt" | tail -1)
    if [ -z "$line" ] || grep -qE ' (missing|torn|stale|foreign|future|gone|error|stall)=[1-9]' <<<"$line"; then
        fail="$fail soak-counter on $n: ${line:-no tally};"
    fi
done
if [ "${PLOCK:-}" = 1 ]; then
    for v in verify verify2; do
        line=$(grep -a '^INTEG_SOAK ' "$EV/${v}_B.txt" | tail -1)
        if [ -z "$line" ] || grep -qE ' (torn|foreign|future|gone|error|stall)=[1-9]' <<<"$line"; then
            fail="$fail $v-soak on B: ${line:-no tally};"
        fi
        vs=$(echo " $line" | grep -o ' stale=[0-9]*' | cut -d= -f2); vm=$(echo " $line" | grep -o ' missing=[0-9]*' | cut -d= -f2)
        xs=$(( ${vs:-0} - $(lv dups) - $(lv unrenamed) )); xm=$(( ${vm:-0} - $(lv gaps) ))
        [ "$xs" -le 0 ] || fail="$fail $v-soak on B: stale=${vs:-?} is $xs beyond the counter's $(lv dups) duplicates and the $(lv unrenamed) unrenamed temps;"
        [ "$xm" -le 0 ] || fail="$fail $v-soak on B: missing=${vm:-?} is $xm beyond the counter's $(lv gaps) gaps;"
    done
else
    echo "NCL_NOTE verify-soak not graded: cluster_plock=${PLOCK:-absent}, so its counter's duplicates are the POSIX record's"
fi
[ "${chk_rc:-none}" = 0 ] || fail="$fail cold chk_mxfs rc=${chk_rc:-none};"
if [ -n "$fail" ]; then
    echo "RESULT: FAIL$fail $SUMMARY evidence=$EV"; exit 1
fi
echo "RESULT: PASS $SUMMARY evidence=$EV"
exit 0
