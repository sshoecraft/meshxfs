#!/bin/bash
# tests/mpath/pr_surrender_grade.sh — grade path_fenced_return board runs for
# D-PR-SURRENDER-RE-REGISTERS-A-FENCED-KEY-AFTER-ITS-FENCE-CLEARED.
#
# A run exercises the PR surrender only when the victim's authority closed with
# PR_CONFLICT_FENCED (a data write met the reservation conflict and PR IN
# confirmed its key gone).  When a log write meets the conflict first the
# filesystem shuts down on the log error, the authority closes
# AUTHORITY_LEASE_EXPIRED and the surrender never runs, so the row's own PASS
# says nothing about it.  This reads each run's kept kernel logs
# (PF_KEEP_KMSG=1: kmsg_<node>_fromnode.gz) and prints one line per run:
#
#   <board dir> victim=<node> close=<reason> thaw_after_recovery=<0|1>
#     after_thaw=<PASS|FAIL|?> surrender=<the P-PR-SURRENDER* tags, in order>
#     grade=<EXPOSED|UNEXPOSED|NOLOG>
#
# EXPOSED: the victim closed PR_CONFLICT_FENCED and logged a P-PR-SURRENDER*
# line.  Its after_thaw verdict is then the measurement: the fix must answer
# P-PR-SURRENDER-NOT-NEEDED (slot recovered) with after_thaw PASS, the control
# (pr_surrender_resident=0) P-PR-SURRENDER rc=0 slot_desc=none with after_thaw
# FAIL.
#
# Usage: tests/mpath/pr_surrender_grade.sh <board dir>...
for d in "$@"; do
    row="$d/row.log"
    [ -f "$row" ] || { echo "$d grade=NOLOG (no row.log)"; continue; }
    v=$(sed -n 's/^  INFO \([^ ]*\) frozen at .*/\1/p' "$row" | head -1)
    k="$d/kmsg_${v}_fromnode.gz"
    at=$(grep -oE '^  (PASS|FAIL) after_thaw' "$row" | head -1 | awk '{print $1}')
    tr=$(grep -c 'PASS a survivor logged .* recovery complete before the thaw' "$row")
    if [ -z "$v" ] || [ ! -s "$k" ]; then
        echo "$d victim=${v:-?} after_thaw=${at:-?} grade=NOLOG (no kept kernel log of the victim)"
        continue
    fi
    # the kept log can begin before this row (an earlier row's victim
    # incarnation on the same node): only what follows this row's own mark,
    # PF-MARK-<row>-<run> (tests/mpath/lib.sh PFMARK), is this row's
    run=$(basename "$d" | sed -E 's/^board_([0-9TZ]+-[a-z0-9]+)_.*/\1/')
    win=$(mktemp) || exit 2
    timeout 60 zcat "$k" | awk -v m="PF-MARK-path_fenced_return-$run" 'index($0, m) {on=1} on' > "$win"
    if [ ! -s "$win" ]; then
        echo "$d victim=$v after_thaw=${at:-?} grade=NOLOG (no PF-MARK-path_fenced_return-$run in the victim's kept log)"
        rm -f -- "$win"; continue
    fi
    close=$(grep -oE 'P290-AUTH-CLOSED .* reason=[A-Z_]+' "$win" | head -1 | sed 's/.*reason=//')
    surr=$(grep -oE 'P-PR-SURRENDER(-[A-Z-]+)?( node=[0-9]+ slot=-?[0-9]+ key=0x[0-9a-f]+( rc=-?[0-9]+)?( slot_desc=[a-z ]+)?)?' "$win" \
           | sed -E 's/ node=[0-9]+ slot=-?[0-9]+ key=0x[0-9a-f]+//; s/ +$//' | tr ' ' '_' | paste -sd, -)
    rm -f -- "$win"
    g=UNEXPOSED
    [ "$close" = PR_CONFLICT_FENCED ] && [ -n "$surr" ] && g=EXPOSED
    echo "$d victim=$v close=${close:-none} thaw_after_recovery=$tr after_thaw=${at:-?} surrender=${surr:-none} grade=$g"
done
