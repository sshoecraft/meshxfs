#!/bin/bash
# create_race_xfs_baseline.sh — the native-XFS yardstick for
# tests/create_race_last_free_inode_2node.sh: the same racer loop (RACERS bash
# loops on node A, each creating FILES empty files in its own directory, each
# create timed) on native XFS made on the same pool LUN, so an MXFS lap's wall
# can be read against the 2x-native-XFS pace ceiling
# (D-CONCURRENT-LOCAL-CREATES-IN-ONE-AG-LOSE-VALIDATED-PICKS-AND-CRAWL: its MXFS
# laps measured 10-45 s for 32 x 250 with no native number beside them).
#
# IT DESTROYS THE MXFS FILESYSTEM ON THE LUN.  Both nodes' MXFS mounts are
# unmounted (B first, then A), the device A had at /mnt/shared is formatted
# XFS with mkfs.xfs's defaults, mounted at /mnt/xfsrace on A alone, raced and
# unmounted.  Nothing is mounted afterwards: the next prep_cluster formats MXFS
# again.  Run it last in a set, after the set's chk_clean.  xfs_info is right
# here, on native XFS; it is never right on an MXFS device.
#
# Usage: tests/create_race_xfs_baseline.sh <label> [RACERS=32] [FILES=250]
# Env:   MXFS_NODE_LIST (default test1,test2; A races, B only unmounts)
#
# Bounds, each its own timeout.  Unmounts 60 s each: an idle pair's MXFS
# unmount measures under 2 s on this rig, so 60 s is far past any healthy one
# and a hang there is the finding, never retried.  mkfs.xfs 60 s (a few seconds
# on the pool LUNs).  The loop, XFS_LOOP_BOUND_S = 10 s: one iteration is a
# bash builtin create plus the error file's append-open, about 0.1 ms on XFS
# in these 2-vCPU guests; at a generous 1 ms each, 8000 creates on 2 CPUs take
# 4 s, doubled to 8 s per the 2x rule, plus 2 s to start 32 subshells over ssh.
# A loop past it FAILs: native XFS that slow is a rig fault to read first.
set -u
LABEL=${1:?label}
RACERS=${2:-32}
FILES=${3:-250}
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
A=${MXFS_NODE_LIST%%,*}
B=${MXFS_NODE_LIST##*,}
SSH=tools/mxfs_sshpass.sh
MXMNT=/mnt/shared
XMNT=/mnt/xfsrace
D=$XMNT/race_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_racexfs_$LABEL
mkdir -p "$OUT"
fails=0
. "$(dirname "$0")/lib/rig.sh"
XFS_LOOP_BOUND_S=10

echo "=== create_race_xfs_baseline label=$LABEL A=$A B=$B racers=$RACERS files=$FILES $(date -u +%FT%TZ) ==="
s=$(date +%s)
# the device A has MXFS mounted at /mnt/shared: the LUN the MXFS laps raced on
measure "$A" 20 "$OUT/dev.txt" '^DEV /dev/' "the MXFS device on $A" "awk '\$2==\"$MXMNT\" && \$3==\"mxfs\" {print \"DEV \" \$1}' /proc/mounts"
DEV=$(awk '/^DEV /{print $2; exit}' "$OUT/dev.txt")
[ "$(grep -c '^DEV ' "$OUT/dev.txt")" = 1 ] || { echo "ABORT: $A has more than one MXFS mount at $MXMNT: $(tr '\n' ' ' < "$OUT/dev.txt")"; echo "RESULT: ABORT label=$LABEL stage=device evidence=$OUT"; exit 2; }
echo "  INFO $A's MXFS device: $DEV"
for n in $B $A; do
    measure "$n" 75 "$OUT/umount_$n.txt" '^UMOUNT rc=' "the MXFS unmount on $n" "s=\$(date +%s%N); timeout 60 umount $MXMNT; rc=\$?; echo UMOUNT rc=\$rc ms=\$(( (\$(date +%s%N) - s) / 1000000 )) left=\$(grep -c ' $MXMNT mxfs ' /proc/mounts)"
    echo "  INFO $n $(cat "$OUT/umount_$n.txt")"
    grep -q '^UMOUNT rc=0 .* left=0$' "$OUT/umount_$n.txt" || { echo "ABORT: $n's MXFS unmount did not complete; nothing is formatted while a node may still use the LUN"; echo "RESULT: ABORT label=$LABEL stage=umount evidence=$OUT"; exit 2; }
done
measure "$A" 75 "$OUT/mkfs.txt" '^MKFS rc=' "mkfs.xfs on $A" "timeout 60 mkfs.xfs -f $DEV > /tmp/racexfs_mkfs.out 2>&1; rc=\$?; tail -3 /tmp/racexfs_mkfs.out; echo MKFS rc=\$rc"
grep -q '^MKFS rc=0$' "$OUT/mkfs.txt" || { echo "ABORT: mkfs.xfs failed on $A: $(tr '\n' ' ' < "$OUT/mkfs.txt" | cut -c1-240)"; echo "RESULT: ABORT label=$LABEL stage=mkfs evidence=$OUT"; exit 2; }
measure "$A" 45 "$OUT/mount.txt" '^MOUNT rc=' "the XFS mount on $A" "mkdir -p $XMNT && timeout 30 mount -t xfs $DEV $XMNT; rc=\$?; echo MOUNT rc=\$rc; xfs_info $XMNT | grep -oE 'agcount=[0-9]+|agsize=[0-9]+|isize=[0-9]+' | tr '\n' ' '; echo"
grep -q '^MOUNT rc=0$' "$OUT/mount.txt" || { echo "ABORT: the XFS mount failed on $A: $(tr '\n' ' ' < "$OUT/mount.txt")"; echo "RESULT: ABORT label=$LABEL stage=mount evidence=$OUT"; exit 2; }
geo=$(grep -v '^MOUNT' "$OUT/mount.txt" | tr -s ' ' | sed 's/ $//')
echo "  INFO native XFS on $DEV: $geo"
MK="RACEXFS-$LABEL"
rs 15 "$A" "echo '$MK' > /dev/kmsg" >/dev/null

measure "$A" 60 "$OUT/dirs.txt" '^r[0-9]+ ino=[0-9]+$' "the racer directories on $A" "mkdir -p $D && for r in \$(seq 1 $RACERS); do mkdir $D/r\$r; done && for r in \$(seq 1 $RACERS); do echo r\$r ino=\$(stat -c %i $D/r\$r); done"
ck "$RACERS racer directories created" "$(grep -c 'ino=' "$OUT/dirs.txt")" "$RACERS"

# the loop of tests/create_race_last_free_inode_2node.sh, unchanged but for its
# directory, so the two walls measure the same workload
rsx $XFS_LOOP_BOUND_S "$A" "cd $D || exit 3; s=\$(date +%s%N); \
for r in \$(seq 1 $RACERS); do ( i=0; f=0; mx=0; while [ \$i -lt $FILES ]; do i=\$((i+1)); t0=\${EPOCHREALTIME/./}; : 2>>r\$r.err > r\$r/f\$i || { f=\$((f+1)); echo \"RACER_FAIL r=\$r i=\$i\"; }; t1=\${EPOCHREALTIME/./}; [ \$((t1 - t0)) -gt \$mx ] && mx=\$((t1 - t0)); done; e=\$(date +%s%N); echo \"RACER_DONE r=\$r iters=\$i fails=\$f wall_ms=\$(( (e - s) / 1000000 )) max_us=\$mx\" ) & done; wait; \
echo ALL_DONE wall_ms=\$(( (\$(date +%s%N) - s) / 1000000 )); \
for r in \$(seq 1 $RACERS); do echo \"ERRS r=\$r \$(sort r\$r.err | uniq -c | tr '\n' ';')\"; done" > "$OUT/loop_$A.txt"
lrc=$?
[ "$lrc" = 124 ] || capture_require "$OUT/loop_$A.txt" '^ALL_DONE wall_ms=' "the racer loop on $A"
wall_ms=$(grep -ao 'ALL_DONE wall_ms=[0-9]*' "$OUT/loop_$A.txt" | cut -d= -f2)
done_n=$(grep -ac "RACER_DONE r=[0-9]* iters=$FILES " "$OUT/loop_$A.txt")
rfail=$(grep -ac 'RACER_FAIL' "$OUT/loop_$A.txt")
cmax_us=$(grep -ao 'RACER_DONE .* max_us=[0-9]*' "$OUT/loop_$A.txt" | grep -ao 'max_us=[0-9]*' | cut -d= -f2 | sort -n | tail -1)
measure "$A" 30 "$OUT/dmesg_$A.txt" '^DMESG_END$' "the kernel log on $A from the lap marker" "dmesg | sed -n '/$MK/,\$p' | grep -a 'XFS\|Internal error\|Corruption\|BUG:\|Oops\|blocked for more'; echo DMESG_END"
bad=$(grep -aic 'Internal error\|Corruption\|BUG:\|Oops\|blocked for more\|metadata I/O error' "$OUT/dmesg_$A.txt")
measure "$A" 75 "$OUT/umount_xfs.txt" '^UMOUNT rc=' "the XFS unmount on $A" "timeout 60 umount $XMNT; echo UMOUNT rc=\$? left=\$(grep -c ' $XMNT ' /proc/mounts)"
echo "  RACE-XFS $LABEL racers=$RACERS files=$FILES wall_ms=${wall_ms:-?} create_max_ms=$(( ${cmax_us:-0} / 1000 )) loop_rc=$lrc racer_fails=$rfail done=$done_n dev=$DEV $geo"
ck "every racer created all $FILES files" "$done_n" "$RACERS"
ck "no create returned an error" "$rfail" "0"
ck "the racers finished inside $XFS_LOOP_BOUND_S s" "$( [ -n "${wall_ms:-}" ] && [ "$wall_ms" -le $(( XFS_LOOP_BOUND_S * 1000 )) ] && echo 1 || echo 0)" "1"
ck "no XFS error, BUG, Oops or blocked task on $A" "$bad" "0"
ck "the XFS mount came off $A" "$(grep -c '^UMOUNT rc=0 left=0$' "$OUT/umount_xfs.txt")" "1"
echo "  INFO nothing is mounted at $MXMNT on $A or $B now; the next prep_cluster formats MXFS"
wall=$(( $(date +%s) - s ))
if [ $fails = 0 ]; then echo "RESULT: PASS label=$LABEL wall=${wall}s xfs_wall_ms=${wall_ms:-?} evidence=$OUT"; else echo "RESULT: FAIL label=$LABEL fails=$fails wall=${wall}s xfs_wall_ms=${wall_ms:-?} evidence=$OUT"; fi
exit $fails
