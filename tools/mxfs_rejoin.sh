#!/bin/bash
# mxfs_rejoin — bring a MeshXFS filesystem back after the cluster fenced this node from it.
#
# When the cluster fences a node that is still alive (a peer declared it dead while it was
# stopped: a guest CPU stall, a hypervisor suspend, every storage path gone for longer than the
# death window), the node's mount shuts down for good.  The survivors have replayed its journal
# and carried on, so nothing that incarnation holds in memory may reach the disk, and every
# operation on it fails from then on.  The node itself may still rejoin, under a new identity,
# exactly as it would after a reboot: unmount the dead filesystem and mount it again.  mxfs.ko
# reports the fence with a change uevent on /sys/fs/mxfs/<dev> (MXFS_EVENT=fenced,
# pal/linux/xfs_super.c), udev starts mxfs-rejoin@<dev>.service on it
# (packaging/61-mxfs-rejoin.rules), and the service runs this program with <dev>.
#
# Per MeshXFS mount of that device:
#   1. note the mount's source, mount point and options before touching it;
#   2. unmount it as soon as nothing holds it.  A process with a file open, a working directory
#      or a mapping on the dead filesystem keeps it busy; those processes have already seen their
#      operations fail, and the holders are logged while it waits.  It never unmounts lazily: the
#      dead superblock would live on behind those processes, and a new mount of the same device
#      would be handed that dead superblock again instead of a new incarnation;
#   3. mount it again: `mount <mount point>` when /etc/fstab has an entry for it (the options the
#      operator wrote), otherwise with the source and options the mount table showed;
#   4. a refused mount is tried again with backoff (the survivors may still be recovering the
#      fenced incarnation), MXFS_REJOIN_MOUNT_TRIES times.
# It ends when the mount is back, when the device has no MeshXFS mount left to bring back (an
# operator unmounted it), or when it gives up.  A node fenced MXFS_REJOIN_MAX times within
# MXFS_REJOIN_WINDOW_S is not rejoined again: something keeps cutting it off, and that needs an
# operator, not another rejoin.
#
# EVERY MOUNT FIRST (MXFS_REJOIN_UNMOUNT_ALL=1).  The shut-down filesystem lives as long as any
# mount of it does, and a mount of the device while one remains is handed that same dead
# filesystem, not a new incarnation: the kernel finds the live superblock by device number.  Taken
# one mount point at a time, as above, a second mount of the device (a bind mount of one of its
# directories, a second mount point) keeps it alive while the first is mounted again; and a mount
# in another mount namespace (a Proxmox container's mount point is one) is not even in this
# program's mount table.  Measured on the rig (lapq_shd1): in both shapes the remount returned 0
# on the shut-down filesystem and every write through it failed, which this program would log as
# 'a new incarnation'.  With MXFS_REJOIN_UNMOUNT_ALL=1:
#   1. every MeshXFS mount of the device in this namespace is noted (mount point, the directory of
#      the filesystem it shows, source, options, fstab entry) before any is touched;
#   2. all of them are unmounted, the last mounted first, each once nothing holds it;
#   3. the device must then be free: an exclusive open of it succeeds only once no filesystem
#      holds it.  While it fails, the mount namespaces still holding it are named (any process
#      whose mount table lists the device), every 60 s, for MXFS_REJOIN_HOLD_WAIT_S; still held
#      after that, it gives up and says what holds it;
#   4. the mounts are made again in the order they were made: a mount of the filesystem with its
#      fstab entry or its source and options, a bind mount as a bind of the remounted filesystem's
#      directory (its source in the mount table names no device it could be mounted from).
# This is the default since its A/B (lapq_rjh1: with a bind mount or another namespace's mount
# holding the shut-down filesystem, 0 logged 'a new incarnation' that took no write, 1 brought back
# a mount that took writes, naming the other namespace while it waited).  0 is the program as it
# was, one mount point at a time, kept as the control.
#
# A DRBD DEVICE THE DRBD PROGRAM MANAGES (MXFS_REJOIN_LEAVE_DRBD=1).  On a DRBD pair the peer can
# end the fenced incarnation only once this node's DRBD has stepped down to Secondary or its
# replication link is gone: until then nothing proves that incarnation will never write again, so
# the peer's recovery of it waits, and after its bound ends blocked.  The DRBD program's own rejoin
# (mxfs-drbd-fence-self rejoin, started by its guard, mxfs-drbd-guard.service) does that step: it
# unmounts, and restarts mxfs-drbd@<resource>, whose stop steps DRBD down and whose start mounts
# again once DRBD and the peer allow.  This program does not step DRBD down, and it runs first:
# the uevent starts it at once, while the guard looks every 5 s, and only at a mount still mounted
# and shut down.  So on such a device this program unmounted every mount before the guard looked,
# and then mounted again on a DRBD that never stepped down: each mount waited on the peer's
# recovery of the old incarnation and was refused after 122 s, six times, while the peer's
# recovery ended blocked (lapq_dhr2 lap 3, 2026-11-06).  With MXFS_REJOIN_LEAVE_DRBD=1, the
# default, a device that is the DRBD device of a resource whose mxfs-drbd@ unit is loaded and not
# stopped is left as the kernel left it, for the guard.  Measured on nested PVE pair B (lapq_rjr1,
# 2026-11-06): with 1, three withdrawals in three were brought back by the DRBD program's rejoin
# (83-88 s after the pause) with the peer certifying the old incarnation's end; with 0, two in two
# were unmounted here, every remount refused, and the peer's recovery never certified.  0 rejoins
# such a device here like any other: the program as it was, kept as the control.
#
# /etc/mxfs/rejoin.conf (shell assignments, optional):
#   MXFS_REJOIN=0               never rejoin: a fenced mount stays as the kernel left it
#   MXFS_REJOIN_MAX=3           fenced rejoins of one device allowed within the window
#   MXFS_REJOIN_WINDOW_S=600
#   MXFS_REJOIN_MOUNT_TRIES=30  mount attempts, 2 s apart at first, at most 30 s
#   MXFS_REJOIN_UNMOUNT_ALL=1   every mount of the device off, and the device free, before any
#                               mount is made again (above); 0: one mount point at a time
#   MXFS_REJOIN_HOLD_WAIT_S=600 with UNMOUNT_ALL=1, how long to wait for other namespaces' mounts
#                               of the device to go
#   MXFS_REJOIN_LEAVE_DRBD=1    1: a DRBD device an mxfs-drbd@ unit manages is left to the DRBD
#                               program's guard (above); 0: rejoined here like any other device
#
# Usage: mxfs_rejoin <dev>    (the kernel name in /sys/fs/mxfs/<dev>, e.g. sdb or dm-3)
# Exit: 0 the mount is back, or there was nothing to bring back; 1 it gave up; 2 usage.
set -u
DEV=${1:-}
case $DEV in ''|*/*) echo "usage: mxfs_rejoin <kernel device name>" >&2; exit 2 ;; esac
MXFS_REJOIN=1
MXFS_REJOIN_MAX=3
MXFS_REJOIN_WINDOW_S=600
MXFS_REJOIN_MOUNT_TRIES=30
MXFS_REJOIN_UNMOUNT_ALL=1
MXFS_REJOIN_HOLD_WAIT_S=600
MXFS_REJOIN_LEAVE_DRBD=1
CONF=${MXFS_REJOIN_CONF:-/etc/mxfs/rejoin.conf}
# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"
STATE=/run/mxfs/rejoin
log() { echo "mxfs_rejoin[$DEV]: $*"; }   # the service's stdout is the journal

if [ "$MXFS_REJOIN" != 1 ]; then
    log "the cluster fenced this node from /dev/$DEV; MXFS_REJOIN=$MXFS_REJOIN in $CONF, so it is not mounted again"
    exit 0
fi
devnum=$(cat "/sys/class/block/$DEV/dev" 2>/dev/null)
[ -n "$devnum" ] || { log "no block device $DEV (/sys/class/block/$DEV/dev); nothing to bring back"; exit 0; }

# drbd_owner: prints the DRBD resource whose mxfs-drbd@ unit manages /dev/$DEV (the unit loaded and
# active, activating, reloading or deactivating, and `drbdadm sh-dev <resource>` this device); 1
# when no such unit does.  A DRBD device mounted by hand, with no unit of the DRBD program running
# for it, is not managed: nothing else would bring it back.
drbd_owner() {
    local unit load active res d
    command -v drbdadm > /dev/null 2>&1 || return 1
    while read -r unit load active _; do
        [ "$load" = loaded ] || continue
        case $active in active|activating|reloading|deactivating) ;; *) continue ;; esac
        res=${unit#mxfs-drbd@}; res=${res%.service}
        d=$(timeout 10 drbdadm sh-dev "$res" 2> /dev/null | head -1)
        [ -n "$d" ] || continue
        if [ "$(basename "$(readlink -f "$d")")" = "$DEV" ]; then
            echo "$res"
            return 0
        fi
    done < <(timeout 15 systemctl list-units --plain --no-legend --all 'mxfs-drbd@*.service' 2> /dev/null)
    return 1
}
if [ "$MXFS_REJOIN_LEAVE_DRBD" = 1 ] && res=$(drbd_owner); then
    guard=$(systemctl is-active mxfs-drbd-guard.service 2> /dev/null)
    if [ "$guard" = active ]; then
        log "the cluster fenced this node from /dev/$DEV, the DRBD device of resource $res, which mxfs-drbd@$res manages: left to the DRBD program, whose guard (mxfs-drbd-guard) rejoins it, stepping DRBD down so the peer can end the fenced incarnation, then mounting it again (MXFS_REJOIN_LEAVE_DRBD=1; 0 in $CONF rejoins it here)"
    else
        log "the cluster fenced this node from /dev/$DEV, the DRBD device of resource $res, which mxfs-drbd@$res manages: left to the DRBD program, but mxfs-drbd-guard.service is ${guard:-unknown}, not active, so nothing rejoins it until the guard runs (systemctl start mxfs-drbd-guard) or mxfs-drbd@$res is restarted (MXFS_REJOIN_LEAVE_DRBD=1; 0 in $CONF rejoins it here)"
    fi
    exit 0
fi

# The MeshXFS mounts of the device: /proc/self/mountinfo field 3 is major:minor, field 5 the mount
# point (octal-escaped), and the filesystem type follows the ' - ' separator.
mounts_of_dev() {
    awk -v d="$devnum" '$3 == d { for (i = 7; i <= NF; i++) if ($i == "-") break; if ($(i + 1) == "mxfs") print $5 }' /proc/self/mountinfo |
        while IFS= read -r m; do printf '%b\n' "$m"; done
}
mapfile -t MNTS < <(mounts_of_dev)
[ "${#MNTS[@]}" -gt 0 ] || { log "/dev/$DEV ($devnum) has no MeshXFS mount; nothing to bring back"; exit 0; }

# The rate bound, kept in /run so a reboot starts it again.
mkdir -p "$STATE"
now=$(date +%s)
recent=$(awk -v n="$now" -v w="$MXFS_REJOIN_WINDOW_S" 'n - $1 < w' "$STATE/$DEV" 2>/dev/null | wc -l)
if [ "$recent" -ge "$MXFS_REJOIN_MAX" ]; then
    log "fenced from /dev/$DEV $((recent + 1)) times within ${MXFS_REJOIN_WINDOW_S}s; not mounting it again: something keeps cutting this node off the cluster, and an operator has to find what (MXFS_REJOIN_MAX=$MXFS_REJOIN_MAX in $CONF)"
    exit 1
fi
echo "$now" >> "$STATE/$DEV"

# --- MXFS_REJOIN_UNMOUNT_ALL=1: every mount off and the device free before any mount is made ---

# Each MeshXFS mount of the device, in the order they were made: mount point and the directory of
# the filesystem it shows (mountinfo fields 5 and 4; '/' for a mount of the filesystem itself, a
# directory for a bind mount), tab-separated.
mounts_with_root() {
    awk -v d="$devnum" '$3 == d { for (i = 7; i <= NF; i++) if ($i == "-") break; if ($(i + 1) == "mxfs") print $5 "\t" $4 }' /proc/self/mountinfo |
        while IFS=$'\t' read -r m r; do printf '%b\t%b\n' "$m" "$r"; done
}
# unmount_when_free <mnt>: unmount it once nothing holds it, waiting as long as a holder lives (as
# the per-mount loop below does); 1 when someone else unmounted it first
unmount_when_free() {
    local mnt=$1 t1 tries=0 delay=2 next_report=0 out holders
    t1=$(date +%s)
    while :; do
        mounts_of_dev | grep -qxF -- "$mnt" || return 1
        out=$(umount "$mnt" 2>&1) && break
        tries=$((tries + 1))
        if [ "$(date +%s)" -ge "$next_report" ]; then
            holders=""
            command -v fuser > /dev/null 2>&1 && holders=$(fuser -vm "$mnt" 2>&1 | tail -n +2 | tr -s ' \t' ' ' | head -8 | tr '\n' ';')
            log "umount $mnt refused after $(( $(date +%s) - t1 ))s ($tries tries): ${out:-no message}; holders: ${holders:-unknown}"
            next_report=$(( $(date +%s) + 60 ))
        fi
        sleep "$delay"
        [ "$delay" -lt 10 ] && delay=$((delay * 2))
    done
    log "unmounted $mnt after $(( $(date +%s) - t1 ))s ($tries refusals)"
    return 0
}
# dev_free: 0 once no filesystem holds the device.  An exclusive open of a block device fails
# EBUSY while a mounted filesystem has claimed it, whichever mount namespace that mount is in.
dev_free() {
    python3 -I -c 'import os, sys
try:
    os.close(os.open(sys.argv[1], os.O_RDONLY | os.O_EXCL))
except OSError:
    sys.exit(1)' "/dev/$DEV" 2> /dev/null
}
# other_ns_holders: the mount namespaces other than this one whose mount tables list the device,
# each as a process in it, its command name and the mount point there.  Read from
# /proc/<pid>/ns/mnt, /proc/<pid>/mountinfo and /proc/<pid>/comm only: none of them takes the
# process's memory lock, which a task stuck in the shut-down filesystem can hold.
other_ns_holders() {
    local me p ns checked="" out="" mp
    me=$(readlink /proc/self/ns/mnt)
    for p in /proc/[0-9]*; do
        ns=$(readlink "$p/ns/mnt" 2> /dev/null) || continue
        [ "$ns" = "$me" ] && continue
        case " $checked " in *" $ns "*) continue ;; esac
        checked="$checked $ns"
        mp=$(awk -v d="$devnum" '$3 == d { print $5; exit }' "$p/mountinfo" 2> /dev/null)
        [ -n "$mp" ] || continue
        out="$out $ns: pid ${p#/proc/} ($(cat "$p/comm" 2> /dev/null)) at $(printf '%b' "$mp");"
    done
    echo "${out:- no mount namespace lists it (a reference held inside the kernel)}"
}
# mount_again <mnt> <src> <opts> <fstab>: the mount made again, tried with backoff as below
mount_again() {
    local mnt=$1 src=$2 opts=$3 fstab=$4 i delay=2 out mrc
    for ((i = 1; i <= MXFS_REJOIN_MOUNT_TRIES; i++)); do
        if findmnt -n --mountpoint "$mnt" > /dev/null 2>&1; then
            log "$mnt is mounted again by someone else ($(findmnt -n -o SOURCE,FSTYPE --mountpoint "$mnt" | head -1)); leaving it"
            return 0
        fi
        if [ "$fstab" = 1 ]; then
            out=$(mount "$mnt" 2>&1); mrc=$?
        else
            out=$(mount -t mxfs -o "$opts" "$src" "$mnt" 2>&1); mrc=$?
        fi
        if [ "$mrc" = 0 ]; then
            log "mounted $mnt again (try $i, $(( $(date +%s) - REJOIN_T0 ))s after the fence was reported): a new incarnation"
            return 0
        fi
        log "mount of $mnt refused (try $i of $MXFS_REJOIN_MOUNT_TRIES): ${out:-no message}"
        sleep "$delay"
        [ "$delay" -lt 30 ] && delay=$((delay * 2))
        [ "$delay" -gt 30 ] && delay=30
    done
    log "gave up mounting $mnt again after $MXFS_REJOIN_MOUNT_TRIES refusals; it stays unmounted until an operator mounts it"
    return 1
}
rejoin_all() {
    local recs=() mnt root src opts fstab gone i n rc=0 first="" deadline next=0 r desc="" US=$'\x1f'
    REJOIN_T0=$(date +%s)
    # 1. every mount noted before any is touched
    while IFS=$'\t' read -r mnt root; do
        src=$(findmnt -n -o SOURCE --mountpoint "$mnt" 2> /dev/null | head -1)
        opts=$(findmnt -n -o OPTIONS --mountpoint "$mnt" 2> /dev/null | head -1)
        fstab=0
        findmnt --fstab -n --mountpoint "$mnt" > /dev/null 2>&1 && fstab=1
        recs+=("$mnt$US$root$US$src$US$opts$US$fstab${US}0")
        desc="$desc $mnt(dir=$root fstab=$fstab)"
    done < <(mounts_with_root)
    n=${#recs[@]}
    log "the cluster fenced this node from /dev/$DEV ($devnum); all $n of its MeshXFS mounts here are unmounted once nothing holds them, the device must then be free, and they are mounted again:$desc"
    # 2. all of them off, the last made first
    for ((i = n - 1; i >= 0; i--)); do
        IFS=$US read -r mnt root src opts fstab gone <<<"${recs[$i]}"
        if ! unmount_when_free "$mnt"; then
            log "$mnt is no longer mounted from /dev/$DEV (unmounted by someone else); not mounting it again"
            recs[$i]="$mnt$US$root$US$src$US$opts$US$fstab${US}1"
        fi
    done
    # 3. the device free: no other namespace's mount still keeps the shut-down filesystem alive
    if ! command -v python3 > /dev/null 2>&1; then
        log "cannot test whether /dev/$DEV is free (no python3); mounting again without that test"
    else
        deadline=$(( $(date +%s) + MXFS_REJOIN_HOLD_WAIT_S ))
        while ! dev_free; do
            if [ "$(date +%s)" -ge "$deadline" ]; then
                log "gave up: /dev/$DEV is still held by the shut-down filesystem ${MXFS_REJOIN_HOLD_WAIT_S}s after every mount of it here was gone; held by:$(other_ns_holders) Nothing is mounted again until those mounts are gone; then run mxfs_rejoin $DEV again, or mount it by hand"
                return 1
            fi
            if [ "$(date +%s)" -ge "$next" ]; then
                log "/dev/$DEV is still held by the shut-down filesystem after every mount of it here is gone, so a mount now would be handed that filesystem again; waiting for mounts in other namespaces:$(other_ns_holders)"
                next=$(( $(date +%s) + 60 ))
            fi
            sleep 2
        done
        log "/dev/$DEV is free $(( $(date +%s) - REJOIN_T0 ))s after the fence was reported"
    fi
    # 4. the mounts made again, in the order they were made
    for ((i = 0; i < n; i++)); do
        IFS=$US read -r mnt root src opts fstab gone <<<"${recs[$i]}"
        [ "$gone" = 1 ] && continue
        if [ "$root" != / ]; then
            if [ -z "$first" ]; then
                log "cannot make the bind mount $mnt (of the filesystem's $root) again: no mount of the filesystem itself was made again before it"
                rc=1
            elif r=$(mount --bind "$first$root" "$mnt" 2>&1); then
                log "bind-mounted $first$root on $mnt again"
            else
                log "bind mount of $first$root on $mnt refused: ${r:-no message}"
                rc=1
            fi
            continue
        fi
        if mount_again "$mnt" "$src" "$opts" "$fstab"; then
            [ -n "$first" ] || first=${mnt%/}
        else
            rc=1
        fi
    done
    return "$rc"
}
if [ "$MXFS_REJOIN_UNMOUNT_ALL" = 1 ]; then
    rejoin_all
    exit $?
fi

rc=0
for mnt in "${MNTS[@]}"; do
    src=$(findmnt -n -o SOURCE --mountpoint "$mnt" 2>/dev/null | head -1)
    opts=$(findmnt -n -o OPTIONS --mountpoint "$mnt" 2>/dev/null | head -1)
    fstab=0
    findmnt --fstab -n --mountpoint "$mnt" > /dev/null 2>&1 && fstab=1
    log "the cluster fenced this node from $src on $mnt; it will be unmounted once nothing holds it and mounted again (fstab=$fstab options=$opts)"

    # 2. Unmount once nothing holds it.  Waits as long as a holder lives: the holders already got
    # their errors, and killing them is not this program's call.
    t0=$(date +%s); tries=0; delay=2; next_report=0
    while :; do
        if ! mounts_of_dev | grep -qxF -- "$mnt"; then
            log "$mnt is no longer mounted from /dev/$DEV (unmounted by someone else); not mounting it again"
            continue 2
        fi
        out=$(umount "$mnt" 2>&1) && break
        tries=$((tries + 1))
        if [ "$(date +%s)" -ge "$next_report" ]; then
            holders=""
            command -v fuser > /dev/null 2>&1 && holders=$(fuser -vm "$mnt" 2>&1 | tail -n +2 | tr -s ' \t' ' ' | head -8 | tr '\n' ';')
            log "umount $mnt refused after $(( $(date +%s) - t0 ))s ($tries tries): ${out:-no message}; holders: ${holders:-unknown}"
            next_report=$(( $(date +%s) + 60 ))
        fi
        sleep "$delay"
        [ "$delay" -lt 10 ] && delay=$((delay * 2))
    done
    log "unmounted $mnt after $(( $(date +%s) - t0 ))s ($tries refusals)"

    # 3-4. Mount it again.
    delay=2
    for ((i = 1; i <= MXFS_REJOIN_MOUNT_TRIES; i++)); do
        if findmnt -n --mountpoint "$mnt" > /dev/null 2>&1; then
            log "$mnt is mounted again by someone else ($(findmnt -n -o SOURCE,FSTYPE --mountpoint "$mnt" | head -1)); leaving it"
            continue 2
        fi
        if [ "$fstab" = 1 ]; then
            out=$(mount "$mnt" 2>&1); mrc=$?
        else
            out=$(mount -t mxfs -o "$opts" "$src" "$mnt" 2>&1); mrc=$?
        fi
        if [ "$mrc" = 0 ]; then
            log "mounted $mnt again (try $i, $(( $(date +%s) - t0 ))s after the fence was reported): a new incarnation"
            continue 2
        fi
        log "mount of $mnt refused (try $i of $MXFS_REJOIN_MOUNT_TRIES): ${out:-no message}"
        sleep "$delay"
        [ "$delay" -lt 30 ] && delay=$((delay * 2))
        [ "$delay" -gt 30 ] && delay=30
    done
    log "gave up mounting $mnt again after $MXFS_REJOIN_MOUNT_TRIES refusals; it stays unmounted until an operator mounts it"
    rc=1
done
exit "$rc"
