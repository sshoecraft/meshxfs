#!/bin/bash
# kaslr.sh — a bench guest's kernel code at the same addresses every boot: the kernel's, and the
# filesystems' modules'.
#
# A CPU-bound run's time per operation moves with where the code it executes sits in the
# address space: the frontend structures that cache and predict instructions are indexed by
# address.  XFS md-private on one node, the rank's vCPU core 94-100% busy at 2,400 MHz in every
# run, created 33.4-40.0k files/s across fresh boots while the two runs inside any one boot agreed
# to 0.07-1.7%; the guest's own counters (bench/cmpbench/vcpustat.py) showed the same instructions
# per create in every boot and IPC moving with L2 code misses and undelivered frontend uops.  Two
# things move the code at boot:
#   KASLR      a new base for the kernel and a new load offset for every module at each boot.
#              `nokaslr` fixes the kernel at its link address and the module area's start.
#   the order  udev loads dozens of modules in parallel at boot, systemd-modules-load loads mxfs
#              beside it, and a module goes into the lowest gap of the module area that fits it,
#              so where a filesystem's module lands depended on that race: with nokaslr xfs.ko
#              still landed anywhere from c063e000 to c0646000 and created 34.2-37.2k files/s;
#              boots that put it at one address agreed to 0.7-1.8% (seven at c0641000: 0.7%).
# So the initramfs loads the iSCSI initiator and then mxfs (12 MiB of module, the largest any row
# loads) before udev starts, each module only once the one before it has freed its init sections
# (node/modload.sh): they take the bottom of the module area at the same addresses every boot, and
# the boot's load is logged to /run/cmpbench_modules_first.log.  The initiator goes first so that
# its code, which every row's I/O runs through, sits where it does whatever size the installed
# MeshXFS module is.  The driver unloads mxfs at the start of every row (node/fs.sh clean) and
# loads the row's filesystem modules the same way into the hole it leaves (node/fs.sh modload),
# whose first module must land exactly where mxfs was; a MeshXFS row's reload of mxfs goes back
# into the same hole.
#
# Turning KASLR off is a security trade made for these benchmark guests only: they run nothing
# but the bench, on a private network.
#
#   bench/cmpbench/node/kaslr.sh off|on|show     as root on the node; off and on rewrite the boot
#                                                menu and the initramfs and take effect at the
#                                                next boot
set -u
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DROP=/etc/default/grub.d/99-cmpbench-nokaslr.cfg
HOOK=/etc/initramfs-tools/hooks/cmpbench_modules_first
SCRIPT=/etc/initramfs-tools/scripts/init-top/00_cmpbench_modules_first
ETC=/etc/cmpbench
FIRST="iscsi_tcp mxfs"
# User space too: every process's binary, libraries, stack and heap at the same addresses each
# time it runs.  With them randomized, mdtest's stat phase spent 0.90-0.93 s of user time in some
# runs and 1.00-1.05 s in others for the same million stats (stat rate 4.3% apart in one boot).
SYSCTL=/etc/sysctl.d/99-cmpbench-noaslr.conf
LOG=/run/cmpbench_modules_first.log
log=/tmp/cmpbench_kaslr.log
run() { "$@" > "$log" 2>&1 || { echo "KASLR_FAIL $1: $(tail -2 "$log" | tr '\n' ' ')"; exit 1; }; }
# SETUP: this script and the loader as they are in the tree.  The initramfs's script writes the id
# it was built with into the boot's log, so `show` can tell a boot that ran this setup from one
# that ran an older initramfs, script or loader.
SETUP=$(cat "$HERE/kaslr.sh" "$HERE/modload.sh" | md5sum | cut -c1-12)
case "${1:-show}" in
    off)
        for m in $FIRST; do modinfo -n "$m" > /dev/null 2>&1 || { echo "KASLR_FAIL no module $m"; exit 1; }; done
        mkdir -p /etc/default/grub.d /etc/initramfs-tools/hooks /etc/initramfs-tools/scripts/init-top "$ETC" || exit 1
        install -m 755 "$HERE/modload.sh" "$ETC/modload.sh" || exit 1
        printf '%s\n' '# bench/cmpbench/node/kaslr.sh: the kernel and its modules at the same addresses every boot' \
            'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT nokaslr"' > "$DROP" || exit 1
        printf '%s\n' '# bench/cmpbench/node/kaslr.sh: every process at the same addresses each time it runs' \
            'kernel.randomize_va_space = 0' > "$SYSCTL" || exit 1
        run sysctl -p "$SYSCTL"
        cat > "$HOOK" <<EOF || exit 1
#!/bin/sh
# bench/cmpbench/node/kaslr.sh: the modules the init-top script loads first, and its loader
PREREQ=""
prereqs() { echo "\$PREREQ"; }
case "\$1" in prereqs) prereqs; exit 0 ;; esac
. /usr/share/initramfs-tools/hook-functions
manual_add_modules $FIRST
copy_file script $ETC/modload.sh /usr/lib/cmpbench/modload.sh
EOF
        cat > "$SCRIPT" <<EOF || exit 1
#!/bin/sh
# bench/cmpbench/node/kaslr.sh: these modules before udev loads anything, each once the one before
# it has freed its init sections, so they take the bottom of the module area at the same
# addresses every boot.  Never fails the boot: the driver reads the log and refuses the node.
# kptr_restrict 1 (what the booted system sets) so /proc/vmallocinfo shows root real addresses:
# at the kernel's default 0 it prints hashed ones and the loader could not see a free happen.
PREREQ=""
prereqs() { echo "\$PREREQ"; }
case "\$1" in prereqs) prereqs; exit 0 ;; esac
echo 1 > /proc/sys/kernel/kptr_restrict
echo "MODLOAD_SETUP $SETUP" > $LOG
sh /usr/lib/cmpbench/modload.sh $FIRST >> $LOG 2>&1
exit 0
EOF
        chmod 755 "$HOOK" "$SCRIPT" || exit 1
        run update-grub
        run update-initramfs -u
        lsinitramfs /boot/initrd.img-"$(uname -r)" | grep -q 'usr/lib/cmpbench/modload.sh$' \
            || { echo "KASLR_FAIL the new initramfs has no usr/lib/cmpbench/modload.sh"; exit 1; } ;;
    on)
        rm -f "$DROP" "$HOOK" "$SCRIPT" "$ETC/modload.sh" "$SYSCTL"
        rmdir "$ETC" 2>/dev/null
        run sysctl -w kernel.randomize_va_space=2
        run update-grub
        run update-initramfs -u ;;
    show) ;;
    *) echo "usage: kaslr.sh off|on|show"; exit 2 ;;
esac
# The default entry's kernel line is what the next boot gets.  boot_current: this boot's
# initramfs ran this setup.  boot_load: it loaded the list in full (ok), failed partway (fail),
# or did not run (none).  pre_mods: what was loaded before it, i.e. what the kernel loaded itself
# while it booted (on Ubuntu 6.8 the AES-NI chain, above the 2 MiB of BPF code its own programs
# take first); the loader's modules sit above those, so they are part of the layout too.
next=$(awk '/^[[:space:]]*linux[[:space:]]/ {print; exit}' /boot/grub/grub.cfg)
if [ ! -e "$LOG" ]; then boot=none
elif grep -q '^MODLOAD_OK' "$LOG"; then boot=ok
else boot=fail; fi
echo "KASLR $(hostname -s) text=$(awk '$3 == "_text" {print $1; exit}' /proc/kallsyms) running=$(grep -qw nokaslr /proc/cmdline && echo off || echo on) aslr=$(cat /proc/sys/kernel/randomize_va_space) next_boot=$(grep -qw nokaslr <<<"$next" && echo off || echo on) modules_first=$([ -x "$SCRIPT" ] && [ -x "$HOOK" ] && echo yes || echo no) boot_current=$(grep -qx "MODLOAD_SETUP $SETUP" "$LOG" 2>/dev/null && echo yes || echo no) boot_load=$boot pre_mods=$(awk '$1 == "MODLOAD_BEFORE" {print $2}' "$LOG" 2>/dev/null) boot_mods=$(awk '$1 == "MODLOAD" {sub("text=", "", $3); printf "%s%s@%s", s, $2, $3; s = ","}' "$LOG" 2>/dev/null)"
