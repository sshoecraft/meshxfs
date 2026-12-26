#!/bin/bash
# tests/grade_lfr_dstale.sh — the stale-read exposure of one tests/lio_fence_refusal.sh
# LFR_D_STALE=1 lap that ran with LFR_D_WBTRACE=1.
#
#   tests/grade_lfr_dstale.sh <console> <evidence-dir>
#
# For every file D held (hold_rc=0) whose page the view alone routes to the dead
# node B, it says whether D's flusher wrote the file back before D's writer
# stopped (a writeback_single_inode line from a flusher kworker, kworker/u*, in
# D_wbtrace.txt) and how C read it (fresh/STALE from D_stale_files.txt).  A held
# file the flusher never wrote is "dirty-exposed": D's second line existed only in
# D's page cache when C read it, so C could see it only through D's grant.  A
# write of D's own release (on C's request) is not a flusher write and is not
# counted.  Why: lapq_rel1..rel4's stale-read controls read stale=0 because the
# flusher had written the files first (lapq_rel3 / rel4 D_wbtrace.txt).
#
# Prints one EXPOSURE line:
#   EXPOSURE held_viewB=<n> flushed=<n> dirty_exposed=<n> dirty_exposed_stale=<n>
#            stale_total=<n> stale_not_routed_to_B=<n>
# and a FLUSHER line naming the writeback reasons seen.
set -u
CON=${1:?console}; EV=${2:?evidence dir}
DSF=$EV/D_stale_files.txt; WBT=$EV/D_wbtrace.txt
for f in "$CON" "$DSF" "$WBT"; do [ -s "$f" ] || { echo "GRADE_ERROR missing or empty: $f"; exit 2; }; done
B=$(grep -a "FINDING D's files at A's departure" "$CON" | grep -oE '\(C=[0-9]+ B=[0-9]+' | grep -oE 'B=[0-9]+$' | cut -d= -f2)
[ -n "$B" ] || { echo "GRADE_ERROR no B id in the console's FINDING line"; exit 2; }
grep -a 'writeback_single_inode:' "$WBT" | grep -a ' kworker/u' | grep -oE ' ino=[0-9]+' | cut -d= -f2 | sort -u > "$EV/D_wbtrace_flushed_inos.txt"
held=0; flushed=0; ex=0; exst=0
while read -r line; do
    ino=$(echo "$line" | grep -oE ' ino=[0-9]+' | cut -d= -f2)
    held=$((held + 1))
    if grep -qx "$ino" "$EV/D_wbtrace_flushed_inos.txt"; then
        flushed=$((flushed + 1))
    else
        ex=$((ex + 1))
        case $line in *read=STALE*) exst=$((exst + 1)) ;; esac
    fi
done < <(grep -a "view=$B " "$DSF" | grep -a ' hold_rc=0 ')
st=$(grep -ac 'read=STALE' "$DSF")
stnb=$(grep -a 'read=STALE' "$DSF" | grep -avc "routed=$B ")
echo "EXPOSURE held_viewB=$held flushed=$flushed dirty_exposed=$ex dirty_exposed_stale=$exst stale_total=$st stale_not_routed_to_B=$stnb"
echo "FLUSHER reasons=[$(grep -aoE 'writeback_start: .*reason=[a-z_]+' "$WBT" | grep -aoE 'reason=[a-z_]+' | sort | uniq -c | tr -s ' ' | tr '\n' ';')]"
