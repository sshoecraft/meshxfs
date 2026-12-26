#!/bin/bash
# tests/tauth/late_release_test.sh — build and run late_release_test.c (the release of an earlier tenure must not
# end the grant a node holds now; see the test's header for the laps and their controls).
#
# The shared objects are compiled from clean into a scratch directory with the Makefile's flags
# (tests/tauth/shared_objs.sh), and the test is linked and run there, so the tree's own files stay as they were.
# Every lap needs a page whose master stays or moves between members that stay, which the modulo mapping gives.
#
# Usage: late_release_test.sh [LAP ...]   (default: all).  Every lap runs with its fix and without it (the control).
#
# Budget: the compile takes about 10 s; the laps are processes of their own that run side by side, and the longest
# (a control in which a waiter spends its tries) is under 20 s.  Each is bounded at 30 s.
#
# Exit: the test's own (0 every check passed, 1 a check failed), 2 the build failed, 124 the bound expired.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
BIN=$(mktemp -d /tmp/mxfs_tauth_lrt.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -c \
   -o "$BIN/late_release_test.o" late_release_test.c || { echo "RESULT ABORT: compile"; exit 2; }
# shellcheck disable=SC2086
cc -O2 -g -std=gnu11 -Wall -Wextra -Werror -o "$BIN/late_release_test" "$BIN/late_release_test.o" $objs -lpthread \
    || { echo "RESULT ABORT: link"; exit 2; }
# ack-*, off: their fault is also covered by the entry's keeping its own record ids, so that goes as well
python3 without.py record-id "${TAUTH_DLM_C:-$TOP/dlm/dlm.c}" "$BIN/record_id.c" &&
    cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -I"$TOP/dlm" -O2 -g -std=gnu11 -Wall -c -o "$BIN/record_id.o" "$BIN/record_id.c" &&
    cc -o "$BIN/late_release_test.record-id" "$BIN/late_release_test.o" "$BIN/record_id.o" ${objs#*dlm.o} -lpthread \
    || { echo "RESULT ABORT: the control without record-id did not build"; exit 2; }
log=/mxfs/evidence/late_release_unit/run_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$log" || exit 2
[ $# -gt 0 ] || set -- shared-exclusive shared-shared exclusive-again mode leftover order mark ack-exclusive ack-shared \
    leftover-twice late-grant gen-kept behind-request moved moved-look two-askers cancel-held cancel-shared \
    merged-grant old-name adopted-renewed kept-taken kept-while-asking kept-gone fresh-id dead-grant dead-grant-sweep dead-grant-check
for lap in "$@"; do
    for arm in on off ship names; do
        b=$BIN/late_release_test
        case "$lap.$arm" in ack-*.off) b=$b.record-id ;; esac
        (MXFS_TEST_PAGE_MASTER_HRW=0 timeout 30 "$b" "$lap" "$arm" > "$log/$lap.$arm.log" 2>&1
         echo $? > "$log/$lap.$arm.rc") &
    done
done
wait
rc=0
for lap in "$@"; do
    for arm in on off ship names; do
        r=$(cat "$log/$lap.$arm.rc")
        printf '%-18s %-5s rc=%s %s\n' "$lap" "$arm" "$r" "$(grep -a '^RESULT' "$log/$lap.$arm.log" | tail -n 1)"
        # names: 1 = the rule by name covers the fault alone; told, not required (mark and leftover* have parts of their own)
        [ "$arm" != names ] || { [ "$r" = 1 ] && echo "    covered by name alone: $lap"; continue; }
        [ "$r" = 0 ] || { rc=1; grep -aE '  FAIL' "$log/$lap.$arm.log" | cut -c1-220; }
    done
done
echo "rc=$rc log=$log"
exit $rc
