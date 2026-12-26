#!/bin/bash
# tests/tauth/rel_list_test.sh -- build and run rel_list_test.c: which of a node's unacknowledged releases stay on its
# list, and with which open mark, when tasks list them out of their order.
#
#   rel_list_test.sh [<dlm.c>]      default: the tree's dlm/dlm.c.  An older one is the control: with the source before
#                                   0.90.138's correction (dlm_rel_newest by `order`) its checks fail.  A dlm.h beside it is used
#                                   with it.
#
# Then its cases of a clean departure's wait over such a list (rel_list_test departure).
#
# Compiled from clean into a scratch directory (tests/tauth/shared_objs.sh).  Budget: 10 s of compiling, the first run
# is instant (bounded at 10 s), the second takes 6 s (its pages come after 0.5 to 3 s; bounded at 15 s).
# Exit: 0 both passed, 1 a check failed, 2 the build failed, 124 a bound expired, else how a run died.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
SRC=$(readlink -f "${1:-$TOP/dlm/dlm.c}")
BIN=$(mktemp -d /tmp/mxfs_tauth_rlt.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
objs=$(grep -v '/dlm.o$' <<<"$objs")
mkdir -p "$BIN/src/dlm" && cp "$SRC" "$BIN/src/dlm/dlm.c" || exit 2
for h in "$TOP"/dlm/*.h; do cp "$h" "$BIN/src/dlm/"; done
[ "$(dirname "$SRC")" = "$TOP/dlm" ] || { [ -f "$(dirname "$SRC")/dlm.h" ] && cp "$(dirname "$SRC")/dlm.h" "$BIN/src/dlm/dlm.h"; }
# shellcheck disable=SC2086
cc -I"$BIN/src" -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -Wno-unused-function \
   -o "$BIN/rel_list_test" rel_list_test.c $objs -lpthread || { echo "RESULT ABORT: compile"; exit 2; }
echo "=== rel_list_test on $SRC ==="
timeout 10 "$BIN/rel_list_test"
rc=$?
timeout 15 "$BIN/rel_list_test" departure
rcd=$?
echo "rc=$rc departure_rc=$rcd"
exit $((rc ? rc : rcd))
