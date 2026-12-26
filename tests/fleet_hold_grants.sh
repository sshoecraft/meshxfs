#!/bin/bash
# fleet_hold_grants.sh — make every node of the pair hold a cluster lock grant on (at least) a fixed
# number of inodes of the mounted mxfs, so that the next step (a volume check's clean unmount) runs
# the many-grant case.  A clean unmount's cost depends on how many grants the node still holds: its
# release-all writes one ledger record per grant and its peer, the master of half of them, commits
# them.  A node keeps a grant on every inode it touched that still exists, so after
# tests/tree_walk_stacks_lap.sh the count is whatever its time-bounded rm left: 2 to 29,204 entries
# in lapq_gbd10w4, where f1 alone, at ~29,000 grants a node, reached the case.
#
# Usage: tests/fleet_hold_grants.sh <nodes-csv> [outfile] [floor=0] [mountpoint=/mnt/shared]
#   nodes-csv is the lap's node list ("$MXFS_NODE_LIST" in a lap queue); the first is A.
#   floor > 0: when the mount holds fewer entries than <floor>, A first creates the difference as
#   empty files under <mountpoint>/hold_grants/dNNN/ (1,000 a directory), so every node then holds
#   max(entries left, floor) grants.  0 = stat what is there.
# Then every node stats every entry of the mount, in parallel.
#
# OWN=1: no file is shared.  Every node touches <floor> files of its own under <mountpoint>/hold_grants/own_<node>/
# (made on the first run), all nodes at once, so each holds that many exclusive grants no other node has, on ledger
# pages spread over the whole cluster: what a load of each node's own trees leaves behind (16 nodes after the
# integrity suite's devtree: about 1,500 grants a node under other masters).  entries is then the node's own count.
# Output, one line per node:
#   <node> rc=<ssh rc> HOLD entries=<n> stat_errors=<n> ms=<wall> mounted=<0|1>
# preceded by A's 'CREATE before=<n> created=<n> rc=<rc> ms=<wall>' when a floor was given, then
# 'RESULT: PASS nodes=<n> entries=<n>' when every node answered rc 0 mounted with entries >= floor
# (and > 0) and no stat failed, else 'RESULT: FAIL ...' and exit 1.
#
# Budget: the tree walk's own count of 83,411 entries over the peer's tree took 23.8 s after a cache
# drop (lapq_gbd8w4_5.console), and lapq_gbd10w4 f1's stat of 29,204 entries 68 s on each node; so
# each node's stat ssh is bounded at 150 s.  The create (at most <floor> empty files on one node,
# the untar's ~185 files a second giving ~160 s for 30,000) is bounded at 300 s.  Queue line: 480 s.
# Host safety: no pgrep -f / ps; every ssh bounded; per-node rc and output files.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
NODES=${1:?nodes-csv}; OUTF=${2:-}; FLOOR=${3:-0}; MNT=${4:-/mnt/shared}
case "$FLOOR" in ''|*[!0-9]*) echo "RESULT: FAIL floor must be a count: [$FLOOR]"; exit 2 ;; esac
case "${OWN:=0}" in 0|1) ;; *) echo "RESULT: FAIL OWN is 0 or 1: [$OWN]"; exit 2 ;; esac
[ "$OWN" = 0 ] || [ "$FLOOR" -gt 0 ] || { echo "RESULT: FAIL OWN=1 needs a floor, the files a node touches"; exit 2; }
SSH=tools/mxfs_sshpass.sh
D=$(mktemp -d)
NL=$(printf '%s\n' "$NODES" | tr ',' ' ')
A=$(printf '%s\n' $NL | head -1)
ISMX="m=\$(awk '\$2==\"$MNT\" && \$3==\"mxfs\"' /proc/mounts | grep -c .)"
if [ "$FLOOR" -gt 0 ] && [ "$OWN" = 0 ]; then
    # A: count, then create the shortfall, 1,000 empty files a directory
    CR="$ISMX; [ \"\$m\" = 1 ] || { echo CREATE before=0 created=0 rc=9 ms=0; exit 0; }; \
t0=\$(date +%s%N); b=\$(find $MNT -xdev 2>/dev/null | wc -l); need=\$(( $FLOOR - b )); c=0; rc=0; \
if [ \$need -gt 0 ]; then mkdir -p $MNT/hold_grants || rc=1; k=0; \
while [ \$c -lt \$need ] && [ \$rc = 0 ]; do n=\$(( need - c )); [ \$n -gt 1000 ] && n=1000; \
dd=$MNT/hold_grants/d\$k; mkdir -p \$dd && ( cd \$dd && seq -f 'f%.0f' 1 \$n | xargs touch ) || rc=1; \
c=\$(( c + n )); k=\$(( k + 1 )); done; sync; fi; \
echo CREATE before=\$b created=\$c rc=\$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))"
    timeout 300 $SSH "$A" "$CR" > "$D/create" 2>/dev/null; crc=$?
    cl=$(grep -a '^CREATE ' "$D/create" | tail -1)
    echo "$A rc=$crc ${cl:-CREATE no-answer}" > "$D/create.txt"
fi
# The stat runs bounded ON THE NODE as well (find 20 s + stat 120 s, inside the client's 150 s), and
# a step its bound ended prints stat_errors=timeout, which grades FAIL.  Bounded on the ssh client
# alone, a stat that overran left find|xargs stat running in the mount after the client gave up, and
# the next step's unmount met it: lapq_gbd15w4 q1, c1 and a2 ('test28 rc=124 HOLD no-answer', then
# the volume check's 'UMOUNT rc=32 us=5643 mounted_after=1').  GNU timeout without --foreground
# signals the command's whole process group, so xargs's stat children end with it.
HL=/root/fleet_hold_grants.list
CMD="$ISMX; \
if [ \"\$m\" = 1 ]; then t0=\$(date +%s%N); \
timeout -k 3 20 find $MNT -xdev 2>/dev/null > $HL; frc=\$?; n=\$(wc -l < $HL); \
timeout -k 3 120 xargs -d '\n' -r stat -c %i < $HL 2> $HL.err > /dev/null; xrc=\$?; \
e=\$(grep -c . $HL.err); { [ \$frc = 124 ] || [ \$frc = 137 ] || [ \$xrc = 124 ] || [ \$xrc = 137 ]; } && e=timeout; \
rm -f $HL $HL.err; \
t1=\$(date +%s%N); echo HOLD entries=\$n stat_errors=\$e ms=\$(( (t1 - t0) / 1000000 )) mounted=1 find_rc=\$frc stat_rc=\$xrc; \
else echo HOLD entries=0 stat_errors=0 ms=0 mounted=0; fi"
if [ "$OWN" = 1 ]; then
    CMD="$ISMX; \
if [ \"\$m\" = 1 ]; then t0=\$(date +%s%N); o=$MNT/hold_grants/own_\$(hostname -s); c=0; k=0; rc=0; mkdir -p \$o || rc=1; \
while [ \$c -lt $FLOOR ] && [ \$rc = 0 ]; do n=\$(( $FLOOR - c )); [ \$n -gt 1000 ] && n=1000; \
mkdir -p \$o/d\$k && ( cd \$o/d\$k && seq -f 'f%.0f' 1 \$n | timeout -k 3 120 xargs touch ) || rc=1; \
c=\$(( c + n )); k=\$(( k + 1 )); done; [ \$rc = 0 ] || c=0; \
echo HOLD entries=\$c stat_errors=\$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 )) mounted=1 own=1; \
else echo HOLD entries=0 stat_errors=0 ms=0 mounted=0; fi"
fi
for n in $NL; do
    ( timeout 150 $SSH "$n" "$CMD" > "$D/t.$n" 2>/dev/null; echo $? > "$D/rc.$n" ) &
done
wait
ok=1; nn=0; ent=0
[ -f "$D/create.txt" ] && cat "$D/create.txt" > "$D/hold.txt"
[ -f "$D/create.txt" ] && ! grep -q 'rc=0 CREATE .* rc=0 ' "$D/create.txt" && ok=0
for n in $NL; do
    nn=$((nn + 1))
    rc=$(cat "$D/rc.$n" 2>/dev/null || echo none)
    l=$(grep -a '^HOLD ' "$D/t.$n" | tail -1)
    echo "$n rc=$rc ${l:-HOLD no-answer}" >> "$D/hold.txt"
    e=$(printf '%s\n' "$l" | sed -n 's/.* entries=\([0-9]*\) .*/\1/p'); e=${e:-0}
    se=$(printf '%s\n' "$l" | sed -n 's/.* stat_errors=\([0-9]*\) .*/\1/p'); se=${se:-1}
    ent=$e
    case "$rc:$l" in
        0:*mounted=1*) [ "$e" -gt 0 ] && [ "$e" -ge "$FLOOR" ] && [ "$se" = 0 ] || ok=0 ;;
        *) ok=0 ;;
    esac
done
[ -n "$OUTF" ] && cp "$D/hold.txt" "$OUTF"
cat "$D/hold.txt"
if [ "$ok" = 1 ]; then
    echo "RESULT: PASS nodes=$nn entries=$ent floor=$FLOOR"
    exit 0
fi
echo "RESULT: FAIL nodes=$nn floor=$FLOOR (a node did not answer rc 0 mounted with entries >= floor and no stat error, or the create failed)"
exit 1
