#!/bin/bash
# tests/tauth_suite.sh — the user-mode ledger and DLM programs (tests/tauth, `make test`) as one
# lap-queue step: it builds what changed (into tests/tauth's own object directory, never the
# module's objects), runs every program in order (make stops at the first one that fails) and
# prints one RESULT line for the queue log.  A lap queue runs only scripts, so a step that needs
# the suite names this one.
#
#   RESULT: PASS rc=0 programs=<n> programs_not_pass=0 fail_lines=0 pass_lines=<n> wall=<s>s log=<file>
#   RESULT: FAIL rc=<rc> programs=<n> programs_not_pass=<n> fail_lines=<n> pass_lines=<n> wall=<s>s log=<file>
#
# programs counts the programs' own verdict lines, '=== <program> RESULT <verdict> fails=<n> ==='
# (tests/tauth/Makefile's test target prints one per program); programs_not_pass those of them
# whose verdict is not 'PASS fails=0'; pass_lines and fail_lines the lines starting PASS or FAIL.
# PASS needs make's rc 0, at least one verdict line, every verdict line 'PASS fails=0' and no FAIL
# line.  Only whole verdict lines count: the programs' DLM trace prints COMPAT_RESULT on hundreds
# of lines, and a count of every line holding 'RESULT' read 296 of them as programs that did not
# pass (lapq_dra4 line 1, 2026-11-06, when every program had passed).  Everything the programs
# print is kept in the log file under /mxfs/evidence.
#
#   tests/tauth_suite.sh --grade <log>   prints the RESULT line for an existing log, with rc=-
#                                        and wall=-s (make's status and the wall are not in it)
#
# Bound for a queue line: the whole suite measured 119 s (11 programs, 736 PASS lines; lapq_dra3's
# header); twice that, plus the rebuild of what changed.
set -u
cd "$(dirname "$0")/.." || exit 2

grade() {  # <log> <make rc> <wall>: the RESULT line; returns 0 on PASS
    local log=$1 rc=$2 wall=$3 programs not_pass pass_lines fail_lines verdict=FAIL
    programs=$(grep -a -c -E '^=== [A-Za-z0-9_]+ RESULT ' "$log")
    not_pass=$(grep -a -E '^=== [A-Za-z0-9_]+ RESULT ' "$log" | grep -a -v -c -E '^=== [A-Za-z0-9_]+ RESULT PASS fails=0 ===$')
    pass_lines=$(grep -a -c '^ *PASS' "$log")
    fail_lines=$(grep -a -c '^ *FAIL' "$log")
    if [ "$rc" = 0 ] && [ "$programs" -ge 1 ] && [ "$not_pass" = 0 ] && [ "$fail_lines" = 0 ]; then
        verdict=PASS
    fi
    echo "RESULT: $verdict rc=$rc programs=$programs programs_not_pass=$not_pass fail_lines=$fail_lines pass_lines=$pass_lines wall=${wall}s log=$log"
    [ "$verdict" = PASS ]
}

if [ "${1:-}" = --grade ]; then
    [ -r "${2:-}" ] || { echo "usage: $0 [--grade <log>]" >&2; exit 2; }
    # make's status is not in the log: grade as if it were 0, and say so
    grade "$2" 0 - | sed 's/ rc=0 / rc=- /'
    exit "${PIPESTATUS[0]}"
fi

log=/mxfs/evidence/tauth_suite_$(date -u +%Y%m%dT%H%M%SZ).log
t0=$(date +%s)
make -C tests/tauth test > "$log" 2>&1
rc=$?
wall=$(( $(date +%s) - t0 ))
grade "$log" "$rc" "$wall"
