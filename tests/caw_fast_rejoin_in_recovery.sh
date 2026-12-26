#!/bin/bash
# caw_fast_rejoin_in_recovery.sh — a node power-cut and powered back on while
# the survivor is still recovering it
# (D-CAW-FAST-REJOIN-IN-SURVIVOR-RECOVERY-WINDOW-ADMITTED-ON-RETIRED-ID-ALL-IO-EIO,
# GitHub issue #4: NetApp ONTAP, CAW, fence=scsipr, 2 nodes).
#
#   1. both nodes mounted; W writes and syncs a file;
#   2. virsh destroy W (a power cut);
#   3. REJOIN_DELAY_S after the kill (default 30, as reported), virsh start W;
#      as soon as it answers ssh it loads the module and mounts, as an fstab
#      mount at boot does;
#   4. W writes a new file, syncs it, and H reads both files back.
#
# PASS: W's mount either comes up usable (its writes succeed and H reads them
# back bit-exact) or is refused with an error; never admitted and then EIO.
# Also counted, from both kernel logs: whether W was admitted, whether H
# rejected W's identity as retired (P164-DEAD-REJECT), whether W's release was
# poisoned (P306-CAW-RELEASE-POISONED) or its withdrawal refused
# (P236-WITHDRAW-REFUSED), and when H's recovery of W completed relative to
# W's mount.
#
# Budget (derived): the survivor fences in 12-20 s and recovers by ~60 s
# (report); a rig guest boots to ssh in 15-30 s, prep+mount ~20 s.  So W's
# mount lands 65-80 s after the kill with the default delay: inside the window
# the report names.  RECOVERY_S=150 bounds the survivor's recovery, as
# d0287_2node_death_rejoin.sh does.
#
# H_KNOBS="name=value ..." (unset) is written to H's module parameters just before the kill, read
# back, and set to 0 again at the end.  A rig survivor recovers W in ~17 s, faster than a guest
# boots to ssh, so W's mount lands after H's recovery unless H is held: dbg_replay_hold_ms=<ms>
# holds W's slice sealed but unreplayed after H claims its recovery lease (one-shot, xfs/
# xfs_mxfs_recovery.c), dbg_death_fence_delay_ms=<ms> holds H's fence of W after the declaration
# (dlm/v5_mount.c).  Either puts W's mount inside the window, which is where a released package's
# rejoin was refused with 'mount: permission denied' after a power cut
# (D-CMPBENCH-CAW-POWER-CUT-NODE-REJOIN-MOUNT-REFUSED-EACCES); W's whole boot log is kept, so the
# gate that refused it is in evidence.
#
# Usage: tests/caw_fast_rejoin_in_recovery.sh <label> [H=test1] [W=test2]
#   both nodes mounted on CAW (run.sh 2/disk/caw/direct prep_cluster).
# Env: REJOIN_DELAY_S (30), MXFS_MNT (/mnt/shared), H_KNOBS (unset).
# Exit 0 PASS, 1 FAIL, 2 ABORT.  Leaves both nodes up.
set -u
LABEL=${1:?label}
H=${2:-test1}; W=${3:-test2}
DELAY=${REJOIN_DELAY_S:-30}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
VIRSH="virsh -c qemu:///system"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_caw_fast_rejoin_$LABEL
mkdir -p "$OUT"
. "$(dirname "$0")/lib/rig.sh"
fails=0
ck() { if [ "$2" = "$3" ]; then echo "  PASS $1 ($2)"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails+1)); fi; }
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }

echo "=== caw_fast_rejoin_in_recovery label=$LABEL H=$H W=$W delay=${DELAY}s out=$OUT $(date -u +%FT%TZ) ==="
TREESV=$(modinfo mxfs.ko 2>/dev/null | sed -n 's/^srcversion: *//p')
KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
for n in "$H" "$W"; do
    info=$(rs 15 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion) ft=\$(cat $P/force_transport) m=\$(grep -c ' mxfs ' /proc/mounts)" | tr -d '\r')
    echo "  INFO $n $info"
    [[ "$info" == *"sv=$TREESV"* ]] || { echo "ABORT: $n srcversion != tree '$TREESV' ($info)"; exit 2; }
    [[ "$info" == *"ft=0"* ]] || { echo "ABORT: $n is not on CAW ($info)"; exit 2; }
    [[ "$info" == *"m=1"* ]] || { echo "ABORT: $n not mounted ($info)"; exit 2; }
done
mxfs_dev_resolve "$H"
DEV=$MXFS_DEV_RESOLVED
echo "  INFO device=$DEV (from $H's live mount)"
MARK="CAWFASTREJOIN-$LABEL-$$"
for n in "$H" "$W"; do rs 12 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done

# 1. W writes before its death.
F1="$MNT/.fastrejoin_${LABEL}_before.dat"
rsx 30 "$W" "dd if=/dev/urandom of='$F1' bs=64k count=16 conv=fsync 2>&1 | tail -1; md5sum '$F1'; echo w1_rc=\$?" > "$OUT/w_before.txt"
capture_require "$OUT/w_before.txt" '^w1_rc=[0-9]+$' "W's write before its death"
md5_1=$(grep -aoE '^[0-9a-f]{32}' "$OUT/w_before.txt" | head -1)
[ -n "$md5_1" ] || { echo "ABORT: W's first write failed: $(tr '\n' ' ' < "$OUT/w_before.txt")"; exit 2; }

# 1b. H's knobs, if any, armed just before the cut and read back.
H_KNOBS=${H_KNOBS:-}
for kv in $H_KNOBS; do
    k=${kv%%=*}; v=${kv#*=}
    case $k in ''|*[!a-z0-9_]*) echo "ABORT: H_KNOBS entry [$kv] is not name=value"; exit 2 ;; esac
    case $v in ''|*[!0-9]*) echo "ABORT: H_KNOBS entry [$kv] has no numeric value"; exit 2 ;; esac
    got=$(rs 10 "$H" "echo $v > $P/$k && cat $P/$k" | tr -dc '0-9')
    echo "  INFO H knob $k=$v reads back ${got:-nothing}"
    [ "$got" = "$v" ] || { echo "ABORT: H's $k did not read back $v (got ${got:-nothing})"; exit 2; }
done
reset_h_knobs() { for kv in $H_KNOBS; do rs 10 "$H" "echo 0 > $P/${kv%%=*}" > /dev/null 2>&1; done; }
trap reset_h_knobs EXIT

# 2. Power cut.
$VIRSH destroy "$W" > /dev/null 2>&1; echo "  INFO virsh destroy $W rc=$? at +$(el)s $(date -u +%T)"
tkill=$(date +%s)
h_kill_up=$(rs 10 "$H" "cut -d' ' -f1 /proc/uptime" | tr -dc '0-9.')

# 3. Power on REJOIN_DELAY_S after the kill; mount as soon as it answers.
sleep "$DELAY"
$VIRSH start "$W" > /dev/null 2>&1; echo "  INFO virsh start $W rc=$? at +$(( $(date +%s) - tkill ))s after the kill"
up=0
for i in $(seq 1 24); do rs 8 "$W" "test ! -e /run/nologin && echo SSH_UP" | grep -q SSH_UP && { up=1; break; }; sleep 2; done
[ "$up" = 1 ] || { echo "ABORT: $W not back on ssh"; exit 2; }
tmount=$(date +%s)
h_mount_up=$(rs 10 "$H" "cut -d' ' -f1 /proc/uptime" | tr -dc '0-9.')
echo "  INFO $W up, mounting at +$(( tmount - tkill ))s after the kill"
rsx 120 "$W" "mountpoint -q /src || mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; echo '$MARK' > /dev/kmsg; MXFS_DEV='$DEV' MXFS_KO_MD5='$KO_MD5' bash /src/mxfs/tests/setup/prep_node.sh caw 2>&1" > "$OUT/w_rejoin.txt"
prep=$(grep -aoE '^NODE_PREP_(OK|FAIL)' "$OUT/w_rejoin.txt" | head -1)
echo "  INFO $W mount: ${prep:-no result} at +$(( $(date +%s) - tkill ))s after the kill: $(grep -a 'NODE_PREP' "$OUT/w_rejoin.txt" | head -1 | cut -c1-200)"

# 4. If the mount came up: W writes; H reads both files back.
if [ "$prep" = NODE_PREP_OK ]; then
    F2="$MNT/.fastrejoin_${LABEL}_after.dat"
    rsx 60 "$W" "dd if=/dev/urandom of='$F2' bs=64k count=16 conv=fsync 2>&1 | tail -1; echo dd_rc=\${PIPESTATUS[0]}; md5sum '$F2'; md5sum '$F1'" > "$OUT/w_after.txt"
    rc_w=$(sed -n 's/^dd_rc=//p' "$OUT/w_after.txt" | head -1)
    md5_2=$(grep -aE "^[0-9a-f]{32}  $F2\$" "$OUT/w_after.txt" | cut -c1-32)
    rsx 60 "$H" "md5sum '$F1' '$F2' 2>&1; echo h_rc=\$?" > "$OUT/h_read.txt"
    echo "  INFO W write after rejoin: dd_rc=${rc_w:-none} [$(grep -a -v '^[0-9a-f]\{32\}' "$OUT/w_after.txt" | head -2 | tr '\n' ' ' | cut -c1-200)]"
    ck "W's write after the rejoin succeeded" "${rc_w:-none}" "0"
    ck "H reads W's pre-death file bit-exact" "$(grep -aE "^[0-9a-f]{32}  $F1\$" "$OUT/h_read.txt" | cut -c1-32)" "$md5_1"
    ck "H reads W's post-rejoin file bit-exact" "$(grep -aE "^[0-9a-f]{32}  $F2\$" "$OUT/h_read.txt" | cut -c1-32)" "${md5_2:-none}"
else
    echo "  INFO W's mount was refused (allowed outcome): $(grep -a -E 'NODE_PREP_FAIL|mount' "$OUT/w_rejoin.txt" | tail -2 | tr '\n' ' ' | cut -c1-240)"
fi

sleep 3
measure "$H" 20 "$OUT/dmesg_$H.txt" '^DMESG_END$' "the kernel log on $H from the lap marker" "dmesg | sed -n \"/$MARK/,\\\$p\"; echo DMESG_END"
measure "$W" 20 "$OUT/dmesg_$W.txt" '^DMESG_END$' "the kernel log on $W from its boot" "dmesg; echo DMESG_END"
rec_ts=$(grep -a 'P163-RECOVERY-COMPLETE' "$OUT/dmesg_$H.txt" | head -1 | sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p')
echo "  INFO H uptime: kill=${h_kill_up:-?} W-mount-start=${h_mount_up:-?} P163-RECOVERY-COMPLETE=${rec_ts:-none}"
# The window the lap exists for: W's mount must start before H's recovery of it completes.  A rig
# survivor recovers in ~17 s, so the 30 s default mounted W after it every time (laps r1l1-3,
# 2026-10-30): such a lap measured an ordinary rejoin, not the window.
win=unknown
if [ -n "${h_mount_up:-}" ] && [ -n "${rec_ts:-}" ]; then
    win=$(awk -v m="$h_mount_up" -v r="$rec_ts" 'BEGIN { print (m < r) ? "inside" : "after" }')
fi
echo "  WINDOW $win (W's mount started ${h_mount_up:-?}, H's recovery completed ${rec_ts:-none})"
for tag in P-DOMAIN-ADMITTED P236-FENCE-CERTIFIED P164-DEAD-REJECT P236-WITHDRAW-REFUSED P306-CAW-RELEASE-POISONED P305-PR-PREDECESSOR-KEY-PRESENT; do
    echo "  COUNT $tag H=$(grep -ac "$tag" "$OUT/dmesg_$H.txt") W=$(grep -ac "$tag" "$OUT/dmesg_$W.txt")"
done
ck "H never rejected W's identity as retired after admitting it (P164-DEAD-REJECT)" "$(grep -ac 'P164-DEAD-REJECT' "$OUT/dmesg_$H.txt")" "0"
ck "W's release never poisoned (P306-CAW-RELEASE-POISONED)" "$(grep -ac 'P306-CAW-RELEASE-POISONED' "$OUT/dmesg_$W.txt")" "0"
for n in "$H" "$W"; do ck "zero splats on $n" "$(grep -aEc 'BUG:|Oops' "$OUT/dmesg_$n.txt")" "0"; done
echo "=== caw_fast_rejoin_in_recovery $LABEL: fails=$fails wall=$(el)s out=$OUT $(date -u +%FT%TZ) ==="
[ "$fails" -eq 0 ]
