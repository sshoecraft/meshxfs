#!/bin/bash
# caw_saturated_create_cost.sh — what one file create costs on the CAW lock
# manager when the shared lock-slot table has run out of never-used slots.
#
# A lock lookup for a resource nobody holds (every new inode's first lock) walks
# the slot table from the resource's hash slot.  A released slot becomes a
# tombstone that is never made never-used again, so after about 65,536 distinct
# inodes have been locked on a volume nearly every slot is a tombstone (the
# 8-node CAW devtree run left 65,487 of 65,536).  Without probe bounds a lookup
# walks to a never-used slot: a mean 1,519 slots on that table.  With them
# (MXFS_FORMAT_F_PROBEBOUND) it stops past its home slot's bound.
#
# What it does, with NODE creating and PEER mounted and idle (every number
# below was taken that way; a lone mount was only ever measured with the block
# layer's counters, which miss the lock I/O, so what it costs is not known):
#   optionally load MODULE on both nodes and format with MKFS_BIN (--mkfs);
#   optionally create PRE files first, which fills the table with tombstones
#   as the share bound gives their locks back;
#   then create N empty files in a fresh directory and report the SCSI
#   commands (iorequest_cnt: the lock I/O is SCSI passthrough, which
#   /sys/block/<disk>/stat does not count) and the wall time, per create.
# The table is read off the platter before and after (caw_slotdump summary).
#
# Usage: PEER=<node2> [MODULE=<mxfs.ko>] [MKFS_BIN=<mkfs_mxfs>] [PRE=<files>] \
#        [FILL=1] tests/caw_saturated_create_cost.sh <node> <device> [N] [--mkfs]
#
# The A/B that isolates the probe bound: the same MODULE, FILL=1, and the volume
# formatted by the installed mkfs (no MXFS_FORMAT_F_PROBEBOUND: walks run to a
# never-used slot, of which the filled table has none) against MKFS_BIN=the
# tree's (the flag set).
#
# budget: a healthy table creates an empty file in ~1.3 ms on this rig (fresh
# table, measured), so the create phases are bounded at 4 ms per create for PRE
# and 4 s per create for N — the latter far past healthy and still short of a
# stall; the mount is ~6 s.  An overrun is recorded as DNF, never retried.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
NODE="${1:?node}"
DEV="${2:?device}"
N="${3:-100}"
MKFS=0
[ "${4:-}" = "--mkfs" ] && MKFS=1
MNT=/mnt/csc
CREATE_BOUND_S=$((N * 4))
PRE="${PRE:-0}"
PRE_BOUND_S=$(( PRE * 4 / 1000 + 30 ))
MODULE="${MODULE:-}"
MKFS_BIN="${MKFS_BIN:-}"
DUMP=/root/caw_slotdump

PEER="${PEER:?PEER=<second node> is required: the measurement is of a node creating beside a mounted peer}"

on() { timeout "$2" "$SSH" "$NODE" "$1" 2>&1 | grep -v 'Permanently added\|authorized\|^$'; }
onpeer() { timeout "$2" "$SSH" "$PEER" "$1" 2>&1 | grep -v 'Permanently added\|authorized\|^$' | sed "s/^/PEER_/"; }
copy() { timeout 60 "$SSH" "$1" SCP "$2" "$3" >/dev/null 2>&1 || { echo "ABORT copy $2 to $1"; exit 2; }; }

copy "$NODE" "$REPO/tools/caw_slotdump" "$DUMP"
echo "NODE $NODE PEER $PEER DEV $DEV N=$N PRE=$PRE mkfs=$MKFS module=${MODULE:-installed}"
# a module to test: both nodes unload whatever is loaded and insmod it, with the
# options modprobe would give it (/etc/modprobe.d: target_cache_protected and
# the transport — without them the clustered mount is refused with EACCES)
if [ -n "$MODULE" ]; then
    for h in "$NODE" "$PEER"; do
        copy "$h" "$MODULE" /root/csc_mxfs.ko
        timeout 60 "$SSH" "$h" "grep -q ' mxfs ' /proc/mounts && echo LOAD_REFUSED_MOUNTED && exit 1; lsmod | grep -q '^mxfs ' && rmmod mxfs; o=\$(modprobe -c | awk '/^options mxfs /{for(i=3;i<=NF;i++) printf \"%s \", \$i}'); insmod /root/csc_mxfs.ko \$o; echo LOAD_RC \$? \$(cat /sys/module/mxfs/srcversion) opts=\$o" 2>&1 | grep -v 'Permanently added\|authorized\|^$' | sed "s/^/$h /"
    done
fi
on "modinfo -F srcversion mxfs | sed 's/^/INSTALLED_SRCVERSION /'; cat /sys/module/mxfs/srcversion 2>/dev/null | sed 's/^/LOADED_SRCVERSION /'" 30
if [ "$MKFS" = 1 ]; then
    if [ -n "$MKFS_BIN" ]; then
        copy "$NODE" "$MKFS_BIN" /root/csc_mkfs_mxfs
        on "chmod +x /root/csc_mkfs_mxfs; timeout 120 /root/csc_mkfs_mxfs -f $DEV >/dev/null 2>&1; echo MKFS_RC \$? bin=tree" 130
    else
        on "timeout 120 mkfs.mxfs -f $DEV >/dev/null 2>&1; echo MKFS_RC \$? bin=installed" 130
    fi
    # FILL=1: the saturated end state directly — a tombstone in every slot,
    # each at its own home (tests/caw/caw_tomb_fill.c); ~65 k record writes
    if [ "${FILL:-0}" = 1 ]; then
        copy "$NODE" "$REPO/tests/caw/caw_tomb_fill" /root/csc_tomb_fill
        on "chmod +x /root/csc_tomb_fill; timeout 120 /root/csc_tomb_fill $DEV; echo FILL_RC \$?" 130
    fi
fi
on "chmod +x $DUMP; timeout 60 $DUMP $DEV --all --max 1 | tail -1 | sed 's/^/TABLE_BEFORE /'" 70
onpeer "mkdir -p $MNT; lsmod | grep -q '^mxfs ' || modprobe mxfs; t0=\$(date +%s%N); timeout 90 mount -t mxfs $DEV $MNT; echo MOUNT_RC \$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))" 100
on "mkdir -p $MNT; lsmod | grep -q '^mxfs ' || modprobe mxfs; dmesg -C; t0=\$(date +%s%N); timeout 90 mount -t mxfs $DEV $MNT; echo MOUNT_RC \$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 )); dmesg | grep -o 'P-CAW-PROBE-BOUND on=[01]' | tail -1" 100
for h in "$NODE" "$PEER"; do
    timeout 20 "$SSH" "$h" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\"' /proc/mounts | grep -q ." >/dev/null 2>&1 \
        || { echo "ABORT $h has no mxfs mount on $MNT: nothing below would measure the lock table"; exit 2; }
done
DISK=$(on "basename \$(readlink -f $DEV)" 20)
if [ "$PRE" -gt 0 ]; then
    on "
p=$MNT/csc_pre_\$(date +%s); mkdir \$p
t0=\$(date +%s%N)
timeout $PRE_BOUND_S bash -c 'for i in \$(seq 1 $PRE); do : > '\$p'/f\$i || exit 1; done'; rc=\$?
echo PRE_RC \$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 )) files=\$(ls \$p | wc -l)
" $((PRE_BOUND_S + 60))
    on "timeout 60 $DUMP $DEV --all --max 1 | tail -1 | sed 's/^/TABLE_AFTER_PRE /'" 70
fi
R=$(on "
d=$MNT/csc_\$(date +%s); mkdir \$d && sync
c1=\$((\$(cat /sys/block/$DISK/device/iorequest_cnt)))
t0=\$(date +%s%N)
timeout $CREATE_BOUND_S bash -c 'for i in \$(seq 1 $N); do : > '\$d'/f\$i || exit 1; done'; rc=\$?
t1=\$(date +%s%N)
c2=\$((\$(cat /sys/block/$DISK/device/iorequest_cnt)))
echo CREATE_RC \$rc ms=\$(( (t1 - t0) / 1000000 )) scsi_cmds=\$((c2 - c1)) files=\$(ls \$d | wc -l)
" $((CREATE_BOUND_S + 30)))
echo "$R"
set -- $(echo "$R" | grep '^CREATE_RC' | sed 's/[a-z_]*=//g')
if [ "${2:-}" = 0 ] && [ -n "${3:-}" ]; then
    echo "PER_CREATE ms=$(( $3 / N )) scsi_cmds=$(( $4 / N ))"
else
    echo "PER_CREATE DNF (create phase rc=${2:-none}, bound ${CREATE_BOUND_S}s)"
fi
on "t0=\$(date +%s%N); timeout 90 umount $MNT; echo UMOUNT_RC \$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 )); dmesg | grep -c 'P-CAW-BOUND-MISS' | sed 's/^/BOUND_MISS /'; dmesg | grep -cE 'BUG:|Oops|CAW-DUP-SLOT|Filesystem has been shut down|xfs_do_force_shutdown' | sed 's/^/BAD_LINES /'" 100
onpeer "t0=\$(date +%s%N); timeout 90 umount $MNT; echo UMOUNT_RC \$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 )); dmesg | grep -cE 'P-CAW-BOUND-MISS|BUG:|Oops|CAW-DUP-SLOT' | sed 's/^/BAD_LINES /'" 100
on "timeout 60 $DUMP $DEV --all --max 1 | tail -1 | sed 's/^/TABLE_AFTER /'" 70
