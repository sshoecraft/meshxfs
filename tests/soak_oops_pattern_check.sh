#!/bin/bash
# soak_oops_pattern_check.sh -- does the soak's kernel-log fault pattern count a real oops and
# only a real oops?  (D-SOAK-DMESG-PATTERN-OOPS-MATCHES-LOOPS-FIELD-FALSE-FAIL)
#
# The 0.90.131 board failed 8/disk/caw/mpath soak on one kernel line, a create's iget that retried
# and succeeded: "mxfs: P-IGET-CREATE-RETRIED ino=532515 loops=14 ms=29 rc=0 comm=cp".  soak
# (tests/suite/soak.sh) greps its window case-insensitively, and an unanchored "Oops" matches
# "loops".  The fix anchors it as a word (\bOops\b), there and in the directed tests' fault counts.
#
# This replays soak's own window extraction (everything after its marker) and grep on the kernel
# log the failing row recorded, with the pattern as shipped in tests/suite/soak.sh and with
# "Oops" unanchored (the control), and grades every directed test's pattern on the same probe line
# and on a real oops (the DRBD rig node's NULL dereference, captured by netconsole):
#   PASS   the shipped soak pattern finds 0 lines in the recorded window, the control finds the
#          probe line, and every pattern counts the real oops line and not the probe line
#   FAIL   otherwise
# Reads only files already in the tree; no node, no device.  Bound: a second.
#
# Usage: tests/soak_oops_pattern_check.sh
# Exit: 0 PASS, 1 FAIL, 2 an input is missing.
set -u
cd "$(dirname "$0")/.." || exit 2
LOG=/mxfs/evidence/run_node_responsive_20261019T221217Z-g8b/kernlog_test21.gz
MARK=MXFS_SOAK_1792449289_17397
NC=/mxfs/evidence/netconsole.log
[ -r "$LOG" ] && [ -r "$NC" ] || { echo "RESULT: ABORT missing $LOG or $NC"; exit 2; }
NEW=$(sed -n "s/^DPAT='\(.*\)'$/\1/p" tests/suite/soak.sh)
[ -n "$NEW" ] || { echo "RESULT: ABORT no DPAT= line in tests/suite/soak.sh"; exit 2; }
OLD=${NEW//\\bOops\\b/Oops}
[ "$OLD" != "$NEW" ] || { echo "RESULT: ABORT the shipped pattern has no \\bOops\\b to unanchor"; exit 2; }
win=$(zcat "$LOG" | awk -v m="$MARK" 'f{print} $0 ~ m{f=1}')
nwin=$(printf '%s\n' "$win" | grep -c .)
[ "$nwin" -gt 0 ] || { echo "RESULT: ABORT no window after $MARK in $LOG"; exit 2; }
probe=$(printf '%s\n' "$win" | grep -m1 'P-IGET-CREATE-RETRIED ino=532515')
oops=$(sed -n '96140,96215p' "$NC" | grep -m1 'Oops: 0000')
[ -n "$probe" ] && [ -n "$oops" ] || { echo "RESULT: ABORT the probe line or the real oops line is missing"; exit 2; }
fail=""
n_new=$(printf '%s\n' "$win" | grep -ciE "$NEW")
n_old=$(printf '%s\n' "$win" | grep -ciE "$OLD")
echo "soak window: $nwin lines after $MARK; shipped pattern hits=$n_new; unanchored control hits=$n_old"
printf '%s\n' "$win" | grep -iE "$OLD" | head -3 | sed 's/^/  control hit: /'
[ "$n_new" = 0 ] || fail="$fail shipped soak pattern hits=$n_new;"
[ "$n_old" -ge 1 ] || fail="$fail the control did not reproduce the false hit;"
check() {  # <label> <grep flags> <pattern>
    local p o
    p=$(printf '%s\n' "$probe" | grep -c "$2" -- "$3")
    o=$(printf '%s\n' "$oops" | grep -c "$2" -- "$3")
    echo "$1: probe line=$p real oops=$o"
    [ "$p" = 0 ] || fail="$fail $1 counts the probe line;"
    [ "$o" = 1 ] || fail="$fail $1 misses the real oops;"
}
check soak.sh -iE "$NEW"
check "caw_samenode_selftest/d513/relgate/pr_unregister" -iE 'kernel BUG|BUG:|\bOops\b|general protection|Call Trace'
check fua_deadline_lap -iE 'shutting down filesystem|Corruption of in-memory|xfs_do_force_shutdown|BUG:|\bOops\b|WARNING: CPU'
check tcp2_characterize -iE 'shutdown|corruption|EFSBADCRC|EFSCORRUPTED|BUG:|\bOops\b|call trace|DLM AG lock failed|trans_cancel'
check agmeta_shutdown_retire -i 'corruption\|BUG:\|\bOops\b\|Internal error\|shutting down'
if [ -n "$fail" ]; then echo "RESULT: FAIL$fail"; exit 1; fi
echo "RESULT: PASS"
exit 0
