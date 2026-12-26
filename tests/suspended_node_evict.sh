#!/bin/bash
# suspended_node_evict.sh — a live node stopped past the death window and then resumed: the
# survivor fences it, and the question is whether the fenced node's mount ever becomes usable
# again without an operator (GitHub issue #4, the reporter's deterministic reproducer: hypervisor
# Suspend of one node for ~30 s, then Resume; the same as a guest CPU stall that silences its
# heartbeat).  Record: D-FENCED-LIVE-NODE-MOUNT-STAYS-SHUT-DOWN-UNTIL-AN-OPERATOR-REMOUNTS.
#
#   1. both nodes mounted; W writes and fsyncs a file (F1); a writer on W keeps writing small
#      files with fsync, one dd at a time from cwd /, so it never holds the mount between writes;
#   2. virsh suspend W (its vCPUs stop: no beat, no I/O);
#   3. H declares W dead, fences it and recovers its slice (P163-RECOVERY-COMPLETE on H, bounded
#      by RECOVERY_S); H then writes and fsyncs a file of its own;
#   4. virsh resume W; its writer's next I/O meets the fence;
#   5. for EVICT_S after the resume, every 2 s: is the mount on W present, and does a 4 KiB write
#      with fsync to it succeed (each probe bounded at 4 s);
#   6. H reads F1 back bit-exact (what W fsynced before the suspend survived the fence and replay).
#
# What the filesystem must do (docs/rulings/silent-peer-death-under-the-stall-limit.md, the live
# loser): a fenced live node is EVICTED, which invalidates the old grants for good, fails the
# affected operations and rejoins under control.  A mount that stays shut down until an operator
# unmounts and remounts it is the defect: an fstab-mounted node stays broken unattended.
#
# PASS: H recovered W, H's write and the read-back of F1 succeed, and W's mount is usable again
#   within EVICT_S of the resume (a probe write and fsync rc=0), with no splat on either node.
# FAIL: W's mount is not usable again within EVICT_S (HEAL none), or a data check fails.
# ABORT: a precondition did not hold, or H never completed W's recovery within RECOVERY_S.
#
# Budget (derived): the survivor declares a silent node dead after 6 unchanged heartbeat reads
# 2 s apart (12 s, the reporter's measurement) and fences and recovers it in ~1.3 s more, so
# SUSPEND_S=30 (the report's) is past the window with margin; RECOVERY_S=60 bounds the recovery
# from the suspend (12 + the 7-9 s survivors take after a declaration, x2, + margin).  EVICT_S=60:
# a manual umount + mount after the fence is admitted in ~1 s (report) on a mount floor of ~5 s,
# so a node that rejoins by itself does so well inside 30 s; 60 s leaves the 30 s stall limit
# visible in the HEAL time without cutting a slow heal off.
#
# The rejoin pieces a package installs (packaging/61-mxfs-rejoin.rules, mxfs-rejoin@.service,
# tools/mxfs_rejoin.sh as mxfs_rejoin) are put on W for the lap, under /run so a reboot clears
# them, with the unit's ExecStart pointed at that copy, and removed at the end: rig nodes run the
# tree's module from prep_node.sh, not the package.  Both arms carry them; W_KNOBS is the switch.
# W_KNOBS="name=value ..." (unset) is written to W's module parameters after the checks and read
# back; fenced_rejoin_uevent=0 is the control (the module tells userspace nothing, as before).
#
# Usage: tests/suspended_node_evict.sh <label> [H=test1] [W=test2]
#   both nodes mounted (run.sh <config> prep_cluster; CAW or the TCP lock manager, fence=scsipr).
# Env: SUSPEND_S (30), RECOVERY_S (60), EVICT_S (60), MXFS_MNT (/mnt/shared), W_KNOBS (unset).
# Exit 0 PASS, 1 FAIL, 2 ABORT.  Leaves both nodes up (W's mount as the filesystem left it).
set -u
LABEL=${1:?label}
H=${2:-test1}; W=${3:-test2}
SUSPEND_S=${SUSPEND_S:-30}; RECOVERY_S=${RECOVERY_S:-60}; EVICT_S=${EVICT_S:-60}
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
VIRSH="virsh -c qemu:///system"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_suspended_node_evict_$LABEL
mkdir -p "$OUT"
. "$(dirname "$0")/lib/rig.sh"
fails=0
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }

echo "=== suspended_node_evict label=$LABEL H=$H W=$W suspend=${SUSPEND_S}s recovery<=${RECOVERY_S}s evict<=${EVICT_S}s out=$OUT $(date -u +%FT%TZ) ==="
TREESV=$(modinfo mxfs.ko 2>/dev/null | sed -n 's/^srcversion: *//p')
for n in "$H" "$W"; do
    info=$(rs 15 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion) ft=\$(cat $P/force_transport) m=\$(grep -c ' $MNT mxfs ' /proc/mounts)" | tr -d '\r')
    echo "  INFO $n $info"
    [[ "$info" == *"sv=$TREESV"* ]] || { echo "ABORT: $n srcversion != tree '$TREESV' ($info)"; exit 2; }
    [[ "$info" == *"m=1"* ]] || { echo "ABORT: $n not mounted ($info)"; exit 2; }
done
MARK="SUSPENDEVICT-$LABEL-$$"
for n in "$H" "$W"; do rs 12 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done
tmark=$(date -u '+%Y-%m-%d %H:%M:%S')

# 0. W's knobs (the A/B switch), and the rejoin pieces on W.
W_KNOBS=${W_KNOBS:-}
W_KNOBS_ORIG=""
for kv in $W_KNOBS; do
    k=${kv%%=*}; v=${kv#*=}
    case $k in ''|*[!a-z0-9_]*) echo "ABORT: W_KNOBS entry [$kv] is not name=value"; exit 2 ;; esac
    case $v in ''|*[!0-9]*) echo "ABORT: W_KNOBS entry [$kv] has no numeric value"; exit 2 ;; esac
    orig=$(rs 10 "$W" "cat $P/$k" | tr -dc '0-9')
    [ -n "$orig" ] || { echo "ABORT: W has no readable $P/$k"; exit 2; }
    W_KNOBS_ORIG="$W_KNOBS_ORIG $k=$orig"
    got=$(rs 10 "$W" "echo $v > $P/$k && cat $P/$k" | tr -dc '0-9')
    echo "  INFO W knob $k=$v reads back ${got:-nothing} (was $orig)"
    [ "$got" = "$v" ] || { echo "ABORT: W's $k did not read back $v (got ${got:-nothing})"; exit 2; }
done
echo "  ARM W fenced_rejoin_uevent=$(rs 10 "$W" "cat $P/fenced_rejoin_uevent" | tr -dc '0-9')"
measure "$W" 30 "$OUT/w_agent_install.txt" '^AGENT_OK$' "the rejoin pieces' install on W" \
    "mkdir -p /run/udev/rules.d /run/systemd/system /run/mxfs /usr/local/sbin && install -m 755 /src/mxfs/tools/mxfs_rejoin.sh /usr/local/sbin/mxfs_rejoin && install -m 644 /src/mxfs/packaging/61-mxfs-rejoin.rules /run/udev/rules.d/61-mxfs-rejoin.rules && sed 's|^ExecStart=/usr/sbin/mxfs_rejoin |ExecStart=/usr/local/sbin/mxfs_rejoin |' /src/mxfs/packaging/mxfs-rejoin@.service > /run/systemd/system/mxfs-rejoin@.service && rm -rf /run/mxfs/rejoin && udevadm control --reload-rules && systemctl daemon-reload && grep -q '^ExecStart=/usr/local/sbin/mxfs_rejoin %i' /run/systemd/system/mxfs-rejoin@.service && /usr/local/sbin/mxfs_rejoin --help > /dev/null 2>&1; [ \$? -ne 126 ] && echo AGENT_OK"
# The program goes on the root filesystem, not /run: Ubuntu mounts /run noexec, and the unit
# executed from there died 'status=203/EXEC' in lapq_sne1 lap 2 (snef1, 2026-11-05) after udev had
# started it, so that fix lap never ran the fix.  The install line runs the program once (rc 126 is
# 'cannot execute') so an install it cannot exec is refused before the suspend.
agent_remove() { rs 20 "$W" "rm -f /run/udev/rules.d/61-mxfs-rejoin.rules /run/systemd/system/mxfs-rejoin@.service /usr/local/sbin/mxfs_rejoin; rm -rf /run/mxfs/rejoin; udevadm control --reload-rules; systemctl daemon-reload" > /dev/null 2>&1; }
w_knobs_reset() { for kv in $W_KNOBS_ORIG; do rs 10 "$W" "echo ${kv#*=} > $P/${kv%%=*}" > /dev/null 2>&1; done; }
trap 'agent_remove; w_knobs_reset' EXIT
trap 'exit 2' TERM INT HUP

# 1. W writes and fsyncs F1; then its writer starts.
F1="$MNT/.suspevict_${LABEL}_before.dat"
measure "$W" 30 "$OUT/w_before.txt" '^w1_rc=[0-9]+$' "W's write before the suspend" \
    "dd if=/dev/urandom of='$F1' bs=64k count=16 conv=fsync status=none; echo w1_rc=\$?; md5sum '$F1'"
md5_1=$(grep -aoE '^[0-9a-f]{32}' "$OUT/w_before.txt" | head -1)
[ -n "$md5_1" ] || { echo "ABORT: W's first write failed: $(tr '\n' ' ' < "$OUT/w_before.txt")"; exit 2; }
WRITER="cd /; i=0; while [ ! -e /run/suspevict_stop ]; do i=\$((i+1)); timeout 10 dd if=/dev/zero of=$MNT/.suspevict_${LABEL}_w\$((i % 32)) bs=4k count=4 conv=fsync status=none; echo \"\$(date +%s.%N) i=\$i rc=\$?\" >> /root/suspevict_writer.log; sleep 0.5; done"
measure "$W" 15 "$OUT/w_writer_start.txt" '^WRITER_PID=[0-9]+$' "W's writer start" \
    "rm -f /run/suspevict_stop /root/suspevict_writer.log; setsid nohup bash -c '$WRITER' > /dev/null 2>&1 < /dev/null & echo WRITER_PID=\$!"
sleep 3

# 2. Suspend W.
$VIRSH suspend "$W" > "$OUT/virsh_suspend.txt" 2>&1; src=$?
echo "  INFO virsh suspend $W rc=$src at +$(el)s $(date -u +%T)"
[ "$src" = 0 ] || { echo "ABORT: virsh suspend $W failed: $(tr '\n' ' ' < "$OUT/virsh_suspend.txt")"; exit 2; }
tsusp=$(date +%s)
resume_w() { $VIRSH resume "$W" > /dev/null 2>&1; }
trap 'resume_w; agent_remove; w_knobs_reset' EXIT

# 3. H declares, fences and recovers W; H writes.
rec=""
while [ $(( $(date +%s) - tsusp )) -lt "$RECOVERY_S" ]; do
    rec=$(rs 8 "$H" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a -m1 'P163-RECOVERY-COMPLETE'")
    [ -n "$rec" ] && break
    sleep 2
done
trec=$(date +%s)
if [ -z "$rec" ]; then
    resume_w
    measure "$H" 20 "$OUT/dmesg_$H.txt" '^DMESG_END$' "the kernel log on $H from the lap marker" "dmesg | sed -n \"/$MARK/,\\\$p\"; echo DMESG_END"
    echo "ABORT: H did not complete W's recovery within ${RECOVERY_S}s of the suspend (dmesg_$H.txt kept)"; exit 2
fi
echo "  INFO H completed W's recovery $(( trec - tsusp ))s after the suspend: $(echo "$rec" | cut -c1-200)"
FH="$MNT/.suspevict_${LABEL}_h.dat"
measure "$H" 30 "$OUT/h_write.txt" '^hw_rc=[0-9]+$' "H's write after W's recovery" \
    "dd if=/dev/urandom of='$FH' bs=64k count=16 conv=fsync status=none; echo hw_rc=\$?"
ck "H's write after W's recovery succeeded" "$(sed -n 's/^hw_rc=//p' "$OUT/h_write.txt" | head -1)" "0"
left=$(( SUSPEND_S - ( $(date +%s) - tsusp ) ))
[ "$left" -gt 0 ] && sleep "$left"

# 4. Resume W.
$VIRSH resume "$W" > "$OUT/virsh_resume.txt" 2>&1; rrc=$?
tres=$(date +%s)
echo "  INFO virsh resume $W rc=$rrc $(( tres - tsusp ))s after the suspend $(date -u +%T)"
trap 'agent_remove; w_knobs_reset' EXIT
[ "$rrc" = 0 ] || { echo "ABORT: virsh resume $W failed: $(tr '\n' ' ' < "$OUT/virsh_resume.txt")"; exit 2; }

# 5. Does W's mount come back usable, by itself?
heal=none; : > "$OUT/w_probe.txt"
while [ $(( $(date +%s) - tres )) -lt "$EVICT_S" ]; do
    s=$(( $(date +%s) - tres ))
    r=$(rs 8 "$W" "m=\$(grep -c ' $MNT mxfs ' /proc/mounts); w=none; if [ \"\$m\" -ge 1 ]; then cd /; timeout 4 dd if=/dev/zero of=$MNT/.suspevict_${LABEL}_probe bs=4k count=1 conv=fsync status=none 2>/tmp/suspevict_probe.err; w=\$?; fi; echo m=\$m w=\$w err=\$(head -c 120 /tmp/suspevict_probe.err 2>/dev/null | tr '\n' ' ')" | tr -d '\r')
    echo "+${s}s ${r:-no answer}" >> "$OUT/w_probe.txt"
    if [[ "$r" == *"m=1 w=0 "* ]]; then heal=$s; break; fi
    sleep 2
done
echo "  INFO W probes after the resume: $(head -1 "$OUT/w_probe.txt" | cut -c1-120) ... $(tail -1 "$OUT/w_probe.txt" | cut -c1-120) ($(wc -l < "$OUT/w_probe.txt") probes)"
echo "  HEAL ${heal} (seconds from W's resume to a usable mount on W, bound ${EVICT_S}s)"

# Stop the writer; collect.
rs 10 "$W" "touch /run/suspevict_stop" > /dev/null
sleep 2
rsx 15 "$W" "tail -n 40 /root/suspevict_writer.log" > "$OUT/w_writer_log.txt"
measure "$H" 30 "$OUT/h_read.txt" '^hr_rc=[0-9]+$' "H's read-back of F1" "md5sum '$F1' 2>&1; echo hr_rc=\$?"
ck "H reads W's pre-suspend file bit-exact" "$(grep -aE "^[0-9a-f]{32}  $F1\$" "$OUT/h_read.txt" | cut -c1-32)" "$md5_1"
if [ "$heal" != none ]; then
    F2="$MNT/.suspevict_${LABEL}_after.dat"
    measure "$W" 30 "$OUT/w_after.txt" '^w2_rc=[0-9]+$' "W's write after it healed" \
        "dd if=/dev/urandom of='$F2' bs=64k count=16 conv=fsync status=none; echo w2_rc=\$?; md5sum '$F2'"
    md5_2=$(grep -aE "^[0-9a-f]{32}  $F2\$" "$OUT/w_after.txt" | cut -c1-32)
    measure "$H" 30 "$OUT/h_read2.txt" '^hr2_rc=[0-9]+$' "H's read-back of W's post-heal file" "md5sum '$F2' 2>&1; echo hr2_rc=\$?"
    ck "W's write after it healed succeeded" "$(sed -n 's/^w2_rc=//p' "$OUT/w_after.txt" | head -1)" "0"
    ck "H reads W's post-heal file bit-exact" "$(grep -aE "^[0-9a-f]{32}  $F2\$" "$OUT/h_read2.txt" | cut -c1-32)" "${md5_2:-none}"
    # A write that succeeds on W after the fence must come from a NEW incarnation: the fenced one
    # writing again would be an integrity failure, not a heal.  Every mount logs P-DOMAIN-ADMITTED
    # once (pal/linux/xfs_super.c), and W's first one is before the lap marker.
    w_adm=$(rs 15 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -ac 'P-DOMAIN-ADMITTED'" | tr -dc '0-9')
    ckge "W was admitted again (a new incarnation) before its mount was usable" "${w_adm:-}" 1
fi
ck "W's mount usable again within ${EVICT_S}s of its resume, with no operator" "$([ "$heal" != none ] && echo yes || echo no)" "yes"

sleep 2
measure "$H" 20 "$OUT/dmesg_$H.txt" '^DMESG_END$' "the kernel log on $H from the lap marker" "dmesg | sed -n \"/$MARK/,\\\$p\"; echo DMESG_END"
measure "$W" 20 "$OUT/dmesg_$W.txt" '^DMESG_END$' "the kernel log on $W from the lap marker" "dmesg | sed -n \"/$MARK/,\\\$p\"; echo DMESG_END"
rsx 15 "$W" "grep ' $MNT ' /proc/mounts; echo MOUNTS_END" > "$OUT/w_mounts_end.txt"
# the rejoin service's own account (its stdout is the journal), from the lap's start
rsx 20 "$W" "journalctl -u 'mxfs-rejoin@*' --since -$(( $(date +%s) - t0 + 30 ))s --no-pager -o short-iso 2>&1 | tail -n 60; echo JOURNAL_END" > "$OUT/w_rejoin_journal.txt"
echo "  INFO W's rejoin service: $(grep -a 'mxfs_rejoin\[' "$OUT/w_rejoin_journal.txt" | sed 's/^.*mxfs_rejoin\[/[/' | tail -3 | tr '\n' ' ' | cut -c1-400)"
for tag in P236-FENCE-CERTIFIED P163-RECOVERY-COMPLETE P277-RESV-CONFLICT P290-AUTH-CLOSED P131-SELF-FENCE P-SESSION-POISON P236-WITHDRAW-REFUSED P-SHUTDOWN-FENCE P-FENCED-UEVENT-OFF P-DOMAIN-ADMITTED; do
    echo "  COUNT $tag H=$(grep -ac "$tag" "$OUT/dmesg_$H.txt") W=$(grep -ac "$tag" "$OUT/dmesg_$W.txt")"
done
# the notice itself ('P-FENCED-UEVENT rc=', not the -OFF line, which the bare tag also matches)
echo "  COUNT P-FENCED-UEVENT-SENT H=$(grep -ac 'P-FENCED-UEVENT rc=' "$OUT/dmesg_$H.txt") W=$(grep -ac 'P-FENCED-UEVENT rc=' "$OUT/dmesg_$W.txt")"
echo "  INFO W's mount at the end: $(grep -a " $MNT " "$OUT/w_mounts_end.txt" | head -1 | cut -c1-160)"
for n in "$H" "$W"; do ck "zero splats on $n" "$(grep -aEc 'BUG:|Oops' "$OUT/dmesg_$n.txt")" "0"; done
echo "=== suspended_node_evict $LABEL: fails=$fails heal=$heal wall=$(el)s out=$OUT $(date -u +%FT%TZ) ==="
[ "$fails" -eq 0 ]
