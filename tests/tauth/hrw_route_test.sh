#!/bin/bash
# tests/tauth/hrw_route_test.sh — build and run hrw_route_test.c (with dl_page_master_hrw a member
# leaving the view re-homes only the resources it mastered, a member joining takes about 1/n, and
# every member routes alike; the modulo control's re-homed share is printed beside it; see the
# test's header).
#
# The shared objects are compiled from clean into a scratch directory (tests/tauth/shared_objs.sh),
# and the binary is linked and run there, so the tree's own files stay as they were.  The log goes
# to /mxfs/evidence/hrw_route/run_<UTC>.log.
#
# Budget: pure routing, no ledger and no I/O: 20000 resources routed over 14 views, a few ms each
# on this host, plus the ~9 s clean compile of the shared objects.  Bounded at 20 s for the run
# itself.  A run that overruns is a FAIL (rc 124), never re-run with a larger bound.
#
# Exit: the test's own (0 every check passed, 1 a check failed), 2 the build failed, 124 the bound
# expired.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
BIN=$(mktemp -d /tmp/mxfs_tauth_hrw.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -c \
   -o "$BIN/hrw_route_test.o" hrw_route_test.c || { echo "RESULT ABORT: compile"; exit 2; }
# shellcheck disable=SC2086
cc -O2 -g -std=gnu11 -Wall -Wextra -Werror -o "$BIN/hrw_route_test" \
   "$BIN/hrw_route_test.o" $objs -lpthread || { echo "RESULT ABORT: link"; exit 2; }
mkdir -p /mxfs/evidence/hrw_route
log=/mxfs/evidence/hrw_route/run_$(date -u +%Y%m%dT%H%M%SZ).log
timeout 20 "$BIN/hrw_route_test" > "$log" 2>&1
rc=$?
grep -aE 'INFO|PASS|FAIL|RESULT' "$log" | cut -c1-260
echo "rc=$rc log=/mxfs/evidence/hrw_route/$(basename "$log")"
exit $rc
