#!/bin/bash
# lun_pool.sh — a pool of fixed-size test LUNs on clyde's SCST target, handed
# out to a set of nodes for the length of one run and taken back after it.
#
# WHY.  Every test configuration used to get a LUN of its own, made for it and
# kept forever: the rig's :shared image, one per rig group, one per platform
# set, plus snapshots of the ones that went corrupt.  They were sparse, sized
# for the largest geometry anything had ever been graded on (128 GiB, 64 GiB),
# and a sparse file grows into whatever a test writes, on the one filesystem
# that also holds every guest image and the host journal.  A run needs A LUN,
# not ITS LUN: so the LUNs are generic, and a run borrows one.
#
# THE LUNS.  <pool dir>/lunNN.img, each a FIXED size allocated in full at
# create (fallocate), so it cannot grow and the pool's footprint is known the
# day it is made.  Each is an SCST vdisk_fileio device mxfspoolNN exported as
# its own target iqn.2026-05.local.mxfs:pool-NN.  The target has NO default
# LUN: LUN 0 lives only in the ini_group `alloc`, which holds the initiator
# names of the nodes the LUN is allocated to and nobody else's.  A free LUN's
# group is empty, so a node that logs in to it (a SendTargets discovery
# followed by a bare login does exactly that) sees no disk.
#
# ALLOCATION.  `alloc` records an owner — a pid and its start time — in
# <pool dir>/lunNN.owner.  While that process lives nobody else gets the LUN
# or any of its nodes: alloc refuses a node a live allocation holds, and an
# owner that asks again is handed the LUN it already holds (a run.sh started
# inside run.sh).  When the owner exits the allocation is KEPT, still bound:
# the cluster formed on it is intact, so the next run on exactly that node set
# adopts it without rebinding, and a filtered rerun finds its cluster still
# mounted.  A kept allocation is released when a new one names any of its
# nodes, or, oldest first, when no LUN is free; `free` releases one at once.
# A run that is killed therefore holds nothing anyone else needs.
#
# Binding a node logs it out of every target, deletes every node record,
# unmounts any mxfs on it and unloads the module, then logs it in to this
# LUN's target alone, with node.startup=automatic so a reboot logs it back in
# (the platform rounds reboot their nodes).  Every node must then read the
# same WWID through the device, or the allocation is undone.
#
# Nothing here formats a LUN.  The run that holds it formats it, and a stale
# filesystem left by the previous holder is what that format replaces.  A
# harness that wants a corrupt platter kept copies the image before its run
# ends: the next holder formats it.
#
# SCST objects are runtime-only: after a clyde reboot run `up`, which
# re-registers every image already in the pool and puts the rig's standing sda
# I/O setting back (tools/rig_sda_io.sh standing).  Idempotent.
#
# BLOCK SIZE.  A LUN's logical block size is fixed when it is made: 512, or
# 4096 for a 4K-native LUN (docs/4kn-support.md), recorded in <pool dir>/
# lunNN.bs and handed to SCST as the device's blocksize.  A LUN made before the
# pool recorded one has no lunNN.bs and is 512.  alloc hands out a LUN of the
# block size it is asked for, 512 unless told otherwise, so a run on a 512-byte
# attachment never lands on a 4K-native LUN or the other way round: the volume's
# layout follows the device's block size, and a board on one says nothing about
# the other.
#
# RE-BLOCKING A FREE LUN.  The large LUNs (80G for 9-16 nodes, 144G beyond,
# run.sh) exist once each, and /mxfs has no room for a second set at the other
# block size.  alloc --reblock may therefore take a FREE LUN of the other block
# size when none of the asked one is free, and re-register its SCST device at
# the asked block size before the bind: the same image and no new space, under
# the pool lock (the LUN is claimed first) and inside scst_quiet_begin (the
# same discipline as every registration).  It is refused while the LUN's target
# has a session.  The old device and its target are removed (scripts/
# scst_setup.sh teardown: target disabled, its LUN and groups deleted, the
# device deleted) and added again with the new blocksize, which SCST fixes only
# at add_device; lunNN.bs records it.  The previous holder's filesystem on the
# image is what the next format replaces, as on any allocation.
#
# Usage:
#   tools/lun_pool.sh create <count> [<size>] [--block-size 512|4096]
#                                               add <count> LUNs (default 20G, 512)
#   tools/lun_pool.sh up                        register every pool image with SCST
#   tools/lun_pool.sh alloc [--owner <pid>] [--what <text>] [--size <min>] [--paths 1|2|pass] [--block-size 512|4096] [--reblock] <node>...
#       --reblock: with no free LUN of the asked block size and size, take the
#       smallest free one of the other block size and re-register it (above)
#       --paths pass is the pass attachment: no node logs in; each node's VM gets
#       the LUN through a target of its own that this host logs in to over
#       loopback, passed in as a shareable SCSI LUN at the guest's sda (see THE
#       PASS ATTACHMENT below).  Adopted like a direct allocation when its
#       per-node targets and disks are still bound and each guest's sda carries
#       its WWID; `up` releases it after a reboot.
#       --paths 2 logs every node in on the multipath portals (storage mpath=
#       in the lab file: one portal per path, each on a storage network of its
#       own, scripts/san_net.sh), applies tools/mpath_settings.sh, and hands
#       out the multipath map, mpatha.  It is refused unless every node
#       reaches each portal through a different NIC, none of them the NIC its
#       default route uses: two portals over one NIC are one path
#       prints: POOL_LUN id=NN size=<bytes> target=<iqn> dev=<guest path>
#                        wwid=<id> img=<host path> nodes=<a,b,..> owner=<pid> bs=<bytes>
#       --also binds the LUN BESIDE the ones the same owner already holds on
#       those nodes (single path only): the nodes keep their mounts, module
#       and sessions, so one host can mount two filesystems.  A release
#       (free, or a later plain alloc of those nodes) still unmounts every
#       mxfs on the node, so free --also LUNs only after unmounting.
#   tools/lun_pool.sh lookup --owner <pid>      the POOL_LUN line <pid> holds, if any
#   tools/lun_pool.sh lookup --nodes <a,b,..>   the line of the allocation (live or
#                                               kept) bound to exactly that node set
#   tools/lun_pool.sh free <id> | --owner <pid> [--force]
#   tools/lun_pool.sh status
#   tools/lun_pool.sh quiet <command...>        run it holding the pool lock, so
#       no allocation or release logs nodes in or out meanwhile (each login
#       is ~20 host kernel log lines; a run's host preflight samples that
#       log's rate).  Waits up to 300 s: five allocations of <= 60 s ahead.
#   tools/lun_pool.sh fault <command...>        inject a fault (freeze a guest, cut
#       or mute a storage path) while no SCST reconfiguration is in progress
#       (scst_quiet_begin below says why); waits up to 90 s.  fault-lock
#       prints the lock, for an injector that is a shell function
#   tools/lun_pool.sh snapshot <id> <label>     copy a LUN's platter out of the pool
#       (refused when it could leave the host below its free-space floor;
#       MXFS_SNAPSHOT_DIR, or the lab file's `paths snapshots=`, puts it on
#       another filesystem)
#   tools/lun_pool.sh destroy <id>              remove a free LUN and its image
#
# --owner defaults to the caller (the parent of this script).  free refuses a
# LUN whose live owner is not the one named unless --force.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
. "$HERE/tools/mxfs_lab.sh"
SSH="$HERE/tools/mxfs_sshpass.sh"
PORTAL=$(lab_need storage portal) || exit 2
PORTAL=${PORTAL%%:*}
# the portals a multipath allocation logs in on (optional), one per path:
# every target is exported on PORTAL and on each of them, and a single-path
# login names PORTAL alone
MPLIST=$(lab_get storage mpath 2>/dev/null | tr ',' ' ')
POOL=$(lab_need paths pool) || exit 2
DEFAULT_SIZE=20G
T=/sys/kernel/scst_tgt/targets/iscsi
H=/sys/kernel/scst_tgt/handlers/vdisk_fileio
LOCKFILE=$POOL/.lock
# Who holds the pool lock, and how long each hold lasted: a prep was refused after waiting 60 s
# for it while another lane held it, and nothing said which process that was
# (D-LUN-POOL-LOCK-WAIT-OVER-60S-REFUSES-A-PREP-WHILE-ANOTHER-LANE-HOLDS-IT).  The holder writes
# its pid, its command line and when it took the lock into HOLDERFILE; a hold over
# LOCK_LOG_S seconds is appended to LOCKLOG at its release.
HOLDERFILE=$POOL/.lock.holder
LOCKLOG=$POOL/lock.log
LOCK_LOG_S=10
LP_ARGS="$*"
LOCK_T0=""

tgt_of() { echo "iqn.2026-05.local.mxfs:pool-$1"; }
scstdev_of() { echo "mxfspool$1"; }
img_of() { echo "$POOL/lun$1.img"; }
owner_of() { echo "$POOL/lun$1.owner"; }
paths_of() { cat "$POOL/lun$1.paths" 2>/dev/null || echo 1; }
bs_of() { cat "$POOL/lun$1.bs" 2>/dev/null || echo 512; }  # the LUN's logical block size
# the path timescale (tools/mpath_settings.sh tmo) its multipath bind applied
# to the nodes; a binding made before it was recorded used the default, 5
tmo_of() { cat "$POOL/lun$1.tmo" 2>/dev/null || echo 5; }
dev_of() {  # the guest device of an allocation: the by-path node, the multipath map, or the passed disk
    case "$(paths_of "$1")" in
        2) echo /dev/mapper/mpatha ;;
        pass) echo /dev/sda ;;
        *) echo "/dev/disk/by-path/ip-$PORTAL:3260-iscsi-$(tgt_of "$1")-lun-0" ;;
    esac
}
ids() { local f; for f in "$POOL"/lun[0-9][0-9].img; do [ -e "$f" ] || continue; f=${f##*/lun}; echo "${f%.img}"; done; }
ssh_n() { timeout "${3:-30}" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'; }
die() { echo "lun_pool: $*" >&2; exit 1; }

# A wait on a lock another lane holds is not the waiting lap's own work: each
# one is written to MXFS_LAP_WAIT_FILE, when the batch lap bounding this run set
# it, as 'begin <pid> <epoch> <cap s> <what>' and 'end <pid> <epoch>', and
# tools/batch_lap.py extends the lap's bound by the time spent in them
# (D-BATCH-LAP-BOUND-SPENDS-95S-BEFORE-PREP-UNLOGGED-IN-POOL-LOCK-OR-PREFLIGHT).
lap_wait() {  # begin <cap s> <what> | end
    [ -n "${MXFS_LAP_WAIT_FILE:-}" ] || return 0
    if [ "$1" = begin ]; then echo "begin $$ $(date +%s.%N) $2 $3" >> "$MXFS_LAP_WAIT_FILE"
    else echo "end $$ $(date +%s.%N)" >> "$MXFS_LAP_WAIT_FILE"; fi
}

pool_lock() {  # serialise every decision about who holds what
    mkdir -p "$POOL" || die "cannot create $POOL"
    exec {LOCKFD}>>"$LOCKFILE" || die "cannot open $LOCKFILE"
    local t0=$SECONDS holder got=1
    lap_wait begin "${1:-60}" "pool lock"
    flock -w "${1:-60}" "$LOCKFD" || got=0
    lap_wait end
    if [ "$got" = 0 ]; then
        holder=$(cat "$HOLDERFILE" 2>/dev/null)
        [ -n "$holder" ] && [ -d "/proc/${holder%% *}" ] || holder="${holder:-none recorded} (not running)"
        die "pool lock not taken in ${1:-60} s: $LOCKFILE; held by: $holder"
    fi
    # a run's time before its prep is counted against a batch lap's bound
    # (D-BATCH-LAP-BOUND-SPENDS-95S-BEFORE-PREP-UNLOGGED-IN-POOL-LOCK-OR-PREFLIGHT):
    # say how long the lock took, on stderr, which no caller parses
    [ $(( SECONDS - t0 )) -gt 0 ] && echo "lun_pool: pool lock waited $(( SECONDS - t0 )) s" >&2
    echo "$$ $(date -u +%FT%TZ) lun_pool.sh $LP_ARGS" > "$HOLDERFILE"
    LOCK_T0=$SECONDS
    return 0
}
pool_unlock() {
    if [ -n "$LOCK_T0" ]; then
        [ $(( SECONDS - LOCK_T0 )) -gt "$LOCK_LOG_S" ] && \
            echo "$(date -u +%FT%TZ) held $(( SECONDS - LOCK_T0 )) s by pid $$: lun_pool.sh $LP_ARGS" >> "$LOCKLOG"
        : > "$HOLDERFILE"
        LOCK_T0=""
    fi
    exec {LOCKFD}>&-
}

# A write to an SCST management file suspends the WHOLE target: SCST stops
# admitting commands on every LUN it exports and waits, up to 90 s
# (SCST_SUSPEND_TIMEOUT_USER), for every command already admitted to finish.
# A command whose initiator cannot answer -- a guest that is frozen, or whose
# storage path is cut or muted -- finishes only when its connection times out,
# and for that long every LUN on the host stalls.  Measured 2026-10-19
# 19:14:14Z: a bind of test29/test30 waited 49 s ('Waiting for 1 active
# commands', the one a WRITE of test18, frozen by path_fenced_return 12 s
# before), and every cluster on the host lost its storage for those 49 s and
# self-fenced.
#
# So every reconfiguration runs inside scst_quiet_begin/scst_quiet_end: it
# holds SCSTLOCK exclusive and starts only once the hypervisor shows no such
# fault in effect (san_faults reads the guests' state, not anyone's record of
# it, so an injector that does not know about this is still seen).  An
# injector that goes through `fault` takes SCSTLOCK shared for the instant it
# injects, so no fault begins between that check and the writes.
#
# The wait is bounded by the longest window a fault on the rig holds a
# command: path_fenced_return keeps its victim frozen until the peers fence it,
# measured 131 s (19:14:02-19:16:13Z the same day); the path rows cut one path
# for 60 s at a time.  Two groups faulting back to back: 2 x 131 = 262 s.
SCSTLOCK=$POOL/.scst.lock
SCST_QUIET_WAIT_S=${MXFS_SCST_QUIET_WAIT_S:-262}
VIRSH="virsh -c qemu:///system"
SANNETS=$(for k in a b; do v=$(lab_get san "$k" 2>/dev/null) && echo "${v%%,*}"; done)

san_faults() {  # every fault in effect that can keep a command on the target from finishing
    local d m
    $VIRSH list --state-paused --name 2>/dev/null | grep . | sed 's/^/paused /'
    for d in $($VIRSH list --state-running --name 2>/dev/null); do
        for m in $($VIRSH domiflist "$d" 2>/dev/null | awk -v nets=" $(echo $SANNETS) " 'index(nets, " " $3 " ") {print $5}'); do
            [ "$($VIRSH domif-getlink "$d" "$m" 2>/dev/null | awk '{print $2}')" = down ] && echo "path-down $d $m"
        done
    done
    tc qdisc show 2>/dev/null | awk '$2 == "netem" {print "muted " $5}'
}

scst_quiet_begin() {  # hold SCSTLOCK exclusive with no fault in effect, or fail
    local t0=$SECONDS f=""
    exec {SCSTFD}>>"$SCSTLOCK" || { echo "lun_pool: cannot open $SCSTLOCK" >&2; return 1; }
    lap_wait begin $(( SCST_QUIET_WAIT_S + 90 )) "an SCST injector or a fault in effect"
    while :; do
        if flock -x -w 90 "$SCSTFD"; then
            f=$(san_faults)
            [ -z "$f" ] && { lap_wait end; return 0; }
            flock -u "$SCSTFD"
        else
            f="an injector held $SCSTLOCK 90 s"
        fi
        [ $((SECONDS - t0)) -lt "$SCST_QUIET_WAIT_S" ] || break
        sleep 2
    done
    lap_wait end
    exec {SCSTFD}>&-
    echo "lun_pool: no SCST reconfiguration: a fault stayed in effect ${SCST_QUIET_WAIT_S} s, and a reconfiguration would stall every LUN behind it: $(echo $f)" >&2
    return 1
}
scst_quiet_end() { exec {SCSTFD}>&-; }

starttime_of() {  # <pid> -> field 22 of /proc/<pid>/stat, or nothing
    local s
    s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
    s=${s##*) }
    set -- $s
    echo "${20}"
}
state_of() {  # <pid> -> field 3 of /proc/<pid>/stat (R, S, D, Z, X, ...), or nothing
    local s
    s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
    s=${s##*) }
    set -- $s
    echo "$1"
}

# An owner file is one line:  <pid> <starttime> <nodes,comma> <iso time> <what...>
owner_field() {  # <id> <n> -> the n-th field (1-based) of the owner line
    awk -v n="$2" 'NR == 1 { print $n }' "$(owner_of "$1")" 2>/dev/null
}
owner_live() {  # <id> -> 0 iff the LUN has an owner and that process still runs
    local f pid st
    f=$(owner_of "$1")
    [ -s "$f" ] || return 1
    pid=$(owner_field "$1" 1); st=$(owner_field "$1" 2)
    [ -n "$pid" ] && [ "$(starttime_of "$pid")" = "$st" ] || return 1
    # A zombie (Z) or dying (X) owner has exited and owns nothing, though its
    # /proc entry keeps its start time until its parent reaps it.  A parent that
    # reaps late (tools/batch_lap.py's subreaper reaps orphans only when a lap
    # ends) left drbd_rig.sh up's killed holder a zombie, and every later step
    # of the lap was refused its own node.  LUN_POOL_ZOMBIE_DEAD=0 reads a
    # zombie as live, as before.
    [ "${LUN_POOL_ZOMBIE_DEAD:-1}" = 0 ] && return 0
    case "$(state_of "$pid")" in Z|X) return 1 ;; esac
    return 0
}

lun_size() { stat -c %s "$(img_of "$1")" 2>/dev/null; }

register() {  # <id>: the SCST device and target exist, target has no default LUN
    local id=$1 tgt dev img g
    tgt=$(tgt_of "$id"); dev=$(scstdev_of "$id"); img=$(img_of "$id")
    # A multipath portal is an address a storage network's bridge already
    # holds.  It is never added here as an alias beside PORTAL: that made two
    # portals on one wire, which no path fault can tell apart.
    local p
    for p in $MPLIST; do
        ip -4 -o addr show | grep -q "inet $p/" \
            || { echo "lun_pool: multipath portal $p is not an address on this host (scripts/san_net.sh host)" >&2; return 1; }
    done
    # scst_setup.sh writes the target's management files on every call
    scst_quiet_begin || return 1
    register_writes "$id"; local rc=$?
    scst_quiet_end
    return $rc
}
register_writes() {  # <id>: register's writes, under scst_quiet_begin
    local id=$1 tgt dev img g bs
    tgt=$(tgt_of "$id"); dev=$(scstdev_of "$id"); img=$(img_of "$id"); bs=$(bs_of "$id")
    MXFS_SCST_IMG=$img MXFS_SCST_DEV=$dev MXFS_SCST_TGT=$tgt MXFS_SCST_PORTAL_IP="$PORTAL${MPLIST:+ $MPLIST}" \
        MXFS_SCST_BLOCKSIZE=$bs \
        timeout 60 "$HERE/scripts/scst_setup.sh" setup | grep -E 'SCST_SETUP|FAIL' >/dev/null || return 1
    # scst_setup.sh reuses a device of the same name whatever file it holds,
    # and whatever block size it was added with.
    g=$(sudo cat "/sys/kernel/scst_tgt/devices/$dev/filename" 2>/dev/null | head -1)
    [ "$g" = "$img" ] || { echo "lun_pool: SCST device $dev holds '$g', not $img" >&2; return 1; }
    g=$(sudo cat "/sys/kernel/scst_tgt/devices/$dev/blocksize" 2>/dev/null | head -1)
    [ "$g" = "$bs" ] || { echo "lun_pool: SCST device $dev has blocksize '$g', not lun$id's $bs" >&2; return 1; }
    g=$T/$tgt/ini_groups
    [ -d "$g/alloc" ] || echo "create alloc" | sudo tee "$g/mgmt" >/dev/null || return 1
    [ -d "$g/alloc/luns/0" ] || echo "add $dev 0" | sudo tee "$g/alloc/luns/mgmt" >/dev/null || return 1
    if [ -d "$T/$tgt/luns/0" ]; then
        echo "del 0" | sudo tee "$T/$tgt/luns/mgmt" >/dev/null || return 1
    fi
    return 0
}

reblock() {  # <id> <bs>: a claimed FREE LUN's SCST device re-registered at <bs> (RE-BLOCKING above)
    local id=$1 nbs=$2 tgt dev img s obs rc
    tgt=$(tgt_of "$id"); dev=$(scstdev_of "$id"); img=$(img_of "$id"); obs=$(bs_of "$id")
    s=$(sudo ls "$T/$tgt/sessions" 2>/dev/null | grep -vc '^mgmt$')
    [ "${s:-0}" = 0 ] || { echo "lun_pool: lun$id has ${s} session(s) on $tgt; its block size is not changed" >&2; return 1; }
    scst_quiet_begin || return 1
    # the sessions again, now that nothing reconfigures SCST beside this
    s=$(sudo ls "$T/$tgt/sessions" 2>/dev/null | grep -vc '^mgmt$')
    if [ "${s:-0}" != 0 ]; then
        scst_quiet_end
        echo "lun_pool: lun$id gained ${s} session(s) on $tgt; its block size is not changed" >&2
        return 1
    fi
    if ! MXFS_SCST_IMG=$img MXFS_SCST_DEV=$dev MXFS_SCST_TGT=$tgt MXFS_SCST_PORTAL_IP="$PORTAL${MPLIST:+ $MPLIST}" \
            timeout 60 "$HERE/scripts/scst_setup.sh" teardown 2>&1 | grep -q 'SCST_TEARDOWN_OK'; then
        scst_quiet_end
        echo "lun_pool: lun$id: the teardown of $dev/$tgt before re-blocking did not complete" >&2
        return 1
    fi
    echo "$nbs" > "$POOL/lun$id.bs"
    unlink "$POOL/lun$id.wwid" 2>/dev/null
    register_writes "$id"; rc=$?
    scst_quiet_end
    [ "$rc" = 0 ] || { echo "lun_pool: lun$id: re-registration at $nbs-byte blocks failed (was $obs)" >&2; return "$rc"; }
    echo "lun_pool: lun$id re-registered at $nbs-byte blocks (was $obs), same image $img" >&2
    return 0
}

set_initiators() {  # <id> <iqn>...: the alloc group holds exactly these
    local id=$1 g ini ops=() op rc=0; shift
    g=$T/$(tgt_of "$id")/ini_groups/alloc/initiators
    [ -d "$g" ] || return 1
    for ini in "$@"; do
        [ -e "$g/$ini" ] || ops+=("add $ini")
    done
    for ini in $(ls "$g" | grep -v '^mgmt$'); do
        case " $* " in *" $ini "*) ;; *) ops+=("del $ini") ;; esac
    done
    [ "${#ops[@]}" = 0 ] && return 0
    scst_quiet_begin || return 1
    for op in "${ops[@]}"; do
        echo "$op" | sudo tee "$g/mgmt" >/dev/null || { rc=1; break; }
    done
    scst_quiet_end
    return $rc
}

initiator_of() {  # <node> -> its InitiatorName, or nothing
    # Three tries 5 s apart: a set is allocated right after it is powered up,
    # and 0.90.39's debian13-1 missed the one ssh it got on a host deep in
    # swap, which cost that platform its whole round.  A name that stays
    # unreadable for three tries still fails the allocation.
    local i ini
    for i in 1 2 3; do
        ini=$(ssh_n "$1" 'sed -n "s/^InitiatorName=//p" /etc/iscsi/initiatorname.iscsi' | grep -a '^iqn\.' | tail -1)
        [ -n "$ini" ] && { echo "$ini"; return 0; }
        [ $i -lt 3 ] && sleep 5
    done
}

# Unmount every mxfs on the node.  The mountpoint gate before fuser -km is
# load-bearing: on a directory that is not a mountpoint fuser resolves to the
# root filesystem and kills sshd.  It gates fuser only, never the umount: a
# mount whose LUN has gone (the pool rebound it to another group) answers its
# root's stat with EIO, so mountpoint says no while /proc/mounts still lists
# it, and a plain umount then succeeds at once (measured 2026-10-11, test8-16
# after lun12 was released under them: every bind failed UNMOUNT_FAIL with no
# umount tried).  Each umount is bounded: an unbounded one that hangs in the
# kernel is a task nothing can kill.
NODE_UNMOUNT='
    for m in $(awk "\$3 == \"mxfs\" {print \$2}" /proc/mounts); do
        for t in 1 2 3 4 5; do
            awk -v m="$m" "\$2 == m && \$3 == \"mxfs\" {f=1} END {exit !f}" /proc/mounts || break
            if mountpoint -q "$m"; then fuser -km "$m" 2>/dev/null; sleep 1; fi
            timeout 30 umount "$m" 2>/dev/null && break
            sleep 1
        done
    done
    if grep -q " mxfs " /proc/mounts; then echo UNMOUNT_FAIL; exit 0; fi'

# A login by hand on a node that booted with no node record leaves the
# distribution's iSCSI login unit inactive (its condition is a non-empty node
# directory), and that unit's stop is what logs every session out before the
# network goes at shutdown.  With the unit inactive the session stayed up when
# systemd took the network down; lvm2-monitor's stop then read the LUN through
# the dead path and waited out the session's 120 s replacement timeout, so the
# node overran lab_power.sh's 90 s shutdown bound and was destroyed
# (tests/fourkn_lun_shutdown_probe.sh, tests/fourkn_lun.sh).  So every login
# here starts the unit, and the bind requires it active: open-iscsi.service on
# Debian, Ubuntu and Proxmox VE, iscsi.service on RHEL and its rebuilds.
#
# LUN_POOL_ISCSI_UNIT=0 is that fix's control: no login starts the unit and no
# bind requires it active, exactly as before the fix (each LOGIN_OK line still
# reports the unit's state).  It reaches all three logins, the single-path, the
# --also and the multipath one, so a lap can take the fix out of whichever bind
# it measures without a diff held over the tree.  Default 1, the fix.
ISCSI_UNIT_FIX=${LUN_POOL_ISCSI_UNIT:-1}
case "$ISCSI_UNIT_FIX" in 0|1) ;; *) die "LUN_POOL_ISCSI_UNIT is 0 (the fix's control) or 1 (the fix), not '$ISCSI_UNIT_FIX'" ;; esac
ISCSI_UNIT_START='
            [ -n "$u" ] && systemctl start $u >/dev/null 2>&1'
[ "$ISCSI_UNIT_FIX" = 0 ] && ISCSI_UNIT_START=""
ISCSI_UNIT='
            u=""
            for c in open-iscsi.service iscsi.service; do
                systemctl cat $c >/dev/null 2>&1 && { u=$c; break; }
            done'"$ISCSI_UNIT_START"'
            unit="${u:-none}:$([ -n "$u" ] && systemctl is-active $u 2>/dev/null)"'

NODE_LOGIN=$NODE_UNMOUNT'
    for t in 1 2 3 4 5; do lsmod | grep -q "^mxfs " || break; rmmod mxfs 2>/dev/null && break; sleep 2; done
    lsmod | grep -q "^mxfs " && { echo LOGIN_FAIL mxfs still loaded; exit 0; }
    mkdir -p /etc/multipath/conf.d
    printf "defaults {\n    find_multipaths strict\n}\n" > /etc/multipath/conf.d/mxfs.conf
    multipath -F >/dev/null 2>&1
    > /etc/multipath/wwids 2>/dev/null
    > /etc/multipath/bindings 2>/dev/null
    systemctl restart multipathd >/dev/null 2>&1
    for try in 1 2 3; do
        iscsiadm -m node -u >/dev/null 2>&1
        iscsiadm -m node -o delete >/dev/null 2>&1
        iscsiadm -m node -o new -T TGT -p PORTAL:3260 >/dev/null 2>&1
        iscsiadm -m node -T TGT -p PORTAL:3260 --op update -n node.startup -v automatic >/dev/null 2>&1
        iscsiadm -m node -T TGT -p PORTAL:3260 --login >/dev/null 2>&1
        iscsiadm -m session --rescan >/dev/null 2>&1
        sleep 2
        d=$(readlink -f DEVPATH 2>/dev/null)
        if [ -b "$d" ]; then'"$ISCSI_UNIT"'
            echo "LOGIN_OK sessions=$(iscsiadm -m session 2>/dev/null | grep -c iqn) wwid=$(cat /sys/block/$(basename $d)/device/wwid 2>/dev/null | tr -d " ") iscsi_unit=$unit"
            exit 0
        fi
        sleep 3
    done
    echo LOGIN_FAIL no device'

# A second LUN beside the one the node already holds (alloc --also): nothing
# the node has is touched -- no unmount, no module unload, no logout -- this
# target's node record is added and logged in, and the device must appear.
NODE_LOGIN_ALSO='
    for try in 1 2 3; do
        iscsiadm -m node -o new -T TGT -p PORTAL:3260 >/dev/null 2>&1
        iscsiadm -m node -T TGT -p PORTAL:3260 --op update -n node.startup -v automatic >/dev/null 2>&1
        iscsiadm -m node -T TGT -p PORTAL:3260 --login >/dev/null 2>&1
        iscsiadm -m session --rescan >/dev/null 2>&1
        sleep 2
        d=$(readlink -f DEVPATH 2>/dev/null)
        if [ -b "$d" ]; then'"$ISCSI_UNIT"'
            echo "LOGIN_OK sessions=$(iscsiadm -m session 2>/dev/null | grep -c iqn) wwid=$(cat /sys/block/$(basename $d)/device/wwid 2>/dev/null | tr -d " ") iscsi_unit=$unit"
            exit 0
        fi
        sleep 3
    done
    echo LOGIN_FAIL no device'

# Two paths: a node record per multipath portal, each logged in at boot, and
# multipathd assembling them as mpatha under the settings of
# tools/mpath_settings.sh (the multipath text arrives base64 in MPCONF, the
# initiator settings as "name value" lines in ISCSISET).  The wwids and
# bindings files are cleared so this LUN's map is the one named mpatha.  Each
# portal must be reached through a NIC of its own that is not the NIC the
# default route uses, or the login is refused: paths that share a NIC, or
# share the cluster's, cannot fail alone.  The WWID reported is the SCSI one
# of a path under the map, the same identifier a single-path node reads.
NODE_LOGIN_MP=$NODE_UNMOUNT'
    for t in 1 2 3 4 5; do lsmod | grep -q "^mxfs " || break; rmmod mxfs 2>/dev/null && break; sleep 2; done
    lsmod | grep -q "^mxfs " && { echo LOGIN_FAIL mxfs still loaded; exit 0; }
    def=$(ip -4 route show default | sed -n "s/.* dev \([^ ]*\).*/\1/p" | head -1)
    nics=""
    for p in MPLIST; do
        # A node just booted may not have its storage NICs addressed yet
        # (DHCP lands seconds after sshd answers), and until then the portal
        # routes through the default NIC: wait for it, 30 s at most.
        for w in $(seq 30); do
            d=$(ip -4 route get $p 2>/dev/null | sed -n "s/.* dev \([^ ]*\).*/\1/p" | head -1)
            [ -n "$d" ] && [ "$d" != "$def" ] && break
            sleep 1
        done
        [ -n "$d" ] && [ "$d" != "$def" ] || { echo "LOGIN_FAIL portal $p is reached through ${d:-nothing}, the default route NIC is $def: no storage NIC for this path"; exit 0; }
        case " $nics " in *" $d "*) echo "LOGIN_FAIL portals share NIC $d: one path, not two"; exit 0 ;; esac
        nics="$nics $d"
    done
    # what the node held before this bind, and what the logout of it said: a
    # LOGIN_FAIL carries both (lapq_spm5w1 lines 2-4 failed with nothing but
    # paths=0, while test13 still held two sessions to another LUN target)
    pre=$(iscsiadm -m session 2>&1 | tr "\n" ";")
    lo=$(iscsiadm -m node -u 2>&1 | tail -3 | tr "\n" ";")
    iscsiadm -m node -o delete >/dev/null 2>&1
    multipath -F >/dev/null 2>&1
    mkdir -p /etc/multipath/conf.d
    echo MPCONF | base64 -d > /etc/multipath/conf.d/mxfs.conf
    > /etc/multipath/wwids 2>/dev/null
    rm -f /etc/multipath/bindings 2>/dev/null
    systemctl enable iscsid multipathd >/dev/null 2>&1
    systemctl restart multipathd >/dev/null 2>&1
    # Each session is BOUND to its path NIC (an iSCSI iface with
    # net_ifacename).  Unbound, a session whose NIC lost its link reconnects
    # through the default route, because the portal is still reachable that
    # way: measured 2026-10-04, a path whose cable was pulled stalled for 10 s
    # and then carried I/O again, over the cluster NIC.
    for p in MPLIST; do
        d=$(ip -4 route get $p 2>/dev/null | sed -n "s/.* dev \([^ ]*\).*/\1/p" | head -1)
        iscsiadm -m iface -I mxfs-$d --op new >/dev/null 2>&1
        iscsiadm -m iface -I mxfs-$d --op update -n iface.net_ifacename -v $d >/dev/null 2>&1
        iscsiadm -m node -o new -T TGT -p $p:3260 -I mxfs-$d >/dev/null 2>&1
        iscsiadm -m node -T TGT -p $p:3260 -I mxfs-$d --op update -n node.startup -v automatic >/dev/null 2>&1
        echo "ISCSISET" | tr ";" "\n" | while read k v; do
            [ -n "$k" ] && iscsiadm -m node -T TGT -p $p:3260 -I mxfs-$d --op update -n "$k" -v "$v" >/dev/null 2>&1
        done
        out=$(iscsiadm -m node -T TGT -p $p:3260 -I mxfs-$d --login 2>&1); rc=$?
        lg="$lg [$p via $d rc=$rc: $(echo "$out" | tail -2 | tr "\n" " ")]"
    done
    iscsiadm -m session --rescan >/dev/null 2>&1
    for t in $(seq 1 15); do
        multipath >/dev/null 2>&1
        n=$(multipath -ll mpatha 2>/dev/null | grep -cE "[0-9]+:[0-9]+:[0-9]+:[0-9]+ +sd[a-z]+ ")
        if [ -b /dev/mapper/mpatha ] && [ "${n:-0}" -ge NPATHS ]; then'"$ISCSI_UNIT"'
            sd=$(ls /sys/block/$(basename $(readlink -f /dev/mapper/mpatha))/slaves | head -1)
            echo "LOGIN_OK paths=$n nics=$(echo $nics | tr " " ,) wwid=$(cat /sys/block/$sd/device/wwid 2>/dev/null | tr -d " ") iscsi_unit=$unit"
            exit 0
        fi
        sleep 2
    done
    echo "LOGIN_FAIL paths=${n:-0} map=$([ -b /dev/mapper/mpatha ] && echo yes || echo no) logins=$lg logout=[$lo] sessions_before=[$pre] sessions_after=[$(iscsiadm -m session 2>&1 | tr "\n" ";")]"'

# What a node sees of an allocation it is still bound to: the device and the
# WWID read through it, the way a bind's LOGIN_OK reads them (the first path
# under a multipath map).  Changes nothing on the node.
NODE_PROBE_DEV='
    d=$(readlink -f DEVPATH 2>/dev/null)
    if [ -b "$d" ]; then
        b=$(basename "$d"); s=$(ls /sys/block/$b/slaves 2>/dev/null | head -1)
        echo "DEV_OK wwid=$(cat /sys/block/${s:-$b}/device/wwid 2>/dev/null | tr -d " ")"
    else
        echo "DEV_ABSENT"
    fi'

# Each DRBD minor on the node whose local disk is attached, with the iSCSI
# targets under that disk: the backing disk is read from drbdsetup's running
# configuration (`device minor N;` then `disk "<path>";` in the same volume, as
# tools/mxfs_rig_tag.sh reads it), a multipath map's paths are its slaves, and a
# path's target is its session's.  targets= is empty for a disk on no iSCSI
# session, and '?' when the disk could not be resolved.  A minor in /sys/block
# that /proc/drbd does not list (not the 8.4 layout) is reported as attached.
# Changes nothing on the node.
NODE_DRBD_ATTACHED='
    if [ -r /proc/drbd ]; then
        cfg=$(drbdsetup show 2>/dev/null)
        listed=" "
        report() {
            k=$(printf "%s\n" "$cfg" | awk -v m="$1" '"'"'
                $1 == "device" && $2 == "minor" { gsub(/;/, "", $3); cur = $3 }
                $1 == "disk" && $2 ~ /^"\// && cur == m { gsub(/[";]/, "", $2); print $2; exit }'"'"')
            d=$(readlink -f "$k" 2>/dev/null); b=$(basename "${d:-none}")
            t="?"
            if [ -n "$k" ] && [ -b "$d" ]; then
                devs=$b
                [ -n "$(ls /sys/block/$b/slaves 2>/dev/null)" ] && devs=$(ls /sys/block/$b/slaves)
                t=""
                for s in $devs; do
                    case "$s" in sd*[0-9]) s=${s%%[0-9]*} ;; esac
                    se=$(readlink -f /sys/block/$s/device 2>/dev/null | grep -o "session[0-9]*" | head -1)
                    [ -n "$se" ] && t="$t,$(cat /sys/class/iscsi_session/$se/targetname 2>/dev/null)"
                done
                [ -n "$t" ] && t="$t,"
            fi
            echo "DRBD_ATTACHED minor=$1 ds=$2 disk=${k:-unknown} dev=$b targets=$t"
        }
        for ln in $(awk '"'"'/^ *[0-9]+: cs:/ { m = $1; sub(/:$/, "", m); ds = "?"; for (i = 2; i <= NF; i++) if ($i ~ /^ds:/) ds = substr($i, 4); print m "=" ds }'"'"' /proc/drbd); do
            m=${ln%%=*}; ds=${ln#*=}
            listed="$listed$m "
            case "$ds" in Diskless|Diskless/*) continue ;; esac
            report "$m" "$ds"
        done
        for b in /sys/block/drbd*; do
            [ -e "$b" ] || continue
            m=${b##*/drbd}
            case "$listed" in *" $m "*) continue ;; esac
            report "$m" unlisted
        done
    fi
    echo DRBD_CHECK_END'

# A logout must not take the disk from under an attached DRBD.  A DRBD 8.4 node
# whose backing disk goes while it is attached panics on its next read of the
# device (D-DRBD-RIG-NODE-OOPS-IN-DRBD-CHANGE-SYNC-ON-AN-LVM-READ-WHOSE-BACKING-BIO-FAILED,
# reproduced with MeshXFS absent), and two things here take a node's disks: a
# release logs its nodes out of the LUN's target and empties its group, and a
# fresh bind logs each node out of every target.  scripts/drbd_rig.sh takes DRBD
# down before its own allocations, but a run.sh prep of the same group binds with
# no such step, so a DRBD left up by an ended or killed DRBD step lost its disk
# (D-LUN-POOL-FRESH-BIND-LOGS-OUT-A-NODE-WHOSE-DRBD-IS-STILL-UP).  So both ask each
# node first and refuse, naming the minor, while one is attached to a disk the act
# takes away (adoption and --also log nobody out, and ask nothing).  A node that
# does not answer is passed: whatever it runs, it is not reached by this script's
# own logout either.  LUN_POOL_DRBD_GUARD=0 asks nothing and goes ahead, as before:
# the control.  Default 1, the guard.
DRBD_GUARD=${LUN_POOL_DRBD_GUARD:-1}
case "$DRBD_GUARD" in 0|1) ;; *) die "LUN_POOL_DRBD_GUARD is 0 (the guard's control) or 1 (the guard), not '$DRBD_GUARD'" ;; esac
drbd_guard() {  # <what> <target, or '*' for every iSCSI target> <node>...: 0 iff nothing attached is taken
    local what=$1 tgt=$2 n td line hits="" deaf=""
    shift 2
    [ "$DRBD_GUARD" = 0 ] && return 0
    [ "$#" -gt 0 ] || return 0
    td=$(mktemp -d)
    for n in "$@"; do ( ssh_n "$n" "$NODE_DRBD_ATTACHED" 20 > "$td/$n" ) & done
    wait
    for n in "$@"; do
        grep -aq '^DRBD_CHECK_END' "$td/$n" || { deaf="$deaf $n"; continue; }
        while IFS= read -r line; do
            case "$line" in
                *" targets=?") ;;
                *" targets=") continue ;;
                *) [ "$tgt" = '*' ] || case "$line" in *" targets="*",$tgt,"*) ;; *) continue ;; esac ;;
            esac
            hits="$hits $n(${line#DRBD_ATTACHED })"
        done < <(grep -a '^DRBD_ATTACHED ' "$td/$n")
    done
    rm -rf "$td"
    [ -n "$deaf" ] && echo "lun_pool: $what: no answer from$deaf to the DRBD check; passed" >&2
    [ -z "$hits" ] && return 0
    echo "lun_pool: $what REFUSED: DRBD is attached to a disk it would take away on:$hits; take DRBD down first (scripts/drbd_rig.sh down), or LUN_POOL_DRBD_GUARD=0 to go ahead as before" >&2
    return 1
}

# D-LUN-POOL-RELEASES-A-MOUNTED-CLUSTERS-LUN: a release must never take a disk away from a node that still has
# MXFS mounted or loaded.  lapq_rdf2 lap 3 (2026-11-11T02:40Z) released lun13 under the still-mounted 4-node ladr24
# cluster: the unmounts ran into the 150 s ssh bound, no node answered LOGOUT_OK, and release_work emptied the
# initiator group anyway; the nodes lost their storage mid-recovery, self-fenced, and their unmounts then hung until
# the session's 120 s recovery timeout, so the next binds failed 'mxfs still loaded'.  So the logout now also
# unloads the module (bounded) and says MODULE_LOADED instead of logging out when it stays, and release_work
# (below) refuses to empty the group while any node holds a mount or the module, or does not answer while its VM
# runs.  LUN_POOL_RELEASE_GUARD=0 is the control: no unload, and the group is emptied whatever the nodes said, as
# before.  Default 1, the guard.
RELEASE_GUARD=${LUN_POOL_RELEASE_GUARD:-1}
case "$RELEASE_GUARD" in 0|1) ;; *) die "LUN_POOL_RELEASE_GUARD is 0 (the guard's control) or 1 (the guard), not '$RELEASE_GUARD'" ;; esac
NODE_MODULE_UNLOAD='
    if grep -q "^mxfs " /proc/modules; then
        timeout 30 rmmod mxfs >/dev/null 2>&1
        if grep -q "^mxfs " /proc/modules; then echo MODULE_LOADED; exit 0; fi
    fi'
[ "$RELEASE_GUARD" = 0 ] && NODE_MODULE_UNLOAD=""
NODE_LOGOUT=$NODE_UNMOUNT$NODE_MODULE_UNLOAD'
    multipath -F >/dev/null 2>&1
    for p in PORTAL MPLIST; do
        iscsiadm -m node -T TGT -p $p:3260 -u >/dev/null 2>&1
        iscsiadm -m node -T TGT -p $p:3260 -o delete >/dev/null 2>&1
    done
    echo LOGOUT_OK'

subst() {  # <snippet> <id>
    local s=${1//TGT/$(tgt_of "$2")}
    s=${s//MPLIST/$MPLIST}
    s=${s//NPATHS/$(echo $MPLIST | wc -w)}
    s=${s//PORTAL/$PORTAL}
    case "$s" in *MPCONF*)
        s=${s//MPCONF/$("$HERE/tools/mpath_settings.sh" multipath | base64 -w0)}
        s=${s//ISCSISET/$("$HERE/tools/mpath_settings.sh" iscsi | tr '\n' ';')} ;;
    esac
    echo "${s//DEVPATH/$(dev_of "$2")}"
}

# ---------------------------------------------------------------------------
# THE PASS ATTACHMENT (alloc --paths pass): the hypervisor's initiator, the disk
# passed into each VM as a SCSI LUN (docs/test_infra_scst_caw.md).  For each node
# K the LUN gets a target of its own, <pool target>-<node>, with LUN 0 only in an
# initiator group naming this host's InitiatorName: a distinct I_T nexus per node,
# so SCSI PR fencing is per node as on an FC fabric.  This host logs in to each
# over loopback, and the by-path disk goes into the node's VM as a shareable
# device='lun' at guest sda -- live, and in the definition too, so a power cycle
# (the crash and fence rows make them) keeps it.  The release takes it out of
# both again, logs this host out and removes the targets; tools/lun_pool.sh up
# releases every pass allocation after a host reboot, whose by-path disks are
# gone from under the definitions.  Before the pool carried it, `pass` ran only
# on a fixed image (`paths image=`, scripts/scst_wire_passthrough.sh), which this
# host no longer has.  Its multipath.conf blacklists vendor SCST_FIO, so this
# host's multipathd leaves the loopback disks alone.
PASS_PORTAL=127.0.0.1
VIRSH="virsh -c qemu:///system"
passtgt_of() { echo "$(tgt_of "$1")-$2"; }            # <id> <node>
pass_hostdev() { echo "/dev/disk/by-path/ip-$PASS_PORTAL:3260-iscsi-$(passtgt_of "$1" "$2")-lun-0"; }
host_initiator() { sudo cat /etc/iscsi/initiatorname.iscsi 2>/dev/null | sed -n 's/^InitiatorName=//p' | head -1; }
pass_lun_xml() {  # <host dev>: the disk as the VM gets it (scripts/scst_wire_passthrough.sh's shape)
    printf "<disk type='block' device='lun'>\n  <driver name='qemu' type='raw' cache='none'/>\n  <source dev='%s'/>\n  <target dev='sda' bus='scsi'/>\n  <shareable/>\n</disk>\n" "$1"
}
# the guest before the disk is plugged in: no mxfs mount, no module, no iSCSI session of its own, and a
# multipathd that will not take the passed disk into a map: a node an mpath allocation used earlier keeps
# that LUN's WWID in /etc/multipath/wwids, and its multipathd made the passed sda a single-path map
# (lapq_ladq1 line 1, test1: 'FS_PREP_FAIL: /dev/sda (sda) is claimed by: dm-1') -- the same reset
# NODE_LOGIN makes for a direct bind
NODE_PASS_PREP=$NODE_UNMOUNT'
    for t in 1 2 3 4 5; do lsmod | grep -q "^mxfs " || break; rmmod mxfs 2>/dev/null && break; sleep 2; done
    lsmod | grep -q "^mxfs " && { echo PASSPREP_FAIL mxfs still loaded; exit 0; }
    mkdir -p /etc/multipath/conf.d
    printf "defaults {\n    find_multipaths strict\n}\n" > /etc/multipath/conf.d/mxfs.conf
    # bounded, and a flush that does not return is a STOP, never a retry: a hung map flush holds
    # the map'"'"'s suspend lock, and a second one only queues behind it
    timeout 30 multipath -F >/dev/null 2>&1; frc=$?
    [ "$frc" = 124 ] && { echo "PASSPREP_FAIL multipath -F did not return in 30 s (map flush hung; not retried)"; exit 0; }
    > /etc/multipath/wwids 2>/dev/null
    > /etc/multipath/bindings 2>/dev/null
    timeout 30 systemctl restart multipathd >/dev/null 2>&1
    timeout 30 iscsiadm -m node -u >/dev/null 2>&1
    timeout 30 iscsiadm -m node -o delete >/dev/null 2>&1
    echo PASSPREP_OK'
# the guest after: the passed disk at sda with the LUN's WWID (WANT) and nothing holding it (no map over it)
NODE_PASS_SEE='
    flushed=0
    for i in $(seq 1 30); do
        w=$(cat /sys/block/sda/device/wwid 2>/dev/null | tr -d " ")
        h=$(ls /sys/block/sda/holders 2>/dev/null | tr "\n" " ")
        if [ -b /dev/sda ] && [ "$w" = "WANT" ]; then
            [ -z "$h" ] && { echo "PASS_OK wwid=$w"; exit 0; }
            # a map over the passed disk: flush ONCE, bounded; a flush that hangs is reported, not retried
            if [ "$flushed" = 0 ]; then
                flushed=1
                timeout 30 multipath -F >/dev/null 2>&1
                [ $? = 124 ] && { echo "PASS_FAIL sda held by [$h]: multipath -F did not return in 30 s (not retried)"; exit 0; }
            fi
        fi
        sleep 1
    done
    echo "PASS_FAIL sda wwid=${w:-none} holders=[${h:-none}] (a device-mapper map still holds the passed disk after one flush)"'
# an adoption's probe of a pass allocation: sda's WWID, and any device holding it (which spoils the match)
NODE_PASS_ADOPT='
    h=$(ls /sys/block/sda/holders 2>/dev/null | tr "\n" " " | sed "s/ $//")
    if [ -b /dev/sda ]; then echo "DEV_OK wwid=$(cat /sys/block/sda/device/wwid 2>/dev/null | tr -d " ")${h:+ holders=$h}"
    else echo DEV_ABSENT; fi'
# the guest before the disk is pulled: nothing mounted on it
NODE_PASS_UNPLUG=$NODE_UNMOUNT'
    echo UNPLUG_OK'

pass_bind() {  # <id> <node>...: per-node targets, this host's logins, the VMs' disks; sets PASS_WWID
    local id=$1 n hini tgt g hd x td w wwid="" bad="" snippet i; shift
    PASS_WWID=""
    hini=$(host_initiator)
    [ -n "$hini" ] || { echo "lun_pool: lun$id: no InitiatorName for this host (/etc/iscsi/initiatorname.iscsi)" >&2; return 1; }
    td=$(mktemp -d)
    for n; do ( ssh_n "$n" "$NODE_PASS_PREP" 120 > "$td/$n" ) & done
    wait
    for n; do grep -aq '^PASSPREP_OK' "$td/$n" || bad="$bad $n($(grep -a -E '^(PASSPREP_FAIL|UNMOUNT_FAIL)' "$td/$n" | tail -1))"; done
    rm -rf "$td"
    [ -z "$bad" ] || { echo "lun_pool: lun$id: pass bind: guests not ready:$bad" >&2; return 1; }
    scst_quiet_begin || return 1
    for n; do
        tgt=$(passtgt_of "$id" "$n"); g=$T/$tgt/ini_groups
        { [ -d "$T/$tgt" ] || echo "add_target $tgt" | sudo tee "$T/mgmt" >/dev/null; } &&
            { [ -d "$g/pass" ] || echo "create pass" | sudo tee "$g/mgmt" >/dev/null; } &&
            { [ -d "$g/pass/luns/0" ] || echo "add $(scstdev_of "$id") 0" | sudo tee "$g/pass/luns/mgmt" >/dev/null; } &&
            { [ -e "$g/pass/initiators/$hini" ] || echo "add $hini" | sudo tee "$g/pass/initiators/mgmt" >/dev/null; } &&
            echo 1 | sudo tee "$T/$tgt/enabled" >/dev/null || { bad="$bad $n(target $tgt)"; break; }
    done
    scst_quiet_end
    [ -z "$bad" ] || { echo "lun_pool: lun$id: pass bind: SCST target setup failed:$bad" >&2; return 1; }
    x=$(mktemp)
    for n; do
        tgt=$(passtgt_of "$id" "$n"); hd=$(pass_hostdev "$id" "$n")
        sudo iscsiadm -m node -o new -T "$tgt" -p "$PASS_PORTAL:3260" >/dev/null 2>&1
        sudo timeout 30 iscsiadm -m node -T "$tgt" -p "$PASS_PORTAL:3260" --login >/dev/null 2>&1
        for i in $(seq 1 10); do [ -e "$hd" ] && break; sleep 1; done
        [ -e "$hd" ] || { bad="$bad $n(no host disk $hd)"; continue; }
        w=$(tr -d ' ' < "/sys/block/$(basename "$(readlink -f "$hd")")/device/wwid" 2>/dev/null)
        [ -z "$wwid" ] && wwid=$w
        [ -n "$w" ] && [ "$w" = "$wwid" ] || { bad="$bad $n(host disk wwid '$w')"; continue; }
        pass_lun_xml "$hd" > "$x"
        timeout 30 $VIRSH attach-device "$n" "$x" --live --config >/dev/null 2>&1 || bad="$bad $n(attach-device)"
    done
    unlink "$x"
    [ -z "$bad" ] || { echo "lun_pool: lun$id: pass bind:$bad" >&2; return 1; }
    snippet=${NODE_PASS_SEE//WANT/$wwid}
    td=$(mktemp -d)
    for n; do ( ssh_n "$n" "$snippet" 60 > "$td/$n" ) & done
    wait
    for n; do grep -aq '^PASS_OK' "$td/$n" || bad="$bad $n($(grep -a '^PASS_FAIL' "$td/$n" | tail -1))"; done
    rm -rf "$td"
    [ -z "$bad" ] || { echo "lun_pool: lun$id: pass bind: guest disk:$bad" >&2; return 1; }
    PASS_WWID=$wwid
}

pass_bound() {  # <id> <node>...: 0 iff every node's own target is enabled and this host holds its disk
    local id=$1 n; shift
    for n; do
        [ "$(cat "$T/$(passtgt_of "$id" "$n")/enabled" 2>/dev/null)" = 1 ] || return 1
        [ -e "$(pass_hostdev "$id" "$n")" ] || return 1
    done
    return 0
}

# the binding an adoption checks: a pass allocation's per-node targets and disks, or the pool target's
# initiator group holding exactly the nodes' initiators
bound_for() {  # <id> <node>...
    local id=$1; shift
    if [ "$(paths_of "$id")" = pass ]; then pass_bound "$id" "$@"; return; fi
    [ "$(ls "$T/$(tgt_of "$id")/ini_groups/alloc/initiators" 2>/dev/null | grep -vc '^mgmt$')" = "$#" ]
}

pass_unbind() {  # <id> <node>...: out of the VMs, this host logged out, the targets gone
    local id=$1 n tgt hd x td st bad="" refuse=""; shift
    # a running guest unmounts first; a disk is never pulled from under a mount
    td=$(mktemp -d)
    for n; do
        st=$(timeout 15 $VIRSH domstate "$n" 2>/dev/null)
        [ "$st" = running ] && ( ssh_n "$n" "$NODE_PASS_UNPLUG" 120 > "$td/$n" ) &
    done
    wait
    for n; do
        st=$(timeout 15 $VIRSH domstate "$n" 2>/dev/null)
        [ "$st" = running ] || continue
        grep -aq '^UNPLUG_OK' "$td/$n" || refuse="$refuse $n"
    done
    rm -rf "$td"
    [ -z "$refuse" ] || { echo "lun_pool: lun$id: pass release REFUSED: no clean unmount on:$refuse (the disk stays in those VMs)" >&2; return 1; }
    x=$(mktemp)
    for n; do
        tgt=$(passtgt_of "$id" "$n"); hd=$(pass_hostdev "$id" "$n")
        pass_lun_xml "$hd" > "$x"
        if timeout 15 $VIRSH dumpxml "$n" 2>/dev/null | grep -q "source dev='$hd'"; then
            timeout 30 $VIRSH detach-device "$n" "$x" --live >/dev/null 2>&1 || bad="$bad $n(live detach)"
        fi
        if timeout 15 $VIRSH dumpxml "$n" --inactive 2>/dev/null | grep -q "source dev='$hd'"; then
            timeout 30 $VIRSH detach-device "$n" "$x" --config >/dev/null 2>&1 || bad="$bad $n(definition detach)"
        fi
        sudo timeout 30 iscsiadm -m node -T "$tgt" -p "$PASS_PORTAL:3260" -u >/dev/null 2>&1
        sudo timeout 15 iscsiadm -m node -T "$tgt" -p "$PASS_PORTAL:3260" -o delete >/dev/null 2>&1
    done
    unlink "$x"
    scst_quiet_begin || return 1
    for n; do
        tgt=$(passtgt_of "$id" "$n")
        [ -d "$T/$tgt" ] || continue
        echo 0 | sudo tee "$T/$tgt/enabled" >/dev/null 2>&1
        [ -d "$T/$tgt/ini_groups/pass" ] && echo "del pass" | sudo tee "$T/$tgt/ini_groups/mgmt" >/dev/null 2>&1
        echo "del_target $tgt" | sudo tee "$T/mgmt" >/dev/null 2>&1 || bad="$bad $n(del_target)"
    done
    scst_quiet_end
    [ -z "$bad" ] || { echo "lun_pool: lun$id: pass release:$bad" >&2; return 1; }
    return 0
}

# A finished allocation is adopted when its target still lists exactly the
# nodes' initiators, which the target alone decides; whether each node is still
# logged in to it is the node's.  A tool that logs the nodes out of every target
# without releasing the allocation (the comparison benchmark's attach did:
# iscsiadm -m node -u, then -o delete) left them bound on the target and without
# the device, and the prep that adopted the LUN failed its mkfs with
# 'FS_PREP_FAIL: /dev/disk/by-path/...-pool-02-lun-0 is not a block device'
# (2026-10-28T15:27:19Z; pool-01 twice on 2026-10-29).  So every node is asked
# first, and one that does not see the device with the LUN's WWID makes the
# allocation released and bound afresh, which logs every node in.
# LUN_POOL_ADOPT_VERIFY=0 adopts on the target's word alone: the control.
adopt_nodes_see() {  # <id> <node>...: 0 iff each node sees the LUN's device with its WWID
    local id=$1 want n td line bad=""
    shift
    [ "${LUN_POOL_ADOPT_VERIFY:-1}" = 0 ] && return 0
    want=$(cat "$POOL/lun$id.wwid" 2>/dev/null)
    td=$(mktemp -d)
    # a pass allocation's disk is the guest's sda, and it is adopted only with nothing holding it: a
    # multipath map a node's own multipathd made over the passed disk refuses every prep (lapq_ladq1b,
    # test1: lun02 adopted with dm-1 over sda), so such an allocation is released and bound afresh
    local probe=$NODE_PROBE_DEV
    [ "$(paths_of "$id")" = pass ] && probe=$NODE_PASS_ADOPT
    for n in "$@"; do ( ssh_n "$n" "$(subst "$probe" "$id")" 20 > "$td/$n" ) & done
    wait
    for n in "$@"; do
        line=$(grep -a -E '^DEV_(OK|ABSENT)' "$td/$n" | tail -1)
        [ "$line" = "DEV_OK wwid=$want" ] || bad="$bad $n(${line:-unreachable})"
    done
    rm -rf "$td"
    [ -z "$bad" ] && return 0
    echo "lun_pool: lun$id: still bound on the target to [$(IFS=,; echo "$*")], but not seen by:$bad; releasing it to bind afresh" >&2
    return 1
}

# A release's node logouts and SCST writes run outside the pool lock.  Emptying
# the initiator group waits in scst_quiet_begin until no SAN fault is in effect
# anywhere on the host (up to SCST_QUIET_WAIT_S, and 90 s for SCSTLOCK), and
# under the pool lock that wait held every other lane's allocation: lock.log
# measured in-lock releases of 148 s and 65 s whose logouts took 0 s and 3 s
# (2026-10-25T18:57:19Z, 2026-10-30T06:25:32Z), and an alloc queued behind
# such a hold gives up at 60 s
# (D-LUN-POOL-LOCK-WAIT-OVER-60S-REFUSES-A-PREP-WHILE-ANOTHER-LANE-HOLDS-IT).
# So release, called holding the pool lock, claims the LUN for this process
# (its owner line names this lun_pool.sh, 'releasing', and keeps the nodes),
# drops the lock for the work, and takes it again to free the LUN.  A claim is
# live while this process runs, so nothing adopts, picks or rebinds the LUN
# meanwhile; one a process left by dying is a finished allocation like any
# other, released again by the next alloc that meets it.  An alloc that wants a
# node a claim holds waits for it as it waited for the lock (RELEASE_WAIT_S),
# and `quiet` waits for every claim to end before it runs its command.
# LUN_POOL_RELEASE_IN_LOCK=1 does the work under the lock, as before: the
# control.
RELEASE_IN_LOCK=${LUN_POOL_RELEASE_IN_LOCK:-0}
RELEASE_WAIT_S=60
releasing_claim() {  # <id> -> 0 iff a live lun_pool.sh is releasing the LUN outside the lock
    owner_live "$1" && [ "$(owner_field "$1" 5)" = lun_pool.sh ] && [ "$(owner_field "$1" 6)" = releasing ]
}
wait_claims() {  # <cap s> [<id>]: under the pool lock, until no release of <id> (any LUN) runs outside it
    local t0=$SECONDS id busy
    while :; do
        busy=""
        for id in ${2:-$(ids)}; do releasing_claim "$id" && busy="$busy lun$id"; done
        [ -z "$busy" ] && return 0
        [ $(( SECONDS - t0 )) -lt "$1" ] || die "a release of$busy still runs outside the pool lock after $1 s"
        pool_unlock
        lap_wait begin "$1" "a release outside the pool lock"; sleep 1; lap_wait end
        pool_lock "$1"
    done
}
release() {  # <id>: log the owner's nodes out, empty the group, drop the owner file.
             # Called holding the pool lock and returns holding it; the work runs without it (above).
    local id=$1 nodes old rc
    nodes=$(owner_field "$id" 3 | tr ',' ' ')
    if [ "$RELEASE_IN_LOCK" = 1 ] || [ -z "$LOCK_T0" ]; then
        release_work "$id" "$nodes" || return 1
        release_files "$id"
        return 0
    fi
    old=$(cat "$(owner_of "$id")")
    echo "$$ $(starttime_of $$) $(owner_field "$id" 3) $(date -u +%FT%TZ) lun_pool.sh releasing lun$id, was: $(cut -d' ' -f5- <<<"$old")" > "$(owner_of "$id")"
    pool_unlock
    release_work "$id" "$nodes"; rc=$?
    # quiet's own bound: a run's preflight may hold the lock meanwhile, and the
    # work is done, so only the files are left to free
    pool_lock 300
    # freed only while the claim is still this process's (a free --force can take it back)
    if [ "$(owner_field "$id" 1)" = "$$" ]; then
        if [ "$rc" = 0 ]; then release_files "$id"; else echo "$old" > "$(owner_of "$id")"; fi
    fi
    return $rc
}
release_work() {  # <id> <nodes>: the logouts and the emptied initiator group
    local id=$1 nodes=$2 n td snippet bad="" held="" st t0=$SECONDS tl=$SECONDS
    # the logout and the emptied group take this LUN's disk from its nodes
    drbd_guard "release of lun$id" "$(tgt_of "$id")" $nodes || return 1
    # Each part's seconds go to stderr and to lock.log, so a long release names
    # the part that took it
    if [ -n "$nodes" ] && [ "$(paths_of "$id")" = pass ]; then
        pass_unbind "$id" $nodes || { release_times "$id" "$nodes" "$t0" "$SECONDS"; return 1; }
    elif [ -n "$nodes" ]; then
        snippet=$(subst "$NODE_LOGOUT" "$id")
        td=$(mktemp -d)
        for n in $nodes; do ( ssh_n "$n" "$snippet" 150 > "$td/$n" ) & done
        wait
        held=""
        for n in $nodes; do
            grep -aq '^LOGOUT_OK' "$td/$n" && continue
            bad="$bad $n"
            # what stops the release (D-LUN-POOL-RELEASES-A-MOUNTED-CLUSTERS-LUN): a mount left, the module left,
            # or a node that did not answer while its VM still runs (a powered-off one holds no disk)
            if grep -aq '^UNMOUNT_FAIL' "$td/$n"; then held="$held $n(mxfs still mounted)"
            elif grep -aq '^MODULE_LOADED' "$td/$n"; then held="$held $n(mxfs still loaded)"
            else
                st=$($VIRSH domstate "$n" 2>/dev/null | head -1)
                [ "$st" = "shut off" ] || held="$held $n(no answer to the unmount and logout; VM ${st:-state unknown})"
            fi
        done
        rm -rf "$td"
        if [ -n "$held" ] && [ "$RELEASE_GUARD" = 1 ]; then
            echo "lun_pool: release of lun$id REFUSED: a node still holds it:$held; its initiator group is left as it was, so no mounted node loses its disk (unmount and unload MXFS there first)" >&2
            release_times "$id" "$nodes" "$t0" "$SECONDS"
            return 1
        fi
        [ -z "$bad" ] || echo "lun_pool: lun$id: no clean logout from:$bad (its group is emptied anyway; the node sees no disk)" >&2
    fi
    tl=$SECONDS
    if [ -d "$T/$(tgt_of "$id")" ]; then
        set_initiators "$id" || { echo "lun_pool: lun$id: could not empty its initiator group" >&2; release_times "$id" "$nodes" "$t0" "$tl"; return 1; }
    fi
    release_times "$id" "$nodes" "$t0" "$tl"
    return 0
}
release_files() {  # <id>: the LUN free, under the pool lock
    : > "$(owner_of "$1")"
    unlink "$POOL/lun$1.paths" 2>/dev/null
    unlink "$POOL/lun$1.tmo" 2>/dev/null
    unlink "$POOL/lun$1.also" 2>/dev/null
    return 0
}
release_times() {  # <id> <nodes> <start s> <logouts end s>: say what a release spent where
    local total=$(( SECONDS - $3 )) logout=$(( $4 - $3 )) where=outside
    [ "$total" -gt 0 ] || return 0
    local line="release of lun$1 took $total s: logout of [$2] $logout s, initiator group $(( total - logout )) s"
    echo "lun_pool: $line" >&2
    [ -n "$LOCK_T0" ] && where=inside
    echo "$(date -u +%FT%TZ) $where the pool lock (pid $$): $line" >> "$LOCKLOG"
    return 0
}

reclaim_stale() {  # under the pool lock: release every allocation whose owner is gone
    local id
    for id in $(ids); do
        [ -s "$(owner_of "$id")" ] || continue
        owner_live "$id" && continue
        echo "lun_pool: lun$id: owner $(owner_field "$id" 1) ($(cut -d' ' -f5- "$(owner_of "$id")")) is gone; reclaiming" >&2
        release "$id"
    done
}

pool_line() {  # <id> -> the POOL_LUN line for a held LUN
    echo "POOL_LUN id=$1 size=$(lun_size "$1") target=$(tgt_of "$1") dev=$(dev_of "$1") wwid=$(cat "$POOL/lun$1.wwid" 2>/dev/null) img=$(img_of "$1") nodes=$(owner_field "$1" 3) owner=$(owner_field "$1" 1) bs=$(bs_of "$1")"
}

cmd_create() {
    local bs=512 args=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --block-size) bs=${2:?}; shift 2 ;;
            -*) die "unknown option $1" ;;
            *) args+=("$1"); shift ;;
        esac
    done
    case "$bs" in 512|4096) ;; *) die "--block-size is 512 or 4096" ;; esac
    local count=${args[0]:?usage: create <count> [<size>] [--block-size 512|4096]} size=${args[1]:-$DEFAULT_SIZE} bytes id next img
    [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -ge 1 ] || die "count must be a positive integer"
    bytes=$(numfmt --from=iec "$size" 2>/dev/null) || die "bad size $size"
    [ "$bytes" -ge $((1 << 30)) ] || die "size $size is under 1G"
    pool_lock
    next=1
    for id in $(ids); do [ "$((10#$id))" -ge "$next" ] && next=$((10#$id + 1)); done
    while [ "$count" -gt 0 ]; do
        id=$(printf %02d "$next")
        [ "$next" -le 99 ] || die "the pool holds at most 99 LUNs"
        img=$(img_of "$id")
        fallocate -l "$bytes" "$img" || die "fallocate $size $img failed"
        [ "$(( $(stat -c %b "$img") * $(stat -c %B "$img") ))" -ge "$bytes" ] \
            || die "$img is not fully allocated after fallocate"
        : > "$(owner_of "$id")"
        echo "$bs" > "$POOL/lun$id.bs"
        register "$id" || die "lun$id: SCST registration failed"
        echo "created lun$id $size $bs-byte blocks $(tgt_of "$id") $img"
        next=$((next + 1)); count=$((count - 1))
    done
    pool_unlock
}

cmd_up() {
    local id rc=0 ini n
    pool_lock
    for id in $(ids); do
        register "$id" || { echo "lun_pool: lun$id: SCST registration failed" >&2; rc=1; continue; }
        if [ -s "$(owner_of "$id")" ] && [ "$(paths_of "$id")" = pass ]; then
            # a pass allocation does not survive a host reboot: this host's loopback sessions and the
            # per-node targets are gone, and the VMs' definitions name by-path disks that no longer
            # exist (a VM so defined does not start).  Take the disks out of the definitions and free it.
            pass_unbind "$id" $(owner_field "$id" 3 | tr ',' ' ') || rc=1
            set_initiators "$id" || rc=1
            release_files "$id"
            echo "up lun$id $(tgt_of "$id") (its pass allocation released: it does not survive a host reboot)"
            continue
        fi
        if owner_live "$id"; then
            # a live allocation survives an SCST rebuild with its nodes bound
            local inis=()
            for n in $(owner_field "$id" 3 | tr ',' ' '); do
                ini=$(initiator_of "$n"); [ -n "$ini" ] && inis+=("$ini")
            done
            set_initiators "$id" "${inis[@]}" || rc=1
        else
            set_initiators "$id" || rc=1
            : > "$(owner_of "$id")"
        fi
        echo "up lun$id $(tgt_of "$id")"
    done
    pool_unlock
    # sda's I/O settings are runtime state like SCST's objects, so they go back in with the pool after a host reboot:
    # without the standing setting (blk-wbt off) a full-LUN row stalls the guests' own root disks past the hung-task
    # limit (tools/rig_sda_io.sh has the measurements)
    "$HERE/tools/rig_sda_io.sh" standing || { echo "lun_pool: tools/rig_sda_io.sh standing failed" >&2; rc=1; }
    return $rc
}

cmd_alloc() {
    local owner=$PPID what="" min=0 paths=1 also=0 bs=512 nodes=() id n held best="" bestsize=0 sz reblk=0 only=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --also) also=1; shift ;;
            --reblock) reblk=1; shift ;;
            --owner) owner=${2:?}; shift 2 ;;
            --what) what=${2:?}; shift 2 ;;
            --size) min=$(numfmt --from=iec "${2:?}") || die "bad size $2"; shift 2 ;;
            --paths) paths=${2:?}; shift 2 ;;
            --block-size) bs=${2:?}; shift 2 ;;
            -*) die "unknown option $1" ;;
            *) nodes+=("$1"); shift ;;
        esac
    done
    [ "${#nodes[@]}" -ge 1 ] || die "alloc needs at least one node"
    case "$bs" in 512|4096) ;; *) die "--block-size is 512 or 4096" ;; esac
    case "$paths" in 1|pass) ;; 2) [ "$(echo $MPLIST | wc -w)" -ge 2 ] || die "--paths 2 needs a portal per path on its own storage network: storage mpath=<ip>,<ip> in $MXFS_LAB (scripts/san_net.sh)" ;;
        *) die "--paths is 1, 2, or pass (the hypervisor's initiator, the disk passed into each VM)" ;; esac
    [ "$also" = 1 ] && [ "$paths" = 2 ] && die "--also binds a single-path LUN only: the multipath map is always mpatha"
    [ "$also" = 1 ] && [ "$paths" = pass ] && die "--also binds a single-path LUN only: the passed disk is always the VM's sda"
    # A multipath bind writes the path settings to every node it logs in, so a
    # binding whose timescale differs from the one asked for now is never kept:
    # adopting it would leave the nodes on the old settings.
    local tmo=""
    if [ "$paths" = 2 ]; then tmo=$("$HERE/tools/mpath_settings.sh" tmo) || die "no path timescale from tools/mpath_settings.sh"; fi
    local st; st=$(starttime_of "$owner")
    [ -n "$st" ] || die "owner pid $owner is not running"
    local want; want=$(IFS=,; echo "${nodes[*]}")
    local claim="$owner $st $want $(date -u +%FT%TZ) ${what:-$(cat "/proc/$owner/comm" 2>/dev/null)}"
    # LUN_POOL_ONLY=<id>: consider that LUN alone (the re-block's own proof puts a
    # small run on one named large LUN; nothing else sets it)
    only=${LUN_POOL_ONLY:-}
    [ -n "$only" ] && only=$(printf %02d "$((10#$only))")
    pick_free() {
        local i s
        best=""; bestsize=0
        for i in $(ids); do
            [ -n "$only" ] && [ "$i" != "$only" ] && continue
            [ -s "$(owner_of "$i")" ] && continue
            [ "$(bs_of "$i")" = "$bs" ] || continue
            s=$(lun_size "$i")
            [ "$s" -ge "$min" ] || continue
            if [ -z "$best" ] || [ "$s" -lt "$bestsize" ]; then best=$i; bestsize=$s; fi
        done
    }
    # --reblock, only after no free LUN and no finished allocation of the asked
    # block size could be had: the smallest free one of the other block size
    pick_other() {
        local i s
        best=""; bestsize=0
        [ "$reblk" = 1 ] && [ "$also" = 0 ] || return 0
        for i in $(ids); do
            [ -n "$only" ] && [ "$i" != "$only" ] && continue
            [ -s "$(owner_of "$i")" ] && continue
            [ "$(bs_of "$i")" != "$bs" ] || continue
            s=$(lun_size "$i")
            [ "$s" -ge "$min" ] || continue
            if [ -z "$best" ] || [ "$s" -lt "$bestsize" ]; then best=$i; bestsize=$s; fi
        done
    }
    # Every decision is taken again from the top after a release, which drops
    # the pool lock for its work (release, above): what the pool held before it
    # may have changed meanwhile.
    local again busy="" busy_t0="" rounds=0
    pool_lock
    while :; do
        rounds=$((rounds + 1))
        [ "$rounds" -le 200 ] || die "the allocation of [$want] took 200 rounds of decisions without settling"
        again=0; busy=""
        for id in $(ids); do
            owner_live "$id" || continue
            if [ "$(owner_field "$id" 1)" = "$owner" ]; then
                # --also: the owner's own LUNs on these nodes stay, and another is added
                [ "$also" = 1 ] && continue
                [ "$(owner_field "$id" 3)" = "$want" ] && [ "$(paths_of "$id")" = "$paths" ] && [ "$(bs_of "$id")" = "$bs" ] \
                    && { [ "$paths" != 2 ] || [ "$(tmo_of "$id")" = "$tmo" ]; } \
                    || die "owner $owner already holds lun$id for [$(owner_field "$id" 3)] on $(paths_of "$id") path(s) of $(bs_of "$id")-byte blocks (path timescale $(tmo_of "$id") s), not [$want] on $paths of $bs${tmo:+ (path timescale $tmo s)}"
                pool_unlock
                pool_line "$id"
                return 0
            fi
            held=",$(owner_field "$id" 3),"
            for n in "${nodes[@]}"; do
                case "$held" in *",$n,"*)
                    # another lun_pool.sh is releasing that node's finished
                    # allocation outside the lock: wait for it as for the lock
                    releasing_claim "$id" && { busy="lun$id ($n): $(cut -d' ' -f5- "$(owner_of "$id")")"; break 2; }
                    die "$n is held by lun$id's allocation: $(cat "$(owner_of "$id")")" ;;
                esac
            done
        done
        if [ -n "$busy" ]; then
            busy_t0=${busy_t0:-$SECONDS}
            [ $(( SECONDS - busy_t0 )) -lt "$RELEASE_WAIT_S" ] || die "a node of [$want] is still being released after ${RELEASE_WAIT_S} s: $busy"
            pool_unlock
            lap_wait begin "$RELEASE_WAIT_S" "a release of the nodes' allocation"; sleep 1; lap_wait end
            pool_lock
            continue
        fi
        # A finished run's LUN stays bound to its nodes: the cluster it formed is
        # still there, and a later run on the same node set re-uses it rather than
        # rebinding (which unmounts and unloads every node).  It is adopted when
        # it is still bound — its target registered with exactly those nodes'
        # initiators in its group — with the path timescale asked for, and
        # released when the node sets only overlap or the timescale differs.
        for id in $(ids); do
            [ -s "$(owner_of "$id")" ] && ! owner_live "$id" || continue
            # A LUN bound with --also is never adopted: a later plain bind of its
            # nodes logs them out of every target, so its owner file can name
            # nodes that no longer see it.
            # a pass allocation is adopted on its per-node targets and this host's disks (bound_for),
            # then on each guest's /dev/sda carrying its WWID (adopt_nodes_see): the cluster a prep formed
            # on it survives into the next run on the same nodes, as a direct one's does -- rebinding it
            # unmounts and unloads every node (lapq_ladp1/2/4 line 3, 2026-11-09: each filtered run after
            # its prep refused 'marker stale: live=''' while pass allocations were never adopted)
            if [ "$also" = 0 ] && [ ! -e "$POOL/lun$id.also" ] && [ "$(owner_field "$id" 3)" = "$want" ] && [ "$(lun_size "$id")" -ge "$min" ] \
               && [ "$(paths_of "$id")" = "$paths" ] && [ "$(bs_of "$id")" = "$bs" ] \
               && { [ "$paths" != 2 ] || [ "$(tmo_of "$id")" = "$tmo" ]; } \
               && bound_for "$id" "${nodes[@]}" \
               && [ -s "$POOL/lun$id.wwid" ]; then
                if adopt_nodes_see "$id" "${nodes[@]}"; then
                    echo "$claim" > "$(owner_of "$id")"
                    pool_unlock
                    pool_line "$id"
                    return 0
                fi
                release "$id" || die "lun$id: its finished allocation, which its nodes no longer see, was not released"
                again=1; break
            fi
            held=",$(owner_field "$id" 3),"
            for n in "${nodes[@]}"; do
                case "$held" in *",$n,"*)
                    echo "lun_pool: lun$id: its finished allocation holds $n; releasing it" >&2
                    release "$id" || die "lun$id: its finished allocation of $n was not released"
                    again=1; break 2 ;;
                esac
            done
        done
        [ "$again" = 1 ] && continue
        pick_free
        if [ -z "$best" ]; then
            # No free LUN: take back finished allocations, oldest first.
            for id in $(for i in $(ids); do [ -s "$(owner_of "$i")" ] && ! owner_live "$i" && echo "$(owner_field "$i" 4) $i"; done | sort | awk '{print $2}'); do
                [ "$(lun_size "$id")" -ge "$min" ] && [ "$(bs_of "$id")" = "$bs" ] || continue
                echo "lun_pool: lun$id: no free LUN; releasing the finished allocation $(cut -d' ' -f3- "$(owner_of "$id")")" >&2
                release "$id" || die "lun$id: the finished allocation was not released"
                again=1; break
            done
            [ "$again" = 1 ] && continue
            pick_other
        fi
        break
    done
    [ -n "$best" ] || die "no LUN of at least $(numfmt --to=iec "$min") and $bs-byte blocks is free (tools/lun_pool.sh status; tools/lun_pool.sh create 1 <size> --block-size $bs adds one)"
    # a fresh bind logs each node out of every target; --also logs nobody out
    if [ "$also" = 0 ]; then
        drbd_guard "a fresh bind of [$want]" '*' "${nodes[@]}" || { pool_unlock; die "the bind of [$want] was refused: a DRBD on its nodes would lose its disk (above)"; }
    fi
    id=$best
    echo "$claim" > "$(owner_of "$id")"
    echo "$paths" > "$POOL/lun$id.paths"
    if [ "$paths" = 2 ]; then echo "$tmo" > "$POOL/lun$id.tmo"; else unlink "$POOL/lun$id.tmo" 2>/dev/null; fi
    if [ "$also" = 1 ]; then : > "$POOL/lun$id.also"; else unlink "$POOL/lun$id.also" 2>/dev/null; fi
    pool_unlock

    # Bind outside the lock: the owner file already claims the LUN and the nodes.
    local inis=() ini td snippet line w wwid="" bad=""
    if [ "$(bs_of "$id")" != "$bs" ]; then
        reblock "$id" "$bs" || { pool_lock; release "$id"; pool_unlock; die "lun$id: could not be re-registered at $bs-byte blocks (above)"; }
    fi
    register "$id" || { pool_lock; release "$id"; pool_unlock; die "lun$id: SCST registration failed"; }
    if [ "$paths" = pass ]; then
        # no node logs in to the pool target itself: its group stays empty
        set_initiators "$id" || { pool_lock; release "$id"; pool_unlock; die "lun$id: could not empty its initiator group"; }
        pass_bind "$id" "${nodes[@]}" || { pool_lock; release "$id"; pool_unlock; die "lun$id: pass bind FAIL (above)"; }
        echo "$PASS_WWID" > "$POOL/lun$id.wwid"
        pool_line "$id"
        return 0
    fi
    for n in "${nodes[@]}"; do
        ini=$(initiator_of "$n")
        [ -n "$ini" ] || { pool_lock; release "$id"; pool_unlock; die "no initiator name from $n"; }
        inis+=("$ini")
    done
    set_initiators "$id" "${inis[@]}" || { pool_lock; release "$id"; pool_unlock; die "lun$id: could not set its initiator group"; }
    if [ "$paths" = 2 ]; then snippet=$(subst "$NODE_LOGIN_MP" "$id")
    elif [ "$also" = 1 ]; then snippet=$(subst "$NODE_LOGIN_ALSO" "$id")
    else snippet=$(subst "$NODE_LOGIN" "$id"); fi
    td=$(mktemp -d)
    for n in "${nodes[@]}"; do ( ssh_n "$n" "$snippet" 180 > "$td/$n" ) & done
    wait
    for n in "${nodes[@]}"; do
        line=$(grep -a -E '^(LOGIN_(OK|FAIL)|UNMOUNT_FAIL)' "$td/$n" | tail -1)
        case "$line" in
            LOGIN_OK*)
                w=$(sed -n 's/.* wwid=\([^ ]*\).*/\1/p' <<<"$line")
                [ -n "$w" ] || { bad="$bad $n(no wwid)"; continue; }
                # the fix's control (LUN_POOL_ISCSI_UNIT=0) accepts a node
                # whose unit is not active, as every bind did before the fix
                if [ "$ISCSI_UNIT_FIX" = 1 ]; then
                    case "$line" in *" iscsi_unit="*":active"*) ;;
                        *) bad="$bad $n(logged in by hand with $(sed -n 's/.* iscsi_unit=\([^ ]*\).*/\1/p' <<<"$line"), so nothing logs it out before the network at shutdown)"; continue ;;
                    esac
                fi
                [ -z "$wwid" ] && wwid=$w
                [ "$w" = "$wwid" ] || bad="$bad $n(wwid=$w!=$wwid)" ;;
            *) bad="$bad $n(${line:-unreachable})" ;;
        esac
    done
    rm -rf "$td"
    if [ -n "$bad" ]; then
        pool_lock; release "$id"; pool_unlock
        die "lun$id: bind FAIL:$bad"
    fi
    echo "$wwid" > "$POOL/lun$id.wwid"
    pool_line "$id"
}

cmd_lookup() {
    local id
    case "${1:-}" in
        --owner)
            [ -n "${2:-}" ] || die "usage: lookup --owner <pid> | --nodes <a,b,..>"
            for id in $(ids); do
                owner_live "$id" && [ "$(owner_field "$id" 1)" = "$2" ] && { pool_line "$id"; return 0; }
            done ;;
        --nodes)
            [ -n "${2:-}" ] || die "usage: lookup --owner <pid> | --nodes <a,b,..>"
            for id in $(ids); do
                [ "$(owner_field "$id" 3)" = "$2" ] && { pool_line "$id"; return 0; }
            done ;;
        *) die "usage: lookup --owner <pid> | --nodes <a,b,..>" ;;
    esac
    return 1
}

# A copy of a LUN's platter, kept outside the pool: the next holder formats
# the LUN, so evidence of a corrupt filesystem has to leave it first.  Sparse,
# so a 20 GiB LUN costs what the filesystem had written.  Copy only while no
# node writes to it (the caller's cluster unmounted, or audited cold).
#
# The copy lands in MXFS_SNAPSHOT_DIR, else the lab file's `paths snapshots=`,
# else <pool dir>/../snapshots, and is refused if it could leave that
# filesystem with less free space than the host preflight demands before every
# run (MXFS_PREFLIGHT_MIN_FREE_GB, 10 G).  On clyde the last of those shares the
# filesystem that carries the pool, the guest images and the journal: on
# 2026-10-17, 22 kept images left it 6 G free and the preflight refused every
# lap after them; and a copy there fills that filesystem's page cache with
# gigabytes of unwritten data, which stalled the target's writes to every LUN
# for most of a minute (two copies of 12-15 G held one release write of each
# node of a two-node cluster 57 s).  So the lab file names a directory on
# another disk.  The bound is the image's allocated size, since the pool's LUNs
# are allocated in full.
cmd_snapshot() {
    local id label dir snap need free floor
    id=$(printf %02d "$((10#${1:?usage: snapshot <id> <label>}))")
    label=${2:?usage: snapshot <id> <label>}
    [ -e "$(img_of "$id")" ] || die "no lun$id in $POOL"
    dir=${MXFS_SNAPSHOT_DIR:-$(lab_get paths snapshots 2>/dev/null)}
    dir=${dir:-$(dirname "$POOL")/snapshots}
    mkdir -p "$dir" || die "cannot create $dir"
    floor=$(( ${MXFS_PREFLIGHT_MIN_FREE_GB:-10} * 1073741824 ))
    need=$(( $(stat -c '%b * %B' "$(img_of "$id")") ))
    free=$(df -PB1 "$dir" | awk 'NR==2{print $4}')
    [ -n "$free" ] && [ "$((free - need))" -ge "$floor" ] \
        || die "snapshot of lun$id refused: $dir has $((${free:-0} / 1073741824))G free, the copy can take $((need / 1073741824))G, and the host preflight needs ${MXFS_PREFLIGHT_MIN_FREE_GB:-10}G left (set MXFS_SNAPSHOT_DIR to a filesystem with room)"
    snap=$dir/lun$id-$label-$(date -u +%Y%m%dT%H%M%SZ).img
    # never a block-sharing copy: the target loses acknowledged writes and fails reads on an image
    # that shares its blocks (tests/scst_shared_image_write_loss.sh)
    cp --reflink=never --sparse=always "$(img_of "$id")" "$snap" || die "copy to $snap failed"
    echo "$snap"
}

cmd_free() {
    local id="" owner="" force=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --owner) owner=${2:?}; shift 2 ;;
            --force) force=1; shift ;;
            *) id=$(printf %02d "$((10#$1))") || die "bad id $1"; shift ;;
        esac
    done
    pool_lock
    if [ -z "$id" ]; then
        [ -n "$owner" ] || die "usage: free <id> | --owner <pid> [--force]"
        local i
        for i in $(ids); do [ "$(owner_field "$i" 1)" = "$owner" ] && id=$i; done
        [ -n "$id" ] || { pool_unlock; echo "lun_pool: owner $owner holds no LUN"; return 0; }
    fi
    [ -e "$(img_of "$id")" ] || die "no lun$id in $POOL"
    # a release of it already running outside the lock ends first, as it did
    # when that release held the lock
    wait_claims "$RELEASE_WAIT_S" "$id"
    [ -s "$(owner_of "$id")" ] || { pool_unlock; echo "lun$id already free"; return 0; }
    if owner_live "$id" && [ "$force" = 0 ] && [ "$(owner_field "$id" 1)" != "${owner:-$PPID}" ]; then
        die "lun$id is held by live owner: $(cat "$(owner_of "$id")") (--force to take it back)"
    fi
    release "$id" || die "lun$id not freed"
    pool_unlock
    echo "freed lun$id"
}

cmd_status() {
    local id tgt state inis sess alloc
    [ -d "$POOL" ] || { echo "no pool at $POOL"; return 0; }
    printf '%-6s %-7s %-9s %-5s %-6s %-30s %-5s %-5s %s\n' LUN SIZE ON-DISK BS STATE NODES INIS SESS OWNER
    for id in $(ids); do
        tgt=$T/$(tgt_of "$id")
        if [ ! -s "$(owner_of "$id")" ]; then state=free
        elif owner_live "$id"; then state=held
        else state=kept; fi
        if [ -d "$tgt" ]; then
            inis=$(ls "$tgt/ini_groups/alloc/initiators" 2>/dev/null | grep -vc '^mgmt$')
            sess=$(sudo ls "$tgt/sessions" 2>/dev/null | grep -vc '^mgmt$')
        else
            inis=-; sess=-; state="$state/unreg"
        fi
        alloc=$(( $(stat -c %b "$(img_of "$id")") * $(stat -c %B "$(img_of "$id")") ))
        # the block size lunNN.bs records, and SCST's own when the device says otherwise (a re-block
        # that did not finish): <recorded>!<registered>
        bsc=$(bs_of "$id")
        dbs=$(cat "/sys/kernel/scst_tgt/devices/$(scstdev_of "$id")/blocksize" 2>/dev/null | head -1)
        [ -n "$dbs" ] && [ "$dbs" != "$bsc" ] && bsc="$bsc!$dbs"
        printf '%-6s %-7s %-9s %-5s %-6s %-30s %-5s %-5s %s\n' "lun$id" "$(numfmt --to=iec "$(lun_size "$id")")" \
            "$(numfmt --to=iec --round=nearest "$alloc")" "$bsc" "$state" "$(owner_field "$id" 3)" "$inis" "$sess" \
            "$(cut -d' ' -f1,4- "$(owner_of "$id")" 2>/dev/null)"
    done
}

cmd_destroy() {
    local id tgt dev
    id=$(printf %02d "$((10#${1:?usage: destroy <id>}))")
    pool_lock
    reclaim_stale
    [ -e "$(img_of "$id")" ] || die "no lun$id in $POOL"
    [ -s "$(owner_of "$id")" ] && die "lun$id is allocated: $(cat "$(owner_of "$id")")"
    tgt=$(tgt_of "$id"); dev=$(scstdev_of "$id")
    scst_quiet_begin || die "lun$id not destroyed"
    if [ -d "$T/$tgt" ]; then
        [ "$(sudo ls "$T/$tgt/sessions" 2>/dev/null | grep -vc '^mgmt$')" = 0 ] \
            || die "lun$id: $tgt still has sessions; free it from its nodes first"
        echo 0 | sudo tee "$T/$tgt/enabled" >/dev/null
        echo "del_target $tgt" | sudo tee "$T/mgmt" >/dev/null || die "del_target $tgt failed"
    fi
    if [ -d "/sys/kernel/scst_tgt/devices/$dev" ]; then
        echo "del_device $dev" | sudo tee "$H/mgmt" >/dev/null || die "del_device $dev failed"
    fi
    scst_quiet_end
    unlink "$(img_of "$id")" || die "could not remove $(img_of "$id")"
    unlink "$(owner_of "$id")" 2>/dev/null
    unlink "$POOL/lun$id.wwid" 2>/dev/null
    unlink "$POOL/lun$id.paths" 2>/dev/null
    unlink "$POOL/lun$id.tmo" 2>/dev/null
    unlink "$POOL/lun$id.bs" 2>/dev/null
    pool_unlock
    echo "destroyed lun$id"
}

# Sourced with LUN_POOL_SOURCE_ONLY=1 the functions are defined and nothing runs: a stub test drives one of them
# with the node and target side replaced (tests/lun_pool_release_guard_stub.sh).
if [ "${LUN_POOL_SOURCE_ONLY:-0}" = 1 ]; then return 0 2>/dev/null || exit 0; fi

case "${1:-}" in
    create)  shift; cmd_create "$@" ;;
    up)      shift; cmd_up ;;
    alloc)   shift; cmd_alloc "$@" ;;
    lookup)  shift; cmd_lookup "$@" ;;
    free)    shift; cmd_free "$@" ;;
    status)  cmd_status ;;
    quiet)   # run a command while no allocation or release is in progress; a release runs its
             # logouts outside the pool lock (release, above), so its claim is waited out too
             shift; pool_lock 300; wait_claims 300; "$@"; rc=$?; pool_unlock; exit $rc ;;
    fault)   # inject a fault (freeze a guest, cut or mute a storage path)
             # while no SCST reconfiguration is in progress; 90 s covers one
             # (a register is bounded at 60 s, the fault check about 3 s)
             shift; exec {SCSTFD}>>"$SCSTLOCK" || die "cannot open $SCSTLOCK"
             flock -s -w 90 "$SCSTFD" || die "an SCST reconfiguration held $SCSTLOCK 90 s; fault not injected: $*"
             "$@"; exit $? ;;
    fault-lock) echo "$SCSTLOCK" ;;  # for an injector that cannot run as a command (a shell function)
    faults)  san_faults ;;  # what would hold a reconfiguration back now
    snapshot) shift; cmd_snapshot "$@" ;;
    destroy) shift; cmd_destroy "$@" ;;
    *) echo "usage: $0 create <count> [<size>] [--block-size 512|4096] | up | alloc [--owner <pid>] [--what <text>] [--size <min>] [--paths 1|2|pass] [--block-size 512|4096] <node>... | lookup --owner <pid> | lookup --nodes <a,b,..> | free <id>|--owner <pid> [--force] | status | snapshot <id> <label> | destroy <id>" >&2; exit 2 ;;
esac
