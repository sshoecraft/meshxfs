#!/bin/bash
# tests/tauth/local_page_full_test.sh — build and run local_page_full_test.c
# (the user-mode A/B for dl_capacity_wait_local, dl_capacity_nq_wouldblock and
# dl_capacity_reclaim, see the test's header).
#
# Built as capacity_park_test.sh builds its test: the shared objects from
# clean into a scratch directory with the Makefile's flags
# (tests/tauth/shared_objs.sh), the binary linked and run there, not in the
# tree.  The log goes to /mxfs/evidence/local_page_full/run_<UTC>.log.
#
# Budget: about 15 s at the measured lap times (laps of a few hundred ms, the
# no-queue controls' 10 waits, two 2.5 s park expiries, the reclaim controls'
# 1 s waits and their fix laps under 3 s each); 60 s bound.  A lap that hangs
# on a page that stays full is the defect, and the bound ends it as a failure.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
BIN=$(mktemp -d /tmp/mxfs_tauth_lpf.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -c \
   -o "$BIN/local_page_full_test.o" local_page_full_test.c || { echo "RESULT ABORT: compile"; exit 2; }
# shellcheck disable=SC2086
cc -O2 -g -std=gnu11 -Wall -Wextra -Werror -o "$BIN/local_page_full_test" "$BIN/local_page_full_test.o" \
   $objs -lpthread || { echo "RESULT ABORT: link"; exit 2; }
mkdir -p /mxfs/evidence/local_page_full
log=/mxfs/evidence/local_page_full/run_$(date -u +%Y%m%dT%H%M%SZ).log
timeout 60 "$BIN/local_page_full_test" > "$log" 2>&1
rc=$?
grep -E 'INFO|FAIL|RESULT' "$log"
echo "rc=$rc log=/mxfs/evidence/local_page_full/$(basename "$log")"
exit $rc
