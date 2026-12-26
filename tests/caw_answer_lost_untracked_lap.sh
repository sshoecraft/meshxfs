#!/bin/bash
# caw_answer_lost_untracked_lap.sh — D-CAW-ANSWER-LOST-GRANT-TAKEN-UNTRACKED-PAST-A-CLEAN-DEPARTURE
#
# A grant swap whose answer is lost is sent again; when a peer has written the slot in between, the copy sent again
# miscompares against an image that is no longer the swap's (P-CAW-ANSWER-LOST-UNRESOLVED) and caw_slot_amb returns
# -EAGAIN.  The acquire re-reads, finds the holder bit its own first copy set, and returns success through the
# already-held arm.  With caw_untracked_live_track=0 (as before) the slot is not entered in the held list
# (P226-UNTRACKED-HOLD-TAKEN): the lock is held and a tenure recorded, but release_all walks only the held list.
# With 1 the arm tracks the slot (P226-LIVE-HOLD-TRACKED).
#
# Directed, at the DLM level, on the reserved pseudo-inode key of debugfs caw_upgrade_probe (no XFS allocation can
# mint it; both nodes suppress its BAST).  Two pool nodes, H and R, a fresh 2/disk/caw/direct pair:
#   1. H locks PR on the key (the slot is live, H's bit on it).
#   2. R sets caw_untracked_live_track=$TRACK and arms caw_inject_answer_lost_ino=<key>, caw_inject_answer_lost_n=1
#      and caw_inject_answer_lost_pause_ms; R locks PR in the background: its compatible-add swap lands, its answer is
#      reported lost, and the copy to send again waits (P-CAW-ANSWER-LOST-PAUSE start).
#   3. Inside the pause H unlocks: the peer write between the lost answer and the retry.
#   4. The pause ends; R's retry miscompares and is unresolved; R re-reads and takes its own bit; the lock returns 0.
#   5. R reports its tenures and bits (P-CAW-UPGPROBE-STATE); the slot is read off the platter (tools/caw_slotdump).
#   6. R unmounts, the lock still held (a cached lock at unmount); its departure window is kept.
#   7. The slot is read off the platter again; then H locks EX and is given the stall bar.
# Verdict lines:
#   EXPOSED = the injection hit the key's swap, the retry was UNRESOLVED, R's lock returned 0, R's PR bit was on the
#     platter before the unmount, and the arm printed one of its two lines for the key.  Not exposed = VACUOUS (exit 3).
#   TRACK=0 (control) DEMONSTRATED = exposed, P226-UNTRACKED-HOLD-TAKEN for the key and no tracked line, the unmount
#     rc 0 with no P-DEPART-UNCLEAN line, and R's holder bit still on the platter after it.  H's EX is recorded.
#   TRACK=1 (fix) PASS = exposed, P226-LIVE-HOLD-TRACKED for the key and no untracked line, the unmount rc 0 with no
#     P-DEPART-UNCLEAN line, no bit of R's on the platter after it, H's EX granted inside the stall bar, no kernel fault.
# Usage: TRACK=0|1 tests/caw_answer_lost_untracked_lap.sh <label>
# Bound (derived): lapq_cgo1's two laps of tests/caw_giveup_handoff_lap.sh (power-up, prep_cluster, two PR locks, a
#   convert, a report, one slot row, a 5 s EX hold) took 101 and 117 s; twice the larger, 234 s, plus what this lap
#   adds and that lap did not measure, each at its own inner bound: the pause 6, the unmount 90, a second slot row 60,
#   H's EX wait at the stall bar 30 = 420 s; line bound 420 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TRACK=${TRACK:-}
case "$TRACK" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args TRACK must be 0 or 1"; exit 2 ;; esac
PAUSE_MS=${PAUSE_MS:-6000}   # the peer's unlock is two ssh round trips after the pause is seen to start
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
H=${MXFS_NODE_LIST%%,*}; R=${MXFS_NODE_LIST#*,}; R=${R%%,*}
[ -n "$H" ] && [ -n "$R" ] && [ "$H" != "$R" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes need two pool nodes"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cawanswerlostuntracked_t${TRACK}_$LABEL
mkdir -p "$OUT"
STALL=$(python3 -c "import json;print(json.load(open('$HERE/data/release_policy.json'))['stall_limit_s'])")
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
. "$HERE/tests/lib/caw_probe_lap.sh"
P=$CPL_P
s0=$(date +%s)
echo "=== caw_answer_lost_untracked_lap label=$LABEL TRACK=$TRACK pause=${PAUSE_MS}ms key_offset=${CPL_KEY_OFFSET:-65} config=$MXFS_CONFIG H=$H R=$R module=$(modinfo -F srcversion ./mxfs.ko 2>/dev/null) $(date -u +%FT%TZ) ==="

pair_up
need_params "$R" caw_untracked_live_track caw_inject_answer_lost_n caw_inject_answer_lost_ino caw_inject_answer_lost_pause_ms caw_untracked_live_tracked caw_untracked_hold_left
echo "--- pair up: dev=$DEV H slot=$HSLOT R slot=$RSLOT (+$(( $(date +%s) - s0 ))s)"

# 1. H holds PR; the key
h1=$(probe "$H" 1)
[ "$h1" = 0 ] || abort locks "H's PR lock failed (shell status $h1)"
key_ino_into INO "$H"
echo "--- key ino=$INO, H holds PR"

# 2. R arms and locks PR in the background
on "$R" "echo $TRACK > $P/caw_untracked_live_track; echo $INO > $P/caw_inject_answer_lost_ino; echo $PAUSE_MS > $P/caw_inject_answer_lost_pause_ms; echo 1 > $P/caw_inject_answer_lost_n" > /dev/null
probe_bg "$R" 1 /tmp/cpl.rlock
paused=0
for i in $(seq 1 20); do
    if kmsg_has "$R" "$T0R" 'P-CAW-ANSWER-LOST-PAUSE start'; then paused=1; break; fi
    sleep 0.5
done
echo "--- R's lost-answer pause started: $paused"

# 3. the peer write inside the pause
hu=$(probe "$H" 3)
echo "--- H unlock (the peer write) shell status=$hu"

# 4. R's lock returns
rl=""
for i in $(seq 1 $(( PAUSE_MS / 1000 + 30 ))); do
    rl=$(on "$R" "cat /tmp/cpl.rlock 2>/dev/null")
    [ -n "$rl" ] && break
    sleep 1
done
echo "--- R's PR lock: ${rl:-<not returned>}"
on "$R" "echo 0 > $P/caw_inject_answer_lost_n; echo 0 > $P/caw_inject_answer_lost_ino; echo 0 > $P/caw_inject_answer_lost_pause_ms" > /dev/null

# 5. R's state and the platter
probe "$R" 5 > /dev/null
kmsg_into "$OUT/r_kmsg_a.txt" "$R" "$T0R"
grep -aE 'P-CAW-ANSWER-LOST|P226-UNTRACKED-HOLD-TAKEN|P226-LIVE-HOLD-TRACKED|P226-INHERITED-HOLD-TRACKED|P225-ADOPT-RETAINED|P-CAW-UPGPROBE' "$OUT/r_kmsg_a.txt" | sed 's/ -- .*//' | cut -c1-240 | sed "s/^/  $R: /"
count_file_into inject "$OUT/r_kmsg_a.txt" 'P-CAW-ANSWER-LOST-INJECT'
count_file_into unres "$OUT/r_kmsg_a.txt" 'P-CAW-ANSWER-LOST-UNRESOLVED'
count_file_into landed "$OUT/r_kmsg_a.txt" 'P-CAW-ANSWER-LOST-LANDED'
count_file_into taken "$OUT/r_kmsg_a.txt" "P226-UNTRACKED-HOLD-TAKEN type=[0-9]* ino=$INO "
count_file_into tracked "$OUT/r_kmsg_a.txt" "P226-LIVE-HOLD-TRACKED type=[0-9]* ino=$INO "
count_file_into inherited "$OUT/r_kmsg_a.txt" "P226-INHERITED-HOLD-TRACKED type=[0-9]* ino=$INO "
rlock_rc=$(probe_rc "$OUT/r_kmsg_a.txt" 1 "$INO")
state=$(grep -ao 'P-CAW-UPGPROBE-STATE .*' "$OUT/r_kmsg_a.txt" | tail -1)
tmask=$(sed -n 's/.*tenure_mask=\(0x[0-9a-f]*\).*/\1/p' <<<"$state")
rheld=$(sed -n 's/.* held=\(-\?[0-9]*\).*/\1/p' <<<"$state")
cnt_tracked=$(on "$R" "cat $P/caw_untracked_live_tracked"); cnt_left=$(on "$R" "cat $P/caw_untracked_hold_left")
slot_row_into row1 before "$INO"
r_pr1=$(has_bit "$row1" pr "$RSLOT")
echo "--- slot before the unmount: ${row1:-<none: no live slot>}"
echo "--- R: lock_rc=${rlock_rc:-?} tenure_mask=${tmask:-?} held=${rheld:-?} inject=$inject unresolved=$unres landed=$landed taken=$taken tracked=$tracked counters tracked=${cnt_tracked:-?} left=${cnt_left:-?}"

# 6. R unmounts with the lock held
depart_into urc unclean clean "$R" r
echo "--- R unmount rc=$urc unclean_lines=$unclean departed_clean_lines=$clean"

# 7. the platter after the departure; H's EX against the stall bar
slot_row_into row2 after "$INO"
r_h2=$(holder_bit "$row2" "$RSLOT")
echo "--- slot after the unmount: ${row2:-<none: no live slot>}"
peer_ex_into hex hex_ok hex_ms "$STALL"
echo "--- H's EX within ${STALL}s: $hex"
[ "$hex_ok" = 1 ] && probe "$H" 3 > /dev/null
kmsg_into "$OUT/r_kmsg.txt" "$R" "$T0R"
kmsg_into "$OUT/h_kmsg.txt" "$H" "$T0H"
bad=$(cat "$OUT/r_kmsg.txt" "$OUT/h_kmsg.txt" | grep -acE "$CPL_FAULTRX")
[ "$hex_ok" = 1 ] || pair_destroy

exposed=0
[ "$paused" = 1 ] && [ "$hu" = 0 ] && [ "$inject" -ge 1 ] && [ "$unres" -ge 1 ] && [ "${rlock_rc:-x}" = 0 ] && [ "$r_pr1" = 1 ] && [ $(( taken + tracked )) -ge 1 ] && exposed=1
summary="arm=$([ "$TRACK" = 1 ] && echo fix || echo control) exposed=$exposed paused=$paused h_unlock=$hu inject=$inject unresolved=$unres landed=$landed r_lock_rc=${rlock_rc:-?} taken=$taken tracked=$tracked inherited=$inherited tenure_mask=${tmask:-?} r_held=${rheld:-?} r_pr_before=$r_pr1 umount_rc=$urc unclean_lines=$unclean clean_lines=$clean r_holder_after=$r_h2 h_ex_ok=$hex_ok h_ex_ms=${hex_ms:-none} stall_s=$STALL faults=$bad wall=$(( $(date +%s) - s0 ))s evidence=$OUT"
if [ "$exposed" != 1 ]; then
    # the acquire did not take its own lost-answer bit through the closed-window arm
    echo "RESULT: VACUOUS label=$LABEL $summary"
    exit 3
fi
if [ "$TRACK" = 0 ]; then
    # DEMONSTRATED: taken untracked, a clean unmount, and R's holder bit still on the platter
    if [ "$taken" -ge 1 ] && [ "$tracked" = 0 ] && [ "$urc" = 0 ] && [ "$unclean" = 0 ] && [ "$r_h2" = 1 ]; then
        echo "RESULT: PASS label=$LABEL control=DEMONSTRATED $summary"
        exit 0
    fi
    echo "RESULT: FAIL label=$LABEL control=NOT-DEMONSTRATED $summary"
    exit 1
fi
if [ "$tracked" -ge 1 ] && [ "$taken" = 0 ] && [ "$urc" = 0 ] && [ "$unclean" = 0 ] && [ "$r_h2" = 0 ] && [ "$hex_ok" = 1 ] && [ "$bad" = 0 ]; then
    echo "RESULT: PASS label=$LABEL $summary"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL $summary"
exit 1
