#!/bin/bash
# lap_console_gate.sh <console> — gate a lap-queue line on an EARLIER lap of the
# same queue having measured something.
#
# Exit 0 when <console> (a lap queue's /mxfs/evidence/lapq_<label>_<n>.console)
# holds a 'RESULT: <word>' line whose word is not ABORT: that lap got past its
# harness stages and printed a verdict (PASS, FAIL, VACUOUS, INVALID, ...).
# Otherwise print 'RESULT: VOID ...' naming why and exit 3.
#
# Use it as the head of a queue line, joined with '&&':
#   450 tests/lap_console_gate.sh /mxfs/evidence/lapq_bmf2_3.console && MXFS_EXTRA_MODARGS=... ./run.sh ...
# so a queue whose first measured lap is also the harness's dry run spends no rig
# time on the rest when that lap aborted (lapq_bmf1 ran four preps and four laps,
# 8060 s of budget, on a harness that aborted every lap at its first capture).
# The lap queue has no stop-on-failure directive; this is that, per line.
#
# lap_console_gate.sh <console> <ERE>: the RESULT line must also match <ERE>
# (grep -E).  For a smoke lap whose non-ABORT verdict is not enough: an old
# release's first row (scripts/release_module_build.sh) can print VACUOUS or
# FAIL-OTHER with run_rc=1 because the old module never mounted, and the rest of
# a 4-hour queue must not run on that.  e.g.
#   '^RESULT: (NOT-REPRODUCED|FAIL-OTHER|REPRODUCED) .*run_rc=0 '
set -u
CON=${1:?usage: lap_console_gate.sh <console> [<ERE the RESULT line must match>]}
WANT=${2:-}
if [ ! -f "$CON" ]; then
    echo "RESULT: VOID gate=$CON (no such console: the lap it gates on never ran)"
    exit 3
fi
r=$(grep -a '^RESULT: ' "$CON" | tail -1)
if [ -z "$r" ]; then
    echo "RESULT: VOID gate=$CON (the lap it gates on printed no RESULT line)"
    exit 3
fi
w=$(awk '{print $2}' <<<"$r")
if [ "$w" = ABORT ]; then
    echo "RESULT: VOID gate=$CON (the lap it gates on aborted: ${r:0:200})"
    exit 3
fi
if [ -n "$WANT" ] && ! grep -qE -- "$WANT" <<<"$r"; then
    echo "RESULT: VOID gate=$CON (the lap it gates on did not show [$WANT]: ${r:0:300})"
    exit 3
fi
echo "GATE OPEN $CON: ${r:0:200}"
exit 0
