#!/bin/bash
# Runs harness/node/fs.sh's check verdict over every checker output the bench
# and integrity runs saved (each run's check.log), and compares it with the
# verdict that run got when it was recorded.
#
# A saved check.log holds the checker's last lines as "CHECK_LOG <line>" and,
# when the run passed, a CHECK_OK line.  Each one is replayed through
# "fs.sh verdict <row> <output> <rc>", with rc 0 for a run that passed and 1 for
# one that did not (the checker's exit code is not saved; a pass means it was 0).
#
# Expected: the verdict changes only for a cetrafs run whose output carries a
# WARN line (it used to pass, it must fail now), and for no other run.  Any
# other change, in either direction, is printed as UNEXPECTED and makes the
# script exit 1.
#
#   tests/fs_check_verdict.sh            every saved run
#   tests/fs_check_verdict.sh <dir>...   only check.log files under these dirs

set -u
here=$(cd "$(dirname "$0")/.." && pwd)
. "$here/harness/state.sh"
FS="$here/harness/node/fs.sh"
work=$(mktemp -d)   # two small scratch files, data only, left in /tmp

roots=("$@")
[ "${#roots[@]}" -gt 0 ] || roots=("$BENCH_STATE" "$INTEGRITY_STATE")

total=0 same=0 flipped=0 unexpected=0
while IFS= read -r log; do
    total=$((total + 1))
    row=$(sed -n 's/^CHECK_OK row=\([a-z0-9-]*\).*/\1/p' "$log" | head -1)
    [ -n "$row" ] || row=$(echo "$log" | sed -n 's#.*/\(xfs\|mxfs-caw\|mxfs-tcp\|gfs2\|ocfs2\|cetrafs\)/[0-9]*n/.*#\1#p')
    if [ -z "$row" ]; then
        echo "SKIP no row known: $log"
        continue
    fi
    sed -n 's/^CHECK_LOG //p' "$log" > "$work/out"
    if grep -q '^CHECK_OK' "$log"; then old=OK; rc=0; else old=FAIL; rc=1; fi
    if bash "$FS" verdict "$row" "$work/out" "$rc" > "$work/v" 2>&1 && grep -q '^CHECK_OK' "$work/v"; then
        new=OK
    else
        new=FAIL
    fi
    if [ "$old" = "$new" ]; then
        same=$((same + 1))
    elif [ "$row" = cetrafs ] && [ "$old" = OK ] && grep -q '^WARN:' "$work/out"; then
        flipped=$((flipped + 1))
        echo "FLIPPED OK->FAIL (cetrafs WARN): $log"
        sed 's/^/    /' "$work/v"
    else
        unexpected=$((unexpected + 1))
        echo "UNEXPECTED $old->$new row=$row: $log"
        sed 's/^/    /' "$work/v"
    fi
done < <(find "${roots[@]}" -name check.log -type f 2>/dev/null | sort)

echo "FS_CHECK_VERDICT total=$total same=$same flipped=$flipped unexpected=$unexpected"
[ "$unexpected" = 0 ] && [ "$total" -gt 0 ]
