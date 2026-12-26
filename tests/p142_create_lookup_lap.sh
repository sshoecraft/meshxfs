#!/bin/bash
# p142_create_lookup_lap.sh — a 2-node lap in which one node creates files that the other looks up the moment their
# names appear (tests/p142_create_lookup.py), built to exercise the event that
# D-32CAWMPATH-COLDREAD-ESTALE-FROM-LOOKUP-AFTER-POISON-UNRETIRED-RELOOKUPS's hypothesis needs: a reader's iget that
# finds a peer's just-created inode still free on the platter coordinates for it (P127-IGET-COORD), the creator's next
# write wants the inode back during that coordination, and the reader's BAST work is armed on an inode it has not yet
# inserted.  Measured on the 2-node rows before it: once in 5-15 minutes of load; here every new file is one chance.
#
# Usage (from a lap queue with '#@pool 2'): tests/p142_create_lookup_lap.sh <2-node configuration>
#   SECS (default 300)       how long the writer and reader run
#   HOLD_MS (default 200)    how long the writer keeps writing each new file before it closes it
#   CHURN (default 0)        1: the writer also creates and unlinks small c_<n> files in the same directory without
#                            pause, so the reader's lookups find the directory's grant lost and go round
#                            xfs_lookup's rebind arm (which lets go of the inode it just got)
#   EXTRA_CTRS               module parameter names, comma-separated, read after the workload and printed as
#                            'NCL_COUNTERS <n>: NCL_CTR <name>=<value> ...' (the switches under test go in
#                            MXFS_EXTRA_MODARGS, which the prep loads)
#   UNLOAD_CHECK=1           after the unmounts, unload the module and keep that kernel log (postumount_<n>.txt):
#                            'Busy inodes after unmount' and P202-LEAKED-INODE-* print there
#
# Node A reads, node B writes.  The lap keeps, under /mxfs/evidence/p142cl/<stamp>_<cfg>_<A>-<B>/: prep.log,
# follow_<n>.txt, dev_<n>.txt, writer_B.txt, reader_A.txt, ctr_<n>.txt, verify_<n>.txt, kmsg_<n>.txt (from the
# lap's mark), umount_<n>.txt, postumount_<n>.txt.
#
# RESULT: PASS when the writer had no error, the reader had no error but ENOENT on names the writer had unlinked (no
# ESTALE, no other errno, no wrong byte), no operation took over the stall limit, both nodes' verify after dropped
# caches found every kept file whole (no bad, missing, ESTALE or other), the kernel logs hold no BUG/Oops/hung
# task/shutdown line, and both unmounts returned 0.  FAIL names each clause that did not hold.  INVALID: the lap
# could not run (prep, follower, mount, workload missing).
# Exit: 0 PASS, 1 FAIL, 3 prep failed, 4 INVALID, 2 usage.
#
# Bound for a lap queue line (each step's own bound): prep 300; followers and marks 2 x 20 + 2 x 20; mkdir 20;
# the workload SECS + 60; counters 2 x 20; dropped caches 2 x 60; verify 2 x 120; end marks 2 x 20 and kernel-log
# pulls 2 x 60; unmounts 2 x 40; unload 2 x 45.  300 + 80 + 20 + 60 + 40 + 120 + 240 + 160 + 80 + 90 = 1190 s +
# SECS (SECS=300: 1490 s).
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration>"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
eval "$(python3 tools/configuration.py shell "$CONFIG")" || { echo "RESULT: INVALID not a configuration: $CONFIG"; exit 2; }
[ "$CFG_NODES" = 2 ] || { echo "RESULT: INVALID $CONFIG is not a 2-node configuration"; exit 2; }
SECS=${SECS:-300}; HOLD_MS=${HOLD_MS:-200}; CHURN=${CHURN:-0}
case $CHURN in 0|1) ;; *) echo "RESULT: INVALID CHURN must be 0 or 1: $CHURN"; exit 2 ;; esac
case $SECS in ''|*[!0-9]*|0) echo "RESULT: INVALID SECS must be a positive whole number: $SECS"; exit 2 ;; esac
case $HOLD_MS in ''|*[!0-9]*) echo "RESULT: INVALID HOLD_MS must be a whole number: $HOLD_MS"; exit 2 ;; esac
EXTRA_CTRS=${EXTRA_CTRS:-}
case $EXTRA_CTRS in *[!a-z0-9_,]*) echo "RESULT: INVALID EXTRA_CTRS must be module parameter names joined by commas"; exit 2 ;; esac
EXTRA_CTRS=${EXTRA_CTRS//,/ }
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
PY="python3 /src/mxfs/tests/p142_create_lookup.py"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/p142cl/${stamp}_${CONFIG//\//-}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="P142CL-$stamp-$$"
KL=/root/p142cl_$stamp.kmsg
DIR="$MNT/p142cl_$stamp"
echo "NCL_LAP_START config=$CONFIG secs=$SECS hold_ms=$HOLD_MS churn=$CHURN A=$A(reader) B=$B(writer) modargs='${MXFS_EXTRA_MODARGS:-}' extra_ctrs='$EXTRA_CTRS' evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
ncl() { grep -a '^NCL_\|^P142CL' "$1" | tr '\n' ' ' | sed 's/ $//'; }
addr_of() { if [ "$1" = A ]; then echo "$AA"; else echo "$BA"; fi; }

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc) evidence=$EV"; exit 3; }

for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 20 "$EV/follow_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo NCL_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
    grep -aq '^NCL_FOLLOW pid=[0-9]' "$EV/follow_$n.txt" || { echo "RESULT: INVALID no kernel-log follower on $n evidence=$EV"; exit 4; }
    rcmd "$addr" 20 "$EV/dev_$n.txt" "echo '$MARK' > /dev/kmsg; echo NCL_DEV=\$(findmnt -n -o SOURCE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion)"
    grep -aq '^NCL_DEV=/' "$EV/dev_$n.txt" || { echo "RESULT: INVALID $n had no mount after the prep evidence=$EV"; exit 4; }
done
SRCV=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)
SRCVB=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_B.txt" | head -1 | cut -d= -f2)
[ -n "$SRCV" ] && [ "$SRCV" = "$SRCVB" ] || { echo "RESULT: INVALID the nodes run different modules ($SRCV, $SRCVB) evidence=$EV"; exit 4; }
echo "NCL_DEVICES A: $(ncl "$EV/dev_A.txt") B: $(ncl "$EV/dev_B.txt")"

rcmd "$BA" 20 "$EV/mkdir_B.txt" "mkdir -p $DIR && echo NCL_MKDIR_OK"
grep -aq '^NCL_MKDIR_OK' "$EV/mkdir_B.txt" || { echo "RESULT: INVALID mkdir $DIR on B failed evidence=$EV"; exit 4; }
echo "NCL_WORK_START $(date -u +%FT%TZ) secs=$SECS"
( timeout $((SECS + 60)) "$SSH" "$BA" "$PY writer $DIR $SECS --hold-ms $HOLD_MS --churn $CHURN; echo NCL_WRITER_RC=\$?" < /dev/null > "$EV/writer_B.txt" 2>&1 ) &
wp=$!
( timeout $((SECS + 60)) "$SSH" "$AA" "$PY reader $DIR $SECS; echo NCL_READER_RC=\$?" < /dev/null > "$EV/reader_A.txt" 2>&1 ) &
rp=$!
wait "$wp" "$rp"
echo "NCL_WORK_END $(date -u +%FT%TZ)"
echo "NCL_WRITER B: $(ncl "$EV/writer_B.txt")"
grep -a '^PROBLEM' "$EV/writer_B.txt" | head -4 | sed 's/^/    /'
echo "NCL_READER A: $(ncl "$EV/reader_A.txt")"
grep -a '^PROBLEM' "$EV/reader_A.txt" | head -6 | sed 's/^/    /'

for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 20 "$EV/ctr_$n.txt" "cd /sys/module/mxfs/parameters && for k in $EXTRA_CTRS; do echo NCL_CTR \$k=\$(cat \$k 2>/dev/null || echo absent); done; echo NCL_MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    echo "NCL_COUNTERS $n: $(ncl "$EV/ctr_$n.txt")"
done

for n in A B; do
    rcmd "$(addr_of $n)" 60 "$EV/drop_$n.txt" "sync; echo 3 > /proc/sys/vm/drop_caches; echo NCL_DROP_OK"
done
for n in A B; do
    rcmd "$(addr_of $n)" 120 "$EV/verify_$n.txt" "$PY verify $DIR; echo NCL_VERIFY_RC=\$?"
    echo "NCL_VERIFY $n: $(ncl "$EV/verify_$n.txt")"
    grep -a '^PROBLEM' "$EV/verify_$n.txt" | head -4 | sed 's/^/    /'
done

unread=""
for n in A B; do
    rcmd "$(addr_of $n)" 20 "$EV/end_$n.txt" "echo '$MARK-END' > /dev/kmsg; echo NCL_END_OK"
done
sleep 1
for n in A B; do
    rcmd "$(addr_of $n)" 60 "$EV/kmsg_$n.txt" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid"
    grep -aq "$MARK-END" "$EV/kmsg_$n.txt" || unread="$unread $n"
done

for n in A B; do
    rcmd "$(addr_of $n)" 40 "$EV/umount_$n.txt" "timeout 35 umount $MNT; echo NCL_UMOUNT_RC=\$?"
done
echo "NCL_UMOUNT A: $(ncl "$EV/umount_A.txt") B: $(ncl "$EV/umount_B.txt")"
if [ "${UNLOAD_CHECK:-0}" = 1 ]; then
    for n in A B; do
        rcmd "$(addr_of $n)" 45 "$EV/postumount_$n.txt" "timeout 30 rmmod mxfs; echo NCL_RMMOD_RC=\$?; dmesg | awk '/$MARK-END\$/{f=1} f'"
    done
    echo "NCL_UNLOAD A: rmmod_rc=$(grep -a -o '^NCL_RMMOD_RC=[0-9]*' "$EV/postumount_A.txt" | cut -d= -f2) B: rmmod_rc=$(grep -a -o '^NCL_RMMOD_RC=[0-9]*' "$EV/postumount_B.txt" | cut -d= -f2)"
fi

[ -z "$unread" ] || { echo "RESULT: INVALID a kernel log without both marks:$unread evidence=$EV"; exit 4; }
grep -aq '^P142CL WRITER ' "$EV/writer_B.txt" || { echo "RESULT: INVALID the writer printed no tally evidence=$EV"; exit 4; }
grep -aq '^P142CL READER ' "$EV/reader_A.txt" || { echo "RESULT: INVALID the reader printed no tally evidence=$EV"; exit 4; }

field() {  # <file> <prefix> <name>: one name=value from the line starting with prefix (empty when absent)
    grep -a "^$2" "$1" | head -1 | tr ' ' '\n' | grep "^$3=" | head -1 | cut -d= -f2
}
fail=""
w_err=$(field "$EV/writer_B.txt" "P142CL WRITER" errors); w_st=$(field "$EV/writer_B.txt" "P142CL WRITER" stalls)
[ "${w_err:-x}" = 0 ] || fail="$fail writer errors=${w_err:-?};"
[ "${w_st:-x}" = 0 ] || fail="$fail writer stalls=${w_st:-?};"
for k in estale other badbytes stalls; do
    v=$(field "$EV/reader_A.txt" "P142CL READER" $k)
    [ "${v:-x}" = 0 ] || fail="$fail reader $k=${v:-?};"
done
for n in A B; do
    for k in bad missing estale other; do
        v=$(field "$EV/verify_$n.txt" "P142CL VERIFY" $k)
        [ "${v:-x}" = 0 ] || fail="$fail verify on $n $k=${v:-?};"
    done
    k_bad=$(grep -a -c -E 'BUG:|Oops|blocked for more than|Shutting down filesystem|xfs_do_force_shutdown|Corruption of in-memory data' "$EV/kmsg_$n.txt")
    [ "$k_bad" = 0 ] || fail="$fail kernel log $n has $k_bad BUG/Oops/hung/shutdown lines;"
    grep -aq '^NCL_UMOUNT_RC=0' "$EV/umount_$n.txt" || fail="$fail unmount on $n rc!=0;"
done
summ="files=$(field "$EV/writer_B.txt" "P142CL WRITER" files) looked=$(field "$EV/reader_A.txt" "P142CL READER" looked) estale=$(field "$EV/reader_A.txt" "P142CL READER" estale) enoent=$(field "$EV/reader_A.txt" "P142CL READER" enoent) max_op_ms=$(field "$EV/reader_A.txt" "P142CL READER" max_op_ms) srcversion=$SRCV"
if [ -z "$fail" ]; then
    echo "RESULT: PASS $summ evidence=$EV"
    exit 0
fi
echo "RESULT: FAIL$fail $summ evidence=$EV"
exit 1
