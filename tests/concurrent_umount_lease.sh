#!/bin/bash
#
# concurrent_umount_lease.sh — a peer's GOODBYE delivered while this node's
# DLM teardown is past the lease stop must not reach a freed lease context.
#
# 0.89.84 oopsed in tests/packaged_round.sh: both nodes unmounted at once,
# test3's teardown freed the lease context and only later stopped the peer
# transport, and test4's GOODBYE made test3's peer receive thread call
# mxfs_lease_unregister_node on the freed context.  SLUB's freelist pointer
# sits at offset 0x1000 of that 8 KiB object, where node_count is, so the
# shift of nodes[] ran with a length of ~35 GB (memmove oops in mxfs-worker).
#
# The window between the lease stop and the peer shutdown is milliseconds,
# so the victim's teardown is held open there with the one-shot knob
# dbg_teardown_lease_hold_ms, and the peer unmounts inside the hold:
#
#   1. a fresh cluster of CONFIG (default 2/net/mesh/direct) on the two pool
#      nodes in MXFS_NODE_LIST (a lap queue with #@pool 2 sets it):
#      ./run.sh $CONFIG --pool prep_cluster
#   2. arm the hold on the victim, unmount the victim in the background
#   3. when the victim logs P-DBG-TEARDOWN-LEASE-HOLD, unmount the peer
#   4. both unmounts must finish; the victim's log must show no
#      P-LEASE-COUNT-INSANE, BUG or Oops, and the path under test must have
#      run inside the hold:
#        REQUIRE_GOODBYE=1 (default): the peer's GOODBYE received (the peer
#          receive thread's unregister, the 0.89.84 crash)
#        REQUIRE_HB=1: P-CLEAN-DEPART-RETIRE for the peer (the heartbeat
#          monitor's clean-departure callback, v5_clean_depart_cb, which
#          unregisters too: 0.89.77's teardown freed the lease before it
#          stopped the heartbeat, and lapq_v77a oopsed there,
#          D-LEASE-UNREGISTER-MEMMOVE-27GB-FROM-CLEAN-DEPART-CB-OOPSED-A-NODE)
#      A required path that did not run inside the hold makes the run VOID.
#      A CAW mount has no GOODBYE: run it with REQUIRE_GOODBYE=0 REQUIRE_HB=1.
#
# P-LEASE-COUNT-INSANE is the detector: mxfs_lease_unregister_node refuses a
# node_count outside 0..MXFS_MAX_NODES, which only a freed context produces,
# so the unfixed ordering shows it on every run whatever sign the garbage
# count has, instead of oopsing about half the time.
#
# Budgets: prep_cluster measured 39 s on the QNAP LUN (run.sh enforces it);
# a clean 2-node TCP unmount measured 35-80 s with the peer mounted, doubled
# -> UMOUNT_S=160; the hold is HOLD_MS (default 20 s) on top of the
# victim's unmount.
#
# Usage: MXFS_NODE_LIST=<victim,peer[,witness]> [CONFIG=2/net/mesh/direct] [REQUIRE_GOODBYE=1]
#        [REQUIRE_HB=0] tests/concurrent_umount_lease.sh [label] [hold_ms]
#   Exit 0 PASS, 1 FAIL, 3 VOID (a required path did not run inside the hold).
#   Evidence: /mxfs/evidence/concurrent_umount_lease/<stamp>/.
#
set -u

LABEL="${1:-cul}"
HOLD_MS="${2:-20000}"
NL="${MXFS_NODE_LIST:?MXFS_NODE_LIST: the pool nodes (a lap queue with #@pool 2 or 3 sets it)}"
V="${NL%%,*}"; P="${NL#*,}"; P="${P%%,*}"
# an optional third node, the WITNESS, stays mounted through the hold: with SCSI-PR fencing a clean release is
# RETIRE_PENDING until a node that is still a full member proves the key retired and stamps the slot clean, and a
# victim already tearing down does not; the victim's still-running heartbeat monitor then reads that clean stamp
# and runs the clean-departure callback (dlm/disklock.c, hb_clean_empty_match -> clean_depart_cb) inside the hold
W=$(echo "$NL" | cut -d, -f3)
CONFIG="${CONFIG:-2/net/mesh/direct}"
REQUIRE_GOODBYE="${REQUIRE_GOODBYE:-1}"
REQUIRE_HB="${REQUIRE_HB:-0}"
UMOUNT_S=160
MNT=/mnt/shared
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SSH="$HERE/tools/mxfs_sshpass.sh"
EV="/mxfs/evidence/concurrent_umount_lease/$(date +%Y%m%dT%H%M%S)"
mkdir -p "$EV"
exec > >(tee -a "$EV/run.log") 2>&1
say() { echo "[$(date +%T)] $*"; }
fail() { say "FAIL: $*"; say "RESULT: FAIL label=$LABEL why=[$*] evidence=$EV"; exit 1; }
on() { local h=$1 t=$2; shift 2; timeout "$t" "$SSH" "$h" "$@" 2>&1 | grep --line-buffered -v -E "^Warning: Permanently|^$|Unauthorized access|authorized user, disconnect"; return "${PIPESTATUS[0]}"; }

say "label=$LABEL config=$CONFIG victim=$V peer=$P witness=${W:-none} hold_ms=$HOLD_MS require_goodbye=$REQUIRE_GOODBYE require_hb=$REQUIRE_HB evidence=$EV"
say "build: $(modinfo -F srcversion "$HERE/mxfs.ko")"

# --- 1. fresh cluster
(cd "$HERE" && ./run.sh "$CONFIG" --pool prep_cluster) > "$EV/prep_cluster.log" 2>&1 || { tail -20 "$EV/prep_cluster.log"; fail "prep_cluster"; }
for h in $V $P $W; do
    on $h 20 "grep -c ' $MNT mxfs ' /proc/mounts; cat /sys/module/mxfs/srcversion" > "$EV/mounted_$h.log"
    [ "$(head -1 "$EV/mounted_$h.log")" = 1 ] || fail "$h is not mounted after prep_cluster"
done
say "both mounted, srcversion $(tail -1 "$EV/mounted_$V.log")"
on $V 10 "dmesg -C" >/dev/null

# --- 2. hold the victim's teardown past the lease stop
on $V 10 "echo $HOLD_MS > /sys/module/mxfs/parameters/dbg_teardown_lease_hold_ms" || fail "arming the hold"
T0=$(date +%s)
on $V $UMOUNT_S "timeout $((UMOUNT_S - 10)) umount $MNT; echo umount_rc=\$?" > "$EV/umount_$V.log" 2>&1 &
VPID=$!

# --- 3. the peer unmounts inside the hold
held=0
while [ $(( $(date +%s) - T0 )) -lt $UMOUNT_S ]; do
    on $V 10 "dmesg | grep -q P-DBG-TEARDOWN-LEASE-HOLD" && { held=1; break; }
    kill -0 $VPID 2>/dev/null || break
    sleep 1
done
[ $held = 1 ] || { wait $VPID; fail "the victim never reached the hold (umount_$V.log: $(tr '\n' ' ' < "$EV/umount_$V.log"))"; }
say "victim held after the lease stop at +$(( $(date +%s) - T0 )) s; unmounting $P"
on $P $UMOUNT_S "timeout $((UMOUNT_S - 10)) umount $MNT; echo umount_rc=\$?" > "$EV/umount_$P.log" 2>&1
wait $VPID
say "unmounts done at +$(( $(date +%s) - T0 )) s"
if [ -n "$W" ]; then
    on $W $UMOUNT_S "timeout $((UMOUNT_S - 10)) umount $MNT; echo umount_rc=\$?" > "$EV/umount_$W.log" 2>&1
    say "witness $W unmounted: $(tr '\n' ' ' < "$EV/umount_$W.log")"
fi

# --- 4. verdict
on $V 20 "dmesg" > "$EV/dmesg_$V.log"
on $P 20 "dmesg | tail -300" > "$EV/dmesg_$P.log"
grep -h -E "P-DBG-TEARDOWN-LEASE-HOLD|P-GOODBYE-RX|P-GOODBYE-SENT|P-CLEAN-DEPART-RETIRE|P-LEASE-COUNT-INSANE|BUG:|Oops|DLM shutting down|heartbeat stopped|DLM shutdown complete" "$EV/dmesg_$V.log" | cut -c1-200
v=PASS; void=""
grep -q "umount_rc=0" "$EV/umount_$V.log" || { say "victim unmount: $(tr '\n' ' ' < "$EV/umount_$V.log")"; v=FAIL; }
grep -q "umount_rc=0" "$EV/umount_$P.log" || { say "peer unmount: $(tr '\n' ' ' < "$EV/umount_$P.log")"; v=FAIL; }
if [ -n "$W" ]; then
    grep -q "umount_rc=0" "$EV/umount_$W.log" || { say "witness unmount: $(tr '\n' ' ' < "$EV/umount_$W.log")"; v=FAIL; }
    on $W 20 "dmesg | tail -400" > "$EV/dmesg_$W.log"
    grep -q -E "P-LEASE-COUNT-INSANE|BUG:|Oops" "$EV/dmesg_$W.log" && { say "the witness oopsed or touched a dead lease"; v=FAIL; }
fi
grep -q -E "P-LEASE-COUNT-INSANE|BUG:|Oops" "$EV/dmesg_$V.log" && { say "the victim touched a dead lease context or oopsed"; v=FAIL; }
# the run tests nothing unless the required path ran inside the hold (after the hold mark, before the
# victim's heartbeat stopped)
gb=0; hb=0
awk '/P-DBG-TEARDOWN-LEASE-HOLD/ {h=1} h && /P-GOODBYE-RX/ {g=1} END {exit !g}' "$EV/dmesg_$V.log" && gb=1
awk '/P-DBG-TEARDOWN-LEASE-HOLD/ {h=1} /heartbeat stopped/ && h {h=0} h && /P-CLEAN-DEPART-RETIRE/ {g=1} END {exit !g}' "$EV/dmesg_$V.log" && hb=1
say "inside the hold: goodbye_rx=$gb clean_depart_cb=$hb"
[ "$REQUIRE_GOODBYE" = 1 ] && [ $gb = 0 ] && void="$void no-goodbye-in-hold"
[ "$REQUIRE_HB" = 1 ] && [ $hb = 0 ] && void="$void no-clean-depart-cb-in-hold"
if [ $v = PASS ] && [ -n "$void" ]; then
    say "RESULT: VOID label=$LABEL why=[${void# }] evidence=$EV"
    exit 3
fi
say "RESULT: $v label=$LABEL goodbye_rx=$gb clean_depart_cb=$hb evidence=$EV"
[ $v = PASS ]
