#!/bin/bash
# drbd_rig.sh — 2/net/mesh/drbd on the rig: two test VMs, each with a pool LUN
# of its own as its local disk, DRBD dual-primary replicating the two, and
# MXFS on /dev/drbd0 mounted on both.  The design question this rig answers is
# in docs/attachment-methods.md ("DRBD dual-primary"): a shared filesystem with
# no shared storage array.
#
# Everything is real: two independent LUNs, DRBD 8.4 (the in-kernel module of
# the rig's Ubuntu 24.04 guests) on protocol C with allow-two-primaries and
# fencing resource-and-stonith, a fence authority on this host
# (tools/rig_fence_virsh.sh) with a libvirt hook holding a fenced node off, and
# MXFS admitted by its DRBD witness, fencing a dead peer by proof kind 25.
#
# Usage:
#   scripts/drbd_rig.sh all                 steps 1-7 in order; a refusal at 5 or 6 still
#                                              measures 7's raw DRBD legs, then exits 1
#   scripts/drbd_rig.sh up                  1-4 (+ the backing-LUN fio baseline): VMs, LUNs, DRBD
#   scripts/drbd_rig.sh mxfs                5: load mxfs, mkfs /dev/drbd0 on node 1, mount on both
#   scripts/drbd_rig.sh suite [test ...]    6: ./run.sh 2/net/mesh/drbd --group <g> [test ...]
#   scripts/drbd_rig.sh fio                 7: fio_perf on the mount (when mounted), then raw
#                                              /dev/drbd0 legs (DESTROYS the filesystem)
#   scripts/drbd_rig.sh fence-test          cut the replication link: node 1 must power node 2 off
#                                              and resume, then node 2 boots, resyncs and rejoins
#   scripts/drbd_rig.sh split-test          cut the link on both sides with no tiebreak delay: the
#                                              fence authority must leave exactly one node running
#   scripts/drbd_rig.sh death-test          destroy node 2 with MXFS mounted: node 1 must fence it,
#                                              certify, replay its slice and keep every fsynced file;
#                                              node 2 then rejoins and reads the same; cold chk clean
#                                              (DEATH_FORCE_REFUSE=1: node 1 refuses the replay instead,
#                                              and every refused transaction must report its images)
#   scripts/drbd_rig.sh self-death-test     the physical PVE pair's setup: no node fence (agent=self).
#                                              The node with the higher DRBD address dies under VM-like
#                                              loads on the survivor, which must exclude it, certify,
#                                              replay and keep every load free of I/O errors; the guard
#                                              then releases the dead node, which rejoins; cold chk clean
#   scripts/drbd_rig.sh offline-test [node] an admin's maintenance under the built-in authority: one node
#                                              (default participant 0) unmounts, demotes and downs DRBD on its
#                                              own side, reloads mxfs and comes back while its peer stays
#                                              Primary and mounted under VM-like loads; nothing may be fenced
#   scripts/drbd_rig.sh multi-death-test    the self death on a pair with DRBD_RIG_RESOURCES resources (default 3),
#                                              each on its own pool LUNs and mounted: every resource must
#                                              exclude the dead node under its own episode, recover, keep
#                                              every fsynced file, and release and rejoin it; cold chk clean
#                                              (MULTI_CUT=1: instead of a death, only the last resource's
#                                              link is cut; the exclusion must take every shared link down.
#                                              MULTI_CUT=mounting: that link is cut while the victim is still
#                                              mounting that resource; the victim must restart itself)
#   scripts/drbd_rig.sh outage-test         both nodes die at once; a bootstrap with its swaps refused writes
#                                              nothing, then the pair recovers with every fsynced file
#   scripts/drbd_rig.sh self-outage-test    both nodes die at once under the built-in authority (agent=self) and
#                                              come back through the boot program alone: the pair must recover
#                                              by itself (SELF_OUTAGE_HOLD_TICKET=1: one dies holding its swap lock;
#                                              SELF_OUTAGE_RESUME=1: the first mount fails after K's replay and resumes;
#                                              SELF_OUTAGE_PEER_PRIMARY=1: the first mount is refused, stepped down, retried)
#   scripts/drbd_rig.sh self-restart-test   the survivor of a built-in exclusion restarts while its peer is
#                                              still down and must mount alone through the boot program, then
#                                              the peer rejoins (SELF_RESTART=released: the guard released the
#                                              peer first and it died again before it connected;
#                                              SELF_RESTART=answering: the peer is up with DRBD down throughout)
#   scripts/drbd_rig.sh takeover-test [self|foreign]
#                                           a pair outage whose bootstrap owner fails after adopting
#                                           K: the term is taken over and finished (TAKEOVER_NOCAW_ARM=1
#                                           first refuses the contender's takeover-journal swaps)
#   scripts/drbd_rig.sh quorum-test <death|split|linkonly>
#                                           the built-in authority deciding by corosync's vote
#                                           (authority=quorum, a QDevice on QUORUM_QNETD): participant 0
#                                           dies and participant 1 takes over; a split the vote gives to
#                                           participant 1; a DRBD-only link loss the tie-break decides
#   scripts/drbd_rig.sh promoter-test <pacemaker|become|manual>
#                                           a pair outage with participant 1 promoted by something other
#                                           than MeshXFS: participant 0's boot program must name it (at
#                                           its start, or after its first refused mount) instead of
#                                           retrying without end; with the promoter removed both mount
#                                           (PROMOTER_CONTROL=<program>: that program instead, which
#                                           must never mount nor name the promoter)
#   scripts/drbd_rig.sh remount-test        clean unmount/remount cycles, a crash-cut retirement and a
#                                              whole-cluster restart, all on one filesystem
#   scripts/drbd_rig.sh resolve-test        passthrough never resolves /dev/drbd0 (or dm on it) to its
#                                              backing disk; a loop-device mount refuses and writes nothing
#   scripts/drbd_rig.sh promotion-race-test the link fails on participant 0's side while it is unmounted and
#                                              Secondary: participant 1 must lose the tie-break, never carry on
#                                              because its peer looks idle, and a drbdadm primary on participant 0
#                                              must be refused; both then mount again with every fsynced file
#   scripts/drbd_rig.sh loser-restart-test  participant 1 Primary with MeshXFS unloaded and a raw reader on the
#                                              device loses a link-only split: it must restart itself
#                                              (LOSER_RESTART=primary, its fence conf's loser_restart=) or, the
#                                              control (LOSER_RESTART=mxfs), stay up frozen with the reader in D
#                                              state; either way it is released and the pair resyncs
#   scripts/drbd_rig.sh misconfig-test      each wrong setting of a user's DRBD resource is refused at
#                                              mount with a reason that names the setting
#   scripts/drbd_rig.sh fourkn-test         DRBD over backing disks of 4096-byte blocks, and a 512-byte
#                                              control, each on a throwaway loop-backed resource: the
#                                              emulated swap works in the device's blocks, both nodes'
#                                              data and inodes survive a remount, cold chk clean
#                                              (FOURKN_HOLD_N, FOURKN_HOLD_MS: the merged-write hold)
#   scripts/drbd_rig.sh thin-resync-test    DRBD alone (mxfs.ko never loaded, no MeshXFS program in the
#                                              resource): a full resync over loop-backed sparse images with
#                                              rs-discard-granularity set (arm gran) and at DRBD's default 0
#                                              (arm zero), counting the SyncTarget's 'ASSERTION
#                                              __dec_unacked(device) >= 0 FAILED in e_end_resync_block'
#                                              (THINRS_ARMS, default "zero gran zero gran")
#   scripts/drbd_rig.sh reconfig            re-apply the resource file and fencing to the running pair
#   scripts/drbd_rig.sh hook-setup          install the libvirt hook that refuses an inhibited start
#   scripts/drbd_rig.sh fence-setup         authorise the rig fence key on this host (up does it)
#   scripts/drbd_rig.sh status              DRBD state, mounts and LUNs of both nodes
#   scripts/drbd_rig.sh down                unmount, take DRBD down, return both LUNs
#
# Env:
#   MXFS_GROUP        the rig group whose two nodes are used (default g2)
#   MXFS_NODES        two rig nodes by name instead of a group ("test17 test18"),
#                     so pairs beyond the two-node groups can run side by side; a
#                     bare number is run.sh's node count and selects nothing
#   DRBD_RIG_NODES_COUNT=0   take a bare number in MXFS_NODES as a node name, as
#                     before that rule (the control of its fix)
#   MXFS_NODE_REPO    the tree the nodes load mxfs.ko and run the tools from, as
#                     they see it over NFS (default /src/<this tree's directory
#                     name>, as run.sh takes it); it must hold the same build as
#                     this script's tree
#   DRBD_RIG_NO_BASELINE=1   skip the backing-LUN fio legs in `up`
#   DRBD_RIG_SKIP_SYNC=1     skip `up`'s 20 GiB initial sync (new current UUID,
#                     bitmap cleared): only for a lap that never reads the
#                     DRBD device's data, since the replicas then differ
#                     wherever nothing was written through DRBD
#   DRBD_RIG_NO_MXFS=1       `up` leaves mxfs.ko unloaded: DRBD alone on the pair,
#                     for a lap that must show a DRBD behaviour needs no MXFS
#                     code (nothing after `up` that mounts MXFS can follow it)
#   DRBD_RIG_RESOURCES  multi-death-test: how many resources (2..9, default 3;
#                       two pool LUNs each)
#   DRBD_RIG_MULTI_SIZE multi-death-test: how much of each LUN a resource
#                       replicates (default 4G)
#
# Evidence: /mxfs/evidence/drbd_rig/<UTC stamp>-<subcommand>/ (one log per step,
# fio.json with every leg).  Suite and fio_perf results go to a board of their
# own, /mxfs/evidence/drbd_rig/criteria.json: a configuration verified by its own
# rig is never a column of data/criteria.json.
#
# LUNs.  A pool allocation binds one LUN to a node set, and one owner holds one
# allocation; DRBD wants one LUN per node.  So each node's LUN is owned by a
# holder process of its own (`tail --pid` on this script), which lives exactly
# as long as this invocation.  When it exits the allocations are kept, still
# bound, and the next invocation on the same node adopts them without a
# rebind (tools/lun_pool.sh).  A fresh bind logs the node out of every target,
# which pulls the disk out from under a running DRBD — so DRBD is always taken
# down on both nodes before any allocation.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
. "$REPO/tools/mxfs_lab.sh"
. "$REPO/tests/lib/runlock.sh"
. "$REPO/tests/lib/fuser_guard.sh"
SSH="$REPO/tools/mxfs_sshpass.sh"
POOL="$REPO/tools/lun_pool.sh"
CONFIG=2/net/mesh/drbd
SLUG=2-net-mesh-drbd
GROUP=${MXFS_GROUP:-g2}
RES=mxfs
DRBD_DEV=/dev/drbd0
DRBD_PORT=7789
MNT=/mnt/shared
LOG_SLICES=4    # 2N, as run.sh gives a 2-node cluster on a 20 GiB LUN

# Budgets, each from what the step should take on this rig.  The raw iSCSI
# ceiling of one pool LUN is ~180-270 MiB/s seqW (.raw_fio_ceiling.net-mesh-direct.json),
# so a 20 GiB initial sync should take ~80-115 s; twice that is the budget.
SYNC_BUDGET=240
CONNECT_BUDGET=30
APT_BUDGET=120      # one ~1 MB package and its dependencies from the Ubuntu mirror
FIO_LEG_S=20        # ramp 5 + runtime 15, time_based
FIO_LEG_BUDGET=60   # the leg, fio's setup and the ssh round trip, twice over

# the nodes see this tree over NFS at /src/<its directory's name>, as run.sh takes it, so a
# sibling checkout's rig runs that checkout's module and scripts
NODE_REPO=${MXFS_NODE_REPO:-/src/$(basename "$REPO")}
# The module this rig deploys: MXFS_KO (a lap queue's pinned build, on a path the nodes
# read alike, /mxfs/evidence/modules/...), else this checkout's own build.  KO is the
# host's path to it, NODE_KO the nodes' (run.sh's rule: another worker's build replaces
# the tree's mxfs.ko under a running queue, so a queue pins its own copy).
KO=${MXFS_KO:-$REPO/mxfs.ko}
NODE_KO=${MXFS_KO:-$NODE_REPO/mxfs.ko}
# The module refuses a pair whose lost link only the fixed tie-break decides
# (agent=self with no authority=quorum: participant 1 never outlives
# participant 0), drbd_third_vote=1.  The tests of that tie-break itself load
# the module with the refusal off: install_self_authority sets this, the node
# fence (install_fencing) and the vote (install_quorum_authority) clear it.
TIEBREAK_MODARGS=""
# MXFS_NODES is also the node count run.sh gives every row, and a lane queue exports it for the
# laps that read it (tests/path_abort_kmsg_lap.sh).  Taken as names, a count of 2 named a one-node
# group nodes-2, and every DRBD lap of such a lane aborted unexposed
# (D-MXFS-NODES-COUNT-TO-RUN-SH-NAMES-TO-DRBD-RIG-LANE-ABORTS-EVERY-DRBD-LAP).  A bare number is a
# count, not a pair, so the group is used.  DRBD_RIG_NODES_COUNT=0 takes it as names, as before:
# the control.
PAIR=${MXFS_NODES:-}
if [ "${DRBD_RIG_NODES_COUNT:-1}" != 0 ] && [[ "$PAIR" =~ ^[0-9]+$ ]]; then
    PAIR=""
fi
if [ -n "$PAIR" ]; then
    read -r -a NODES <<<"$PAIR"
    GROUP="nodes-${NODES[0]:-none}"
    # run.sh knows nodes only by group
    case "${1:-}" in
    suite|fio|all) echo "drbd_rig: $1 runs run.sh, which takes a group; MXFS_NODES pairs cannot run it"; exit 2 ;;
    esac
else
    read -r -a NODES <<<"$("$REPO/tools/mxfs_lab.sh" group "$GROUP")"
fi
[ "${#NODES[@]}" = 2 ] || { echo "drbd_rig: group $GROUP has ${#NODES[@]} nodes; DRBD dual-primary is exactly two"; exit 2; }
N1=${NODES[0]}; N2=${NODES[1]}

CMD=${1:-}; [ "$#" -gt 0 ] && shift
EVID="/mxfs/evidence/drbd_rig/$(date -u +%Y%m%dT%H%M%SZ)-${CMD:-none}"

say() { echo "[$(date +%H:%M:%S)] $*"; }
die() {
    say "FAIL: $*"
    # a multi-death-test that fails while its stall watch runs still reports it
    if [ "${MULTI_WATCHING:-0}" = 1 ]; then MULTI_WATCHING=0; multi_watch_report; fi
    exit 1
}
# ssh_n <node> <command> [timeout]: the command's output, with sshpass noise dropped.
# DRBD_ARM_MODARGS (a lap arm's module switches, e.g. "dl_hb_beat_thread=1"): exported
# to every node command as MXFS_ARM_MODARGS, which tests/setup/prep_node.sh adds to
# every module load; the call sites below set MXFS_EXTRA_MODARGS themselves, so an
# arm's switches could not reach a DRBD node through it.
ssh_n() { timeout "${3:-60}" "$SSH" "$(lab_addr "$1")" "${DRBD_ARM_MODARGS:+export MXFS_ARM_MODARGS='$DRBD_ARM_MODARGS'; }$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }
# both <command> [timeout]: run on both nodes at once; output to $EVID/<step>.<node>, rc in .rc
# Every wait names its pids: a bare `wait` also waits for the LUN holders,
# which live until this script exits, so it never returns.
both() {
    local step=$1 cmd=$2 t=${3:-60} n pids=()
    for n in "${NODES[@]}"; do
        ( ssh_n "$n" "$cmd" "$t" > "$EVID/$step.$n"; echo "${PIPESTATUS[0]}" > "$EVID/$step.$n.rc" ) &
        pids+=($!)
    done
    wait "${pids[@]}"
}
evid() { mkdir -p "$EVID" || die "cannot create $EVID"; }

# The rig shared, both nodes and this configuration exclusive: the same files
# and modes run.sh takes (tests/lib/runlock.sh), but with the descriptors kept,
# so they can be closed before run.sh is started (it takes them itself) and
# are never inherited by a LUN holder that outlives the step.
LOCK_FDS=()
lock_one() {  # <file> <shared|exclusive> <what>
    local fd flag=-x
    [ "$2" = shared ] && flag=-s
    exec {fd}>>"$1" || return 1
    flock -n $flag "$fd" || { exec {fd}>&-; return 1; }
    [ "$2" = exclusive ] && : > "$1"
    echo "$$ $(date -u +%FT%TZ) $3" >> "$1"
    LOCK_FDS+=("$fd")
}
take_locks() {
    local what="drbd_rig.sh $CMD $CONFIG --group $GROUP" n
    need_no_snapshots
    lock_one "$RUNLOCK" shared "$what" || die "a whole-rig run holds $RUNLOCK: $(runlock_holder "$RUNLOCK")"
    # A lap queue that took this pair from the VM pool ('#@pool 2 from=<pair>') holds each node's
    # lock for its whole life and hands the pair over in MXFS_POOL_NODES / MXFS_POOL_HOLDER, as
    # run.sh takes them: taking the lock again here would refuse on the queue's own hold.  Each
    # lock must be held, and by that holder; a pair not wholly in the queue's set is locked here.
    local pool_set pair_set h
    pool_set=$(tr ',' '\n' <<<"${MXFS_POOL_NODES:-}" | sed '/^$/d' | sort | tr '\n' ' ')
    pair_set=$(printf '%s\n' "${NODES[@]}" | sort | tr '\n' ' ')
    if [ -n "${MXFS_POOL_NODES:-}" ] && [ "$pool_set" = "$pair_set" ]; then
        case ${MXFS_POOL_HOLDER:-} in ''|*[!0-9]*) die "MXFS_POOL_NODES=[$MXFS_POOL_NODES] names no holder (MXFS_POOL_HOLDER)" ;; esac
        [ -d "/proc/$MXFS_POOL_HOLDER" ] || die "the pool holder pid $MXFS_POOL_HOLDER of [$MXFS_POOL_NODES] has exited, and its locks with it"
        for n in "${NODES[@]}"; do
            h=$(head -1 "/tmp/mxfs_node.$n.lock" 2>/dev/null | cut -d' ' -f1)
            if [ "$h" != "$MXFS_POOL_HOLDER" ] || flock -n -x "/tmp/mxfs_node.$n.lock" true 2>/dev/null; then
                die "$n's node lock is not held by the pool holder pid $MXFS_POOL_HOLDER (it records [${h:-nothing}])"
            fi
        done
        say "  pair [${NODES[*]}] held by the pool for pid $MXFS_POOL_HOLDER"
    else
        for n in "${NODES[@]}"; do
            lock_one "/tmp/mxfs_node.$n.lock" exclusive "$what" \
                || die "$n is held by another run: $(runlock_holder "/tmp/mxfs_node.$n.lock")"
        done
    fi
    # The configuration's lock guards its own board, which only fio and all
    # write (suite goes through run.sh, which takes the lock itself); a step on
    # one pair never touches another pair's nodes, LUNs or DRBD, so two pairs
    # run their other steps side by side.
    case "$CMD" in
    fio|all)
        lock_one "/tmp/mxfs_config.$SLUG.lock" exclusive "$what" \
            || die "configuration $CONFIG is held by another run: $(runlock_holder "/tmp/mxfs_config.$SLUG.lock")" ;;
    esac
}
release_locks() {
    local fd
    for fd in "${LOCK_FDS[@]}"; do exec {fd}>&-; done
    LOCK_FDS=()
}

# ── LUNs ────────────────────────────────────────────────────────────────────
declare -A LUN_DEV LUN_ID
HELD=0
HOLDERS=()
# The holders end with this script, at once: `tail --pid` notices its pid gone
# only on its next poll, up to a second later, and an invocation started
# straight after this one found its node still held by a live allocation.
end_holders() { [ "${#HOLDERS[@]}" -gt 0 ] && kill "${HOLDERS[@]}" 2>/dev/null; return 0; }
trap end_holders EXIT
hold_luns() {  # <fresh|adopt>: one live allocation per node, each owned by its own holder process
    local mode=$1 n h line fd
    [ "$HELD" = 1 ] && return 0
    for n in "${NODES[@]}"; do
        # adopt: only the allocation an earlier `up` left bound to this node.
        # A fresh bind logs the node out of every target, which would pull the
        # disk out from under a running DRBD.
        if [ "$mode" = adopt ] && ! "$POOL" lookup --nodes "$n" >/dev/null; then
            die "$n holds no pool LUN — run scripts/drbd_rig.sh up"
        fi
        ( for fd in "${LOCK_FDS[@]}"; do exec {fd}>&-; done; exec tail --pid=$$ -f /dev/null ) >/dev/null 2>&1 &
        h=$!
        HOLDERS+=("$h")
        line=$("$POOL" alloc --owner "$h" --what "drbd_rig $CONFIG $n" "$n") \
            || die "no pool LUN for $n (tools/lun_pool.sh status)"
        echo "$line" >> "$EVID/luns"
        LUN_DEV[$n]=$(sed -n 's/.* dev=\([^ ]*\).*/\1/p' <<<"$line")
        LUN_ID[$n]=$(sed -n 's/.* id=\([^ ]*\).*/\1/p' <<<"$line")
        [ -n "${LUN_DEV[$n]}" ] || die "unusable allocation for $n: $line"
        say "  $n: lun${LUN_ID[$n]} ${LUN_DEV[$n]}"
    done
    HELD=1
}

# ── node snippets ───────────────────────────────────────────────────────────
# Unmount mxfs (bounded: an unbounded umount that hangs in the kernel is a task
# nothing can kill), unload the module, take the resource down.
NODE_UNMOUNT='
    # A boot program an interrupted outage test left running would mount this
    # node on its own as soon as its peer mounts, in the middle of a later step.
    systemctl stop mxfs-rig-boot 2>/dev/null; systemctl reset-failed mxfs-rig-boot 2>/dev/null
    # Every MXFS mount, not only '"$MNT"': the module does not unload under
    # any of them, and multi-death-test mounts one per resource.
    for m in $(while read -r d m t r; do [ "$t" = mxfs ] && echo "$m"; done < /proc/mounts); do
        '"$(fuser_mounted_cmd '"$m"' 1)"'
        timeout 30 umount "$m" 2>/dev/null || timeout 30 umount -f "$m" 2>/dev/null
    done
    grep -q " mxfs " /proc/mounts && { echo "STOP_FAIL still mounted: $(grep " mxfs " /proc/mounts | cut -d" " -f2 | tr "\n" " ")"; exit 1; }
    for t in 1 2 3 4 5; do lsmod | grep -q "^mxfs " || break; rmmod mxfs 2>/dev/null && break; sleep 2; done
    lsmod | grep -q "^mxfs " && { echo STOP_FAIL mxfs still loaded; exit 1; }'
# The same unmount, leaving the module loaded: a load with the DRBD link up holds
# a CPU past DRBD's PingAck and the peer's fence handler powers the node off
# (D-MODULE-LOAD-HOLDS-A-CPU-930MS-PAST-DRBD-PING-TIMEOUT).
NODE_UNMOUNT_KEEP=${NODE_UNMOUNT%%    for t in 1 2 3 4 5; do lsmod*}'
    echo STOP_OK'
NODE_STOP=$NODE_UNMOUNT'
    if [ -e /etc/drbd.d/'"$RES"'.res ] && lsmod | grep -q "^drbd "; then
        timeout 30 drbdadm down '"$RES"' >/dev/null 2>&1
    fi
    echo STOP_OK'
# DRBD's resource up on a node that has just booted.  The pool LUN logs back in
# at boot (node.startup=automatic), but open-iscsi.service can lose a race with
# iscsid for the node-database lock ("Could not open /run/lock/iscsi: File
# exists") and exit without logging in, which leaves DRBD no backing disk.  So
# wait for the disk the resource names, logging in again while it is absent.
LOGIN_BUDGET=30     # one login over the lab bridge takes well under a second
NODE_DRBD_UP='modprobe drbd || echo "DRBD_UP_FAIL modprobe drbd"
    ll=$(drbdadm sh-ll-dev '"$RES"' 2>/dev/null)
    for i in $(seq 1 '"$LOGIN_BUDGET"'); do
        [ -b "$ll" ] && break
        iscsiadm -m node --loginall=automatic >/dev/null 2>&1
        udevadm settle -t 5 >/dev/null 2>&1
        [ -b "$ll" ] || sleep 1
    done
    [ -b "$ll" ] || echo "DRBD_UP_FAIL backing disk ${ll:-unnamed} absent after '"$LOGIN_BUDGET"' login attempts"
    drbdadm up '"$RES"' 2>&1 | tail -1'
# The promotion both nodes of a pair run at once after a pair outage.  Each one
# waits for the resync to finish, so both ask in the same few milliseconds, and
# DRBD 8.4 aborts one of two concurrent state changes ("Concurrent state changes
# detected and aborted (-19)", drbdsetup exit 11; outage test 2026-10-20 01:44Z,
# 2 ms apart).  The node it refused asks again once the other's change has
# landed, as the packages' boot program does after a refused promotion.
NODE_PROMOTE='for t in 1 2 3 4 5; do
        drbdadm primary '"$RES"' 2>&1 | tail -1
        case "$(drbdadm role '"$RES"' 2>/dev/null)" in Primary/*) break ;; esac
        sleep 1
    done'

stop_nodes() {
    both stop "$NODE_STOP" 120
    local n
    for n in "${NODES[@]}"; do
        grep -aq '^STOP_OK' "$EVID/stop.$n" || die "$n would not release mxfs/DRBD: $(tail -1 "$EVID/stop.$n")"
    done
}

drbd_res() {  # [<name> <minor> <port> <disk N1> <disk N2> <size>]: the resource file, identical on both nodes
    local a1 a2 res=${1:-$RES} minor=${2:-0} port=${3:-$DRBD_PORT} d1=${4:-${LUN_DEV[$N1]}} d2=${5:-${LUN_DEV[$N2]}} size=${6:-}
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    cat <<EOF
# written by scripts/drbd_rig.sh — 2/net/mesh/drbd
resource $res {
    net {
        protocol C;
        allow-two-primaries yes;
        # A split stays disconnected until the authoritative side is chosen
        # explicitly: a heuristic that discards a replica can discard
        # acknowledged filesystem writes.
        after-sb-0pri disconnect;
        after-sb-1pri disconnect;
        after-sb-2pri disconnect;
        max-buffers 8000;
        max-epoch-size 8000;
        # A dead peer is noticed by a keep-alive it no longer answers.  With
        # writes in flight the first ping-int ends with peer data still
        # arriving, so the ping goes out only after a second one: detection
        # is up to 2 x ping-int + ping-timeout, and every write waits for it.
        # The default 10 s froze the survivor's I/O 21 s (self-death-test).
        ping-int 3;
    }
    disk {
        c-plan-ahead 0;
        resync-rate 1000M;
        al-extents 3389;
        # A Primary that loses its peer freezes all I/O until the handler
        # confirms the peer node is powered off (exit 7).  Without this, a
        # split replication link leaves both Primaries writing.
        fencing resource-and-stonith;${size:+
        # only the first $size of the backing disk is replicated
        size $size;}
    }
    handlers {
        fence-peer "/usr/sbin/mxfs-drbd-fence-peer";
    }
    on $N1 {
        device /dev/drbd$minor minor $minor;
        disk "$d1";
        address $a1:$port;
        meta-disk internal;
    }
    on $N2 {
        device /dev/drbd$minor minor $minor;
        disk "$d2";
        address $a2:$port;
        meta-disk internal;
    }
}
EOF
}

# ── fio ─────────────────────────────────────────────────────────────────────
# One leg: fio_perf's discipline (O_DIRECT, libaio, QD32), time_based like
# scripts/raw_fio_ceiling.sh so the number is the sustained pipe and not burst
# absorption.  The device is resolved to its kernel name on the node: fio
# splits a filename on ':' and a by-path name would become several files.
FIO_SNIPPET='
    d=$(readlink -f DEV)
    [ -b "$d" ] || { echo "FIO_FAIL no block device DEV"; exit 1; }
    sync; echo 3 > /proc/sys/vm/drop_caches
    fio --name=leg --filename="$d" --offset=OFFG --size=SIZEm --rw=RW --bs=BS \
        --time_based --ramp_time=5 --runtime=15 --ioengine=libaio --direct=1 --iodepth=32 \
        --output-format=json > /root/drbd_rig_fio.json 2>/root/drbd_rig_fio.err \
        || { echo "FIO_FAIL rc=$? $(tail -1 /root/drbd_rig_fio.err)"; exit 1; }
    python3 -c "import json; j=json.load(open(\"/root/drbd_rig_fio.json\"))[\"jobs\"][0]; s=j[\"read\"] if j[\"read\"][\"io_bytes\"] else j[\"write\"]; print(\"FIO_OK mib=%.1f iops=%d lat_us=%.0f\" % (s[\"bw_bytes\"]/1048576.0, s[\"iops\"], s[\"lat_ns\"][\"mean\"]/1000.0))"'

fio_snippet() {  # <dev> <rw> <bs> <offset G> <size M>
    local s=${FIO_SNIPPET//DEV/$1}
    s=${s//RW/$2}; s=${s//BS/$3}; s=${s//OFF/$4}; s=${s//SIZE/$5}
    echo "$s"
}

# fio_legs <label> <dev-of-node-fn> <node>...: the four legs, the listed nodes at once
fio_legs() {
    local label=$1 devfn=$2 n i rw bs size off line agg_mib agg_iops pids; shift 2
    local nodes=("$@")
    for spec in "write 1M 1024" "randwrite 4k 256" "read 1M 1024" "randread 4k 256"; do
        read -r rw bs size <<<"$spec"
        i=0; pids=()
        for n in "${nodes[@]}"; do
            off=$(( 4 + i * 8 ))   # disjoint 8 GiB stripes; each leg's span is inside its own
            ( ssh_n "$n" "$(fio_snippet "$($devfn "$n")" "$rw" "$bs" "$off" "$size")" "$FIO_LEG_BUDGET" \
                > "$EVID/fio.$label.$rw.$n" ) &
            pids+=($!)
            i=$((i + 1))
        done
        wait "${pids[@]}"
        agg_mib=0; agg_iops=0
        for n in "${nodes[@]}"; do
            line=$(grep -a '^FIO_\(OK\|FAIL\)' "$EVID/fio.$label.$rw.$n" | tail -1)
            case "$line" in
                FIO_OK*) ;;
                *) say "  $label $rw on $n: ${line:-no result (budget ${FIO_LEG_BUDGET}s exceeded or unreachable)}"; return 1 ;;
            esac
            agg_mib=$(awk -v a="$agg_mib" -v l="$line" 'BEGIN{split(l,f," "); sub("mib=","",f[2]); printf "%.1f", a+f[2]}')
            agg_iops=$(( agg_iops + $(sed -n 's/.* iops=\([0-9]*\).*/\1/p' <<<"$line") ))
            echo "{\"label\":\"$label\",\"rw\":\"$rw\",\"bs\":\"$bs\",\"node\":\"$n\",\"nodes\":${#nodes[@]},$(sed 's/^FIO_OK //; s/\([a-z_]*\)=\([0-9.]*\)/"\1":\2/g; s/ /,/g' <<<"$line")}" >> "$EVID/fio.jsonl"
        done
        printf '[%s]   %-22s %-9s %-3s  %9s MiB/s  %8s IOPS  (%d node%s)\n' "$(date +%H:%M:%S)" "$label" "$rw" "$bs" \
            "$agg_mib" "$agg_iops" "${#nodes[@]}" "$([ ${#nodes[@]} = 1 ] || echo s)"
    done
}
backing_dev() { echo "${LUN_DEV[$1]}"; }
drbd_dev() { echo "$DRBD_DEV"; }
fio_json() {
    [ -s "$EVID/fio.jsonl" ] || return 0
    python3 -c 'import json,sys; json.dump([json.loads(l) for l in open(sys.argv[1])], open(sys.argv[2], "w"), indent=1)' \
        "$EVID/fio.jsonl" "$EVID/fio.json"
}

# ── steps ───────────────────────────────────────────────────────────────────
# drbd-utils from the distribution (userland 9.x drives the in-kernel 8.4
# module through drbdadm-84).  drbd.service is disabled: a reboot must not
# bring the resource back up on its own as Secondary with an old peer view.
DRBD_INSTALL='
    if ! command -v drbdadm >/dev/null; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends drbd-utils >/tmp/drbd_rig_apt.log 2>&1 \
            || { echo "INSTALL_FAIL $(tail -1 /tmp/drbd_rig_apt.log)"; exit 1; }
    fi
    systemctl disable --now drbd >/dev/null 2>&1
    modprobe drbd || { echo "INSTALL_FAIL modprobe drbd"; exit 1; }
    echo "INSTALL_OK drbd=$(cat /sys/module/drbd/version 2>/dev/null) utils=$(dpkg-query -W -f="\${Version}" drbd-utils 2>/dev/null)"'
step_up() {
    local n t0 out
    say "step 1-2: nodes $N1 $N2 (group $GROUP)"
    "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$EVID/power" 2>&1 || die "power up: $(tail -1 "$EVID/power")"
    say "  $(tail -1 "$EVID/power")"
    stop_nodes
    say "step 1/3: one pool LUN per node, logged in on that node alone"
    hold_luns fresh
    # A pool LUN a finished cluster run left behind can still carry that
    # run's SCSI persistent reservation, with this node not registered: every
    # write then fails RESERVATION CONFLICT (EBADE, "Invalid exchange") and the
    # baseline, create-md and the sync all fail on it.  Register a scratch key
    # and CLEAR, which drops every key and the reservation (prep_fs.sh does the
    # same before a mkfs).
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "command -v sg_persist >/dev/null || { echo PR_FAIL no sg_persist; exit 0; }
            sg_persist --out --register-ignore --param-sark=0x5eed ${LUN_DEV[$n]} >/dev/null 2>&1
            sg_persist --out --clear --param-rk=0x5eed ${LUN_DEV[$n]} >/dev/null 2>&1 || { echo PR_FAIL clear; exit 0; }
            echo PR_OK" 30)
        echo "$n $out" >> "$EVID/prclear"
        grep -q '^PR_OK' <<<"$out" || die "$n: could not clear ${LUN_DEV[$n]}'s persistent reservation: $out"
    done

    if [ "${DRBD_RIG_NO_BASELINE:-0}" != 1 ]; then
        say "baseline: fio on each backing LUN before DRBD owns it (destructive; DRBD's initial sync overwrites it)"
        fio_legs backing-1node backing_dev "$N1" || die "backing fio"
        fio_legs backing-2node backing_dev "${NODES[@]}" || die "backing fio"
    fi

    say "step 4: DRBD dual-primary on $DRBD_DEV"
    local res; res=$(drbd_res)
    echo "$res" > "$EVID/$RES.res"
    both install "$DRBD_INSTALL" "$APT_BUDGET"
    for n in "${NODES[@]}"; do
        grep -aq '^INSTALL_OK' "$EVID/install.$n" || die "$n: $(tail -1 "$EVID/install.$n")"
    done
    say "  $(grep -a '^INSTALL_OK' "$EVID/install.$N1")"
    install_fencing
    # The module before any DRBD link (load_mxfs_node); step 5 keeps it.
    # Loaded by step 5 with the link up instead, it cost the link and, under
    # the built-in authority, test2 (drbd_release_verify 0.90.128, first run:
    # Connected -> NetworkFailure 50 ms before insmod's first line, test2
    # powered off and inhibited, every later mount refused).
    if [ "${DRBD_RIG_NO_MXFS:-0}" = 1 ]; then
        say "  mxfs.ko left unloaded (DRBD_RIG_NO_MXFS=1)"
    else
        for n in "${NODES[@]}"; do load_mxfs_node "$n" "${LUN_DEV[$n]}"; done
    fi

    # Fresh metadata on both disks, then up: they connect as Secondary/Inconsistent.
    # A pool LUN last used by a shared-LUN MXFS group still carries that
    # group's SCSI persistent reservation (Write Exclusive, all registrants;
    # APTPL keeps it across logins), and every write of this node, which is not
    # a registrant, is refused: create-md's first write fails with
    # 'Invalid exchange' (2026-10-07, test17/test18 on lun04/lun08).  Clear it
    # first, on this node's own backing disk, as the shared-LUN setup does.
    both createmd "
        echo '$(base64 -w0 <<<"$res")' | base64 -d > /etc/drbd.d/$RES.res
        drbdadm sh-nop >/dev/null 2>&1 || { echo \"MD_FAIL config: \$(drbdadm sh-nop 2>&1 | tail -1)\"; exit 1; }
        ll=\$(drbdadm sh-ll-dev $RES 2>/dev/null)
        [ -b \"\$ll\" ] || { echo \"MD_FAIL no backing disk: \$ll\"; exit 1; }
        sg_persist --out --register-ignore --param-sark=0x5eed \"\$ll\" >/dev/null 2>&1
        sg_persist --out --clear --param-rk=0x5eed \"\$ll\" >/dev/null 2>&1
        sg_persist --in -r -d \"\$ll\" 2>&1 | grep -q 'NO reservation held' \
            || { echo \"MD_FAIL a SCSI reservation on \$ll could not be cleared: \$(sg_persist --in -r -d \"\$ll\" 2>&1 | tr '\n' ' ')\"; exit 1; }
        drbdadm -- --force create-md $RES </dev/null >/tmp/drbd_rig_md.log 2>&1 \
            || { echo \"MD_FAIL \$(tail -1 /tmp/drbd_rig_md.log)\"; exit 1; }
        # An mkfs or chk_mxfs killed mid-run leaves its run fence standing on
        # purpose: an nft table dropping the peer's DRBD port, and the record
        # that names it (tools/mxfs_offline.h).  It guards a replica the fresh
        # metadata above has just discarded, and the new resource of the same
        # name could not connect through it (2026-12-20T02:10:56Z).
        nft delete table inet mxfs_runfence_$RES 2>/dev/null && echo \"RUNFENCE_CLEARED mxfs_runfence_$RES\"
        rm -f /var/lib/mxfs/drbd-runfence.$RES /var/lib/mxfs/drbd-runfence.$RES.nft
        drbdadm up $RES >/tmp/drbd_rig_up.log 2>&1 || { echo \"MD_FAIL up: \$(tail -1 /tmp/drbd_rig_up.log)\"; exit 1; }
        echo MD_OK" 60
    for n in "${NODES[@]}"; do
        grep -aq '^MD_OK' "$EVID/createmd.$n" || die "$n: $(tail -1 "$EVID/createmd.$n")"
    done
    out=$(ssh_n "$N1" "for i in \$(seq 1 $CONNECT_BUDGET); do [ \"\$(drbdadm cstate $RES)\" = Connected ] && { echo CONNECTED; exit 0; }; sleep 1; done; echo \"NOT_CONNECTED \$(drbdadm cstate $RES)\"" $((CONNECT_BUDGET + 15)))
    grep -q '^CONNECTED' <<<"$out" || die "the replication link did not connect in ${CONNECT_BUDGET}s: $out"
    t0=$(date +%s)
    if [ "${DRBD_RIG_SKIP_SYNC:-0}" = 1 ]; then
        # The full initial sync copies 20 GiB from one pool LUN to the other at
        # ~148 MiB/s for 2:20, on the host filesystem every lane's LUN and
        # guest image shares: while two of tests/lun_pool_drbd_guard_lap.sh's
        # syncs ran, a lane beside them twice had its victim's dirtier start
        # more than 20 s late and abort (lapq_hd3f laps 7-8, 2026-11-05).  A
        # lap that only needs DRBD attached, UpToDate and Primary/Primary, and
        # never reads the device's data, skips it: a new current UUID with the
        # bitmap cleared tells both fresh disks they already agree.  The two
        # replicas' blocks then differ wherever nothing was written through
        # DRBD, so a lap that reads them must not set this.
        say "  connected; initial sync SKIPPED (DRBD_RIG_SKIP_SYNC=1): new current UUID, bitmap cleared, on $N1"
        out=$(ssh_n "$N1" "drbdadm -- --clear-bitmap new-current-uuid $RES 2>&1 | tail -1
            for i in \$(seq 1 30); do
                [ \"\$(drbdadm dstate $RES)\" = UpToDate/UpToDate ] && { drbdadm primary $RES 2>&1 | tail -1; echo SYNC_OK; exit 0; }
                sleep 1
            done
            echo \"SYNC_SKIP_FAIL \$(drbdadm dstate $RES) \$(drbdadm cstate $RES)\"" 50)
        echo "$out" > "$EVID/sync"
        grep -q '^SYNC_OK' <<<"$out" || die "skipping the initial sync: both disks not UpToDate in 30 s: $(tail -1 <<<"$out")"
        say "  UpToDate/UpToDate without a sync in $(( $(date +%s) - t0 ))s"
    else
        say "  connected; full initial sync from $N1 (budget ${SYNC_BUDGET}s)"
        out=$(ssh_n "$N1" "drbdadm primary --force $RES 2>&1 | tail -1
            for i in \$(seq 1 $SYNC_BUDGET); do
                [ \"\$(drbdadm dstate $RES)\" = UpToDate/UpToDate ] && { echo SYNC_OK; exit 0; }
                sleep 1
            done
            echo \"SYNC_TIMEOUT \$(drbdadm dstate $RES) \$(grep -o 'sync.ed:.*' /proc/drbd | head -1)\"" $((SYNC_BUDGET + 20)))
        echo "$out" > "$EVID/sync"
        grep -q '^SYNC_OK' <<<"$out" || die "initial sync: budget exceeded is a failure: $(tail -1 <<<"$out")"
        local secs=$(( $(date +%s) - t0 ))
        say "  synced in ${secs}s ($(awk -v s="$secs" 'BEGIN{printf "%.0f", 20480/(s?s:1)}') MiB/s over 20 GiB)"
    fi
    out=$(ssh_n "$N2" "drbdadm primary $RES 2>&1 | tail -1; drbdadm role $RES")
    both role "drbdadm role $RES; drbdadm dstate $RES; drbdadm cstate $RES" 20
    for n in "${NODES[@]}"; do
        [ "$(sed -n 1p "$EVID/role.$n")" = Primary/Primary ] || die "$n role is $(tr '\n' ' ' < "$EVID/role.$n"), not Primary/Primary: $out"
    done
    say "  DRBD: Primary/Primary UpToDate/UpToDate Connected on both"
}

# Re-apply the resource file and the fencing pieces to a running pair, without
# new metadata or a resync: what a change to the handler, its path or the
# fence configuration needs.  MXFS is unmounted first; DRBD stays up.
step_reconfig() {
    local res n
    need_dual_primary
    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    for n in "${NODES[@]}"; do grep -aq '^STOP_OK' "$EVID/stop.$n" || die "$n would not release mxfs: $(tail -1 "$EVID/stop.$n")"; done
    install_fencing
    res=$(drbd_res); echo "$res" > "$EVID/$RES.res"
    both adjust "
        echo '$(base64 -w0 <<<"$res")' | base64 -d > /etc/drbd.d/$RES.res
        drbdadm adjust $RES 2>&1 | tail -1
        drbdadm dump $RES 2>/dev/null | grep -o 'fence-peer[^;]*'" 40
    for n in "${NODES[@]}"; do
        grep -qE 'fence-peer[[:space:]]+"?/usr/sbin/mxfs-drbd-fence-peer' "$EVID/adjust.$n" || die "$n: handler not applied: $(tail -2 "$EVID/adjust.$n")"
    done
    need_dual_primary
    say "reconfig: resource and fencing re-applied on both nodes; Primary/Primary UpToDate/UpToDate Connected"
}

need_dual_primary() {
    local n
    both check "drbdadm role $RES 2>&1; drbdadm dstate $RES 2>&1; drbdadm cstate $RES 2>&1" 20
    for n in "${NODES[@]}"; do
        [ "$(tr '\n' ' ' < "$EVID/check.$n")" = "Primary/Primary UpToDate/UpToDate Connected " ] \
            || die "$n DRBD is [$(tr '\n' ' ' < "$EVID/check.$n")] — run scripts/drbd_rig.sh up"
    done
}

step_mxfs() {
    local out n
    need_dual_primary
    say "step 5: mxfs on $DRBD_DEV ($(modinfo -F srcversion "$KO"))"
    # A cluster left mounted (by a suite run, say) is unmounted first: mkfs
    # refuses to format under a live heartbeat writer, and must.  The module stays
    # loaded: this step runs with the DRBD link up, and a load there can cost the
    # link and the peer (it did: 0.90.138's release run, 2026-12-20T00:39:55Z,
    # test1's load dropped the link, test2 was fenced, and test1's mount was
    # refused while the fence was unfinished).  MXFS_KEEP_LOADED below had nothing
    # to keep while this unloaded it.  A module of another build is still replaced.
    both stop "$NODE_UNMOUNT_KEEP; echo STOP_OK" 120
    for n in "${NODES[@]}"; do
        grep -aq '^STOP_OK' "$EVID/stop.$n" || die "$n would not release mxfs: $(tail -1 "$EVID/stop.$n")"
    done
    both src 'mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }; mountpoint -q /src && echo SRC_OK' 40
    for n in "${NODES[@]}"; do grep -aq '^SRC_OK' "$EVID/src.$n" || die "$n: /src (NFS) not mounted"; done
    for n in "${NODES[@]}"; do module_on_running_pair "$n"; done
    # mkfs_mxfs proves no other writer before its first write; on DRBD that is the peer
    # Secondary on a Connected protocol C link (tools/mxfs_offline.h mxfs_off_device_writers,
    # as for every offline tool): a Primary peer could start a mount mid-format, and DRBD has
    # no reservation to stop it.  So the peer steps down for the format and back up after.
    out=$(ssh_n "$N2" "drbdadm secondary $RES 2>&1 | tail -1; drbdadm role $RES" 30)
    grep -q '^Secondary/Primary' <<<"$out" || die "$N2 did not step down to Secondary for the format: $out"
    out=$(ssh_n "$N1" "MXFS_DEV=$DRBD_DEV MXFS_LOG_SLICES=$LOG_SLICES MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_fs.sh 2>&1" 60)
    echo "$out" > "$EVID/mkfs"
    grep -q '^FS_PREP_OK' <<<"$out" || die "mkfs on $N1: $(tail -1 <<<"$out")"
    out=$(ssh_n "$N2" "drbdadm primary $RES 2>&1 | tail -1; drbdadm role $RES" 30)
    grep -q '^Primary/Primary' <<<"$out" || die "$N2 did not come back Primary after the format: $out"
    say "  mkfs on $N1: $(grep -a '^chk_mxfs' "$EVID/mkfs" | head -1)"
    local KO_MD5; KO_MD5=$(md5sum "$KO" | awk '{print $1}')
    for n in "${NODES[@]}"; do
        ssh_n "$n" "dmesg -C; MXFS_KEEP_LOADED=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1" 150 > "$EVID/mount.$n"
        if ! grep -aq '^NODE_PREP_OK' "$EVID/mount.$n"; then
            # The kernel's reason, by its probe name, and the prep's.  Only the
            # refusal lines leave the node: a whole kernel log is not evidence
            # anyone reads, and the node keeps it.
            ssh_n "$n" "dmesg | grep -aE 'P303|P311|P-DOMAIN' | sed 's/^.*\\(P303\\|P311\\|P-DOMAIN\\)/\\1/' | cut -c1-240 | head -3" 20 > "$EVID/refusal.$n"
            say "  $n mount refused: $(grep -a 'NODE_PREP_FAIL' "$EVID/mount.$n" | tail -1)"
            [ -s "$EVID/refusal.$n" ] && sed 's/^/      kernel: /' "$EVID/refusal.$n"
            die "step 5: MXFS will not mount $DRBD_DEV on $n (evidence $EVID)"
        fi
        say "  $n: $(grep -a '^NODE_PREP_OK' "$EVID/mount.$n" | cut -c1-120)"
    done
}

need_mounted() {
    local n
    both mounted "mountpoint -q $MNT && awk '\$2 == \"$MNT\" {print \$1, \$3}' /proc/mounts" 20
    for n in "${NODES[@]}"; do
        [ "$(cat "$EVID/mounted.$n")" = "$DRBD_DEV mxfs" ] || return 1
    done
}

# A configuration verified by its own rig is not a column of the release board, so its cells go
# to a board of their own, kept beside the evidence on the rig host.  It starts
# as a copy of the release board for the criteria rows themselves.
RIG_BOARD="/mxfs/evidence/drbd_rig/criteria.json"
rig_board() {
    [ -s "$RIG_BOARD" ] || cp "$REPO/data/criteria.json" "$RIG_BOARD" || die "cannot create $RIG_BOARD"
}

step_suite() {
    rig_board
    need_dual_primary
    need_mounted || die "step 6: MXFS is not mounted on $DRBD_DEV on both nodes (scripts/drbd_rig.sh mxfs) — the suite has nothing to run on"
    say "step 6: ./run.sh $CONFIG --group $GROUP $* (on $DRBD_DEV; no pool LUN, no rewiring)"
    # The locks this process holds would refuse run.sh its own; run.sh takes
    # them itself, and the LUN holders keep both nodes' disks while it runs.
    MXFS_OWN_RIG=1 MXFS_DEV=$DRBD_DEV MXFS_LOG_SLICES=$LOG_SLICES \
        MXFS_CRIT="$RIG_BOARD" \
        "$REPO/run.sh" "$CONFIG" --group "$GROUP" "$@" 2>&1 | tee "$EVID/suite.log"
    return "${PIPESTATUS[0]}"
}

step_fio() {
    need_dual_primary
    if need_mounted; then
        rig_board
        say "step 7a: fio_perf on MXFS over DRBD (both nodes)"
        MXFS_OWN_RIG=1 MXFS_DEV=$DRBD_DEV MXFS_LOG_SLICES=$LOG_SLICES \
            MXFS_CRIT="$RIG_BOARD" \
            "$REPO/run.sh" "$CONFIG" --group "$GROUP" fio_perf > "$EVID/fio_perf.log" 2>&1
        say "  run.sh fio_perf rc=$? ($(grep -a -m3 -E 'seqW|seqR|randW|randR|PASS|FAIL' "$EVID/fio_perf.log" | tr '\n' ' ' | cut -c1-200))"
    else
        say "step 7a: MXFS is not mounted on both nodes; no filesystem fio"
    fi
    say "step 7b: raw $DRBD_DEV legs (destroys the filesystem; the next mxfs/suite reformats)"
    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    for n in "${NODES[@]}"; do
        grep -aq '^STOP_OK' "$EVID/stop.$n" || die "$n would not release mxfs: $(tail -1 "$EVID/stop.$n")"
    done
    fio_legs drbd-1writer drbd_dev "$N1" || die "drbd fio"
    fio_legs drbd-2writers drbd_dev "${NODES[@]}" || die "drbd fio"
}

# ── node fencing ────────────────────────────────────────────────────────────
# The rig's node fence is the hypervisor: a guest powers its peer off through
# tools/rig_fence_virsh.sh, the forced command of one key on clyde that can
# destroy rig VMs (test<N>) and nothing else.  The key lives with the lab
# secrets, never in the tree.
FENCE_KEY="$HOME/.config/mxfslab/rig_fence_key"
FENCE_HOST=192.168.120.1
FENCE_DELAY=10   # the second node waits this long before fencing, so in a split the first one wins

fence_setup() {
    local pub line
    mkdir -p "$(dirname "$FENCE_KEY")" ~/.ssh
    [ -s "$FENCE_KEY" ] || ssh-keygen -q -t ed25519 -N '' -C mxfs-rig-fence -f "$FENCE_KEY" \
        || die "cannot create $FENCE_KEY"
    chmod 600 "$FENCE_KEY"
    pub=$(awk '{print $2}' "$FENCE_KEY.pub")
    # The forced command names this tree's own copy of the fence script, from
    # the script's own location ($REPO), so it follows the tree when it moves.
    # A line for this key that names any other command (the tree's former home,
    # /home/steve/src/mxfs, left one behind: every guest's fence call then ran a
    # script that no longer existed, FENCECFG_FAIL) is replaced, not kept.
    line="from=\"192.168.120.0/24\",command=\"$REPO/tools/rig_fence_virsh.sh\",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding $(cat "$FENCE_KEY.pub")"
    [ -x "$REPO/tools/rig_fence_virsh.sh" ] || die "fence-setup: $REPO/tools/rig_fence_virsh.sh is not executable"
    if grep -qxF "$line" ~/.ssh/authorized_keys 2>/dev/null; then
        return 0
    fi
    local tmp stale
    stale=$(grep -F "$pub" ~/.ssh/authorized_keys 2>/dev/null | grep -o 'command="[^"]*"' | tr '\n' ' ')
    tmp=$(mktemp ~/.ssh/authorized_keys.mxfs.XXXXXX) || die "cannot stage ~/.ssh/authorized_keys"
    { grep -vF "$pub" ~/.ssh/authorized_keys 2>/dev/null; echo "$line"; } > "$tmp" \
        && chmod 600 "$tmp" && mv -f "$tmp" ~/.ssh/authorized_keys \
        || { rm -f "$tmp"; die "cannot write the fence key into ~/.ssh/authorized_keys"; }
    say "fence-setup: rig fence key authorised on this host (forced command $REPO/tools/rig_fence_virsh.sh${stale:+; replaced: $stale})"
}

# The libvirt hook that holds an inhibited node off whatever starts it, and
# refuses a saved-memory restore of a rig node (tools/libvirt_qemu_hook.sh).
# libvirtd reads the hooks directory when it starts, so a hook file that did
# not exist before needs one restart; running domains keep running across it.
HOOK=/etc/libvirt/hooks/qemu
FENCE_STATE_DIR="$HOME/.local/state/mxfs-rig-fence"
hook_setup() {
    local want="$EVID/libvirt_qemu_hook" fresh=0 before after
    sed "s|@STATE_DIR@|$FENCE_STATE_DIR|" "$REPO/tools/libvirt_qemu_hook.sh" > "$want" || die "cannot render the hook"
    if [ -e "$HOOK" ]; then
        cmp -s "$want" "$HOOK" && return 0
        grep -q 'libvirt_qemu_hook.sh' "$HOOK" || die "$HOOK exists and is not this rig's hook; refusing to overwrite it"
    else
        fresh=1
    fi
    sudo -n install -m 755 -o root -g root "$want" "$HOOK" || die "cannot install $HOOK"
    say "hook-setup: installed $HOOK"
    if [ "$fresh" = 1 ]; then
        before=$(virsh -c qemu:///system list --name | grep . | sort | tr '\n' ' ')
        sudo -n systemctl restart libvirtd || die "libvirtd restart failed"
        for i in $(seq 1 30); do virsh -c qemu:///system list --name >/dev/null 2>&1 && break; sleep 1; done
        after=$(virsh -c qemu:///system list --name | grep . | sort | tr '\n' ' ')
        [ "$before" = "$after" ] || die "running domains changed across the libvirtd restart: [$before] -> [$after]"
        say "hook-setup: libvirtd restarted to load it; running domains unchanged ($after)"
    fi
}

# A snapshot of a rig node is how an old incarnation comes back, and reverting
# a running domain to one passes no libvirt hook: the rig does not run beside one.
need_no_snapshots() {
    local n snaps
    for n in "${NODES[@]}"; do
        snaps=$(timeout 20 virsh -c qemu:///system snapshot-list --name "$n" 2>/dev/null | grep . | tr '\n' ' ')
        [ -z "$snaps" ] || die "$n has VM snapshots ($snaps): a DRBD rig node must have none (delete them first)"
    done
}

install_fencing() {
    hook_setup
    fence_setup
    local n peer delay key handler
    TIEBREAK_MODARGS=""
    both thirdvote "[ -w /sys/module/mxfs/parameters/drbd_third_vote ] && echo 1 > /sys/module/mxfs/parameters/drbd_third_vote; echo THIRDVOTE_OK" 15
    key=$(base64 -w0 < "$FENCE_KEY"); handler=$(base64 -w0 < "$REPO/tools/mxfs_drbd_fence_peer.sh")
    local witness; witness=$(base64 -w0 < "$REPO/tools/mxfs_drbd_witness.py")
    for n in "${NODES[@]}"; do
        if [ "$n" = "$N1" ]; then peer=$N2; delay=0; else peer=$N1; delay=$FENCE_DELAY; fi
        ssh_n "$n" "
            mkdir -p /etc/mxfs /var/lib/mxfs
            echo $key | base64 -d > /etc/mxfs/fence_key && chmod 600 /etc/mxfs/fence_key
            echo $handler | base64 -d > /usr/sbin/mxfs-drbd-fence-peer && chmod 755 /usr/sbin/mxfs-drbd-fence-peer && rm -f /usr/local/sbin/mxfs-drbd-fence-peer
            echo $witness | base64 -d > /usr/sbin/mxfs_drbd_witness.py && chmod 755 /usr/sbin/mxfs_drbd_witness.py
            printf 'agent=ssh\nhost=$FENCE_HOST\nuser=$USER\nkey=/etc/mxfs/fence_key\ndelay=$delay\nself $n\npeer $(lab_addr "$peer") $peer\n' > /etc/mxfs/drbd-fence.conf
            out=\$(timeout 30 ssh -i /etc/mxfs/fence_key -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 $USER@$FENCE_HOST status $peer 2>&1 | tail -1)
            case \"\$out\" in 'STATE $peer '*) echo \"FENCECFG_OK \$out\" ;; *) echo \"FENCECFG_FAIL \$out\" ;; esac" 45 > "$EVID/fencecfg.$n"
        grep -aq '^FENCECFG_OK' "$EVID/fencecfg.$n" || die "$n cannot reach its node fence: $(tail -1 "$EVID/fencecfg.$n")"
    done
    say "  node fence: each node can power its peer off through $FENCE_HOST (delay: $N1 0 s, $N2 ${FENCE_DELAY} s)"
}

# Cut the replication link on node 2 and watch DRBD's fencing settle it: both
# Primaries freeze, node 1's handler powers node 2 off, node 1 resumes with its
# peer's disk Outdated.  Then node 2 is started again, resyncs from node 1 and
# is promoted, which is the rejoin a fenced node goes through.
FENCE_BUDGET=60    # DRBD notices the link loss (ping 10 s + timeout 6 s) and the handler fences (seconds)
REJOIN_BUDGET=120  # boot ~30 s, DRBD up, and a resync of only what changed while it was off
step_fence_test() {
    local out t0 secs
    need_dual_primary
    say "fence test: dropping the replication link on $N2"
    ssh_n "$N1" "dmesg -C" 10 >/dev/null
    t0=$(date +%s)
    ssh_n "$N2" "iptables -I INPUT -p tcp --dport $DRBD_PORT -j DROP; iptables -I INPUT -p tcp --sport $DRBD_PORT -j DROP; echo CUT" 15 > "$EVID/cut"
    grep -q CUT "$EVID/cut" || die "could not cut the link on $N2"
    out=$(ssh_n "$N1" "
        for i in \$(seq 1 $FENCE_BUDGET); do
            if [ \"\$(drbdadm dstate $RES 2>/dev/null)\" = UpToDate/Outdated ]; then
                echo \"SURVIVOR_OK \$(drbdadm role $RES) \$(drbdadm dstate $RES) \$(drbdadm cstate $RES)\"; exit 0
            fi
            sleep 1
        done
        echo \"SURVIVOR_TIMEOUT \$(drbdadm role $RES) \$(drbdadm dstate $RES) \$(drbdadm cstate $RES)\"" $((FENCE_BUDGET + 15)))
    echo "$out" > "$EVID/survivor"
    secs=$(( $(date +%s) - t0 ))
    grep -q '^SURVIVOR_OK' <<<"$out" || die "fence test: $N1 did not settle in ${FENCE_BUDGET}s: $out"
    say "  $N1 settled in ${secs}s: ${out#SURVIVOR_OK }"
    out=$(timeout 30 "$REPO/tools/rig_fence_virsh.sh" status "$N2")
    case "$out" in "STATE $N2 shut off inhibit="*) ;; *) die "fence test: $N2 is not off and inhibited: $out" ;; esac
    [ "${out##*inhibit=}" != none ] || die "fence test: $N2 is off but not inhibited: $out"
    local ep=${out##*inhibit=}
    say "  $N2: shut off, inhibited (episode $ep)"
    # The survivor writes: its I/O resumed after the fence.
    out=$(ssh_n "$N1" "timeout 10 dd if=/dev/urandom of=$DRBD_DEV bs=1M count=8 seek=100 oflag=direct 2>&1 | tail -1; tail -2 /var/lib/mxfs/drbd-fence.$RES" 20)
    echo "$out" > "$EVID/survivor_write"
    grep -q 'copied' <<<"$out" || die "fence test: $N1 cannot write after the fence: $out"
    grep -q "result=STONITHED .*episode=$ep" <<<"$out" || die "fence test: no STONITHED record for episode $ep on $N1: $out"
    say "  $N1 writes after the fence; its fence record names episode $ep"
    # The fenced node stays down: the ordinary start path refuses it.
    if "$REPO/scripts/lab_power.sh" up "$N2" > "$EVID/inhibited_start" 2>&1; then
        die "fence test: lab_power started $N2 while it was inhibited"
    fi
    say "  lab_power refuses to start $N2: $(grep -a inhibited "$EVID/inhibited_start" | head -1 | cut -c1-100)"
    wait_mxfs_recovered "$N1" "fence test"
    out=$("$REPO/tools/rig_fence_virsh.sh" release "$N2" "$ep" "$N1")
    [ "$out" = "RELEASED $N2 episode=$ep" ] || die "fence test: release: $out"

    say "  rejoin: starting $N2, DRBD resyncs it from $N1"
    t0=$(date +%s)
    "$REPO/scripts/lab_power.sh" up "$N2" > "$EVID/rejoin_power" 2>&1 || die "$N2 did not boot: $(tail -1 "$EVID/rejoin_power")"
    out=$(ssh_n "$N2" "$NODE_DRBD_UP
        for i in \$(seq 1 $REJOIN_BUDGET); do
            [ \"\$(drbdadm dstate $RES 2>/dev/null)\" = UpToDate/UpToDate ] && { drbdadm primary $RES 2>&1 | tail -1; echo \"REJOIN_OK \$(drbdadm role $RES)\"; exit 0; }
            sleep 1
        done
        echo \"REJOIN_TIMEOUT \$(drbdadm dstate $RES) \$(drbdadm cstate $RES)\"" $((REJOIN_BUDGET + 20)))
    echo "$out" > "$EVID/rejoin"
    grep -q '^REJOIN_OK Primary/Primary' <<<"$out" || die "fence test: $N2 did not rejoin: $(tail -1 <<<"$out")"
    say "  $N2 rejoined in $(( $(date +%s) - t0 ))s: Primary/Primary UpToDate/UpToDate"
}

# The attachment's rejoin, for a node its survivor fenced: release the
# inhibit (the survivor's recovery is complete — the caller established that),
# boot the node, bring DRBD up so it resyncs from the survivor, promote it once
# UpToDate, and mount MXFS on it.
wait_mxfs_recovered() {  # <survivor> <test name>
    # The fence and split tests run with MXFS mounted whenever the step before
    # them mounted it (the release verification does, before every test).
    # The survivor's MXFS recovers the loser's slice only once its witness has
    # seen the loser off AND inhibited under the fence's episode.  Released
    # earlier, the loser boots and reconnects, that exclusion can never be
    # shown, and the survivor keeps the dead slot unreplayed with its locks
    # frozen, so its next unmount waits on them: measured 2026-10-08, the
    # inhibit released 2 s after the fence, every witness answer 'running,
    # inhibit none', the survivor's unmount never finished.  So the inhibit is
    # released only after that recovery, as rejoin_node expects of its callers.
    local surv=$1 what=$2 out
    out=$(ssh_n "$surv" "
        grep -q ' $MNT mxfs ' /proc/mounts || { echo NOT_MOUNTED; exit 0; }  # harness-lint: ok - a double-quoted remote script: MNT expands here, before ssh
        for i in \$(seq 1 $RECOVER_BUDGET); do
            dmesg | grep -q 'P163-RECOVERY-COMPLETE' && break
            sleep 1
        done
        dmesg | grep -q 'P163-RECOVERY-COMPLETE' && echo RECOVERED || echo NOT_RECOVERED
        dmesg | grep -q 'P238-DRBD-FENCE-WITNESSED' && echo WITNESSED || echo NOT_WITNESSED" $((RECOVER_BUDGET + 20)))
    echo "$out" > "$EVID/recovery.${what// /_}"
    case "$(sed -n 1p <<<"$out")" in
        NOT_MOUNTED) return 0 ;;
        RECOVERED) ;;
        *) die "$what: $surv's MXFS did not recover the fenced peer's slice within ${RECOVER_BUDGET}s: $(tr '\n' ' ' <<<"$out")" ;;
    esac
    grep -q '^WITNESSED' <<<"$out" || die "$what: $surv's MXFS recovered without a DRBD witness"
    say "  $surv's MXFS recovered the fenced peer's slice under the DRBD witness; releasing the inhibit"
}

# Load this tree's module on a node before its DRBD comes up, and mount later
# with MXFS_KEEP_LOADED=1.  Loading the module holds the CPU it runs on for
# ~0.9 s on these guests while the kernel patches its code; DRBD pins each
# resource's threads to one CPU and gives up on a link whose PingAck is 0.5 s
# late, so a load with a link up has cost links, and under the built-in
# authority a node.  The packages load it at boot (modules-load.d), before
# any DRBD unit, for the same reason.
load_mxfs_node() {  # <node> <device for prep_node's rig tag>
    local out
    out=$(ssh_n "$1" "mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
        grep -E '^ *[0-9]+: cs:(Connected|SyncSource|SyncTarget|WFBitMap|WFReportParams)' /proc/drbd 2>/dev/null | head -1 | sed 's/^/LINK_UP /'
        MXFS_EXTRA_MODARGS='$TIEBREAK_MODARGS' MXFS_NO_MOUNT=1 MXFS_DEV=$2 MXFS_KO_MD5=$(md5sum "$KO" | awk '{print $1}') MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1 | grep -aE 'NODE_PREP_(OK|FAIL)'" 180)
    grep -q '^LINK_UP' <<<"$out" && die "$1: a DRBD link is up before the module load: $(grep '^LINK_UP' <<<"$out")"
    grep -q '^NODE_PREP_OK' <<<"$out" || die "$1: module load: $out"
}

# The module on a node of a running pair, for a step that mounts with
# MXFS_KEEP_LOADED=1.  A step before it may have unloaded it: remount-test unmounts and
# unloads both nodes for its cold check, and the mount after it then loaded the
# module with the link up, lost the link, and had test2 fenced
# (drbd_release_verify 0.90.138, 2026-12-20T03:11:29Z: every later step failed).
# So a node without this build's module leaves the pair cleanly (Secondary,
# disconnected, which no handler answers), loads it, and comes back Primary.
module_on_running_pair() {  # <node>
    local n=$1 want have out
    want=$(modinfo -F srcversion "$KO")
    have=$(ssh_n "$n" "cat /sys/module/mxfs/srcversion 2>/dev/null || echo none" 15 | tail -1)
    [ "$have" = "$want" ] && return 0
    out=$(ssh_n "$n" "drbdadm secondary $RES 2>&1 | tail -1; drbdadm disconnect $RES 2>&1 | tail -1; echo \"LINK \$(drbdadm cstate $RES) \$(drbdadm role $RES)\"" 40)
    grep -q '^LINK StandAlone Secondary' <<<"$out" || die "$n: did not leave the pair for the module load: $(tail -1 <<<"$out")"
    load_mxfs_node "$n" "$DRBD_DEV"
    out=$(ssh_n "$n" "drbdadm connect $RES 2>&1 | tail -1
        for i in \$(seq 1 $CONNECT_BUDGET); do
            [ \"\$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\" = 'Connected UpToDate/UpToDate' ] && { drbdadm primary $RES 2>&1 | tail -1; echo \"BACK \$(drbdadm role $RES)\"; exit 0; }
            sleep 1
        done
        echo \"NOT_BACK \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\"" $((CONNECT_BUDGET + 20)))
    grep -q '^BACK Primary/Primary' <<<"$out" || die "$n: did not rejoin the pair after the module load: $(tail -1 <<<"$out")"
    say "  $n: module was $have, loaded with the link down, back Primary/Primary"
}

rejoin_node() {
    local node=$1 surv=$2 out ep
    out=$(timeout 30 "$REPO/tools/rig_fence_virsh.sh" status "$node")
    ep=${out##*inhibit=}
    if [ "$ep" != none ] && [ -n "$ep" ]; then
        out=$("$REPO/tools/rig_fence_virsh.sh" release "$node" "$ep" "$surv")
        [ "$out" = "RELEASED $node episode=$ep" ] || die "rejoin: release: $out"
        say "  released $node (episode $ep)"
    fi
    "$REPO/scripts/lab_power.sh" up "$node" > "$EVID/rejoin_power.$node" 2>&1 || die "$node did not boot"
    load_mxfs_node "$node" "$DRBD_DEV"
    out=$(ssh_n "$node" "$NODE_DRBD_UP
        for i in \$(seq 1 $REJOIN_BUDGET); do
            [ \"\$(drbdadm dstate $RES 2>/dev/null)\" = UpToDate/UpToDate ] && { drbdadm primary $RES 2>&1 | tail -1; echo \"REJOIN_OK \$(drbdadm role $RES)\"; exit 0; }
            sleep 1
        done
        echo \"REJOIN_TIMEOUT \$(drbdadm dstate $RES) \$(drbdadm cstate $RES)\"" $((REJOIN_BUDGET + 20)))
    grep -q '^REJOIN_OK Primary/Primary' <<<"$out" || die "rejoin: $node did not rejoin DRBD: $(tail -1 <<<"$out")"
    ssh_n "$node" "mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }; MXFS_KEEP_LOADED=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$(md5sum "$KO" | awk '{print $1}') MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1" 180 > "$EVID/rejoin_mount.$node"
    grep -aq '^NODE_PREP_OK' "$EVID/rejoin_mount.$node" || die "rejoin: $node did not remount: $(grep -a FAIL "$EVID/rejoin_mount.$node" | tail -1)"
}

# A node dies with MXFS mounted and its journal slice dirty; the survivor must
# fence it at the DRBD layer, certify the exclusion (kind 25), replay its
# slice and complete the recovery, with every file either node had fsynced
# intact.  Then the dead node is released, started, resynced and remounted,
# which is the attachment's rejoin, and reads exactly what the survivor reads.
# A cold chk_mxfs closes it.
RECOVER_BUDGET=120  # heartbeat dead window 62 s + DRBD fence, witness, certificate, replay ~30 s

# DEATH_FORCE_REFUSE=1: the survivor refuses every transaction of more than
# one item in the dead node's slice (dbg_fr_taint_items_over=1; 0 turns the
# injection off), so the replay ends in a terminal
# quarantine of that slot, as an unauthorised image would.  What is checked is
# the refusal's own report: every skipped transaction must say which images
# kept it from applying (P227-FR-REFUSED-WHY) and nothing may oops.  The pair
# is left with the volume quarantined and the dead node fenced and off; the
# next `scripts/drbd_rig.sh mxfs` formats it again.
death_refusal_report() {
    local out skips whys
    out=$(ssh_n "$N1" "
        for i in \$(seq 1 $RECOVER_BUDGET); do
            dmesg | grep -q 'P227-FR-ATOMIC-SKIP' && break
            sleep 1
        done
        sleep 10
        echo 0 > /sys/module/mxfs/parameters/dbg_fr_taint_items_over
        echo KNOB=\$(cat /sys/module/mxfs/parameters/dbg_fr_taint_items_over)
        echo SKIPS=\$(dmesg | grep -ac 'P227-FR-ATOMIC-SKIP')
        echo WHYS=\$(dmesg | grep -ac 'P227-FR-REFUSED-WHY')
        echo IMAGES=\$(dmesg | grep -ac 'P227-FR-REFUSED-IMAGE')
        echo OOPS=\$(dmesg | grep -acE 'BUG:|Oops|general protection|UBSAN|KASAN')" $((RECOVER_BUDGET + 40)))
    echo "$out" > "$EVID/death_refusal_counts"
    ssh_n "$N1" "dmesg | grep -aE 'P227-FR-ATOMIC-SKIP|P227-FR-REFUSED|P-DBG-FR-TAINT|BUG:|Oops' | sed 's/^.*\(XFS\|mxfs\) ([^)]*): //' | cut -c1-400" 30 > "$EVID/death_refusal_kernlog"
    skips=$(sed -n 's/^SKIPS=//p' <<<"$out"); whys=$(sed -n 's/^WHYS=//p' <<<"$out")
    grep -q '^OOPS=0$' <<<"$out" || die "death test: an oops on $N1 during the refused replay: $out"
    [ "${skips:-0}" -ge 1 ] 2>/dev/null || die "death test: $N1 refused nothing in ${RECOVER_BUDGET}s: $(tr '\n' ' ' <<<"$out")"
    [ "$whys" = "$skips" ] || die "death test: $skips refused transactions but $whys refusal reports: $(tr '\n' ' ' <<<"$out")"
    say "  $N1 refused $skips transaction(s), each with its report: $(tr '\n' ' ' <<<"$out")"
}
step_death_test() {
    local out t0 ep n1sum n2sum stall smax serr
    need_dual_primary
    need_mounted || die "death test: MXFS is not mounted on both nodes (scripts/drbd_rig.sh mxfs)"
    say "death test: fsynced files from both nodes, a writer left running on $N2"
    out=$(ssh_n "$N1" "mkdir -p $MNT/death/n1 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/death/n1/f\$i; done && sync -f $MNT && cd $MNT/death/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    n1sum=$(tail -1 <<<"$out")
    out=$(ssh_n "$N2" "mkdir -p $MNT/death/n2 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/death/n2/f\$i; done && sync -f $MNT && cd $MNT/death/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32
        nohup setsid bash -c 'i=0; while :; do i=\$((i+1)); echo \$i > $MNT/death/n2/live\$((i % 200)); done' >/dev/null 2>&1 < /dev/null &
        sleep 3; echo WRITER_UP" 60)
    n2sum=$(sed -n 1p <<<"$out")
    grep -q WRITER_UP <<<"$out" || die "death test: no writer on $N2: $out"
    [ ${#n1sum} = 32 ] && [ ${#n2sum} = 32 ] || die "death test: could not record checksums ($n1sum / $n2sum)"
    # The survivor's own operations through the death.  A create in the
    # victim's busy directory needs the directory lock the victim keeps taking,
    # so it waits on the death, the fence and the replay: the stall the release
    # bar limits (data/release_policy.json stall_limit_s) and
    # D-SILENT-PEER-DEATH-TAKES-35S-TO-DETECT-SO-SURVIVORS-STALL-OVER-30S
    # measures on the SCSI attachments.  The recovery time below bounds the
    # replay, not what an operation that needed the dead node waited.
    stall=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["stall_limit_s"])' "$REPO/data/release_policy.json") \
        || die "death test: no stall_limit_s in data/release_policy.json"
    out=$(ssh_n "$N1" "rm -f /root/death_ops /root/death_ops.stop
        nohup setsid bash -c 'i=0; while [ ! -e /root/death_ops.stop ]; do i=\$((i+1)); a=\$(date +%s%3N); echo \$i > $MNT/death/n2/s\$((i % 50)) || echo ERR >> /root/death_ops; echo \$a \$(date +%s%3N) >> /root/death_ops; done' >/dev/null 2>&1 < /dev/null &
        sleep 2; [ -s /root/death_ops ] && echo SURV_UP" 20)
    grep -q SURV_UP <<<"$out" || die "death test: no operations running on $N1 before the death: $out"
    say "  n1 set $n1sum, n2 set $n2sum; destroying $N2 (a crash: no unmount, no warning)"
    ssh_n "$N1" "dmesg -C" 10 >/dev/null
    if [ "${DEATH_HOLD_TICKET:-0}" = 1 ]; then
        # the victim dies holding the swap lock: its ticket outlives it
        out=$(ssh_n "$N2" "echo 60000 > /sys/module/mxfs/parameters/dbg_drbd_cas_hold_ms
            for i in \$(seq 1 40); do dmesg | grep -q P-DBG-DRBD-CAS-HOLD && { echo HOLDING; exit 0; }; sleep 0.5; done; echo NOT_HOLDING" 40)
        grep -q HOLDING <<<"$out" || die "death test: $N2 never took the lock to hold it: $out"
        say "  $N2 holds the swap lock (test hold); destroying it now"
    fi
    if [ "${DEATH_FORCE_REFUSE:-0}" = 1 ]; then
        out=$(ssh_n "$N1" "echo 1 > /sys/module/mxfs/parameters/dbg_fr_taint_items_over && cat /sys/module/mxfs/parameters/dbg_fr_taint_items_over" 20)
        [ "$out" = 1 ] || die "death test: could not arm the forced refusal on $N1: $out"
        say "  $N1 refuses every transaction of over one item in $N2's slice it replays (dbg_fr_taint_items_over=1)"
    fi
    t0=$(date +%s)
    timeout 60 virsh -c qemu:///system destroy "$N2" >/dev/null 2>&1 || die "death test: virsh destroy $N2 failed"

    if [ "${DEATH_FORCE_REFUSE:-0}" = 1 ]; then
        death_refusal_report
        return
    fi

    out=$(ssh_n "$N1" "
        for i in \$(seq 1 $RECOVER_BUDGET); do
            dmesg | grep -q 'P163-RECOVERY-COMPLETE' && break
            sleep 1
        done
        dmesg | grep -aoE 'P238-DRBD-FENCE-[A-Z-]+|P236-FENCE-CERTIFIED|P-DRBD-CAS-PEER-FENCED|P-RMAN-SNAPSHOT |P163-RECOVERY-COMPLETE|P239-DRBD-EXCL-LAPSED|P238-FENCE-[A-Z-]+' | sort | uniq -c | tr '\n' ' '; echo
        dmesg | grep -q 'P163-RECOVERY-COMPLETE' && echo RECOVERED || echo NOT_RECOVERED" $((RECOVER_BUDGET + 20)))
    echo "$out" > "$EVID/death_recovery"
    ssh_n "$N1" "dmesg | grep -aE 'P238-DRBD|P236-FENCE|P-DRBD|P163|P239|P238-FENCE' | sed 's/^.*mxfs: //' | cut -c1-260" 20 > "$EVID/death_kernlog"
    grep -q '^RECOVERED' <<<"$(tail -1 <<<"$out")" || die "death test: $N1 did not complete recovery in ${RECOVER_BUDGET}s: $(head -1 <<<"$out")"
    say "  $N1 recovered $N2's slice in $(( $(date +%s) - t0 ))s: $(head -1 <<<"$out" | cut -c1-200)"
    grep -q 'P238-DRBD-FENCE-WITNESSED' "$EVID/death_kernlog" || die "death test: recovery completed without a DRBD witness"
    # five seconds of operations after the recovery, so the one that waited
    # on it has returned, then the longest one
    out=$(ssh_n "$N1" "sleep 5; touch /root/death_ops.stop; sleep 2
        python3 -I -c '
import sys
ops = [l.split() for l in open(\"/root/death_ops\")]
errs = sum(1 for p in ops if p == [\"ERR\"])
d = [int(p[1]) - int(p[0]) for p in ops if len(p) == 2]
print(\"SURVIVOR_OPS n=%d errors=%d max_op_ms=%d\" % (len(d), errs, max(d) if d else -1))'" 30)
    echo "$out" > "$EVID/death_survivor_ops"
    grep -q '^SURVIVOR_OPS ' <<<"$out" || die "death test: no survivor operation record on $N1: $out"
    smax=$(sed -n 's/.*max_op_ms=\([0-9-]*\).*/\1/p' <<<"$out"); serr=$(sed -n 's/.* errors=\([0-9]*\).*/\1/p' <<<"$out")
    say "  $N1's operations through the death: $(grep '^SURVIVOR_OPS ' <<<"$out")"
    [ "${serr:-1}" = 0 ] || die "death test: $N1's operations returned errors through $N2's death: $out"
    [ "${smax:--1}" -ge 0 ] && [ "$smax" -le $((stall * 1000)) ] \
        || die "death test: an operation on $N1 stalled ${smax} ms through $N2's death, over the ${stall} s limit"
    if [ "${DEATH_HOLD_TICKET:-0}" = 1 ]; then
        out=$(ssh_n "$N1" "dmesg | grep -ac 'P-DRBD-CAS-PEER-EXCLUDED'; dmesg | grep -ac 'P163-WITHDRAW-STAMP'" 20)
        [ "$(sed -n 1p <<<"$out")" -ge 1 ] 2>/dev/null || die "death test: the dead peer's ticket was not cleared by exclusion: $out"
        [ "$(sed -n 2p <<<"$out")" = 0 ] || die "death test: $N1 withdrew itself: $out"
        say "  the dead peer's ticket was cleared by exclusion (P-DRBD-CAS-PEER-EXCLUDED); $N1 did not withdraw"
    fi

    out=$(ssh_n "$N1" "cd $MNT/death/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/death/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32; touch $MNT/death/after && rm $MNT/death/after && echo FS_OK" 60)
    [ "$(sed -n 1p <<<"$out")" = "$n1sum" ] || die "death test: $N1's own files changed: $out"
    [ "$(sed -n 2p <<<"$out")" = "$n2sum" ] || die "death test: $N2's fsynced files are not intact on $N1: $out"
    grep -q FS_OK <<<"$out" || die "death test: $N1 cannot write after the recovery: $out"
    say "  every fsynced file of both nodes intact on $N1, which writes on"

    out=$(timeout 30 "$REPO/tools/rig_fence_virsh.sh" status "$N2")
    case "$out" in "STATE $N2 shut off inhibit="*) [ "${out##*inhibit=}" != none ] || die "death test: $N2 off but not inhibited" ;; *) die "death test: authority: $out" ;; esac
    t0=$(date +%s)
    rejoin_node "$N2" "$N1"
    out=$(ssh_n "$N2" "cd $MNT/death/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/death/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    [ "$(sed -n 1p <<<"$out")" = "$n1sum" ] && [ "$(sed -n 2p <<<"$out")" = "$n2sum" ] \
        || die "death test: the rejoined $N2 reads different data: $out"
    say "  $N2 rejoined and remounted in $(( $(date +%s) - t0 ))s, and reads both sets identically"

    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    out=$(ssh_n "$N1" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/death_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "death test: chk_mxfs after the recovery: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "  cold chk_mxfs clean"
}

# ── the pair's built-in authority (no node fence) ──────────────────────────
# The physical PVE pair runs with no node fence: /etc/mxfs/drbd-fence.conf
# absent or agent=self, and tools/mxfs_drbd_fence_self.py deciding every split
# by one fixed tie-break (the lower DRBD address wins).  The rig's node fence
# above never runs that code, so a defect on the survivor's side of it went
# unseen until the physical pair met it: the survivor never certified the
# exclusion, answered RECOVERY_BLOCKED for everything the dead node had
# mastered, and a VM whose image was among them got I/O errors.
#
# install_self_authority puts the authority on both nodes as `make install`
# does on a PVE host (this tree's program, handler and witness; agent=self),
# plus the root ssh trust between the nodes, under their names, that a Proxmox
# cluster already has and that the authority reads its release evidence over.
# The rig's node-fence configuration is kept as drbd-fence.conf.backup;
# install_fencing writes it again afterwards.
install_self_authority() {
    local n peer pub hostkey out src dst
    TIEBREAK_MODARGS=drbd_third_vote=0
    # over stdin, not as an argument: the program alone is past the kernel's
    # 128 KiB limit on one argument once base64-encoded
    for n in "${NODES[@]}"; do
        for src in mxfs_drbd_fence_self.py:mxfs-drbd-fence-self mxfs_drbd_fence_peer.sh:mxfs-drbd-fence-peer mxfs_drbd_witness.py:mxfs_drbd_witness.py; do
            dst=/usr/sbin/${src#*:}
            timeout 30 "$SSH" "$(lab_addr "$n")" "cat > $dst.new && chmod 755 $dst.new && mv $dst.new $dst" < "$REPO/tools/${src%%:*}" \
                || die "self authority on $n: copying $dst failed"
        done
    done
    both selfauth "
        mkdir -p /etc/mxfs /var/lib/mxfs /root/.ssh && chmod 700 /root/.ssh
        if [ -e /etc/mxfs/drbd-fence.conf ] && ! grep -qx 'agent=self' /etc/mxfs/drbd-fence.conf; then
            cp -p /etc/mxfs/drbd-fence.conf /etc/mxfs/drbd-fence.conf.backup
        fi
        echo agent=self > /etc/mxfs/drbd-fence.conf
        [ -w /sys/module/mxfs/parameters/drbd_third_vote ] && echo 0 > /sys/module/mxfs/parameters/drbd_third_vote
        [ -s /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -C mxfs-rig-selfauth -f /root/.ssh/id_ed25519 || { echo SELFAUTH_FAIL keygen; exit 1; }
        command -v nft >/dev/null || { echo SELFAUTH_FAIL no nft; exit 1; }
        echo \"SELFAUTH_OK \$(cat /root/.ssh/id_ed25519.pub) HOSTKEY \$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)\"" 30
    for n in "${NODES[@]}"; do
        grep -aq '^SELFAUTH_OK' "$EVID/selfauth.$n" || die "self authority on $n: $(tail -1 "$EVID/selfauth.$n")"
    done
    for n in "${NODES[@]}"; do
        if [ "$n" = "$N1" ]; then peer=$N2; else peer=$N1; fi
        pub=$(sed -n 's/^SELFAUTH_OK \(.*\) HOSTKEY .*/\1/p' "$EVID/selfauth.$peer")
        hostkey=$(sed -n 's/^SELFAUTH_OK .* HOSTKEY \(.*\)$/\1/p' "$EVID/selfauth.$peer")
        [ -n "$pub" ] && [ -n "$hostkey" ] || die "self authority: no keys from $peer"
        out=$(ssh_n "$n" "
            touch /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys
            grep -qF '$pub' /root/.ssh/authorized_keys || echo '$pub' >> /root/.ssh/authorized_keys  # harness-lint: ok - a double-quoted remote script: pub expands here, before ssh
            touch /etc/ssh/ssh_known_hosts
            { grep -v '^$peer ' /etc/ssh/ssh_known_hosts; echo '$peer $hostkey'; } > /etc/ssh/ssh_known_hosts.new  # harness-lint: ok - a double-quoted remote script: peer and hostkey expand here, before ssh
            mv /etc/ssh/ssh_known_hosts.new /etc/ssh/ssh_known_hosts && echo TRUST_OK" 20)
        grep -q TRUST_OK <<<"$out" || die "ssh trust on $n: $out"
    done
    # each node reaches the other exactly as the authority's evidence read does
    for n in "${NODES[@]}"; do
        if [ "$n" = "$N1" ]; then peer=$N2; else peer=$N1; fi
        out=$(ssh_n "$n" "timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes -o HostKeyAlias=$peer root@$(lab_addr "$peer") hostname 2>&1 | tail -1" 30)
        [ "$out" = "$peer" ] || die "$n cannot reach $peer over ssh as the authority does: $out"
    done
    say "  built-in authority (agent=self) on both nodes; root ssh trust between $N1 and $N2"
}

# The rig's debug sites are all on (prep_node loads mxfs with dyndbg=+p): a
# loaded node fills its kernel ring in seconds, and a recovery line printed
# at minute two is gone by minute three.  For the self death test only the
# lines the verdict reads are left on, which is also closer to what a
# production log carries; so is the repeat limit a production module runs
# with (the verdict reads those lines for presence, never for a count).
SELF_TAGS='P163- P238- P236- P-DRBD- P239- P240- P-RBLK- P912-ACQ P-LKWAIT P958- P-ACQ-LADDER P960- P-TAUTH-IMPORT-RETAINED'
# The module's lines for an operation refused or failed because a dead node's
# recovery is blocked.  Not P-RBLK-RELEASE-SKIP-DEAD-MASTER: that is a release
# not sent to a master that just died (its recovery purge retires the grant),
# and it refuses nothing.
RBLK_REFUSED='P-RBLK-(COVERS|DENY)-[A-Z-]+|P-RBLK-TERMINAL|P240-RBLK-[A-Z-]+'
self_dyndbg() {  # <node> <narrow|all>
    local f cmd='c=/proc/dynamic_debug/control; l=/sys/module/mxfs/parameters/log_repeat_limit; '
    if [ "$2" = narrow ]; then
        cmd+='echo "module mxfs -p" > $c; '
        for f in $SELF_TAGS; do cmd+="echo 'module mxfs format \"$f\" +p' > \$c; "; done
        cmd+='[ -e $l ] && echo 1 > $l; '
    else
        cmd+='echo "module mxfs +p" > $c; [ -e $l ] && echo 0 > $l; '
    fi
    ssh_n "$1" "$cmd echo DYNDBG_OK" 20 | grep -q DYNDBG_OK
}

# One VM-like load on an image: O_DIRECT, io_uring as Proxmox 9 runs QEMU
# disks, 4 KiB random 60/40, QD16, time_based; an IOPS log at one-second
# resolution so the stall and the I/O after it can be read back.
self_load_cmd() {  # <image> <seconds> <tag>
    echo "date +%s%3N > /root/sdeath-$3.launch; fio --name=vm --filename=$1 --direct=1 --ioengine=io_uring --rw=randrw --rwmixread=60 --bs=4k --iodepth=16 --size=256M --time_based --runtime=$2 --log_avg_msec=1000 --write_iops_log=/root/sdeath-$3 --output-format=json --output=/root/sdeath-$3.json >/dev/null 2>/root/sdeath-$3.err; echo FIO_RC=\$?"
}
# Per load: fio's own error, its I/O count and longest latency, and from the
# IOPS log the longest stretch with no I/O completing and the I/O after it.
# wait_s is the launch to the first second with I/O: fio's own clock starts
# only once its file setup returns, and a stat or open blocked on a dead
# node's grants is spent there (0.90.58: 89.5 s, with first_s=1.0).
SELF_LOAD_SUMMARY='python3 -I - "$@" <<'"'"'PY'"'"'
import glob, json, sys
for tag in sys.argv[1:]:
    try:
        j = json.load(open("/root/sdeath-%s.json" % tag))["jobs"][0]
    except Exception as e:
        print("LOAD %s NO_RESULT %s %s" % (tag, e, open("/root/sdeath-%s.err" % tag).read().strip()[-160:].replace("\n", " | ")))
        continue
    r, w = j["read"], j["write"]
    t = []
    for f in glob.glob("/root/sdeath-%s_iops.*.log" % tag):
        for line in open(f):
            p = [x.strip() for x in line.split(",")]
            if len(p) >= 2 and p[1].isdigit() and int(p[1]) > 0:
                t.append(int(p[0]))
    t = sorted(set(t))
    # a stall is a second or more with no I/O completing; the one-second
    # cadence of the log itself jitters by a few ms and is not one
    gap, gap_end = 0, 0
    for a, b in zip(t, t[1:]):
        if b - a >= 2000 and b - a > gap:
            gap, gap_end = b - a, b
    after = sum(1 for x in t if x > gap_end) if gap_end else len(t)
    try:
        setup = (j["job_start"] - int(open("/root/sdeath-%s.launch" % tag).read())) / 1000.0
    except Exception:
        setup = -1
    print("LOAD %s error=%d read_ios=%d write_ios=%d lat_max_ms=%.0f wait_s=%.1f first_s=%.1f stall_s=%.1f stall_end_s=%.1f busy_s_after=%d last_s=%.1f" % (
        tag, j.get("error", 0), r["total_ios"], w["total_ios"],
        max(r["lat_ns"]["max"], w["lat_ns"]["max"]) / 1e6,
        (setup + t[0] / 1000.0) if t and setup >= 0 else -1, (t[0] / 1000.0) if t else -1,
        gap / 1000.0, gap_end / 1000.0, after, (t[-1] / 1000.0) if t else 0))
PY'

SELF_LOAD_S=200    # the kill at +20 s, the recovery budget, then a minute of I/O after it
TAKEOVER_LOAD_S=150  # started at the kill: the recovery budget, then 30 s of I/O after it
# The kill to P163-RECOVERY-COMPLETE, twice what it should take: DRBD notices
# within 2 x ping-int + ping-timeout (6.5 s), the handler excludes and
# disconnects (~1.2 s), the witness confirms and the heartbeat monitor declares
# the death (~2.5 s), certificate and election (~1.2 s), the slice replay
# (~4.7 s) and completion (~1.9 s): ~18 s.  Measured 17.0 s (0.90.59).
SELF_RECOVER_BUDGET=37
step_self_death_test() {
    local out t0 tk surv vict a1 a2 n i ssum vsum loads=() pids=() tags ep rel
    need_dual_primary
    need_mounted || die "self death test: MXFS is not mounted on both nodes (scripts/drbd_rig.sh mxfs)"
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    # participant 0, the survivor of every split, is the lower IPv4 address
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        surv=$N1; vict=$N2
    else
        surv=$N2; vict=$N1
    fi
    install_self_authority
    say "self death test: survivor $surv (participant 0, the lower DRBD address), victim $vict"
    for n in "$surv" "$vict"; do self_dyndbg "$n" narrow || die "self death test: cannot narrow the debug sites on $n"; done

    out=$(ssh_n "$surv" "mkdir -p $MNT/sdeath/s && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/sdeath/s/f\$i; done && sync -f $MNT && cd $MNT/sdeath/s && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    ssum=$(tail -1 <<<"$out")
    out=$(ssh_n "$vict" "mkdir -p $MNT/sdeath/v && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/sdeath/v/f\$i; done && sync -f $MNT && cd $MNT/sdeath/v && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    vsum=$(tail -1 <<<"$out")
    [ ${#ssum} = 32 ] && [ ${#vsum} = 32 ] || die "self death test: could not record checksums ($ssum / $vsum)"

    # VM disks, written through once (an installed guest's image): two made by
    # the survivor, three by the victim.  Which node masters each image's lock
    # is a hash of its ledger page, so the survivor loads four of them, its own
    # and two of the victim's, to have images mastered by both nodes; the
    # victim's VM runs on the fifth.
    out=$(ssh_n "$surv" "for i in 1 2; do fio --name=fill --filename=$MNT/sdeath/img-s\$i.raw --size=256M --bs=1M --rw=write --direct=1 --ioengine=psync --output=/dev/null >/dev/null 2>&1 || { echo FILL_FAIL s\$i; exit 1; }; done; echo FILL_OK" 120)
    grep -q FILL_OK <<<"$out" || die "self death test: images on $surv: $out"
    out=$(ssh_n "$vict" "for i in 1 2 3; do fio --name=fill --filename=$MNT/sdeath/img-v\$i.raw --size=256M --bs=1M --rw=write --direct=1 --ioengine=psync --output=/dev/null >/dev/null 2>&1 || { echo FILL_FAIL v\$i; exit 1; }; done; echo FILL_OK" 120)
    grep -q FILL_OK <<<"$out" || die "self death test: images on $vict: $out"
    out=$(ssh_n "$surv" "stat -c '%i %n' $MNT/sdeath/img-*.raw" 20)
    echo "$out" > "$EVID/sdeath_inodes"
    say "  images: $(tr '\n' ' ' <<<"$out" | sed "s#$MNT/sdeath/##g")"

    say "  loads: VMs on img-s1 img-s2 img-v1 img-v2 on $surv, on img-v3 on $vict (${SELF_LOAD_S}s each); destroying $vict at +20 s"
    for i in s1 s2 v1 v2; do
        ( ssh_n "$surv" "$(self_load_cmd "$MNT/sdeath/img-$i.raw" "$SELF_LOAD_S" "$i")" $((SELF_LOAD_S + SELF_RECOVER_BUDGET + 60)) > "$EVID/sdeath_load.$i" ) &
        pids+=($!)
    done
    ( ssh_n "$vict" "$(self_load_cmd "$MNT/sdeath/img-v3.raw" "$SELF_LOAD_S" v3)" $((SELF_LOAD_S + 30)) > "$EVID/sdeath_load.v3" ) &
    sleep 20
    ssh_n "$surv" "dmesg -C; echo '<5>mxfs-test: self-death kill $vict' > /dev/kmsg" 10 >/dev/null
    t0=$(date +%s)
    timeout 60 virsh -c qemu:///system destroy "$vict" >/dev/null 2>&1 || die "self death test: virsh destroy $vict failed"
    say "  $vict destroyed (a crash: no unmount, no warning)"
    # A VM started on the survivor inside the recovery window, on the image the
    # dead node's VM was writing (an HA restart, or VM 104 on the PVE pair):
    # the dead node still holds that inode's grants, so its first I/O waits for
    # the recovery to release them, and none of it may fail.
    ( ssh_n "$surv" "$(self_load_cmd "$MNT/sdeath/img-v3.raw" "$TAKEOVER_LOAD_S" t3)" $((TAKEOVER_LOAD_S + SELF_RECOVER_BUDGET + 60)) > "$EVID/sdeath_load.t3" ) &
    pids+=($!)
    say "  takeover load started on $surv on $vict's image img-v3 (${TAKEOVER_LOAD_S}s)"

    out=$(ssh_n "$surv" "
        for i in \$(seq 1 $SELF_RECOVER_BUDGET); do
            dmesg | grep -q 'P163-RECOVERY-COMPLETE' && break
            sleep 1
        done
        dmesg | grep -aoE 'P238-DRBD-FENCE-[A-Z-]+|P236-FENCE-CERTIFIED|P-DRBD-CAS-PEER-[A-Z-]+|P163-RECOVERY-COMPLETE|P239-DRBD-EXCL-LAPSED|P238-FENCE-[A-Z-]+|P-RBLK-[A-Z-]+|P240-[A-Z-]+' | sort | uniq -c | tr '\n' ' '; echo
        dmesg | grep -q 'P163-RECOVERY-COMPLETE' && echo RECOVERED || echo NOT_RECOVERED" $((SELF_RECOVER_BUDGET + 20)))
    tk=$(( $(date +%s) - t0 ))
    echo "$out" > "$EVID/sdeath_recovery"
    ssh_n "$surv" "dmesg | grep -aE 'P238-DRBD|P236-FENCE|P-DRBD|P163|P239|P238-FENCE|P-RBLK|P240|P912|P-LKWAIT|P958|P-ACQ-LADDER|P960|mxfs-drbd-fence|no longer responding|P232-FREPLAY|elected' | sed 's/^\\(\\[[ 0-9.]*\\]\\).*\\(mxfs[-: ]\\|XFS\\)/\\1 \\2/' | cut -c1-280" 20 > "$EVID/sdeath_kernlog"
    ssh_n "$surv" "tail -5 /var/lib/mxfs/drbd-fence.$RES 2>/dev/null; cat /var/lib/mxfs/drbd-inhibit.$RES.json 2>/dev/null | tr -d '\n'; echo; drbdadm cstate $RES; drbdadm dstate $RES" 20 > "$EVID/sdeath_authority"
    grep -q '^RECOVERED' <<<"$(tail -1 <<<"$out")" || die "self death test: $surv did not complete recovery in ${SELF_RECOVER_BUDGET}s: $(head -1 <<<"$out")"
    say "  $surv recovered $vict's slice in ${tk}s: $(head -1 <<<"$out" | cut -c1-220)"
    grep -q 'result=EXCLUDED .*agent=self participant=0' "$EVID/sdeath_authority" \
        || die "self death test: no EXCLUDED receipt from the built-in authority on $surv: $(head -3 "$EVID/sdeath_authority" | tr '\n' ' ')"
    grep -q 'P238-DRBD-FENCE-WITNESSED' "$EVID/sdeath_kernlog" || die "self death test: recovery completed without a DRBD witness"
    if grep -qE "$RBLK_REFUSED" "$EVID/sdeath_kernlog"; then
        die "self death test: $surv refused operations as RECOVERY_BLOCKED: $(grep -m2 -E "$RBLK_REFUSED" "$EVID/sdeath_kernlog" | cut -c1-200 | tr '\n' ' ')"
    fi

    wait "${pids[@]}"
    tags="s1 s2 v1 v2 t3"
    ssh_n "$surv" "set -- $tags; $SELF_LOAD_SUMMARY" 60 > "$EVID/sdeath_loads"
    i=0
    while read -r line; do
        say "    $surv ${line#LOAD }"
        case "$line" in
            "LOAD "*" error=0 "*) i=$((i + 1)) ;;
        esac
    done < <(grep -a '^LOAD ' "$EVID/sdeath_loads")
    [ "$i" = 5 ] || die "self death test: $((5 - i)) of the survivor's 5 VM loads (4 running through the death, 1 started on $vict's image at the kill) saw an I/O error or gave no result (evidence $EVID)"
    awk '/^LOAD / { for (f = 2; f <= NF; f++) if ($f ~ /^busy_s_after=/) { split($f, a, "="); if (a[2] + 0 < 20) bad = 1 } } END { exit bad }' "$EVID/sdeath_loads" \
        || die "self death test: a survivor load did not run on after its stall (busy_s_after < 20 s)"
    say "  every survivor VM load ran through the death with no I/O error and kept doing I/O after it; the load started on $vict's image at the kill did its first I/O at +$(sed -n 's/^LOAD t3 .* wait_s=\([0-9.-]*\) .*/\1/p' "$EVID/sdeath_loads") s"

    out=$(ssh_n "$surv" "cd $MNT/sdeath/s && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/sdeath/v && md5sum f* | sort -k2 | md5sum | cut -c1-32; touch $MNT/sdeath/after && rm $MNT/sdeath/after && echo FS_OK" 60)
    [ "$(sed -n 1p <<<"$out")" = "$ssum" ] || die "self death test: $surv's own files changed: $out"
    [ "$(sed -n 2p <<<"$out")" = "$vsum" ] || die "self death test: $vict's fsynced files are not intact on $surv: $out"
    grep -q FS_OK <<<"$out" || die "self death test: $surv cannot write after the recovery: $out"
    say "  every fsynced file of both nodes intact on $surv, which writes on"

    # The rejoin a PVE host goes through: the guard (the unit make install
    # enables) releases the dead node only on its own evidence, read over ssh
    # once the node is back: no MXFS superblock alive, DRBD not Primary.
    ep=$(sed -n 's/.*"episode": *"\([^"]*\)".*/\1/p' "$EVID/sdeath_authority" | head -1)
    [ -n "$ep" ] || die "self death test: no inhibit episode on $surv"
    ssh_n "$surv" "systemctl stop mxfs-rig-guard 2>/dev/null; systemd-run --unit=mxfs-rig-guard --collect /usr/sbin/mxfs-drbd-fence-self guard >/dev/null 2>&1 && echo GUARD_OK" 20 | grep -q GUARD_OK \
        || die "self death test: cannot start the guard on $surv"
    t0=$(date +%s)
    "$REPO/scripts/lab_power.sh" up "$vict" > "$EVID/sdeath_power" 2>&1 || die "self death test: $vict did not boot: $(tail -1 "$EVID/sdeath_power")"
    rel=$(ssh_n "$surv" "for i in \$(seq 1 60); do grep -qE 'result=RELEASED .*episode=$ep' /var/lib/mxfs/drbd-fence.$RES && { grep -E 'result=RELEASED .*episode=$ep' /var/lib/mxfs/drbd-fence.$RES | tail -1; exit 0; }; sleep 1; done; echo NOT_RELEASED" 75)
    echo "$rel" > "$EVID/sdeath_release"
    grep -q 'result=RELEASED' <<<"$rel" || die "self death test: the guard did not release $vict within 60 s of its boot"
    say "  guard released $vict $(( $(date +%s) - t0 ))s after it was started: ${rel##*result=RELEASED }"
    rejoin_node "$vict" "$surv"
    out=$(ssh_n "$vict" "cd $MNT/sdeath/s && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/sdeath/v && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    [ "$(sed -n 1p <<<"$out")" = "$ssum" ] && [ "$(sed -n 2p <<<"$out")" = "$vsum" ] \
        || die "self death test: the rejoined $vict reads different data: $out"
    say "  $vict rejoined and remounted in $(( $(date +%s) - t0 ))s, and reads both sets identically"
    ssh_n "$surv" "systemctl stop mxfs-rig-guard 2>/dev/null; echo" 20 >/dev/null

    self_dyndbg "$surv" all
    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    out=$(ssh_n "$surv" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/sdeath_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "self death test: chk_mxfs after the recovery: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "  cold chk_mxfs clean"
    install_fencing
    say "self death test: passed (the rig's node fence is configured again; MXFS left unmounted)"
}

# ── one node offline and back while its peer serves ─────────────────────────
# What a module upgrade on a PVE pair needs from an admin's maintenance: one
# node takes the volume offline on its own (clean unmount, DRBD demoted and
# taken down on that node only), reloads the module with no DRBD link up, and
# brings the volume back (DRBD up, resynced, promoted, mounted), while its peer
# stays Primary and mounted with VM-like loads running.  Nothing may be fenced:
# neither node restarts, neither node's authority records an exclusion, the
# peer's MXFS recovers nothing and shuts nothing down, the peer stays Primary
# throughout, and its loads see no I/O error.  It runs under the built-in
# authority, the PVE pair's setup.  The node taken offline defaults to
# participant 0, the one a lost link would leave standing: if its departure
# were taken for a split, the peer that stays is the one that would lose.
OFFLINE_LOAD_S=150   # 10 s before the cycle, the cycle's budget, 60 s after
# unmount ~5 s, demote and down ~2 s, rmmod ~2 s, load ~3 s, DRBD up and a
# resync of only what the loads changed ~10 s, promote and mount ~15 s: ~40 s
OFFLINE_CYCLE_BUDGET=80
# the ssh bounds of the two commands, from their own: offline's unmount
# (170 s) and two DRBD steps (30 s each); online's connect (30 s), a resync
# stalled 30 s, its promotion (60 s) and mount (300 s)
OFFLINE_ADMIN_OFF_S=230
OFFLINE_ADMIN_ON_S=420
OFFLINE_STALL_MAX_S=30   # a file operation stalled longer is a stability defect (data/release_policy.json)
OFFLINE_FENCE_TAGS='P238-DRBD-FENCE|P236-FENCE|P163-RECOVERY|P131-SELF-FENCE|P290-AUTH-CLOSED|P-WITHDRAW|P-SESSION-POISON|xfs_do_force_shutdown|Filesystem has been shut down|mxfs-drbd-fence'
step_offline_test() {
    local off=${1:-} stay a1 a2 out n i pids=() bad=0 t0 tc ssum osum stall
    need_dual_primary
    need_mounted || die "offline test: MXFS is not mounted on both nodes (scripts/drbd_rig.sh mxfs)"
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    if [ -z "$off" ]; then
        if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
            off=$N1
        else
            off=$N2
        fi
    fi
    case "$off" in
        "$N1") stay=$N2 ;;
        "$N2") stay=$N1 ;;
        *) die "offline test: $off is not $N1 or $N2" ;;
    esac
    install_self_authority
    say "offline test: $off takes the volume offline, reloads mxfs and comes back; $stay stays Primary and mounted under VM loads"
    for n in "$stay" "$off"; do self_dyndbg "$n" narrow || die "offline test: cannot narrow the debug sites on $n"; done

    out=$(ssh_n "$stay" "mkdir -p $MNT/offline/s && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/offline/s/f\$i; done && sync -f $MNT && cd $MNT/offline/s && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    ssum=$(tail -1 <<<"$out")
    out=$(ssh_n "$off" "mkdir -p $MNT/offline/o && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/offline/o/f\$i; done && sync -f $MNT && cd $MNT/offline/o && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    osum=$(tail -1 <<<"$out")
    [ ${#ssum} = 32 ] && [ ${#osum} = 32 ] || die "offline test: could not record checksums ($ssum / $osum)"
    out=$(ssh_n "$stay" "for i in 1 2; do fio --name=fill --filename=$MNT/offline/img-\$i.raw --size=256M --bs=1M --rw=write --direct=1 --ioengine=psync --output=/dev/null >/dev/null 2>&1 || { echo FILL_FAIL \$i; exit 1; }; done; echo FILL_OK" 120)
    grep -q FILL_OK <<<"$out" || die "offline test: images on $stay: $out"

    # Each node's state before: its boot (a restart changes it), its authority's
    # record (an exclusion or a release appends to it) and its DRBD role.
    for n in "$stay" "$off"; do
        ssh_n "$n" "echo boot_id=\$(cat /proc/sys/kernel/random/boot_id) fence_lines=\$(cat /var/lib/mxfs/drbd-fence.$RES 2>/dev/null | wc -l) role=\$(drbdadm role $RES); echo '<5>mxfs-test: offline-test start $off' > /dev/kmsg" 20 > "$EVID/offline_before.$n"
        grep -qE '^boot_id=[0-9a-f-]{36} fence_lines=[0-9]+ role=Primary/Primary$' "$EVID/offline_before.$n" \
            || die "offline test: cannot read $n's state before: $(cat "$EVID/offline_before.$n")"
    done
    # The peer's DRBD state every second: proof the departure was seen, and
    # that the peer stayed Primary through it.
    ( ssh_n "$stay" "for i in \$(seq 1 $OFFLINE_LOAD_S); do echo \"\$(date +%s) \$(drbdadm role $RES) \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\"; sleep 1; done" $((OFFLINE_LOAD_S + 30)) > "$EVID/offline_watch" ) &
    pids+=($!)
    for i in o1 o2; do
        ( ssh_n "$stay" "$(self_load_cmd "$MNT/offline/img-${i#o}.raw" "$OFFLINE_LOAD_S" "$i")" $((OFFLINE_LOAD_S + 60)) > "$EVID/offline_load.$i" ) &
        pids+=($!)
    done
    say "  VM loads on img-1 img-2 on $stay (${OFFLINE_LOAD_S}s); $off goes offline at +10 s"
    sleep 10

    # The admin's maintenance, as a user runs it: mxfs_admin offline, the
    # module reloaded, mxfs_admin online.  Only the rig's own parts differ: its
    # boot unit is stopped (a user's node has mxfs-drbd@, which offline stops
    # itself), and the module is this tree's, loaded by load_mxfs_node where a
    # user's node runs modprobe.
    t0=$(date +%s)
    ssh_n "$off" "systemctl stop mxfs-rig-boot 2>/dev/null; $NODE_REPO/tools/mxfs_admin offline $DRBD_DEV 2>&1; echo ADMIN_RC=\$?; echo MARKERS \$(ls /var/lib/mxfs/offline 2>/dev/null)" $((OFFLINE_ADMIN_OFF_S + 10)) > "$EVID/offline_admin_off.$off"
    sed 's/^/    /' "$EVID/offline_admin_off.$off"
    grep -q '^ADMIN_RC=0$' "$EVID/offline_admin_off.$off" || die "offline test: mxfs_admin offline failed on $off"
    grep -qE '^MARKERS [0-9a-f-]{36}$' "$EVID/offline_admin_off.$off" || die "offline test: no offline marker on $off"
    grep -q '^mxfs can be reloaded on this node now' "$EVID/offline_admin_off.$off" || die "offline test: mxfs_admin offline did not clear $off for a reload"
    out=$(ssh_n "$off" "rmmod mxfs && echo RMMOD_OK" 30)
    grep -q RMMOD_OK <<<"$out" || die "offline test: rmmod on $off: $out"
    say "  $off offline and mxfs unloaded ($(( $(date +%s) - t0 ))s)"
    load_mxfs_node "$off" "$DRBD_DEV"
    # the load turns every debug site on again, which would roll the start mark out of the ring
    self_dyndbg "$off" narrow || die "offline test: cannot narrow the debug sites on $off after the reload"
    ssh_n "$off" "$NODE_REPO/tools/mxfs_admin online $DRBD_DEV 2>&1; echo ADMIN_RC=\$?; echo MARKERS \$(ls /var/lib/mxfs/offline 2>/dev/null)" $((OFFLINE_ADMIN_ON_S + 10)) > "$EVID/offline_admin_on.$off"
    sed 's/^/    /' "$EVID/offline_admin_on.$off"
    grep -q '^ADMIN_RC=0$' "$EVID/offline_admin_on.$off" || die "offline test: mxfs_admin online failed on $off"
    # echo prints a bare MARKERS when the directory is empty
    grep -qx 'MARKERS' "$EVID/offline_admin_on.$off" || die "offline test: the offline marker is still on $off after online"
    tc=$(( $(date +%s) - t0 ))
    say "  $off back: module reloaded, DRBD resynced and Primary/Primary, MXFS mounted (${tc}s, budget ${OFFLINE_CYCLE_BUDGET}s)"

    wait "${pids[@]}"
    for n in "$stay" "$off"; do
        ssh_n "$n" "echo boot_id=\$(cat /proc/sys/kernel/random/boot_id) fence_lines=\$(cat /var/lib/mxfs/drbd-fence.$RES 2>/dev/null | wc -l) role=\$(drbdadm role $RES)" 20 > "$EVID/offline_after.$n"
        # a ring that rolled past the start mark reads as no lines at all: say so
        ssh_n "$n" "dmesg | grep -q 'mxfs-test: offline-test start' || echo 'MARK_LOST: the kernel ring no longer holds the start mark'; dmesg | sed -n '/mxfs-test: offline-test start/,\$p' | grep -aE '$OFFLINE_FENCE_TAGS' | cut -c1-240" 30 > "$EVID/offline_kmsg.$n"
        ssh_n "$n" "tail -n +\$(( $(sed -n 's/.*fence_lines=\([0-9]*\).*/\1/p' "$EVID/offline_before.$n") + 1 )) /var/lib/mxfs/drbd-fence.$RES 2>/dev/null" 20 > "$EVID/offline_authority.$n"
    done
    ssh_n "$stay" "set -- o1 o2; $SELF_LOAD_SUMMARY" 60 > "$EVID/offline_loads"

    # Verdicts, every one reported before the run is judged.
    offline_fail() { say "  FAIL: $*"; bad=$((bad + 1)); }
    for n in "$stay" "$off"; do
        [ "$(sed -n 's/^boot_id=\([^ ]*\).*/\1/p' "$EVID/offline_before.$n")" = "$(sed -n 's/^boot_id=\([^ ]*\).*/\1/p' "$EVID/offline_after.$n")" ] \
            || offline_fail "$n restarted (boot_id changed)"
        [ -s "$EVID/offline_authority.$n" ] && offline_fail "$n's authority recorded: $(tr '\n' ' ' < "$EVID/offline_authority.$n" | cut -c1-240)"
        [ -s "$EVID/offline_kmsg.$n" ] && offline_fail "$n logged fence/recovery/shutdown lines: $(head -3 "$EVID/offline_kmsg.$n" | tr '\n' ' ' | cut -c1-300)"
        grep -q 'role=Primary/Primary$' "$EVID/offline_after.$n" || offline_fail "$n is not Primary/Primary after: $(cat "$EVID/offline_after.$n")"
    done
    [ -s "$EVID/offline_watch" ] || offline_fail "no DRBD watch samples from $stay"
    awk '$2 != "Primary/Secondary" && $2 != "Primary/Unknown" && $2 != "Primary/Primary" { bad = 1 } END { exit bad }' "$EVID/offline_watch" \
        || offline_fail "$stay left Primary during the cycle: $(awk '$2 !~ /^Primary\// { print; exit }' "$EVID/offline_watch")"
    # the departure must have been seen, or the test measured nothing
    grep -qv ' Connected ' "$EVID/offline_watch" || offline_fail "$stay's DRBD never saw $off leave: the cycle was not exercised"
    say "  $stay DRBD during the cycle: $(awk '{ s = $2 " " $3 " " $4; if (s != last) { printf "%s%s", sep, s; sep = " -> " } last = s }' "$EVID/offline_watch")"
    i=0
    while read -r line; do
        say "    $stay ${line#LOAD }"
        case "$line" in "LOAD "*" error=0 "*) i=$((i + 1)) ;; esac
        stall=$(sed -n 's/.* stall_s=\([0-9.]*\) .*/\1/p' <<<"$line")
        awk -v s="${stall:-0}" -v m="$OFFLINE_STALL_MAX_S" 'BEGIN { exit !(s >= m) }' && offline_fail "a load on $stay stalled ${stall}s (>= ${OFFLINE_STALL_MAX_S}s)"
    done < <(grep -a '^LOAD ' "$EVID/offline_loads")
    [ "$i" = 2 ] || offline_fail "$((2 - i)) of $stay's 2 VM loads saw an I/O error or gave no result"
    [ "$tc" -le "$OFFLINE_CYCLE_BUDGET" ] || offline_fail "the offline/online cycle took ${tc}s, over its ${OFFLINE_CYCLE_BUDGET}s budget"
    for n in "$stay" "$off"; do
        out=$(ssh_n "$n" "cd $MNT/offline/s && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/offline/o && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
        [ "$(sed -n 1p <<<"$out")" = "$ssum" ] && [ "$(sed -n 2p <<<"$out")" = "$osum" ] || offline_fail "$n reads different data after the cycle: $out"
    done
    need_mounted || offline_fail "MXFS is not mounted on both nodes after the cycle"

    for n in "$stay" "$off"; do self_dyndbg "$n" all; done
    install_fencing
    [ "$bad" = 0 ] || die "offline test: $bad check(s) failed (evidence $EVID)"
    say "offline test: passed: $off went offline, reloaded mxfs and came back in ${tc}s with nothing fenced; $stay served throughout (the rig's node fence is configured again; MXFS left mounted)"
}

# ── the built-in authority deciding by a vote (authority=quorum) ────────────
# docs/quorum-takeover.md: corosync's votequorum with a QDevice (qnetd on
# QUORUM_QNETD, ffsplit) decides a lost link instead of the fixed tie-break,
# so participant 1 can take the pair when participant 0 is the one that died.
# quorum_setup makes the two nodes a corosync cluster of their own, with
# corosync node id 1 given to participant 1: ffsplit's tie-break keeps the
# vote with the lower node id, so in a split the vote and the fixed tie-break
# pick different winners, and a vote the authority did not obey shows.
#
#   death     participant 0 is destroyed with MXFS mounted: participant 1 must
#             win the vote, exclude it, recover its slice and keep every
#             fsynced file
#   split     every packet between the two is dropped on participant 0, both
#             still reaching qnetd: participant 1 (node id 1) holds the vote
#             and wins; participant 0 loses, keeps its I/O frozen and restarts
#   noqnetd   qnetd is dropped on both, then participant 0 is destroyed:
#             participant 1 holds 1 of 3 votes and must lose and wait
#   linkonly  only the DRBD port is dropped, on participant 1; corosync still
#             sees both, so neither is quorate without the other, and after
#             QUORUM_SETTLE_S the fixed tie-break decides: participant 0 wins
#
# Then the loser is released by the winner's guard, rejoins, and reads what
# the winner reads; a cold chk_mxfs closes it.  The rig's node fence is put
# back and corosync stopped afterwards.
QUORUM_QNETD=${QUORUM_QNETD:-192.168.1.5}
# kill to P163-RECOVERY-COMPLETE: the self death's 18 s, with the handler's
# vote in place of the tie-break (corosync's new membership 6.6 s, measured,
# alongside DRBD's 6.5 s notice, then the verdict held 2 s): ~21 s, twice that
QUORUM_RECOVER_BUDGET=42
# linkonly: DRBD's notice, the authority's 45 s settle (QUORUM_SETTLE_S in
# tools/mxfs_drbd_fence_self.py) and the rest of the self death's 18 s: ~63 s
QUORUM_LINKONLY_BUDGET=126
install_quorum_authority() {  # <participant 1> <participant 0>
    local n out
    TIEBREAK_MODARGS=""
    both thirdvote "[ -w /sys/module/mxfs/parameters/drbd_third_vote ] && echo 1 > /sys/module/mxfs/parameters/drbd_third_vote; echo THIRDVOTE_OK" 15
    "$REPO/scripts/quorum_setup.sh" "mxfs-drbd-$1-$2" "$QUORUM_QNETD" "$1=$(lab_addr "$1")" "$2=$(lab_addr "$2")" > "$EVID/quorum_setup" 2>&1 \
        || die "quorum setup: $(tail -2 "$EVID/quorum_setup" | tr '\n' ' ')"
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "grep -v '^authority=' /etc/mxfs/drbd-fence.conf > /etc/mxfs/drbd-fence.conf.new; echo authority=quorum >> /etc/mxfs/drbd-fence.conf.new; mv /etc/mxfs/drbd-fence.conf.new /etc/mxfs/drbd-fence.conf; cat /etc/mxfs/drbd-fence.conf | tr '\n' ' '; /usr/sbin/mxfs_quorumd vote | tr '\n' ' '" 30)
        echo "$out" > "$EVID/quorum_conf.$n"
        grep -q 'agent=self authority=quorum' <<<"$out" && grep -q 'QUORATE=1' <<<"$out" && grep -q 'QDEVICE=1' <<<"$out" \
            || die "quorum authority on $n: $out"
    done
    say "  built-in authority deciding by the vote (authority=quorum) on both; corosync node id 1 is $1"
}
remove_quorum_authority() {
    both quorumoff "systemctl disable -q --now mxfs-quorumd corosync-qdevice corosync 2>/dev/null; sed -i '/^authority=/d' /etc/mxfs/drbd-fence.conf 2>/dev/null; echo QUORUM_OFF" 60
}
step_quorum_test() {
    local how=$1 a1 a2 p0 p1 surv vict cut out t0 tk ssum vsum budget ep rel verdict vb0 sb0 b i
    case "$how" in death|split|linkonly|noqnetd) ;; *) die "quorum-test <death|split|linkonly|noqnetd>" ;; esac
    need_dual_primary
    need_mounted || die "quorum test: MXFS is not mounted on both nodes (scripts/drbd_rig.sh mxfs)"
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        p0=$N1; p1=$N2
    else
        p0=$N2; p1=$N1
    fi
    case "$how" in
        death)    surv=$p1; vict=$p0; verdict=win; budget=$QUORUM_RECOVER_BUDGET ;;
        split)    surv=$p1; vict=$p0; verdict=win; budget=$QUORUM_RECOVER_BUDGET ;;
        linkonly) surv=$p0; vict=$p1; verdict=tiebreak; budget=$QUORUM_LINKONLY_BUDGET ;;
        # the vote denied to the survivor: it must lose and wait, as without a vote
        noqnetd)  surv=$p1; vict=$p0; verdict=lose; budget=$QUORUM_RECOVER_BUDGET ;;
    esac
    install_self_authority
    install_quorum_authority "$p1" "$p0"
    say "quorum test ($how): participant 0 $p0, participant 1 $p1; expected winner $surv (verdict $verdict), loser $vict"
    for n in "$surv" "$vict"; do self_dyndbg "$n" narrow || die "quorum test: cannot narrow the debug sites on $n"; done
    out=$(ssh_n "$surv" "mkdir -p $MNT/qtest/s && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/qtest/s/f\$i; done && sync -f $MNT && cd $MNT/qtest/s && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    ssum=$(tail -1 <<<"$out")
    out=$(ssh_n "$vict" "mkdir -p $MNT/qtest/v && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/qtest/v/f\$i; done && sync -f $MNT && cd $MNT/qtest/v && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    vsum=$(tail -1 <<<"$out")
    [ ${#ssum} = 32 ] && [ ${#vsum} = 32 ] || die "quorum test: could not record checksums ($ssum / $vsum)"
    ssh_n "$surv" "dmesg -C; echo '<5>mxfs-test: quorum-test $how' > /dev/kmsg" 10 >/dev/null
    vb0=$(ssh_n "$vict" "cat /proc/sys/kernel/random/boot_id" 10)
    sb0=$(ssh_n "$surv" "cat /proc/sys/kernel/random/boot_id" 10)
    [ ${#vb0} = 36 ] || die "quorum test ($how): no boot id from $vict: $vb0"
    t0=$(date +%s)
    case "$how" in
        death)
            timeout 60 virsh -c qemu:///system destroy "$vict" >/dev/null 2>&1 || die "quorum test: virsh destroy $vict failed"
            say "  $vict (participant 0) destroyed" ;;
        noqnetd)
            both qcut "nft add table inet qtest && nft add chain inet qtest in '{ type filter hook input priority -300; }' && nft add chain inet qtest out '{ type filter hook output priority -300; }' && nft add rule inet qtest in ip saddr $QUORUM_QNETD drop && nft add rule inet qtest out ip daddr $QUORUM_QNETD drop && echo QCUT" 15
            for n in "${NODES[@]}"; do grep -q QCUT "$EVID/qcut.$n" || die "quorum test (noqnetd): could not cut qnetd on $n"; done
            # the pair still holds 2 of 3 votes: let the QDevice's loss settle
            sleep 15
            out=$(ssh_n "$surv" "/usr/sbin/mxfs_quorumd vote | tr '\n' ' '" 15)
            grep -q 'QUORATE=1' <<<"$out" && grep -q 'QDEVICE=0' <<<"$out" || die "quorum test (noqnetd): $surv is not quorate without its QDevice: $out"
            timeout 60 virsh -c qemu:///system destroy "$vict" >/dev/null 2>&1 || die "quorum test: virsh destroy $vict failed"
            say "  qnetd unreachable from both ($out); $vict (participant 0) destroyed" ;;
        split)
            cut="nft add table inet qtest && nft add chain inet qtest in '{ type filter hook input priority -300; }' && nft add chain inet qtest out '{ type filter hook output priority -300; }' && nft add rule inet qtest in ip saddr $(lab_addr "$surv") drop && nft add rule inet qtest out ip daddr $(lab_addr "$surv") drop && echo CUT"
            ssh_n "$vict" "$cut" 15 | grep -q CUT || die "quorum test: could not cut $vict from $surv"
            say "  every packet between $vict and $surv dropped on $vict; both reach qnetd" ;;
        linkonly)
            ssh_n "$vict" "iptables -I INPUT -p tcp --dport $DRBD_PORT -j DROP; iptables -I INPUT -p tcp --sport $DRBD_PORT -j DROP; echo CUT" 15 | grep -q CUT \
                || die "quorum test: could not cut the DRBD link on $vict"
            say "  the DRBD port dropped on $vict; corosync untouched" ;;
    esac
    out=$(ssh_n "$surv" "
        for i in \$(seq 1 $budget); do
            dmesg | grep -q 'P163-RECOVERY-COMPLETE' && break
            sleep 1
        done
        dmesg | grep -q 'P163-RECOVERY-COMPLETE' && echo RECOVERED || echo NOT_RECOVERED" $((budget + 20)))
    tk=$(( $(date +%s) - t0 ))
    if [ "$how" = noqnetd ]; then
        # no takeover: the survivor's handler loses, keeps its I/O frozen and,
        # with MXFS mounted, restarts; it must hold no exclusion of the dead node
        for i in $(seq 1 60); do
            out=$(ssh_n "$surv" "cat /proc/sys/kernel/random/boot_id; awk '\$1 + 0 >= $t0' /var/lib/mxfs/drbd-fence.$RES 2>/dev/null | grep 'result=QUORUM_\|result=EXCLUDED'; ls /var/lib/mxfs/drbd-inhibit.$RES.json 2>/dev/null || echo NO_INHIBIT" 15)
            b=$(head -1 <<<"$out")
            [ ${#b} = 36 ] && [ "$b" != "$sb0" ] && break
            sleep 3
        done
        echo "$out" > "$EVID/qtest_noqnetd"
        grep -q RECOVERED <<<"$(ssh_n "$surv" "dmesg | grep -q P163-RECOVERY-COMPLETE && echo RECOVERED" 10)" && die "quorum test (noqnetd): $surv recovered without the vote"
        grep -q 'result=QUORUM_LOSE ' <<<"$out" || die "quorum test (noqnetd): $surv's record has no QUORUM_LOSE: $out"
        grep -q 'result=EXCLUDED ' <<<"$out" && die "quorum test (noqnetd): $surv excluded its peer without the vote: $out"
        grep -q NO_INHIBIT <<<"$out" || die "quorum test (noqnetd): $surv holds an exclusion: $out"
        [ ${#b} = 36 ] && [ "$b" != "$sb0" ] || die "quorum test (noqnetd): $surv did not restart after losing (boot $sb0, now '${b:-no answer}')"
        say "  $surv lost the vote ($(grep -o 'result=QUORUM_LOSE .*' <<<"$out" | cut -c1-140)), excluded nothing, restarted (boot $sb0 -> $b)"
        "$REPO/scripts/lab_power.sh" up "$vict" > "$EVID/qtest_power" 2>&1 || die "quorum test (noqnetd): $vict did not boot"
        remove_quorum_authority
        install_fencing
        say "quorum test (noqnetd): passed -- no takeover without the vote; the pair is left down (scripts/drbd_rig.sh down, then up)"
        return 0
    fi
    ssh_n "$surv" "dmesg | grep -aE 'P238-DRBD|P236-FENCE|P-DRBD|P163|P239|P238-FENCE|P-RBLK|P240|mxfs-drbd-fence|elected' | cut -c1-280" 20 > "$EVID/qtest_kernlog"
    # only this run's records: the record outlives runs, and a stale line would
    # satisfy every verdict grep below
    ssh_n "$surv" "awk '\$1 + 0 >= $t0' /var/lib/mxfs/drbd-fence.$RES 2>/dev/null; cat /var/lib/mxfs/drbd-inhibit.$RES.json 2>/dev/null | tr -d '\n'; echo; drbdadm cstate $RES; drbdadm dstate $RES" 20 > "$EVID/qtest_authority"
    grep -q '^RECOVERED' <<<"$out" || die "quorum test ($how): $surv did not complete recovery in ${budget}s"
    say "  $surv recovered $vict's slice ${tk}s after the $how (budget ${budget}s)"
    grep -q "result=QUORUM_${verdict^^} " "$EVID/qtest_authority" \
        || die "quorum test ($how): no QUORUM_${verdict^^} verdict on $surv: $(head -4 "$EVID/qtest_authority" | cut -c1-200 | tr '\n' ' ')"
    grep -q "result=EXCLUDED .*authority=quorum verdict=$verdict" "$EVID/qtest_authority" \
        || die "quorum test ($how): no EXCLUDED receipt under the vote on $surv"
    grep -q 'P238-DRBD-FENCE-WITNESSED' "$EVID/qtest_kernlog" || die "quorum test ($how): recovery completed without a DRBD witness"
    if grep -qE "$RBLK_REFUSED" "$EVID/qtest_kernlog"; then
        die "quorum test ($how): $surv refused operations as RECOVERY_BLOCKED"
    fi
    say "  $surv: $(grep -m1 "result=QUORUM_" "$EVID/qtest_authority" | sed 's/.* result=//' | cut -c1-200)"
    if [ "$how" != death ]; then
        # the loser: its handler lost, its I/O froze, and with MXFS mounted it
        # restarted itself; it must hold no exclusion of the winner
        # by its boot id: a boot time printed by the guest and read on this
        # host crosses a timezone and proves nothing
        for i in $(seq 1 60); do
            out=$(ssh_n "$vict" "cat /proc/sys/kernel/random/boot_id; awk '\$1 + 0 >= $t0' /var/lib/mxfs/drbd-fence.$RES 2>/dev/null | grep 'result=QUORUM_\|result=TIEBREAK_LOST\|result=EXCLUDED'; ls /var/lib/mxfs/drbd-inhibit.$RES.json 2>/dev/null || echo NO_INHIBIT" 15)
            b=$(head -1 <<<"$out")
            [ ${#b} = 36 ] && [ "$b" != "$vb0" ] && break
            sleep 3
        done
        echo "$out" > "$EVID/qtest_loser"
        [ ${#b} = 36 ] && [ "$b" != "$vb0" ] || die "quorum test ($how): $vict did not restart after losing (boot $vb0, now '${b:-no answer}')"
        grep -q NO_INHIBIT <<<"$out" || die "quorum test ($how): the loser $vict holds an exclusion too: $out"
        case "$how" in
            split)    grep -q 'result=QUORUM_LOSE ' <<<"$out" || die "quorum test (split): $vict's record has no QUORUM_LOSE: $out" ;;
            linkonly) grep -q 'result=TIEBREAK_LOST ' <<<"$out" || die "quorum test (linkonly): $vict's record has no TIEBREAK_LOST: $out" ;;
        esac
        say "  $vict lost, restarted itself (boot $vb0 -> $b) and holds no exclusion"
    fi
    out=$(ssh_n "$surv" "cd $MNT/qtest/s && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/qtest/v && md5sum f* | sort -k2 | md5sum | cut -c1-32; touch $MNT/qtest/after && rm $MNT/qtest/after && echo FS_OK" 60)
    [ "$(sed -n 1p <<<"$out")" = "$ssum" ] || die "quorum test ($how): $surv's own files changed: $out"
    [ "$(sed -n 2p <<<"$out")" = "$vsum" ] || die "quorum test ($how): $vict's fsynced files are not intact on $surv: $out"
    grep -q FS_OK <<<"$out" || die "quorum test ($how): $surv cannot write after the recovery: $out"
    say "  every fsynced file of both nodes intact on $surv, which writes on"

    ep=$(sed -n 's/.*"episode": *"\([^"]*\)".*/\1/p' "$EVID/qtest_authority" | head -1)
    [ -n "$ep" ] || die "quorum test ($how): no inhibit episode on $surv"
    ssh_n "$surv" "systemctl stop mxfs-rig-guard 2>/dev/null; systemd-run --unit=mxfs-rig-guard --collect /usr/sbin/mxfs-drbd-fence-self guard >/dev/null 2>&1 && echo GUARD_OK" 20 | grep -q GUARD_OK \
        || die "quorum test ($how): cannot start the guard on $surv"
    t0=$(date +%s)
    [ "$how" = death ] && { "$REPO/scripts/lab_power.sh" up "$vict" > "$EVID/qtest_power" 2>&1 || die "quorum test: $vict did not boot"; }
    rel=$(ssh_n "$surv" "for i in \$(seq 1 90); do grep -qE 'result=RELEASED .*episode=$ep' /var/lib/mxfs/drbd-fence.$RES && { grep -E 'result=RELEASED .*episode=$ep' /var/lib/mxfs/drbd-fence.$RES | tail -1; exit 0; }; sleep 1; done; echo NOT_RELEASED" 105)
    echo "$rel" > "$EVID/qtest_release"
    grep -q 'result=RELEASED' <<<"$rel" || die "quorum test ($how): the guard did not release $vict within 90 s"
    say "  guard released $vict $(( $(date +%s) - t0 ))s after it was started"
    rejoin_node "$vict" "$surv"
    out=$(ssh_n "$vict" "cd $MNT/qtest/s && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/qtest/v && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    [ "$(sed -n 1p <<<"$out")" = "$ssum" ] && [ "$(sed -n 2p <<<"$out")" = "$vsum" ] \
        || die "quorum test ($how): the rejoined $vict reads different data: $out"
    say "  $vict rejoined and reads both sets identically"
    ssh_n "$surv" "systemctl stop mxfs-rig-guard 2>/dev/null; echo" 20 >/dev/null
    self_dyndbg "$surv" all
    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    out=$(ssh_n "$surv" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/qtest_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "quorum test ($how): chk_mxfs after the recovery: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "  cold chk_mxfs clean"
    remove_quorum_authority
    install_fencing
    say "quorum test ($how): passed (node fence configured again, corosync stopped; MXFS left unmounted)"
}

# ── several resources on one pair ──────────────────────────────────────────
# A Proxmox pair commonly carries more than one MXFS resource (the physical
# pair runs three: one on a loop-backed image, one on each spare disk).  The
# built-in authority excludes a dead peer once per resource, each under its
# own episode, and each resource's MXFS must recover the dead node on its own
# resource's evidence.  With one resource a per-host answer and a per-resource
# one cannot be told apart: in 0.90.120 the authority answered `status` per
# host, and on the nested pair the second resource never recovered.
#
# multi-death-test builds DRBD_RIG_RESOURCES resources on the pair under the
# built-in authority, each on a pool LUN of its own on each node
# (tools/lun_pool.sh alloc --also), mounts MXFS on every one, and destroys the
# higher-addressed node with every mount written to and a writer running on
# each.  Every resource must exclude it under an episode of its own, witness
# that episode, finish its recovery and take fsynced writes again with every
# fsynced file intact; the guard must then release the node on each
# resource's own evidence, and the node must rejoin every resource and read
# what the survivor reads.  A cold chk_mxfs of every filesystem closes it.
#
# Resource k (1..N): mxfs, mxfs2, ...; /dev/drbd<k-1>; port 7789+k-1;
# /mnt/shared, /mnt/shared2, ...  Each replicates only the first
# DRBD_RIG_MULTI_SIZE (default 4G) of its LUNs, so the pair needs N small
# initial syncs rather than N of 20 GiB.  The pair is left with every resource
# down, the extra resources' files removed, and the node fence configured
# again; the LUNs stay bound until a later `up` rebinds the nodes.
MULTI_N=${DRBD_RIG_RESOURCES:-3}
MULTI_SIZE=${DRBD_RIG_MULTI_SIZE:-4G}
# a mount on the network transport joining a mounted peer waits up to one BAST
# period (~10 s, D-ON-THE-TCP-TRANSPORT-A-NODE-MOUNTING-WHILE-ITS); a first
# mount 2.7 s (TIMEOUT_BUDGETS.md)
MULTI_MOUNT_BOUND=25
mres() { if [ "$1" = 1 ]; then echo "$RES"; else echo "$RES$1"; fi; }
mmnt() { if [ "$1" = 1 ]; then echo "$MNT"; else echo "$MNT$1"; fi; }
mdev() { echo "/dev/drbd$(( $1 - 1 ))"; }
mport() { echo $(( DRBD_PORT + $1 - 1 )); }
mall() { local k; for k in $(seq 1 "$MULTI_N"); do echo -n "$($1 "$k") "; done; }
declare -A MLUN   # [<node>.<k>]: the guest path of that node's LUN for resource k

# Every MXFS mount down, the module out, every DRBD resource down, and the
# files of a previous run's extra resources gone.
MULTI_STOP=$NODE_UNMOUNT'
    if lsmod | grep -q "^drbd "; then timeout 60 drbdadm down all >/dev/null 2>&1; fi
    if grep -E "^ *[0-9]+: cs:" /proc/drbd 2>/dev/null | grep -qv Unconfigured; then
        echo "STOP_FAIL DRBD minors still configured: $(grep -E "^ *[0-9]+: cs:" /proc/drbd | tr "\n" " ")"; exit 1
    fi
    for k in 2 3 4 5 6 7 8 9; do rm -f /etc/drbd.d/'"$RES"'$k.res; done
    # The authority state of an earlier run: its isolation, inhibits and
    # receipts.  A receipt left over would satisfy this run'"'"'s check of its own.
    for t in $(nft list tables 2>/dev/null | sed -n "s/^table inet \(mxfs_fence_.*\)/\1/p"); do nft delete table inet "$t"; done
    rm -f /var/lib/mxfs/drbd-inhibit.*.json /var/lib/mxfs/drbd-fence.*
    echo STOP_OK'

hold_multi_luns() {  # one holder per node, owning every LUN of that node
    local n h k line
    for n in "${NODES[@]}"; do
        ( for fd in "${LOCK_FDS[@]}"; do exec {fd}>&-; done; exec tail --pid=$$ -f /dev/null ) >/dev/null 2>&1 &
        h=$!
        HOLDERS+=("$h")
        for k in $(seq 1 "$MULTI_N"); do
            # the first binds the node afresh (out of every other target); the
            # rest are bound beside it
            line=$("$POOL" alloc $([ "$k" -gt 1 ] && echo --also) --owner "$h" \
                       --what "drbd_rig multi $CONFIG $n $(mres "$k")" "$n") \
                || die "no pool LUN for $n $(mres "$k") (tools/lun_pool.sh status)"
            echo "$line" >> "$EVID/luns"
            MLUN[$n.$k]=$(sed -n 's/.* dev=\([^ ]*\).*/\1/p' <<<"$line")
            [ -n "${MLUN[$n.$k]}" ] || die "unusable allocation for $n: $line"
            say "  $n $(mres "$k"): lun$(sed -n 's/.* id=\([^ ]*\).*/\1/p' <<<"$line") ${MLUN[$n.$k]}"
        done
    done
    HELD=1
}

multi_up() {  # N resources, created, connected, synced and Primary/Primary
    local k n res files="" out rl gib sb
    rl=$(mall mres)
    files=""
    for k in $(seq 1 "$MULTI_N"); do
        res=$(drbd_res "$(mres "$k")" $((k - 1)) "$(mport "$k")" "${MLUN[$N1.$k]}" "${MLUN[$N2.$k]}" "$MULTI_SIZE")
        echo "$res" > "$EVID/$(mres "$k").res"
        files+="echo '$(base64 -w0 <<<"$res")' | base64 -d > /etc/drbd.d/$(mres "$k").res
"
    done
    both install "$DRBD_INSTALL" "$APT_BUDGET"
    for n in "${NODES[@]}"; do
        grep -aq '^INSTALL_OK' "$EVID/install.$n" || die "$n: $(tail -1 "$EVID/install.$n")"
    done
    # create-md takes ~3 s a resource; twice that
    both createmd "$files
        drbdadm sh-nop >/dev/null 2>&1 || { echo \"MD_FAIL config: \$(drbdadm sh-nop 2>&1 | tail -1)\"; exit 1; }
        for r in $rl; do
            ll=\$(drbdadm sh-ll-dev \$r 2>/dev/null)
            [ -b \"\$ll\" ] || { echo \"MD_FAIL \$r: no backing disk: \$ll\"; exit 1; }
            sg_persist --out --register-ignore --param-sark=0x5eed \"\$ll\" >/dev/null 2>&1
            sg_persist --out --clear --param-rk=0x5eed \"\$ll\" >/dev/null 2>&1
            sg_persist --in -r -d \"\$ll\" 2>&1 | grep -q 'NO reservation held' \
                || { echo \"MD_FAIL \$r: a SCSI reservation on \$ll could not be cleared\"; exit 1; }
            drbdadm -- --force create-md \$r </dev/null >/tmp/drbd_rig_md.log 2>&1 \
                || { echo \"MD_FAIL \$r: \$(tail -1 /tmp/drbd_rig_md.log)\"; exit 1; }
            drbdadm up \$r >/tmp/drbd_rig_up.log 2>&1 || { echo \"MD_FAIL \$r up: \$(tail -1 /tmp/drbd_rig_up.log)\"; exit 1; }
        done
        echo MD_OK" $((6 * MULTI_N + 30))
    for n in "${NODES[@]}"; do
        grep -aq '^MD_OK' "$EVID/createmd.$n" || die "$n: $(tail -1 "$EVID/createmd.$n")"
    done
    out=$(ssh_n "$N1" "for i in \$(seq 1 $CONNECT_BUDGET); do
            ok=1; for r in $rl; do [ \"\$(drbdadm cstate \$r)\" = Connected ] || ok=0; done
            [ \$ok = 1 ] && { echo CONNECTED; exit 0; }; sleep 1
        done
        echo NOT_CONNECTED \$(for r in $rl; do echo \$r=\$(drbdadm cstate \$r); done)" $((CONNECT_BUDGET + 15)))
    grep -q '^CONNECTED' <<<"$out" || die "the replication links did not all connect in ${CONNECT_BUDGET}s: $out"
    # SYNC_BUDGET is twice a 20 GiB sync of one LUN; N syncs share the pool's
    # bandwidth, so the budget scales with the bytes synced in all
    gib=$(( $(numfmt --from=iec "$MULTI_SIZE") >> 30 ))
    sb=$(( SYNC_BUDGET * MULTI_N * gib / 20 ))
    say "  $MULTI_N resources connected; initial syncs of $MULTI_SIZE each from $N1 (budget ${sb}s)"
    local t0; t0=$(date +%s)
    out=$(ssh_n "$N1" "for r in $rl; do drbdadm primary --force \$r 2>&1 | tail -1; done
        for i in \$(seq 1 $sb); do
            ok=1; for r in $rl; do [ \"\$(drbdadm dstate \$r)\" = UpToDate/UpToDate ] || ok=0; done
            [ \$ok = 1 ] && { echo SYNC_OK; exit 0; }; sleep 1
        done
        echo SYNC_TIMEOUT \$(for r in $rl; do echo \$r=\$(drbdadm dstate \$r); done)" $((sb + 20)))
    echo "$out" > "$EVID/sync"
    grep -q '^SYNC_OK' <<<"$out" || die "initial syncs: budget exceeded is a failure: $(tail -1 <<<"$out")"
    say "  synced in $(( $(date +%s) - t0 ))s"
    ssh_n "$N2" "for r in $rl; do drbdadm primary \$r 2>&1 | tail -1; done" 30 > "$EVID/promote.$N2"
    multi_need_dual_primary
}

multi_need_dual_primary() {
    local n bad
    both mcheck "for r in $(mall mres); do echo \"\$r \$(drbdadm role \$r 2>&1) \$(drbdadm dstate \$r 2>&1) \$(drbdadm cstate \$r 2>&1)\"; done" 30
    for n in "${NODES[@]}"; do
        bad=$(grep -av ' Primary/Primary UpToDate/UpToDate Connected$' "$EVID/mcheck.$n")
        [ -z "$bad" ] && [ "$(grep -ac . "$EVID/mcheck.$n")" = "$MULTI_N" ] \
            || die "$n DRBD is not Primary/Primary UpToDate/UpToDate Connected on every resource: $(tr '\n' ' ' < "$EVID/mcheck.$n")"
    done
    say "  DRBD: $MULTI_N resources Primary/Primary UpToDate/UpToDate Connected on both"
}

# Load this tree's module on a node and mount every resource; the first mount
# goes through prep_node.sh as every rig mount does.
SRC_UP='mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }'
multi_mount_node() {  # <node> <evidence tag> [1: leave the last resource unmounted]
    local n=$1 tag=$2 k out last=$MULTI_N
    [ "${3:-0}" = 1 ] && last=$((MULTI_N - 1))
    ssh_n "$n" "$SRC_UP; MXFS_KEEP_LOADED=1 MXFS_DEV=$(mdev 1) MXFS_MOUNT=$(mmnt 1) MXFS_KO_MD5=$(md5sum "$KO" | awk '{print $1}') MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1" 180 > "$EVID/$tag.$n"
    grep -aq '^NODE_PREP_OK' "$EVID/$tag.$n" || die "$n: MXFS will not mount $(mdev 1): $(grep -a FAIL "$EVID/$tag.$n" | tail -1)"
    for k in $(seq 2 "$last"); do
        # judged on this mount's own output: a mount whose ssh returns
        # nothing (stuck past the bound) must not read as the one before it
        out=$(ssh_n "$n" "mkdir -p $(mmnt "$k"); t0=\$(date +%s%N); timeout $MULTI_MOUNT_BOUND mount -t mxfs $(mdev "$k") $(mmnt "$k") 2>&1; echo MOUNT_RC=\$? MS=\$(( (\$(date +%s%N) - t0) / 1000000 ))" \
            $((MULTI_MOUNT_BOUND + 10)))
        echo "${out:-NO_RESULT $(mdev "$k") (bound ${MULTI_MOUNT_BOUND}s)}" >> "$EVID/$tag.$n"
        grep -aq "^MOUNT_RC=0 " <<<"$out" \
            || die "$n: mount $(mdev "$k") on $(mmnt "$k") failed or exceeded ${MULTI_MOUNT_BOUND}s: ${out:-no result}"
    done
    say "  $n: $last mounts up ($(grep -aho 'MS=[0-9]*' "$EVID/$tag.$n" | tr '\n' ' '))"
}

# A watch for stalls: DRBD gives up on a link whose PingAck is 0.5 s late, and
# on this rig links have dropped with both nodes healthy while the pair was
# being set up (D-DRBD-RIG-SPURIOUS-PINGACK-LOSS-DURING-MULTI-MOUNT-SETUP).
# Each node pings the other every 50 ms on its own clock, so a node that
# stalls shows a gap on its own timeline, and this host pings both every
# 200 ms (the least an unprivileged ping allows).  Every gap over 300 ms is
# listed beside the DRBD link losses of each node, in wall-clock time.
MULTI_WATCH_S=900   # set-up to the kill takes ~5 min
multi_watch_start() {
    local n peer
    for n in "${NODES[@]}"; do
        if [ "$n" = "$N1" ]; then peer=$N2; else peer=$N1; fi
        ssh_n "$n" "rm -f /root/mwatch.ping; nohup setsid ping -D -i 0.05 -w $MULTI_WATCH_S $(lab_addr "$peer") > /root/mwatch.ping 2>&1 < /dev/null & echo WATCH_OK" 15 | grep -q WATCH_OK \
            || say "  (stall watch could not start on $n)"
        ( exec ping -D -i 0.2 -w "$MULTI_WATCH_S" "$(lab_addr "$n")" > "$EVID/mwatch.host.$n" 2>&1 ) &
        HOLDERS+=($!)
    done
    MULTI_WATCHING=1
}
multi_watch_report() {
    local n
    for n in "${NODES[@]}"; do
        ssh_n "$n" "cat /root/mwatch.ping" 30 > "$EVID/mwatch.node.$n"
        ssh_n "$n" "dmesg --time-format iso | grep -aE 'PingAck did not arrive|meta connection shut down|conn\\( Connected -> (NetworkFailure|BrokenPipe|Timeout)'" 30 > "$EVID/mwatch.drbd.$n"
    done
    python3 -I - "$EVID" "${NODES[@]}" <<'PY' > "$EVID/mwatch.gaps"
import datetime, glob, os, re, sys
ev, nodes = sys.argv[1], sys.argv[2:]
for f in sorted(glob.glob(os.path.join(ev, "mwatch.node.*")) + glob.glob(os.path.join(ev, "mwatch.host.*"))):
    t = [float(m.group(1)) for m in (re.match(r"\[(\d+\.\d+)\] \d+ bytes from", l) for l in open(f, errors="replace")) if m]
    gaps = [(a, b - a) for a, b in zip(t, t[1:]) if b - a > 0.3]
    print("%s replies=%d gaps_over_300ms=%d" % (os.path.basename(f), len(t), len(gaps)))
    for a, g in gaps:
        print("  GAP %s +%.0f ms" % (datetime.datetime.fromtimestamp(a).strftime("%H:%M:%S.%f")[:-3], g * 1000))
for n in nodes:
    for l in open(os.path.join(ev, "mwatch.drbd." + n), errors="replace"):
        print("DRBD %s %s" % (n, l.strip()[:160]))
PY
    say "  stall watch: $(grep -c '  GAP ' "$EVID/mwatch.gaps") gap(s) over 300 ms, $(grep -c '^DRBD ' "$EVID/mwatch.gaps") DRBD link loss line(s) ($EVID/mwatch.gaps)"
}

MULTI_REJOIN_BUDGET=$REJOIN_BUDGET   # every resource resyncs at once, each only what changed
step_multi_death_test() {
    local out n k r rl ml surv vict a1 a2 t0 tk ep eps="" sums_s sums_v line bad
    [[ "$MULTI_N" =~ ^[0-9]+$ ]] && [ "$MULTI_N" -ge 2 ] && [ "$MULTI_N" -le 9 ] \
        || die "DRBD_RIG_RESOURCES is 2..9, not $MULTI_N"
    rl=$(mall mres); ml=$(mall mmnt)
    say "multi death test: $MULTI_N resources ($rl) on $N1 $N2"
    "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$EVID/power" 2>&1 || die "power up: $(tail -1 "$EVID/power")"
    both stop "$MULTI_STOP" 180
    for n in "${NODES[@]}"; do
        grep -aq '^STOP_OK' "$EVID/stop.$n" || die "$n would not release mxfs/DRBD: $(tail -1 "$EVID/stop.$n")"
    done
    hold_multi_luns
    multi_watch_start
    # the module before any DRBD link (load_mxfs_node)
    for n in "${NODES[@]}"; do load_mxfs_node "$n" "${MLUN[$n.1]}"; done
    multi_up
    install_self_authority
    if [ "${MULTI_SETUP_ONLY:-0}" = 1 ]; then
        # the pair connected under the built-in authority, nothing mounted:
        # what an experiment on the idle resources starts from
        MULTI_WATCHING=0; multi_watch_report
        say "multi death test: set up only (MULTI_SETUP_ONLY=1); DRBD left up, nothing mounted"
        return 0
    fi
    both src "$SRC_UP; mountpoint -q /src && echo SRC_OK" 40
    for n in "${NODES[@]}"; do grep -aq '^SRC_OK' "$EVID/src.$n" || die "$n: /src (NFS) not mounted"; done
    # mkfs_mxfs refuses a DRBD device whose peer is Primary (it could start a mount mid-format;
    # DRBD has no reservation to stop it: tools/mxfs_offline.h mxfs_off_device_writers), so the
    # peer steps down for the formats and back up after, as step_mxfs does
    out=$(ssh_n "$N2" "for r in $(mall mres); do drbdadm secondary \$r 2>&1 | tail -1; echo \"ROLE \$r \$(drbdadm role \$r)\"; done" 30)
    echo "$out" > "$EVID/demote.$N2"
    [ "$(grep -c '^ROLE .* Secondary/Primary$' <<<"$out")" = "$MULTI_N" ] || die "$N2 did not step down to Secondary on every resource for the formats: $(grep '^ROLE' <<<"$out" | tr '\n' ' ')"
    for k in $(seq 1 "$MULTI_N"); do
        out=$(ssh_n "$N1" "MXFS_DEV=$(mdev "$k") MXFS_MOUNT=$(mmnt "$k") MXFS_LOG_SLICES=$LOG_SLICES MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_fs.sh 2>&1" 60)
        echo "$out" > "$EVID/mkfs.$k"
        grep -q '^FS_PREP_OK' <<<"$out" || die "mkfs $(mdev "$k") on $N1: $(tail -1 <<<"$out")"
    done
    ssh_n "$N2" "for r in $(mall mres); do drbdadm primary \$r 2>&1 | tail -1; done" 30 > "$EVID/repromote.$N2"
    multi_need_dual_primary
    say "  formatted $(mall mdev)on $N1"
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        surv=$N1; vict=$N2
    else
        surv=$N2; vict=$N1
    fi
    # MULTI_CUT=mounting: the victim leaves the last resource unmounted until
    # the kill, which starts that mount and cuts its link while it is still
    # joining.  The sets and writers then cover the other resources only.
    local ma=0 sl=$ml ns=$MULTI_N
    if [ "${MULTI_CUT:-0}" = mounting ]; then
        ma=1; ns=$((MULTI_N - 1)); sl=""
        for k in $(seq 1 "$ns"); do sl+="$(mmnt "$k") "; done
    fi
    # the survivor first: the victim's last mount, in the mounting arm, is
    # then a join of a mounted cluster (~5 s), long enough to cut it midway
    multi_mount_node "$surv" mount
    multi_mount_node "$vict" mount "$ma"
    MULTI_WATCHING=0; multi_watch_report
    # a link lost while mounting would make the death below measure a split
    multi_need_dual_primary
    say "  survivor $surv (participant 0, the lower DRBD address), victim $vict"
    # Only the lines the verdict reads, and every one of them: N filesystems
    # print the same line N times, which the repeat limit would hold back.
    for n in "$surv" "$vict"; do
        self_dyndbg "$n" narrow || die "cannot narrow the debug sites on $n"
        ssh_n "$n" "echo 0 > /sys/module/mxfs/parameters/log_repeat_limit; cat /sys/module/mxfs/parameters/log_repeat_limit" 15 | grep -qx 0 \
            || die "cannot lift the log repeat limit on $n"
    done

    # 64 fsynced files from each node on every resource; "SUM <k> <md5>"
    for n in "$surv" "$vict"; do
        ssh_n "$n" "k=0; for m in $sl; do k=\$((k + 1)); d=\$m/mdeath/$n; mkdir -p \$d && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > \$d/f\$i; done && sync -f \$m && echo SUM \$k \$(cd \$d && md5sum f* | sort -k2 | md5sum | cut -c1-32) || echo WRITE_FAIL \$m; done" 120 > "$EVID/mdeath_sums.$n"
        grep -aq WRITE_FAIL "$EVID/mdeath_sums.$n" && die "writes on $n: $(grep -a WRITE_FAIL "$EVID/mdeath_sums.$n" | tr '\n' ' ')"
        [ "$(grep -ac '^SUM ' "$EVID/mdeath_sums.$n")" = "$ns" ] || die "no checksum of every set on $n: $(tr '\n' ' ' < "$EVID/mdeath_sums.$n")"
    done
    sums_s=$(grep -a '^SUM ' "$EVID/mdeath_sums.$surv"); sums_v=$(grep -a '^SUM ' "$EVID/mdeath_sums.$vict")
    # the victim dies with a writer running on every filesystem, its slice dirty on each
    out=$(ssh_n "$vict" "for m in $sl; do nohup setsid bash -c \"i=0; while :; do i=\\\$((i+1)); echo \\\$i > \$m/mdeath/live\\\$((i % 200)); done\" >/dev/null 2>&1 < /dev/null & done; sleep 3
        n=0; for m in $sl; do [ -e \$m/mdeath/live1 ] && n=\$((n + 1)); done; echo WRITERS=\$n" 30)
    grep -q "^WRITERS=$ns\$" <<<"$out" || die "not every writer on $vict is writing: $out"
    local vboot; vboot=$(ssh_n "$vict" "cat /proc/sys/kernel/random/boot_id" 10)
    say "  both nodes' fsynced sets on every resource; a writer on each of $vict's mounts; destroying $vict"

    ssh_n "$surv" "dmesg -C; echo '<5>mxfs-test: multi-death kill $vict' > /dev/kmsg" 10 >/dev/null
    t0=$(date +%s)
    local budget=$SELF_RECOVER_BUDGET
    if [ "$ma" = 1 ]; then
        # The victim's last mount starts now, joining the survivor's cluster
        # (~5 s), and must still be in progress when its link is cut: in no
        # mount table yet, the module holding it.  Losing the tie-break, the
        # victim must restart itself rather than leave it blocked for ever on
        # the frozen device.
        out=$(ssh_n "$vict" "rm -f /root/mdeath_mount.rc; mkdir -p $(mmnt "$MULTI_N")
            nohup setsid sh -c 'timeout 300 mount -t mxfs $(mdev "$MULTI_N") $(mmnt "$MULTI_N"); echo RC=\$? > /root/mdeath_mount.rc' >/dev/null 2>&1 < /dev/null &
            sleep 1
            if grep -q ' $(mmnt "$MULTI_N") mxfs ' /proc/mounts || [ -e /root/mdeath_mount.rc ]; then echo MOUNT_NOT_IN_PROGRESS; else echo \"MOUNT_IN_PROGRESS refcnt=\$(cat /sys/module/mxfs/refcnt)\"; fi" 20)
        grep -q '^MOUNT_IN_PROGRESS' <<<"$out" || die "$vict's mount of $(mdev "$MULTI_N") was not in progress at the cut: $out"
        say "  $vict is mounting $(mdev "$MULTI_N") (${out#MOUNT_IN_PROGRESS })"
    fi
    if [ "${MULTI_CUT:-0}" = 1 ] || [ "$ma" = 1 ]; then
        # Only the last resource's link fails, on the victim's side; every
        # other link and the victim itself stay up.  The survivor's exclusion
        # must take every shared resource's link down with it (each then
        # excluded under its own episode), and the victim, losing the
        # tie-break with MXFS mounted, restarts itself.  One more DRBD
        # detection than a death (2 x ping-int + ping-timeout, 6.5 s), twice.
        local cport; cport=$(mport "$MULTI_N")
        ssh_n "$vict" "iptables -I INPUT -p tcp --dport $cport -j DROP; iptables -I INPUT -p tcp --sport $cport -j DROP; iptables -I OUTPUT -p tcp --dport $cport -j DROP; iptables -I OUTPUT -p tcp --sport $cport -j DROP; echo CUT" 15 | grep -q '^CUT' \
            || die "could not cut $(mres "$MULTI_N")'s link on $vict"
        budget=$((SELF_RECOVER_BUDGET + 13))
        say "  cut $(mres "$MULTI_N")'s replication link (port $cport) on $vict; every other link and $vict stay up"
    else
        timeout 60 virsh -c qemu:///system destroy "$vict" >/dev/null 2>&1 || die "virsh destroy $vict failed"
    fi

    # Each filesystem recovers on its own; all of them at once, each in the
    # self death test's budget.
    out=$(ssh_n "$surv" "t0=\$(date +%s%N); for m in $ml; do ( mkdir -p \$m/post && head -c 1048576 /dev/urandom > \$m/post/f && sync -f \$m/post/f && echo POST_OK \$m \$(( (\$(date +%s%N) - t0) / 1000000 )) \$(md5sum < \$m/post/f | cut -c1-32) ) & done; wait" $((budget + 10)))
    echo "$out" > "$EVID/mdeath_post"
    for m in $ml; do
        line=$(awk -v m="$m" '$1 == "POST_OK" && $2 == m' <<<"$out")
        [ -n "$line" ] || die "$surv: $m took no fsynced write within ${budget}s of the kill"
        say "  $surv: $m wrote again $(awk '{print $3}' <<<"$line") ms after the kill"
    done
    out=$(ssh_n "$surv" "for i in \$(seq 1 $budget); do
            p=0; for d in $(mall mdev); do [ \"\$(cat /sys/fs/mxfs/\${d##*/}/recovery_pending 2>/dev/null)\" = 0 ] || p=\$((p + 1)); done
            [ \$p = 0 ] && [ \$(dmesg | grep -ac 'P163-RECOVERY-COMPLETE') -ge $ns ] && break
            sleep 1
        done
        for d in $(mall mdev); do echo PENDING \$d \$(cat /sys/fs/mxfs/\${d##*/}/recovery_pending 2>&1); done
        echo COMPLETE \$(dmesg | grep -ac 'P163-RECOVERY-COMPLETE')
        for r in $rl; do echo RECEIPT \$r \$(grep 'result=EXCLUDED' /var/lib/mxfs/drbd-fence.\$r 2>/dev/null | tail -1); /usr/sbin/mxfs-drbd-fence-self status $vict \$r | sed \"s/^/STATUS \$r /\"; done" $((budget + 30)))
    tk=$(( $(date +%s) - t0 ))
    echo "$out" > "$EVID/mdeath_recovery"
    ssh_n "$surv" "dmesg | grep -aE 'P238-DRBD|P236-FENCE|P-DRBD|P163|P239|P238-FENCE|P-RBLK|P240|mxfs-drbd-fence|no longer responding|P232-FREPLAY|elected|BUG:|Oops|WARNING:' | cut -c1-400" 30 > "$EVID/mdeath_kernlog"
    bad=$(grep -a '^PENDING ' <<<"$out" | grep -av ' 0$')
    [ -z "$bad" ] || die "recovery still pending ${tk}s after the kill: $(tr '\n' ' ' <<<"$bad")"
    # one per filesystem the victim was a member of; in the mounting arm its
    # last mount may or may not have joined before the cut
    [ "$(sed -n 's/^COMPLETE //p' <<<"$out")" -ge "$ns" ] 2>/dev/null \
        || die "$(sed -n 's/^COMPLETE //p' <<<"$out") recoveries completed of $ns (evidence $EVID)"
    for r in $rl; do
        grep -q "^RECEIPT $r .*result=EXCLUDED .*agent=self participant=0" <<<"$out" \
            || die "no EXCLUDED receipt from the built-in authority for $r: $(grep "^RECEIPT $r " <<<"$out")"
        ep=$(sed -n "s/^STATUS $r STATE $vict excluded inhibit=\(.*\)$/\1/p" <<<"$out")
        [ -n "$ep" ] || die "the authority does not hold $vict excluded for $r: $(grep "^STATUS $r " <<<"$out")"
        case " $eps " in *" $ep "*) die "$r's exclusion of $vict reuses episode $ep of another resource" ;; esac
        eps="$eps $ep"
        # the mounting arm's last resource: a mount cut before it joined left
        # the survivor no dead member there, so nothing to witness or recover
        # (its exclusion is still required above)
        if [ "$ma" = 1 ] && [ "$r" = "$(mres "$MULTI_N")" ]; then
            grep -q "P238-DRBD-FENCE-WITNESSED .*episode=$ep " "$EVID/mdeath_kernlog" \
                && say "  $r: witnessed too (the mount had joined before the cut)"
            continue
        fi
        grep -q "P238-DRBD-FENCE-WITNESSED .*episode=$ep " "$EVID/mdeath_kernlog" \
            || die "$r: no DRBD witness of its own episode $ep"
    done
    if grep -qE "$RBLK_REFUSED" "$EVID/mdeath_kernlog"; then
        die "$surv refused operations as RECOVERY_BLOCKED: $(grep -m2 -E "$RBLK_REFUSED" "$EVID/mdeath_kernlog" | cut -c1-200 | tr '\n' ' ')"
    fi
    say "  $surv: every resource excluded $vict under its own episode, witnessed it and recovered (${tk}s after the kill)"

    multi_read_sets() {  # <reader> <what>: both nodes' sets on every resource
        local rd=$1 got
        got=$(ssh_n "$rd" "k=0; for m in $sl; do k=\$((k + 1)); for w in $surv $vict; do echo SET \$k \$w \$(cd \$m/mdeath/\$w && md5sum f* | sort -k2 | md5sum | cut -c1-32); done; done" 120)
        echo "$got" > "$EVID/mdeath_read.$rd"
        for k in $(seq 1 "$ns"); do
            [ "$(sed -n "s/^SET $k $surv //p" <<<"$got")" = "$(sed -n "s/^SUM $k //p" <<<"$sums_s")" ] \
                || die "$2: $surv's set on $(mmnt "$k") reads differently on $rd"
            [ "$(sed -n "s/^SET $k $vict //p" <<<"$got")" = "$(sed -n "s/^SUM $k //p" <<<"$sums_v")" ] \
                || die "$2: $vict's fsynced set on $(mmnt "$k") reads differently on $rd"
        done
    }
    multi_read_sets "$surv" "after the recovery"
    say "  every fsynced file of both nodes intact on $surv on every resource"
    # Writes after the recovery: in the cut arm the first ones can land on a
    # resource before its link is even taken down.  A fsynced write on an
    # idle filesystem takes milliseconds; bounded at the mount bound.
    out=$(ssh_n "$surv" "for m in $ml; do ( head -c 1048576 /dev/urandom > \$m/post/g && sync -f \$m/post/g && echo POST2_OK \$m \$(md5sum < \$m/post/g | cut -c1-32) ) & done; wait" $((MULTI_MOUNT_BOUND + 10)))
    echo "$out" > "$EVID/mdeath_post2"
    for m in $ml; do
        grep -q "^POST2_OK $m " <<<"$out" || die "$surv: $m took no fsynced write after the recovery: $out"
    done
    say "  $surv writes on every resource after the recovery"

    # The guard releases each resource's exclusion on that resource's own
    # evidence once the node is back with DRBD down.
    ssh_n "$surv" "systemctl stop mxfs-rig-guard 2>/dev/null; systemd-run --unit=mxfs-rig-guard --collect /usr/sbin/mxfs-drbd-fence-self guard >/dev/null 2>&1 && echo GUARD_OK" 20 | grep -q GUARD_OK \
        || die "cannot start the guard on $surv"
    t0=$(date +%s)
    "$REPO/scripts/lab_power.sh" up "$vict" > "$EVID/mdeath_power" 2>&1 || die "$vict did not boot: $(tail -1 "$EVID/mdeath_power")"
    if [ "${MULTI_CUT:-0}" = 1 ] || [ "$ma" = 1 ]; then
        # the cut victim restarts itself (the handler's restart of a loser
        # MXFS holds anything on, a mount in progress included); a victim
        # still on its old boot never left
        out=$(ssh_n "$vict" "cat /proc/sys/kernel/random/boot_id" 10)
        [ -n "$out" ] && [ -n "$vboot" ] && [ "$out" != "$vboot" ] \
            || die "$vict did not restart after losing the tie-break (boot id ${vboot:-?} -> ${out:-?})"
        say "  $vict restarted itself after losing the tie-break"
    fi
    out=$(ssh_n "$surv" "for i in \$(seq 1 60); do
            n=0; for r in $rl; do grep -q 'result=RELEASED' /var/lib/mxfs/drbd-fence.\$r 2>/dev/null && [ \"\$(/usr/sbin/mxfs-drbd-fence-self status $vict \$r | awk '{print \$3}')\" = unfenced ] && n=\$((n + 1)); done
            [ \$n = $MULTI_N ] && break; sleep 1
        done
        for r in $rl; do echo RELEASE \$r \$(grep 'result=RELEASED' /var/lib/mxfs/drbd-fence.\$r 2>/dev/null | tail -1); /usr/sbin/mxfs-drbd-fence-self status $vict \$r | sed \"s/^/STATUS \$r /\"; done" 90)
    echo "$out" > "$EVID/mdeath_release"
    for r in $rl; do
        grep -q "^STATUS $r STATE $vict unfenced " <<<"$out" || die "the guard did not release $vict on $r within 60 s of its boot: $(grep "^STATUS $r " <<<"$out")"
    done
    for ep in $eps; do
        grep -q "^RELEASE .*result=RELEASED .*episode=$ep" <<<"$out" || die "no release of episode $ep: $(grep '^RELEASE ' <<<"$out" | tr '\n' ' ')"
    done
    say "  guard released $vict on every resource, each under its own episode, $(( $(date +%s) - t0 ))s after it was started"

    # The rejoin: the module first, then every resource up, resynced, Primary,
    # mounted.
    load_mxfs_node "$vict" "${MLUN[$vict.1]}"
    out=$(ssh_n "$vict" "modprobe drbd || echo 'MREJOIN_FAIL modprobe drbd'
        for i in \$(seq 1 $LOGIN_BUDGET); do
            a=0; for r in $rl; do [ -b \"\$(drbdadm sh-ll-dev \$r 2>/dev/null)\" ] || a=\$((a + 1)); done
            [ \$a = 0 ] && break
            iscsiadm -m node --loginall=automatic >/dev/null 2>&1; udevadm settle -t 5 >/dev/null 2>&1; sleep 1
        done
        for r in $rl; do drbdadm up \$r 2>&1 | tail -1; done
        for i in \$(seq 1 $MULTI_REJOIN_BUDGET); do
            ok=1; for r in $rl; do [ \"\$(drbdadm dstate \$r 2>/dev/null)\" = UpToDate/UpToDate ] || ok=0; done
            [ \$ok = 1 ] && break; sleep 1
        done
        for r in $rl; do [ \"\$(drbdadm dstate \$r 2>/dev/null)\" = UpToDate/UpToDate ] && drbdadm primary \$r 2>&1 | tail -1; echo \"MREJOIN \$r \$(drbdadm role \$r) \$(drbdadm dstate \$r) \$(drbdadm cstate \$r)\"; done" $((LOGIN_BUDGET + MULTI_REJOIN_BUDGET + 60)))
    echo "$out" > "$EVID/mdeath_rejoin"
    for r in $rl; do
        grep -q "^MREJOIN $r Primary/Primary UpToDate/UpToDate Connected$" <<<"$out" \
            || die "$vict did not rejoin $r: $(grep "^MREJOIN $r " <<<"$out")"
    done
    multi_mount_node "$vict" rejoin_mount
    multi_read_sets "$vict" "after the rejoin"
    out=$(ssh_n "$vict" "for m in $ml; do echo POSTSUM \$m \$(md5sum < \$m/post/f | cut -c1-32) \$(md5sum < \$m/post/g | cut -c1-32); done" 60)
    for m in $ml; do
        [ "$(awk -v m="$m" '$1 == "POSTSUM" && $2 == m {print $3}' <<<"$out")" = "$(awk -v m="$m" '$1 == "POST_OK" && $2 == m {print $4}' "$EVID/mdeath_post")" ] \
            || die "the rejoined $vict reads $surv's post-crash file on $m differently: $out"
        [ "$(awk -v m="$m" '$1 == "POSTSUM" && $2 == m {print $4}' <<<"$out")" = "$(awk -v m="$m" '$1 == "POST2_OK" && $2 == m {print $3}' "$EVID/mdeath_post2")" ] \
            || die "the rejoined $vict reads $surv's post-recovery file on $m differently: $out"
    done
    say "  $vict rejoined and remounted every resource $(( $(date +%s) - t0 ))s after it was started, and reads what $surv reads"
    ssh_n "$surv" "systemctl stop mxfs-rig-guard 2>/dev/null; echo" 20 >/dev/null

    for n in "$surv" "$vict"; do
        # the module's, XFS's and DRBD's lines, and any BUG/Oops: a boot
        # message of the CPU's own ("ITS: WARNING: ...") is not this test's
        ssh_n "$n" "dmesg | grep -aE 'mxfs|MXFS|XFS|drbd|BUG:|Oops' | grep -aE 'BUG:|Oops|WARNING:|[Cc]orrupt[^=]|[Cc]orruption|EUCLEAN|Busy inodes' | head -3" 30 > "$EVID/mdeath_bad.$n"
        [ -s "$EVID/mdeath_bad.$n" ] && die "$n kernel: $(tr '\n' ' ' < "$EVID/mdeath_bad.$n")"
        self_dyndbg "$n" all
    done
    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    for n in "${NODES[@]}"; do grep -aq '^STOP_OK' "$EVID/stop.$n" || die "$n would not unmount: $(tail -1 "$EVID/stop.$n")"; done
    out=$(ssh_n "$surv" "for d in $(mall mdev); do $NODE_REPO/tools/chk_mxfs \$d >/tmp/drbd_rig_chk.log 2>&1; echo CHK \$d rc=\$? \$(tail -1 /tmp/drbd_rig_chk.log); done" $((60 * MULTI_N)))
    echo "$out" > "$EVID/mdeath_chk"
    bad=$(grep -a '^CHK ' <<<"$out" | grep -av ' rc=0 ')
    [ -z "$bad" ] && [ "$(grep -ac '^CHK ' <<<"$out")" = "$MULTI_N" ] || die "chk_mxfs after the recovery: $(tr '\n' ' ' <<<"${bad:-$out}")"
    say "  cold chk_mxfs clean on every filesystem"
    both stop "$MULTI_STOP" 180
    install_fencing
    say "multi death test: passed ($MULTI_N resources; every resource down, the node fence configured again)"
}

# A power cut of the pair under the built-in authority (agent=self), the
# physical PVE pair's setup: both nodes die at once with MXFS mounted and both
# slices dirty, and both come back through the program the mxfs-drbd@ unit runs
# at boot (`mxfs-drbd-fence-self boot`), as a Proxmox host does; nobody promotes
# or mounts by hand.  There is no node fence, so nothing powers either node
# off: the pair has to find its own way back.  The first node to mount proves
# each dead incarnation gone by its peer being DRBD Secondary on a Connected
# link with both disks UpToDate (fence kind 27), recovers both slices and ends
# the bootstrap; the other joins once it has.  Every file either node fsynced
# is intact on both, and a cold chk_mxfs is clean.
#   SELF_OUTAGE_HOLD_TICKET=1  participant 1 dies holding its swap lock, so its
#                              ticket is frozen on the platter when the pair
#                              comes back; the first swap after the outage has
#                              to set it aside, and may never write it.
#   SELF_OUTAGE_RESUME=1       participant 0's first mount fails at the
#                              bootstrap's completion, after the replay of the
#                              slice it adopted is on record (bootstrap_inject=4,
#                              TEST ONLY); the boot program's retry in the same
#                              boot must resume the term and finish it.
#   SELF_OUTAGE_PEER_PRIMARY=1 participant 1 comes back Primary without its boot
#                              program, so participant 0's first mount cannot
#                              prove it quiescent and is refused at the module's
#                              own bound (scan window + 120 s startup fence).  The
#                              boot program must report the module's reason, step
#                              down and retry; participant 1 is then demoted and
#                              its boot program started, and both must mount.
# The boot program runs as a transient unit (mxfs-rig-boot): the rig installs
# no units.
#
# From the start of the boot programs to both mounted: DRBD connects and
# resyncs the activity-log extents of two crashed primaries (the test reports
# when both disks are UpToDate), the first node's bootstrap reads the heartbeat
# table twice a dead window apart and recovers two slices (outage-test
# 2026-10-02: 137 s from its first read to P-BOOT-RECOVERY-COMPLETE), and the
# second node's ordinary join reads the table across one window (~70 s): ~210 s
# plus the resync, twice over.
SELF_OUTAGE_BUDGET=480
step_self_outage_test() {
    local out n p0 p1 a1 a2 n1sum n2sum t0 i st done_n m startup synced_at=""
    local -A mounted_at
    need_dual_primary
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    # participant 0 is the endpoint with the lower IPv4 address
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        p0=$N1; p1=$N2
    else
        p0=$N2; p1=$N1
    fi
    step_mxfs
    install_self_authority
    say "self outage test: participant 0 $p0, participant 1 $p1; files fsynced and a writer left running on both"
    out=$(ssh_n "$N1" "mkdir -p $MNT/sout/n1 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/sout/n1/f\$i; done && sync -f $MNT && cd $MNT/sout/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32
        nohup setsid bash -c 'i=0; while :; do i=\$((i+1)); echo \$i > $MNT/sout/n1/live\$((i % 200)); done' >/dev/null 2>&1 < /dev/null &
        sleep 3; echo WRITER_UP" 60)
    n1sum=$(sed -n 1p <<<"$out")
    grep -q WRITER_UP <<<"$out" || die "self outage test: no writer on $N1: $out"
    out=$(ssh_n "$N2" "mkdir -p $MNT/sout/n2 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/sout/n2/f\$i; done && sync -f $MNT && cd $MNT/sout/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32
        nohup setsid bash -c 'i=0; while :; do i=\$((i+1)); echo \$i > $MNT/sout/n2/live\$((i % 200)); done' >/dev/null 2>&1 < /dev/null &
        sleep 3; echo WRITER_UP" 60)
    n2sum=$(sed -n 1p <<<"$out")
    grep -q WRITER_UP <<<"$out" || die "self outage test: no writer on $N2: $out"
    [ ${#n1sum} = 32 ] && [ ${#n2sum} = 32 ] || die "self outage test: could not record checksums ($n1sum / $n2sum)"
    if [ "${SELF_OUTAGE_HOLD_TICKET:-0}" = 1 ]; then
        out=$(ssh_n "$p1" "echo 60000 > /sys/module/mxfs/parameters/dbg_drbd_cas_hold_ms
            for i in \$(seq 1 40); do dmesg | grep -q P-DBG-DRBD-CAS-HOLD && { echo HOLDING; exit 0; }; sleep 0.5; done; echo NOT_HOLDING" 40)
        grep -q HOLDING <<<"$out" || die "self outage test: $p1 never took the swap lock to hold it: $out"
        say "  $p1 holds the swap lock (test hold): its ticket will be frozen on the platter"
    fi
    say "  sets $n1sum / $n2sum; destroying both nodes at once"
    local dpids=()
    for n in "${NODES[@]}"; do timeout 60 virsh -c qemu:///system destroy "$n" >/dev/null 2>&1 & dpids+=($!); done
    wait "${dpids[@]}"
    for n in "${NODES[@]}"; do
        [ "$(timeout 20 virsh -c qemu:///system domstate "$n")" = "shut off" ] || die "self outage test: $n is not off"
    done
    "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$EVID/sout_power" 2>&1 || die "self outage test: boot: $(tail -1 "$EVID/sout_power")"
    # What a PVE host has at boot before mxfs-drbd@ starts: DRBD's resource up
    # (still Secondary), the module loaded, no mount.  Then the boot program on
    # both at once, as two hosts powered on together start it.
    local KO_MD5; KO_MD5=$(md5sum "$KO" | awk '{print $1}')
    local resume_args=""
    [ "${SELF_OUTAGE_RESUME:-0}" = 1 ] && resume_args=bootstrap_inject=4
    both soutprep "$NODE_DRBD_UP
        mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
        x='$TIEBREAK_MODARGS'; [ \"\$(hostname)\" = $p0 ] && x='$TIEBREAK_MODARGS $resume_args'
        MXFS_EXTRA_MODARGS=\$x MXFS_NO_MOUNT=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1 | grep -a NODE_PREP" 150
    for n in "${NODES[@]}"; do
        grep -aq '^NODE_PREP_OK' "$EVID/soutprep.$n" || die "self outage test: $n: $(tail -1 "$EVID/soutprep.$n")"
        self_dyndbg "$n" narrow || die "self outage test: cannot narrow the debug sites on $n"
    done
    local bootcmd="echo '<5>mxfs-test: self-outage boot' > /dev/kmsg
        systemctl reset-failed mxfs-rig-boot 2>/dev/null
        systemd-run --unit=mxfs-rig-boot --property=RemainAfterExit=yes --setenv=GUEST_WAIT=0 /usr/sbin/mxfs-drbd-fence-self boot $RES $MNT 2>&1 | tail -1
        echo \"BOOT_STARTED \$(drbdadm cstate $RES) \$(drbdadm dstate $RES) \$(drbdadm role $RES)\""
    if [ "${SELF_OUTAGE_PEER_PRIMARY:-0}" = 1 ]; then
        # The module's own refusal comes after the scan window (~64 s) and its
        # 120 s startup-fence bound; the step-down follows at once.
        local refuse_budget=240
        out=$(ssh_n "$p1" "for i in \$(seq 1 60); do [ \"\$(drbdadm cstate $RES)\" = Connected ] && [ \"\$(drbdadm dstate $RES)\" = UpToDate/UpToDate ] && break; sleep 2; done
            drbdadm primary $RES 2>&1 | tail -1; drbdadm role $RES" 150)
        grep -q '^Primary/' <<<"$out" || die "self outage test: could not leave $p1 Primary: $out"
        say "  $p1 (participant 1) is Primary with no boot program; starting the boot program on $p0 alone"
        out=$(ssh_n "$p0" "$bootcmd" 30)
        grep -aq '^BOOT_STARTED' <<<"$out" || die "self outage test: $p0: the boot program did not start: $out"
        t0=$(date +%s)
        for i in $(seq 1 $((refuse_budget / 5))); do
            out=$(ssh_n "$p0" "journalctl -b 0 --no-pager -o cat -u mxfs-rig-boot | grep -aE 'failed \\(rc=|stepped down|mounted $DRBD_DEV' | cut -c1-400" 20)
            grep -q 'stepped down' <<<"$out" && break
            grep -q "mounted $DRBD_DEV" <<<"$out" && die "self outage test: $p0 mounted while $p1 was Primary: $out"
            sleep 5
        done
        echo "$out" > "$EVID/sout_peer_primary.$p0"
        grep -q 'stepped down' <<<"$out" \
            || die "self outage test: $p0's boot program did not step down within ${refuse_budget}s of its start: $(ssh_n "$p0" "systemctl is-active mxfs-rig-boot; journalctl -b 0 --no-pager -o cat -u mxfs-rig-boot | tail -3" 20 | tr '\n' ' ')"
        grep -q 'failed (rc=124' <<<"$out" && die "self outage test: $p0's mount ran past the boot program's bound instead of the module refusing: $out"
        say "  $p0 refused at +$(( $(date +%s) - t0 )) s and stepped down: $(grep -o 'failed (rc=.*' <<<"$out" | head -1 | cut -c1-240)"
        out=$(ssh_n "$p1" "drbdadm secondary $RES 2>&1 | tail -1; drbdadm role $RES" 30)
        grep -q '^Secondary/' <<<"$out" || die "self outage test: could not demote $p1: $out"
        out=$(ssh_n "$p1" "$bootcmd" 30)
        grep -aq '^BOOT_STARTED' <<<"$out" || die "self outage test: $p1: the boot program did not start: $out"
        say "  $p1 demoted and its boot program started"
    else
        both soutboot "$bootcmd" 30
        for n in "${NODES[@]}"; do
            grep -aq '^BOOT_STARTED' "$EVID/soutboot.$n" || die "self outage test: $n: the boot program did not start: $(tail -1 "$EVID/soutboot.$n")"
        done
        say "  both booted; the boot program started on both ($(grep -a '^BOOT_STARTED' "$EVID/soutboot.$p0" | cut -d' ' -f2-) on $p0)"
    fi
    t0=$(date +%s)
    for i in $(seq 1 $((SELF_OUTAGE_BUDGET / 5))); do
        both soutstate "echo \"\$(systemctl is-active mxfs-rig-boot 2>/dev/null) \$(drbdadm cstate $RES 2>/dev/null) \$(drbdadm dstate $RES 2>/dev/null) \$(drbdadm role $RES 2>/dev/null) MNT=\$(awk '\$3 == \"mxfs\" && \$1 == \"$DRBD_DEV\" {print \$2}' /proc/mounts | head -1)\"" 15
        done_n=0
        for n in "${NODES[@]}"; do
            st=$(cat "$EVID/soutstate.$n")
            [ -z "$synced_at" ] && grep -q ' Connected UpToDate/UpToDate ' <<<"$st" && synced_at=$(( $(date +%s) - t0 ))
            case "$st" in
                *" MNT=$MNT")
                    done_n=$((done_n + 1))
                    [ -n "${mounted_at[$n]:-}" ] || mounted_at[$n]=$(( $(date +%s) - t0 )) ;;
                failed*|inactive*) done_n=$((done_n + 1)) ;;
            esac
        done
        [ "$done_n" = 2 ] && break
        sleep 5
    done
    say "  DRBD Connected with both disks UpToDate at +${synced_at:-never} s"
    for n in "${NODES[@]}"; do
        ssh_n "$n" "grep -aE 'mxfs-test|P-BOOT-|P-DRBD-|P236-FENCE|P238-|P163-|P239-|P-RBLK-|P240-RBLK-|mxfs-drbd-fence|P-DBG-DRBD|P-LOG-MOUNT-CANCEL|P-RMAN-|P-TAUTH-(IMPORT-RESIDUE|RETENTION|IMPORT-RETIRE|IMPORT-RETAINED|RETAINED-RELEASE)|Starting recovery|Ending recovery|Ending clean mount' /root/dmesg.stream | sed 's/^\\(\\[[ 0-9.]*\\]\\).*\\(mxfs[-: ]\\|XFS\\)/\\1 \\2/' | cut -c1-300" 30 > "$EVID/sout_kernlog.$n"
        # base64: ssh_n filters lines, which a gzip stream would not survive
        ssh_n "$n" "gzip -c /root/dmesg.stream | base64 -w 76" 60 | base64 -d > "$EVID/sout_dmesg_stream.$n.gz"
        ssh_n "$n" "journalctl -b 0 --no-pager -o short-iso -u mxfs-rig-boot -t mxfs-drbd-fence | cut -c1-300 | tail -60; tail -5 /var/lib/mxfs/drbd-fence.$RES 2>/dev/null" 30 > "$EVID/sout_bootlog.$n"
    done
    for n in "${NODES[@]}"; do
        say "  $n: $(cat "$EVID/soutstate.$n")$([ -n "${mounted_at[$n]:-}" ] && echo ", mounted at +${mounted_at[$n]} s")"
    done
    for n in "${NODES[@]}"; do
        grep -q " MNT=$MNT\$" "$EVID/soutstate.$n" \
            || die "self outage test: $n did not mount within ${SELF_OUTAGE_BUDGET}s of the boot programs' start: $(grep -aoE 'P-DRBD-STARTUP-[A-Z-]+[^—]*|P-BOOT-[A-Z-]+ [^ ]*' "$EVID/sout_kernlog.$n" | tail -3 | tr '\n' ' ') (evidence $EVID)"
    done
    # The bootstrap's owner is whichever node passed its startup proof; every
    # victim it recovered was certified by the peer being Secondary (kind 27).
    startup=$(grep -l 'P-DRBD-STARTUP-PEER-SECONDARY' "$EVID"/sout_kernlog.* 2>/dev/null | head -1)
    [ -n "$startup" ] || die "self outage test: no node proved its peer quiescent at startup: $(grep -ahoE 'P-DRBD-STARTUP-[A-Z-]+' "$EVID"/sout_kernlog.* | sort | uniq -c | tr '\n' ' ')"
    m=${startup##*.}
    grep -q 'P-BOOT-RECOVERY-COMPLETE' "$EVID/sout_kernlog.$m" || die "self outage test: $m mounted without completing the bootstrap"
    out=$(grep -c 'P236-FENCE-CERTIFIED.*kind=DRBD_PEER_SECONDARY_V1' "$EVID/sout_kernlog.$m")
    [ "$out" -ge 2 ] || die "self outage test: $m certified $out victim(s) by kind 27, not both incarnations"
    say "  $m owned the bootstrap: $(grep -o 'P-DRBD-STARTUP-PEER-SECONDARY[^—]*' "$EVID/sout_kernlog.$m" | head -1)"
    # The adopted victim's records were kept on the owner's slot for the term
    # and released by its completion.
    grep -q 'P-TAUTH-RETENTION-BOOT-K-RELEASE' "$EVID/sout_kernlog.$m" \
        || die "self outage test: $m completed the term without releasing the adopted victim's records"
    say "  $(grep -o 'P-TAUTH-RETENTION-BOOT-K-RELEASE [^—]*' "$EVID/sout_kernlog.$m" | tail -1)"
    say "  $out victims certified kind DRBD_PEER_SECONDARY_V1; $([ "$m" = "$p0" ] && echo "participant 0 first, as the boot program orders it" || echo "participant 1 owned it")"
    if [ "${SELF_OUTAGE_HOLD_TICKET:-0}" = 1 ]; then
        grep -q 'P-DRBD-CAS-PEER-SET-ASIDE ' "$EVID/sout_kernlog.$m" \
            || die "self outage test: the ticket $p1 froze was never set aside on $m"
        grep -q 'P-DRBD-CAS-PEER-EXCLUDED\|P-DRBD-CAS-PEER-FENCED' "$EVID/sout_kernlog.$m" \
            && die "self outage test: $m wrote the peer's register under a peer-Secondary proof"
        say "  the frozen ticket of $p1 was set aside without writing it: $(grep -o 'P-DRBD-CAS-PEER-SET-ASIDE [^—]*' "$EVID/sout_kernlog.$m" | head -1)"
    fi
    if [ "${SELF_OUTAGE_RESUME:-0}" = 1 ]; then
        [ "$m" = "$p0" ] || die "self outage test: the resume arm armed $p0, but $m owned the bootstrap"
        grep -q 'P-BOOT-INJECT point=4' "$EVID/sout_kernlog.$m" \
            || die "self outage test: the fail point after K's replay never fired on $m"
        grep -q 'P-BOOT-ESCROW-K-REPLAY-OK' "$EVID/sout_kernlog.$m" \
            || die "self outage test: $m never recorded K's replay"
        grep -q 'P-BOOT-RESUME term=' "$EVID/sout_kernlog.$m" \
            || die "self outage test: $m mounted without resuming the term the fail point left"
        say "  $m failed after K's replay was recorded, then resumed the term in the same boot and finished it: $(grep -o 'P-LOG-MOUNT-CANCEL [^—]*' "$EVID/sout_kernlog.$m" | head -1)"
    fi
    if grep -qE "$RBLK_REFUSED" "$EVID"/sout_kernlog.*; then
        die "self outage test: an operation was refused as RECOVERY_BLOCKED: $(grep -ahE "$RBLK_REFUSED" "$EVID"/sout_kernlog.* | head -2 | cut -c1-200 | tr '\n' ' ')"
    fi
    # A sealed record found gone before a replay is a refused volume, even
    # when a later attempt mounted.
    if grep -q 'P-RMAN-POSTSEAL-MUTATION' "$EVID"/sout_kernlog.*; then
        die "self outage test: a replay found a sealed record gone: $(grep -ah 'P-RMAN-POSTSEAL-MUTATION' "$EVID"/sout_kernlog.* | head -2 | cut -c1-220 | tr '\n' ' ')"
    fi
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "cd $MNT/sout/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/sout/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32; touch $MNT/sout/after.$n && rm $MNT/sout/after.$n && echo FS_OK" 60)
        [ "$(sed -n 1p <<<"$out")" = "$n1sum" ] && [ "$(sed -n 2p <<<"$out")" = "$n2sum" ] \
            || die "self outage test: $n reads different data after the outage: $out"
        grep -q FS_OK <<<"$out" || die "self outage test: $n cannot write after the outage: $out"
    done
    say "  every fsynced file of both nodes intact on both, and both write"
    both soutstop "systemctl stop mxfs-rig-boot 2>/dev/null; systemctl reset-failed mxfs-rig-boot 2>/dev/null; $NODE_UNMOUNT; echo STOP_OK" 120
    for n in "${NODES[@]}"; do grep -aq '^STOP_OK' "$EVID/soutstop.$n" || die "self outage test: $n would not release mxfs: $(tail -1 "$EVID/soutstop.$n")"; done
    out=$(ssh_n "$N1" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/sout_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "self outage test: chk_mxfs after the recovery: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "  cold chk_mxfs clean"
    install_fencing
    say "self outage test: passed (the rig's node fence is configured again; MXFS left unmounted)"
}

# Something other than MeshXFS promotes DRBD (GitHub issue #2: Pacemaker's
# promotable DRBD clone had both nodes Primary).  After a pair outage the
# first mount proves every recorded incarnation ended by its peer being
# Secondary on a Connected link; a peer some other promoter keeps Primary never
# gives that proof, so participant 0's mount is refused at every attempt.  Its
# boot program must say so: at its start when it can see the other promoter
# (`become-primary-on`, or a Pacemaker resource for the DRBD resource or its
# device), else after the first refused attempt (a `drbdadm primary` by hand).
#   promoter-test pacemaker  corosync + Pacemaker on the pair, a promotable
#                            ocf:linbit:drbd clone with promoted-max=2
#   promoter-test become     `become-primary-on both` in the resource, which
#                            DRBD's own service (drbdadm sh-b-pri) acts on
#   promoter-test manual     `drbdadm primary` on participant 1 by hand
# The pair outage, then participant 1 promoted by that promoter, then the boot
# program on participant 0 alone, as on the tester's proxmox01.
# PROMOTER_CONTROL=<file>: the boot program run is that file instead of this
# tree's (the control arm: the program before the fix), and the test asserts
# that it never mounts and never names the cause in PROMOTER_CONTROL_WINDOW.
# Either way the promoter is then removed as the message says, participant 1
# demoted, and both boot programs of this tree must mount with every fsynced
# file intact and a cold chk_mxfs clean.
PCMK_PKGS="pacemaker resource-agents-base"
# apt: Pacemaker and its libraries (~15 MB) from the Ubuntu mirror, and dpkg
PCMK_APT_BUDGET=240
# From power-on to Pacemaker holding both nodes Primary: the boot (~30 s),
# corosync's membership (seconds), Pacemaker's DC election (dc-deadtime 20 s),
# DRBD connecting and resyncing two crashed primaries' activity-log extents,
# and the clone's probe and promotions: ~75 s, twice over.
PCMK_PROMOTE_BUDGET=150
# The boot program refuses before it touches DRBD: its config checks and
# one cibadmin query, seconds.
PROMOTER_REFUSE_BUDGET=30
# The module's refusal comes after the scan window (~64 s) and its 120 s
# startup-fence bound (self-outage-test, SELF_OUTAGE_PEER_PRIMARY=1); the
# boot program's own report of the cause follows at once.
PROMOTER_MANUAL_BUDGET=240
# The control arm is watched across two refused attempts: 184 s each and the
# 15 s backoff between them, with margin.
PROMOTER_CONTROL_WINDOW=420
pacemaker_up() {  # <p0> <p1>: Pacemaker on both nodes, promoting DRBD $RES on both
    local n out
    both pcmkpkg "dpkg -s $PCMK_PKGS >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive timeout $PCMK_APT_BUDGET apt-get -y -q install $PCMK_PKGS >/dev/null 2>&1; dpkg-query -W pacemaker && command -v cibadmin >/dev/null && echo PCMK_PKG_OK" $((PCMK_APT_BUDGET + 30))
    for n in "${NODES[@]}"; do grep -aq '^PCMK_PKG_OK' "$EVID/pcmkpkg.$n" || die "pacemaker packages on $n: $(tail -2 "$EVID/pcmkpkg.$n" | tr '\n' ' ')"; done
    local conf; conf=$(base64 -w0 <<EOF
# written by scripts/drbd_rig.sh promoter-test
totem {
    version: 2
    cluster_name: mxfs-promoter-test
    transport: knet
    crypto_cipher: aes256
    crypto_hash: sha256
}
nodelist {
    node {
        name: $N1
        nodeid: 1
        ring0_addr: $(lab_addr "$N1")
    }
    node {
        name: $N2
        nodeid: 2
        ring0_addr: $(lab_addr "$N2")
    }
}
quorum {
    provider: corosync_votequorum
    two_node: 1
}
logging {
    to_syslog: yes
}
EOF
)
    both pcmkconf "systemctl stop pacemaker corosync-qdevice corosync 2>/dev/null
        [ -e /etc/corosync/corosync.conf.promoter-test ] || cp -p /etc/corosync/corosync.conf /etc/corosync/corosync.conf.promoter-test 2>/dev/null
        [ -e /etc/corosync/authkey.promoter-test ] || cp -p /etc/corosync/authkey /etc/corosync/authkey.promoter-test 2>/dev/null
        echo $conf | base64 -d > /etc/corosync/corosync.conf && rm -f /var/lib/pacemaker/cib/cib* && echo PCMK_CONF_OK" 60
    for n in "${NODES[@]}"; do grep -aq '^PCMK_CONF_OK' "$EVID/pcmkconf.$n" || die "corosync.conf on $n: $(tail -1 "$EVID/pcmkconf.$n")"; done
    out=$(ssh_n "$N1" "corosync-keygen -l >/dev/null 2>&1; base64 -w0 /etc/corosync/authkey" 30)
    [ ${#out} -gt 100 ] || die "corosync authkey on $N1: $out"
    ssh_n "$N2" "umask 077; echo $out | base64 -d > /etc/corosync/authkey && chmod 400 /etc/corosync/authkey && echo KEY_OK" 20 | grep -q KEY_OK || die "corosync authkey on $N2"
    both pcmkstart "systemctl enable -q corosync pacemaker && systemctl restart corosync && systemctl restart pacemaker && echo PCMK_STARTED" 90
    for n in "${NODES[@]}"; do grep -aq '^PCMK_STARTED' "$EVID/pcmkstart.$n" || die "pacemaker start on $n: $(tail -2 "$EVID/pcmkstart.$n" | tr '\n' ' ')"; done
    # the cluster's properties and the clone, once both nodes are online
    out=$(ssh_n "$N1" "for i in \$(seq 1 60); do crm_mon -1 2>/dev/null | grep -q 'Online: \[ $N1 $N2 \]\|Online: \[ $N2 $N1 \]' && break; sleep 2; done
        crm_mon -1 2>&1 | grep -a 'Online:'
        crm_attribute -t crm_config -n stonith-enabled -v false && crm_attribute -t crm_config -n no-quorum-policy -v ignore &&
        crm_attribute -t crm_config -n start-failure-is-fatal -v false && crm_attribute -t crm_config -n cluster-recheck-interval -v 10s &&
        cibadmin --create --scope resources --xml-text '<clone id=\"p_drbd-clone\"><meta_attributes id=\"p_drbd-clone-meta\"><nvpair id=\"p_drbd-clone-promotable\" name=\"promotable\" value=\"true\"/><nvpair id=\"p_drbd-clone-pmax\" name=\"promoted-max\" value=\"2\"/><nvpair id=\"p_drbd-clone-pnmax\" name=\"promoted-node-max\" value=\"1\"/><nvpair id=\"p_drbd-clone-cmax\" name=\"clone-max\" value=\"2\"/><nvpair id=\"p_drbd-clone-cnmax\" name=\"clone-node-max\" value=\"1\"/><nvpair id=\"p_drbd-clone-notify\" name=\"notify\" value=\"true\"/><nvpair id=\"p_drbd-clone-ftimeout\" name=\"failure-timeout\" value=\"10s\"/></meta_attributes><primitive id=\"p_drbd\" class=\"ocf\" provider=\"linbit\" type=\"drbd\"><instance_attributes id=\"p_drbd-params\"><nvpair id=\"p_drbd-res\" name=\"drbd_resource\" value=\"$RES\"/></instance_attributes><operations><op id=\"p_drbd-mon-p\" name=\"monitor\" interval=\"29s\" role=\"Promoted\"/><op id=\"p_drbd-mon-u\" name=\"monitor\" interval=\"31s\" role=\"Unpromoted\"/></operations></primitive></clone>' && echo PCMK_RES_OK" 180)
    echo "$out" > "$EVID/pcmk_resources"
    grep -q PCMK_RES_OK <<<"$out" || die "pacemaker resources: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "  Pacemaker on both ($(grep -a 'Online:' <<<"$out" | head -1 | tr -s ' ')): promotable clone p_drbd-clone of ocf:linbit:drbd, promoted-max=2"
}
pacemaker_down() {  # Pacemaker stopped without touching DRBD, its configuration gone, corosync's restored
    both pcmkdown "crm_attribute -t crm_config -n maintenance-mode -v true >/dev/null 2>&1; sleep 2
        systemctl disable -q --now pacemaker 2>/dev/null; systemctl disable -q --now corosync 2>/dev/null
        rm -f /var/lib/pacemaker/cib/cib*
        [ -e /etc/corosync/corosync.conf.promoter-test ] && mv /etc/corosync/corosync.conf.promoter-test /etc/corosync/corosync.conf
        [ -e /etc/corosync/authkey.promoter-test ] && mv /etc/corosync/authkey.promoter-test /etc/corosync/authkey
        systemctl is-active -q pacemaker && echo PCMK_STILL_UP || echo PCMK_DOWN" 90
    local n
    for n in "${NODES[@]}"; do grep -aq '^PCMK_DOWN' "$EVID/pcmkdown.$n" || die "pacemaker teardown on $n: $(tail -1 "$EVID/pcmkdown.$n")"; done
}
step_promoter_test() {
    local how=${1:-} out n p0 p1 a1 a2 n1sum n2sum t0 i ctl=${PROMOTER_CONTROL:-} want st
    case "$how" in pacemaker|become|manual) ;; *) die "promoter-test <pacemaker|become|manual>" ;; esac
    [ -z "$ctl" ] || [ -s "$ctl" ] || die "promoter test: PROMOTER_CONTROL=$ctl is not a file"
    # A lap that died after pacemaker_up left Pacemaker promoting DRBD, which
    # re-promoted the pair under the next `down`/`up` (drbdprom3, 2026-10-21).
    both pcmkleft "systemctl is-active -q pacemaker && echo PCMK_LEFT || echo PCMK_NONE" 15
    if grep -aqh '^PCMK_LEFT' "$EVID"/pcmkleft.*; then
        say "  Pacemaker left running by an earlier lap; taking it down first"
        pacemaker_down
    fi
    # and a become-primary-on line one left in the resource (drbdprom5 lap 5)
    both becomeleft "grep -q become-primary-on /etc/drbd.d/$RES.res && sed -i '/become-primary-on/d' /etc/drbd.d/$RES.res && sync && echo BECOME_LEFT; true" 15
    grep -aqh '^BECOME_LEFT' "$EVID"/becomeleft.* && say "  become-primary-on left in the resource by an earlier lap; removed"
    need_dual_primary
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        p0=$N1; p1=$N2
    else
        p0=$N2; p1=$N1
    fi
    step_mxfs
    install_self_authority
    if [ -n "$ctl" ]; then
        cp "$ctl" "$EVID/control_program"
        for n in "${NODES[@]}"; do
            # synced: the pair outage below cuts the power seconds later, inside
            # ext4's 5 s commit, and an unsynced rename came back as the program
            # it replaced (lap 7 of drbd_promoter_ab.queue ran this tree's)
            timeout 30 "$SSH" "$(lab_addr "$n")" "cat > /usr/sbin/mxfs-drbd-fence-self.new && chmod 755 /usr/sbin/mxfs-drbd-fence-self.new && mv /usr/sbin/mxfs-drbd-fence-self.new /usr/sbin/mxfs-drbd-fence-self && sync" < "$ctl" \
                || die "promoter test: installing the control program on $n failed"
        done
        say "  CONTROL ARM: the boot program is $ctl (sha256 $(sha256sum "$ctl" | cut -c1-16))"
    fi
    say "promoter test ($how$([ -n "$ctl" ] && echo ", control")): participant 0 $p0, participant 1 $p1"
    case "$how" in
        pacemaker) pacemaker_up "$p0" "$p1" ;;
        become)
            both become "sed -i '/become-primary-on/d; 0,/^resource $RES {/s//resource $RES {\n    startup { become-primary-on both; }/' /etc/drbd.d/$RES.res && drbdadm dump $RES | grep -c become-primary-on" 20
            for n in "${NODES[@]}"; do [ "$(tail -1 "$EVID/become.$n")" -ge 1 ] 2>/dev/null || die "promoter test: become-primary-on not in $n's resource: $(cat "$EVID/become.$n")"; done
            say "  become-primary-on both in the resource on both nodes" ;;
    esac
    out=$(ssh_n "$N1" "mkdir -p $MNT/prom/n1 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/prom/n1/f\$i; done && sync -f $MNT && cd $MNT/prom/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    n1sum=$(tail -1 <<<"$out")
    out=$(ssh_n "$N2" "mkdir -p $MNT/prom/n2 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/prom/n2/f\$i; done && sync -f $MNT && cd $MNT/prom/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    n2sum=$(tail -1 <<<"$out")
    [ ${#n1sum} = 32 ] && [ ${#n2sum} = 32 ] || die "promoter test: could not record checksums ($n1sum / $n2sum)"
    # Everything this test changed on the nodes' root filesystems (the
    # program, the resource file) synced before the power cut: an edit made
    # 34 s before the cut came back as the file it replaced (drbdprom4 lap 3).
    both presync "sync && echo SYNCED" 60
    for n in "${NODES[@]}"; do grep -aq '^SYNCED' "$EVID/presync.$n" || die "promoter test: sync on $n: $(tail -1 "$EVID/presync.$n")"; done
    say "  sets $n1sum / $n2sum fsynced; destroying both nodes at once"
    local dpids=()
    for n in "${NODES[@]}"; do timeout 60 virsh -c qemu:///system destroy "$n" >/dev/null 2>&1 & dpids+=($!); done
    wait "${dpids[@]}"
    for n in "${NODES[@]}"; do
        [ "$(timeout 20 virsh -c qemu:///system domstate "$n")" = "shut off" ] || die "promoter test: $n is not off"
    done
    "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$EVID/prom_power" 2>&1 || die "promoter test: boot: $(tail -1 "$EVID/prom_power")"
    if [ "$how" = become ]; then
        out=$(ssh_n "$p1" "drbdadm dump $RES | grep -c become-primary-on" 15)
        [ "${out:-0}" -ge 1 ] 2>/dev/null || die "promoter test: become-primary-on is not in $p1's resource after the outage (${out:-no answer})"
    fi
    local KO_MD5; KO_MD5=$(md5sum "$KO" | awk '{print $1}')
    both promprep "$NODE_DRBD_UP
        mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
        MXFS_NO_MOUNT=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1 | grep -a NODE_PREP" 150
    for n in "${NODES[@]}"; do
        grep -aq '^NODE_PREP_OK' "$EVID/promprep.$n" || die "promoter test: $n: $(tail -1 "$EVID/promprep.$n")"
        self_dyndbg "$n" narrow || die "promoter test: cannot narrow the debug sites on $n"
    done
    # the boot program the outage left on participant 0 is the one this arm measures
    want=$(sha256sum "${ctl:-$REPO/tools/mxfs_drbd_fence_self.py}" | cut -c1-64)
    out=$(ssh_n "$p0" "sha256sum /usr/sbin/mxfs-drbd-fence-self | cut -c1-64" 15)
    [ "$out" = "$want" ] || die "promoter test: $p0 runs a boot program with sha256 ${out:-none} after the outage, not the $([ -n "$ctl" ] && echo control || echo tree) program's $want"
    say "  $p0's boot program after the outage is the $([ -n "$ctl" ] && echo control || echo tree) program (sha256 ${want:0:16})"
    # participant 1 Primary, by the promoter under test
    case "$how" in
        pacemaker)
            out=$(ssh_n "$p1" "for i in \$(seq 1 $((PCMK_PROMOTE_BUDGET / 2))); do case \"\$(drbdadm role $RES)\" in Primary/*) break ;; esac; sleep 2; done; drbdadm role $RES; crm_mon -1 2>&1 | grep -aE 'Promoted|Unpromoted|Masters|Slaves' | tr -s ' '" $((PCMK_PROMOTE_BUDGET + 20))) ;;
        become)
            out=$(ssh_n "$p1" "for i in \$(seq 1 60); do [ \"\$(drbdadm cstate $RES)\" = Connected ] && [ \"\$(drbdadm dstate $RES)\" = UpToDate/UpToDate ] && break; sleep 2; done
                drbdadm sh-b-pri $RES 2>&1 | tail -1; drbdadm role $RES" 150) ;;
        manual)
            out=$(ssh_n "$p1" "for i in \$(seq 1 60); do [ \"\$(drbdadm cstate $RES)\" = Connected ] && [ \"\$(drbdadm dstate $RES)\" = UpToDate/UpToDate ] && break; sleep 2; done
                drbdadm primary $RES 2>&1 | tail -1; drbdadm role $RES" 150) ;;
    esac
    echo "$out" > "$EVID/prom_p1_role"
    grep -q '^Primary/' <<<"$out" || die "promoter test: $p1 is not Primary under the $how promoter: $(tr '\n' ' ' <<<"$out")"
    say "  $p1 (participant 1) Primary under the $how promoter: $(tr '\n' ' ' <<<"$out" | cut -c1-200)"
    out=$(ssh_n "$p0" "echo '<5>mxfs-test: promoter-test boot' > /dev/kmsg
        systemctl reset-failed mxfs-rig-boot 2>/dev/null
        systemd-run --unit=mxfs-rig-boot --property=RemainAfterExit=yes --setenv=GUEST_WAIT=0 /usr/sbin/mxfs-drbd-fence-self boot $RES $MNT 2>&1 | tail -1
        echo \"BOOT_STARTED \$(drbdadm cstate $RES) \$(drbdadm dstate $RES) \$(drbdadm role $RES)\"" 30)
    grep -aq '^BOOT_STARTED' <<<"$out" || die "promoter test: $p0: the boot program did not start: $out"
    t0=$(date +%s)
    local bootlog="journalctl -b 0 --no-pager -o cat -u mxfs-rig-boot | grep -aE 'not mounting|failed \\(rc=|stepped down|mounted $DRBD_DEV|promoted it|besides MeshXFS' | cut -c1-600"
    if [ -n "$ctl" ]; then
        for i in $(seq 1 $((PROMOTER_CONTROL_WINDOW / 10))); do
            out=$(ssh_n "$p0" "$bootlog" 20)
            grep -q "mounted $DRBD_DEV" <<<"$out" && die "promoter test (control): $p0 mounted while $p1 was Primary under the $how promoter: $out"
            sleep 10
        done
        out=$(ssh_n "$p0" "$bootlog" 20)
        echo "$out" > "$EVID/prom_bootlog.$p0"
        ssh_n "$p0" "grep -aE 'mxfs-test|P-BOOT-SCAN|P-DRBD-STARTUP|mxfs-drbd-fence' /root/dmesg.stream | cut -c1-400" 30 > "$EVID/prom_kernlog.$p0"
        local refused; refused=$(grep -c 'failed (rc=' <<<"$out")
        [ "$refused" -ge 1 ] || die "promoter test (control): $p0's boot program reported no refused attempt in ${PROMOTER_CONTROL_WINDOW}s: $(tail -3 <<<"$out" | tr '\n' ' ')"
        grep -qE 'promoted it|besides MeshXFS' <<<"$out" && die "promoter test (control): the control program named the outside promoter: $out"
        grep -q "peer is 'Primary'" "$EVID/prom_kernlog.$p0" || die "promoter test (control): the module never reported the peer Primary: $(grep -aoE 'P-DRBD-STARTUP-[A-Z-]+' "$EVID/prom_kernlog.$p0" | sort | uniq -c | tr '\n' ' ')"
        out=$(ssh_n "$p1" "drbdadm role $RES" 15)
        say "  CONTROL: $p0 not mounted after ${PROMOTER_CONTROL_WINDOW}s, $refused refused attempt(s), the module waiting on \"the peer is 'Primary'\", nothing naming the promoter; $p1 still $out"
        # The control program is still retrying, its mount inside the module's
        # waits: a SIGTERM stop waits out systemd's 90 s escalation.  SIGKILL
        # ends the startup-fence wait at its next 2 s poll, but the bootstrap
        # scan before it (the heartbeat table read twice a 62 s dead window
        # apart, dlm/bootstrap.c) checks no signal, so ~64 s plus the poll:
        # ~70 s, twice over.
        out=$(ssh_n "$p0" "systemctl kill --signal=KILL mxfs-rig-boot 2>/dev/null; t=\$(date +%s)
            for i in \$(seq 1 140); do case \"\$(systemctl is-active mxfs-rig-boot)\" in inactive|failed) break ;; esac; sleep 1; done
            systemctl is-active mxfs-rig-boot; echo ended_after=\$(( \$(date +%s) - t ))s; drbdadm role $RES" 150)
        grep -q '^inactive\|^failed' <<<"$out" || die "promoter test (control): the control boot program on $p0 did not end within 140 s of SIGKILL: $(tr '\n' ' ' <<<"$out")"
        say "  control boot program on $p0 ended: $(tr '\n' ' ' <<<"$out")"
    else
        case "$how" in
            pacemaker) want="besides MeshXFS, Pacemaker, through its resource p_drbd" ;;
            become) want="besides MeshXFS, DRBD's own service, from \`become-primary-on\`" ;;
            manual) want="something other than MeshXFS promoted it" ;;
        esac
        local budget=$PROMOTER_REFUSE_BUDGET
        [ "$how" = manual ] && budget=$PROMOTER_MANUAL_BUDGET
        for i in $(seq 1 $((budget / 5))); do
            out=$(ssh_n "$p0" "$bootlog" 20)
            grep -qF "$want" <<<"$out" && break
            grep -q "mounted $DRBD_DEV" <<<"$out" && die "promoter test: $p0 mounted while $p1 was Primary under the $how promoter: $out"
            sleep 5
        done
        echo "$out" > "$EVID/prom_bootlog.$p0"
        ssh_n "$p0" "grep -aE 'mxfs-test|P-BOOT-SCAN|P-DRBD-STARTUP|mxfs-drbd-fence' /root/dmesg.stream | cut -c1-400" 30 > "$EVID/prom_kernlog.$p0"
        grep -qF "$want" <<<"$out" || die "promoter test: $p0's boot program did not name the $how promoter within ${budget}s: $(ssh_n "$p0" "systemctl is-active mxfs-rig-boot; journalctl -b 0 --no-pager -o cat -u mxfs-rig-boot | tail -3" 20 | tr '\n' ' ')"
        if [ "$how" != manual ]; then
            st=$(ssh_n "$p0" "systemctl is-failed mxfs-rig-boot; cat /run/mxfs/drbd-boot.$RES" 15 | tr '\n' ' ')
            grep -q '^failed refused' <<<"$st" || die "promoter test: $p0's boot program named the promoter but did not stop refused: $st"
        fi
        say "  $p0 named it at +$(( $(date +%s) - t0 )) s: $(grep -F "$want" <<<"$out" | head -1 | cut -c1-400)"
    fi
    # The remedy the message gives: the promoter gone, participant 1 Secondary,
    # then the boot programs of this tree on both nodes.
    case "$how" in
        pacemaker) pacemaker_down ;;
        become) both unbecome "sed -i '/become-primary-on/d' /etc/drbd.d/$RES.res && drbdadm dump $RES | grep -c become-primary-on" 20 ;;
    esac
    install_self_authority
    out=$(ssh_n "$p1" "drbdadm secondary $RES 2>&1 | tail -1; drbdadm role $RES" 30)
    grep -q '^Secondary/' <<<"$out" || die "promoter test: could not demote $p1: $out"
    both prombootb "systemctl stop mxfs-rig-boot 2>/dev/null; systemctl reset-failed mxfs-rig-boot 2>/dev/null
        systemd-run --unit=mxfs-rig-boot --property=RemainAfterExit=yes --setenv=GUEST_WAIT=0 /usr/sbin/mxfs-drbd-fence-self boot $RES $MNT 2>&1 | tail -1; echo BOOT_STARTED" 30
    for n in "${NODES[@]}"; do grep -aq '^BOOT_STARTED' "$EVID/prombootb.$n" || die "promoter test: $n: the boot program did not start: $(tail -1 "$EVID/prombootb.$n")"; done
    say "  promoter removed, $p1 demoted, this tree's boot program started on both"
    local done_n
    t0=$(date +%s)
    for i in $(seq 1 $((SELF_OUTAGE_BUDGET / 5))); do
        both promstate "echo \"\$(systemctl is-active mxfs-rig-boot 2>/dev/null) \$(drbdadm cstate $RES 2>/dev/null) \$(drbdadm dstate $RES 2>/dev/null) \$(drbdadm role $RES 2>/dev/null) MNT=\$(awk '\$3 == \"mxfs\" && \$1 == \"$DRBD_DEV\" {print \$2}' /proc/mounts | head -1)\"" 15
        done_n=0
        for n in "${NODES[@]}"; do
            case "$(cat "$EVID/promstate.$n")" in *" MNT=$MNT"|failed*|inactive*) done_n=$((done_n + 1)) ;; esac
        done
        [ "$done_n" = 2 ] && break
        sleep 5
    done
    for n in "${NODES[@]}"; do
        ssh_n "$n" "journalctl -b 0 --no-pager -o short-iso -u mxfs-rig-boot -t mxfs-drbd-fence | cut -c1-400 | tail -60" 30 > "$EVID/prom_bootlog_after.$n"
        ssh_n "$n" "gzip -c /root/dmesg.stream | base64 -w 76" 60 | base64 -d > "$EVID/prom_dmesg_stream.$n.gz"
        grep -q " MNT=$MNT\$" "$EVID/promstate.$n" \
            || die "promoter test: $n did not mount within ${SELF_OUTAGE_BUDGET}s of the promoter's removal: $(cat "$EVID/promstate.$n") (evidence $EVID)"
    done
    say "  both mounted $(( $(date +%s) - t0 )) s after the promoter's removal"
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "cd $MNT/prom/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/prom/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32; touch $MNT/prom/after.$n && rm $MNT/prom/after.$n && echo FS_OK" 60)
        [ "$(sed -n 1p <<<"$out")" = "$n1sum" ] && [ "$(sed -n 2p <<<"$out")" = "$n2sum" ] \
            || die "promoter test: $n reads different data after the outage: $out"
        grep -q FS_OK <<<"$out" || die "promoter test: $n cannot write after the outage: $out"
    done
    say "  every fsynced file of both nodes intact on both, and both write"
    both promstop "systemctl stop mxfs-rig-boot 2>/dev/null; systemctl reset-failed mxfs-rig-boot 2>/dev/null; $NODE_UNMOUNT; echo STOP_OK" 120
    for n in "${NODES[@]}"; do grep -aq '^STOP_OK' "$EVID/promstop.$n" || die "promoter test: $n would not release mxfs: $(tail -1 "$EVID/promstop.$n")"; done
    out=$(ssh_n "$N1" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/prom_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "promoter test: chk_mxfs after the recovery: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "  cold chk_mxfs clean"
    install_fencing
    say "promoter test ($how$([ -n "$ctl" ] && echo ", control")): passed (the rig's node fence is configured again; MXFS left unmounted)"
}

# The survivor of a built-in exclusion restarts while its peer is still down,
# as the physical pair did on 2026-10-06: pve2's hardware dead, pve1 reset, and
# pve1 never mounted again.  The victim is destroyed and the survivor recovers
# it; then
#   SELF_RESTART=held      (default) the survivor still holds its exclusion
#   SELF_RESTART=released  the victim comes back first with DRBD down, the
#                          guard releases it on its answer (no MXFS), and it
#                          is destroyed again before it ever connects -- pve1's
#                          history, which leaves the survivor no inhibit, only
#                          DRBD's record of the peer as Outdated
# The survivor is destroyed too and booted alone, through what a PVE host
# starts at boot: the guard, DRBD, the boot program.  It must mount alone with
# every fsynced file, its own since the victim's death included; then the
# victim boots, is released, resyncs and mounts through its boot program.
#
# From the boot program's start to mounted alone: the grace the peer gets to
# connect when the survivor has to exclude it itself (30 s), then the
# bootstrap reads the heartbeat table twice a dead window apart (2 x 64 s) and
# replays the survivor's own slice (~5 s): ~165 s, twice that.
SELF_RESTART_BUDGET=330
step_self_restart_test() {
    local out t0 surv vict a1 a2 n ssum vsum asum ep mode=${SELF_RESTART:-held}
    case "$mode" in held|released|answering) ;; *) die "self restart test: SELF_RESTART must be held, released or answering" ;; esac
    need_dual_primary
    need_mounted || die "self restart test: MXFS is not mounted on both nodes (scripts/drbd_rig.sh mxfs)"
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        surv=$N1; vict=$N2
    else
        surv=$N2; vict=$N1
    fi
    install_self_authority
    say "self restart test ($mode): survivor $surv (participant 0), victim $vict"
    for n in "$surv" "$vict"; do self_dyndbg "$n" narrow || die "self restart test: cannot narrow the debug sites on $n"; done
    out=$(ssh_n "$surv" "mkdir -p $MNT/srestart/s && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/srestart/s/f\$i; done && sync -f $MNT && cd $MNT/srestart/s && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    ssum=$(tail -1 <<<"$out")
    out=$(ssh_n "$vict" "mkdir -p $MNT/srestart/v && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/srestart/v/f\$i; done && sync -f $MNT && cd $MNT/srestart/v && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    vsum=$(tail -1 <<<"$out")
    [ ${#ssum} = 32 ] && [ ${#vsum} = 32 ] || die "self restart test: could not record checksums ($ssum / $vsum)"

    ssh_n "$surv" "dmesg -C; echo '<5>mxfs-test: self-restart kill $vict' > /dev/kmsg" 10 >/dev/null
    t0=$(date +%s)
    timeout 60 virsh -c qemu:///system destroy "$vict" >/dev/null 2>&1 || die "self restart test: virsh destroy $vict failed"
    out=$(ssh_n "$surv" "for i in \$(seq 1 $SELF_RECOVER_BUDGET); do dmesg | grep -q 'P163-RECOVERY-COMPLETE' && { echo RECOVERED; exit 0; }; sleep 1; done; echo NOT_RECOVERED" $((SELF_RECOVER_BUDGET + 20)))
    grep -q '^RECOVERED' <<<"$out" || die "self restart test: $surv did not recover $vict within ${SELF_RECOVER_BUDGET}s"
    say "  $vict destroyed; $surv recovered it in $(( $(date +%s) - t0 ))s"
    # a set only the survivor holds: written after the victim died
    out=$(ssh_n "$surv" "mkdir -p $MNT/srestart/a && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/srestart/a/f\$i; done && sync -f $MNT && cd $MNT/srestart/a && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    asum=$(tail -1 <<<"$out")
    [ ${#asum} = 32 ] || die "self restart test: the survivor could not write alone: $out"
    ep=$(ssh_n "$surv" "sed -n 's/.*\"episode\": *\"\\([^\"]*\\)\".*/\\1/p' /var/lib/mxfs/drbd-inhibit.$RES.json" 10)
    [ -n "$ep" ] || die "self restart test: $surv holds no inhibit after excluding $vict"

    if [ "$mode" = released ]; then
        ssh_n "$surv" "systemctl stop mxfs-rig-guard 2>/dev/null; systemd-run --unit=mxfs-rig-guard --collect /usr/sbin/mxfs-drbd-fence-self guard >/dev/null 2>&1 && echo GUARD_OK" 20 | grep -q GUARD_OK \
            || die "self restart test: cannot start the guard on $surv"
        "$REPO/scripts/lab_power.sh" up "$vict" > "$EVID/srestart_power.$vict" 2>&1 || die "self restart test: $vict did not boot: $(tail -1 "$EVID/srestart_power.$vict")"
        out=$(ssh_n "$surv" "for i in \$(seq 1 60); do grep -qE 'result=RELEASED .*episode=$ep' /var/lib/mxfs/drbd-fence.$RES && { grep -E 'result=RELEASED .*episode=$ep' /var/lib/mxfs/drbd-fence.$RES | tail -1; exit 0; }; sleep 1; done; echo NOT_RELEASED" 75)
        grep -q 'result=RELEASED' <<<"$out" || die "self restart test: the guard did not release $vict within 60 s of its boot"
        say "  $vict booted with DRBD down; the guard released it: ${out##*result=RELEASED }"
        ssh_n "$surv" "systemctl stop mxfs-rig-guard 2>/dev/null; drbdadm cstate $RES; drbdadm dstate $RES; ls /var/lib/mxfs" 20 > "$EVID/srestart_released"
        timeout 60 virsh -c qemu:///system destroy "$vict" >/dev/null 2>&1 || die "self restart test: virsh destroy $vict (again) failed"
        say "  $vict destroyed again before it ever connected; $surv: $(head -2 "$EVID/srestart_released" | tr '\n' ' ')"
    elif [ "$mode" = answering ]; then
        # The victim is up and answers over ssh, with DRBD down, for the whole
        # of the survivor's restart: pve2 on 2026-10-06.  The survivor's guard
        # must not release it while the survivor's mount depends on the
        # exclusion.
        "$REPO/scripts/lab_power.sh" up "$vict" > "$EVID/srestart_power.$vict" 2>&1 || die "self restart test: $vict did not boot: $(tail -1 "$EVID/srestart_power.$vict")"
        say "  $vict is up with DRBD down, and stays up through $surv's restart"
    fi

    timeout 60 virsh -c qemu:///system destroy "$surv" >/dev/null 2>&1 || die "self restart test: virsh destroy $surv failed"
    "$REPO/scripts/lab_power.sh" up "$surv" > "$EVID/srestart_power.$surv" 2>&1 || die "self restart test: $surv did not boot: $(tail -1 "$EVID/srestart_power.$surv")"
    # What a PVE host starts at boot, in its order: the guard (before DRBD:
    # it re-applies a held isolation), DRBD's resource, then the boot program.
    local KO_MD5; KO_MD5=$(md5sum "$KO" | awk '{print $1}')
    out=$(ssh_n "$surv" "systemd-run --unit=mxfs-rig-guard --collect /usr/sbin/mxfs-drbd-fence-self guard >/dev/null 2>&1 && echo GUARD_OK
        $NODE_DRBD_UP
        mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
        MXFS_NO_MOUNT=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1 | grep -a NODE_PREP" 150)
    echo "$out" > "$EVID/srestart_prep.$surv"
    grep -q GUARD_OK <<<"$out" && grep -aq '^NODE_PREP_OK' <<<"$out" || die "self restart test: $surv's boot: $(tail -2 <<<"$out" | tr '\n' ' ')"
    self_dyndbg "$surv" narrow || die "self restart test: cannot narrow the debug sites on $surv"
    out=$(ssh_n "$surv" "echo '<5>mxfs-test: self-restart boot' > /dev/kmsg; systemctl reset-failed mxfs-rig-boot 2>/dev/null
        systemd-run --unit=mxfs-rig-boot --property=RemainAfterExit=yes --setenv=GUEST_WAIT=0 /usr/sbin/mxfs-drbd-fence-self boot $RES $MNT 2>&1 | tail -1
        echo \"BOOT_STARTED \$(drbdadm cstate $RES) \$(drbdadm dstate $RES) \$(drbdadm role $RES) inhibit=\$(ls /var/lib/mxfs | grep -c inhibit)\"" 30)
    grep -aq '^BOOT_STARTED' <<<"$out" || die "self restart test: $surv: the boot program did not start: $out"
    say "  $surv booted alone and started its boot program: $(grep -a '^BOOT_STARTED' <<<"$out" | cut -d' ' -f2-)"
    t0=$(date +%s)
    out=$(ssh_n "$surv" "for i in \$(seq 1 $((SELF_RESTART_BUDGET / 5))); do
            m=\$(awk '\$3 == \"mxfs\" && \$1 == \"$DRBD_DEV\" {print \$2}' /proc/mounts | head -1)
            [ \"\$m\" = $MNT ] && { echo MOUNTED; exit 0; }
            systemctl is-failed -q mxfs-rig-boot && { echo BOOT_FAILED; exit 0; }
            sleep 5
        done; echo NOT_MOUNTED" $((SELF_RESTART_BUDGET + 30)))
    ssh_n "$surv" "journalctl -b 0 --no-pager -o short-iso -u mxfs-rig-boot -u mxfs-rig-guard -t mxfs-drbd-fence | cut -c1-400 | tail -40; tail -5 /var/lib/mxfs/drbd-fence.$RES" 30 > "$EVID/srestart_bootlog.$surv"
    ssh_n "$surv" "grep -aE 'mxfs-test|P-BOOT-|P-DRBD-|P236-FENCE|P238-|P163-|P-RBLK-|P240-RBLK-|mxfs-drbd-fence' /root/dmesg.stream | sed 's/^\\(\\[[ 0-9.]*\\]\\).*\\(mxfs[-: ]\\|XFS\\)/\\1 \\2/' | cut -c1-300" 30 > "$EVID/srestart_kernlog.$surv"
    grep -q '^MOUNTED' <<<"$out" || die "self restart test: $surv did not mount alone within ${SELF_RESTART_BUDGET}s of its boot program's start ($(tail -1 <<<"$out")): $(grep -a 'mxfs-drbd-fence' "$EVID/srestart_bootlog.$surv" | tail -2 | cut -c1-300 | tr '\n' ' ') (evidence $EVID)"
    say "  $surv mounted alone $(( $(date +%s) - t0 ))s after its boot program started: $(grep -aoE 'P-DRBD-STARTUP-[A-Z-]+ [^—]*' "$EVID/srestart_kernlog.$surv" | head -1 | cut -c1-160)"
    grep -qE "$RBLK_REFUSED" "$EVID/srestart_kernlog.$surv" && die "self restart test: $surv refused operations as RECOVERY_BLOCKED"
    out=$(ssh_n "$surv" "for d in s v a; do cd $MNT/srestart/\$d && md5sum f* | sort -k2 | md5sum | cut -c1-32; done; touch $MNT/srestart/after && rm $MNT/srestart/after && echo FS_OK" 60)
    [ "$(sed -n 1p <<<"$out")" = "$ssum" ] && [ "$(sed -n 2p <<<"$out")" = "$vsum" ] && [ "$(sed -n 3p <<<"$out")" = "$asum" ] \
        || die "self restart test: $surv alone reads different data: $out (written $ssum $vsum $asum)"
    grep -q FS_OK <<<"$out" || die "self restart test: $surv cannot write alone: $out"
    say "  every fsynced file of both nodes, and the survivor's own since, intact on $surv alone, which writes"

    # The victim returns as a PVE host does: DRBD up, then its boot program,
    # which waits until the survivor's guard releases it and DRBD has resynced.
    t0=$(date +%s)
    "$REPO/scripts/lab_power.sh" up "$vict" > "$EVID/srestart_power2.$vict" 2>&1 || die "self restart test: $vict did not boot: $(tail -1 "$EVID/srestart_power2.$vict")"
    if [ "$mode" = answering ]; then
        grep -q 'result=RELEASED' "$EVID/srestart_bootlog.$surv" \
            && say "  $surv's guard released $vict only after its own mount: $(grep -a 'released' "$EVID/srestart_bootlog.$surv" | tail -1 | cut -c1-200)"
    fi
    out=$(ssh_n "$vict" "$NODE_DRBD_UP
        mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
        MXFS_NO_MOUNT=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1 | grep -a NODE_PREP
        systemctl reset-failed mxfs-rig-boot 2>/dev/null
        systemd-run --unit=mxfs-rig-boot --property=RemainAfterExit=yes --setenv=GUEST_WAIT=0 /usr/sbin/mxfs-drbd-fence-self boot $RES $MNT 2>&1 | tail -1
        echo BOOT_STARTED" 180)
    grep -aq '^NODE_PREP_OK' <<<"$out" && grep -aq '^BOOT_STARTED' <<<"$out" || die "self restart test: $vict's boot: $(tail -2 <<<"$out" | tr '\n' ' ')"
    out=$(ssh_n "$vict" "for i in \$(seq 1 $((REJOIN_BUDGET / 5))); do
            m=\$(awk '\$3 == \"mxfs\" && \$1 == \"$DRBD_DEV\" {print \$2}' /proc/mounts | head -1)
            [ \"\$m\" = $MNT ] && { echo MOUNTED; exit 0; }
            sleep 5
        done; echo \"NOT_MOUNTED \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\"" $((REJOIN_BUDGET + 30)))
    grep -q '^MOUNTED' <<<"$out" || die "self restart test: $vict did not rejoin within ${REJOIN_BUDGET}s of its boot program's start: $out"
    out=$(ssh_n "$vict" "for d in s v a; do cd $MNT/srestart/\$d && md5sum f* | sort -k2 | md5sum | cut -c1-32; done" 60)
    [ "$(sed -n 1p <<<"$out")" = "$ssum" ] && [ "$(sed -n 2p <<<"$out")" = "$vsum" ] && [ "$(sed -n 3p <<<"$out")" = "$asum" ] \
        || die "self restart test: the rejoined $vict reads different data: $out"
    say "  $vict rejoined $(( $(date +%s) - t0 ))s after its power-on, and reads all three sets identically"

    both srestop "systemctl stop mxfs-rig-guard 2>/dev/null; systemctl stop mxfs-rig-boot 2>/dev/null; systemctl reset-failed mxfs-rig-boot 2>/dev/null; $NODE_UNMOUNT; echo STOP_OK" 120
    for n in "${NODES[@]}"; do grep -aq '^STOP_OK' "$EVID/srestop.$n" || die "self restart test: $n would not release mxfs: $(tail -1 "$EVID/srestop.$n")"; done
    out=$(ssh_n "$surv" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/srestart_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "self restart test: chk_mxfs: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "  cold chk_mxfs clean"
    install_fencing
    say "self restart test ($mode): passed (the rig's node fence is configured again; MXFS left unmounted)"
}

# The race that let both nodes win one split under the built-in authority.
# Participant 0 is unmounted and Secondary on a Connected link (its boot
# program's state just before it promotes) when the replication link fails
# on its side alone, ssh still up.  Participant 1, Primary and mounted, must
# lose the tie-break and restart, never carry on because its peer looks idle;
# a plain drbdadm primary on participant 0 must be refused, because it holds
# no exclusion of a peer that may have carried on.  Then the link returns,
# both boot programs mount, and every fsynced file is intact on both.
PRACE_BUDGET=40         # DRBD notices the cut (2 x ping-int 3 + ping-timeout) and the handler answers
PRACE_BOOT_BUDGET=120   # participant 1 restarts 10 s after its handler; a rig node boots in ~30 s
PRACE_MOUNT_BUDGET=330  # a pair recovery after a crash mounts at ~150-160 s (self-outage-test); twice that
step_promotion_race_test() {
    local out a1 a2 p0 p1 s0 s1 b1 tcut n KO_MD5 bad=""
    need_dual_primary
    need_mounted || die "promotion race test: MXFS is not mounted on both nodes (scripts/drbd_rig.sh mxfs)"
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        p0=$N1; p1=$N2
    else
        p0=$N2; p1=$N1
    fi
    install_self_authority
    say "promotion race test: participant 0 $p0, participant 1 $p1"
    s0=$(ssh_n "$p0" "mkdir -p $MNT/prace/p0 && for i in \$(seq 1 32); do head -c 65536 /dev/urandom > $MNT/prace/p0/f\$i; done && sync -f $MNT && cd $MNT/prace/p0 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60 | tail -1)
    s1=$(ssh_n "$p1" "mkdir -p $MNT/prace/p1 && for i in \$(seq 1 32); do head -c 65536 /dev/urandom > $MNT/prace/p1/f\$i; done && sync -f $MNT && cd $MNT/prace/p1 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60 | tail -1)
    [ ${#s0} = 32 ] && [ ${#s1} = 32 ] || die "promotion race test: could not record checksums ($s0 / $s1)"
    out=$(ssh_n "$p0" "$NODE_UNMOUNT
        drbdadm secondary $RES 2>&1 | tail -1; echo \"P0_STATE \$(drbdadm role $RES) \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\"" 120)
    grep -q '^P0_STATE Secondary/Primary Connected UpToDate/UpToDate' <<<"$out" \
        || die "promotion race test: $p0 is not Secondary on a Connected link: $(tail -2 <<<"$out" | tr '\n' ' ')"
    b1=$(ssh_n "$p1" "cat /proc/sys/kernel/random/boot_id" 10)
    tcut=$(ssh_n "$p1" "date +%s; echo '<5>mxfs-test: promotion race: cutting the link on $p0' > /dev/kmsg" 10 | head -1)
    ssh_n "$p0" "iptables -I INPUT -p tcp --dport $DRBD_PORT -j DROP; iptables -I INPUT -p tcp --sport $DRBD_PORT -j DROP; echo CUT" 15 | grep -q CUT \
        || die "promotion race test: could not cut the link on $p0"
    say "  $p0 unmounted and Secondary; the replication link cut on $p0 alone (ssh up)"
    # participant 1's handler decides first (it is the one that is Primary);
    # then participant 0 is promoted by hand, as its boot program would be
    out=$(ssh_n "$p1" "for i in \$(seq 1 $PRACE_BUDGET); do r=\$(awk -v t=$tcut '\$1 >= t && / result=(TIEBREAK_LOST|EXCLUDED) / {print \$5}' /var/lib/mxfs/drbd-fence.$RES | tail -1); [ -n \"\$r\" ] && { echo \"P1_DECIDED \$r\"; exit 0; }; sleep 1; done; echo P1_UNDECIDED" $((PRACE_BUDGET + 15)))
    echo "$out" > "$EVID/prace_p1"
    out=$(ssh_n "$p0" "echo \"BEFORE \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\"; drbdadm primary $RES 2>&1 | tail -1; echo \"ROLE=\$(drbdadm role $RES) INHIBIT=\$(ls /var/lib/mxfs | grep -c inhibit)\"" 90)
    echo "$out" > "$EVID/prace_promote.$p0"
    case "$(cat "$EVID/prace_p1")" in
        *"result=TIEBREAK_LOST"*) say "  $p1 lost the tie-break: its I/O froze, and it restarts because it was mounted" ;;
        *"result=EXCLUDED"*) bad="$bad; $p1 carried on: it excluded $p0, which only looked idle" ;;
        *) bad="$bad; $p1 recorded no decision within ${PRACE_BUDGET}s: $(tail -1 "$EVID/prace_p1")" ;;
    esac
    if grep -q '^ROLE=Secondary' <<<"$out" && grep -q 'INHIBIT=0' <<<"$out"; then
        say "  a plain drbdadm primary on $p0 was refused, and it excluded nothing: $(grep -a '^BEFORE' <<<"$out")"
    else
        bad="$bad; $p0 was promoted with the link down: $(tr '\n' ' ' <<<"$out")"
    fi
    [ -z "$bad" ] || die "promotion race test: both nodes could win this split${bad} (evidence $EVID; DRBD may now be split: scripts/drbd_rig.sh up)"

    out=$(ssh_n "$p0" "iptables -D INPUT -p tcp --dport $DRBD_PORT -j DROP; iptables -D INPUT -p tcp --sport $DRBD_PORT -j DROP; echo RESTORED" 15)
    grep -q RESTORED <<<"$out" || die "promotion race test: could not restore the link on $p0: $out"
    for i in $(seq 1 $((PRACE_BOOT_BUDGET / 5))); do
        out=$(ssh_n "$p1" "cat /proc/sys/kernel/random/boot_id" 10 | grep -E '^[0-9a-f-]{36}$')
        [ -n "$out" ] && [ "$out" != "$b1" ] && break
        sleep 5
    done
    [ -n "$out" ] && [ "$out" != "$b1" ] || die "promotion race test: $p1 did not restart within ${PRACE_BOOT_BUDGET}s"
    say "  $p1 restarted; the link is back"
    # Both come back through their boot programs, as PVE hosts do: DRBD's
    # resource up, the module loaded, then the boot program.
    KO_MD5=$(md5sum "$KO" | awk '{print $1}')
    for n in "$p0" "$p1"; do
        out=$(ssh_n "$n" "$NODE_DRBD_UP
            mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
            MXFS_NO_MOUNT=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1 | grep -a NODE_PREP
            systemctl reset-failed mxfs-rig-boot 2>/dev/null
            systemd-run --unit=mxfs-rig-boot --property=RemainAfterExit=yes --setenv=GUEST_WAIT=0 /usr/sbin/mxfs-drbd-fence-self boot $RES $MNT 2>&1 | tail -1
            echo BOOT_STARTED" 180)
        grep -aq '^NODE_PREP_OK' <<<"$out" && grep -aq '^BOOT_STARTED' <<<"$out" || die "promotion race test: $n's boot: $(tail -2 <<<"$out" | tr '\n' ' ')"
    done
    both pracemnt "for i in \$(seq 1 $((PRACE_MOUNT_BUDGET / 5))); do
            m=\$(awk '\$3 == \"mxfs\" && \$1 == \"$DRBD_DEV\" {print \$2}' /proc/mounts | head -1)
            [ \"\$m\" = $MNT ] && { echo MOUNTED; exit 0; }
            sleep 5
        done; echo \"NOT_MOUNTED \$(drbdadm cstate $RES) \$(drbdadm dstate $RES) \$(drbdadm role $RES)\"" $((PRACE_MOUNT_BUDGET + 30))
    for n in "${NODES[@]}"; do
        grep -q '^MOUNTED' "$EVID/pracemnt.$n" || die "promotion race test: $n did not mount again within ${PRACE_MOUNT_BUDGET}s: $(tail -1 "$EVID/pracemnt.$n")"
    done
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "for d in p0 p1; do cd $MNT/prace/\$d && md5sum f* | sort -k2 | md5sum | cut -c1-32; done" 60)
        [ "$(sed -n 1p <<<"$out")" = "$s0" ] && [ "$(sed -n 2p <<<"$out")" = "$s1" ] \
            || die "promotion race test: $n reads different data: $out (written $s0 $s1)"
    done
    say "  both mounted again through their boot programs; every fsynced file of both intact on both"
    both pracestop "systemctl stop mxfs-rig-boot 2>/dev/null; systemctl reset-failed mxfs-rig-boot 2>/dev/null; $NODE_UNMOUNT; echo STOP_OK" 120
    for n in "${NODES[@]}"; do grep -aq '^STOP_OK' "$EVID/pracestop.$n" || die "promotion race test: $n would not release mxfs: $(tail -1 "$EVID/pracestop.$n")"; done
    out=$(ssh_n "$p0" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/prace_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "promotion race test: chk_mxfs: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "  cold chk_mxfs clean"
    install_fencing
    say "promotion race test: passed (the rig's node fence is configured again; MXFS left unmounted)"
}

# The loser of a split restarts itself when it is Primary with nothing of MeshXFS on it
# (D-DRBD-PAIR-LOSER-FROZEN-FOR-HOURS-AFTER-A-DRBD-PROTOCOL-ERROR-SPLIT).  On the physical pair on
# 2026-10-27 GFS2, not MeshXFS, was on the resource when its replication link failed with both
# hosts up; pve2 lost the tie-break and, with no MeshXFS mount and no module reference on it, its
# fence handler did not restart it: its I/O stayed frozen ~11 h with tasks in D state.  Here both
# nodes are Primary with MeshXFS unmounted and unloaded, a raw O_DIRECT reader of the device on
# participant 1 stands in for the other filesystem (DRBD 8.4 holds every bio, reads too, while the
# device is suspended: drbd_submit_bio -> inc_ap_bio), and the link is cut on participant 1's
# side alone, ssh up.  Participant 1's /etc/mxfs/drbd-fence.conf carries
# loser_restart=$LOSER_RESTART (default primary):
#   primary  the fix: participant 1 must restart within LRT_BOOT_BUDGET of the cut
#   mxfs     the control, the handler's behaviour before the fix: participant 1 is still up at
#            the end of that budget with its reader in D state; the rig then destroys and
#            starts it
#   default  no loser_restart= line at all: what the handler ships (primary since the fix)
# Either way participant 0 excludes it and releases it once it is back with DRBD down (the release
# the guard makes), and the pair resyncs to Primary/Primary, MeshXFS left unmounted.  The verdict,
# printed by both arms, is one line:
#   LOSER_RESTART_TEST mode=<m> p1=<node> decided=<TIEBREAK_LOST|EXCLUDED|none>
#       handler=<restarting|not-restarting|none> restarted=<yes|no> restart_s=<n|->
#       reader_d=<D-state dd tasks on participant 1 when it had not restarted, - otherwise>
#       rejoined=<yes|no>
LRT_BUDGET=40        # DRBD notices the cut and the handler decides (as PRACE_BUDGET)
LRT_BOOT_BUDGET=120  # the restart comes 10 s after the decision; a rig node boots in ~30 s (as PRACE_BOOT_BUDGET)
step_loser_restart_test() {
    local out a1 a2 p0 p1 b1 tcut ep n i t0 mode=${LOSER_RESTART:-primary}
    local decided=none handler=none restarted=no restart_s=- reader_d=- rejoined=no
    local confline="echo loser_restart=$mode >> /etc/mxfs/drbd-fence.conf" confwant="loser_restart=$mode"
    case "$mode" in
        primary|mxfs) ;;
        default) confline=true; confwant="" ;;
        *) die "loser restart test: LOSER_RESTART must be primary, mxfs or default" ;;
    esac
    need_dual_primary
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        p0=$N1; p1=$N2
    else
        p0=$N2; p1=$N1
    fi
    install_self_authority
    say "loser restart test ($mode): participant 0 $p0, participant 1 $p1"
    # MeshXFS off both nodes and its module unloaded; DRBD stays Primary/Primary
    both lrtstop "$NODE_UNMOUNT
        echo \"LRT_STATE \$(drbdadm role $RES) \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\"
        echo STOP_OK" 120
    for n in "${NODES[@]}"; do
        grep -aq '^STOP_OK' "$EVID/lrtstop.$n" || die "loser restart test: $n would not release mxfs: $(tail -1 "$EVID/lrtstop.$n")"
        grep -aq '^LRT_STATE Primary/Primary Connected UpToDate/UpToDate' "$EVID/lrtstop.$n" \
            || die "loser restart test: $n is not Primary/Primary, Connected and UpToDate: $(grep -a '^LRT_STATE' "$EVID/lrtstop.$n")"
    done
    # the arm, the reader, the cut: participant 1 alone, in one session
    out=$(ssh_n "$p1" "sed -i '/^loser_restart=/d' /etc/mxfs/drbd-fence.conf && $confline
        echo \"CONF \$(tr '\n' ' ' < /etc/mxfs/drbd-fence.conf)\"
        [ -e /sys/module/mxfs ] && echo MXFS_LOADED || echo MXFS_ABSENT
        setsid sh -c 'while :; do dd if=$DRBD_DEV of=/dev/null bs=1M iflag=direct 2>/dev/null; done' < /dev/null > /dev/null 2>&1 &
        sleep 2
        echo \"BOOT \$(cat /proc/sys/kernel/random/boot_id)\"
        echo \"TCUT \$(date +%s)\"
        echo '<5>mxfs-test: loser restart test ($mode): cutting the link on $p1' > /dev/kmsg
        iptables -I INPUT -p tcp --dport $DRBD_PORT -j DROP && iptables -I INPUT -p tcp --sport $DRBD_PORT -j DROP && echo CUT" 20)
    echo "$out" > "$EVID/lrt_cut.$p1"
    t0=$(date +%s)
    if [ -n "$confwant" ]; then
        grep -q "^CONF .*$confwant" <<<"$out" || die "loser restart test: $p1's fence conf does not carry $confwant: $(grep '^CONF' <<<"$out")"
    else
        grep -q '^CONF ' <<<"$out" && ! grep -q '^CONF .*loser_restart=' <<<"$out" \
            || die "loser restart test: $p1's fence conf still names loser_restart: $(grep '^CONF' <<<"$out")"
    fi
    grep -q '^MXFS_ABSENT' <<<"$out" || die "loser restart test: mxfs is still loaded on $p1 (the arm needs no MeshXFS state there)"
    grep -q '^CUT' <<<"$out" || die "loser restart test: could not cut the link on $p1: $(tail -2 <<<"$out" | tr '\n' ' ')"
    b1=$(sed -n 's/^BOOT //p' <<<"$out"); tcut=$(sed -n 's/^TCUT //p' <<<"$out")
    [ ${#b1} = 36 ] && [ -n "$tcut" ] || die "loser restart test: no boot id or cut time from $p1: $(tr '\n' ' ' <<<"$out")"
    say "  $p1: MeshXFS unloaded, a raw reader on $DRBD_DEV, the replication link cut on $p1 alone (ssh up)"
    # participant 1's decision, and what its handler said about restarting (it restarts 10 s after it)
    out=$(ssh_n "$p1" "r=''; for i in \$(seq 1 $LRT_BUDGET); do r=\$(awk -v t=$tcut '\$1 >= t && / result=(TIEBREAK_LOST|EXCLUDED) / {print \$5}' /var/lib/mxfs/drbd-fence.$RES 2>/dev/null | tail -1); [ -n \"\$r\" ] && break; sleep 1; done
        echo \"P1_DECIDED \${r:-none}\"; sleep 1
        dmesg | grep -a 'mxfs-drbd-fence-self: ' | grep -aE 'restarting|loses the' | tail -3" $((LRT_BUDGET + 15)))
    echo "$out" > "$EVID/lrt_decide.$p1"
    decided=$(sed -n 's/^P1_DECIDED result=//p' <<<"$out"); [ -n "$decided" ] || decided=none
    if grep -aq 'not restarting' <<<"$out"; then handler=not-restarting
    elif grep -aq 'restarting' <<<"$out"; then handler=restarting; fi
    say "  $p1 decided: $decided; its handler: $handler"
    for i in $(seq 1 $((LRT_BOOT_BUDGET / 5))); do
        out=$(ssh_n "$p1" "cat /proc/sys/kernel/random/boot_id" 10 | grep -E '^[0-9a-f-]{36}$')
        if [ -n "$out" ] && [ "$out" != "$b1" ]; then restarted=yes; restart_s=$(( $(date +%s) - t0 )); break; fi
        [ $(( $(date +%s) - t0 )) -ge "$LRT_BOOT_BUDGET" ] && break
        sleep 5
    done
    if [ "$restarted" = no ]; then
        # still up: what it is in, and every dd task in D state (from /proc/<pid>/stat alone)
        out=$(ssh_n "$p1" "echo \"P1_STATE \$(drbdadm role $RES) \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\"
            grep -a ' cs:' /proc/drbd | head -1
            n=0; for s in /proc/[0-9]*/stat; do read -r l < \$s 2>/dev/null || continue; case \$l in *' (dd) D '*) n=\$((n + 1)) ;; esac; done
            echo \"READER_D \$n\"" 20)
        echo "$out" > "$EVID/lrt_frozen.$p1"
        reader_d=$(sed -n 's/^READER_D //p' <<<"$out"); [ -n "$reader_d" ] || reader_d=-
        say "  $p1 had not restarted ${LRT_BOOT_BUDGET}s after the cut: $(head -2 <<<"$out" | tr '\n' ' ') D-state readers $reader_d; destroying and starting it"
        timeout 60 virsh -c qemu:///system destroy "$p1" >/dev/null 2>&1 || die "loser restart test: virsh destroy $p1 failed"
    else
        say "  $p1 restarted ${restart_s}s after the cut"
    fi
    "$REPO/scripts/lab_power.sh" up "$p1" > "$EVID/lrt_power.$p1" 2>&1 || die "loser restart test: $p1 did not come back: $(tail -1 "$EVID/lrt_power.$p1")"
    # participant 0 excluded it; released on its evidence (back, DRBD down, nothing mounted)
    ep=$(ssh_n "$p0" "sed -n 's/.*\"episode\": *\"\\([^\"]*\\)\".*/\\1/p' /var/lib/mxfs/drbd-inhibit.$RES.json" 10)
    if [ -n "$ep" ]; then
        out=$(ssh_n "$p0" "/usr/sbin/mxfs-drbd-fence-self release $p1 $ep" 60)
        echo "$out" > "$EVID/lrt_release.$p0"
        grep -q "^RELEASED $p1 episode=$ep" <<<"$out" || say "  $p0 would not release $p1: $(tail -1 <<<"$out")"
    else
        say "  $p0 holds no inhibit of $p1"
    fi
    out=$(ssh_n "$p1" "$NODE_DRBD_UP
        for i in \$(seq 1 $REJOIN_BUDGET); do [ \"\$(drbdadm dstate $RES 2>/dev/null)\" = UpToDate/UpToDate ] && break; sleep 1; done
        $NODE_PROMOTE
        echo \"REJOIN \$(drbdadm role $RES) \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\"" $((REJOIN_BUDGET + 60)))
    echo "$out" > "$EVID/lrt_rejoin.$p1"
    grep -q '^REJOIN Primary/Primary Connected UpToDate/UpToDate' <<<"$out" && rejoined=yes
    echo "LOSER_RESTART_TEST mode=$mode p1=$p1 decided=$decided handler=$handler restarted=$restarted restart_s=$restart_s reader_d=$reader_d rejoined=$rejoined evidence=$EVID"
    [ "$rejoined" = yes ] || die "loser restart test: $p1 did not rejoin: $(grep '^REJOIN' <<<"$out")"
    install_fencing
    say "loser restart test ($mode): done (the rig's node fence is configured again; MXFS left unmounted)"
}

# Both handlers race: delay 0 on both nodes, the link cut on both sides at
# once.  The fence authority must grant exactly one: one node off and
# inhibited, the other Primary with its peer Outdated, writing.  Then the loser
# is released, started and resynced.
step_split_test() {
    local n out t0 surv loser ep s1 s2
    need_dual_primary
    both nodelay "sed -i 's/^delay=.*/delay=0/' /etc/mxfs/drbd-fence.conf && grep -c '^delay=0' /etc/mxfs/drbd-fence.conf" 15
    say "split test: delay 0 on both nodes; cutting the replication link on both sides at once"
    both dmesgclear "dmesg -C; echo CLEARED" 10
    t0=$(date +%s)
    both cut "iptables -I INPUT -p tcp --dport $DRBD_PORT -j DROP; iptables -I INPUT -p tcp --sport $DRBD_PORT -j DROP; echo CUT" 15
    surv=""
    for i in $(seq 1 "$FENCE_BUDGET"); do
        s1=$(timeout 25 "$REPO/tools/rig_fence_virsh.sh" status "$N1"); s2=$(timeout 25 "$REPO/tools/rig_fence_virsh.sh" status "$N2")
        case "$s1|$s2" in
            *"$N1 shut off"*"|"*"$N2 shut off"*) die "split test: BOTH nodes were powered off ($s1 / $s2)" ;;
            *"$N1 running"*"|"*"$N2 shut off inhibit="*) surv=$N1; loser=$N2; out=$s2; break ;;
            *"$N1 shut off inhibit="*"|"*"$N2 running"*) surv=$N2; loser=$N1; out=$s1; break ;;
        esac
        sleep 1
    done
    [ -n "$surv" ] || die "split test: no single winner within ${FENCE_BUDGET}s ($s1 / $s2)"
    ep=${out##*inhibit=}
    [ "$ep" != none ] || die "split test: $loser is off but not inhibited"
    say "  winner $surv, loser $loser off and inhibited (episode $ep) after $(( $(date +%s) - t0 ))s"
    # The cut was made on both sides; the loser's rules went with its power,
    # the survivor's would keep the loser from ever reconnecting.
    ssh_n "$surv" "iptables -D INPUT -p tcp --dport $DRBD_PORT -j DROP; iptables -D INPUT -p tcp --sport $DRBD_PORT -j DROP; echo UNCUT" 15 > "$EVID/uncut"
    out=$(ssh_n "$surv" "
        for i in \$(seq 1 30); do [ \"\$(drbdadm dstate $RES)\" = UpToDate/Outdated ] && break; sleep 1; done
        echo \"STATE \$(drbdadm role $RES) \$(drbdadm dstate $RES) \$(drbdadm cstate $RES)\"
        timeout 10 dd if=/dev/urandom of=$DRBD_DEV bs=1M count=8 seek=200 oflag=direct 2>&1 | tail -1
        grep -a 'result=' /var/lib/mxfs/drbd-fence.$RES | tail -2" 50)
    echo "$out" > "$EVID/split_survivor"
    grep -q 'STATE Primary/Unknown UpToDate/Outdated' <<<"$out" || die "split test: survivor $surv state: $(head -1 <<<"$out")"
    grep -q copied <<<"$out" || die "split test: survivor $surv cannot write: $out"
    grep -q "result=STONITHED .*episode=$ep" <<<"$out" || die "split test: survivor has no STONITHED record for $ep: $out"
    say "  $surv: Primary/Unknown UpToDate/Outdated, writes, fence record names episode $ep"
    wait_mxfs_recovered "$surv" "split test"
    out=$("$REPO/tools/rig_fence_virsh.sh" release "$loser" "$ep" "$surv")
    [ "$out" = "RELEASED $loser episode=$ep" ] || die "split test: release: $out"
    "$REPO/scripts/lab_power.sh" up "$loser" > "$EVID/split_rejoin_power" 2>&1 || die "$loser did not boot"
    out=$(ssh_n "$loser" "$NODE_DRBD_UP
        for i in \$(seq 1 $REJOIN_BUDGET); do
            [ \"\$(drbdadm dstate $RES 2>/dev/null)\" = UpToDate/UpToDate ] && { drbdadm primary $RES 2>&1 | tail -1; echo \"REJOIN_OK \$(drbdadm role $RES)\"; exit 0; }
            sleep 1
        done
        echo \"REJOIN_TIMEOUT \$(drbdadm dstate $RES) \$(drbdadm cstate $RES)\"" $((REJOIN_BUDGET + 20)))
    grep -q '^REJOIN_OK Primary/Primary' <<<"$out" || die "split test: $loser did not rejoin: $(tail -1 <<<"$out")"
    # back to the configured tiebreak delay on node 2
    ssh_n "$N2" "sed -i 's/^delay=.*/delay=$FENCE_DELAY/' /etc/mxfs/drbd-fence.conf" 15 >/dev/null
    say "  $loser released, rejoined: Primary/Primary UpToDate/UpToDate"
}

# Two fixes that a DRBD run never reaches by itself, exercised directly on $N1.
#
# 1. Passthrough resolution.  Every SCSI passthrough caller asks
#    mxfs_bdev_to_sdev which disk to send its command to;
#    /proc/fs/mxfs/sdev_resolve_probe asks it the same question for a named
#    device.  /dev/drbd0 must get none (its LBA 0 equals its backing disk's,
#    and a command sent there skips replication), and so must a dm device
#    stacked on /dev/drbd0.  The controls: the backing disk itself resolves,
#    and a dm device on a SCSI disk of its own (scsi_debug, the stand-in for a
#    multipath path) still resolves to that disk.
# 2. Compare-and-swap on a device with neither COMPARE AND WRITE nor the DRBD
#    emulator (a loop device).  A mount must refuse, and the device must be
#    byte-identical afterwards: a swap that falls back to a plain write would
#    change it.  Once as an ordinary TCP mount (the PR ledger's swap), once
#    with the fence-capability override and single-node exclusivity (the
#    bootstrap record's).
#
# The filesystem on /dev/drbd0 is unmounted on both nodes for the dm-on-DRBD
# case (a dm table cannot open a mounted device) and stays unmounted; `mxfs`
# mounts it again.
step_resolve_test() {
    local out sd sdh ko devt_scsi
    need_dual_primary
    need_mounted || die "resolve test: MXFS is not mounted on both nodes (scripts/drbd_rig.sh mxfs)"
    ko=$(modinfo -F srcversion "$KO")
    out=$(ssh_n "$N1" "cat /sys/module/mxfs/srcversion; test -w /proc/fs/mxfs/sdev_resolve_probe && echo PROBE_OK" 15)
    [ "$(sed -n 1p <<<"$out")" = "$ko" ] || die "resolve test: $N1 runs $(sed -n 1p <<<"$out"), the tree is $ko (scripts/drbd_rig.sh mxfs)"
    grep -q PROBE_OK <<<"$out" || die "resolve test: $N1's module has no sdev_resolve_probe"
    say "resolve test on $N1, build $ko"

    probe() {  # <device> -> the probe's line for it
        ssh_n "$N1" "dmesg -C; echo $1 > /proc/fs/mxfs/sdev_resolve_probe; dmesg | grep -a 'P-SDEV-RESOLVE-PROBE\|P-MPATH-RESOLVE' | sed 's/^.*mxfs: //'" 30
    }
    out=$(probe "$DRBD_DEV"); echo "$out" > "$EVID/resolve_drbd"
    grep -q -- '-> none (bio path)' <<<"$out" || die "resolve test: $DRBD_DEV resolves to a SCSI disk: $out"
    grep -q 'P-MPATH-RESOLVE' <<<"$out" && die "resolve test: $DRBD_DEV went through the content scan: $out"
    say "  $DRBD_DEV: $(tail -1 <<<"$out")"

    sd=$(ssh_n "$N1" "drbdadm sh-ll-dev $RES" 15)
    out=$(probe "$sd"); echo "$out" > "$EVID/resolve_backing"
    grep -q -- '-> sdev ' <<<"$out" || die "resolve test: the backing disk $sd does not resolve (the probe is not answering): $out"
    say "  $sd (DRBD's backing disk, control): $(tail -1 <<<"$out")"

    # dm over a SCSI disk of its own: the multipath shape, which must resolve
    out=$(ssh_n "$N1" "modprobe scsi_debug dev_size_mb=16 num_tgts=1 max_luns=1 >/dev/null 2>&1 || { echo NO_SCSI_DEBUG; exit 0; }
        udevadm settle -t 10
        d=\$(ls /sys/bus/pseudo/drivers/scsi_debug/adapter0/host*/target*/*/block/ 2>/dev/null | head -1)
        [ -n \"\$d\" ] || { echo NO_SD_DISK; exit 0; }
        h=\$(basename \$(readlink -f /sys/block/\$d/device))
        head -c 512 /dev/urandom | dd of=/dev/\$d bs=512 count=1 oflag=direct 2>/dev/null
        timeout 20 dmsetup create mxfs_rt_scsi --table \"0 \$(blockdev --getsz /dev/\$d) linear /dev/\$d 0\" || { echo DM_FAIL; exit 0; }
        echo \"DISK \$d \$h\"" 60)
    echo "$out" > "$EVID/resolve_scsi_debug_setup"
    grep -q '^DISK ' <<<"$out" || die "resolve test: no scsi_debug dm control on $N1: $out"
    read -r _ sd sdh <<<"$(grep '^DISK ' <<<"$out")"
    out=$(probe /dev/mapper/mxfs_rt_scsi); echo "$out" > "$EVID/resolve_dm_scsi"
    # scsi_debug stays loaded: the dm device below takes this one's freed
    # number, and the cache entry this probe left must not be handed to it
    ssh_n "$N1" "timeout 20 dmsetup remove mxfs_rt_scsi && echo DM_REMOVED" 30 >> "$EVID/resolve_scsi_debug_setup"
    grep -qF -- "-> sdev $sdh" <<<"$out" || die "resolve test: dm over $sd ($sdh) does not resolve to it: $out"
    say "  dm over scsi_debug $sd (multipath shape, must resolve): $(tail -1 <<<"$out")"
    devt_scsi=$(sed -n 's/.* dev=\([0-9:]*\) .*/\1/p' <<<"$out" | tail -1)

    # dm over DRBD: matches the backing disk by content, must be refused
    # fuser -m on a directory that is not a mount point names every user of the root
    # filesystem, sshd included, so it runs only while $MNT is mounted (tests/lib/fuser_guard.sh)
    both um "$(fuser_mounted_cmd "$MNT" 1) mountpoint -q $MNT && timeout 30 umount $MNT; mountpoint -q $MNT && echo UM_FAIL || echo UM_OK" 60
    for n in "${NODES[@]}"; do grep -q UM_OK "$EVID/um.$n" || die "resolve test: $n would not unmount: $(cat "$EVID/um.$n")"; done
    out=$(ssh_n "$N1" "timeout 20 dmsetup create mxfs_rt_drbd --table \"0 \$(blockdev --getsz $DRBD_DEV) linear $DRBD_DEV 0\" && echo DM_OK" 30)
    grep -q DM_OK <<<"$out" || die "resolve test: dm over $DRBD_DEV: $out"
    out=$(probe /dev/mapper/mxfs_rt_drbd); echo "$out" > "$EVID/resolve_dm_drbd"
    ssh_n "$N1" "timeout 20 dmsetup remove mxfs_rt_drbd; rmmod scsi_debug && echo SCSI_DEBUG_UNLOADED" 40 >> "$EVID/resolve_scsi_debug_setup"
    [ "$(sed -n 's/.* dev=\([0-9:]*\) .*/\1/p' <<<"$out" | tail -1)" = "$devt_scsi" ] \
        || die "resolve test: dm over $DRBD_DEV did not reuse $devt_scsi, so the stale-cache case was not exercised: $out"
    grep -q 'is not one of its slaves -- re-resolving' <<<"$out" || die "resolve test: the cache entry for $devt_scsi was not refused: $out"
    grep -q 'P-MPATH-RESOLVE-REJECT' <<<"$out" || die "resolve test: dm over $DRBD_DEV was not refused by the slave check: $out"
    grep -q SCSI_DEBUG_UNLOADED "$EVID/resolve_scsi_debug_setup" || die "resolve test: scsi_debug is still referenced after the stale entry was dropped: $(tail -2 "$EVID/resolve_scsi_debug_setup")"
    grep -q -- '-> none (bio path)' <<<"$out" || die "resolve test: dm over $DRBD_DEV resolves to a SCSI disk: $out"
    say "  dm over $DRBD_DEV (must be refused): $(grep -a REJECT <<<"$out" | head -1 | cut -c1-160)"

    # compare-and-swap on a loop device, two arms
    cas_arm() {  # <label> <module args>
        local o
        o=$(ssh_n "$N1" "
            lsmod | grep -q '^mxfs ' && rmmod mxfs
            insmod $NODE_KO $2 || { echo INSMOD_FAIL; exit 0; }
            truncate -s 2G /root/mxfs_cas_test.img
            L=\$(losetup -f --show /root/mxfs_cas_test.img)
            if ! m=\$($NODE_REPO/tools/mkfs_mxfs -f -n $LOG_SLICES \$L 2>&1); then
                losetup -d \$L; rm -f /root/mxfs_cas_test.img
                echo \"MKFS_FAIL \$(echo \"\$m\" | tail -1)\"; exit 0
            fi
            b=\$(md5sum < \$L | cut -c1-32)
            mkdir -p /mnt/mxfs_cas_test; dmesg -C
            if timeout 60 mount -t mxfs \$L /mnt/mxfs_cas_test 2>/dev/null; then M=MOUNTED; timeout 30 umount /mnt/mxfs_cas_test; else M=REFUSED; fi
            a=\$(md5sum < \$L | cut -c1-32)
            losetup -d \$L; rm -f /root/mxfs_cas_test.img
            echo \"CAS \$M before=\$b after=\$a\"
            dmesg | grep -aE 'EOPNOTSUPP|-95|abort|refus|P303|P311|PR register|prledger|bootstrap' | sed 's/^.*mxfs: //' | cut -c1-220 | head -12" 180)
        echo "$o" > "$EVID/cas_$1"
        grep -q '^CAS REFUSED ' <<<"$o" || die "cas test ($1): a mount on a loop device was not refused: $(grep -E '^CAS|_FAIL' <<<"$o")"
        [ "$(sed -n 's/^CAS REFUSED before=\([^ ]*\) .*/\1/p' <<<"$o")" = "$(sed -n 's/^CAS REFUSED .* after=\(.*\)/\1/p' <<<"$o")" ] \
            || die "cas test ($1): the refused mount changed the device: $(grep '^CAS' <<<"$o")"
        say "  loop device, $1: refused, device byte-identical ($(sed -n 's/^CAS REFUSED before=\([^ ]*\) .*/\1/p' <<<"$o"))"
        grep -v '^CAS' <<<"$o" | sed 's/^/      kernel: /' | head -6
    }
    cas_arm tcp "force_transport=1"
    cas_arm override "force_transport=1 fence_capability_override=1 single_node_exclusive=1"
    ssh_n "$N1" "rmmod mxfs" 30 >/dev/null
    say "resolve test: passed (MXFS left unmounted; scripts/drbd_rig.sh mxfs mounts it)"
}

# A DRBD resource MXFS cannot fence on is refused at mount, and the refusal
# names the setting that is wrong — the reason mount(8) shows a user (on
# util-linux 2.40 and later; this rig's 2.39 prints only the errno, so the
# reason is read from the kernel log).  Measured on the physical PVE pair: a
# resource set up without fencing was refused as "Transport endpoint is not
# connected", and the user had to search the web for how to set DRBD up.
# Each arm is a throwaway resource on $N1 alone — minor 1, a loop file, a peer
# address nothing listens on — that breaks exactly one setting of the
# resource docs/drbd-setup.md gives, formatted and mounted once with the
# module options a source install ships (packaging/mxfs-modprobe.conf).  The
# control arm breaks nothing: it must get past every configuration check and
# be refused later, for its missing peer.  The rig's own resource is not
# touched; MXFS is left unmounted (`mxfs` mounts it again).
MISCONFIG_ARMS=(
    "control|protocol C; allow-two-primaries yes;|fencing resource-and-stonith;|fence-peer \"/usr/sbin/mxfs-drbd-fence-peer\";|disconnect|"
    "protocol-A|protocol A;|fencing resource-and-stonith;|fence-peer \"/usr/sbin/mxfs-drbd-fence-peer\";|disconnect|replication protocol is 'A'"
    "single-primary|protocol C;|fencing resource-and-stonith;|fence-peer \"/usr/sbin/mxfs-drbd-fence-peer\";|disconnect|allow-two-primaries is"
    "no-fencing|protocol C; allow-two-primaries yes;||fence-peer \"/usr/sbin/mxfs-drbd-fence-peer\";|disconnect|fencing is not set"
    "resource-only|protocol C; allow-two-primaries yes;|fencing resource-only;|fence-peer \"/usr/sbin/mxfs-drbd-fence-peer\";|disconnect|fencing is resource-only"
    "no-handler|protocol C; allow-two-primaries yes;|fencing resource-and-stonith;||disconnect|the fence-peer handler is not set"
    "wrong-handler|protocol C; allow-two-primaries yes;|fencing resource-and-stonith;|fence-peer \"/bin/true\";|disconnect|the fence-peer handler is /bin/true"
    "auto-split-brain|protocol C; allow-two-primaries yes;|fencing resource-and-stonith;|fence-peer \"/usr/sbin/mxfs-drbd-fence-peer\";|discard-zero-changes|after-split-brain policies are"
)
step_misconfig_test() {
    local spec label net fencing handler sb0 want res out reason a1 a2 n
    need_dual_primary
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    both mmum "$NODE_UNMOUNT; echo UM_OK" 120
    for n in "${NODES[@]}"; do grep -q UM_OK "$EVID/mmum.$n" || die "misconfig test: $n would not unmount: $(tail -1 "$EVID/mmum.$n")"; done
    out=$(ssh_n "$N1" "insmod $NODE_KO $(grep -v -E '^\s*(#|$)' "$REPO/packaging/mxfs-modprobe.conf" | sed 's/^options mxfs //' | tr '\n' ' ') && cat /sys/module/mxfs/srcversion" 30)
    [ "$out" = "$(modinfo -F srcversion "$KO")" ] || die "misconfig test: could not load the tree's module with the shipped options on $N1: $out"
    say "misconfig test on $N1 (build $out, shipped module options)"
    for spec in "${MISCONFIG_ARMS[@]}"; do
        IFS='|' read -r label net fencing handler sb0 want <<<"$spec"
        res="resource mxfsmis {
    net { $net after-sb-0pri $sb0; after-sb-1pri disconnect; after-sb-2pri disconnect; }
    disk { $fencing }
    handlers { $handler }
    on $N1 { device /dev/drbd1 minor 1; disk LOOPDEV; address $a1:7791; meta-disk internal; }
    on $N2 { device /dev/drbd1 minor 1; disk /dev/null; address $a2:7791; meta-disk internal; }
}"
        out=$(ssh_n "$N1" "truncate -s 2G /root/mxfs_mis.img; L=\$(losetup -f --show /root/mxfs_mis.img)
            echo '$(base64 -w0 <<<"$res")' | base64 -d | sed \"s|LOOPDEV|\$L|\" > /etc/drbd.d/mxfsmis.res
            if drbdadm -- --force create-md mxfsmis </dev/null >/dev/null 2>&1 && drbdadm up mxfsmis 2>/root/mxfs_mis.err && drbdadm primary --force mxfsmis 2>>/root/mxfs_mis.err; then
                MKFS_MXFS_RUN_EXCLUSION=0 $NODE_REPO/tools/mkfs_mxfs -f -n $LOG_SLICES /dev/drbd1 >/root/mxfs_mis.mkfs 2>&1 || echo \"MKFS_FAIL \$(tail -1 /root/mxfs_mis.mkfs)\"
                mkdir -p /mnt/mxfs_mis; dmesg -C
                if timeout 60 mount -t mxfs /dev/drbd1 /mnt/mxfs_mis 2>/dev/null; then echo MIS_MOUNTED; timeout 30 umount /mnt/mxfs_mis; else echo MIS_REFUSED; fi
                dmesg | grep -a -m1 'P-DRBD-ARM-REFUSED' | sed 's/^.*mxfs: //'
            else
                echo \"DRBD_REFUSED \$(tail -1 /root/mxfs_mis.err)\"
            fi
            drbdadm down mxfsmis >/dev/null 2>&1; rm -f /etc/drbd.d/mxfsmis.res; losetup -d \$L; rm -f /root/mxfs_mis.img /root/mxfs_mis.err /root/mxfs_mis.mkfs" 150)
        echo "$out" > "$EVID/misconfig_$label"
        # The format runs without mkfs_mxfs's run exclusion (MKFS_MXFS_RUN_EXCLUSION=0, the
        # tool's control): this resource has no peer by design (its peer disk is /dev/null, the
        # link never connects), which the exclusion rightly refuses as 'a writer on the peer
        # cannot be ruled out'; what this test grades is the MOUNT's DRBD arm, which needs a
        # formatted device to reach.  A format that fails voids the arm, never passes it.
        grep -q '^MKFS_FAIL' <<<"$out" && die "misconfig test ($label): the format failed, so the mount's DRBD arm was never reached: $(grep -a '^MKFS_FAIL' <<<"$out" | head -1)"
        reason=$(grep -a 'P-DRBD-ARM-REFUSED' <<<"$out" | head -1)
        if grep -q '^DRBD_REFUSED' <<<"$out"; then
            [ "$label" = control ] && die "misconfig test: DRBD would not bring up the guide's own resource: $out"
            say "  $label: DRBD itself refuses this resource ($(grep '^DRBD_REFUSED' <<<"$out" | cut -c15-140))"
            continue
        fi
        grep -q MIS_MOUNTED <<<"$out" && die "misconfig test ($label): MXFS mounted a resource with this setting: $out"
        grep -q MIS_REFUSED <<<"$out" || die "misconfig test ($label): no verdict: $out"
        if [ "$label" = control ]; then
            grep -qE "replication protocol|allow-two-primaries|fencing is|fence-peer handler|after-split-brain" <<<"$reason" \
                && die "misconfig test: the guide's own resource was refused for its configuration: $reason"
            say "  control (the guide's resource): past every configuration check; refused later: ${reason:-not by the DRBD arm}"
            continue
        fi
        grep -qF "$want" <<<"$reason" || die "misconfig test ($label): the refusal does not name the setting: ${reason:-no P-DRBD-ARM-REFUSED line}"
        say "  $label: refused — $(sed 's/^P-DRBD-ARM-REFUSED minor=1 — //' <<<"$reason" | cut -c1-150)"
    done
    ssh_n "$N1" "rmmod mxfs" 30 >/dev/null
    say "misconfig test: passed (MXFS left unmounted; scripts/drbd_rig.sh mxfs mounts it)"
}

# A clean departure on DRBD retires itself: its RETIRE_PENDING record (written
# after its durable unmount record) carries the DRBD attachment marker, and the
# departing node publishes it EMPTY; a record a crash left RETIRE_PENDING is
# settled by the next DRBD mount by the same rule.  Without this no node could
# mount twice (D-DRBD-CLEAN-DEPARTURE-NEVER-SETTLES-SO-NO-NODE-CAN-REMOUNT).
#   1. $N2 unmounts and remounts three times with $N1 up; then $N1 once.
#   2. $N2's self-retire refused (debug mask bit 32, complete-self): the record
#      stays RETIRE_PENDING, and $N2's remount settles it.
#   3. both unmount; both mount again on the same filesystem, data intact.
# Every mount within REMOUNT_BUDGET, no stalled slot anywhere, cold chk clean.
REMOUNT_BUDGET=30   # a TCP mount on this rig takes 4-8 s
step_remount_test() {
    local out n c sum t0
    step_mxfs
    local PARAM=/sys/module/mxfs/parameters/dbg_cas_nocaw_ops
    ssh_n "$N1" "dmesg -C" 10 >/dev/null
    out=$(ssh_n "$N1" "mkdir -p $MNT/rm && head -c 4194304 /dev/urandom > $MNT/rm/blob && sync -f $MNT && md5sum < $MNT/rm/blob | cut -c1-32" 30)
    sum=$(tail -1 <<<"$out"); [ ${#sum} = 32 ] || die "remount test: no checksum: $out"
    remount() {  # <node> <label> [expect-self-retire: 1|0]
        local o s
        o=$(ssh_n "$1" "dmesg -C; timeout 30 umount $MNT; echo um_rc=\$?
            dmesg | grep -ac 'P304-RETIRE-COMPLETED-SELF.* rc=0'
            s=\$(date +%s%N); timeout $REMOUNT_BUDGET mount -t mxfs $DRBD_DEV $MNT; echo mount_rc=\$? ms=\$(( (\$(date +%s%N) - s) / 1000000 ))
            dmesg | grep -ac 'P304-RETIRE-DRBD-CLEAN.*EMPTY'
            md5sum < $MNT/rm/blob | cut -c1-32" $((REMOUNT_BUDGET + 40)))
        echo "$o" > "$EVID/remount_$2"
        grep -q '^um_rc=0' <<<"$o" || die "remount test $2: $1 would not unmount: $o"
        grep -q '^mount_rc=0 ' <<<"$o" || die "remount test $2: $1 did not remount within ${REMOUNT_BUDGET}s: $(grep mount_rc <<<"$o")"
        [ "$(tail -1 <<<"$o")" = "$sum" ] || die "remount test $2: $1 reads a different blob: $(tail -1 <<<"$o")"
        if [ "${3:-1}" = 1 ]; then
            [ "$(sed -n 2p <<<"$o")" -ge 1 ] 2>/dev/null || die "remount test $2: $1's departure did not retire itself: $o"
        fi
        say "  $2: $1 $(grep -o 'ms=[0-9]*' <<<"$o"), self-retired=$(sed -n 2p <<<"$o"), drbd-settled=$(sed -n 4p <<<"$o"), blob intact"
    }
    for c in 1 2 3; do remount "$N2" "cycle$c"; done
    remount "$N1" "n1"
    # 2: the departure's own EMPTY refused, so the record stays RETIRE_PENDING;
    # $N1's monitor or $N2's own remount settles it, whichever reads it first
    local c0 c1
    c0=$(ssh_n "$N1" "dmesg | grep -ac 'P304-RETIRE-DRBD-CLEAN.*EMPTY'" 15)
    ssh_n "$N2" "echo 32 > $PARAM" 10 >/dev/null
    out=$(ssh_n "$N2" "dmesg -C; timeout 30 umount $MNT; echo um_rc=\$?; echo 0 > $PARAM; dmesg | grep -ac 'P-DBG-CAS-NOCAW op=complete-self'" 50)
    echo "$out" > "$EVID/remount_crashcut_umount"
    grep -q '^um_rc=0' <<<"$out" && [ "$(tail -1 <<<"$out")" -ge 1 ] 2>/dev/null || die "remount test crash-cut: the self-retire was not refused: $out"
    out=$(ssh_n "$N2" "dmesg -C; timeout $REMOUNT_BUDGET mount -t mxfs $DRBD_DEV $MNT; echo mount_rc=\$?; dmesg | grep -ac 'P304-RETIRE-DRBD-CLEAN.*EMPTY'" $((REMOUNT_BUDGET + 20)))
    echo "$out" > "$EVID/remount_crashcut_mount"
    grep -q '^mount_rc=0' <<<"$out" || die "remount test crash-cut: $N2 did not remount over its own RETIRE_PENDING record: $out"
    c1=$(ssh_n "$N1" "dmesg | grep -ac 'P304-RETIRE-DRBD-CLEAN.*EMPTY'" 15)
    [ $(( c1 - c0 + $(tail -1 <<<"$out") )) -ge 1 ] 2>/dev/null || die "remount test crash-cut: the record was not settled by the DRBD rule ($N1 $c0->$c1, $N2: $out)"
    say "  crash-cut: $N2's record left RETIRE_PENDING, settled by the DRBD rule ($N1 monitor $((c1 - c0)), $N2 admission $(tail -1 <<<"$out")), $N2 mounted"
    # 3: whole-cluster restart after a clean shutdown, with $N2's record left
    # RETIRE_PENDING (its self-retire refused) and nobody mounted to settle it:
    # $N1's fresh mount must settle it in admission
    out=$(ssh_n "$N1" "timeout 30 umount $MNT; echo um_rc=\$?" 40)
    grep -q '^um_rc=0' <<<"$out" || die "remount test restart: $N1 would not unmount: $out"
    out=$(ssh_n "$N2" "echo 32 > $PARAM; timeout 30 umount $MNT; echo um_rc=\$?; echo 0 > $PARAM" 50)
    grep -q '^um_rc=0' <<<"$out" || die "remount test restart: $N2 would not unmount: $out"
    ssh_n "$N1" "dmesg -C" 10 >/dev/null
    t0=$(date +%s)
    for n in "$N1" "$N2"; do
        out=$(ssh_n "$n" "timeout $REMOUNT_BUDGET mount -t mxfs $DRBD_DEV $MNT; echo mount_rc=\$?; md5sum < $MNT/rm/blob | cut -c1-32" $((REMOUNT_BUDGET + 20)))
        echo "$out" > "$EVID/restart.$n"
        grep -q '^mount_rc=0' <<<"$out" || die "remount test restart: $n did not mount after a clean whole-cluster shutdown: $out"
        [ "$(tail -1 <<<"$out")" = "$sum" ] || die "remount test restart: $n reads a different blob"
    done
    out=$(ssh_n "$N1" "dmesg | grep -ac 'P304-RETIRE-DRBD-CLEAN.*EMPTY'" 15)
    [ "$out" -ge 1 ] 2>/dev/null || die "remount test restart: $N1's mount did not settle $N2's pending record by the DRBD rule"
    say "  whole-cluster restart, $N2's record left pending: $N1 settled it in admission, both mounted in $(( $(date +%s) - t0 ))s, blob intact"
    both stalled "dmesg | grep -ac 'P304-RETIRE-UNKNOWN-STALLED\|P-ADMIT-RETIRE-PENDING-HELD'" 15
    for n in "${NODES[@]}"; do [ "$(cat "$EVID/stalled.$n")" = 0 ] || die "remount test: $n logged $(cat "$EVID/stalled.$n") stalled-retirement lines"; done
    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    out=$(ssh_n "$N1" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/remount_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "remount test: chk_mxfs: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "remount test: passed (no stalled retirement on either node; cold chk_mxfs clean)"
}

# Both nodes die at once with MXFS mounted (a power cut of the pair): nobody
# survives to fence, so nothing is inhibited, and the next mount is a
# whole-cluster bootstrap over two dead incarnations' slices.
#   A: $N1 mounts with every bootstrap swap refused (debug mask 4096|8192|16384,
#      as on a device without COMPARE AND WRITE): the mount must not succeed,
#      the swaps must have been attempted, and the record, takeover journal
#      and tombstones (bootstrap sectors 0, 31, 32-39) must be byte-identical.
#   B: the mask cleared: $N1 mounts, recovering both slices after startup
#      fencing (the authority holds $N2 off); $N2 is released and rejoins; every
#      fsynced file of both nodes intact on both; cold chk clean.
OUTAGE_MOUNT_BUDGET=180   # dead window 62 s + fence-free bootstrap + two slice replays, x2
step_outage_test() {
    local out n1sum n2sum bs_off sec h0 h1 n
    step_mxfs
    bs_off=$(sed -n 's/^ *Bootstrap: *\([0-9]*\) - .*/\1/p' "$EVID/mkfs" | head -1)
    [ -n "$bs_off" ] || die "outage test: no Bootstrap: line in the mkfs output"
    sec=$((bs_off / 512))
    # sectors 0, 31, 32-39 of the region; 48-50 (the swap's own registers) move on every swap
    local HASH="{ dd if=$DRBD_DEV iflag=direct bs=512 skip=$sec count=1 status=none; dd if=$DRBD_DEV iflag=direct bs=512 skip=$((sec + 31)) count=9 status=none; } | md5sum | cut -c1-32"
    out=$(ssh_n "$N1" "mkdir -p $MNT/out/n1 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/out/n1/f\$i; done && sync -f $MNT && cd $MNT/out/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    n1sum=$(tail -1 <<<"$out")
    out=$(ssh_n "$N2" "mkdir -p $MNT/out/n2 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/out/n2/f\$i; done && sync -f $MNT && cd $MNT/out/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    n2sum=$(tail -1 <<<"$out")
    [ ${#n1sum} = 32 ] && [ ${#n2sum} = 32 ] || die "outage test: could not record checksums ($n1sum / $n2sum)"
    say "outage test: files fsynced on both ($n1sum / $n2sum); destroying both nodes at once"
    local dpids=()
    for n in "${NODES[@]}"; do timeout 60 virsh -c qemu:///system destroy "$n" >/dev/null 2>&1 & dpids+=($!); done
    wait "${dpids[@]}"
    for n in "${NODES[@]}"; do
        [ "$(timeout 20 virsh -c qemu:///system domstate "$n")" = "shut off" ] || die "outage test: $n is not off"
        out=$(timeout 30 "$REPO/tools/rig_fence_virsh.sh" status "$n")
        [ "${out##*inhibit=}" = none ] || die "outage test: $n carries an inhibit after a pair outage: $out"
    done
    "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$EVID/outage_power" 2>&1 || die "outage test: boot: $(tail -1 "$EVID/outage_power")"
    # The module before any DRBD link, as the packages' boot program loads it:
    # loading it holds a CPU for ~1 s, past DRBD's 0.5 s ping timeout, and on
    # 2026-10-15 a load at mount time dropped the link and fenced the peer.
    for n in "${NODES[@]}"; do
        ssh_n "$n" "mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }" 40 >/dev/null
        load_mxfs_node "$n" "$DRBD_DEV"
    done
    both drbdup "$NODE_DRBD_UP
        for i in \$(seq 1 $REJOIN_BUDGET); do [ \"\$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\" = 'Connected UpToDate/UpToDate' ] && break; sleep 1; done
        $NODE_PROMOTE
        mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }" $((REJOIN_BUDGET + 45))
    # roles read only after both promotions: each node's view of its peer lags its own
    need_dual_primary
    say "  both booted; DRBD Primary/Primary UpToDate/UpToDate Connected"
    local KO_MD5; KO_MD5=$(md5sum "$KO" | awk '{print $1}')
    # MXFS_KEEP_LOADED: mount on the module loaded above, never reload it with the link up
    local PREP="MXFS_KEEP_LOADED=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1"
    # ── A ──
    h0=$(ssh_n "$N1" "$HASH" 30)
    # the kept module takes no load arguments, so the injection is set through sysfs
    out=$(ssh_n "$N1" "dmesg -C; echo 28672 > /sys/module/mxfs/parameters/dbg_cas_nocaw_ops; $PREP | grep -a NODE_PREP | tail -1
        echo 0 > /sys/module/mxfs/parameters/dbg_cas_nocaw_ops 2>/dev/null
        mountpoint -q $MNT && echo STILL_MOUNTED
        echo \"injected=\$(dmesg | grep -ac 'P-DBG-CAS-NOCAW op=bootstrap')\"
        dmesg | grep -aoE 'P-DBG-CAS-NOCAW op=[a-z-]+|P-BOOT-[A-Z-]+' | sort | uniq -c | sort -rn | head -8 | tr '\n' ' '" $((OUTAGE_MOUNT_BUDGET + 30)))
    echo "$out" > "$EVID/outage_arm_a"
    h1=$(ssh_n "$N1" "$HASH" 30)
    grep -q STILL_MOUNTED <<<"$out" && die "outage test A: $N1 mounted with every bootstrap swap refused: $out"
    [ "$(sed -n 's/^injected=//p' <<<"$out")" -ge 1 ] 2>/dev/null || die "outage test A: no bootstrap swap was attempted, so nothing was exercised: $out"
    [ "$h0" = "$h1" ] || die "outage test A: the protected bootstrap sectors changed while every swap was refused: $h0 -> $h1"
    say "  A: mount refused with bootstrap swaps refused; $(grep '^injected' <<<"$out"); sectors 0/31/32-39 unchanged ($h0)"
    # ── A2 (OUTAGE_TOMB_ARM=1): only the tombstone swaps refused: the claim
    #     and seal land, the completion's tombstone write must not.  It leaves
    #     a term whose completion purged and then failed; B is then a
    #     same-boot RESUME of that term (its startup fence is A2's, still
    #     standing), which must finish it. ──
    if [ "${OUTAGE_TOMB_ARM:-0}" = 1 ]; then
    local TOMBHASH="dd if=$DRBD_DEV iflag=direct bs=512 skip=$((sec + 32)) count=8 status=none | md5sum | cut -c1-32"
    ssh_n "$N1" "umount $MNT 2>/dev/null" 30 >/dev/null   # the module stays: the link is up
    h0=$(ssh_n "$N1" "$TOMBHASH" 30)
    out=$(ssh_n "$N1" "dmesg -C; echo 8192 > /sys/module/mxfs/parameters/dbg_cas_nocaw_ops; $PREP | grep -a NODE_PREP | tail -1
        echo 0 > /sys/module/mxfs/parameters/dbg_cas_nocaw_ops 2>/dev/null
        mountpoint -q $MNT && echo MOUNTED
        echo \"injected=\$(dmesg | grep -ac 'P-DBG-CAS-NOCAW op=bootstrap-tomb')\"
        dmesg | grep -aoE 'P-BOOT-[A-Z-]+|P163-[A-Z-]+' | sort | uniq -c | sort -rn | head -8 | tr '\n' ' '" $((OUTAGE_MOUNT_BUDGET + 30)))
    echo "$out" > "$EVID/outage_arm_a2"
    ssh_n "$N1" "dmesg" 30 > "$EVID/kernlog_a2.$N1"
    h1=$(ssh_n "$N1" "$TOMBHASH" 30)
    [ "$(sed -n 's/^injected=//p' <<<"$out")" -ge 1 ] 2>/dev/null || die "outage test A2: no tombstone swap was attempted, so nothing was exercised: $out"
    [ "$h0" = "$h1" ] || die "outage test A2: the tombstone sectors changed while their swaps were refused: $h0 -> $h1"
    say "  A2: tombstone swaps refused: $(grep '^injected' <<<"$out"), sectors 32-39 unchanged ($h0); $(grep -c MOUNTED <<<"$out") mounted"
    fi
    # ── B ──
    ssh_n "$N1" "umount $MNT 2>/dev/null; rmmod mxfs 2>/dev/null; dmesg -C" 30 >/dev/null
    out=$(ssh_n "$N1" "$PREP" $((OUTAGE_MOUNT_BUDGET + 30)))
    echo "$out" > "$EVID/outage_mount.$N1"
    ssh_n "$N1" "dmesg" 30 > "$EVID/kernlog_b.$N1"
    grep -aq '^NODE_PREP_OK' <<<"$out" || die "outage test B: $N1 did not mount after the pair outage: $(grep -a 'FAIL' <<<"$out" | tail -1)"
    ssh_n "$N1" "dmesg | grep -aE 'P-DRBD-STARTUP-FENCE|P-BOOT-(CLAIMED|SEALED|PHASE3-COMPLETE|RECOVERY-COMPLETE)' | sed 's/^.*mxfs: //' | cut -c1-200" 20 > "$EVID/outage_boot_kernlog"
    if [ "${OUTAGE_TOMB_ARM:-0}" = 1 ]; then
        # B resumed A2's term in the same boot: the fence is A2's
        grep -aq 'P-DRBD-STARTUP-FENCED' "$EVID/kernlog_a2.$N1" || die "outage test A2: $N1 claimed without a startup fence"
        grep -aq 'P-BOOT-RESUMED' "$EVID/kernlog_b.$N1" || die "outage test B: $N1 did not resume A2's term"
        grep -aq 'P-BOOT-RECOVERY-COMPLETE' "$EVID/kernlog_b.$N1" || die "outage test B: $N1 mounted without completing the resumed term"
        grep -ao 'P-DRBD-STARTUP-FENCED.*episode=[^ ]*' "$EVID/kernlog_a2.$N1" | tail -1 >> "$EVID/outage_boot_kernlog"
    else
        grep -q 'P-DRBD-STARTUP-FENCED' "$EVID/outage_boot_kernlog" || die "outage test B: $N1 mounted without a startup fence: $(cat "$EVID/outage_boot_kernlog")"
    fi
    out=$(timeout 30 "$REPO/tools/rig_fence_virsh.sh" status "$N2")
    case "$out" in "STATE $N2 shut off inhibit="*) [ "${out##*inhibit=}" != none ] ;; *) false ;; esac \
        || die "outage test B: startup fencing should have left $N2 off and inhibited: $out"
    say "  B: $N1 fenced $N2 at startup ($(grep -o 'episode=[^ ]*' "$EVID/outage_boot_kernlog" | head -1)) and recovered the pair; $N2 rejoins"
    rejoin_node "$N2" "$N1"
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "cd $MNT/out/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/out/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
        [ "$(sed -n 1p <<<"$out")" = "$n1sum" ] && [ "$(sed -n 2p <<<"$out")" = "$n2sum" ] || die "outage test B: $n reads different data after the outage: $out"
    done
    say "  B: $N1 recovered the pair, $N2 joined; every fsynced file of both nodes intact on both"
    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    out=$(ssh_n "$N1" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/outage_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "outage test: chk_mxfs: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "outage test: passed (cold chk_mxfs clean; MXFS left unmounted)"
}

# A pair outage whose bootstrap owner fails mid-term, after it adopted a victim
# slot (K): the term must be taken over and finished, never left for an
# operator.  On DRBD the owner's startup fence left the peer's disk Outdated, so
# the term can be continued only where the data is current:
#   self     $N1's bootstrap is HELD right after K (bootstrap_inject=13, TEST
#            ONLY) and destroyed there; $N1 boots again, alone (its peer still
#            held off), and its new boot takes over its previous boot's term.
#   foreign  $N1's bootstrap FAILS right after K (bootstrap_inject=3): the mount
#            unwinds, the record stays RECOVERING, $N1 stays up.  $N2 is released
#            and resynced from $N1, and $N2 takes the term over, fencing $N1.
# TAKEOVER_NOCAW_ARM=1 first runs the contender once with the takeover-journal
# swaps refused (dbg_cas_nocaw_ops=16384, as on a device without COMPARE AND
# WRITE): the mount must not succeed, a swap must have been attempted, and the
# journal (bootstrap sector 31) must be byte-identical.  TAKEOVER_CLEAR_ARM=1
# then holds the contender right after its election (bootstrap_inject=15),
# refuses its journal swaps and releases it: the next stage swap and the clear
# of its own entry must both be refused with sector 31 unchanged, and the
# takeover that follows in the same boot must supersede that entry.  Then the contender
# mounts with the mask cleared: P-BOOT-TAKEOVER, P-BOOT-RECOVERY-COMPLETE; the
# other node rejoins; every fsynced file of both nodes intact on both; cold chk.
# Every kernel log is kept in the evidence directory.
TAKEOVER_MOUNT_BUDGET=240  # abandon window 6 s + startup fence (link loss, handler, authority ~10-20 s) + K fence + two-slice recovery (~90 s), twice over
step_takeover_test() {
    local arm=${1:-self} out n1sum n2sum bs_off sec h0 h1 n owner contender ep
    case "$arm" in self) owner=$N1; contender=$N1 ;; foreign) owner=$N1; contender=$N2 ;; *) die "takeover test: arm is self or foreign" ;; esac
    step_mxfs
    bs_off=$(sed -n 's/^ *Bootstrap: *\([0-9]*\) - .*/\1/p' "$EVID/mkfs" | head -1)
    [ -n "$bs_off" ] || die "takeover test: no Bootstrap: line in the mkfs output"
    sec=$((bs_off / 512))
    local TKHASH="dd if=$DRBD_DEV iflag=direct bs=512 skip=$((sec + 31)) count=1 status=none | md5sum | cut -c1-32"
    out=$(ssh_n "$N1" "mkdir -p $MNT/out/n1 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/out/n1/f\$i; done && sync -f $MNT && cd $MNT/out/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    n1sum=$(tail -1 <<<"$out")
    out=$(ssh_n "$N2" "mkdir -p $MNT/out/n2 && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/out/n2/f\$i; done && sync -f $MNT && cd $MNT/out/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    n2sum=$(tail -1 <<<"$out")
    [ ${#n1sum} = 32 ] && [ ${#n2sum} = 32 ] || die "takeover test: could not record checksums ($n1sum / $n2sum)"
    say "takeover test ($arm): files fsynced on both ($n1sum / $n2sum); destroying both nodes at once"
    local dpids=()
    for n in "${NODES[@]}"; do timeout 60 virsh -c qemu:///system destroy "$n" >/dev/null 2>&1 & dpids+=($!); done
    wait "${dpids[@]}"
    for n in "${NODES[@]}"; do
        [ "$(timeout 20 virsh -c qemu:///system domstate "$n")" = "shut off" ] || die "takeover test: $n is not off"
    done
    "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$EVID/outage_power" 2>&1 || die "takeover test: boot: $(tail -1 "$EVID/outage_power")"
    # the module before any DRBD link, as in the outage test
    for n in "${NODES[@]}"; do
        ssh_n "$n" "mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }" 40 >/dev/null
        load_mxfs_node "$n" "$DRBD_DEV"
    done
    both drbdup "$NODE_DRBD_UP
        for i in \$(seq 1 $REJOIN_BUDGET); do [ \"\$(drbdadm cstate $RES) \$(drbdadm dstate $RES)\" = 'Connected UpToDate/UpToDate' ] && break; sleep 1; done
        $NODE_PROMOTE
        mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }" $((REJOIN_BUDGET + 45))
    need_dual_primary
    local KO_MD5; KO_MD5=$(md5sum "$KO" | awk '{print $1}')
    local PREP="MXFS_KEEP_LOADED=1 MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp"
    # ── the owner: claims (its startup fence holds $N2 off), seals, adopts K
    if [ "$arm" = self ]; then
        out=$(ssh_n "$owner" "dmesg -C; echo 13 > /sys/module/mxfs/parameters/bootstrap_inject; nohup env $PREP > /run/tk_owner.log 2>&1 < /dev/null &
            for i in \$(seq 1 $OUTAGE_MOUNT_BUDGET); do dmesg | grep -q 'P-BOOT-INJECT-HOLD point=13' && break; sleep 1; done
            dmesg | grep -q 'P-BOOT-INJECT-HOLD point=13' && echo HELD || echo NOT_HELD" $((OUTAGE_MOUNT_BUDGET + 30)))
        ssh_n "$owner" "dmesg" 30 > "$EVID/kernlog_owner.$owner"
        grep -q '^HELD' <<<"$out" || die "takeover test: $owner's bootstrap never reached the hold after K: $(grep -aoE 'P-BOOT-[A-Z-]+' "$EVID/kernlog_owner.$owner" | sort | uniq -c | tr '\n' ' ')"
        grep -q 'P-BOOT-ADOPT slot=' "$EVID/kernlog_owner.$owner" || die "takeover test: $owner is held but adopted no K"
        say "  $owner claimed, sealed and adopted K ($(grep -ao 'P-BOOT-ADOPT slot=[0-9]*' "$EVID/kernlog_owner.$owner" | head -1)); held there, destroying it"
        timeout 60 virsh -c qemu:///system destroy "$owner" >/dev/null 2>&1 || die "takeover test: virsh destroy $owner failed"
        out=$(timeout 30 "$REPO/tools/rig_fence_virsh.sh" status "$N2")
        case "$out" in "STATE $N2 shut off inhibit="*) [ "${out##*inhibit=}" != none ] ;; *) false ;; esac \
            || die "takeover test: $owner's startup fence should have left $N2 off and inhibited: $out"
        "$REPO/scripts/lab_power.sh" up "$owner" > "$EVID/owner_power" 2>&1 || die "takeover test: $owner did not boot"
        out=$(ssh_n "$owner" "$NODE_DRBD_UP
            for i in \$(seq 1 $REJOIN_BUDGET); do case \"\$(drbdadm dstate $RES)\" in UpToDate/*) break ;; esac; sleep 1; done
            drbdadm primary $RES 2>&1 | tail -1
            mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
            echo \"ALONE \$(drbdadm role $RES) \$(drbdadm dstate $RES) \$(drbdadm cstate $RES)\"" $((REJOIN_BUDGET + 40)))
        grep -q '^ALONE Primary/' <<<"$out" || die "takeover test: $owner is not Primary alone after its reboot: $(tail -1 <<<"$out")"
        say "  $owner rebooted alone: $(grep '^ALONE' <<<"$out")"
    else
        out=$(ssh_n "$owner" "dmesg -C; echo 3 > /sys/module/mxfs/parameters/bootstrap_inject; $PREP 2>&1 | grep -a NODE_PREP | tail -1
            mountpoint -q $MNT && echo STILL_MOUNTED
            echo 0 > /sys/module/mxfs/parameters/bootstrap_inject 2>/dev/null" $((OUTAGE_MOUNT_BUDGET + 30)))
        ssh_n "$owner" "dmesg" 30 > "$EVID/kernlog_owner.$owner"
        grep -q STILL_MOUNTED <<<"$out" && die "takeover test: $owner mounted through the fail point"
        grep -q 'P-BOOT-INJECT point=3' "$EVID/kernlog_owner.$owner" || die "takeover test: $owner's fail point after K never fired: $(grep -aoE 'P-BOOT-[A-Z-]+' "$EVID/kernlog_owner.$owner" | sort | uniq -c | tr '\n' ' ')"
        say "  $owner claimed, sealed, adopted K and failed there (record left RECOVERING); $N2 is released and resynced"
        ep=$(timeout 30 "$REPO/tools/rig_fence_virsh.sh" status "$N2"); ep=${ep##*inhibit=}
        [ "$ep" != none ] && [ -n "$ep" ] || die "takeover test: $N2 is not inhibited after $owner's startup fence"
        out=$("$REPO/tools/rig_fence_virsh.sh" release "$N2" "$ep" "$owner")
        [ "$out" = "RELEASED $N2 episode=$ep" ] || die "takeover test: release: $out"
        "$REPO/scripts/lab_power.sh" up "$N2" > "$EVID/contender_power" 2>&1 || die "takeover test: $N2 did not boot"
        out=$(ssh_n "$N2" "$NODE_DRBD_UP
            for i in \$(seq 1 $REJOIN_BUDGET); do [ \"\$(drbdadm dstate $RES 2>/dev/null)\" = UpToDate/UpToDate ] && { drbdadm primary $RES 2>&1 | tail -1; break; }; sleep 1; done
            mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
            echo \"RESYNCED \$(drbdadm role $RES) \$(drbdadm dstate $RES)\"" $((REJOIN_BUDGET + 40)))
        grep -q '^RESYNCED Primary/Primary UpToDate/UpToDate' <<<"$out" || die "takeover test: $N2 did not resync to Primary/Primary: $(tail -1 <<<"$out")"
        say "  $N2 resynced from $owner, Primary/Primary"
    fi
    # ── TAKEOVER_NOCAW_ARM: the contender with its takeover-journal swaps refused
    if [ "${TAKEOVER_NOCAW_ARM:-0}" = 1 ]; then
        h0=$(ssh_n "$contender" "$TKHASH" 30)
        out=$(ssh_n "$contender" "dmesg -C; echo 16384 > /sys/module/mxfs/parameters/dbg_cas_nocaw_ops; $PREP 2>&1 | grep -a NODE_PREP | tail -1
            echo 0 > /sys/module/mxfs/parameters/dbg_cas_nocaw_ops 2>/dev/null
            mountpoint -q $MNT && echo STILL_MOUNTED
            echo \"injected=\$(dmesg | grep -ac 'P-DBG-CAS-NOCAW op=bootstrap-takeover')\"
            umount $MNT 2>/dev/null; rmmod mxfs 2>/dev/null" $((TAKEOVER_MOUNT_BUDGET + 30)))
        ssh_n "$contender" "dmesg" 30 > "$EVID/kernlog_nocaw.$contender"
        echo "$out" > "$EVID/takeover_nocaw"
        h1=$(ssh_n "$contender" "$TKHASH" 30)
        grep -q STILL_MOUNTED <<<"$out" && die "takeover test NOCAW: $contender mounted with every takeover-journal swap refused"
        [ "$(sed -n 's/^injected=//p' <<<"$out")" -ge 1 ] 2>/dev/null || die "takeover test NOCAW: no takeover-journal swap was attempted: $(grep -aoE 'P-BOOT-[A-Z-]+' "$EVID/kernlog_nocaw.$contender" | sort | uniq -c | tr '\n' ' ')"
        [ "$h0" = "$h1" ] && [ ${#h0} = 32 ] || die "takeover test NOCAW: the takeover journal changed while its swaps were refused: $h0 -> $h1"
        say "  NOCAW: $contender's takeover refused with its journal swaps refused ($(grep '^injected' <<<"$out")), sector 31 unchanged ($h0)"
    fi
    # ── TAKEOVER_CLEAR_ARM: the contender elected, then its journal swaps
    #    refused: its next stage swap fails, and the clear of its own entry on
    #    the way out must be refused too and leave sector 31 as it was.  The
    #    entry it leaves names this boot, so the takeover below must supersede
    #    it (P-BOOT-CONTENDER-OWN-BOOT) instead of refusing to fence itself.
    if [ "${TAKEOVER_CLEAR_ARM:-0}" = 1 ]; then
        local P=/sys/module/mxfs/parameters
        out=$(ssh_n "$contender" "dmesg -C; echo 15 > /sys/module/mxfs/parameters/bootstrap_inject; nohup env $PREP > /run/tk_clear.log 2>&1 < /dev/null &
            for i in \$(seq 1 $TAKEOVER_MOUNT_BUDGET); do dmesg | grep -q 'P-BOOT-INJECT-HOLD point=15' && break; sleep 1; done
            dmesg | grep -q 'P-BOOT-INJECT-HOLD point=15' || { echo NOT_ELECTED; exit 0; }
            echo 16384 > $P/dbg_cas_nocaw_ops; sleep 3
            echo \"H0=\$($TKHASH)\"
            echo 0 > $P/bootstrap_inject
            for i in \$(seq 1 $TAKEOVER_MOUNT_BUDGET); do grep -q NODE_PREP /run/tk_clear.log && break; sleep 1; done
            echo 0 > $P/dbg_cas_nocaw_ops
            echo \"H1=\$($TKHASH)\"
            mountpoint -q $MNT && echo STILL_MOUNTED
            echo \"clear_injected=\$(dmesg | grep -ac 'P-DBG-CAS-NOCAW op=bootstrap-takeover-clear')\"
            umount $MNT 2>/dev/null; rmmod mxfs 2>/dev/null" $((2 * TAKEOVER_MOUNT_BUDGET + 60)))
        ssh_n "$contender" "dmesg" 30 > "$EVID/kernlog_clear.$contender"
        echo "$out" > "$EVID/takeover_clear"
        grep -q NOT_ELECTED <<<"$out" && die "takeover test CLEAR: $contender was never elected: $(grep -aoE 'P-BOOT-[A-Z-]+' "$EVID/kernlog_clear.$contender" | sort | uniq -c | tr '\n' ' ')"
        grep -q STILL_MOUNTED <<<"$out" && die "takeover test CLEAR: $contender mounted with its journal swaps refused"
        [ "$(sed -n 's/^clear_injected=//p' <<<"$out")" -ge 1 ] 2>/dev/null || die "takeover test CLEAR: no journal clear was attempted: $(grep -aoE 'P-BOOT-TK-[A-Z-]+|P-DBG-CAS-NOCAW op=[a-z-]+' "$EVID/kernlog_clear.$contender" | sort | uniq -c | tr '\n' ' ')"
        h0=$(sed -n 's/^H0=//p' <<<"$out"); h1=$(sed -n 's/^H1=//p' <<<"$out")
        [ "$h0" = "$h1" ] && [ ${#h0} = 32 ] || die "takeover test CLEAR: the takeover journal changed while its swaps were refused: $h0 -> $h1"
        say "  CLEAR: $contender elected, then its stage swap and its journal clear refused ($(grep '^clear_injected' <<<"$out")), sector 31 unchanged ($h0); its entry is left naming this boot"
    fi
    # ── the takeover
    out=$(ssh_n "$contender" "dmesg -C; $PREP 2>&1" $((TAKEOVER_MOUNT_BUDGET + 30)))
    echo "$out" > "$EVID/takeover_mount.$contender"
    ssh_n "$contender" "dmesg" 30 > "$EVID/kernlog_takeover.$contender"
    grep -aq '^NODE_PREP_OK' <<<"$out" || die "takeover test: $contender did not mount: $(grep -aoE 'P-BOOT-[A-Z-]+ [^ ]*' "$EVID/kernlog_takeover.$contender" | tail -4 | tr '\n' ' ')"
    grep -q 'P-BOOT-TAKEOVER term=' "$EVID/kernlog_takeover.$contender" || die "takeover test: $contender mounted without a takeover"
    grep -q 'P-BOOT-RECOVERY-COMPLETE' "$EVID/kernlog_takeover.$contender" || die "takeover test: $contender mounted without completing the bootstrap"
    if [ "${TAKEOVER_CLEAR_ARM:-0}" = 1 ]; then
        grep -q 'P-BOOT-CONTENDER-OWN-BOOT' "$EVID/kernlog_takeover.$contender" || die "takeover test: the entry the CLEAR arm left was not superseded as this boot's own"
    fi
    say "  $contender took the term over and completed it: $(grep -ao 'P-BOOT-TAKEOVER term=[0-9]*->[0-9]* [^ ]* [^ ]* kind=[^ ]*' "$EVID/kernlog_takeover.$contender" | head -1)"
    # ── the other node rejoins; read-back on both
    if [ "$arm" = self ]; then rejoin_node "$N2" "$N1"; else rejoin_node "$N1" "$N2"; fi
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "cd $MNT/out/n1 && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $MNT/out/n2 && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
        [ "$(sed -n 1p <<<"$out")" = "$n1sum" ] && [ "$(sed -n 2p <<<"$out")" = "$n2sum" ] || die "takeover test: $n reads different data after the takeover: $out"
    done
    say "  both mounted; every fsynced file of both nodes intact on both"
    both stop "$NODE_UNMOUNT; echo STOP_OK" 120
    out=$(ssh_n "$N1" "$NODE_REPO/tools/chk_mxfs $DRBD_DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/takeover_chk"
    grep -q 'CHK_RC=0' <<<"$out" || die "takeover test: chk_mxfs: $(tail -3 <<<"$out" | tr '\n' ' ')"
    say "takeover test ($arm): passed (cold chk_mxfs clean; MXFS left unmounted)"
}

# DRBD over backing disks of 4096-byte logical blocks (docs/4kn-support.md).
# DRBD takes the largest logical block of its backing disks, so a resource on
# two such disks is a 4K-native device, and MXFS's COMPARE AND WRITE on it is
# the PAL's emulation (pal/linux/drbd.c) working in the device's blocks: its
# three lock units each the first 512 bytes of a block of its own, every swap
# one compared block and whole blocks written.  Two arms, each on a throwaway
# resource beside the rig's own (minor FOURKN_MINOR, port FOURKN_PORT) whose
# disk on each node is a loop device over an image on that node's own disk:
# `512`, the control and the 512-byte path the change also touched, and
# `4096`, the arm under test.  Each arm, on its own resource:
#   1. both disks of the arm's sector size and DRBD Primary/Primary
#      UpToDate/UpToDate Connected on a device of that logical block (two
#      fresh zeroed images are identical, so the bitmap is cleared rather than
#      synced);
#   2. mkfs on $N1, which lays the volume out for the device's logical block,
#      and a mount on both, each attaching the emulation with the arm's block
#      (P-DRBD-CAS-ATTACH lbs=);
#   3. each node writes 64 MiB the other reads back intact; then both change
#      and stat inodes that share blocks (tests/fourkn_merge_worker.sh), the
#      first FOURKN_HOLD_N merged blocks of each node held FOURKN_HOLD_MS
#      between read and swap, as tests/fourkn_merge_2node.sh holds them;
#   4. both unmount and mount again, every file reads its own writer's last
#      mode and both 64 MiB files their sums, both unmount, chk_mxfs on $N1
#      finds nothing;
#   5. no swap refused for its unit, block or area (P-DRBD-CAS-UNIT-REFUSED,
#      P-DRBD-CAS-AREA-REFUSED, P-LBS-REFUSED), no merged write failed, no
#      corruption, shutdown, BUG or Oops; the emulation served swaps (ops in
#      its P-DRBD-CAS-DETACH line) and, at 4096, the merged write ran.
# Like `up`, it takes the rig's own resource down first, since the module loads
# before any DRBD link is up, and leaves both nodes with neither resource up.
FOURKN_MINOR=20
FOURKN_PORT=7820
FOURKN_RES=mxfs4kn
FOURKN_MNT=/mnt/fourkn_drbd
FOURKN_SIZE=4G
FOURKN_ROUNDS=20
FOURKN_NF=64
FOURKN_HOLD_N=${FOURKN_HOLD_N:-64}
FOURKN_HOLD_MS=${FOURKN_HOLD_MS:-20}
fourkn_teardown() {  # every arm's resource, loop and image, on both nodes
    # A worker still running holds the mount between its steps, where fuser
    # finds nothing open: it is stopped by its pid (a timeout(1) that execs
    # it; a pid reused by anything else is left alone).  drbdadm's exit is not
    # read: the minor leaving /proc/drbd is what says the resource is down,
    # and a loop device DRBD still holds cannot be detached.
    both fkdown "w=\$(cat /root/fourkn_worker.pid 2>/dev/null)
        if [ -n \"\$w\" ] && [ \"\$(cat /proc/\$w/comm 2>/dev/null)\" = timeout ]; then
            kill \$w
            for t in \$(seq 1 30); do [ -e /proc/\$w ] || break; sleep 1; done
            [ -e /proc/\$w ] && { echo \"FKDOWN_FAIL worker \$w still running\"; exit 1; }
        fi
        rm -f /root/fourkn_worker.pid
        for m in \$(awk '\$2 == \"$FOURKN_MNT\" {print \$2}' /proc/mounts); do $(fuser_mounted_cmd '$m' 1) timeout 30 umount \$m; done
        for t in 1 2 3; do
            grep -q '^ *$FOURKN_MINOR: ' /proc/drbd 2>/dev/null || break  # harness-lint: ok - inside the double-quoted remote command, so the minor expands on this host before ssh
            [ -e /etc/drbd.d/$FOURKN_RES.res ] && timeout 30 drbdadm down $FOURKN_RES >/dev/null 2>&1
            grep -q '^ *$FOURKN_MINOR: ' /proc/drbd 2>/dev/null && sleep 1  # harness-lint: ok - inside the double-quoted remote command, so the minor expands on this host before ssh
        done
        if grep -q '^ *$FOURKN_MINOR: ' /proc/drbd 2>/dev/null; then echo \"FKDOWN_FAIL minor $FOURKN_MINOR still up: \$(grep '^ *$FOURKN_MINOR: ' /proc/drbd)\"; exit 1; fi
        rm -f /etc/drbd.d/$FOURKN_RES.res
        for img in /root/mxfs_4kn_512.img /root/mxfs_4kn_4096.img; do
            for l in \$(losetup -j \$img 2>/dev/null | cut -d: -f1); do losetup -d \$l; done
            rm -f \$img
        done
        grep -q ' $FOURKN_MNT ' /proc/mounts && echo FKDOWN_FAIL mounted || echo FKDOWN_OK" 90
}
fourkn_arm() {  # <sector size>
    local ss=$1 n w out mark t0 m1 m2 p1 p2 rc1 rc2 bad mis ops wbound stall fails=0 pace=0
    declare -A LOOP
    local dev=/dev/drbd$FOURKN_MINOR dir=$FOURKN_MNT/merge tag="fourkn_$ss"
    local P=/sys/module/mxfs/parameters ctrs="iwr_merge_blocks iwr_merge_miscompares iwr_merge_failed iwr_merge_empty"
    ck() { if [ "$2" = "$3" ]; then say "  PASS $1 ($2)"; else say "  FAIL $1 got=$2 want=$3"; fails=$((fails + 1)); fi; }
    mark="FOURKN-DRBD-$ss-$(date -u +%Y%m%dT%H%M%SZ)"
    say "fourkn-test arm $ss: resource $FOURKN_RES on loop devices of $ss-byte sectors ($mark)"
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "echo $mark > /dev/kmsg; truncate -s $FOURKN_SIZE /root/mxfs_4kn_$ss.img && l=\$(losetup --sector-size $ss -f --show /root/mxfs_4kn_$ss.img) && echo LOOP_OK \$l \$(blockdev --getss \$l)" 20)
        echo "$out" > "$EVID/${tag}_loop.$n"
        [ "$(grep -c "^LOOP_OK /dev/loop[0-9]* $ss$" <<<"$out")" = 1 ] || die "fourkn-test $ss: $n has no loop device of $ss-byte sectors: $out"
        LOOP[$n]=$(awk '$1 == "LOOP_OK" {print $2}' <<<"$out")
    done
    out=$(drbd_res "$FOURKN_RES" "$FOURKN_MINOR" "$FOURKN_PORT" "${LOOP[$N1]}" "${LOOP[$N2]}")
    echo "$out" > "$EVID/${tag}.res"
    both "${tag}_md" "
        echo '$(base64 -w0 <<<"$out")' | base64 -d > /etc/drbd.d/$FOURKN_RES.res
        drbdadm -- --force create-md $FOURKN_RES </dev/null >/tmp/drbd_rig_fk_md.log 2>&1 || { echo \"MD_FAIL \$(tail -1 /tmp/drbd_rig_fk_md.log)\"; exit 1; }
        drbdadm up $FOURKN_RES >/tmp/drbd_rig_fk_up.log 2>&1 || { echo \"MD_FAIL up: \$(tail -1 /tmp/drbd_rig_fk_up.log)\"; exit 1; }
        echo MD_OK" 60
    for n in "${NODES[@]}"; do grep -aq '^MD_OK' "$EVID/${tag}_md.$n" || die "fourkn-test $ss: $n: $(tail -1 "$EVID/${tag}_md.$n")"; done
    out=$(ssh_n "$N1" "for i in \$(seq 1 $CONNECT_BUDGET); do [ \"\$(drbdadm cstate $FOURKN_RES)\" = Connected ] && break; sleep 1; done
        drbdadm -- --clear-bitmap new-current-uuid $FOURKN_RES 2>&1 | tail -1
        for i in \$(seq 1 10); do [ \"\$(drbdadm dstate $FOURKN_RES)\" = UpToDate/UpToDate ] && break; sleep 1; done
        drbdadm primary $FOURKN_RES 2>&1 | tail -1; echo \"STATE \$(drbdadm cstate $FOURKN_RES) \$(drbdadm dstate $FOURKN_RES)\"" $((CONNECT_BUDGET + 30)))
    echo "$out" > "$EVID/${tag}_connect"
    grep -q '^STATE Connected UpToDate/UpToDate$' <<<"$out" || die "fourkn-test $ss: the fresh pair did not connect UpToDate: $(tail -2 <<<"$out" | tr '\n' ' ')"
    ssh_n "$N2" "drbdadm primary $FOURKN_RES 2>&1 | tail -1" 20 > "$EVID/${tag}_primary2"
    both "${tag}_role" "drbdadm role $FOURKN_RES; drbdadm dstate $FOURKN_RES; drbdadm cstate $FOURKN_RES; blockdev --getss $dev" 20
    for n in "${NODES[@]}"; do
        [ "$(tr '\n' ' ' < "$EVID/${tag}_role.$n")" = "Primary/Primary UpToDate/UpToDate Connected $ss " ] \
            || die "fourkn-test $ss: $n is [$(tr '\n' ' ' < "$EVID/${tag}_role.$n")], not Primary/Primary UpToDate/UpToDate Connected on a $ss-byte device"
    done
    say "  DRBD Primary/Primary UpToDate/UpToDate Connected on $dev, logical block $ss on both"

    # mkfs_mxfs refuses while the peer is Primary (tools/mxfs_offline.h mxfs_off_device_writers):
    # the peer steps down for the format and back up after, as step_mxfs does
    out=$(ssh_n "$N2" "drbdadm secondary $FOURKN_RES 2>&1 | tail -1; drbdadm role $FOURKN_RES" 20)
    echo "$out" > "$EVID/${tag}_secondary2"
    grep -q '^Secondary/Primary$' <<<"$out" || die "fourkn-test $ss: $N2 did not step down to Secondary for the format: $(tr '\n' ' ' <<<"$out")"
    out=$(ssh_n "$N1" "$NODE_REPO/tools/mkfs_mxfs -f -n $LOG_SLICES $dev 2>&1 | tail -2; echo MKFS_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/${tag}_mkfs"
    grep -q '^MKFS_RC=0$' <<<"$out" || die "fourkn-test $ss: mkfs on $N1: $(tr '\n' ' ' <<<"$out")"
    out=$(ssh_n "$N2" "drbdadm primary $FOURKN_RES 2>&1 | tail -1; drbdadm role $FOURKN_RES" 20)
    echo "$out" > "$EVID/${tag}_reprimary2"
    grep -q '^Primary/Primary$' <<<"$out" || die "fourkn-test $ss: $N2 did not come back Primary after the format: $(tr '\n' ' ' <<<"$out")"
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "mkdir -p $FOURKN_MNT; timeout 110 mount -t mxfs $dev $FOURKN_MNT; echo MOUNT_RC=\$?" 120)
        echo "$out" > "$EVID/${tag}_mount.$n"
        grep -q '^MOUNT_RC=0$' <<<"$out" || die "fourkn-test $ss: mount on $n: $(tr '\n' ' ' <<<"$out")"
    done
    say "  mkfs on $N1, mounted on both"

    # 64 MiB each way
    out=$(ssh_n "$N1" "dd if=/dev/urandom of=$FOURKN_MNT/from_$N1 bs=1M count=64 status=none && sync && md5sum < $FOURKN_MNT/from_$N1" 60)
    m1=$(awk 'NF {print $1}' <<<"$out" | tail -1)
    ck "$N2 reads $N1's 64 MiB file intact" "$(ssh_n "$N2" "md5sum < $FOURKN_MNT/from_$N1" 60 | awk 'NF {print $1}' | tail -1)" "${m1:-none}"
    out=$(ssh_n "$N2" "dd if=/dev/urandom of=$FOURKN_MNT/from_$N2 bs=1M count=64 status=none && sync && md5sum < $FOURKN_MNT/from_$N2" 60)
    m2=$(awk 'NF {print $1}' <<<"$out" | tail -1)
    ck "$N1 reads $N2's 64 MiB file intact" "$(ssh_n "$N1" "md5sum < $FOURKN_MNT/from_$N2" 60 | awk 'NF {print $1}' | tail -1)" "${m2:-none}"

    # inodes that share blocks, both nodes at once; each file's mode as made,
    # which it keeps if its writer is stopped before reaching it
    ssh_n "$N1" "mkdir -p $dir && for i in \$(seq 1 $FOURKN_NF); do : > $dir/f\$i; done && sync && for i in \$(seq 1 $FOURKN_NF); do echo \$i \$(stat -c '%i %a' $dir/f\$i); done" 20 > "$EVID/${tag}_inodes"
    [ "$(grep -cE '^[0-9]+ [0-9]+ [0-9]+$' "$EVID/${tag}_inodes")" = "$FOURKN_NF" ] || die "fourkn-test $ss: $N1 made $(grep -cE '^[0-9]+ [0-9]+ [0-9]+$' "$EVID/${tag}_inodes")/$FOURKN_NF files"
    both "${tag}_arm" "for c in $ctrs; do echo 0 > $P/\$c; done; echo $FOURKN_HOLD_MS > $P/dbg_iwr_merge_hold_ms; echo $FOURKN_HOLD_N > $P/dbg_iwr_merge_hold_n; cat $P/dbg_iwr_merge_hold_n" 20
    for n in "${NODES[@]}"; do [ "$(cat "$EVID/${tag}_arm.$n")" = "$FOURKN_HOLD_N" ] || die "fourkn-test $ss: $n did not arm the hold: $(cat "$EVID/${tag}_arm.$n")"; done
    # The workload's bound, kept on the node so that a stop leaves its state
    # known: tests/fourkn_merge_2node.sh's derivation of this workload (~6 s,
    # twice 20 rounds of lock round trips and merged writes) plus every held
    # block's wait.  At the bound the worker stops after the step in hand;
    # waiting longer than the release policy's stall limit for that is a stall.
    # ssh connects in well under 10 s.
    wbound=$(( 6 + (2 * FOURKN_HOLD_N * FOURKN_HOLD_MS + 999) / 1000 ))
    stall=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["stall_limit_s"])' "$REPO/data/release_policy.json") \
        || die "fourkn-test $ss: no stall_limit_s in data/release_policy.json"
    t0=$(date +%s%N)
    ssh_n "$N1" "echo \$\$ > /root/fourkn_worker.pid; exec timeout --foreground $wbound $NODE_REPO/tests/fourkn_merge_worker.sh $dir 1 $FOURKN_ROUNDS $FOURKN_NF" $((wbound + stall + 10)) > "$EVID/${tag}_w1" & p1=$!
    ssh_n "$N2" "echo \$\$ > /root/fourkn_worker.pid; exec timeout --foreground $wbound $NODE_REPO/tests/fourkn_merge_worker.sh $dir 0 $FOURKN_ROUNDS $FOURKN_NF" $((wbound + stall + 10)) > "$EVID/${tag}_w2" & p2=$!
    wait "$p1"; rc1=$?; wait "$p2"; rc2=$?
    say "  workload ${wbound}s bound on each node, wall $(( ($(date +%s%N) - t0) / 1000000 )) ms; $N1 rc=$rc1 $(grep -a '^WORKER' "$EVID/${tag}_w1" | tail -1); $N2 rc=$rc2 $(grep -a '^WORKER' "$EVID/${tag}_w2" | tail -1)"
    for w in 1 2; do
        [ "$w" = 1 ] && n=$N1 || n=$N2
        ck "$n's worker ended within its bound and the ${stall}s stall limit" "$(grep -acE '^WORKER_(DONE|STOPPED) ' "$EVID/${tag}_w$w")" 1
        ck "every chmod and stat on $n returned without error" "$(sed -n 's/^WORKER_[A-Z]* .*errors=\([0-9]*\) .*/\1/p' "$EVID/${tag}_w$w")" 0
        # pace is counted apart: on DRBD a peer-file stat costs ledger commits
        # (D-DRBD-PAIR-NEW-FILES-COST-A-LEDGER-COMMIT-TO-CREATE-AND-TO-STAT-FROM-THE-PEER)
        if grep -aq "^WORKER_DONE rounds=$FOURKN_ROUNDS " "$EVID/${tag}_w$w"; then
            say "  PASS $n's half ran its $FOURKN_ROUNDS rounds within ${wbound}s"
        else
            say "  FAIL (pace) $n's half did not run its $FOURKN_ROUNDS rounds within ${wbound}s: $(grep -a '^WORKER' "$EVID/${tag}_w$w" | tail -1)"
            pace=$((pace + 1))
        fi
    done
    # what each file must read: the mode its writer last set, else as made
    awk 'FNR == NR {want[$1] = $3; next} $1 == "MODE" {want[$2] = $3} END {for (i in want) print i, want[i]}' \
        "$EVID/${tag}_inodes" "$EVID/${tag}_w1" "$EVID/${tag}_w2" | sort -n > "$EVID/${tag}_want"
    ck "each worker reported only its own files" "$(awk '$1 == "MODE" && $2 % 2 != 1' "$EVID/${tag}_w1" | wc -l):$(awk '$1 == "MODE" && $2 % 2 != 0' "$EVID/${tag}_w2" | wc -l)" 0:0
    both "${tag}_ctr" "echo dbg_iwr_merge_hold_left=\$(cat $P/dbg_iwr_merge_hold_n); echo 0 > $P/dbg_iwr_merge_hold_n; for c in $ctrs; do echo \$c=\$(cat $P/\$c); done" 20
    for n in "${NODES[@]}"; do say "  $n: $(tr '\n' ' ' < "$EVID/${tag}_ctr.$n")"; done

    # both unmount, both mount again: what each wrote is what both read
    both "${tag}_um1" "timeout 55 umount $FOURKN_MNT; echo UMOUNT_RC=\$?" 60
    for n in "${NODES[@]}"; do ck "$n unmounts" "$(grep -c '^UMOUNT_RC=0$' "$EVID/${tag}_um1.$n")" 1; done
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "timeout 110 mount -t mxfs $dev $FOURKN_MNT; echo MOUNT_RC=\$?" 120)
        grep -q '^MOUNT_RC=0$' <<<"$out" || die "fourkn-test $ss: remount on $n: $(tr '\n' ' ' <<<"$out")"
    done
    for n in "${NODES[@]}"; do
        ssh_n "$n" "echo 3 > /proc/sys/vm/drop_caches; for i in \$(seq 1 $FOURKN_NF); do echo \$i \$(stat -c %a $dir/f\$i); done; md5sum < $FOURKN_MNT/from_$N1; md5sum < $FOURKN_MNT/from_$N2" 60 > "$EVID/${tag}_modes.$n"
        bad=$(awk 'FNR == NR {want[$1] = $2; next} /^[0-9]+ [0-9]+$/ {n++; if (!($1 in want) || $2 != want[$1]) b++} END {print n + 0 ":" b + 0}' "$EVID/${tag}_want" "$EVID/${tag}_modes.$n")
        ck "every file reads the mode its writer last set, on $n after the remount" "$bad" "$FOURKN_NF:0"
        ck "both 64 MiB files read intact on $n after the remount" "$(grep -cE "^($m1|$m2)  -\$" "$EVID/${tag}_modes.$n")" 2
    done
    both "${tag}_um2" "timeout 55 umount $FOURKN_MNT; echo UMOUNT_RC=\$?" 60
    for n in "${NODES[@]}"; do ck "$n unmounts again" "$(grep -c '^UMOUNT_RC=0$' "$EVID/${tag}_um2.$n")" 1; done
    out=$(ssh_n "$N1" "$NODE_REPO/tools/chk_mxfs $dev 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" 120)
    echo "$out" > "$EVID/${tag}_chk"
    ck "chk_mxfs finds nothing on $dev" "$(grep -c '^CHK_RC=0$' <<<"$out")" 1

    for n in "${NODES[@]}"; do
        ssh_n "$n" "dmesg | sed -n '/$mark/,\$p'" 30 > "$EVID/${tag}_dmesg.$n"
        [ "$(head -1 "$EVID/${tag}_dmesg.$n" | grep -ac "$mark")" = 1 ] || die "fourkn-test $ss: $n's kernel ring no longer holds $mark: the log checks would read nothing"
        ck "$n attached the emulation in $ss-byte blocks" "$(grep -ac "P-DRBD-CAS-ATTACH dev=[0-9]*:$FOURKN_MINOR .* lbs=$ss " "$EVID/${tag}_dmesg.$n")" 2
        ck "no swap refused for its unit, block or area on $n" "$(grep -acE 'P-DRBD-CAS-UNIT-REFUSED|P-DRBD-CAS-AREA-REFUSED|P-DRBD-CAS-LBS-REFUSED|P-LBS-REFUSED' "$EVID/${tag}_dmesg.$n")" 0
        ck "no merged write failed or was refused on $n" "$(grep -acE 'P-IWR-MERGE-FAILED|P-IWR-MERGE-REFUSED' "$EVID/${tag}_dmesg.$n")" 0
        ck "no corruption, shutdown, BUG or Oops on $n" "$(grep -acE 'BUG:|Oops|Shutting down filesystem|Corruption|corruption detected' "$EVID/${tag}_dmesg.$n")" 0
        ops=$(grep -a "P-DRBD-CAS-DETACH minor=$FOURKN_MINOR " "$EVID/${tag}_dmesg.$n" | sed -n 's/.* ops=\([0-9]*\) .*/\1/p' | awk '{s += $1} END {print s + 0}')
        mis=$(grep -a "P-DRBD-CAS-DETACH minor=$FOURKN_MINOR " "$EVID/${tag}_dmesg.$n" | sed -n 's/.* miscompares=\([0-9]*\) .*/\1/p' | awk '{s += $1} END {print s + 0}')
        say "  $n: the emulation served $ops swaps over both mounts, $mis of them miscompared"
        ck "the emulation served swaps on $n" "$([ "$ops" -gt 0 ] && echo yes || echo no)" yes
        [ "$ss" = 512 ] || ck "the merged write ran on $n" "$(awk -F= '$1 == "iwr_merge_blocks" {print ($2 > 0) ? "yes" : "no"}' "$EVID/${tag}_ctr.$n")" yes
        ck "iwr_merge_failed is 0 on $n" "$(awk -F= '$1 == "iwr_merge_failed" {print $2}' "$EVID/${tag}_ctr.$n")" 0
    done
    fourkn_teardown
    for n in "${NODES[@]}"; do grep -aq '^FKDOWN_OK' "$EVID/fkdown.$n" || die "fourkn-test $ss: $n did not tear the arm down: $(tail -1 "$EVID/fkdown.$n")"; done
    say "fourkn-test arm $ss: fails=$fails, pace=$pace"
    # 1: a check failed; 2: only the pace did
    [ "$fails" = 0 ] || return 1
    [ "$pace" = 0 ] || return 2
}
step_fourkn_test() {
    local n rc512 rc4096
    "$REPO/scripts/clyde_preflight.sh" > "$EVID/preflight" 2>&1 || die "host preflight: $(tail -1 "$EVID/preflight")"
    say "fourkn-test on $N1 $N2 (build $(modinfo -F srcversion "$KO")); $(tail -1 "$EVID/preflight")"
    "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$EVID/power" 2>&1 || die "power up: $(tail -1 "$EVID/power")"
    # an earlier run's resource first: the module is unloaded and loaded
    # below, and never with a DRBD link up (a load holds a CPU past DRBD's
    # ping timeout, and the peer is fenced)
    trap 'fourkn_teardown; end_holders' EXIT
    fourkn_down_or_die "an earlier run's"
    stop_nodes
    both install "$DRBD_INSTALL" "$APT_BUDGET"
    for n in "${NODES[@]}"; do grep -aq '^INSTALL_OK' "$EVID/install.$n" || die "$n: $(tail -1 "$EVID/install.$n")"; done
    install_fencing
    for n in "${NODES[@]}"; do load_mxfs_node "$n" /dev/null; done
    both srcv "cat /sys/module/mxfs/srcversion" 20
    for n in "${NODES[@]}"; do
        [ "$(tr '\n' ' ' < "$EVID/srcv.$n")" = "$(modinfo -F srcversion "$KO") " ] || die "$n: module not loaded as built: $(tr '\n' ' ' < "$EVID/srcv.$n")"
    done
    # each arm in a subshell, so a refusal in the control still runs the arm
    # under test; a subshell runs no EXIT trap, so whatever an arm that died
    # left up is torn down here, and the next arm starts only on nodes that
    # hold neither its resource nor a worker
    ( fourkn_arm 512 ); rc512=$?
    fourkn_down_or_die "the 512 arm's"
    ( fourkn_arm 4096 ); rc4096=$?
    say "fourkn-test: arm 512 rc=$rc512, arm 4096 rc=$rc4096 (0 pass, 1 a check failed, 2 only the pace); evidence $EVID"
    case "$rc512:$rc4096" in
        0:0) return 0 ;;
        0:2|2:0|2:2) ;;
        *) return 1 ;;
    esac
    # Only the pace missed, every correctness check passed.  A board row's FAIL
    # named only by open noblock records does not fail its cell
    # (tools/criteria.py grade), and the pace of this workload on DRBD is such a
    # record's: each peer-file stat is a PR grant and a release, each a ledger
    # page commit, and on DRBD each commit is emulated swaps of replicated
    # writes.  So a pace miss passes the step while that record is in the queue,
    # rated noblock and reaching 2/net/mesh/drbd, and fails it again once the
    # record is removed or rated anything else.
    local why
    why=$(fourkn_pace_record) || { say "fourkn-test: FAIL on the pace alone: $why"; return 1; }
    say "fourkn-test: the pace missed, every correctness check passed; the pace is $why"
}
FOURKN_PACE_RECORD=D-DRBD-PAIR-NEW-FILES-COST-A-LEDGER-COMMIT-TO-CREATE-AND-TO-STAT-FROM-THE-PEER
fourkn_pace_record() {  # prints how the record covers the pace; 1 when it does not
    python3 - "$REPO" "$FOURKN_PACE_RECORD" <<'PYEOF'
import sys
sys.path.insert(0, sys.argv[1] + "/tools")
import defects
rec = next((e for e in defects.load()["defects"] if e.get("id") == sys.argv[2]), None)
if rec is None:
    sys.exit(print(f"{sys.argv[2]} is not in the defect queue") or 1)
if str(rec.get("impact") or "").lower() != "noblock":
    sys.exit(print(f"{sys.argv[2]} is rated {rec.get('impact') or 'unadjudicated'}, not noblock") or 1)
nodes, selector, platform = defects.parse_at("2/net/mesh/drbd")
if not defects.blocks(rec, nodes, selector, platform):
    sys.exit(print(f"{sys.argv[2]} does not reach 2/net/mesh/drbd") or 1)
print(f"graded by {sys.argv[2]} (open, noblock, reaches 2/net/mesh/drbd)")
PYEOF
}
fourkn_down_or_die() {  # <whose>
    local n
    fourkn_teardown
    for n in "${NODES[@]}"; do
        grep -aq '^FKDOWN_OK' "$EVID/fkdown.$n" || die "fourkn-test: $1 resource or worker is still up on $n: $(tail -1 "$EVID/fkdown.$n")"
    done
}

# ── thin-resync-test ────────────────────────────────────────────────────────
# GitHub issue #2: the tester's SyncTarget logged 'ASSERTION __dec_unacked(device)
# >= 0 FAILED in e_end_resync_block' throughout a resync.  This step measures
# whether DRBD logs it with no MeshXFS code anywhere: mxfs.ko is unloaded and
# never loaded, and the resource names no MeshXFS program (no fence handler,
# fencing left at DRBD's default).  In the in-kernel 8.4 driver a SyncTarget
# whose rs-discard-granularity is non-zero, on a backing disk that takes
# discards, asks for blocks of exactly that size with P_RS_THIN_REQ; the
# SyncSource answers an all-zero block with P_RS_DEALLOCATED, and the
# SyncTarget's receive_rs_deallocated() submits the discard, which completes and
# hands the request to the ack sender's e_end_resync_block() (dec_unacked)
# before drbd_submit_peer_request() returns, and only then counts the request
# unacked (inc_unacked).
# Arms, each on a throwaway loop-backed resource over sparse images, so the
# resync reads holes and discards them with next to no disk I/O on the host:
#   gran   rs-discard-granularity THINRS_GRAN (default 65536) on both nodes
#   zero   rs-discard-granularity 0, DRBD's default: the control
# THINRS_ARMS orders them.  Each arm: up and connect, new-current-uuid
# --clear-bitmap, $N1 Primary writes THINRS_DATA_MB of random data at the start
# of the device (the rest stays zero), $N2 `drbdadm invalidate` (every block
# resynced to it), UpToDate/UpToDate inside THINRS_SYNC_BUDGET, the data area's
# md5 on both backing devices (read O_DIRECT: udev's probe of a new loop device
# leaves its page cache holding what DRBD's writes since replaced), then $N2's
# kernel log since the arm's mark.  One verdict line an arm:
#   THINRS_RESULT arm= gran= asserts= any_assert= suppressed= began= done=
#                 thin_flag= gran_conf= discard_max= mxfs_loaded= md5_match= resync_ms=
# An arm returns 1 when it could not measure (no resync, data areas differ, the
# module loaded); the assertion count is the measurement, never the arm's rc.
THINRS_MINOR=21
THINRS_PORT=7821
THINRS_RES=mxfsthin
THINRS_IMG=/root/mxfs_thinrs.img
# The SyncTarget's image fills to the whole size in arm zero (the resync writes
# every zero block), so its root filesystem needs that much free; the rig's
# guests have ~1.4 GiB.
THINRS_SIZE_MB=${THINRS_SIZE_MB:-512}
THINRS_GRAN=${THINRS_GRAN:-65536}
THINRS_DATA_MB=${THINRS_DATA_MB:-64}
THINRS_ARMS=${THINRS_ARMS:-zero gran zero gran}
THINRS_FREE_MARGIN_MB=256
# Not the pool LUN's 148 MiB/s: the SyncTarget writes (or discards) into a
# loop device over its root image, and 512 MiB was not done in 10 s
# (20261105T082248Z-thin-resync-test).  Measured with a 120 s bound
# (20261105T082540Z-thin-resync-test, test29/test30): arm zero 'Resync done
# (total 13 sec; ... 40324 K/sec)', arm gran 'total 24 sec ... 21840 K/sec'.
# The budget is twice the slower arm's time at that rate, and 2 s for the
# invalidate's state change and the 0.1 s poll.
THINRS_RATE_KS=21840
THINRS_SYNC_BUDGET=$(( (2 * THINRS_SIZE_MB * 1024 + THINRS_RATE_KS - 1) / THINRS_RATE_KS + 2 ))
thinrs_teardown() {  # the resource, its loop device and its image, on both nodes
    both thdown "for t in 1 2 3; do
            grep -q '^ *$THINRS_MINOR: ' /proc/drbd 2>/dev/null || break  # harness-lint: ok - inside the double-quoted remote command, so the minor expands on this host before ssh
            [ -e /etc/drbd.d/$THINRS_RES.res ] && timeout 30 drbdadm down $THINRS_RES >/dev/null 2>&1
            grep -q '^ *$THINRS_MINOR: ' /proc/drbd 2>/dev/null && sleep 1  # harness-lint: ok - inside the double-quoted remote command, so the minor expands on this host before ssh
        done
        if grep -q '^ *$THINRS_MINOR: ' /proc/drbd 2>/dev/null; then echo \"THDOWN_FAIL minor $THINRS_MINOR still up: \$(grep '^ *$THINRS_MINOR: ' /proc/drbd)\"; exit 1; fi
        rm -f /etc/drbd.d/$THINRS_RES.res
        for l in \$(losetup -j $THINRS_IMG 2>/dev/null | cut -d: -f1); do losetup -d \$l; done
        rm -f $THINRS_IMG
        echo THDOWN_OK" 90
}
thinrs_down_or_die() {  # <whose>
    local n
    thinrs_teardown
    for n in "${NODES[@]}"; do
        grep -aq '^THDOWN_OK' "$EVID/thdown.$n" || die "thin-resync-test: $1 resource is still up on $n: $(tail -1 "$EVID/thdown.$n")"
    done
}
thinrs_res() {  # <rs-discard-granularity> <disk N1> <disk N2>: the resource file, identical on both nodes
    local a1 a2
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    cat <<EOF
# written by scripts/drbd_rig.sh thin-resync-test: DRBD alone, no MeshXFS program
resource $THINRS_RES {
    net {
        protocol C;
    }
    disk {
        c-plan-ahead 0;
        resync-rate 1000M;
        rs-discard-granularity $1;
    }
    on $N1 {
        device /dev/drbd$THINRS_MINOR minor $THINRS_MINOR;
        disk "$2";
        address $a1:$THINRS_PORT;
        meta-disk internal;
    }
    on $N2 {
        device /dev/drbd$THINRS_MINOR minor $THINRS_MINOR;
        disk "$3";
        address $a2:$THINRS_PORT;
        meta-disk internal;
    }
}
EOF
}
thinrs_arm() {  # <gran|zero> <index>: the index keeps each arm's evidence apart
    local arm=$1 tag="thinrs_$2_$1" gran n out mark t0 t1 ms sz mx=0 m1 m2 need rsline prog fails=0
    local asserts any suppressed began ended thin conf dmax
    declare -A LOOP
    case "$arm" in
        gran) gran=$THINRS_GRAN ;;
        zero) gran=0 ;;
        *) die "thin-resync-test: no arm '$arm' (gran or zero)" ;;
    esac
    mark="THINRS-$arm-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    say "thin-resync-test arm $arm (rs-discard-granularity $gran): $THINRS_RES on sparse loop images ($mark)"
    for n in "${NODES[@]}"; do
        out=$(ssh_n "$n" "echo $mark > /dev/kmsg; truncate -s ${THINRS_SIZE_MB}M $THINRS_IMG && l=\$(losetup -f --show $THINRS_IMG) && echo LOOP_OK \$l \$(cat /sys/block/\${l#/dev/}/queue/discard_max_bytes) \$(df --output=avail -B1M /root | tail -1 | tr -d ' ') \$([ -d /sys/module/mxfs ] && echo 1 || echo 0)" 20)
        echo "$out" > "$EVID/${tag}_loop.$n"
        [ "$(grep -c '^LOOP_OK /dev/loop[0-9]* [0-9]* [0-9]* [01]$' <<<"$out")" = 1 ] || die "thin-resync-test $arm: $n has no loop device: $out"
        LOOP[$n]=$(awk '$1 == "LOOP_OK" {print $2}' <<<"$out")
        if [ "$n" = "$N2" ]; then need=$((THINRS_SIZE_MB + THINRS_FREE_MARGIN_MB)); else need=$((THINRS_DATA_MB + THINRS_FREE_MARGIN_MB)); fi
        [ "$(awk '$1 == "LOOP_OK" {print $4}' <<<"$out")" -ge "$need" ] || die "thin-resync-test $arm: $n's root filesystem has under $need MiB free: $out"
        [ "$(awk '$1 == "LOOP_OK" {print $5}' <<<"$out")" = 0 ] || mx=1
        [ "$n" = "$N2" ] && dmax=$(awk '$1 == "LOOP_OK" {print $3}' <<<"$out")
    done
    out=$(thinrs_res "$gran" "${LOOP[$N1]}" "${LOOP[$N2]}")
    echo "$out" > "$EVID/${tag}.res"
    both "${tag}_md" "
        echo '$(base64 -w0 <<<"$out")' | base64 -d > /etc/drbd.d/$THINRS_RES.res
        drbdadm dump $THINRS_RES >/tmp/drbd_rig_th_dump.log 2>&1 || { echo \"MD_FAIL dump: \$(tail -1 /tmp/drbd_rig_th_dump.log)\"; exit 1; }
        drbdadm -- --force create-md $THINRS_RES </dev/null >/tmp/drbd_rig_th_md.log 2>&1 || { echo \"MD_FAIL \$(tail -1 /tmp/drbd_rig_th_md.log)\"; exit 1; }
        drbdadm up $THINRS_RES >/tmp/drbd_rig_th_up.log 2>&1 || { echo \"MD_FAIL up: \$(tail -1 /tmp/drbd_rig_th_up.log)\"; exit 1; }
        echo MD_OK" 60
    for n in "${NODES[@]}"; do grep -aq '^MD_OK' "$EVID/${tag}_md.$n" || die "thin-resync-test $arm: $n: $(tail -1 "$EVID/${tag}_md.$n")"; done
    out=$(ssh_n "$N1" "for i in \$(seq 1 $CONNECT_BUDGET); do [ \"\$(drbdadm cstate $THINRS_RES)\" = Connected ] && break; sleep 1; done
        drbdadm -- --clear-bitmap new-current-uuid $THINRS_RES 2>&1 | tail -1
        for i in \$(seq 1 10); do [ \"\$(drbdadm dstate $THINRS_RES)\" = UpToDate/UpToDate ] && break; sleep 1; done
        drbdadm primary $THINRS_RES 2>&1 | tail -1
        echo \"STATE \$(drbdadm cstate $THINRS_RES) \$(drbdadm dstate $THINRS_RES) \$(drbdadm role $THINRS_RES)\"" $((CONNECT_BUDGET + 30)))
    echo "$out" > "$EVID/${tag}_connect"
    grep -q '^STATE Connected UpToDate/UpToDate Primary/Secondary$' <<<"$out" || die "thin-resync-test $arm: the fresh pair did not connect UpToDate with $N1 Primary: $(tail -2 <<<"$out" | tr '\n' ' ')"
    # 64 MiB at the 148 MiB/s replication rate is under a second
    out=$(ssh_n "$N1" "dd if=/dev/urandom of=/dev/drbd$THINRS_MINOR bs=1M count=$THINRS_DATA_MB oflag=direct status=none; echo DD_RC=\$?; blockdev --getsize64 /dev/drbd$THINRS_MINOR" 20)
    echo "$out" > "$EVID/${tag}_write"
    grep -q '^DD_RC=0$' <<<"$out" || die "thin-resync-test $arm: $N1's write: $(tr '\n' ' ' <<<"$out")"
    sz=$(grep -E '^[0-9]+$' <<<"$out" | tail -1)
    [ -n "$sz" ] && [ "$sz" -gt 0 ] || die "thin-resync-test $arm: no size for /dev/drbd$THINRS_MINOR: $(tr '\n' ' ' <<<"$out")"
    # Inconsistent first, so a state read before the invalidate lands is not
    # taken for the resync's end
    t0=$(date +%s%N)
    out=$(ssh_n "$N2" "drbdadm invalidate $THINRS_RES 2>&1 | tail -1
        for i in \$(seq 1 50); do case \"\$(drbdadm dstate $THINRS_RES)\" in Inconsistent/*) break ;; esac; [ \"\$(drbdadm dstate $THINRS_RES)\" = UpToDate/UpToDate ] && grep -q 'Resync done' <(dmesg | awk -v m='$mark' 'f; index(\$0, m) {f=1}') && break; sleep 0.1; done
        for i in \$(seq 1 $((THINRS_SYNC_BUDGET * 10))); do [ \"\$(drbdadm dstate $THINRS_RES)\" = UpToDate/UpToDate ] && break; sleep 0.1; done
        echo \"STATE \$(drbdadm cstate $THINRS_RES) \$(drbdadm dstate $THINRS_RES)\"" $((THINRS_SYNC_BUDGET + 30)))
    t1=$(date +%s%N); ms=$(( (t1 - t0) / 1000000 ))
    echo "$out" > "$EVID/${tag}_resync"
    if ! grep -q '^STATE Connected UpToDate/UpToDate$' <<<"$out"; then
        ssh_n "$N2" "cat /proc/drbd" 20 > "$EVID/${tag}_proc_drbd"
        prog=$(grep -ao "sync'ed: *[0-9.]*%[^)]*([0-9/]*)K" "$EVID/${tag}_proc_drbd" | head -1)
        say "  FAIL $N2's resync did not end UpToDate/UpToDate inside ${THINRS_SYNC_BUDGET} s: $(tail -2 <<<"$out" | tr '\n' ' ')(${prog:-no progress line})"
        fails=$((fails + 1))
    fi
    both "${tag}_md5" "l=\$(losetup -j $THINRS_IMG | cut -d: -f1 | head -1); dd if=\$l bs=1M count=$sz iflag=direct,count_bytes status=none | md5sum | cut -d' ' -f1; echo MXFS=\$([ -d /sys/module/mxfs ] && echo 1 || echo 0)" 60
    m1=$(grep -E '^[0-9a-f]{32}$' "$EVID/${tag}_md5.$N1" | tail -1)
    m2=$(grep -E '^[0-9a-f]{32}$' "$EVID/${tag}_md5.$N2" | tail -1)
    for n in "${NODES[@]}"; do grep -q '^MXFS=0$' "$EVID/${tag}_md5.$n" || mx=1; done
    # the arm's kernel log on both nodes, the SyncTarget's read for the verdict
    for n in "${NODES[@]}"; do
        ssh_n "$n" "dmesg | awk -v m='$mark' 'f; index(\$0, m) {f=1}'" 30 > "$EVID/${tag}_kmsg.$n"
    done
    out=$(ssh_n "$N2" "drbdsetup show $THINRS_RES 2>/dev/null | grep -o 'rs-discard-granularity *[0-9]*' | tr -s ' ' _ | head -1" 20)
    conf=${out:-none}
    asserts=$(grep -ac 'ASSERTION __dec_unacked(device) >= 0 FAILED in e_end_resync_block' "$EVID/${tag}_kmsg.$N2")
    any=$(grep -ac 'ASSERTION' "$EVID/${tag}_kmsg.$N2")
    suppressed=$(grep -ac 'callbacks suppressed' "$EVID/${tag}_kmsg.$N2")
    began=$(grep -ac 'Began resync as SyncTarget' "$EVID/${tag}_kmsg.$N2")
    ended=$(grep -ac 'Resync done' "$EVID/${tag}_kmsg.$N2")
    thin=$(grep -ac 'Feature flags enabled on protocol level: .*THIN_RESYNC' "$EVID/${tag}_kmsg.$N2")
    rsline=$(grep -ao 'Resync done (total [0-9]* sec; paused [0-9]* sec; [0-9]* K/sec)' "$EVID/${tag}_kmsg.$N2" | head -1 | tr ' ' _)
    say "THINRS_RESULT arm=$arm gran=$gran asserts=$asserts any_assert=$any suppressed=$suppressed began=$began done=$ended thin_flag=$thin gran_conf=$conf discard_max=${dmax:-none} mxfs_loaded=$mx md5_match=$([ -n "$m1" ] && [ "$m1" = "$m2" ] && echo 1 || echo 0) resync_ms=$ms drbd=${rsline:-none}"
    [ "$began" = 1 ] && [ "$ended" = 1 ] || { say "  FAIL $N2 logged began=$began done=$ended, not one resync as SyncTarget"; fails=$((fails + 1)); }
    [ -n "$m1" ] && [ "$m1" = "$m2" ] || { say "  FAIL the data areas differ after the resync ($N1 ${m1:-none}, $N2 ${m2:-none})"; fails=$((fails + 1)); }
    [ "$mx" = 0 ] || { say "  FAIL mxfs.ko was loaded on a node during the arm"; fails=$((fails + 1)); }
    [ "$fails" = 0 ]
}
step_thin_resync_test() {
    local a i n rc rcs=""
    "$REPO/scripts/clyde_preflight.sh" > "$EVID/preflight" 2>&1 || die "host preflight: $(tail -1 "$EVID/preflight")"
    say "thin-resync-test on $N1 $N2 (DRBD alone; arms: $THINRS_ARMS); $(tail -1 "$EVID/preflight")"
    "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$EVID/power" 2>&1 || die "power up: $(tail -1 "$EVID/power")"
    trap 'thinrs_teardown; end_holders' EXIT
    thinrs_down_or_die "an earlier run's"
    # unmounts every MXFS mount, unloads mxfs.ko and takes the rig's own resource down
    stop_nodes
    both install "$DRBD_INSTALL" "$APT_BUDGET"
    for n in "${NODES[@]}"; do grep -aq '^INSTALL_OK' "$EVID/install.$n" || die "$n: $(tail -1 "$EVID/install.$n")"; done
    say "  $(grep -ah '^INSTALL_OK' "$EVID/install.$N2" | head -1); mxfs.ko unloaded on both"
    # each arm in a subshell, so one that cannot measure still lets the rest run;
    # a subshell runs no EXIT trap, so its resource is taken down here
    i=0
    for a in $THINRS_ARMS; do
        i=$((i + 1))
        ( thinrs_arm "$a" "$i" ); rc=$?
        rcs="$rcs $a:$rc"
        thinrs_down_or_die "the $a arm's"
    done
    say "thin-resync-test: arms$rcs (0 measured, 1 the arm could not measure); evidence $EVID"
    case "$rcs" in *:1*) return 1 ;; esac
    return 0
}

step_status() {
    local n
    "$POOL" status | grep -E "^LUN|[ ,]($N1|$N2)[ ,]"
    both status "if drbdadm role $RES >/dev/null 2>&1; then drbdadm role $RES; drbdadm dstate $RES; drbdadm cstate $RES; else echo 'DRBD down'; fi; awk '\$3 == \"mxfs\" {print \"mxfs\", \$1, \$2}' /proc/mounts; cat /sys/module/mxfs/srcversion 2>/dev/null" 20
    for n in "${NODES[@]}"; do echo "$n: $(tr '\n' ' ' < "$EVID/status.$n")"; done
}

# third-vote-test <1|0>: D-DRBD-PAIR-WITHOUT-QDEVICE-OR-NODE-FENCE-P1-DOES-NOT-SURVIVE-P0-DEATH.
# The pair as a package installs it with no fence configuration: /etc/mxfs/drbd-fence.conf
# agent=self alone, the fixed tie-break deciding a lost link.
#   1  the module's default (drbd_third_vote=1): both nodes' mounts must be refused, the kernel
#      naming the missing third vote (P-DRBD-ARM-REFUSED); the rig's node fence is installed
#      again and both mount after, so the pair is left formed.
#   0  the same-build control (drbd_third_vote=0): both mount, participant 0 is destroyed, and
#      participant 1 must complete the recovery of its slice (P163-RECOVERY-COMPLETE) within
#      twice the self-death recovery budget; the defect is that it never does.  The pair is
#      left broken: participant 0 is powered on again, nothing else (the next lap's up rebuilds
#      it).
# Prints THIRDVOTE EXPOSED once the shape is reached, then THIRDVOTE PASS or THIRDVOTE FAIL;
# exits 0 on PASS, 1 on FAIL, and dies (exit 1, no verdict line) on a setup failure.
step_third_vote_test() {
    local arm=$1 a1 a2 p0 p1 n out t0 b0 b i mark refused=0
    case "$arm" in 0|1) ;; *) die "third-vote-test <1|0>" ;; esac
    need_dual_primary
    a1=$(lab_addr "$N1"); a2=$(lab_addr "$N2")
    if python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) < ipaddress.ip_address(sys.argv[2]) else 1)' "$a1" "$a2"; then
        p0=$N1; p1=$N2
    else
        p0=$N2; p1=$N1
    fi
    # D-DRBD-THIRD-VOTE-RESTORE-POWER-FENCED-LIVE-TEST2-AND-LEFT-IT-INHIBITED: the step
    # unloaded the module and loaded it again for each mount, with the link up, and once the
    # rig's node fence was back a load held a CPU past DRBD's PingAck: the peer powered the
    # loading node off and left it inhibited (lap 4 of b20261024-013807, test2).  The step now
    # unmounts without unloading, sets the arm's switch at runtime and mounts on the loaded
    # module.  TV_KEEP_LOADED=0 unloads and loads again, as before: the control.
    local keep=1 unmount="$NODE_UNMOUNT_KEEP" prep_keep="MXFS_KEEP_LOADED=1 "
    if [ "${TV_KEEP_LOADED:-1}" = 0 ]; then keep=0; unmount="$NODE_UNMOUNT"; prep_keep=""; fi
    both stop "$unmount; echo STOP_OK" 120
    for n in "${NODES[@]}"; do
        grep -aq '^STOP_OK' "$EVID/stop.$n" || die "third vote test: $n would not release mxfs: $(tail -1 "$EVID/stop.$n")"
    done
    install_self_authority
    [ "$arm" = 1 ] && TIEBREAK_MODARGS=""
    if [ "$keep" = 1 ]; then
        both tvswitch "lsmod | grep -q '^mxfs ' || { echo TVSWITCH_FAIL mxfs not loaded; exit 1; }; echo $arm > /sys/module/mxfs/parameters/drbd_third_vote && echo TVSWITCH_OK" 15
        for n in "${NODES[@]}"; do
            grep -aq '^TVSWITCH_OK' "$EVID/tvswitch.$n" || die "third vote test: $n: $(tail -1 "$EVID/tvswitch.$n")"
        done
    fi
    say "third vote test: module kept loaded across the step: $keep (TV_KEEP_LOADED)"
    say "third vote test (arm $arm): participant 0 $p0, participant 1 $p1; drbd-fence.conf agent=self alone on both"
    mark="mxfs-test: third-vote-test arm=$arm $$"
    local KO_MD5; KO_MD5=$(md5sum "$KO" | awk '{print $1}')
    for n in "$p0" "$p1"; do
        ssh_n "$n" "echo '<5>$mark' > /dev/kmsg; ${prep_keep}MXFS_EXTRA_MODARGS='$TIEBREAK_MODARGS' MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1" 150 > "$EVID/tvmount.$n"
        ssh_n "$n" "dmesg | sed -n '/$mark/,\$p' | grep -a 'P-DRBD-ARM-' | cut -c1-400" 20 > "$EVID/tvarm.$n"
    done
    both thirdvote "cat /sys/module/mxfs/parameters/drbd_third_vote" 15
    for n in "${NODES[@]}"; do
        [ "$(tr -dc '0-9' < "$EVID/thirdvote.$n")" = "$arm" ] || die "third vote test: drbd_third_vote on $n reads '$(cat "$EVID/thirdvote.$n")', not $arm"
    done
    echo "THIRDVOTE EXPOSED: the pair with agent=self alone asked to mount on both nodes (arm $arm)"
    if [ "$arm" = 1 ]; then
        for n in "$p0" "$p1"; do
            if ! grep -aq '^NODE_PREP_OK' "$EVID/tvmount.$n" && grep -aq 'P-DRBD-ARM-REFUSED.*no third vote' "$EVID/tvarm.$n"; then
                refused=$((refused + 1))
                say "  $n refused: $(grep -a -o 'P-DRBD-ARM-REFUSED.*' "$EVID/tvarm.$n" | head -1 | cut -c1-240)"
            else
                say "  $n NOT refused for the third vote: $(grep -a 'NODE_PREP_' "$EVID/tvmount.$n" | tail -1 | cut -c1-160) | $(head -1 "$EVID/tvarm.$n" | cut -c1-200)"
            fi
        done
        both stop "$unmount; echo STOP_OK" 120
        install_fencing
        local remounted=0
        for n in "$p0" "$p1"; do
            ssh_n "$n" "${prep_keep}MXFS_DEV=$DRBD_DEV MXFS_KO_MD5=$KO_MD5 MXFS_KO=$NODE_KO MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1" 150 > "$EVID/tvremount.$n"
            if grep -aq '^NODE_PREP_OK' "$EVID/tvremount.$n"; then
                remounted=$((remounted + 1))
            else
                say "  $n did not mount again under the rig's node fence: $(tail -1 "$EVID/tvremount.$n" | cut -c1-200)$([ -e "$FENCE_STATE/$n.inhibit" ] && echo "; fenced and inhibited: $(head -1 "$FENCE_STATE/$n.inhibit")")"
            fi
        done
        if [ "$remounted" != 2 ]; then
            echo "THIRDVOTE FAIL: $remounted of 2 nodes mounted again under the rig's node fence (refused for the third vote: $refused of 2)"
            return 1
        fi
        if [ "$refused" = 2 ]; then
            echo "THIRDVOTE PASS: both nodes refused the pair with no third vote and no node fence"
            return 0
        fi
        echo "THIRDVOTE FAIL: $refused of 2 nodes refused the pair with no third vote and no node fence"
        return 1
    fi
    for n in "$p0" "$p1"; do
        grep -aq '^NODE_PREP_OK' "$EVID/tvmount.$n" || die "third vote test (arm 0): $n did not mount: $(tail -1 "$EVID/tvmount.$n" | cut -c1-200) | $(head -1 "$EVID/tvarm.$n" | cut -c1-200)"
    done
    out=$(ssh_n "$p1" "mkdir -p $MNT/tvote && head -c 65536 /dev/urandom > $MNT/tvote/p1 && sync -f $MNT && echo WROTE" 60)
    grep -q WROTE <<<"$out" || die "third vote test (arm 0): $p1 could not write before the death: $out"
    b0=$(ssh_n "$p1" "cat /proc/sys/kernel/random/boot_id" 10)
    [ ${#b0} = 36 ] || die "third vote test (arm 0): no boot id from $p1: $b0"
    ssh_n "$p1" "dmesg -C; echo '<5>mxfs-test: third-vote-test kill $p0' > /dev/kmsg" 10 >/dev/null
    t0=$(date +%s)
    timeout 60 virsh -c qemu:///system destroy "$p0" >/dev/null 2>&1 || die "third vote test: virsh destroy $p0 failed"
    say "  $p0 (participant 0) destroyed"
    out=""
    for i in $(seq 1 $((SELF_RECOVER_BUDGET * 2))); do
        out=$(ssh_n "$p1" "cat /proc/sys/kernel/random/boot_id; dmesg | grep -c 'P163-RECOVERY-COMPLETE'" 10)
        b=$(head -1 <<<"$out")
        [ "$(sed -n 2p <<<"$out")" -ge 1 ] 2>/dev/null && break
        [ ${#b} = 36 ] && [ "$b" != "$b0" ] && break
        sleep 1
    done
    echo "$out" > "$EVID/tv_p1_after"
    ssh_n "$p1" "awk '\$1 + 0 >= $t0' /var/lib/mxfs/drbd-fence.$RES 2>/dev/null | cut -c1-240" 15 > "$EVID/tv_p1_record"
    "$REPO/scripts/lab_power.sh" up "$p0" > "$EVID/tv_power" 2>&1 || say "  $p0 did not boot again: $(tail -1 "$EVID/tv_power")"
    if [ "$(sed -n 2p <<<"$out")" -ge 1 ] 2>/dev/null; then
        echo "THIRDVOTE PASS: participant 1 ($p1) recovered participant 0's slice $(( $(date +%s) - t0 ))s after its death"
        return 0
    fi
    echo "THIRDVOTE FAIL: participant 1 ($p1) did not carry on after participant 0's death: no recovery within $((SELF_RECOVER_BUDGET * 2))s (boot $b0 -> ${b:-no answer}; record: $(head -2 "$EVID/tv_p1_record" | sed 's/.*result=/result=/' | tr '\n' ' ' | cut -c1-200))"
    return 1
}

step_down() {
    local n id
    stop_nodes
    for n in "${NODES[@]}"; do
        id=$("$POOL" lookup --nodes "$n" | sed -n 's/.* id=\([^ ]*\).*/\1/p')
        [ -n "$id" ] && "$POOL" free "$id"
    done
    say "down: DRBD stopped and both LUNs returned"
}

case "$CMD" in
    up)     evid; take_locks; step_up; fio_json ;;
    mxfs)   evid; take_locks; hold_luns adopt; step_mxfs ;;
    suite)  evid; hold_luns adopt; step_suite "$@" ;;
    fio)    evid; take_locks; hold_luns adopt; step_fio; fio_json ;;
    status) evid; step_status ;;
    fence-setup) evid; fence_setup ;;
    hook-setup)  evid; hook_setup ;;
    reconfig)    evid; take_locks; hold_luns adopt; step_reconfig ;;
    fence-test)  evid; take_locks; hold_luns adopt; step_fence_test ;;
    split-test)  evid; take_locks; hold_luns adopt; step_split_test ;;
    death-test)  evid; take_locks; hold_luns adopt; step_death_test ;;
    self-death-test) evid; take_locks; hold_luns adopt; step_self_death_test ;;
    offline-test) evid; take_locks; hold_luns adopt; step_offline_test "$@" ;;
    multi-death-test) evid; take_locks; step_multi_death_test ;;
    resolve-test) evid; take_locks; hold_luns adopt; step_resolve_test ;;
    misconfig-test) evid; take_locks; hold_luns adopt; step_misconfig_test ;;
    fourkn-test) evid; exec > >(tee -a "$EVID/fourkn-test.log") 2>&1; take_locks; step_fourkn_test ;;
    thin-resync-test) evid; exec > >(tee -a "$EVID/thin-resync-test.log") 2>&1; take_locks; step_thin_resync_test ;;
    promotion-race-test) evid; take_locks; hold_luns adopt; step_promotion_race_test ;;
    loser-restart-test) evid; take_locks; hold_luns adopt; step_loser_restart_test ;;
    remount-test) evid; take_locks; hold_luns adopt; step_remount_test ;;
    outage-test) evid; take_locks; hold_luns adopt; step_outage_test ;;
    self-outage-test) evid; take_locks; hold_luns adopt; step_self_outage_test ;;
    self-restart-test) evid; take_locks; hold_luns adopt; step_self_restart_test ;;
    takeover-test) evid; take_locks; hold_luns adopt; step_takeover_test "$@" ;;
    quorum-test) evid; take_locks; hold_luns adopt; step_quorum_test "$@" ;;
    third-vote-test) evid; take_locks; hold_luns adopt; step_third_vote_test "$@" ;;
    promoter-test) evid; take_locks; hold_luns adopt; step_promoter_test "$@" ;;
    rejoin)      # [node]: the node to bring back (default $N2); the other is its survivor
        evid; take_locks; hold_luns adopt
        rj=${1:-$N2}; [ "$rj" = "$N1" ] && rs=$N2 || rs=$N1
        rejoin_node "$rj" "$rs"; say "rejoin: $rj is back, DRBD Primary/Primary, MXFS mounted" ;;
    down)   evid; take_locks; step_down ;;
    all)
        # Steps 5 and 6 run in subshells so that a refusal there still leaves
        # step 7's raw DRBD numbers to be measured; the run then exits 1.
        evid
        take_locks; step_up; fio_json
        ( step_mxfs ); rc5=$?
        release_locks
        rc6=1; [ "$rc5" = 0 ] && { ( step_suite ); rc6=$?; }
        take_locks; step_fio; fio_json
        say "all: step 5 rc=$rc5, step 6 rc=$rc6$([ "$rc5" = 0 ] || echo ' (not run: no filesystem)'), step 7 done; evidence $EVID"
        [ "$rc5" = 0 ] && [ "$rc6" = 0 ] || exit 1 ;;
    *) sed -n '/^# Usage:/,/^# Env:/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
