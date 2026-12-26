#!/bin/bash
# tests/boot_scan_kill_lap.sh — does SIGKILL end a mount that is inside the
# bootstrap's survivor scan?
# (D-MOUNT-BOOTSTRAP-SCAN-IGNORES-SIGKILL-FOR-THE-DEAD-WINDOW)
#
# WHY THIS EXISTS.  After a total outage every heartbeat record on the LUN is
# stale, and the first mount reads the table twice a dead window apart
# (dlm/bootstrap.c mxfs_bootstrap_survivor_scan; P-BOOT-SCAN-WINDOW window_ms=)
# before it presumes their writers dead.  The scan's polls checked no signal, so
# a SIGKILL to the mounting process took effect only when the window ended: 43 s
# on the DRBD rig's promoter-test control (lap drbdprom6 lap 3, 2026-10-21).
# The fix polls fatal_signal_pending after each early_ms sleep
# (MXFS_BOOTSTRAP_SCAN_EARLY_MS, 2500 ms) and returns -EINTR, logging
# P-BOOT-SCAN-KILLED; the module parameter boot_scan_killable=0 polls the window
# out as before, the same-build control.  The scan is one function whatever the
# attachment, so the lap runs on the 2-node configuration it is given.
#
# SHAPE (two nodes, A the first of the group):
#   0. both nodes up (lab_power, its own bound) before the bounded prep.
#   1. prep the pair; A's LUN identity (the format's fsid).
#   2. both destroyed at once: a total outage, both heartbeat records stale.
#   3. A alone powered up, the module loaded with boot_scan_killable=ARMV
#      (prep_node.sh MXFS_NO_MOUNT=1), its device found by the fsid.
#   4. on A, in one remote command on A's clock: the mount started in the
#      background; once A's kernel log shows P-BOOT-SCAN-WINDOW (the scan is
#      running), KILL_AFTER_S later the mount process gets SIGKILL, and the time
#      until it has exited is measured (KILL_EXIT_MS).
#   5. A's P-BOOT-SCAN lines, the mount's status; A unmounted if the mount
#      completed anyway.
# EXPOSED: the kill was sent while the scan ran (P-BOOT-SCAN-WINDOW logged
#   before it and no scan-ending line, P-BOOT-SCAN-FROZEN / -TERMINAL-ONLY /
#   -SURVIVOR, before it).  Unexposed: VACUOUS.
# BOOT_SCAN_KILLABLE=1 (the fix): PASS when the mount exited within
#   KILL_EXIT_BOUND_MS of the kill, P-BOOT-SCAN-KILLED was logged and A is not
#   mounted; FAIL otherwise.
# BOOT_SCAN_KILLABLE=0 (the control): REPRODUCED when the exit took longer
#   than KILL_EXIT_BOUND_MS (the window ran out first), NOT-REPRODUCED when not.
# KILL_EXIT_BOUND_MS (derived): one poll, 2500 ms, plus the pass's two sector
#   reads (milliseconds) and the mount's unwinding, twice over: 5000 ms.
#
# the budget rule (derived): A and B up before the prep, bound 102 s (twice
# the 51 s worst group power-up of the 2026-10-24 lanes, as
# tests/foreign_replay_ag_lap.sh) + the prep of two nodes, 43 s measured
# (run.sh prep_step logs since 2026-10-24) twice over, 86 s + the identity read
# 20 s + both destroyed at once 20 s + A up 102 s + its /src share (its own
# bound, 150 s) + the module load, seconds measured inside prep step 3, bound
# 60 s + finding the device 30 s + step 4: the scan's start, bound 30 s, the
# KILL_AFTER_S wait (8 s), the exit, bound 124 s (twice the 62 s dead window),
# slack for the reads 10 s = 172 s + A's kernel log and status 30 s + an
# unmount if the mount completed, 70 s = about 832 s.  Measured lap: to be
# recorded from the first queue.
#
# Usage: tests/boot_scan_kill_lap.sh <label>
# Env:   MXFS_NODE_LIST (two nodes, A first), MXFS_CONFIG (2/net/mesh/direct),
#        MXFS_GROUP, BOOT_SCAN_KILLABLE (1 the fix, 0 the control),
#        KILL_AFTER_S (8)
# Leaves A booted with the module loaded and unmounted, B powered off: the
# next lap's prep forms the group again.
# Exit 0 PASS or REPRODUCED, 1 FAIL or NOT-REPRODUCED, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")" && while { [ ! -f run.sh ] || [ ! -f tools/mxfs_lab.sh ]; } && [ "$(pwd)" != / ]; do cd ..; done; pwd)"
[ -f "$HERE/tools/mxfs_lab.sh" ] || { echo "ABORT: no tree root above $0"; exit 2; }
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:?MXFS_NODE_LIST (two nodes)}
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 2 ] || { echo "ABORT: MXFS_NODE_LIST names ${#ALL[@]} nodes, the lap needs 2"; exit 2; }
A=${ALL[0]}; B=${ALL[1]}
ARMV=${BOOT_SCAN_KILLABLE:?BOOT_SCAN_KILLABLE (1 the fix, 0 the control)}
case "$ARMV" in 0|1) ;; *) echo "ABORT: BOOT_SCAN_KILLABLE must be 0 or 1 (got '$ARMV')"; exit 2 ;; esac
KILL_AFTER_S=${KILL_AFTER_S:-8}
KILL_EXIT_BOUND_MS=5000
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_bootscankill_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
echo "=== boot_scan_kill_lap label=$LABEL config=$MXFS_CONFIG A=$A B=$B boot_scan_killable=$ARMV kill_after_s=$KILL_AFTER_S $(date -u +%FT%TZ) ==="
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
field(){ grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }

# ---- 0. both nodes up before the bounded prep (D-LAP-PREP-BOUNDS-OMIT-THEIR-NODES-POWER-UP)
# Each power-up is bounded by its own time: the host power lock another lane's
# power-up holds is waited out by lab_power.sh (at most its BOOT_S, 240 s) and
# recorded, and lap_wait_bounded takes that wait out of the bound
# (D-LAB-POWER-HOST-LOCK-WAIT-COUNTED-AGAINST-LAP-POWER-UP-BOUNDS).
. "$HERE/tests/lib/lap_wait_bound.sh"
lap_wait_bounded 102 $((102 + 240)) "$OUT/power_up.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power_up.log" 2>&1
urc=$?
echo "STAGE power-up rc=$urc wall=$(el)s waited=$(lap_wait_total "$OUT/power_up.waits")s $(tail -1 "$OUT/power_up.log" | cut -c1-140)"
[ $urc = 0 ] || abort power-up "power-up of $A $B rc=$urc ($OUT/power_up.log)"

# ---- 1. the pair, and the format's identity
GROUPARG=()
[ -n "${MXFS_GROUP:-}" ] && GROUPARG=(--group "$MXFS_GROUP")
MXFS_FORCE_PREP=1 timeout -k 10 86 ./run.sh "$MXFS_CONFIG" "${GROUPARG[@]}" prep_cluster < /dev/null > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s  $(grep -am1 'prep OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
[ $prc = 0 ] || abort prep "prep_cluster rc=$prc"
DEV=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] || abort device "$A has no mxfs mount at $MNT after the prep"
measure "$A" 20 "$OUT/ident.txt" '^IDENT ' "$A's LUN identity" \
    "echo $(base64 -w0 < tests/setup/dev_identity.sh) | base64 -d | sh -s '$DEV'"
FSID=$(grep -a '^IDENT ' "$OUT/ident.txt" | tail -1 | sed -n 's/.* fsid=\([^ ]*\).*/\1/p')
case "$FSID" in ''|none|unreadable) abort identity "no MXFS fsid on $A's $DEV: $(tail -1 "$OUT/ident.txt")" ;; esac
echo "STAGE A=$A device $DEV fsid=$FSID"

# ---- 2. the total outage
for n in "$A" "$B"; do timeout 20 virsh -c qemu:///system destroy "$n" > "$OUT/destroy_$n.txt" 2>&1 & done
wait
for n in "$A" "$B"; do
    st=$(timeout 15 virsh -c qemu:///system domstate "$n" 2>/dev/null | head -1)
    [ "$st" = "shut off" ] || abort outage "$n is '$st' after virsh destroy ($(cat "$OUT/destroy_$n.txt"))"
done
echo "STAGE $A and $B destroyed at once (+$(el)s)"

# ---- 3. A alone, the module loaded with the arm's setting, the device by identity
lap_wait_bounded 102 $((102 + 240)) "$OUT/power_a.waits" scripts/lab_power.sh up "$A" < /dev/null > "$OUT/power_a.log" 2>&1
urc=$?
echo "STAGE $A up rc=$urc wall=$(el)s waited=$(lap_wait_total "$OUT/power_a.waits")s"
[ $urc = 0 ] || abort power-a "power-up of $A rc=$urc ($OUT/power_a.log)"
ensure_src_or_abort "$A"
KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
rsx 60 "$A" "MXFS_NO_MOUNT=1 MXFS_DEV='$DEV' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_EXTRA_MODARGS='boot_scan_killable=$ARMV' MXFS_RETIRE_CONTRACT='' bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1" > "$OUT/load.txt"
prep_require "$OUT/load.txt" "the module load on $A"
measure "$A" 15 "$OUT/knob.txt" '^KNOB=' "$A's boot_scan_killable" "echo KNOB=\$(cat /sys/module/mxfs/parameters/boot_scan_killable)"
ck "$A loaded boot_scan_killable=$ARMV" "$(field "$OUT/knob.txt" KNOB)" "$ARMV"
[ $fails = 0 ] || abort knob "the module on $A does not carry boot_scan_killable=$ARMV"
measure "$A" 30 "$OUT/dev_a.txt" '^ADEV=' "$A's device with fsid $FSID" \
    "for c in /dev/mapper/* /dev/sd[a-z] /dev/sd[a-z][a-z]; do [ -b \"\$c\" ] || continue; case \"\$c\" in /dev/mapper/control) continue ;; esac; sh /src/$TREE/tests/setup/dev_identity.sh \"\$c\" | grep -q ' fsid=$FSID ' && { echo ADEV=\$c; exit 0; }; done; echo ADEV="
ADEV=$(field "$OUT/dev_a.txt" ADEV)
[ -n "$ADEV" ] || abort device "no block device on $A carries fsid $FSID after its boot"
echo "STAGE $A: module loaded (boot_scan_killable=$ARMV), device $ADEV"

# ---- 4. the mount, and the kill inside the scan (A's clock throughout)
# wait $! returns the mount's status (137 when SIGKILL ended it); /proc/<pid> is
# gone once the waiting shell has reaped it
measure "$A" 172 "$OUT/kill.txt" '^BSK_END$' "the mount and its kill on $A" \
    "rm -f /root/bsk.pid /root/bsk.rc; setsid bash -c 'mount -t mxfs $ADEV $MNT > /root/bsk_mount.out 2>&1 & echo \$! > /root/bsk.pid; wait \$!; echo MOUNT_RC=\$? > /root/bsk.rc' < /dev/null > /dev/null 2>&1 &
    for i in 1 2 3 4 5 6 7 8 9 10; do [ -s /root/bsk.pid ] && break; sleep 0.1; done
    pid=\$(cat /root/bsk.pid 2>/dev/null); t0=\$(date +%s%3N); echo MOUNT_STARTED pid=\$pid t0=\$t0
    w=0; seen=0
    while [ \$w -lt 60 ]; do
        dmesg | grep -aq 'P-BOOT-SCAN-WINDOW' && { seen=1; break; }
        [ -n \"\$pid\" ] && [ -d /proc/\$pid ] || break
        sleep 0.5; w=\$((w+1))
    done
    echo SCAN_SEEN=\$seen at_ms=\$(( \$(date +%s%3N) - t0 ))
    if [ \$seen = 1 ] && [ -d /proc/\$pid ]; then
        sleep $KILL_AFTER_S
        echo END_BEFORE_KILL=\$(dmesg | grep -ac 'P-BOOT-SCAN-FROZEN\|P-BOOT-SCAN-TERMINAL-ONLY\|P-BOOT-SCAN-SURVIVOR')
        echo ALIVE_AT_KILL=\$([ -d /proc/\$pid ] && echo 1 || echo 0)
        kill -9 \$pid 2>/dev/null; tk=\$(date +%s%3N)
        while [ -d /proc/\$pid ] && [ \$(( \$(date +%s%3N) - tk )) -lt 124000 ]; do sleep 0.05; done
        te=\$(date +%s%3N)
        echo KILL_EXIT_MS=\$((te - tk)) still_running=\$([ -d /proc/\$pid ] && echo 1 || echo 0)
    else
        echo KILL_NOT_SENT
    fi
    for i in 1 2 3 4 5 6 7 8 9 10; do [ -s /root/bsk.rc ] && break; sleep 0.2; done
    cat /root/bsk.rc 2>/dev/null; echo MOUNTED=\$(awk '\$2 == \"$MNT\" && \$3 == \"mxfs\"' /proc/mounts | grep -c .)
    echo BSK_END"
cat "$OUT/kill.txt" | grep -av '^$' | sed 's/^/  /'

# ---- 5. A's scan lines and status
measure "$A" 30 "$OUT/kmsg_a.txt" '^KMSG_END$' "$A's kernel log" \
    "echo CLK \$(date +%s%3N) \$(cut -d' ' -f1 /proc/uptime); dmesg | grep -a 'P-BOOT-SCAN\|P-BOOT\|mxfs: mount\|EINTR\|Filesystem has been shut down\|BUG:\|Oops' | cut -c1-400; echo KMSG_END"
grep -a 'P-BOOT-SCAN' "$OUT/kmsg_a.txt" | cut -c1-260 | sed 's/^/  /'
if [ "$(field "$OUT/kill.txt" MOUNTED)" != 0 ]; then
    measure "$A" 70 "$OUT/umount.txt" '^UMOUNT_RC=' "$A's unmount" "timeout 60 umount $MNT; echo UMOUNT_RC=\$?"
    echo "  INFO the mount completed despite the kill; unmounted rc=$(field "$OUT/umount.txt" UMOUNT_RC)"
fi

# ---- 6. the verdict
seen=$(field "$OUT/kill.txt" SCAN_SEEN)
[ "$seen" = 1 ] || abort scan "$A's mount never logged P-BOOT-SCAN-WINDOW within 30 s of its start (the outage did not send it into the scan): $(grep -a 'P-BOOT' "$OUT/kmsg_a.txt" | head -3 | tr '\n' ' ' | cut -c1-300)"
grep -aq '^KILL_NOT_SENT' "$OUT/kill.txt" && abort kill "the mount had ended before the kill was due"
endk=$(field "$OUT/kill.txt" END_BEFORE_KILL); alive=$(field "$OUT/kill.txt" ALIVE_AT_KILL)
kms_=$(field "$OUT/kill.txt" KILL_EXIT_MS); still=$(field "$OUT/kill.txt" still_running)
mrc=$(field "$OUT/kill.txt" MOUNT_RC); mounted=$(field "$OUT/kill.txt" MOUNTED)
killed_line=$(cnt "$OUT/kmsg_a.txt" 'P-BOOT-SCAN-KILLED')
echo "STAGE kill: scan ended before the kill=$endk, mount alive at the kill=$alive, kill to exit ${kms_} ms (bound $KILL_EXIT_BOUND_MS), still running=$still, mount rc=${mrc:-none}, mounted after=$mounted, P-BOOT-SCAN-KILLED=$killed_line"
if [ "$endk" != 0 ] || [ "$alive" != 1 ]; then
    echo "  the scan had ended (or the mount had) before the kill, so nothing here tests the kill inside the scan"
    echo "RESULT: VACUOUS label=$LABEL stage=no-scan-at-kill wall=$(el)s evidence=$OUT"
    exit 3
fi
echo "EXPOSED: SIGKILL sent to $A's mount ${KILL_AFTER_S} s into the bootstrap scan"
ck "$A: zero BUG / Oops" "$(cnt "$OUT/kmsg_a.txt" '[^E]BUG:\|^BUG:\|Oops')" 0
if [ "$ARMV" = 1 ]; then
    if [ "$kms_" -le $KILL_EXIT_BOUND_MS ] 2>/dev/null; then echo "  PASS the mount exited within $KILL_EXIT_BOUND_MS ms of SIGKILL ($kms_)"; else echo "  FAIL the mount exited within $KILL_EXIT_BOUND_MS ms of SIGKILL got=$kms_"; fails=$((fails+1)); fi
    ckge "$A logged P-BOOT-SCAN-KILLED" "$killed_line" 1
    ck "$A is not mounted after the killed mount" "$mounted" 0
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL arm=fix kill_exit_ms=$kms_ fails=$fails wall=$(el)s evidence=$OUT"
    [ $fails = 0 ]
else
    ck "$A logged no P-BOOT-SCAN-KILLED (the control)" "$killed_line" 0
    if [ "$kms_" -gt $KILL_EXIT_BOUND_MS ] 2>/dev/null; then
        echo "RESULT: REPRODUCED label=$LABEL arm=control kill_exit_ms=$kms_ fails=$fails wall=$(el)s evidence=$OUT"
        [ $fails = 0 ]
    else
        echo "RESULT: NOT-REPRODUCED label=$LABEL arm=control kill_exit_ms=$kms_ fails=$fails wall=$(el)s evidence=$OUT"
        exit 1
    fi
fi
