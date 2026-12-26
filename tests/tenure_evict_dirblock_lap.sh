#!/bin/bash
# tests/tenure_evict_dirblock_lap.sh <configuration>
#
# D-2TCP-SOAK-RECLAIM-AND-CREATE-DEADLOCK-ON-A-DIRTY-DIR-BLOCK-SHUTS-NODES-DOWN.  An inode reclaim's
# tenure-end eviction selects a parent-directory block because it is being read, and waits for its lock
# while the create that holds it waits in xfs_iget for that very reclaim.  Two nodes create, rename and
# unlink in one directory for LOAD_S (60) s with inode reclaim driven beside them.  The directory is
# prefilled (PREFILL, 4000 names) so that it is in node format: only then are its blocks read with
# xfs_da3_node_buf_ops, a class the eviction covers.  integ-soak took ~10 minutes to grow one.
#
# The arm is the caller's: MXFS_EXTRA_MODARGS="tenure_end_skip_notowned=0|1 [dbg_tenure_evict_await_read_ms=N]".
# Its two nodes are the pool's (a lap queue with '#@pool 2').
#
# Prints per node: TED_LOAD (the load's line), TED_KMSG (P975 lines by kind), TED_PARAM (switches, counters);
# then TED_CHK and one RESULT line.
#   RESULT: PASS     both loads finished, no wedge, shutdown or P975 FAILURE line, no operation over 20 s, chk rc 0
#   RESULT: FAIL     anything else that measured; the failing parts are named
#   RESULT: INVALID  prep, mount, prefill or a kernel log missing
#   exposed=<n> is the count of buffers the eviction deferred, refused or left as not the inode's.  A PASS
#   with exposed=0 measured nothing.
#
# Bound for a queue line: prep 300 + prefill 60 + load LOAD_S + 40 (one 30 s wedge) + collection 60 +
# unmounts 80 + chk 130 = 730 s at LOAD_S=60.
set -u
CONFIG=${1:?usage: tenure_evict_dirblock_lap.sh <configuration>}
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"${MXFS_POOL_NODES:-}"
[ -n "$A" ] && [ -n "${B:-}" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID needs two pool nodes (a lap queue with '#@pool 2')"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address"; exit 2; }
LOAD_S=${LOAD_S:-60} PREFILL=${PREFILL:-4000} THREADS=${THREADS:-4}
MNT=${MXFS_MNT:-/mnt/shared} SSH=tools/mxfs_sshpass.sh
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/tenure_evict_dirblock/${stamp}_${CONFIG//\//-}_$A-$B"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
KL=/root/ted_$stamp.kmsg MARK="TED-$stamp-$$" LOADPY=/src/mxfs/tests/tenure_evict_dirblock_load.py
echo "TED_START config=$CONFIG A=$A B=$B load_s=$LOAD_S prefill=$PREFILL threads=$THREADS modargs=[${MXFS_EXTRA_MODARGS:-}] evidence=$EV"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null; }     # <addr> <seconds> <command>
both() {                                                 # <seconds> <name> <command>: both nodes at once
    on "$AA" "$1" "$3" > "$EV/$2_A.txt" 2>&1 & local p=$!
    on "$BA" "$1" "$3" > "$EV/$2_B.txt" 2>&1; wait "$p"
}
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 || { tail -3 "$EV/prep.log"; echo "RESULT: INVALID prep failed"; exit 3; }
both 15 dev "nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo DEV=\$(findmnt -n -o SOURCE $MNT); echo $MARK > /dev/kmsg"
DEV=$(sed -n 's/^DEV=//p' "$EV/dev_A.txt")
[ -n "$DEV" ] && grep -q '^DEV=/' "$EV/dev_B.txt" || { echo "RESULT: INVALID no mount"; exit 4; }
on "$AA" 60 "python3 $LOADPY $MNT/ted prefill $PREFILL" > "$EV/prefill.txt" 2>&1
grep -q PREFILL_DONE "$EV/prefill.txt" || { echo "RESULT: INVALID prefill: $(tail -1 "$EV/prefill.txt")"; exit 4; }
both $((LOAD_S + 40)) load "python3 $LOADPY $MNT/ted \$(hostname) $LOAD_S $THREADS"
both 60 kmsg "echo $MARK-END > /dev/kmsg; sleep 1; kill \$(cat $KL.pid); cat $KL; rm -f $KL $KL.pid"
both 15 param "grep -s . /sys/module/mxfs/parameters/tenure_* /sys/module/mxfs/parameters/dbg_tenure_* | sed 's|.*/||'"
why="" exposed=0 unread=""
for n in A B; do
    k=$EV/kmsg_$n.txt
    grep -aq "$MARK-END" "$k" || unread="$unread $n"
    c() { grep -a "$1" "$k" | grep -ac "${2:-.}"; }
    w=$(c P975-EVICT-WEDGE) f=$(c P975- FAILURE) s=$(c 'Shutting down filesystem')
    echo "TED_LOAD $n $(grep '^LOAD' "$EV/load_$n.txt" || echo "did not finish: $(tail -1 "$EV/load_$n.txt")")"
    echo "TED_KMSG $n wedge=$w refused=$(c P975-DEFER-REFUSED) deferred=$(c P975-TENURE-DEFER) notowned=$(c P975-TENURE-NOTOWNED) notowned_work=$(c P975-TENURE-NOTOWNED work=1) failure=$f shutdown=$s"
    echo "TED_PARAM $n $(tr '\n' ' ' < "$EV/param_$n.txt")"
    exposed=$((exposed + $(c P975-DEFER-REFUSED) + $(c P975-TENURE-DEFER) + $(c P975-TENURE-NOTOWNED)))
    [ $((w + f + s)) = 0 ] || why="$why $n:wedge=$w,failure=$f,shutdown=$s"
    grep -q '^LOAD.* over20s=0 ' "$EV/load_$n.txt" || why="$why $n:load"
done
both 40 umount "timeout 35 umount $MNT; echo UMOUNT rc=\$?"
on "$AA" 130 "timeout 120 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK_RC=\$?" > "$EV/chk.txt" 2>&1
chk=$(sed -n 's/^CHK_RC=//p' "$EV/chk.txt")
echo "TED_CHK rc=${chk:-none} $(grep -a 'ERROR\|clean$' "$EV/chk.txt" | head -2 | tr '\n' ' ')"
# A node that shut down leaves its journal unreplayed and the check above is then no verdict: mount once
# on both nodes, unmount cleanly, and check again.  Reported as TED_REPLAYED; it does not change the RESULT.
if grep -q 'NOT REPLAYED' "$EV/chk.txt"; then
    both 130 remount "timeout 60 mount -t mxfs $DEV $MNT; echo MOUNT rc=\$?; sleep 5; timeout 35 umount $MNT; echo UMOUNT rc=\$?"
    on "$AA" 130 "timeout 120 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK_RC=\$?" > "$EV/chk_replayed.txt" 2>&1
    echo "TED_REPLAYED A: $(grep -h '^U\?MOUNT' "$EV/remount_A.txt" | tr '\n' ' ') B: $(grep -h '^U\?MOUNT' "$EV/remount_B.txt" | tr '\n' ' ') rc=$(sed -n 's/^CHK_RC=//p' "$EV/chk_replayed.txt") not_replayed=$(grep -c 'NOT REPLAYED' "$EV/chk_replayed.txt") $(grep -a 'ERROR\|clean$' "$EV/chk_replayed.txt" | head -3 | tr '\n' ' ')"
fi
[ -z "$unread" ] || { echo "RESULT: INVALID kernel log cut short on$unread evidence=$EV"; exit 4; }
[ "${chk:-none}" = 0 ] || why="$why chk_rc=${chk:-none}"
[ -z "$why" ] && { echo "RESULT: PASS exposed=$exposed evidence=$EV"; exit 0; }
echo "RESULT: FAIL$why exposed=$exposed evidence=$EV"; exit 1
