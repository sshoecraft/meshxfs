#!/bin/bash
# tests/tauth/depart_ask_view_test.sh — build and run depart_ask_view_test.c (a departure's last releases while the
# members' views differ; see the test's header for the laps and their controls).
#
# The shared objects are compiled from clean into a scratch directory with the Makefile's flags
# (tests/tauth/shared_objs.sh), and the test is linked and run there, so the tree's own files stay as they were.
#
# Usage: depart_ask_view_test.sh [LAP ...]   (default: all)
#
# Budget: the compile takes about 10 s; the laps are processes of their own that run side by side, and the longest
# (never, and the control of many) take 15 to 18 s.  Each is bounded at 30 s.
#
# Exit: 0 every check passed, 1 a check failed, 2 the build failed.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
BIN=$(mktemp -d /tmp/mxfs_tauth_dav.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -c \
   -o "$BIN/depart_ask_view_test.o" depart_ask_view_test.c || { echo "RESULT ABORT: compile"; exit 2; }
# shellcheck disable=SC2086
cc -O2 -g -std=gnu11 -Wall -Wextra -Werror -o "$BIN/depart_ask_view_test" "$BIN/depart_ask_view_test.o" $objs -lpthread \
    || { echo "RESULT ABORT: link"; exit 2; }
log=/mxfs/evidence/depart_ask_view_unit/run_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$log" || exit 2
[ $# -gt 0 ] || set -- own-view refused-waits many lost-probe same-view other-owner silent never
arms() { case $1 in own-view | refused-waits | many) echo on off ;; *) echo on ;; esac; }
for lap in "$@"; do
    for arm in $(arms "$lap"); do
        (timeout 30 "$BIN/depart_ask_view_test" "$lap" "$arm" > "$log/$lap.$arm.log" 2>&1
         echo $? > "$log/$lap.$arm.rc") &
    done
done
wait
rc=0
for lap in "$@"; do
    for arm in $(arms "$lap"); do
        r=$(cat "$log/$lap.$arm.rc")
        printf '%-14s %-4s rc=%s %s\n' "$lap" "$arm" "$r" "$(grep -aoE "$lap $arm: left=.*" "$log/$lap.$arm.log" | tail -n 1)"
        [ "$r" = 0 ] || { rc=1; grep -aE '  FAIL' "$log/$lap.$arm.log" | cut -c1-220; }
    done
done
echo "rc=$rc log=$log"
exit $rc
