# harness/state.sh — where run output lives.  Sourced; defines variables only.
#
# A benchmark or integrity run writes per-host output: driver logs, per-run kernel logs, fio and
# mdtest results, qualification rows.  None of it is source, so none of it goes in the tree.  It
# goes in the XDG state directory, which on clyde is on the root NVMe and so off the 870 EVO under
# /mxfs, the drive the v-sata rows measure: a run must not write its own output to the device it
# is timing.  The LUN images are not run output; they stay on the drive under test.
#
#   STATE_ROOT      ${XDG_STATE_HOME:-~/.local/state}/mxfs
#   BENCH_STATE     the benchmark's output (CMPBENCH_STATE overrides): results/, results-qual/,
#                   results-dev/, results-<release>/, shakeout/
#   INTEGRITY_STATE the integrity suite's output (INTEGRITY_STATE overrides)
#
# harness/state.py gives Python readers the same answer.

STATE_ROOT="${XDG_STATE_HOME:-$HOME/.local/state}/mxfs"
BENCH_STATE="${CMPBENCH_STATE:-$STATE_ROOT/bench}"
INTEGRITY_STATE="${INTEGRITY_STATE:-$STATE_ROOT/integrity}"
