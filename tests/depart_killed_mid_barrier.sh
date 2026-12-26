#!/bin/bash
# depart_killed_mid_barrier.sh <label> -- the negative arm of
# D-2TCP-SURVIVOR-FENCES-A-CLEANLY-DEPARTED-PEER-AS-DEAD-DURING-ITS-UNMOUNT: a node that ANNOUNCED its departure and
# then dies inside its release-all acknowledgement barrier (before any GOODBYE) must still be declared dead and fenced
# by its surviving peer, and its slice recovered.  A fix that keeps a slow-but-alive departure clean (a longer barrier,
# dl_relall_stall_measured=1) must not make a departer that dies mid-departure read as departed.
#
# Run against a mounted 2-node cluster (the lap after a prep, a grant hold and the arm's switches, as lapq_dpf*):
# MXFS_NODE_LIST "S,D": D (the last listed, the one tests/pool_volume_check.sh unmounts first) departs; S survives.
#   1. a kmsg mark on both; D's umount started in the background;
#   2. D's kernel log (from the mark) polled every 0.2 s for P-DEPART-ROUTE-ANNOUNCE (it announced) -- VACUOUS if
#      not seen within ANNOUNCE_S, or if D printed P-GOODBYE-SENT first (it got out cleanly: nothing to test);
#   3. D destroyed (virsh destroy: a power loss) at once, its log as polled kept;
#   4. S's log (from the mark) polled up to FENCE_S for P236-FENCE-INTENT (or P-PR-FENCE) and P163-RECOVERY-COMPLETE;
#   5. S still mounted and writable (a file created and removed), no BUG/Oops/shutdown on S; D powered up again.
# PASS: D announced, D printed no P-GOODBYE-SENT before its destroy, S printed no P-GOODBYE-RX after the mark, S fenced
#   (P236-FENCE-INTENT or P-PR-FENCE) and recovered (P163-RECOVERY-COMPLETE) inside FENCE_S, S writable, no fault line.
# Env: MXFS_NODE_LIST / MXFS_POOL_NODES (2 nodes), ANNOUNCE_S (default 20), FENCE_S (default 90: the TCP death bound
#   2 s + the heartbeat death window 12 s x the 6 checks the record measured, plus the fence and replay under the arm's
#   store delay of ~5 s a commit).
# Bound (derived): announce 20 + destroy 10 + fence 90 + write check 30 + power-up 102 (+ the host power lock 240)
#   + captures 60 = 552 s; queue line bound 560 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes MXFS_NODE_LIST names ${#ALL[@]} nodes, the lap needs 2"; exit 2; }
S=${ALL[0]}; D=${ALL[1]}
ANNOUNCE_S=${ANNOUNCE_S:-20}
FENCE_S=${FENCE_S:-90}
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_departkill_$LABEL
mkdir -p "$OUT"
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
fails=0
ck() {  # <what> <got> <want>
    if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails + 1)); fi
}
MARK="DEPARTKILL-$LABEL-$$"
since() { echo "dmesg | sed -n '/$MARK/,\$p'"; }
echo "=== depart_killed_mid_barrier label=$LABEL survivor=$S departer=$D $(date -u +%FT%TZ) ==="
for n in "$S" "$D"; do
    m=$(rs 15 "$n" "grep -c ' $MNT mxfs ' /proc/mounts" | tr -dc '0-9')
    [ "$m" = 1 ] || abort mount "$n has no mxfs mount at $MNT"
    rs 15 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null
done
virsh -c qemu:///system domstate "$D" > "$OUT/domstate_pre.txt" 2>&1
grep -q running "$OUT/domstate_pre.txt" || abort domain "libvirt domain $D is not running: $(cat "$OUT/domstate_pre.txt")"
rs 15 "$D" "nohup sh -c 'timeout 120 umount $MNT; echo UMOUNT_RC=\$? > /root/departkill.$LABEL.rc' > /dev/null 2>&1 < /dev/null & echo STARTED=1" > "$OUT/umount_start.txt" 2>&1
grep -qa 'STARTED=1' "$OUT/umount_start.txt" || abort umount "the background umount on $D did not start"
t0=$(date +%s.%N); seen=0; goodbye=0
while :; do
    rs 5 "$D" "$(since)" > "$OUT/kmsg_D_poll.txt" 2>/dev/null
    grep -qa 'P-GOODBYE-SENT' "$OUT/kmsg_D_poll.txt" && { goodbye=1; break; }
    grep -qa 'P-DEPART-ROUTE-ANNOUNCE' "$OUT/kmsg_D_poll.txt" && { seen=1; break; }
    awk -v a="$t0" -v b="$(date +%s.%N)" -v c="$ANNOUNCE_S" 'BEGIN{exit !(b - a > c)}' && break
    sleep 0.2
done
if [ "$seen" = 1 ]; then
    virsh -c qemu:///system destroy "$D" > "$OUT/destroy.txt" 2>&1
    tk=$(date +%s.%N)
    echo "D announced at +$(awk -v a="$t0" -v b="$tk" 'BEGIN{printf "%.1f", b - a}') s; destroyed: $(tr '\n' ' ' < "$OUT/destroy.txt")"
fi
cp "$OUT/kmsg_D_poll.txt" "$OUT/kmsg_D_at_kill.txt" 2>/dev/null
[ "$goodbye" = 0 ] || { lap_wait_bounded 102 342 "$OUT/power.waits" scripts/lab_power.sh up "$D" < /dev/null > "$OUT/power.log" 2>&1; abort vacuous "$D printed P-GOODBYE-SENT before its announcement was seen: it left cleanly, nothing to test"; }
[ "$seen" = 1 ] || abort vacuous "$D printed no P-DEPART-ROUTE-ANNOUNCE within ${ANNOUNCE_S}s of its umount"
gotgb=$(grep -ac 'P-GOODBYE-SENT' "$OUT/kmsg_D_at_kill.txt")
fence=0; recov=0
t1=$(date +%s.%N)
while :; do
    rs 10 "$S" "$(since)" > "$OUT/kmsg_S.txt" 2>/dev/null
    grep -qa 'P236-FENCE-INTENT\|P-PR-FENCE' "$OUT/kmsg_S.txt" && fence=1
    grep -qa 'P163-RECOVERY-COMPLETE' "$OUT/kmsg_S.txt" && recov=1
    [ "$fence" = 1 ] && [ "$recov" = 1 ] && break
    awk -v a="$t1" -v b="$(date +%s.%N)" -v c="$FENCE_S" 'BEGIN{exit !(b - a > c)}' && break
    sleep 1
done
tf=$(date +%s.%N)
rs 30 "$S" "f=$MNT/departkill.$LABEL.\$\$; timeout 20 sh -c \"echo x > \$f && sync \$f && rm -f \$f\" && echo WRITE_OK=1 || echo WRITE_OK=0; grep -c ' $MNT mxfs ' /proc/mounts | sed 's/^/MOUNTED=/'" > "$OUT/write_S.txt" 2>&1
rs 10 "$S" "$(since)" > "$OUT/kmsg_S.txt" 2>/dev/null
lap_wait_bounded 102 342 "$OUT/power.waits" scripts/lab_power.sh up "$D" < /dev/null > "$OUT/power.log" 2>&1 || echo "WARN: power-up of $D failed (the next prep powers it)"
echo "S kernel lines after the mark: $(grep -ac '' "$OUT/kmsg_S.txt"); fence/recovery seen after $(awk -v a="$t1" -v b="$tf" 'BEGIN{printf "%.1f", b - a}') s"
grep -a 'P-TCPDEATH\|P164-DEAD-NOTE\|P236-FENCE-INTENT\|P-PR-FENCE\|P163-RECOVERY-COMPLETE\|P-GOODBYE-RX\|P-DEPART-ROUTE-RX' "$OUT/kmsg_S.txt" | cut -c1-200 | head -12 | sed 's/^/  S: /'
grep -a 'P-DEPART-ROUTE-ANNOUNCE\|P-RELALL-ACK-BARRIER\|P-GOODBYE-SENT' "$OUT/kmsg_D_at_kill.txt" | cut -c1-200 | head -6 | sed 's/^/  D: /'
ck "D announced its departure (P-DEPART-ROUTE-ANNOUNCE)" "$seen" 1
ck "D was destroyed before any P-GOODBYE-SENT" "$gotgb" 0
ck "S received no GOODBYE from D (P-GOODBYE-RX)" "$(grep -ac 'P-GOODBYE-RX' "$OUT/kmsg_S.txt")" 0
ck "S fenced D (P236-FENCE-INTENT or P-PR-FENCE) within ${FENCE_S}s" "$fence" 1
ck "S recovered D's slice (P163-RECOVERY-COMPLETE) within ${FENCE_S}s" "$recov" 1
ck "S still mounted and writable" "$(grep -qa 'WRITE_OK=1' "$OUT/write_S.txt" && grep -qa 'MOUNTED=1' "$OUT/write_S.txt" && echo 1 || echo 0)" 1
ck "no BUG/Oops/shutdown on S" "$(grep -aciE 'BUG:|Oops|shutting down filesystem|Corruption' "$OUT/kmsg_S.txt")" 0
v=PASS; [ "$fails" = 0 ] || v=FAIL
echo "RESULT: $v label=$LABEL survivor=$S departer=$D fence=$fence recovery=$recov fails=$fails evidence=$OUT"
[ "$v" = PASS ]
