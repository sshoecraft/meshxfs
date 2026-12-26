#!/bin/bash
# tests/tauth/open_mark_test.sh [LAP...] -- run open_mark_test.c (its header has the laps): every lap on dlm/dlm.c, which
# must pass, and on its control, a copy of it with one correction taken out (without.py), which must fail in the check
# marked [fault] and in no other.  Shared objects are built from clean (shared_objs.sh).  About 45 s: 20 s of builds,
# the longest lap 20 s, the laps side by side.  Logs: /mxfs/evidence/open_mark_unit/run_<UTC>/.
set -u
cd "$(dirname "$0")" || exit 1
TOP=$(cd ../.. && pwd)
BIN=$(mktemp -d /tmp/mxfs_tauth_omt.XXXXXX) || { echo "RESULT ABORT: no scratch directory"; exit 2; }
trap 'rm -rf -- "$BIN"' EXIT
. ./shared_objs.sh
declare -A TAKEN_OUT=([unheld]=list-first [cancel]=cancel-own [view]=view [own]=own-mark [leftover]=leftover-mark [batch]=batch-read
                      [nak]=nak-hold [many]= [idle]=idle-tick [newer]=cancel-first [flag]=flag-kept [ownlate]=own-listed
                      [oldclear]=first-send [depart]=depart-kept [behind]=kept-first
                      [slow]=keep-waiting [attached]=attach-status [older]=rename-older)
[ $# -gt 0 ] || set -- unheld cancel view own leftover batch nak many idle newer flag ownlate oldclear depart behind slow attached older
log=/mxfs/evidence/open_mark_unit/run_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$log" || exit 2
objs=$(tauth_shared_objs "$TOP" "$BIN/obj") || { echo "RESULT ABORT: shared objects did not build"; exit 2; }
cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -O2 -g -std=gnu11 -Wall -c -o "$BIN/t.o" open_mark_test.c \
    || { echo "RESULT ABORT: compile"; exit 2; }
cc -o "$BIN/fix" "$BIN/t.o" $objs -lpthread || { echo "RESULT ABORT: link"; exit 2; }
for lap in "$@"; do
    out=${TAKEN_OUT[$lap]-}
    if [ -z "$out" ]; then ln -s fix "$BIN/control-$lap"; continue; fi
    ( python3 without.py "$out" "$TOP/dlm/dlm.c" "$BIN/$lap.c" &&
      cc -I"$TOP" -I"$TOP/include" -I"$TOP/pal" -I"$TOP/dlm" -O2 -g -std=gnu11 -Wall -c -o "$BIN/$lap.o" "$BIN/$lap.c" &&
      cc -o "$BIN/control-$lap" "$BIN/t.o" "$BIN/$lap.o" ${objs#*dlm.o} -lpthread ) > "$log/$lap.build" 2>&1 &
done
wait
for lap in "$@"; do
    [ -x "$BIN/control-$lap" ] || { echo "RESULT ABORT: control of $lap did not build"; tail -3 "$log/$lap.build"; exit 2; }
    for arm in fix control; do
        b=$BIN/fix; [ $arm = fix ] || b=$BIN/control-$lap
        (MXFS_TEST_PAGE_MASTER_HRW=0 timeout 40 "$b" "$lap" $arm > "$log/$lap.$arm.log" 2>&1; echo $? > "$log/$lap.$arm.rc") &
    done
done
wait
rc=0
for lap in "$@"; do
    r=$(cat "$log/$lap.fix.rc"); c=$(cat "$log/$lap.control.rc")
    fault=$(grep -c '^  FAIL.*\[fault\]' "$log/$lap.control.log"); other=$(grep '^  FAIL' "$log/$lap.control.log" | grep -vc '\[fault\]')
    ok=ok; [ "$r" = 0 ] && [ "$c" = 1 ] && [ "$fault" -gt 0 ] && [ "$other" = 0 ] || { ok=NOT-AS-REQUIRED; rc=1; }
    printf '%-8s fix rc=%s | control rc=%s fault=%s other=%s | %s\n' "$lap" "$r" "$c" "$fault" "$other" "$ok"
    [ $ok = ok ] || grep -h '^  FAIL' "$log/$lap.fix.log" "$log/$lap.control.log" | cut -c1-200
done
echo "rc=$rc log=$log"
exit $rc
