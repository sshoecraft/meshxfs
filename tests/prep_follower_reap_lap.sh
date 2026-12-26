#!/bin/bash
# prep_follower_reap_lap.sh — one lap of D-LAP-FOLLOWER-FILES-NEVER-REMOVED-FILL-LAB-NODE-ROOTS-AND-ABORT-LAPS,
# the prep's part: does a node prep remove the kernel-log follower files that rig laps leave in /root?
#
# Rig laps follow each node's /dev/kmsg into /root/<lap>.<label>.<pid>.kmsg (the follower writes its
# pid to <file>.pid when it starts) and copy what they grade into the host's evidence directory.  A lap
# killed outright runs no exit trap, most laps remove the file only on their normal path, and some
# never do, so the files stayed: on 2026-11-04 test30 and test32 were 100% full and every prep there
# failed copying mxfs.ko into /root.  tests/setup/prep_node.sh now removes every follower file whose
# .pid names no live process (MXFS_PREP_KEEP_FOLLOWERS=1 removes nothing: the control).
#
# SHAPE, on each node of the group, before one prep:
#   killed   a follower started as the laps start theirs, then SIGKILLed: <file> and <file>.pid stay
#            (a lap killed outright)
#   nopid    a follower started and killed, its .pid removed: <file> stays alone (an exit trap that
#            removes only the .pid)
#   live     a follower started and left running: <file> and <file>.pid of a live writer
# then the prep (run.sh prep_cluster, under its own 300 s budget), then each node's files read again.
#   EXPOSED  every node held the killed and nopid files before the prep
#   PASS     (KEEP unset) the killed and nopid files are gone, the live follower's file and .pid are
#            still there and its writer still runs, and the prep logged MXFS_PREP_FOLLOWERS for the node
#   FAIL     otherwise
#   With MXFS_PREP_KEEP_FOLLOWERS=1 the expectation is the defect: every file is still there (graded
#   'REPRODUCED' when they are, 'NOT-REPRODUCED' otherwise).
# Every follower this lap started is stopped and its files removed at the end, in both arms.
#
# Bounds (derived): the starts and reads are one ssh each, 30 s; the prep is run.sh's own budget
# (300 s in tests/suite/manifest; 30-60 s measured on a pair); caller bound 30 x 3 + 300 + 30 = 420 s.
#
# Usage: MXFS_GROUP=g2b MXFS_NODE_LIST=test15,test16 tests/prep_follower_reap_lap.sh <label>
#   Env: MXFS_CONFIG (2/net/mesh/direct), MXFS_PREP_KEEP_FOLLOWERS (unset: the fix; 1: the control),
#        MXFS_CONFIG_LOCK_WAIT_S (passed to run.sh)
# Exit 0 = the arm's expectation met (PASS, or REPRODUCED for the control), 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
GROUP=${MXFS_GROUP:?MXFS_GROUP}
IFS=, read -r -a NODES <<<"${MXFS_NODE_LIST:?MXFS_NODE_LIST}"
KEEP=${MXFS_PREP_KEEP_FOLLOWERS:-0}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_prepreap_$LABEL
mkdir -p "$OUT"
on() { timeout "$3" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }
B=/root/prepreap.$LABEL
echo "=== prep_follower_reap_lap label=$LABEL group=$GROUP nodes=${NODES[*]} config=$CONFIG keep=$KEEP out=$OUT $(date -u +%FT%TZ) ==="
# the state of the three files on a node: for each, whether the file and its .pid exist and whether
# the pid in the .pid runs
state() {
    on "$1" "for k in killed nopid live; do f=$B.\$k.kmsg; p=\$(cat \$f.pid 2>/dev/null); r=no; [ -n \"\$p\" ] && kill -0 \$p 2>/dev/null && r=yes; echo \"F \$k file=\$([ -e \$f ] && echo 1 || echo 0) pid=\$([ -e \$f.pid ] && echo 1 || echo 0) running=\$r\"; done" 30
}
cleanup() {
    for n in "${NODES[@]}"; do
        on "$n" "for k in killed nopid live; do f=$B.\$k.kmsg; p=\$(cat \$f.pid 2>/dev/null); [ -n \"\$p\" ] && kill \$p 2>/dev/null; rm -f \$f \$f.pid; done; echo CLEANED" 30 > /dev/null
    done
}
trap cleanup EXIT

# 1. the three followers on every node, started as the laps start theirs
for n in "${NODES[@]}"; do
    on "$n" "for k in killed nopid live; do f=$B.\$k.kmsg; rm -f \$f \$f.pid; nohup setsid sh -c 'echo \$\$ > '\$f'.pid; exec cat /dev/kmsg > '\$f > /dev/null 2>&1 < /dev/null & done; sleep 1; kill -KILL \$(cat $B.killed.kmsg.pid) \$(cat $B.nopid.kmsg.pid); sleep 0.5; rm -f $B.nopid.kmsg.pid; echo STARTED" 30 > "$OUT/${n}_start.txt"
    state "$n" > "$OUT/${n}_before.txt"
    sed "s/^/  $n before: /" "$OUT/${n}_before.txt"
done
exposed=1
for n in "${NODES[@]}"; do
    grep -q '^F killed file=1 pid=1 running=no$' "$OUT/${n}_before.txt" && grep -q '^F nopid file=1 pid=0 running=no$' "$OUT/${n}_before.txt" \
        && grep -q '^F live file=1 pid=1 running=yes$' "$OUT/${n}_before.txt" || exposed=0
done
[ "$exposed" = 1 ] || { echo "ABORT: the followers were not left as the lap needs them on every node"; echo "RESULT: label=$LABEL keep=$KEEP ABORT stage=setup evidence=$OUT"; exit 2; }
echo "EXPOSED: every node holds a killed follower's file and .pid, a file whose .pid was removed, and a live follower's"

# 2. the prep, under run.sh's own budget
MXFS_PREP_KEEP_FOLLOWERS=$KEEP MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-120)"
grep -a 'MXFS_PREP_FOLLOWERS' "$OUT/prep.log" | sed 's/^/  /'
[ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "ABORT: the prep did not report OK (rc=$prc)"; echo "RESULT: label=$LABEL keep=$KEEP ABORT stage=prep evidence=$OUT"; exit 2; }

# 3. what is left
ok=1; kept=1
for n in "${NODES[@]}"; do
    state "$n" > "$OUT/${n}_after.txt"
    sed "s/^/  $n after: /" "$OUT/${n}_after.txt"
    grep -q '^F killed file=0 pid=0 ' "$OUT/${n}_after.txt" && grep -q '^F nopid file=0 ' "$OUT/${n}_after.txt" || ok=0
    grep -q '^F live file=1 pid=1 running=yes$' "$OUT/${n}_after.txt" || ok=0
    grep -aq "PREP $n MXFS_PREP_FOLLOWERS " "$OUT/prep.log" || ok=0
    grep -q '^F killed file=1 pid=1 ' "$OUT/${n}_after.txt" && grep -q '^F nopid file=1 ' "$OUT/${n}_after.txt" || kept=0
done
if [ "$KEEP" = 1 ]; then
    if [ "$kept" = 1 ]; then
        echo "LAP prep_follower_reap REPRODUCED: with the cleanup off every node kept the dead followers' files through the prep"
        echo "RESULT: label=$LABEL keep=1 REPRODUCED evidence=$OUT"; exit 0
    fi
    echo "LAP prep_follower_reap NOT-REPRODUCED: with the cleanup off a dead follower's file was gone after the prep"
    echo "RESULT: label=$LABEL keep=1 NOT-REPRODUCED evidence=$OUT"; exit 1
fi
if [ "$ok" = 1 ]; then
    echo "LAP prep_follower_reap PASS: the prep removed every dead follower's files and left the live one running"
    echo "RESULT: label=$LABEL keep=0 PASS evidence=$OUT"; exit 0
fi
echo "LAP prep_follower_reap FAIL: a dead follower's file survived the prep, the live one was touched, or a node logged no MXFS_PREP_FOLLOWERS"
echo "RESULT: label=$LABEL keep=0 FAIL evidence=$OUT"; exit 1
