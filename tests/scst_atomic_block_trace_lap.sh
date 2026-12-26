#!/bin/bash
# tests/scst_atomic_block_trace_lap.sh — measure, on the target, how long SCST
# holds heartbeat commands back on its SCSI-atomic overlap rule while
# sustained_io runs at 8 nodes (hypothesis H-SIO5 of
# D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132).
#
#   tests/scst_atomic_block_trace_lap.sh <label>
#     [MXFS_CONFIG=8/net/mesh/direct MXFS_GROUP=g8]
#
# H-SIO5: the beat is a COMPARE AND WRITE of the node's slot and the monitor's
# table read covers every slot, so on SCST (scst_check_scsi_atomicity: a command
# waits for each earlier-admitted command whose range overlaps it when either is
# a CAW) every node's table read waits behind every earlier beat and every beat
# behind every earlier table read: one serialised queue for the cluster, whose
# cycle settles near 2N x the per-command service time under bulk load.
# Prediction: with SCST's 'block' trace on, the heartbeat region's READ(16) and
# COMPARE AND WRITE commands show blocked times that are most of the 2.0-3.0 s
# their nodes report as P-HB-IO-LATE held_ms, blocked by the other nodes' CAWs
# and table reads.  DISPROVED if those blocked times are small (tens of ms) while
# the nodes still see 2 s heartbeat latencies: the time is then in the backing
# I/O, not in the serialisation.
#
# THE TRACE FLAG IS THE ONE THAT WEDGED CLYDE ON 2026-08-20 (scripts/
# clyde_preflight.sh: 1.07M host kernel lines in 98 minutes, left on).  So:
#   - it is on only for the row: set after the prep, cleared when the row ends;
#   - an EXIT trap restores the exact mask read before (also on a kill);
#   - a detached failsafe clears it after the row's budget + 60 s whatever
#     happens to this script;
#   - a watchdog samples the host log's line rate every 5 s and clears the flag
#     the first time it exceeds 40 lines/s over 10 s (TRACE-CUT), below the
#     guard's 60 lines/s flood trip;
#   - the row runs with MXFS_PREFLIGHT_ALLOW_TRACE=1, the preflight's own
#     override for a trace investigation (it still warns); no other preflight
#     check is relaxed, and the prep runs with the default preflight before the
#     flag is set.
# Host kernel lines are followed with `sudo dmesg -W` (new messages only) into
# the evidence directory for the row's window.
#
# budget: prep_cluster's own 300 s + sustained_io's own 136 s + the follower,
# flag and copy steps ~20 s = 456 s; every step carries its own timeout.
set -u
LABEL=${1:?usage: tests/scst_atomic_block_trace_lap.sh <label>}
CONFIG=${MXFS_CONFIG:-8/net/mesh/direct}
GROUP=${MXFS_GROUP:-g8}
ROW_S=136
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_scstblk_$LABEL
mkdir -p "$OUT"
say() { echo "$*" | tee -a "$OUT/lap.log"; }
TL=/sys/kernel/scst_tgt/trace_level
say "=== scst_atomic_block_trace_lap label=$LABEL config=$CONFIG group=$GROUP $(date -u +%FT%TZ) ==="
[ "$(systemctl is-active mxfs-clyde-guard.service 2>/dev/null)" = active ] || { say "RESULT: ABORT label=$LABEL reason=guard-not-active"; exit 2; }
[ -e .rig_halt ] && { say "RESULT: ABORT label=$LABEL reason=rig-halt-present"; exit 2; }
MASK0=$(sudo -n head -1 "$TL" 2>/dev/null)
[ -n "$MASK0" ] || { say "RESULT: ABORT label=$LABEL reason=trace_level-unreadable"; exit 2; }
say "mask before: $MASK0"
case " $(printf '%s' "$MASK0" | tr '|' ' ') " in *" block "*) say "RESULT: ABORT label=$LABEL reason=block-already-on"; exit 2 ;; esac

restore() {
    # one pair of writes, then a read-back: back to exactly the mask read above
    sudo -n sh -c "echo 'del block' > $TL" 2>/dev/null
    local now; now=$(sudo -n head -1 "$TL" 2>/dev/null)
    say "mask restored: $now"
    case " $(printf '%s' "$now" | tr '|' ' ') " in *" block "*) say "WARN: block still set after restore" ;; esac
}
FOLLOW_PID=""; WATCH_PID=""
cleanup() {
    restore
    [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null
    [ -n "$FOLLOW_PID" ] && sudo -n kill "$FOLLOW_PID" 2>/dev/null
}
trap cleanup EXIT

MXFS_FORCE_PREP=1 timeout 330 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1 < /dev/null
prc=$?
say "STAGE prep rc=$prc ($(grep -a -E 'prep_cluster OK|ABORT' "$OUT/prep.log" | tail -1 | cut -c1-120))"
[ "$prc" = 0 ] || { say "RESULT: ABORT label=$LABEL stage=prep rc=$prc evidence=$OUT"; exit 1; }

# the follower first, so the flag's first line is in it
sudo -n timeout $(( ROW_S + 120 )) dmesg -W > "$OUT/host_kmsg.txt" 2>&1 &
FOLLOW_PID=$!
sleep 1
# the failsafe outlives this script: it clears the flag after the row's budget
# + 60 s whatever has happened here (setsid, so a kill of this lap leaves it)
setsid sh -c "sleep $(( ROW_S + 60 )); sudo -n sh -c \"echo 'del block' > $TL\" 2>/dev/null" > /dev/null 2>&1 < /dev/null &
sudo -n sh -c "echo 'add block' > $TL" 2>/dev/null
MASK1=$(sudo -n head -1 "$TL" 2>/dev/null)
say "mask during the row: $MASK1"
case " $(printf '%s' "$MASK1" | tr '|' ' ') " in *" block "*) ;; *) say "RESULT: ABORT label=$LABEL reason=block-did-not-set"; exit 2 ;; esac

( prev=$(wc -l < "$OUT/host_kmsg.txt"); hot=0
  while sleep 5; do
      n=$(wc -l < "$OUT/host_kmsg.txt"); r=$(( (n - prev) / 5 )); prev=$n
      echo "$(date -u +%T) host_kmsg_lines=$n rate=${r}/s" >> "$OUT/rate.log"
      if [ "$r" -gt 40 ]; then hot=$((hot + 1)); else hot=0; fi
      if [ "$hot" -ge 2 ]; then
          sudo -n sh -c "echo 'del block' > $TL" 2>/dev/null
          echo "$(date -u +%T) TRACE-CUT rate=${r}/s over 10 s" >> "$OUT/rate.log"
          break
      fi
  done ) &
WATCH_PID=$!

MXFS_PREFLIGHT_ALLOW_TRACE=1 MXFS_KEEP_ARTIFACTS=1 ./run.sh "$CONFIG" --group "$GROUP" sustained_io > "$OUT/row.log" 2>&1 < /dev/null
rrc=$?
restore
kill "$WATCH_PID" 2>/dev/null; WATCH_PID=""
sleep 2
sudo -n kill "$FOLLOW_PID" 2>/dev/null; FOLLOW_PID=""
say "STAGE row rc=$rrc ($(grep -a -E '^\s*(PASS|FAIL)\s+sustained_io' "$OUT/row.log" | tail -1 | cut -c1-160))"
grep -a -E 'logs: ' "$OUT/row.log" | tail -1 | sed 's/^/    /' | tee -a "$OUT/lap.log"
cut=0; grep -q TRACE-CUT "$OUT/rate.log" 2>/dev/null && cut=1
say "host kmsg lines=$(wc -l < "$OUT/host_kmsg.txt") max_rate=$(sed -n 's/.* rate=\([0-9]*\)\/s.*/\1/p' "$OUT/rate.log" 2>/dev/null | sort -n | tail -1)/s trace_cut=$cut"
python3 tests/scst_atomic_block_analyze.py "$OUT/host_kmsg.txt" > "$OUT/analysis.txt" 2>&1
sed 's/^/    /' "$OUT/analysis.txt" | tee -a "$OUT/lap.log"
say "RESULT: label=$LABEL row_rc=$rrc trace_cut=$cut evidence=$OUT"
