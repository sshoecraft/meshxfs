#!/bin/bash
#
# release_freeze_chain.sh <label> <srcversion> <lap queue log> ["<nodes> <row>" ...] — from the last
# laps on the build to be released to its integrity suite, unattended:
#
#   1. wait for QUEUE DONE in the lap queue's log; go on only if every lap of it passed;
#   2. the tree's mxfs.ko must be <srcversion>, and no source newer than it;
#   3. power every guest down, take the last build's four files out of dist/<VERSION>, build the
#      packages (scripts/release.sh) and check them against the tree (tools/dist_tree_check.sh);
#   4. power the build guests down and run the integrity rows one after another
#      (integrity/release_run.sh), largest cluster first: a failure there costs least when it comes
#      early.  A row that fails does not stop the next one.
#
# The rows default to both lock managers at 16, 8, 4 and 2 nodes.  A run counts only for the build it
# ran on, so nothing here is a verdict on the release: tools/release_status.py --gate gives that.
# Touch /mxfs/evidence/release_freeze_<label>.stop to end the chain before the next step or row.
#
# Launch detached: setsid nohup tests/release_freeze_chain.sh ... < /dev/null > /dev/null 2>&1 &
# Output: /mxfs/evidence/release_freeze_<label>.out: "FREEZE_STEP <name> ok|FAIL", the suite's own
# lines, and last "FREEZE_DONE".
#
set -u
LABEL=${1:?label} SV=${2:?srcversion of the build} QLOG=${3:?lap queue log}
shift 3
cd "$(dirname "$0")/.." || exit 2
E=/mxfs/evidence
V=$(cat VERSION)
OUT=$PWD/dist/$V
[ $# -gt 0 ] || set -- "16 mxfs-tcp" "16 mxfs-caw" "8 mxfs-tcp" "8 mxfs-caw" "4 mxfs-tcp" "4 mxfs-caw" "2 mxfs-tcp" "2 mxfs-caw"
exec >> "$E/release_freeze_$LABEL.out" 2>&1
say() { echo "FREEZE $(date -u +%FT%TZ) $*"; }
end() { say "$2"; echo "FREEZE_STEP $1 FAIL"; echo "FREEZE_DONE stopped at $1"; exit 1; }
halted() { [ -e .rig_halt ] || [ -e "$E/release_freeze_$LABEL.stop" ]; }
all_down() {
    local up
    up=$(timeout 30 virsh -c qemu:///system list --name | grep . | tr '\n' ' ')
    # shellcheck disable=SC2086  # the list is words
    [ -z "$up" ] || timeout 300 scripts/lab_power.sh down $up | tail -1
}

say "start version=$V srcversion=$SV after=$QLOG rows=$*"
until grep -q '^QUEUE DONE' "$QLOG" 2>/dev/null; do
    grep -q '^QUEUE \(ABORT\|HALT\)' "$QLOG" 2>/dev/null && end laps "the queue ended early: $(tail -1 "$QLOG")"
    halted && end laps "the rig is halted or the stop file is there"
    sleep 10
done
done_line=$(grep '^QUEUE DONE' "$QLOG" | tail -1)
laps=$(grep -o 'laps=[0-9]*' <<<"$done_line" | cut -d= -f2) pass=$(grep -o 'pass=[0-9]*' <<<"$done_line" | cut -d= -f2)
[ -n "$laps" ] && [ "$laps" = "$pass" ] || end laps "$done_line"
echo "FREEZE_STEP laps ok ($done_line)"

[ "$(modinfo -F srcversion mxfs.ko)" = "$SV" ] || end build "mxfs.ko is $(modinfo -F srcversion mxfs.ko), not $SV"
newer=$(find dlm xfs pal include mxfs_clayer compat Kbuild -newer mxfs.ko \( -name '*.[ch]' -o -name Kbuild \) | head -3)
[ -z "$newer" ] || end build "source newer than mxfs.ko: $newer"
halted && end build "the rig is halted or the stop file is there"
all_down
rm -f -- "$OUT/SHA256SUMS" "$OUT/mxfs-$V-1.el9.x86_64.rpm" "$OUT/mxfs_${V}_amd64.deb" "$OUT/pve-storage-mxfs_${V}_all.deb"
scripts/release.sh > "$E/release_build/build_${V}_$LABEL.log" 2>&1 < /dev/null || end packages "see release_build/build_${V}_$LABEL.log"
tools/dist_tree_check.sh "$V" || end packages "dist/$V is not this tree's source"
echo "FREEZE_STEP packages ok"
all_down

for r in "$@"; do
    halted && end integrity "stopped before $r"
    # shellcheck disable=SC2086  # "<nodes> <row>" is two words
    set -- $r
    integrity/release_run.sh --nodes "$1" --row "$2" < /dev/null
    echo "FREEZE_STEP integrity $1 $2 rc=$?"
done
python3 integrity/release_gate.py | grep -v ' PASS \| UNSUPPORTED '
echo "FREEZE_DONE"
