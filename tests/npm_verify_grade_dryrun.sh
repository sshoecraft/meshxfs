#!/bin/bash
# npm_verify_grade_dryrun.sh -- run tests/net_partition_minority_lap.sh's verify grading, the
# script's own lines, against an existing lap's evidence directory, off the rig.
#
# The block between the 'vbad=0; vunr=0' line and the UNVERIFIED line that follows it is cut out
# of the lap script and run with OUT=<evidence dir>, LOSS taken from the script, and
# tests/lib/rig.sh sourced for count_file_into, then the verdict the script would give from it is
# printed.  Nothing touches a node: it reads the evidence files only.
#
#   tests/npm_verify_grade_dryrun.sh <evidence dir>
# prints 'GRADE verdict=<CORRUPTION|UNREADABLE|clean> corrupt_verifies=.. unreadable_verifies=..
# unreadable=[..] verify=[..]'.  Exit 0 when it ran, 2 when the block could not be found.
set -u
cd "$(dirname "$0")/.." || exit 2
OUT=${1:?evidence dir}
S=tests/net_partition_minority_lap.sh
[ -d "$OUT" ] || { echo "no such evidence dir: $OUT"; exit 2; }
. tests/lib/rig.sh
eval "$(grep -m1 "^LOSS=" "$S")"
block=$(awk '/^vbad=0; vunr=0; vsum=""/ {on = 1} on {print} on && /UNVERIFIED"; done$/ {exit}' "$S")
[ -n "$block" ] || { echo "the verify grading block was not found in $S"; exit 2; }
LABEL=dryrun
vunv_list=""
eval "$block"
v=clean
[ "$vunr" = 0 ] || v=UNREADABLE
[ "$vbad" = 0 ] || v=CORRUPTION
echo "GRADE verdict=$v corrupt_verifies=$vbad unreadable_verifies=$vunr unreadable=[${vunr_sum# }] verify=[${vsum# }]"
