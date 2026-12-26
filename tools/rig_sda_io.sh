#!/bin/bash
# tools/rig_sda_io.sh status | check | standing | apply <profile> | revert
#
# THE RIG'S STANDING SETTING IS `no-wbt` (STANDING below): `standing` puts it in effect, `check` says whether it is.
# tools/lun_pool.sh up -- the step lab/README.md already requires after every host reboot -- runs `standing`, so a
# reboot cannot silently drop it.  Chosen 2026-11-09 on lapq_grm4 and lapq_grm7 (16 guests writing sustained_io's I/O
# shape straight to the raw pool LUN, no MeshXFS loaded; evidence /mxfs/evidence/guest_root_io/20261109T0*):
#   kernel defaults  guest root hung tasks in all 5 laps (11-62 per lap), guest root fsync up to 61-123 s, QEMU image
#                    flush up to 48-77 s, 679-718 of QEMU's D-state samples in wbt_wait; host /mxfs fsync p50 0.99 s
#                    max 2.7 s, host D-state threads max 156
#   no-wbt           0 hung tasks in all 4 laps, guest root fsync max 17.7-25.3 s (once 32.9 s), QEMU flush max 13-23
#                    s; host /mxfs fsync p50 0.38 s max 0.9-1.3 s, host D-state threads max 144-149; LUN 4 KiB O_DSYNC
#                    probe p99 6.3-8.2 s against the defaults' 6.7-8.5 s (unchanged)
#   guests-rt        falsified (still 27 hung, 732 of 868 samples in wbt_wait); deep-queue on top of no-wbt: no better
#                    for the guests (root max 22 s) and a higher host D-state peak (158-208), so not kept
#
# What the standing setting leaves: at 16 guests saturating sda a guest root fsync can still wait ~20-30 s, behind
# sda's 64 scheduler tags that SCST's ~512 outstanding LUN commands fill (GRIO_QSTACK tag-dominant).
#
# How clyde's /mxfs disk (sda, the Samsung 870 SATA SSD) shares itself between the lab guests' own root disks and the
# pool LUNs.  Both live on sda by the owner's choice (the guests' images under /mxfs/vms/qemu, the LUN files under
# /mxfs/disks/pool; never move them): a guest's root-disk I/O is QEMU's (the guests run in machine.slice), the LUNs'
# is SCST's vdisk_fileio kernel threads (the root cgroup, O_DIRECT), and both meet in sda's one queue.  Under a
# full-LUN row (sustained_io: every node writing 1 MiB O_DIRECT at queue depth 32) a guest's root journal write waits
# behind the LUN traffic, and with enough of it a guest's jbd2 thread blocks past the 30 s hung-task limit
# (D-SUSTAINED-IO-FAILS-ON-GUEST-ROOT-DISK-STALLS-FROM-THE-SHARED-RIG-SSD,
# D-8NETMESH-SUSTAINED-IO-GUEST-ROOT-JBD2-BLOCKED-30S-WITH-THE-HOST-NVME-IDLE).  Measured with no MeshXFS loaded
# (lapq_grm2 lap 1, 16 guests writing the raw LUN): QEMU's writes to the images complete at once into the host's page
# cache, but its flushes (fdatasync of the image) took up to 77 s with sda at 100% and ~70 ms await.
#
# Where the guests' flush can wait, one profile each (each idempotent):
#   guests-rt   machine.slice's io.prio.class = promote-to-rt: every guest bio (QEMU's and its write-back, both charged
#               to the guest's scope; blk-ioprio reads the class from the bio's cgroup) enters mq-deadline's
#               real-time class, dispatched ahead of SCST's best-effort LUN requests.  mq-deadline's
#               prio_aging_expire (10 s) still bounds how long a best-effort request waits behind real-time ones.
#               blk-ioprio does NOT inherit: a bio takes the policy of its own cgroup only (block/blk-ioprio.c
#               blkcg_set_ioprio), and QEMU runs in machine.slice/machine-qemu-*.scope/libvirt/{emulator,vcpuN}, so
#               the policy is written to machine.slice and every cgroup below it.  A VM started afterwards gets a
#               fresh scope with no-change: re-apply after starting VMs.  (lapq_grm4 lap 2, machine.slice alone:
#               no request ever reached mq-deadline's rt class, samples_with_rt=0/60.)
#   no-wbt      sda's wbt_lat_usec = 0: blk-wbt off.  wbt throttles buffered and fsync write-back (QEMU's flush of an
#               image) but never O_DIRECT (SCST's LUN I/O), and shrinks the write-back depth when the disk's latency
#               passes its 2 ms target -- which a full LUN queue holds it past the whole time.  wbt acts before the
#               scheduler, so guests-rt cannot help a request wbt is holding back.
#   deep-queue  sda's nr_requests = 1024 (RIG_SDA_DEEP_RQ; the kernel allows up to 2048 with a scheduler,
#               MAX_SCHED_RQ): mq-deadline's scheduler tags.  Every request needs one before it is queued; the default
#               (2 x the device queue depth = 64) is far fewer than SCST holds outstanding on sda: its pool devices
#               run vdisk_fileio async=1 (asynchronous O_DIRECT, not bounded by the 8 threads), so the bound is each
#               initiator's command window -- iSCSI QueuedCommands 32 (and max_tgt_dev_commands 64) -- times the
#               initiators: ~512 at 16 nodes under sustained_io's iodepth 32.  With wbt off QEMU's flush bios wait in
#               blk_mq_get_tag behind the LUNs' (lapq_grm4 lap 6: 467 of 588 D-state QEMU samples there; lap 4, wbt
#               on: 718 of 855 in wbt_wait).  Total LUN commands outstanding are set by the initiators either way;
#               a deeper queue moves where they wait, it does not add any.  Meant to be applied with no-wbt.
# Profiles compose (apply one, then another); `revert` restores every setting any profile touches to the kernel's
# own value (io.prio.class no-change, wbt_lat_usec -1 = the kernel's default for the disk, nr_requests 2 x min(device
# queue depth, 128)).
#
# The setting is the kernel's runtime state: it does not survive a reboot of clyde.  tools/lun_pool.sh up re-applies the
# standing setting after one (lab/README.md).
#   check     exit 0 when the standing setting is in effect (and nothing else is), 1 otherwise, printing RIG_SDA_IO_CHECK
#   standing  revert, then apply the standing profile(s); recorded in the history like apply/revert
# Every write goes through sudo; nothing here touches a file, an image, a LUN or a VM.
#
#   status  prints sda's scheduler, nr_requests, device queue depth, mq-deadline's prio_aging_expire,
#           wbt_lat_usec and machine.slice's io.prio.class, one line: RIG_SDA_IO ...
# Every apply and revert appends '<UTC time> <action> <the status line after it>' to $RIG_SDA_HISTORY (default
# /mxfs/evidence/rig_sda_io.history).  The setting is host-wide and every pool lane shares sda, so a lane's grader
# reads this file to tell which laps ran under which setting and whether a control/fix pair straddled a change.
# Exit: 0 done (or already in that state), 1 a write failed or read back wrong, 2 usage.
set -u
DISK=${RIG_SDA_DISK:-sda}
SLICE=/sys/fs/cgroup/machine.slice
Q=/sys/block/$DISK/queue
HISTORY=${RIG_SDA_HISTORY:-/mxfs/evidence/rig_sda_io.history}
DEEP_RQ=${RIG_SDA_DEEP_RQ:-1024}
STANDING="no-wbt"
rd() { cat "$1" 2>/dev/null || echo -; }
status() {
    echo "RIG_SDA_IO disk=$DISK scheduler=[$(rd $Q/scheduler)] nr_requests=$(rd $Q/nr_requests)" \
         "queue_depth=$(rd /sys/block/$DISK/device/queue_depth) prio_aging_expire_ms=$(rd $Q/iosched/prio_aging_expire)" \
         "wbt_lat_usec=$(rd $Q/wbt_lat_usec) machine_slice_io_prio_class=$(rd $SLICE/io.prio.class)"
}
record() {  # <action>: print the status and append it to the history with the time and the action
    local s
    s=$(status)
    echo "$s"
    printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$1" "$s" >> "$HISTORY" 2>/dev/null ||
        echo "RIG_SDA_IO_WARN could not append to $HISTORY"
}
wr() {  # <file> <value>
    echo "$2" | sudo tee "$1" > /dev/null || { echo "RIG_SDA_IO_FAIL could not write $2 to $1"; return 1; }
}
setv() {  # <file> <value>: write, then read the same value back
    wr "$1" "$2" || return 1
    [ "$(rd "$1")" = "$2" ] || { echo "RIG_SDA_IO_FAIL $1 reads $(rd "$1") after writing $2"; return 1; }
}
set_tree() {  # <policy>: machine.slice and every cgroup below it (blk-ioprio does not inherit; see guests-rt)
    local f n=0
    while IFS= read -r f; do
        setv "$f" "$1" || return 1
        n=$((n + 1))
    done < <(find "$SLICE" -name io.prio.class 2>/dev/null)
    echo "RIG_SDA_IO_TREE io.prio.class=$1 cgroups=$n"
}
default_rq() {  # the kernel's own nr_requests under a scheduler: 2 x min(device queue depth, 128) (block/blk-mq.h)
    local qd
    qd=$(rd /sys/block/$DISK/device/queue_depth)
    case $qd in ''|-|*[!0-9]*) echo - ;; *) [ "$qd" -gt 128 ] && qd=128; echo $((2 * qd)) ;; esac
}
apply_one() {  # <profile>
    case $1 in
        guests-rt)
            [ -e "$SLICE/io.prio.class" ] || { echo "RIG_SDA_IO_FAIL no $SLICE/io.prio.class (cgroup v2 io controller)"; return 1; }
            set_tree promote-to-rt ;;
        no-wbt)
            [ -e "$Q/wbt_lat_usec" ] || { echo "RIG_SDA_IO_FAIL no $Q/wbt_lat_usec (blk-wbt not built)"; return 1; }
            setv "$Q/wbt_lat_usec" 0 ;;
        deep-queue)
            setv "$Q/nr_requests" "$DEEP_RQ" ;;
        *) echo "usage: $0 apply guests-rt|no-wbt|deep-queue"; return 2 ;;
    esac
}
revert_all() {
    local rq
    if [ -e "$SLICE/io.prio.class" ]; then set_tree no-change || return 1; fi
    if [ -e "$Q/wbt_lat_usec" ]; then
        # -1 asks the kernel for the disk's default target; it reads back as that value, never as -1 or 0
        wr "$Q/wbt_lat_usec" -1 || return 1
        case $(rd "$Q/wbt_lat_usec") in 0|-|-1) echo "RIG_SDA_IO_FAIL $Q/wbt_lat_usec reads $(rd "$Q/wbt_lat_usec") after -1"; return 1 ;; esac
    fi
    rq=$(default_rq)
    if [ "$rq" != - ]; then setv "$Q/nr_requests" "$rq" || return 1; fi
}
check() {  # the standing setting and nothing else: wbt off, nr_requests the kernel's own, no io.prio.class anywhere
    local bad="" f
    [ "$(rd "$Q/wbt_lat_usec")" = 0 ] || bad="$bad wbt_lat_usec=$(rd "$Q/wbt_lat_usec")(want 0)"
    [ "$(rd "$Q/nr_requests")" = "$(default_rq)" ] || bad="$bad nr_requests=$(rd "$Q/nr_requests")(want $(default_rq))"
    while IFS= read -r f; do
        [ "$(rd "$f")" = no-change ] || { bad="$bad io.prio.class=$(rd "$f")@${f#$SLICE}"; break; }
    done < <(find "$SLICE" -name io.prio.class 2>/dev/null)
    if [ -z "$bad" ]; then echo "RIG_SDA_IO_CHECK ok standing=[$STANDING]"; return 0; fi
    echo "RIG_SDA_IO_CHECK not-standing standing=[$STANDING]$bad"
    return 1
}
case ${1:-} in
    status) status ;;
    check) check; exit $? ;;
    standing)
        revert_all || exit 1
        for p in $STANDING; do apply_one "$p" || exit 1; done
        record "standing:$STANDING"
        check || exit 1 ;;
    apply)
        apply_one "${2:-}"; rc=$?
        [ "$rc" = 0 ] || exit "$rc"
        record "apply:$2" ;;
    revert)
        revert_all || exit 1
        record revert ;;
    *) echo "usage: $0 status | check | standing | apply guests-rt|no-wbt|deep-queue | revert"; exit 2 ;;
esac
