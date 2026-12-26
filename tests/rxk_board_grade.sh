#!/bin/bash
# tests/rxk_board_grade.sh — the per-row numbers a queue of path_fenced_return
# board rows is graded by when the question is the recovery's exclusion recheck
# (D-RECOVERY-EXCLUSION-RECHECK-LOOKS-FOR-THE-VICTIMS-NODE-ID-NOT-ITS-KEY).
#
#   tests/rxk_board_grade.sh <label> [<laps>]
#
# For each lap console /mxfs/evidence/lapq_<label>_<i>.console it prints, as raw
# lines and counts (no verdict of its own):
#   - the run id, configuration, board verdict line and the prep's srcversion;
#   - the row's evidence directory and its RESULT line (max_stall_ms);
#   - params_start.txt and params_after_rejoin.txt whole (the switch as each
#     node's module held it);
#   - whether kmsg_<node>_fromnode.gz exists for each node;
#   - per node, counted AFTER the row's PF-MARK line of its kept kernel log:
#     P239-EXCL-RETURNED / -LAPSED / -NOVKEY / -SELFGONE, P238-RECOV-LEASE,
#     P163-RECOVERY-COMPLETE, the P236-FENCEKIND and P236-FENCE-CERTIFIED lines,
#     the P-PR-PATHS-REGISTERED lines, BUG / Oops / hung-task / shutdown lines;
#   - the registrations each keys_after_thaw_<i>.txt sample held.
# A recheck that passes prints nothing in the module these queues pinned, so
# "the recheck ran" is read from the lines that follow one on the same path:
# P238-RECOV-LEASE follows the claim-site recheck's return of 0 and
# P163-RECOVERY-COMPLETE follows the complete-site one.
#
# budget: local file reads only; each kept log is 2-4 MB compressed and is
# decompressed once per node into the row's evidence directory (after_mark_<node>.txt).
set -u
LABEL=${1:?usage: rxk_board_grade.sh <label> [<laps>]}
LAPS=${2:-8}
E=/mxfs/evidence
i=1
while [ "$i" -le "$LAPS" ]; do
    C=$E/lapq_${LABEL}_$i.console
    echo "===== lap $i console=$C"
    if [ ! -r "$C" ]; then echo "lap=$i NO-CONSOLE"; i=$((i + 1)); continue; fi
    grep -a 'PREP module pushed' "$C" | cut -c1-200 | sed "s/^/lap=$i prep: /"
    grep -a '^=== prep_cluster ' "$C" | cut -c1-120 | sed "s/^/lap=$i prep: /"
    runline=$(grep -a '^=== run @ .*path_fenced_return\|^=== run @ ' "$C" | tail -1 | cut -c1-200)
    echo "lap=$i $runline"
    grep -a '^  [A-Z]*  path_fenced_return' "$C" | cut -c1-120 | sed "s/^/lap=$i board:/"
    RUN=$(echo "$runline" | sed -n 's/.*run_id=\([^)]*\)).*/\1/p')
    OUT=$E/board_${RUN}_path_fenced_return
    if [ -z "$RUN" ] || [ ! -d "$OUT" ]; then echo "lap=$i NO-ROW-EVIDENCE run=[$RUN] out=$OUT"; i=$((i + 1)); continue; fi
    echo "lap=$i out=$OUT"
    grep -a '^RESULT:' "$OUT/row.log" | cut -c1-400 | sed "s/^/lap=$i row: /"
    grep -a 'frozen at\|thawed at\|REMOUNT umount_rc\|others fenced' "$OUT/row.log" | cut -c1-200 | sed "s/^/lap=$i row: /"
    for t in start after_rejoin; do
        if [ -r "$OUT/params_$t.txt" ]; then cut -c1-300 "$OUT/params_$t.txt" | sed "s/^/lap=$i params_$t: /"; else echo "lap=$i params_$t: MISSING"; fi
    done
    MARK=$(grep -a -o 'PF-MARK-path_fenced_return-[A-Za-z0-9_-]*' "$OUT/row.log" "$OUT"/follow_*.txt 2>/dev/null | head -1 | sed 's/^[^:]*://')
    [ -n "$MARK" ] || MARK="PF-MARK-path_fenced_return-$RUN"
    for g in "$OUT"/kmsg_*_fromnode.gz; do
        [ -r "$g" ] || { echo "lap=$i kmsg: NONE"; continue; }
        n=$(basename "$g" | sed 's/^kmsg_//; s/_fromnode.gz$//')
        A=$OUT/after_mark_$n.txt
        zcat "$g" | sed -n "/$MARK/,\$p" > "$A"
        echo "lap=$i node=$n kmsg_bytes=$(stat -c %s "$g") lines_after_mark=$(grep -a -c '' "$A") mark_lines=$(grep -a -c -- "$MARK" "$A")"
        for p in P239-EXCL-RETURNED P239-EXCL-LAPSED P239-EXCL-NOVKEY P239-EXCL-SELFGONE P238-RECOV-LEASE P163-RECOVERY-COMPLETE P163-RECOVERED P236-FENCE-CERTIFIED P-FREPLAY-HOLD P131-SELF-FENCE P290-AUTH-CLOSED; do
            printf 'lap=%s node=%s count %s=%s\n' "$i" "$n" "$p" "$(grep -a -c -- "$p" "$A")"
        done
        ck=$(grep -a -o 'P236-FENCE-CERTIFIED .* key=[0-9]*' "$A" | tail -1 | sed 's/.* key=//')
        [ -z "$ck" ] || printf 'lap=%s node=%s certificate_key=%s=0x%x\n' "$i" "$n" "$ck" "$ck"
        echo "lap=$i node=$n integrity_lines=$(grep -a -c 'BUG:\|Oops\|blocked for more than\|soft lockup\|Corruption of in-memory\|hutting down filesystem' "$A")"
        grep -a 'P236-FENCEKIND\|P236-FENCE-CERTIFIED\|P238-RECOV-LEASE\|P163-RECOVERY-COMPLETE\|P-PR-PATHS-REGISTERED\|P239-EXCL\|P131-SELF-FENCE' "$A" | cut -c1-260 | head -n 14 | sed "s/^/lap=$i node=$n kmsg: /"
    done
    for k in "$OUT"/keys_after_thaw_*.txt; do
        [ -r "$k" ] || continue
        echo "lap=$i $(basename "$k") n=$(grep -c . "$k") [$(tr '\n' ' ' < "$k")]"
    done
    [ -r "$OUT/keys_rejoined.txt" ] && echo "lap=$i keys_rejoined n=$(grep -c . "$OUT/keys_rejoined.txt") [$(tr '\n' ' ' < "$OUT/keys_rejoined.txt")]"
    i=$((i + 1))
done
