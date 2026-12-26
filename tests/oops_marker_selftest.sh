#!/bin/bash
# oops_marker_selftest.sh — proves the shared oops counter (tests/lib/oops_count.sh) counts an
# oops whose 'BUG:' line never reached the capture, counts each oops once, and does not count
# the splats that print the same context lines without being oopses; then proves every grader
# that used to count oopses from 'BUG:' lines alone now counts through that helper.
#
# Why: lapq_dsl1 lap 1 (dslc1) graded test2 oops=0 while test2 had crashed in lvm (pid 7192):
# the grader counted 'BUG:' lines and test2's serial console never carried one.
#
# Samples are written to a fresh mktemp directory; nothing on the rig is touched.  When the
# dslc1 evidence is still on disk, its real test2 console is graded too.
set -u
cd "$(dirname "$0")/.." || exit 2
. tests/lib/oops_count.sh

T=$(mktemp -d) || exit 2
trap 'rm -rf -- "$T"' EXIT
pass=0; fail=0
ck() {   # ck <what> <got> <want>
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1: $2"
    else fail=$((fail + 1)); echo "  FAIL $1: got '$2', want '$3'"; fi
}

# 1. the dslc1 shape with 'Oops:' lost as well: only the PID line and the kernel RIP survive
cat > "$T/rip_pid_only.txt" <<'EOF'
[ 1593.180001] sd 2:0:0:1: [sdb] Synchronizing SCSI cache
[ 1593.192993] CPU: 1 PID: 7192 Comm: lvm Tainted: G           OE      6.8.0-101-generic #101-Ubuntu
[ 1593.198195] RIP: 0010:__drbd_change_sync+0x56/0x440 [drbd]
[ 1593.200000] Stopping LVM2 metadata daemon...
[ 1593.221786]  ? __drbd_change_sync+0x56/0x440 [drbd]
EOF
ck "RIP+PID lines, no BUG, no Oops" "$(oops_census "$T/rip_pid_only.txt")" "oops=1 warn=0 stack=0"

# 2. the same with no printk timestamps (a journal or a netconsole without them)
sed 's/^\[[^]]*\] //' "$T/rip_pid_only.txt" > "$T/rip_pid_nots.txt"
ck "RIP+PID lines without timestamps" "$(oops_events "$T/rip_pid_nots.txt")" 1

# 3. a whole oops with its panic: every marker present, one event
cat > "$T/full.txt" <<'EOF'
[ 1593.013562] BUG: kernel NULL pointer dereference, address: 0000000000000010
[ 1593.014000] #PF: supervisor read access in kernel mode
[ 1593.019003] Oops: 0000 [#1] PREEMPT SMP PTI
[ 1593.020179] CPU: 1 PID: 8708 Comm: lvm Tainted: G           OE      6.8.0-101-generic #101-Ubuntu
[ 1593.026008] RIP: 0010:__drbd_change_sync+0x56/0x440 [drbd]
[ 1593.050144] Call Trace:
[ 1593.099643] RIP: 0033:0x7f1fdd12728d
[ 1593.139379] RIP: 0010:__drbd_change_sync+0x56/0x440 [drbd]
[ 1593.162477] Kernel panic - not syncing: Fatal exception
EOF
ck "full oops + panic counted once" "$(oops_census "$T/full.txt")" "oops=1 warn=0 stack=0"

# 4. two oopses in the same second on two CPUs
cat > "$T/two.txt" <<'EOF'
[  200.100000] Oops: 0000 [#1] PREEMPT SMP PTI
[  200.100100] CPU: 0 PID: 11 Comm: kworker/0:1 Not tainted 6.8.0
[  200.100200] RIP: 0010:foo+0x1/0x10
[  200.300000] Oops: 0000 [#2] PREEMPT SMP PTI
[  200.300100] CPU: 2 PID: 12 Comm: kworker/2:1 Tainted: G      D 6.8.0
[  200.300200] RIP: 0010:bar+0x1/0x10
EOF
ck "two oopses, [#1] and [#2]" "$(oops_events "$T/two.txt")" 2

# 5. an oops, a reboot, an oops: the timestamp going backwards separates them
cat > "$T/reboot.txt" <<'EOF'
[  900.000000] BUG: unable to handle page fault for address: ffff
[  900.000100] RIP: 0010:foo+0x1/0x10
[    0.000000] Linux version 6.8.0-101-generic
[    3.000000] CPU: 0 PID: 1 Comm: systemd Not tainted 6.8.0
[    3.000100] RIP: 0010:baz+0x1/0x10
EOF
ck "oops, reboot, oops with its header lost" "$(oops_events "$T/reboot.txt")" 2

# 6. a WARN_ON prints PID/Comm, a kernel RIP and a Call Trace, and is not an oops
cat > "$T/warn.txt" <<'EOF'
[  50.000000] ------------[ cut here ]------------
[  50.000100] WARNING: CPU: 3 PID: 4242 at fs/mxfs/xfs/xfs_inode.c:100 xfs_foo+0x10/0x20 [mxfs]
[  50.000200] CPU: 3 PID: 4242 Comm: mxfs_bast Tainted: G           OE      6.8.0
[  50.000300] RIP: 0010:xfs_foo+0x10/0x20 [mxfs]
[  50.000400] Call Trace:
[  50.000500] ---[ end trace 0000000000000000 ]---
EOF
ck "WARN_ON splat" "$(oops_census "$T/warn.txt")" "oops=0 warn=1 stack=0"

# 7. a hung-task report and a sysrq-w dump
cat > "$T/hung.txt" <<'EOF'
[ 400.000000] INFO: task umount:5150 blocked for more than 122 seconds.
[ 400.000100] task:umount          state:D stack:0     pid:5150  tgid:5150  ppid:5100   flags:0x00004002
[ 400.000200] Call Trace:
[ 500.000000] sysrq: Show Blocked State
[ 500.000100] task:mxfs_rx         state:D stack:0     pid:900   tgid:900   ppid:2      flags:0x00004000
[ 500.000200] Call Trace:
EOF
ck "hung task + sysrq-w" "$(oops_events "$T/hung.txt")" 0

# 8. MXFS's own dump_stack(): PID/Comm and a Call Trace with a user RIP, no oops marker
cat > "$T/dumpstack.txt" <<'EOF'
[ 700.000000] mxfs: P-INODE-ITEM-STALE ino 1234
[ 700.000100] CPU: 2 UID: 0 PID: 3131 Comm: rm Tainted: G           OE      6.8.0
[ 700.000200] Call Trace:
[ 700.000300]  dump_stack_lvl+0x48/0x70
[ 700.000400] RIP: 0033:0x7f00deadbeef
EOF
ck "dump_stack() diagnostic" "$(oops_census "$T/dumpstack.txt")" "oops=0 warn=0 stack=1"

# 9. a soft lockup is a BUG: and counts
echo '[ 10.000000] watchdog: BUG: soft lockup - CPU#1 stuck for 26s! [mxfs_tx:77]' > "$T/softlockup.txt"
ck "soft lockup" "$(oops_events "$T/softlockup.txt")" 1

# 10. files are graded each on its own and summed; a missing file counts nothing
ck "two files summed, one missing" "$(oops_events "$T/full.txt" "$T/rip_pid_only.txt" "$T/absent.txt" 2>/dev/null)" 2

# 11. the real capture that exposed the gap
D=/mxfs/evidence/20261105T035735Z_drbdshut_dslc1
if [ -r "$D/console_test2.txt" ]; then
    ck "dslc1 test2 console (no BUG: line in it): BUG lines" "$(grep -a -c 'BUG:' "$D/console_test2.txt")" 0
    ck "dslc1 test2 console: oopses" "$(oops_events "$D/console_test2.txt")" 1
else
    echo "  note dslc1 evidence not on disk; real-capture case skipped"
fi

# 12. every grader that counted oopses from header lines of a serial console or netconsole
# capture (which can lose any line), or from 'BUG:' alone, now counts through the helper.
# Graders reading dmesg or the journal over ssh lose no line and every x86 oops prints
# 'Oops:', so a pattern holding 'Oops' is complete there and is left as it is.
GRADERS="tests/drbd_shutdown_order_lap.sh tests/drbd_backing_cut_repro.sh tests/agifc_nullbuf_lap.sh
 tests/pve_late_deny.sh tests/join_during_takeover.sh tests/incarn_reuse_lookup_stress.sh
 tests/revoke_direct_free_repro.sh tests/rig_unmount_cover_race.sh tests/settle_token_arms.sh
 tests/depart_takeover_unmount.sh tests/dirent_durability_loop.sh tests/mount_unwind_reap_lap.sh"
for g in $GRADERS; do
    if [ ! -r "$g" ]; then ck "$g exists" no yes; continue; fi
    bash -n "$g" 2>/dev/null && ok=yes || ok=no
    ck "$g parses" "$ok" yes
    grep -q 'tests/lib/oops_count.sh\|lib/oops_count.sh' "$g" && ok=yes || ok=no
    ck "$g sources the shared counter" "$ok" yes
    grep -q 'oops_events\|oops_census' "$g" && ok=yes || ok=no
    ck "$g counts with it" "$ok" yes
done

echo "oops_marker_selftest: pass=$pass fail=$fail"
[ "$fail" = 0 ]
