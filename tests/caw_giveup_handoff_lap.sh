#!/bin/bash
# caw_giveup_handoff_lap.sh — D-CAW-GIVE-UP-DROP-AFTER-A-PR-TO-EX-HANDOFF-STRIPS-A-TENURED-HOLDERS-ONLY-BIT
#
# A PR->EX upgrader that gives up its wait calls the give-up drop with mode EX.  If a releaser's direct
# handoff landed between the wait's last read and the drop, the handoff already turned this node's PR bit
# into EX, and the drop clears it: the node keeps a published PR tenure with no bit of its own on the slot,
# and a peer can be granted EX beside it.  caw_giveup_tenure_guard=1 converts back to PR in the drop's swap.
#
# Directed, at the DLM level, on a reserved pseudo-inode key no XFS allocation can mint and whose BAST both
# nodes suppress (debugfs caw_upgrade_probe, the shared key): the coded upgrader is caw_convert_body (the
# lock body never registers an upgrading waiter: it returns -EDEADLK).  Two pool nodes, H and R, a fresh
# 2/disk/caw/direct pair:
#   1. H and R lock PR on the key (both PR holders).
#   2. R arms caw_inject_wait_expire=1 (its next wait ends at once once its waiter bit is on the slot) and
#      caw_inject_giveup_pause_ms (the give-up drop waits), with caw_giveup_tenure_guard=$GUARD; R converts
#      to EX in the background: it registers as an upgrading waiter (H holds PR), the wait expires, and the
#      give-up drop pauses (P-CAW-GIVEUP-PAUSE start).
#   3. Inside the pause H unlocks: its release finds R the only PR holder and EX's nominee and hands R the
#      lock (PR -> EX in one swap).
#   4. The pause ends, R's drop runs (P6H-ABORT-RECONCILE: a grant landed for the abandoned acquire), and
#      the convert returns.
#   5. R reports its tenures and its bits on the slot (P-CAW-UPGPROBE-STATE); the slot is read off the
#      platter (tools/caw_slotdump).
#   6. H locks EX in the background; after HOLD_S s it either has the lock (the control's violation: R's PR
#      tenure is still published) or is still waiting; then R unlocks and H's lock must be granted.
# Verdict lines:
#   EXPOSED = R's pause ran, H's unlock returned 0 inside it, and R's drop met the handed-off grant
#     (P6H-ABORT-RECONCILE on R).  Not exposed = VACUOUS (exit 2).
#   GUARD=0 (control) DEMONSTRATED = exposed, R's tenure_mask shows PR (0x8), R holds nothing on the slot
#     (held=0/-1, and no bit of R's in the platter row), and H's EX was granted while R's PR tenure stood.
#   GUARD=1 (fix) PASS = exposed, P-CAW-GIVEUP-RESTORE on R, R held=PR (3) with its bit in the row, H's EX
#     NOT granted within HOLD_S s while R held PR, then granted inside the 30 s stall bar after R unlocked;
#     no kernel fault.
# Usage: GUARD=0|1 tests/caw_giveup_handoff_lap.sh <label>
# Bound (derived): power-up 102 s (+240 ceiling for the host power lock, recorded) + prep_cluster 300 (as
#   tests/caw_grant_hard_lap.sh) + the probe: locks 2 x 30 + convert (pause 4 + drop) 40 + H unlock 30 +
#   state 30 + slot read 60 + H EX 40 + R unlock 30 + captures 4 x 30 = 410 -> 1052 s; bound 1100.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
GUARD=${GUARD:-}
case "$GUARD" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args GUARD must be 0 or 1"; exit 2 ;; esac
PAUSE_MS=${PAUSE_MS:-4000}
HOLD_S=${HOLD_S:-5}
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
H=${MXFS_NODE_LIST%%,*}; R=${MXFS_NODE_LIST#*,}; R=${R%%,*}
[ -n "$H" ] && [ -n "$R" ] && [ "$H" != "$R" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes need two pool nodes"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cawgiveuphandoff_g${GUARD}_$LABEL
mkdir -p "$OUT"
SSH="$HERE/tools/mxfs_sshpass.sh"
DUMP=/src/mxfs/tools/caw_slotdump
P=/sys/module/mxfs/parameters
STALL=$(python3 -c "import json;print(json.load(open('$HERE/data/release_policy.json'))['stall_limit_s'])")
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
on() { timeout "${3:-30}" "$SSH" "$1" "$2" </dev/null 2>/dev/null; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
probe() {  # <node> <cmd> [bound]: prints the write's exit status
    on "$1" "f=\$(ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe | head -1); echo $2 > \$f 2>/dev/null; echo \$?" "${3:-30}"
}
echo "=== caw_giveup_handoff_lap label=$LABEL GUARD=$GUARD pause=${PAUSE_MS}ms hold=${HOLD_S}s config=$MXFS_CONFIG H=$H R=$R module=$(modinfo -F srcversion ./mxfs.ko 2>/dev/null) $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$H" "$R" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $H $R"
ensure_src_or_abort "$H" "$R"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
DEV=$(rs 15 "$H" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] || abort device "no mxfs mount on $H after the prep"
for h in "$H" "$R"; do
    for k in caw_inject_giveup_pause_ms caw_inject_wait_expire; do
        [ "$(on "$h" "[ -w $P/$k ] && echo Y")" = Y ] || abort module "$h's module has no $P/$k"
    done
    [ "$(on "$h" "ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe >/dev/null 2>&1 && echo Y")" = Y ] || abort module "$h has no caw_upgrade_probe"
    # GUARD=1 drove a give-up restore switch that was withdrawn when the record was disproved (no production
    # caller reaches the give-up drop as an upgrader); GUARD now only labels the arm
done
T0R=$(on "$R" "date +%s"); T0H=$(on "$H" "date +%s")

# 1. both lock PR
h1=$(probe "$H" 1); r1=$(probe "$R" 1)
echo "--- PR locks: H rc=$h1 R rc=$r1"
[ "$h1" = 0 ] && [ "$r1" = 0 ] || abort locks "PR locks failed (H $h1, R $r1)"
on "$R" "echo 5 > \$(ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe | head -1)" > /dev/null
INO=$(on "$R" "journalctl -k --since @$T0R --no-pager -o cat | grep -o 'P-CAW-UPGPROBE-STATE ino=[0-9]*' | tail -1 | sed 's/.*ino=//'")
echo "--- key ino=${INO:-?}"

# 2. R arms and converts in the background
on "$R" "echo 1 > $P/caw_inject_wait_expire; echo $PAUSE_MS > $P/caw_inject_giveup_pause_ms" > /dev/null
on "$R" "f=\$(ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe | head -1); nohup sh -c \"echo 2 > \$f; echo CONVERT_RC=\\\$? > /tmp/cgho.convert\" >/dev/null 2>&1 & echo started" > /dev/null
paused=0
for i in $(seq 1 20); do
    if on "$R" "journalctl -k --since @$T0R --no-pager -o cat | grep -q 'P-CAW-GIVEUP-PAUSE start'" ; then paused=1; break; fi
    sleep 0.5
done
echo "--- R's give-up pause started: $paused"

# 3. H unlocks inside the pause
hu=$(probe "$H" 3)
hu_t=$(date -u +%FT%TZ)
echo "--- H unlock rc=$hu at $hu_t"

# 4. R's convert returns
for i in $(seq 1 30); do
    c=$(on "$R" "cat /tmp/cgho.convert 2>/dev/null")
    [ -n "$c" ] && break
    sleep 1
done
echo "--- R's convert: ${c:-<not returned>}"
on "$R" "echo 0 > $P/caw_inject_wait_expire; echo 0 > $P/caw_inject_giveup_pause_ms" > /dev/null

# 5. R's state and the platter
probe "$R" 5 > /dev/null
on "$R" "journalctl -k --since @$T0R --no-pager -o cat" 30 > "$OUT/r_kmsg_a.txt"
grep -E 'P-CAW-GIVEUP-PAUSE|P6H-ABORT-RECONCILE|P-CAW-GIVEUP-RESTORE|P-CAW-UPGPROBE' "$OUT/r_kmsg_a.txt" | sed 's/ -- .*//' | sed "s/^/  $R: /"
state=$(grep -o 'P-CAW-UPGPROBE-STATE .*' "$OUT/r_kmsg_a.txt" | tail -1)
tmask=$(sed -n 's/.*tenure_mask=\(0x[0-9a-f]*\).*/\1/p' <<<"$state")
rheld=$(sed -n 's/.* held=\(-\?[0-9]*\).*/\1/p' <<<"$state")
pause_end=$(grep -c 'P-CAW-GIVEUP-PAUSE end' "$OUT/r_kmsg_a.txt")
abort_rec=$(grep -c 'P6H-ABORT-RECONCILE' "$OUT/r_kmsg_a.txt")
restore=$(grep -c 'P-CAW-GIVEUP-RESTORE' "$OUT/r_kmsg_a.txt")
row=""
[ -n "$INO" ] && row=$(on "$H" "$DUMP $DEV --type inode --max 200000 | grep -E ' ino=$INO '" 60)
echo "--- slot: ${row:-<none: no live slot>}"
echo "--- R: tenure_mask=${tmask:-?} held=${rheld:-?} abort_reconcile=$abort_rec restore=$restore pause_end=$pause_end"

# 6. H locks EX in the background; R unlocks after HOLD_S
on "$H" "f=\$(ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe | head -1); rm -f /tmp/cgho.hex; nohup sh -c \"s=\\\$(date +%s%N); echo 4 > \$f; echo HEX_RC=\\\$? HEX_MS=\\\$(( (\\\$(date +%s%N) - s) / 1000000 )) > /tmp/cgho.hex\" >/dev/null 2>&1 & echo started" > /dev/null
sleep "$HOLD_S"
early=$(on "$H" "cat /tmp/cgho.hex 2>/dev/null")
echo "--- H's EX after ${HOLD_S}s while R holds its tenure: ${early:-<still waiting>}"
ru=$(probe "$R" 3)
echo "--- R unlock rc=$ru"
for i in $(seq 1 "$STALL"); do
    late=$(on "$H" "cat /tmp/cgho.hex 2>/dev/null")
    [ -n "$late" ] && break
    sleep 1
done
echo "--- H's EX finally: ${late:-<not granted in ${STALL}s>}"
probe "$H" 3 > /dev/null

on "$R" "journalctl -k --since @$T0R --no-pager -o cat" 30 > "$OUT/r_kmsg.txt"
on "$H" "journalctl -k --since @$T0H --no-pager -o cat" 30 > "$OUT/h_kmsg.txt"
bad=$(cat "$OUT/r_kmsg.txt" "$OUT/h_kmsg.txt" | grep -cE 'BUG:|WARNING:|Oops|general protection|Kernel panic|blocked for more than')

exposed=0
[ "$paused" = 1 ] && [ "$hu" = 0 ] && [ "$abort_rec" -ge 1 ] && [ "$pause_end" -ge 1 ] && exposed=1
early_granted=0; case "$early" in HEX_RC=0*) early_granted=1 ;; esac
late_ok=0; case "$late" in HEX_RC=0*) late_ok=1 ;; esac
pr_tenure=0; [ -n "$tmask" ] && [ $(( tmask & 0x8 )) -ne 0 ] && pr_tenure=1
echo "RESULT arm=$([ "$GUARD" = 1 ] && echo fix || echo control) exposed=$exposed convert='${c:-?}' tenure_mask=${tmask:-?} r_held=${rheld:-?} pr_tenure=$pr_tenure restore=$restore h_ex_early='${early:-waiting}' h_ex_late='${late:-none}' faults=$bad evidence=$OUT"
if [ "$exposed" != 1 ]; then
    echo "RESULT: VACUOUS label=$LABEL the handoff did not land inside R's give-up (paused=$paused h_unlock=$hu abort_reconcile=$abort_rec)"
    exit 2
fi
if [ "$GUARD" = 0 ]; then
    if [ "$pr_tenure" = 1 ] && [ "${rheld:-0}" -le 0 ] && [ "$early_granted" = 1 ]; then
        echo "RESULT: PASS label=$LABEL control DEMONSTRATED: R's PR tenure stood with no bit of R's on the slot, and H was granted EX beside it"
        exit 0
    fi
    echo "RESULT: FAIL label=$LABEL control NOT DEMONSTRATED (pr_tenure=$pr_tenure r_held=${rheld:-?} h_early_granted=$early_granted)"
    exit 1
fi
if [ "$restore" -ge 1 ] && [ "${rheld:-0}" = 3 ] && [ "$early_granted" = 0 ] && [ "$late_ok" = 1 ] && [ "$bad" = 0 ]; then
    echo "RESULT: PASS label=$LABEL fix: R's PR bit kept by the give-up swap, H's EX waited for R's unlock and was then granted"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL fix (restore=$restore r_held=${rheld:-?} h_early_granted=$early_granted h_late_ok=$late_ok faults=$bad)"
exit 1
