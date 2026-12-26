#!/bin/bash
# tests/dirent_window_pair_lap.sh — does asking run.sh for dirent_type_integrity
# alone also run the row that opens its kernel-log window?
#
# D-WINDOW-LAPS-RAN-DIRENT-TYPE-INTEGRITY-WITHOUT-DIRENT-DURABILITY: two lap
# compositions asked run.sh for dirent_type_integrity without dirent_durability,
# the row that stamps the MXFS_DIRENT_WINDOW marker its kernel-log scan is
# scoped to (tests/suite/manifest P6 before P8).  On nodes whose boot had not
# run dirent_durability, every node FAILed 'no MXFS_DIRENT_WINDOW marker on this
# node': a verdict about nothing.  run.sh's in_only() now asks for
# dirent_durability whenever dirent_type_integrity is asked for;
# MXFS_ONLY_DIRENT_PAIR=0 leaves it out, as before (the control, recorded as a
# variant by tests/lib/run_variant.sh, so it never grades a release).
#
# THE LAP.  The group is powered off first (scripts/lab_power.sh down), so the
# prep boots every node and no marker from an earlier run is in any ring; the
# lap checks that after the prep (EXPOSED-NOMARK: no MXFS_DIRENT_WINDOW line in
# any node's ring), because dirent_type_integrity scopes to the LAST marker in
# the ring and an older one would let the control pass on stale evidence.
# Then it asks run.sh for dirent_type_integrity alone (ARM=ctl with
# MXFS_ONLY_DIRENT_PAIR=0, ARM=fix without it) and reads both rows' outcomes
# for that run id from the ledger (data/criteria.runs.jsonl).
#   ctl expects: dirent_durability not run; dirent_type_integrity FAIL, its
#                output naming the missing marker (the record's failure)
#   fix expects: dirent_durability PASS, then dirent_type_integrity PASS with
#                window=1 win_src=marker; no missing-marker line
#
# Derived time budget: the down (SHUTDOWN_S=90 s per guest in parallel; idle
# guests take 5-10 s) + the prep (four guests' power-up ~30 s and a fresh
# 4-node prep 46-53 s measured on g4b, bounded by run.sh's own 300 s
# prep_cluster budget) + the marker check (one ssh per node, 20 s each at most)
# + dirent_durability (61 s measured 2026-10-25 on g4b; run.sh bounds it at its
# 240 s budget) + dirent_type_integrity (3 s; budget 60 s) + run.sh's
# preflight, markers and record (~20 s) => worst case 90 + 300 + 20 + 240 + 60
# + 20 = 730 s; caller bound 740 s.  A timeout IS a failure.
#
# Usage: ARM=ctl|fix tests/dirent_window_pair_lap.sh <label> [group=g4b] [config=4/disk/caw/mpath]
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}; GROUP=${2:-g4b}; CONFIG=${3:-4/disk/caw/mpath}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_direntpair_$LABEL
mkdir -p "$OUT"
. "$(dirname "$0")/lib/rig.sh"
read -r -a NODES <<< "$(tools/mxfs_lab.sh group "$GROUP")"
[ "${#NODES[@]}" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=group group=$GROUP evidence=$OUT"; exit 2; }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
PAIR=$([ "$ARM" = ctl ] && echo 0 || echo 1)
echo "=== dirent_window_pair label=$LABEL arm=$ARM MXFS_ONLY_DIRENT_PAIR=$PAIR config=$CONFIG group=$GROUP nodes=${NODES[*]} sv=$SV out=$OUT $(date -u +%FT%TZ) ==="

# 1. every node off, so the prep's boot is the ring's first
timeout 120 scripts/lab_power.sh down "group:$GROUP" > "$OUT/down.log" 2>&1; drc=$?
echo "  MEASURED down: rc=$drc $(tail -1 "$OUT/down.log" | cut -c1-160)"
[ "$drc" = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=down rc=$drc evidence=$OUT"; exit 2; }
offs=0
for n in "${NODES[@]}"; do
    st=$(virsh -c qemu:///system domstate "$n" 2>/dev/null | head -1)
    echo "  INFO $n after down: ${st:-unknown}"
    [ "$st" = "shut off" ] && offs=$((offs+1))
done
[ "$offs" = "${#NODES[@]}" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=down off=$offs/${#NODES[@]} evidence=$OUT"; exit 2; }

# 2. the prep (it powers the group up); no outer timeout: run.sh grades it
#    against its own budget
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
[ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }

# 3. EXPOSED-NOMARK: no node's ring holds a marker before the row runs
nomark=0
for n in "${NODES[@]}"; do
    rsx 20 "$n" "dmesg | grep -c MXFS_DIRENT_WINDOW; echo BOOT \$(cat /proc/sys/kernel/random/boot_id) UP \$(cut -d' ' -f1 /proc/uptime)" > "$OUT/mark_$n.txt"
    capture_require "$OUT/mark_$n.txt" '^BOOT [0-9a-f-]+ UP [0-9.]+' "the marker count on $n"
    c=$(grep -av '^BOOT' "$OUT/mark_$n.txt" | grep -a '^[0-9][0-9]*$' | head -1)
    echo "  MEASURED $n before the row: markers=${c:-?} $(grep -a '^BOOT' "$OUT/mark_$n.txt")"
    [ "${c:-x}" = 0 ] && nomark=$((nomark+1))
done
if [ "$nomark" = "${#NODES[@]}" ]; then
    echo "EXPOSED-NOMARK: no MXFS_DIRENT_WINDOW marker in any ring of ${NODES[*]} before the row"
else
    echo "RESULT: ABORT label=$LABEL arm=$ARM stage=nomark nomark=$nomark/${#NODES[@]} evidence=$OUT"; exit 2
fi

# 4. the arm: dirent_type_integrity asked for alone
if [ "$ARM" = ctl ]; then
    MXFS_ONLY_DIRENT_PAIR=0 ./run.sh "$CONFIG" --group "$GROUP" dirent_type_integrity > "$OUT/run.log" 2>&1; rrc=$?
else
    env -u MXFS_ONLY_DIRENT_PAIR ./run.sh "$CONFIG" --group "$GROUP" dirent_type_integrity > "$OUT/run.log" 2>&1; rrc=$?
fi
RID=$(grep -ao 'run_id=[^) ]*' "$OUT/run.log" | head -1 | cut -d= -f2)
echo "  MEASURED run: rc=$rrc run_id=${RID:-none}"
[ -n "$RID" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=run rc=$rrc no run id evidence=$OUT"; exit 2; }
python3 - "$RID" > "$OUT/ledger.txt" <<'EOF'
import json, sys
rid = sys.argv[1]
seen = {}
with open('data/criteria.runs.jsonl') as f:
    for line in f:
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if r.get('run_id') == rid and r.get('kind') == 'run':
            seen[r.get('row')] = r
for row in ('dirent_durability', 'dirent_type_integrity'):
    r = seen.get(row)
    if r is None:
        print(f'ROW {row} outcome=NOTRUN')
    else:
        print(f"ROW {row} outcome={r.get('outcome')} elapsed_s={r.get('elapsed_s')} variant=[{r.get('variant', '')}] measured=[{str(r.get('measured', ''))[:200]}]")
print(f'ROWS {len(seen)} run_id={rid}')
EOF
capture_require "$OUT/ledger.txt" '^ROWS [0-9]+ run_id=' "the ledger rows of run $RID"
cat "$OUT/ledger.txt" | sed 's/^/  MEASURED /'
DUR=$(sed -n 's/^ROW dirent_durability outcome=\([A-Z_]*\).*/\1/p' "$OUT/ledger.txt")
TYP=$(sed -n 's/^ROW dirent_type_integrity outcome=\([A-Z_]*\).*/\1/p' "$OUT/ledger.txt")
WIN=$(grep -a '^ROW dirent_type_integrity' "$OUT/ledger.txt" | grep -o 'window=[0-9]* win_src=[a-z_]*' | head -1)
# the row's own RESULT line names the missing marker; run.sh prints it, and keeps
# what the row left on the nodes in /mxfs/evidence/run_<row>_<run id>/
RDIR=/mxfs/evidence/run_dirent_type_integrity_$RID
NOMARK_LINES=$( { cat "$OUT/run.log"; [ -d "$RDIR" ] && cat "$RDIR"/*; } 2>/dev/null | grep -ac 'no MXFS_DIRENT_WINDOW marker on this node')
VAR=$(grep -a '^ROW dirent_type_integrity' "$OUT/ledger.txt" | sed -n 's/.*variant=\[\([^]]*\)\].*/\1/p')
echo "  MEASURED missing-marker lines in run.sh's output: $NOMARK_LINES; type_integrity variant=[$VAR]"

fails=0
if [ "$ARM" = ctl ]; then
    ck "control: dirent_durability was not run" "$DUR" NOTRUN
    ck "control: dirent_type_integrity FAILed" "$TYP" FAIL
    ckge "control: the FAIL names the missing marker" "$NOMARK_LINES" 1
    ck "control: recorded as the MXFS_ONLY_DIRENT_PAIR=0 variant" "$VAR" "MXFS_ONLY_DIRENT_PAIR=0"
else
    ck "fix: dirent_durability ran and PASSed" "$DUR" PASS
    ck "fix: dirent_type_integrity PASSed" "$TYP" PASS
    ck "fix: its window came from the marker" "$WIN" "window=1 win_src=marker"
    ck "fix: no missing-marker line" "$NOMARK_LINES" 0
    ck "fix: recorded as no variant" "$VAR" ""
fi
v=$([ "$fails" = 0 ] && echo PASS || echo FAIL)
echo "RESULT: $v label=$LABEL arm=$ARM pair=$PAIR run_id=$RID durability=$DUR type_integrity=$TYP ${WIN:-window=?} nomark_lines=$NOMARK_LINES variant=[$VAR] fails=$fails sv=$SV evidence=$OUT"
[ "$fails" = 0 ] && exit 0 || exit 1
