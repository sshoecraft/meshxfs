#!/bin/bash
# marker_params_lap.sh -- one lap of
# D-RUN-SH-MARKER-NEVER-READS-LOADED-PARAMS-SO-ROWS-SKIP-PREP-ON-LEFTOVER-KNOBS,
# on a rig pair, where the defect lives.
#
# run.sh's filtered run reuses a formed cluster when its marker matches
# (marker_matches), and the live half of that match (marker_live_ok) read only
# each node's srcversion and whether the mount was up, never the module
# parameters the node runs; so after a row left a knob written on a node, every
# later filtered row skipped prep on a cluster other than the one prepped.  The
# fix records each node's writable parameters in the marker at prep and has
# marker_live_ok compare them live, so the row refuses instead.
#
# The lap, from this tree's run.sh at CONFIG on GROUP:
#   1. ./run.sh prep_cluster (a fresh marker from this tree);
#   2. a filtered row (precond_readiness) on the untouched pair: it must reuse
#      the cluster ('skipping prep'), or the fix refuses a cluster nothing
#      changed and the lap ABORTs -- this is what proves no parameter moves by
#      itself between prep and a row;
#   3. writes watch_ino on the second node, the knob tests/suite/crash_consistency.sh,
#      dir_reuse_coherency.sh and fence_during_write.sh arm and never restore,
#      and reads it back (EXPOSED when it differs from the prepped value);
#   4. the same filtered row again;
#   5. restores watch_ino.
#
#   PASS     step 4 refused the cluster, naming watch_ino on that node
#   FAIL     step 4 printed 'skipping prep' and ran on the leftover knob
#   ABORT    the prep failed, step 2 did not reuse the cluster, the knob did not
#            take, step 4 gave neither answer, or the lap overran its bound
#
# The control is MXFS_MARKER_PARAMS=0 in this lap's environment, passed to
# run.sh: marker_live_ok then matches on srcversion and mount alone, the
# pre-fix code, on the same source.
#
# Bound, derived from the precheck on g2 (2026-10-23, 2/net/mesh/direct): the
# whole lap took 82-89 s (prep_cluster 29-35 s, each filtered precond_readiness
# run 22 s from run.sh's start to its verdict), so 2x the lap, 178 s; each step
# also stops at 2x its own measure: prep 88 s (38-58 s measured on the same rig
# by tests/live_holder_shard_lap.sh, whose bound this is), each row 44 s, each
# knob write 10 s.  An overrun is an ABORT, never a reason to raise it.  The
# group's power-up before the prep has its own 102 s bound and is not inside the
# 178 s (step 0 below): a caller's bound is 280 s.
#
# Usage: tests/marker_params_lap.sh <label> [config=2/net/mesh/direct] [group=g2]
#        MXFS_MARKER_PARAMS=0 tests/marker_params_lap.sh <label> ...   (control)
#        MKP_POWER_FIRST=0 leaves the pair's power-up inside the prep's bound
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
LABEL=${1:?label}; CONFIG=${2:-2/net/mesh/direct}; GROUP=${3:-g2}
HERE="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
. "$HERE/tools/mxfs_lab.sh"
SSH="$HERE/tools/mxfs_sshpass.sh"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_markerparams_$LABEL
mkdir -p "$OUT"
exec > >(tee -a "$OUT/lap.log") 2>&1
cd "$HERE" || exit 2
T0=$(date +%s); BOUND=178
left() { echo $(( BOUND - ($(date +%s) - T0) )); }
abort() { echo "LAP marker_params ABORT label=$LABEL: $*"; exit 2; }

echo "LAP marker_params start $(date -u +%FT%TZ) config=$CONFIG group=$GROUP tree=$HERE MXFS_MARKER_PARAMS=${MXFS_MARKER_PARAMS:-unset} out=$OUT"
NODE=$(lab_group "$GROUP" 2>/dev/null | awk '{print $2}')
[ -n "$NODE" ] || abort "group $GROUP has no second node in the lab file"
knob() {  # knob <value|''>: write watch_ino on NODE when a value is given; print what it reads
    timeout 10 "$SSH" "$(lab_addr "$NODE")" "${1:+echo $1 > /sys/module/mxfs/parameters/watch_ino; }cat /sys/module/mxfs/parameters/watch_ino" \
        </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$' | tail -1
}

# 0. the pair is up before the bounded prep.  The prep's 88 s is twice a prep
# measured on nodes already up, but run.sh powers off nodes up inside it, so a lap
# that starts with its pair off spends its own power-up inside that bound (14-77 s
# measured on 2026-11-04; D-LAP-PREP-BOUNDS-OMIT-THEIR-NODES-POWER-UP).  The lap
# powers the group up first under a bound of its own, 102 s (twice the 51 s worst
# group power-up of the 2026-10-24 lanes, as tests/live_holder_shard_lap.sh does);
# nodes already up return at once, and the lap's 178 s starts after it, so a
# caller bounds the lap at 102 + 178 = 280 s.  EXPOSED-OFF names the nodes that
# were off when the lap started.  MKP_POWER_FIRST=0 leaves the power-up to run.sh
# inside the prep's bound, as before: the control.  The host power lock another
# lane's power-up holds is waited out by lab_power.sh (at most its BOOT_S, 240 s)
# and recorded, and lap_wait_bounded takes that wait out of the 102 s
# (D-LAB-POWER-HOST-LOCK-WAIT-COUNTED-AGAINST-LAP-POWER-UP-BOUNDS).
off=""
for n in $(lab_group "$GROUP" 2>/dev/null); do
    st=$(timeout 15 virsh -c qemu:///system domstate "$n" 2>/dev/null | head -1)
    [ "$st" = running ] || off="$off $n"
done
[ -n "$off" ] && echo "EXPOSED-OFF: members powered off at the lap's start:$off"
if [ "${MKP_POWER_FIRST:-1}" != 0 ]; then
    . tests/lib/lap_wait_bound.sh
    lap_wait_bounded 102 $((102 + 240)) "$OUT/power_up.waits" scripts/lab_power.sh up "group:$GROUP" </dev/null > "$OUT/power_up.log" 2>&1
    urc=$?
    echo "STAGE power-up rc=$urc wall=$(( $(date +%s) - T0 ))s waited=$(lap_wait_total "$OUT/power_up.waits")s $(tail -1 "$OUT/power_up.log" | cut -c1-140)"
    [ "$urc" = 0 ] || abort "power-up of group $GROUP rc=$urc ($OUT/power_up.log)"
    T0=$(date +%s)
fi

MXFS_FORCE_PREP=1 timeout -k 10 88 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster </dev/null > "$OUT/prep.log" 2>&1
rc=$?
echo "STAGE prep rc=$rc wall=$(( $(date +%s) - T0 ))s $(grep -am1 'prep OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
# MKP_PREP_ONLY=1 grades that first prep alone and ends there, for the A/B of
# D-LAP-PREP-BOUNDS-OMIT-THEIR-NODES-POWER-UP (MKP_POWER_FIRST=0 the control):
# EXPOSED-OFF above is the exposure; 'LAP mkp_prep PASS' when the prep returned 0
# inside its 88 s, 'LAP mkp_prep FAIL' when it did not (rc 124: it overran).
if [ "${MKP_PREP_ONLY:-0}" = 1 ]; then
    if [ "$rc" = 0 ] && grep -aq '^=== prep_cluster OK ' "$OUT/prep.log"; then
        echo "LAP mkp_prep PASS: prep_cluster returned 0 inside its 88 s bound (power_first=${MKP_POWER_FIRST:-1}, evidence $OUT/prep.log)"
        exit 0
    fi
    echo "LAP mkp_prep FAIL: prep_cluster rc=$rc inside its 88 s bound (124 = it overran; power_first=${MKP_POWER_FIRST:-1}, evidence $OUT/prep.log)"
    exit 1
fi
[ "$rc" = 124 ] && abort "prep_cluster overran its 88 s bound"
grep -aq '^=== prep_cluster OK ' "$OUT/prep.log" || abort "prep_cluster did not pass (rc=$rc, $OUT/prep.log)"

timeout -k 10 44 ./run.sh "$CONFIG" --group "$GROUP" precond_readiness </dev/null > "$OUT/row1.log" 2>&1
rc=$?
grep -aq 'skipping prep' "$OUT/row1.log" \
    || abort "the untouched pair was not reused (rc=$rc): $(grep -a 'marker stale\|ERROR' "$OUT/row1.log" | head -3 | tr '\n' ' ')"
echo "STEP untouched pair reused: $(grep -a 'skipping prep' "$OUT/row1.log")"

prepped=$(knob "")
[ -n "$prepped" ] || abort "watch_ino unreadable on $NODE"
want=$(( prepped + 4242 ))
got=$(knob "$want")
[ "$got" = "$want" ] || abort "watch_ino on $NODE read '$got' after writing $want"
echo "EXPOSED: watch_ino on $NODE is $got, prepped $prepped"

timeout -k 10 44 ./run.sh "$CONFIG" --group "$GROUP" precond_readiness </dev/null > "$OUT/row2.log" 2>&1
rc2=$?
restored=$(knob "$prepped")
echo "STEP watch_ino restored on $NODE: $restored"
[ "$rc2" = 124 ] && abort "the second filtered row overran its 44 s bound"
[ "$(left)" -lt 0 ] && abort "the lap overran its ${BOUND} s bound"
if grep -aq 'skipping prep' "$OUT/row2.log"; then
    echo "LAP marker_params FAIL label=$LABEL: the row reused the cluster with watch_ino=$want on $NODE ($(grep -a 'skipping prep' "$OUT/row2.log"))"
    exit 1
fi
if grep -aq "marker stale: $NODE runs module parameters" "$OUT/row2.log" && grep -aq "live: *watch_ino=$want" "$OUT/row2.log"; then
    echo "LAP marker_params PASS label=$LABEL: the row refused the cluster: $(grep -a 'marker stale\|live: *watch_ino' "$OUT/row2.log" | tr -s ' ' | tr '\n' ' ')"
    exit 0
fi
abort "the second row neither reused nor refused naming watch_ino (rc=$rc2): $(tail -3 "$OUT/row2.log" | tr '\n' ' ')"
