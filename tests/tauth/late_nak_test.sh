#!/bin/bash
# tests/tauth/late_nak_test.sh — build and run late_nak_test.c (an orphan NAK, the gen-0 release
# that names no grant, delivered after its sender's next grant must not retire that grant; and a
# NAK for a real phantom must still retire it; see the test's header), in four arms:
#
#   fix                    every part of the fix on (the defaults)          must PASS
#   DL_NAK_FLOOR=0         the master retires whatever entry, as before     must FAIL phases 1 and 3
#   DL_NAK_GRANT_REFUSE=0  a pre-NAK grant is taken, as before              must FAIL phase 4
#   DL_REAFFIRM_ACQ_FWD=0  a re-affirm names the entry backwards, as before must FAIL phase 5
#
# Each control arm turns off one part and must reproduce the double grant that part prevents; a
# control that passes means the test no longer exercises that part.
#
# The shared objects are compiled from clean into a scratch directory on every run with the
# Makefile's flags (tests/tauth/shared_objs.sh), the test with the same flags, and the binary is
# linked and run outside the tree.  Logs go to /mxfs/evidence/late_nak/run_<UTC>_<arm>.log.
#
# Budget: two nodes in one process per arm.  Phases 1 and 3 each end with A's two attempts
# against a held EX (about 2 s); 3, 4 and 5 each start with one refused attempt (up to 1 s); 4
# ends with B's two attempts (about 2 s), 5 with A's (about 2 s); the settles are under a second
# each.  An arm runs under 20 s (measured 21 s for phases 1-3 with the start-up), bounded at 40 s.
# A lap that overruns is a FAIL (rc 124), never re-run with a larger bound.
#
# Exit: 0 the fix arm passed and every control failed where it must; 1 otherwise; 2 the build
# failed; 124 an arm's bound expired.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
BIN=$(mktemp -d /tmp/mxfs_tauth_lnk.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -c \
   -o "$BIN/late_nak_test.o" late_nak_test.c || { echo "RESULT ABORT: compile"; exit 2; }
# shellcheck disable=SC2086
cc -O2 -g -std=gnu11 -Wall -Wextra -Werror -o "$BIN/late_nak_test" \
   "$BIN/late_nak_test.o" $objs -lpthread || { echo "RESULT ABORT: link"; exit 2; }
mkdir -p /mxfs/evidence/late_nak
stamp=$(date -u +%Y%m%dT%H%M%SZ)
verdict=0
# arm name | env | phases that must hold a FAIL line (empty: the arm must pass)
for spec in "fix||" "ctl_floor|DL_NAK_FLOOR=0|1 3" "ctl_refuse|DL_NAK_GRANT_REFUSE=0 DL_REL_NAMES=0|4" \
            "ctl_reaffirm|DL_REAFFIRM_ACQ_FWD=0|5"; do
    arm=${spec%%|*}; rest=${spec#*|}; envs=${rest%%|*}; want=${rest#*|}
    log=/mxfs/evidence/late_nak/run_${stamp}_${arm}.log
    # shellcheck disable=SC2086
    env $envs timeout 40 "$BIN/late_nak_test" > "$log" 2>&1
    rc=$?
    failed=$(grep -aoE '^  FAIL [0-9]' "$log" | awk '{print $2}' | sort -u | tr '\n' ' ')
    ok=1
    if [ $rc = 124 ]; then
        ok=0
    elif [ -z "$want" ]; then
        [ $rc = 0 ] || ok=0
    else
        for p in $want; do
            grep -aqE "^  FAIL $p " "$log" || ok=0
        done
    fi
    [ $ok = 1 ] || verdict=1
    [ $rc = 124 ] && verdict=124
    echo "ARM $arm env=[${envs:-}] rc=$rc failed_phases=[${failed% }] must_fail=[${want}] $([ $ok = 1 ] && echo AS-REQUIRED || echo NOT-AS-REQUIRED) log=$log"
    grep -aE '^  FAIL|RESULT' "$log" | cut -c1-200 | sed 's/^/    /'
done
echo "RESULT $([ $verdict = 0 ] && echo PASS || echo FAIL) late_nak_test (fix arm passes, each control fails where it must)"
exit $verdict
