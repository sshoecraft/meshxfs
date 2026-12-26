#!/bin/bash
# tests/tauth/memb_cb_view_test.sh — build and run memb_cb_view_test.c (a join and a leave installed
# by two threads, the join's membership callback held until after the leave: the member count the
# callback reads is one both times, so the mount is marked "ever multi" only from the lock
# manager's own record of an installed view of two or more; see the test's header and
# D-TCP-MEMBERSHIP-CB-JOIN-LEAVE-RACE-LEAVES-EVER-MULTI-UNSET).
#
# The shared objects are compiled from clean into a scratch directory (tests/tauth/shared_objs.sh),
# and the binary is linked and run there, so the tree's own files stay as they were.  The log goes
# to /mxfs/evidence/memb_cb_view/run_<UTC>.log.
#
# Budget: the test sleeps once, for its 300 ms hold; everything else is three contexts with empty
# lock tables.  The clean compile of the shared objects is the bulk of the wall (dlm.c).  The run
# itself is bounded at 30 s.  A run that overruns is a FAIL (rc 124), never re-run with a larger
# bound.
#
# Exit: the test's own (0 every check passed, 1 a check failed, 3 VACUOUS: the forced order was not
# reached), 2 the build failed, 124 the bound expired.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
BIN=$(mktemp -d /tmp/mxfs_tauth_membcb.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -Wextra -Werror -c \
   -o "$BIN/memb_cb_view_test.o" memb_cb_view_test.c || { echo "RESULT ABORT: compile"; exit 2; }
# shellcheck disable=SC2086
cc -O2 -g -std=gnu11 -Wall -Wextra -Werror -o "$BIN/memb_cb_view_test" \
   "$BIN/memb_cb_view_test.o" $objs -lpthread || { echo "RESULT ABORT: link"; exit 2; }
mkdir -p /mxfs/evidence/memb_cb_view
log=/mxfs/evidence/memb_cb_view/run_$(date -u +%Y%m%dT%H%M%SZ).log
timeout 30 "$BIN/memb_cb_view_test" > "$log" 2>&1
rc=$?
# the whole log: it is the test's lines and the engine's few membership lines between them
cut -c1-300 "$log"
echo "rc=$rc log=$log"
exit $rc
