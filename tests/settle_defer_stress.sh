#!/bin/bash
# settle_defer_stress.sh <label> — acquires and BASTs on the scanned resources
# while a deferred own-slot settle scan runs (caw_settle_defer), and what the
# volume and the lock layer show afterwards.
#
# D-FOURKN-MERGE-LAP-REMOUNT-HUNG-68S-AND-WORKERS-RAN-3-OF-20-ROUNDS-UNEXPLAINED,
# shape C's stress arm (the director's condition): with caw_settle_defer=1 the
# pass-2 settle scan runs after the mount, beside live acquires, BASTs and
# releases, with the adopt window held open until it completes.
#
# On a prepared 2-node CAW pool, both mounted, loaded with
# MXFS_EXTRA_MODARGS="caw_settle_defer=<0|1> dbg_settle_defer_delay_ms=20000":
#   1  node A creates NF files in one shared directory
#   2  both nodes unmount (each in turn) and mount again: each remount is a fresh
#      claim, so with the switch on its settle is deferred and held 20 s
#   3  at once both nodes run a stress loop for 30 s over the same NF files: an
#      os.utime (an exclusive inode lock) and an os.stat on each, round robin,
#      so every file's lock moves between the nodes (acquires and BASTs) while
#      the held settle and then its scan run
#   4  each node's log must show the deferred settle completing
#      (P226-SETTLE-DEFER-DONE) inside 60 s of its mount (switch 1)
#   5  both unmount; chk_mxfs on A
# FAIL on: a stress operation error, a deferred settle not completing, a double
# grant or a re-affirm epoch mismatch (MX-DOUBLEGRANT, P-TAUTH-DOUBLE-GRANT,
# P294-REAFFIRM-EPOCH-MISMATCH), a P-DEPART-UNCLEAN-SETTLE-PENDING, a fault line,
# chk_mxfs not clean.  Reported: P226-SETTLE-LIVE-SKIP (live resources the scan
# left alone), P225-ADOPT-RETAINED, the settle's ms and stress op counts.
#
# Bound (derived): followers 2 x 30 + create 60 + unmounts 2 x 75 + mounts 2 x 115
# + stress 30 (+ ssh 30) + settle wait 60 + unmounts 2 x 75 + chk 70 + logs 2 x 30
# = 900 s.
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
NF=${NF:-2000}
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_sdstress_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL needs two pool nodes"; exit 2; }
A=${NODES[0]}; B=${NODES[1]}
MARK="SDSTRESS-$LABEL-$$"
KF=/root/sdstress.$LABEL.$$.kmsg
D=$MNT/sdstress.$LABEL
failed=""
echo "SDSTRESS start $(date -u +%FT%TZ) label=$LABEL A=$A B=$B nf=$NF out=$OUT"
for n in "$A" "$B"; do kmsg_follow_start "$n" "$MARK" "$KF"; done
measure "$A" 20 "$OUT/params.txt" '^DEV=/dev/' "the device and switches on $A" \
    "echo SRCVERSION=\$(cat /sys/module/mxfs/srcversion) defer=\$(cat /sys/module/mxfs/parameters/caw_settle_defer) hold=\$(cat /sys/module/mxfs/parameters/dbg_settle_defer_delay_ms) threads=\$(cat /sys/module/mxfs/parameters/caw_purge_threads); awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts"
DEV=$(grep -a '^DEV=' "$OUT/params.txt" | head -1); DEV=${DEV#DEV=}
DEFER=$(grep -ao 'defer=[0-9]*' "$OUT/params.txt" | head -1); DEFER=${DEFER#defer=}
echo "  $(grep -a '^SRCVERSION=' "$OUT/params.txt")"

# 1  the shared files
measure "$A" 60 "$OUT/create.txt" '^CREATED [0-9]+$' "the file set on $A" \
    "mkdir -p $D && python3 -c 'import os
for i in range($NF):
    open(\"$D/f%d\" % i, \"w\").close()
print(\"CREATED\", len(os.listdir(\"$D\")))'"
echo "  $(grep -a '^CREATED' "$OUT/create.txt")"

# 2  remount each node (a fresh claim each time)
for n in "$B" "$A"; do
    measure "$n" 75 "$OUT/umount_$n.txt" '^RC=' "the unmount on $n" "timeout 60 umount $MNT; echo RC=\$?"
done
for n in "$A" "$B"; do
    measure "$n" 115 "$OUT/mount_$n.txt" '^RC=[0-9]+ MS=[0-9]+$' "the remount on $n" \
        "s=\$(date +%s%N); timeout 100 mount -t mxfs $DEV $MNT; rc=\$?; echo RC=\$rc MS=\$(( (\$(date +%s%N) - s) / 1000000 ))"
    echo "  remount $n: $(grep -a '^RC=' "$OUT/mount_$n.txt")"
    grep -aq '^RC=0 ' "$OUT/mount_$n.txt" || { echo "RESULT: ABORT label=$LABEL $n did not remount evidence=$OUT"; exit 2; }
done

# 3  the stress, both nodes at once
STRESS="python3 -c 'import os,time
t=time.monotonic(); n=e=0; d=\"$D\"
while time.monotonic()-t < 30:
    for i in range(0, $NF, 7):
        p=d+\"/f%d\"%i
        try:
            os.utime(p); os.stat(p); n+=2
        except OSError as x:
            e+=1
        if time.monotonic()-t >= 30: break
print(\"STRESS ops=%d errors=%d\" % (n,e))'"
for n in "$A" "$B"; do
    ( rsx 70 "$n" "$STRESS" > "$OUT/stress_$n.txt" ) &
done
wait
for n in "$A" "$B"; do
    capture_require "$OUT/stress_$n.txt" '^STRESS ops=[0-9]+ errors=[0-9]+$' "the stress on $n"
    s=$(grep -a '^STRESS' "$OUT/stress_$n.txt"); echo "  $n: $s"
    case "$s" in *" errors=0") ;; *) failed="$failed $n stress: $s;" ;; esac
done

# 4  the deferred settles complete
if [ "$DEFER" = 1 ]; then
    for n in "$A" "$B"; do
        t0=$(date +%s); ok=0
        while [ $(( $(date +%s) - t0 )) -lt 60 ]; do
            c=$(rs 15 "$n" "grep -ac 'P226-SETTLE-DEFER-DONE' $KF" | tr -dc '0-9')
            [ "${c:-0}" -ge 1 ] 2>/dev/null && { ok=1; break; }
            sleep 2
        done
        [ "$ok" = 1 ] || failed="$failed $n's deferred settle did not complete;"
    done
fi

# 5  unmount both, check
for n in "$B" "$A"; do
    measure "$n" 75 "$OUT/umount_end_$n.txt" '^RC=' "the final unmount on $n" "timeout 60 umount $MNT; echo RC=\$?"
done
measure "$A" 70 "$OUT/chk.txt" '^CHK_RC=[0-9]+$' "chk_mxfs on $A" "timeout 60 /src/mxfs/tools/chk_mxfs -v $DEV 2>&1; echo CHK_RC=\$?"
grep -aq '^chk_mxfs: filesystem clean$' "$OUT/chk.txt" && grep -aq '^CHK_RC=0$' "$OUT/chk.txt" || failed="$failed chk_mxfs not clean;"
echo "  chk: $(grep -a '^chk_mxfs: \|^CHK_RC=' "$OUT/chk.txt" | tr '\n' ' ')"

for n in "$A" "$B"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF"
    rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null
    f=$OUT/kmsg_$n.txt
    count_file_into deferred "$f" 'P226-SETTLE-DEFERRED'
    count_file_into done_n "$f" 'P226-SETTLE-DEFER-DONE'
    count_file_into live "$f" 'P226-SETTLE-LIVE-SKIP'
    count_file_into adopt "$f" 'P225-ADOPT-RETAINED'
    count_file_into dbl "$f" 'MX-DOUBLEGRANT\|P-TAUTH-DOUBLE-GRANT'
    count_file_into p294 "$f" 'P294-REAFFIRM-EPOCH-MISMATCH'
    count_file_into pend "$f" 'P-DEPART-UNCLEAN-SETTLE-PENDING'
    count_file_into fault "$f" 'BUG:\|Oops\|hutting down filesystem'
    echo "  $n: deferred=$deferred done=$done_n live_skip=$live adopt_retained=$adopt double_grant=$dbl epoch_mismatch=$p294 settle_pending=$pend fault=$fault $(grep -a 'P226-SETTLE-DEFER-DONE' "$f" | tail -1 | grep -ao 'purged=[0-9]* tries=[0-9]* ms=[0-9]*')"
    [ "$dbl" = 0 ] && [ "$p294" = 0 ] && [ "$pend" = 0 ] && [ "$fault" = 0 ] || failed="$failed $n: double_grant=$dbl epoch_mismatch=$p294 settle_pending=$pend fault=$fault;"
    [ "$DEFER" != 1 ] || [ "$deferred" -ge 1 ] || failed="$failed $n never deferred its settle (switch read $DEFER);"
done
if [ -n "$failed" ]; then echo "RESULT: FAIL label=$LABEL defer=$DEFER:$failed evidence=$OUT"; exit 1; fi
echo "RESULT: PASS label=$LABEL defer=$DEFER evidence=$OUT"
exit 0
