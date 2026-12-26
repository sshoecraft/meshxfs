#!/bin/bash
# tests/rig_lane_export_check.sh — check that scripts/rig_lane.sh sets an
# `export NAME="a b"` queue line the way the shell would
# (D-RIG-LANE-EXPORT-KEEPS-THE-VALUES-QUOTES-SO-QUOTED-TEST-ENV-BREAKS-ROWS).
#
# The queue exports MXFS_TEST_ENV exactly as lane prsrwriterb5 did, and its step
# passes it through `env ${MXFS_TEST_ENV:-}` as run.sh does for a row
# (run.sh:1699), so the row's two variables are read where a row would read
# them.  Three more exports show what is kept: a single-quoted value, a bare
# one, and a value with quotes inside it (left as written).  A line naming a
# configuration no rig has (9/net/mesh/lqtest) makes the lane hold it, so the
# summary shows whether the quoted MXFS_CONFIG_LOCK_WAIT_S made the hold shared.
# Nothing touches the rig: the lane holds only /tmp/mxfs_lane.9-net-mesh-lqtest.lock.
#
# Two lanes, one after the other: LANE_EXPORT_UNQUOTE=0 (the control, the
# defect's two variables expected) and the default (the fix).
# Caller bound: 30 s (two lanes of two echo steps).
set -u
cd "$(dirname "$0")/.." || exit 2
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
Q=/mxfs/evidence/lanecheck_$STAMP.queue
cat > "$Q" <<'EOF'
export MXFS_CONFIG_LOCK_WAIT_S="5"
export MXFS_TEST_ENV="PF_THAW_AFTER_RECOVERY=60 PF_FREEZE_WRITER=8"
export LQ_SINGLE='c d'
export LQ_PLAIN=e
export LQ_INNER="f" "g"
echo run.sh 9/net/mesh/lqtest names a configuration no rig has, so the lane holds its lock and nothing else
env ${MXFS_TEST_ENV:-} bash -c 'echo "ENVCHECK thaw=[${PF_THAW_AFTER_RECOVERY:-}] writer=[${PF_FREEZE_WRITER:-}] single=[$LQ_SINGLE] plain=[$LQ_PLAIN] inner=[$LQ_INNER]"'
EOF
unset MXFS_TEST_ENV LQ_SINGLE LQ_PLAIN LQ_INNER LANE_EXPORT_UNQUOTE
bad=0
lane() {  # <arm label> <LANE_EXPORT_UNQUOTE> <want ENVCHECK line> <want shared 1|0>
    local name=lqx${STAMP}$1 d got shared
    LANE_EXPORT_UNQUOTE=$2 scripts/rig_lane.sh "$name" "$Q" < /dev/null > /dev/null 2>&1
    d=$(ls -d /mxfs/evidence/lanes/${name}_* 2>/dev/null | tail -1)
    [ -n "$d" ] || { echo "  FAIL $1: the lane left no directory"; bad=$((bad+1)); return; }
    got=$(grep -a '^ENVCHECK ' "$d/step2.log" 2>/dev/null)
    shared=$(grep -ac 'holds configuration 9/net/mesh/lqtest shared' "$d/summary.log")
    if [ "$got" = "$3" ] && [ "$shared" = "$4" ]; then
        echo "  ok   $1 (LANE_EXPORT_UNQUOTE=$2): $got; shared hold=$shared ($d)"
    else
        echo "  FAIL $1 (LANE_EXPORT_UNQUOTE=$2): got '$got' shared=$shared, wanted '$3' shared=$4 ($d)"
        bad=$((bad+1))
    fi
}
lane c 0 'ENVCHECK thaw=[] writer=[8"] single=['"'"'c d'"'"'] plain=[e] inner=["f" "g"]' 0
lane f 1 'ENVCHECK thaw=[60] writer=[8] single=[c d] plain=[e] inner=["f" "g"]' 1
if [ "$bad" = 0 ]; then echo "RESULT: PASS rig_lane_export_check queue=$Q"
else echo "RESULT: FAIL rig_lane_export_check failed=$bad queue=$Q"; exit 1; fi
