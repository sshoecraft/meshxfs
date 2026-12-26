#!/bin/bash
# tests/tauth/mesh_hrw_ab.sh — run every in-process mesh test (the tests that include dlm_mesh.h) twice on
# one build: with the modulo page mastership (the control, MXFS_TEST_PAGE_MASTER_HRW=0) and with rendezvous mastership
# (the default; dlm_mesh.h sets it for every engine context as dl_page_master_hrw does at mount).
# A test that passes on the control and fails with rendezvous mastership shows an assumption in the engine
# (or the test) that the modulo mapping held; one that fails on both is not this switch's.
#
# The shared objects are compiled from clean into a scratch directory (tests/tauth/shared_objs.sh); each test
# is compiled and linked there and run with no arguments, from there, so the tree's own files stay as they
# were.  Logs: /mxfs/evidence/mesh_hrw_ab/<UTC>/<test>.<arm>.log, and summary.txt beside them.
#
# Budget: each run is bounded at 60 s, the largest bound any of these tests' own wrappers gives (most take a
# few seconds).  A run that overruns is a FAIL (rc 124) in that arm, never re-run with a larger bound.
# Usage: tests/tauth/mesh_hrw_ab.sh [test-name ...]   (default: every mesh test)
# A test that exits 77 under rendezvous mastership reports that its scenario cannot be built there (a page moved
# between two members that stay, for instance); that is counted apart, not as a regression.
# Exit: 0 when no test passes on the control and fails with rendezvous mastership; 1 otherwise; 2 build failed.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
BIN=$(mktemp -d /tmp/mxfs_tauth_hrwab.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
# A spec is <test> or <test>:<arm>; the arm is passed as the test's one argument.  Tests that take an arm
# (their usage line names them) run once per arm by default.
if [ $# -gt 0 ]; then
    tests=("$@")
else
    tests=()
    while read -r t; do
        case $t in
            abandoned_ticket_test) tests+=("$t:active" "$t:prepared" "$t:live") ;;
            cancel_race_test)      tests+=("$t:cancel" "$t:release") ;;
            *)                     tests+=("$t") ;;
        esac
    done < <(grep -l '#include "dlm_mesh.h"' ./*_test.c | sed 's#^\./##; s#\.c$##' | sort)
fi
out=/mxfs/evidence/mesh_hrw_ab/$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$out"
regress=0
for spec in "${tests[@]}"; do
    t=${spec%%:*}
    arm=; [ "$spec" != "$t" ] && arm=${spec#*:}
    name=$t${arm:+.$arm}
    if [ ! -x "$BIN/$t" ]; then
        if ! cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -c -o "$BIN/$t.o" "$t.c" \
             > "$out/$t.build.log" 2>&1; then
            echo "$name BUILD-FAIL" | tee -a "$out/summary.txt"; continue
        fi
        # shellcheck disable=SC2086
        if ! cc -O2 -g -std=gnu11 -Wall -o "$BIN/$t" "$BIN/$t.o" $objs -lpthread >> "$out/$t.build.log" 2>&1; then
            echo "$name LINK-FAIL" | tee -a "$out/summary.txt"; continue
        fi
    fi
    # shellcheck disable=SC2086
    ( cd "$BIN" && MXFS_TEST_PAGE_MASTER_HRW=0 timeout 60 "./$t" $arm > "$out/$name.modulo.log" 2>&1 ); rc0=$?
    # shellcheck disable=SC2086
    ( cd "$BIN" && MXFS_TEST_PAGE_MASTER_HRW=1 timeout 60 "./$t" $arm > "$out/$name.hrw.log" 2>&1 ); rc1=$?
    t=$name
    verdict=same
    # 77: the test reports its scenario cannot be built under that mapping (it says why in its log)
    if [ "$rc0" = 0 ] && [ "$rc1" = 77 ]; then
        verdict=hrw-scenario-impossible
    elif [ "$rc0" = 0 ] && [ "$rc1" != 0 ]; then
        verdict=REGRESSION; regress=$((regress + 1))
    fi
    [ "$rc0" != 0 ] && [ "$rc1" = 0 ] && verdict=hrw-only-pass
    echo "$t modulo_rc=$rc0 hrw_rc=$rc1 $verdict" | tee -a "$out/summary.txt"
done
echo "RESULT regressions=$regress tests=${#tests[@]} logs=$out" | tee -a "$out/summary.txt"
[ "$regress" = 0 ]
