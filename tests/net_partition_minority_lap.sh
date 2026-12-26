#!/bin/bash
# tests/net_partition_minority_lap.sh <configuration> pool [hold_s] [after_s]
#
# Run from a lap queue with '#@pool 4' (or more): its VMs come from tools/vm_pool.sh, handed over in
# MXFS_POOL_NODES, and the first of them is X.  A group typed by hand could name VMs another run
# holds, so the second argument is the word 'pool' and nothing else.
#
# What ends a lock-network partition at three or more nodes on the TCP lock manager?
# The open item (c) of D-SILENT-PEER-DEATH-TAKES-35S-TO-DETECT-SO-SURVIVORS-STALL-OVER-30S and of
# docs/tcp-partition-grace-audit.md ("At three or more nodes a TCP death fences nothing").
#
# READ FROM THE CODE, the prediction this lap tests: one node X loses every packet to and from the
# others (lock network only: the LUN, and clyde's ssh and NFS, stay reachable), so every disk
# heartbeat keeps landing.
#   - Each other node declares X dead when its TCP grace ends, with nlive >= 2 (lease-ACTIVE minus
#     X, self included: dlm/v5_mount.c v5_live_members_excluding), so v5_tcp_declare_dead takes the
#     deferred branch: X retired, P-TCPDEATH-DEFERRED, no fence; X's grants and mastership stay
#     frozen until X's slice is replayed.  X does the same for each of them.
#   - Nothing else fires while X's heartbeat lands: the disklock monitor sees it beat, and the UDP
#     lease's own expiry (600 s without a beacon, dlm/lease.h) reaches the prover with no
#     incarnation, which refuses (P238-FENCE-NOINC, v5_pr_fence_prove_locked).
#   - When the links come back, each side refuses the other's connects (P164-DEAD-REJECT,
#     v5_peer_connect_cb_tcp) and drops its messages, so the identities never reconcile.
# So a survivor operation that needs a lock X holds waits until X's heartbeat stops.
#
# Per lap:
#   1. fresh prep (run.sh prep_cluster); each node's srcversion and the LUN's registered PR keys
#      (sg_persist on the second node) are recorded;
#   2. a kernel-log follower on every node (dmesg --follow into a node-local file, from a mark);
#   3. X (the pool's first node) makes npm/xhold/x.dat (1 MiB, synced), so the locks on xhold and
#      x.dat sit with X; the second node makes npm/shold/s.dat the same way for X's own probe;
#   4. tests/mpath/pathload.py run on every node (ops stamped start and end on the node's clock,
#      acknowledged files in a manifest off the filesystem); each node's clock offset measured;
#   5. THE CUT on X: DROP every packet from and to each other node's address, and X's outbound
#      multicast (the link-local control block stays open), as integrity/wl/integ.sh's
#      integ-partition row cuts; a cut mark in every node's kernel log;
#   6. 5 s later each other node starts tests/net_partition_probe.py on xhold (stat x.dat, read it,
#      create a file in xhold) and X starts one on shold, detached, each writing START and END
#      lines into the evidence directory;
#   7. at cut + HOLD_S (default 150): the windows, X still mounted?, the PR keys;
#   8. the heal (X's rules removed); at heal + AFTER_S (default 60) the same again, and X's whole
#      followed log is pulled before anything touches X;
#   9. THE END: X is destroyed (virsh destroy), so its heartbeat stops; the others' probes are
#      watched for up to RECOVER_S (default 120) and the windows read again;
#  10. the loads are stopped and every manifest verified on another node with its caches dropped
#      (X's on the second node, after X's slice replay), then X is started again.
#
# Grading (written before any lap runs; the per-lap fields are in the NPM line):
#   PERSISTS  no survivor probe ended by heal + AFTER_S, no fence line naming X in any survivor's
#             window, the PR key count unchanged through then, X still mounted at heal + AFTER_S:
#             the prediction above.  The survivors' probes ending after X's destroy shows what they
#             were waiting on.
#   ENDED     a survivor probe ended (ok or an error) before heal + AFTER_S: the fields say when,
#             with what result, and what the logs show (a fence, X withdrawing, a survivor
#             shutting down).
#   MIXED     neither of those shapes (e.g. probes still waiting but X fenced): the fields are the
#             evidence.
#   CORRUPTION a manifest verify found an acknowledged file missing or with the wrong content
#             (exit 5).  Each manifest is read on a survivor that kept its mount (no LOSS line in
#             its end window); one no such survivor could read is UNVERIFIED (the unverified=
#             field), never CORRUPTION.
#   UNREADABLE no content was wrong or missing, but a verify's reads failed (read_error=, e.g. EIO
#             from a reader that shut down after its end window was taken): an outage, not lost
#             data (exit 6).  unreadable=[<writer>_on_<reader>:<n>@reader_lost=<LOSS lines in the
#             reader's final window>] attributes it; a reader with reader_lost=0 failing reads is
#             itself a defect.
#   INVALID   the cut, the holds, a load, a probe start or X's identity did not take (exit 4).
#   Any survivor shutdown, withdrawal or self-fence is printed as survivor_lost=<n> and is a
#   defect whatever the verdict.
#
# Bound for a lap queue line (derived): prep 300 s (run.sh prep_cluster's budget at 4 nodes, as
# tests/tcp_suspect_collision_lap.sh) + versions, keys and clocks 60 s + followers 25 s + the holds
# 40 s + the loads and their warm-up 35 s + the cut 20 s + HOLD_S 150 s + a snapshot 70 s (windows
# read in parallel, keys, findmnt) + the heal 20 s + AFTER_S 60 s + a snapshot 70 s + destroy 20 s
# + RECOVER_S 120 s + the windows 30 s + stopping the loads 20 s + the verifies in parallel 120 s +
# the followers' stop 15 s + scripts/lab_power.sh up 250 s (its BOOT_S 240) = 1425 s; 1450 s.
#
# THE STORAGE ARM.  STORAGE_DELAY_MS=<ms> (default 0: none) delays every packet each survivor sends
# to its iSCSI portal (a prio qdisc on the portal's NIC whose third band is a netem delay, selected
# by a u32 filter on the portal address and destination port 3260: on the direct attachment the
# portal is 192.168.120.1, this host, which also serves the nodes' ssh and NFS, and those must not
# be delayed), from just before the cut until the lap's cleanup, so
# every storage command a survivor issues waits that much longer and nothing else does.  It
# is the declared, repeatable stand-in for a contended pool drive: the replayer's recovery reads
# serially (the fence-time manifest scan, the dead slot's purge), so its walls grow with command
# latency, and lapq_spt2 lap 1 and lapq_spd1 lap 3 stalled the survivors 60.8 s and 33.5 s that way
# while the host's drive was busy with other lanes.  Delaying only this lane's guests keeps every
# other lane on the shared drive unaffected, which a host-side fio load on the same drive would
# not.  On the direct attachment the portal is reached through the same NIC as the lock network
# (eth0; lapq_rrc1w1 lap 3), which is why the delay is filtered to the portal's address and not put
# on the whole interface.  The interface, the lock network's interface, the netem qdisc and the
# filter read back from each survivor are in storage_arm_<node>.txt and the STORAGE line; a missing
# qdisc or filter makes the lap INVALID.  The per-packet delay also slows every small synchronous command of the
# survivors' own workload, so it stretched their contended lock handoffs after recovery to 13 s where the natural lap
# it was calibrated to had 4.4 s (lapq_cal1w1).  STORAGE_SHAPE=<delay_ms>:<rate_mbit> is the shaped arm instead:
# tools/storage_shape.sh puts a rate and a delay on the target's replies to every pool node, on this host's tap
# devices, iSCSI only, and removes and verifies them at the cleanup (STORAGE_SHAPE_REMOVE line).
#
# Exit: 0 PERSISTS or ENDED; 1 MIXED; 2 ABORT (tests/lib/rig.sh, a measurement that did not
# cross); 3 prep failed; 4 INVALID; 5 CORRUPTION; 6 UNREADABLE.
# host_load_lock: self
# The host-wide load lock (tests/lib/host_load_lock.sh): EXCLUSIVE for the whole lap when CONTENTION is set (its host
# fio on the drive under every pool LUN, started after the lap's prep), SHARED otherwise, so the contention never runs
# beside another lane's lap.  HOSTLOAD_LOCK=0: the control.
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    hll_mode=shared; [ -n "${CONTENTION:-}" ] && hll_mode=exclusive
    exec "$(dirname "$0")/lib/host_load_lock.sh" with "$hll_mode" "$(basename "$0") $*" "$0" "$@"
fi
set -u
CONFIG=${1:-}
GROUP=${2:-}
HOLD_S=${3:-150}
AFTER_S=${4:-60}
RECOVER_S=${RECOVER_S:-120}
STORAGE_DELAY_MS=${STORAGE_DELAY_MS:-0}
case $STORAGE_DELAY_MS in ''|*[!0-9]*) echo "NPM_FAIL STORAGE_DELAY_MS is not whole milliseconds: $STORAGE_DELAY_MS"; exit 2 ;; esac
STORAGE_SHAPE=${STORAGE_SHAPE:-}
CONTENTION=${CONTENTION:-}
case $CONTENTION in ''|[0-9]*:[0-9]*:[0-9]*:*) ;; *) echo "NPM_FAIL CONTENTION must be <jobs>:<iodepth>:<bs_kib>:<rw>[:<rate_mib>]: $CONTENTION"; exit 2 ;; esac
case $STORAGE_SHAPE in ''|[0-9]*:[0-9]*) ;; *) echo "NPM_FAIL STORAGE_SHAPE must be <delay_ms>:<rate_mbit>: $STORAGE_SHAPE"; exit 2 ;; esac
[ -n "$CONFIG" ] && [ "$GROUP" = pool ] || { echo "NPM_FAIL usage: $0 <configuration> pool [hold_s] [after_s], from a lap queue with '#@pool 4' (lab VMs come from tools/vm_pool.sh, never a typed group)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "NPM_FAIL MXFS_POOL_NODES is empty: run this from a lap queue with '#@pool 4'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
nodes=${MXFS_POOL_NODES//,/ }
set -- $nodes
[ $# -ge 4 ] || { echo "NPM_FAIL the pool handed $# nodes [$MXFS_POOL_NODES]; the lap needs 4 or more"; exit 2; }
X=$1; shift
SURV="$*"
S1=$1
XIP=$(tools/mxfs_lab.sh addr "$X")
MNT=${MXFS_MNT:-/mnt/shared}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
LABEL="npm-$stamp"
OUT="/mxfs/evidence/net_partition_minority/${stamp}_${CONFIG//\//-}_${GROUP}"
mkdir -p "$OUT" || { echo "NPM_FAIL cannot make $OUT"; exit 2; }
. tests/lib/rig.sh
fails=0
KFILE=/root/npm_kmsg.txt
STOP=/run/npm_pathload.stop
# a node losing its filesystem: a forced shutdown, a self-fence, a withdrawal, its authority closed
LOSS='Shutting down filesystem\|P131-SELF-FENCE\|P-PR-SELFFENCE\|P-WITHDRAW-RELALL\|P290-AUTH-CLOSED'
# The lock transport.  On disk/caw the locks and heartbeats go through the LUN, so the cut (the lock network only)
# does not cut X off from the cluster: no survivor prints a TCP disconnect, and X dies only at THE END, when the
# destroy stops its disk heartbeat and each survivor declares its slot unresponsive and recovers it.  lapq_bwc2's six
# 4/disk/caw/direct laps were graded INVALID for want of the TCP line, and their end windows were read 1 s after the
# destroy, ~20 s before that declaration (D-TESTS-NET-PARTITION-MINORITY-LAP-SH-GRADES-EVERY-CAW).  So on disk/caw the
# recovery watch also waits for the declaration and the recovery, and X is named from them.
case "/$CONFIG/" in */caw/*) CAW=1 ;; *) CAW=0 ;; esac
say() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/summary.txt"; }
say "NPM_LAP_START config=$CONFIG group=$GROUP cut=$X($XIP) others=[$SURV] hold_s=$HOLD_S after_s=$AFTER_S recover_s=$RECOVER_S storage_delay_ms=$STORAGE_DELAY_MS evidence=$OUT"
# the host's sda queue settings every pool LUN and guest image share (tools/rig_sda_io.sh): another
# lane can change them between laps, and a control/fix pair is comparable only under one setting
say "$(timeout 20 tools/rig_sda_io.sh status 2>&1 | tr '\n' ' ')"

result() {  # <verdict> <exit> [fields]
    say "NPM config=$CONFIG group=$GROUP verdict=$1 ${3:-} evidence=$OUT"
    echo "RESULT: $1 label=$LABEL ${3:-} evidence=$OUT"
    exit "$2"
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1
prep_rc=$?
[ "$prep_rc" = 0 ] || result PREP-FAILED 3 "prep_rc=$prep_rc"

# the build every node runs, and the device the PR keys are read from
for n in $X $SURV; do
    measure "$n" 20 "$OUT/version_$n.txt" '^srcversion=[0-9A-F]+$' "the module build on $n" \
        "echo srcversion=\$(cat /sys/module/mxfs/srcversion)"
    say "BUILD $n $(cat "$OUT/version_$n.txt")"
done
measure "$S1" 20 "$OUT/dev_$S1.txt" '^dev=/dev/' "the mounted device on $S1" "echo dev=\$(findmnt -n -o SOURCE $MNT)"
DEV=$(sed -n 's/^dev=//p' "$OUT/dev_$S1.txt")
# keys_into <var> <tag>: the LUN's registered PR key count, read on S1 into $OUT/keys_<tag>.txt,
# assigned in the parent shell (an ABORT inside $(...) would only end the subshell).  Another
# initiator's PREEMPT AND ABORT leaves every I_T nexus a Unit Attention ('Commands cleared by
# another initiator') for its next command, and when that command is this read it fails rc=6 and
# says nothing about the keys (lapq_pfzd1 lap 5 ABORTed on one at heal + 60 s,
# D-NPM-LAP-PR-KEY-READ-ABORTS-ON-THE-UNIT-ATTENTION-A-FENCE-LEAVES).  So up to three reads 1 s
# apart, each failed one named by a KEYS_RETRY line in the capture; the count is taken from the
# read that succeeded (the failed ones print no key line).
keys_into() {
    measure "$S1" 20 "$OUT/keys_$2.txt" 'registered reservation key|NO registered reservation keys' \
        "the registered PR keys of $DEV on $S1 ($2)" \
        "for i in 1 2 3; do sg_persist --in -k -d $DEV && exit 0; echo KEYS_RETRY attempt=\$i rc=\$?; sleep 1; done; exit 1"
    local kn
    if grep -q 'NO registered reservation keys' "$OUT/keys_$2.txt"; then kn=0
    else kn=$(sed -n 's/.* \([0-9][0-9]*\) registered reservation key.*/\1/p' "$OUT/keys_$2.txt" | head -1); fi
    printf -v "$1" '%s' "$kn"
}
keys_into k_before before
say "KEYS before=$k_before dev=$DEV"
nall=$(( $(echo $SURV | wc -w) + 1 ))
[ "$k_before" = "$nall" ] || result INVALID 4 "why=keys_before=${k_before}_not_$nall"

# the cut's rules, made now so every exit below can undo them
rules=""
for n in $SURV; do a=$(tools/mxfs_lab.sh addr "$n"); rules="$rules iptables -I INPUT -s $a -j DROP; iptables -I OUTPUT -d $a -j DROP;"; done
rules="$rules iptables -I OUTPUT -d 224.0.0.0/4 -j DROP; iptables -I OUTPUT -d 224.0.0.0/24 -j ACCEPT;"
unrules=${rules//-I /-D }
CUTMARK="NPM-CUT-$stamp"
cut_done=0; healed=0; x_destroyed=0
declare -A sdev     # the storage arm's interface per survivor, removed by the cleanup
shaped=0            # tools/storage_shape.sh applied (STORAGE_SHAPE), removed by the cleanup
# every exit from here: the loads and followers stopped; after the cut also the heal, X destroyed
# (the others' disk heartbeats then recover it) and X started again for the next prep
cleanup() {
    trap - EXIT
    local n
    if [ "$cut_done" = 1 ] && [ "$healed" = 0 ]; then
        rs 20 "$X" "$unrules echo HEAL_OK" > "$OUT/heal_cleanup.out"
        healed=1
    fi
    for n in $X $SURV; do
        [ "$n" = "$X" ] && [ "$x_destroyed" = 1 ] && continue
        rs 15 "$n" "touch $STOP; kill \$(cat $KFILE.pid 2>/dev/null) 2>/dev/null; rm -f $KFILE.pid" > /dev/null &
    done
    wait
    for n in "${!sdev[@]}"; do
        rs 15 "$n" "tc qdisc del dev ${sdev[$n]} root && echo STORAGE_ARM_REMOVED dev=${sdev[$n]}" >> "$OUT/storage_arm_$n.txt" 2>&1 &
    done
    wait
    if [ -n "${CPID:-}" ]; then
        kill -TERM -- "-$CPID" 2>/dev/null   # the group only: a lone-pid fallback could reach a reused pid
        sleep 2
        rm -f "$CFILE"
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) STOP label=$LABEL pid=$CPID file_removed=$([ -e "$CFILE" ] && echo NO || echo yes) watchdog=$([ -s "$OUT/contention_watchdog.txt" ] && echo FIRED || echo no)" >> "$CLOG"
        say "CONTENTION stopped pid=$CPID, file removed: $([ -e "$CFILE" ] && echo NO || echo yes), watchdog $([ -s "$OUT/contention_watchdog.txt" ] && echo FIRED || echo quiet); fio: $(grep -aoE '(READ|WRITE): bw=[^,]*' "$OUT/contention_fio.txt" 2>/dev/null | tr '\n' ' ')"
    fi
    if [ "$shaped" = 1 ]; then
        timeout 120 tools/storage_shape.sh remove >> "$OUT/storage_shape.txt" 2>&1
        say "STORAGE_SHAPE_REMOVE rc=$? $(grep -c 'REMOVE node=' "$OUT/storage_shape.txt") removed, $(grep -c 'REMOVE-FAILED' "$OUT/storage_shape.txt") failed (tools/storage_shape.sh, verified by tc qdisc show)"
    fi
    if [ -n "${HOSTLOAD_PID:-}" ]; then
        kill "$HOSTLOAD_PID" 2>/dev/null
        # the first 40 s after the cut: X's withdrawal and the survivors' fence and replay
        say "HOSTLOAD $(awk -v t0="$tcut" '{t=$1*1000; if (t >= t0 && t <= t0 + 40000) {n++; if ($2 > l) l = $2; split($5, a, "="); if (a[2] > f) f = a[2]; split($4, b, "="); if (b[2] > s) s = b[2]}} END {printf "samples_first40s=%d load1_max=%s io_some_avg10_max=%s io_full_avg10_max=%s", n, l, s, f}' "$OUT/host_load.txt" 2>/dev/null) file=$OUT/host_load.txt"
    fi
    [ "$cut_done" = 1 ] || { say "CLEANUP loads and followers stopped (no cut was made)"; return; }
    if [ "$x_destroyed" = 0 ]; then
        timeout 20 virsh -c qemu:///system destroy "$X" > "$OUT/destroy_cleanup.out" 2>&1
        x_destroyed=1
    fi
    timeout 250 scripts/lab_power.sh up "$X" < /dev/null > "$OUT/power_up.out" 2>&1
    say "CLEANUP power_up_rc=$? heal_ok_lines=$(cat "$OUT"/heal*.out 2>/dev/null | grep -c HEAL_OK)"
}
trap cleanup EXIT

# a follower on every node, from a mark, so no ring wrap loses a line
MARK="NPM-MARK-$stamp"
for n in $X $SURV; do kmsg_follow_start "$n" "$MARK" "$KFILE"; done
say "FOLLOWERS started on $X $SURV"

# the holds: X's directory and file for the others' probes, S1's for X's
measure "$X" 40 "$OUT/hold_$X.txt" '^HOLD_OK$' "the hold on $X" \
    "mkdir -p $MNT/npm/xhold && head -c 1048576 /dev/urandom > $MNT/npm/xhold/x.dat && sync -f $MNT/npm/xhold/x.dat && echo HOLD_OK"
measure "$S1" 40 "$OUT/hold_$S1.txt" '^HOLD_OK$' "the hold on $S1" \
    "mkdir -p $MNT/npm/shold && head -c 1048576 /dev/urandom > $MNT/npm/shold/s.dat && sync -f $MNT/npm/shold/s.dat && echo HOLD_OK"
say "HOLDS made: $MNT/npm/xhold on $X, $MNT/npm/shold on $S1"

# the loads, and each node's clock against this host's
for n in $X $SURV; do
    mkdir -p "$OUT/load_$n"
    rs 20 "$n" "rm -f $STOP; PATHLOAD_VERIFY=1 nohup setsid python3 /src/mxfs/tests/mpath/pathload.py run $n $MNT $OUT/load_$n $STOP > $OUT/load_$n/run.out 2>&1 < /dev/null &" > /dev/null
done
for n in $X $SURV; do clock_measure "$n" > /dev/null || result INVALID 4 "why=clock_$n"; done
sleep 15
for n in $X $SURV; do
    c=$(grep -ac ' ok$' "$OUT/load_$n/ops.log" 2>/dev/null)
    [ "${c:-0}" -gt 0 ] || result INVALID 4 "why=load_not_running_on_$n"
done
say "LOADS running on $X $SURV"

# THE STORAGE ARM (see the header): each survivor's iSCSI NIC delayed from here to the cleanup
if [ "$STORAGE_DELAY_MS" -gt 0 ]; then
    for n in $SURV; do
        measure "$n" 20 "$OUT/storage_arm_$n.txt" '^STORAGE_ARM dev=' "the storage delay on $n" \
            "p=\$(iscsiadm -m session 2>/dev/null | awk '{print \$3}' | cut -d: -f1 | head -1); [ -n \"\$p\" ] || { echo NO_SESSION; exit 1; }; sd=\$(ip -o route get \$p | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'); ld=\$(ip -o route get $XIP | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'); tc qdisc del dev \$sd root 2>/dev/null; tc qdisc add dev \$sd root handle 1: prio bands 4 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 && tc qdisc add dev \$sd parent 1:4 handle 40: netem delay ${STORAGE_DELAY_MS}ms && tc filter add dev \$sd protocol ip parent 1:0 prio 4 u32 match ip dst \$p/32 match ip dport 3260 0xffff flowid 1:4 || exit 1; echo STORAGE_ARM dev=\$sd portal=\$p lock_dev=\$ld delay_ms=$STORAGE_DELAY_MS qdisc=\"\$(tc qdisc show dev \$sd | grep netem | head -1)\" filter=\"\$(tc filter show dev \$sd parent 1:0 | grep -c 'flowid 1:4')\""
        sdev[$n]=$(sed -n 's/^STORAGE_ARM dev=\([^ ]*\).*/\1/p' "$OUT/storage_arm_$n.txt")
        [ -n "${sdev[$n]}" ] || result INVALID 4 "why=storage_arm_not_applied_on_$n"
        grep -q "netem.*delay ${STORAGE_DELAY_MS}" "$OUT/storage_arm_$n.txt" || result INVALID 4 "why=storage_qdisc_readback_on_$n"
        # the remote shell consumes the quotes, so the line reads 'filter=<count>'
        grep -q ' filter=[1-9]' "$OUT/storage_arm_$n.txt" || result INVALID 4 "why=storage_filter_readback_on_$n"
    done
    say "STORAGE delay_ms=$STORAGE_DELAY_MS on $(for n in $SURV; do printf '%s:%s ' "$n" "${sdev[$n]}"; done)"
fi
# THE SHAPED ARM (STORAGE_SHAPE=<delay_ms>:<rate_mbit>): the target's replies to every pool node are shaped on this
# host's taps by tools/storage_shape.sh (bandwidth plus delay, iSCSI only), from here to the cleanup
if [ -n "$STORAGE_SHAPE" ]; then
    shaped=1
    timeout 180 tools/storage_shape.sh apply "${STORAGE_SHAPE%%:*}" "${STORAGE_SHAPE##*:}" > "$OUT/storage_shape.txt" 2>&1 \
        || result INVALID 4 "why=storage_shape_apply_failed($(grep -a FAIL "$OUT/storage_shape.txt" | head -1 | tr ' ' '_'))"
    say "STORAGE_SHAPE $STORAGE_SHAPE applied: $(grep -c 'APPLY node=' "$OUT/storage_shape.txt") taps ($(grep -o 'node=[^ ]* tap=[^ ]*' "$OUT/storage_shape.txt" | tr '\n' ' '))"
fi
# THE CONTENTION ARM (CONTENTION=<jobs>:<iodepth>:<bs_kib>:<rw>): real competing I/O on the drive under the pool LUNs,
# the natural mechanism the network-level arms could not reproduce (lapq_cal2w1).  A host fio on a scratch file in
# /mxfs/contention (the filesystem every pool LUN image lives on), O_DIRECT, started 10 s before the cut so it is at
# steady state, bounded by --runtime, killed and deleted at the cleanup.  It loads the shared drive, so it runs only in
# an sda window the director has given this lane.
if [ -n "$CONTENTION" ]; then
    IFS=: read -r cj cq cb crw crate <<<"$CONTENTION"
    # an optional fifth field caps the load's bandwidth (MiB/s): one uncapped 1 MiB writer at depth 32 ran at 476 MiB/s
    # and pushed io_full to 74 % against the natural lap's 54 % (lapq_cal3w1 lap 2)
    cratearg=""
    [ -n "${crate:-}" ] && cratearg="--rate=${crate}m"
    # host safety (the director's conditions of 2026-11-09): the guard up and not halted; the fixed-size scratch
    # file leaves the preflight's free-space floor; every start and stop logged; a blocked-task watchdog
    systemctl is-active --quiet mxfs-clyde-guard.service || result INVALID 4 "why=clyde_guard_not_active"
    [ ! -e "$REPO/.rig_halt" ] || result INVALID 4 "why=rig_halt_present"
    # the scratch reaches (jobs-1)*4+16 GiB, not 16 (tests/lib/contention_scratch.sh: 140 GiB for 32 jobs); scratch a
    # killed run left is reaped first, only once its writer is proven gone
    . "$REPO/tests/lib/contention_scratch.sh"
    CLOG=/mxfs/evidence/contention.log
    contention_reap "npm_$LABEL" "$CLOG"
    cext=$(contention_extent_g "$cj")
    free_g=$(df -BG --output=avail /mxfs | tail -1 | tr -dc '0-9')
    [ "${free_g:-0}" -ge $(( cext + ${MXFS_PREFLIGHT_MIN_FREE_GB:-10} + 20 )) ] || result INVALID 4 "why=mxfs_free_${free_g}G_too_low_for_${cext}G_scratch"
    mkdir -p /mxfs/contention || result INVALID 4 "why=no_contention_dir"
    CFILE=/mxfs/contention/npm_$stamp.dat
    # under tests/lib/contention_guard.sh, the leader of the load's session: if this lap dies by any signal, SIGKILL
    # included, the guard stops fio and removes the scratch (NPM_LOAD_GUARD=0: fio started bare, as before)
    guard=()
    [ "${NPM_LOAD_GUARD:-1}" != 0 ] && guard=("$REPO/tests/lib/contention_guard.sh" "$$" "$CFILE" "$CLOG" "$LABEL")
    nohup setsid "${guard[@]}" fio --name=npmcontend --filename="$CFILE" --size=16G --numjobs="$cj" --offset_increment=4G \
        --rw="$crw" --bs="${cb}k" --iodepth="$cq" --ioengine=libaio --direct=1 --time_based $cratearg \
        --runtime=$(( HOLD_S + AFTER_S + RECOVER_S + 120 )) --group_reporting \
        --output="$OUT/contention_fio.txt" < /dev/null > /dev/null 2>&1 &
    CPID=$!
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) START label=$LABEL contention=$CONTENTION pid=$CPID file=$CFILE size=${cext}G free_before=${free_g}G guard=${NPM_LOAD_GUARD:-1}" >> "$CLOG"
    # the watchdog: more than 80 tasks blocked on I/O (procs_blocked) for 5 s in a row ends the load at once
    ( n=0; while kill -0 "$CPID" 2>/dev/null; do
          b=$(awk '/^procs_blocked/ {print $2}' /proc/stat)
          if [ "${b:-0}" -gt 80 ]; then n=$((n + 1)); else n=0; fi
          if [ "$n" -ge 5 ]; then
              kill -TERM -- "-$CPID" 2>/dev/null
              echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) WATCHDOG-STOP label=$LABEL procs_blocked=$b for 5 s" >> "$CLOG"
              echo "CONTENTION_WATCHDOG_STOP procs_blocked=$b" > "$OUT/contention_watchdog.txt"
              break
          fi
          sleep 1
      done ) > /dev/null 2>&1 &
    disown $!
    sleep 10
    kill -0 "$CPID" 2>/dev/null || result INVALID 4 "why=contention_fio_not_running"
    say "CONTENTION $CONTENTION started pid=$CPID file=$CFILE ($(awk '$3 == "sda" {print "sda_ios_in_progress=" $12}' /proc/diskstats))"
fi

# THE CUT, on X only
cut_done=1      # set before the command: a cut whose answer was lost is still healed
measure "$X" 20 "$OUT/cut.txt" '^CUT_OK$' "the cut on $X" "$rules echo $CUTMARK > /dev/kmsg; echo CUT_OK"
tcut=$(date +%s%3N)
# this host's load and the I/O pressure under the LUNs once a second from the cut: a survivor
# stall that grows with them is the storage's, not the protocol's (lapq_spd1 lap 3: the
# replayer's manifest snapshot and pre-replay verify ran 5-10x slower than in lapq_spf1 and the
# survivors stalled 33.5 s, with nothing recording why).  Reads /proc files only.
( end=$(( $(date +%s) + HOLD_S + AFTER_S + RECOVER_S + 120 ))
  while [ "$(date +%s)" -lt "$end" ]; do
      echo "$(date +%s.%3N) $(cut -d' ' -f1 /proc/loadavg) x some=$(awk '/^some/ {sub("avg10=", "", $2); print $2}' /proc/pressure/io 2>/dev/null) full=$(awk '/^full/ {sub("avg10=", "", $2); print $2}' /proc/pressure/io 2>/dev/null) sda=$(awk '$3 == "sda" {print $4 "/" $8 "/" $13}' /proc/diskstats)"
      sleep 1
  done ) > "$OUT/host_load.txt" 2>&1 &
HOSTLOAD_PID=$!
# out of the job table, so the bare 'wait's below do not wait out its whole life: until this
# was there, the wait after the cut marks held the lap ~450 s, the probes started that late,
# and the wait they measure never began until just before the heal (lapq_spt2, lapq_pfzd3)
disown "$HOSTLOAD_PID"
for n in $SURV; do rs 10 "$n" "echo $CUTMARK > /dev/kmsg" > /dev/null & done
wait
rs 20 "$X" "iptables -S" > "$OUT/iptables_$X.txt"
say "CUT $X from [$SURV], multicast out dropped; rules: $(grep -c DROP "$OUT/iptables_$X.txt") DROP"
say "AT_CUT $(timeout 20 tools/rig_sda_io.sh status 2>&1 | tr '\n' ' ')"

# the probes, detached on each node
sleep 5
for n in $SURV; do
    rs 15 "$n" "nohup setsid python3 /src/mxfs/tests/net_partition_probe.py $MNT/npm/xhold/x.dat $MNT/npm/xhold/p.$n $OUT/probe_$n.txt < /dev/null > /dev/null 2>&1 &" > /dev/null
done
rs 15 "$X" "nohup setsid python3 /src/mxfs/tests/net_partition_probe.py $MNT/npm/shold/s.dat $MNT/npm/shold/p.$X $OUT/probe_$X.txt < /dev/null > /dev/null 2>&1 &" > /dev/null
sleep 5
for n in $X $SURV; do
    grep -q '^PROBE_START' "$OUT/probe_$n.txt" 2>/dev/null || result INVALID 4 "why=probe_never_started_on_$n"
done
say "PROBES started on $X $SURV"

# a probe's end on this host's clock, ms after the cut, or "pending"
probe_end() {
    local n=$1 e off
    e=$(sed -n 's/^PROBE_END .*create_end_ms=\([0-9]*\).*/\1/p' "$OUT/probe_$n.txt" 2>/dev/null | tail -1)
    [ -n "$e" ] || { echo pending; return; }
    off=$(clock_off "$n")
    echo $(( e - off - tcut ))
}
probe_res() { sed -n 's/^PROBE_END .* stat=\([^ ]*\) .* read=\([^ ]*\) .* create=\([^ ]*\) .*/\1\/\2\/\3/p' "$OUT/probe_$1.txt" 2>/dev/null | tail -1; }

snapshot() {  # <tag>: every node's followed window, X mounted?, the PR keys
    local tag=$1 n pids=()
    for n in $X $SURV; do
        ( window_into "$OUT/win_${tag}_$n.txt" "$n" 30 "$MARK" "$KFILE" > "$OUT/win_${tag}_$n.status" 2>&1 ) & pids+=($!)
    done
    wait "${pids[@]}"
    for n in $X $SURV; do
        grep -q '^RESULT: ABORT' "$OUT/win_${tag}_$n.status" && { cat "$OUT/win_${tag}_$n.status"; echo "RESULT: ABORT label=$LABEL stage=window-$tag-$n evidence=$OUT"; exit 2; }
    done
    measure "$X" 20 "$OUT/mounted_${tag}_$X.txt" '^MOUNTED=' "whether $X still has $MNT mounted ($tag)" \
        "echo MOUNTED=\$(findmnt -n -o SOURCE $MNT | head -1)"
    keys_into "k_$tag" "$tag"
}

sleep_until() { local t=$1 now; now=$(date +%s%3N); [ "$now" -lt "$t" ] && sleep $(( (t - now + 999) / 1000 )); return 0; }

sleep_until $(( tcut + HOLD_S * 1000 ))
snapshot hold
say "HOLD_END at +$(( ($(date +%s%3N) - tcut) / 1000 ))s: keys=$k_hold $(cat "$OUT/mounted_hold_$X.txt") probes: $(for n in $SURV $X; do printf '%s=%s ' "$n" "$(probe_end "$n")"; done)"

measure "$X" 20 "$OUT/heal.out" '^HEAL_OK$' "the heal on $X" "$unrules echo HEAL_OK"
healed=1
theal=$(date +%s%3N)
say "HEAL $X at +$(( (theal - tcut) / 1000 ))s"
sleep_until $(( theal + AFTER_S * 1000 ))
snapshot after
say "AFTER_END at +$(( ($(date +%s%3N) - tcut) / 1000 ))s: keys=$k_after $(cat "$OUT/mounted_after_$X.txt") probes: $(for n in $SURV $X; do printf '%s=%s ' "$n" "$(probe_end "$n")"; done)"
# the probes as they stood before X was touched
declare -A pend_after
for n in $SURV $X; do pend_after[$n]=$(probe_end "$n"); done

# THE END: X's heartbeat stops
timeout 20 virsh -c qemu:///system destroy "$X" > "$OUT/destroy.out" 2>&1
x_destroyed=1
tdest=$(date +%s%3N)
say "DESTROY $X at +$(( (tdest - tcut) / 1000 ))s: $(tr '\n' ' ' < "$OUT/destroy.out")"
# caw_recovered: 0 when every survivor's followed log (from the mark) declares a slot unresponsive and one shows the
# recovery complete, the CAW shape of X's death; 1 otherwise
caw_recovered() {
    local n c d=0 r=0
    for n in $SURV; do
        c=$(rs 15 "$n" "sed -n '/$MARK/,\$p' $KFILE | grep -ac 'is no longer responding (heartbeat expired'" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] && d=$((d + 1))
        c=$(rs 15 "$n" "sed -n '/$MARK/,\$p' $KFILE | grep -ac 'P163-RECOVERY-COMPLETE slot='" | tr -dc '0-9')
        r=$((r + ${c:-0}))
    done
    [ "$d" = "$(echo $SURV | wc -w)" ] && [ "$r" -ge 1 ]
}
while [ $(( $(date +%s%3N) - tdest )) -lt $(( RECOVER_S * 1000 )) ]; do
    left=0
    for n in $SURV; do [ "$(probe_end "$n")" = pending ] && left=$((left + 1)); done
    if [ "$left" = 0 ]; then
        [ "$CAW" = 0 ] && break
        caw_recovered && break
    fi
    sleep 2
done
twait=$(( ($(date +%s%3N) - tdest) / 1000 ))
pids=()
for n in $SURV; do
    ( window_into "$OUT/win_end_$n.txt" "$n" 30 "$MARK" "$KFILE" > "$OUT/win_end_$n.status" 2>&1 ) & pids+=($!)
done
wait "${pids[@]}"
for n in $SURV; do
    grep -q '^RESULT: ABORT' "$OUT/win_end_$n.status" && { cat "$OUT/win_end_$n.status"; echo "RESULT: ABORT label=$LABEL stage=window-end-$n evidence=$OUT"; exit 2; }
done
keys_into k_end end
say "RECOVERY watched ${twait}s after the destroy: keys=$k_end probes: $(for n in $SURV; do printf '%s=%s ' "$n" "$(probe_end "$n")"; done)"

# the loads stopped; every manifest read back on another node, caches dropped
for n in $SURV; do rs 15 "$n" "touch $STOP" > /dev/null & done
wait
sleep 5
set -- $SURV
ring="$*"
vpids=()
i=0
# Only whole manifest lines are read back: X was destroyed while its load ran, so the last line
# it wrote over NFS can be torn.  manifest.complete keeps '<sha256> <path>' lines only.
for n in $X $SURV; do
    awk 'NF == 2 && $1 ~ /^[0-9a-f]+$/ && length($1) == 64' "$OUT/load_$n/manifest" > "$OUT/load_$n/manifest.complete" 2>/dev/null
done
# each read-back's bound as tests/mpath/lib.sh derives it: 60 s + 1 s per 200 files
vbound() { echo $(( 60 + $(grep -c . "$OUT/load_$1/manifest.complete" 2>/dev/null || echo 0) / 200 )); }
# A reader whose own mount was lost during the lap (its end window holds a LOSS line) fails every
# read with EIO, which says nothing about the files: lapq_npm1 lap 3 read test4's 425 files on
# test5 after test5 had shut down -- 425 read_error=EIO in 19 ms -- and graded the lap CORRUPTION
# while no mounted node ever read them.  So a manifest goes to the ring's next survivor if that one
# lost nothing, else to another survivor that lost nothing, else to none: UNVERIFIED, counted in
# the unverified= field, which is neither CORRUPTION nor a pass.
okr=""
for n in $SURV; do
    count_file_into c "$OUT/win_end_$n.txt" "$LOSS"
    [ "${c:-0}" = 0 ] && okr="$okr $n"
done
reader_for() {  # <writer> <preferred reader>: the reader to use, or nothing
    local w=$1 p=$2 r
    case " $okr " in *" $p "*) [ "$p" != "$w" ] && { echo "$p"; return; } ;; esac
    for r in $okr; do [ "$r" != "$w" ] && { echo "$r"; return; }; done
}
vunv=0; vunv_list=""
verify_on() {  # <writer> <reader>
    ( measure "$2" "$(vbound "$1")" "$OUT/verify_${1}_on_$2.txt" '^VERIFY files=' "the read-back of $1's manifest on $2" \
        "sync; echo 3 > /proc/sys/vm/drop_caches; python3 /src/mxfs/tests/mpath/pathload.py verify $OUT/load_$1/manifest.complete" \
        > "$OUT/verify_${1}.status" 2>&1 ) & vpids+=($!)
}
for n in $SURV; do
    i=$((i + 1))
    nx=$(reader_for "$n" "$(echo $ring | awk -v k=$i '{print $((k % NF) + 1)}')")
    if [ -n "$nx" ]; then verify_on "$n" "$nx"; else vunv=$((vunv + 1)); vunv_list="$vunv_list $n"; : > "$OUT/verify_${n}.status"; fi
done
nx=$(reader_for "$X" "$S1")
if [ -n "$nx" ]; then verify_on "$X" "$nx"; else vunv=$((vunv + 1)); vunv_list="$vunv_list $X"; : > "$OUT/verify_${X}.status"; fi
[ -n "$vunv_list" ] && say "VERIFY UNVERIFIED:$vunv_list -- no survivor that kept its mount was left to read them (readers that lost theirs: $(for n in $SURV; do case " $okr " in *" $n "*) ;; *) printf '%s ' "$n" ;; esac; done))"
wait "${vpids[@]}"
for n in $SURV $X; do
    grep -q '^RESULT: ABORT' "$OUT/verify_$n.status" && { cat "$OUT/verify_$n.status"; echo "RESULT: ABORT label=$LABEL stage=verify-$n evidence=$OUT"; exit 2; }
done
# every survivor's kernel log once more, after the verify: in lapq_rrc8w2 lap 5 two survivors lost their filesystems
# after win_end was taken (their read-backs failed EIO on every file) and nothing of theirs was kept for that interval,
# so their loss was unattributed.  The follower kept writing; this reads it again.  Evidence only: a node that cannot
# answer is reported, never an ABORT (it may be the one that went down).
pids=()
for n in $SURV; do
    ( window_into "$OUT/win_final_$n.txt" "$n" 30 "$MARK" "$KFILE" > "$OUT/win_final_$n.status" 2>&1 ) & pids+=($!)
done
wait "${pids[@]}"
say "FINAL WINDOWS: $(for n in $SURV; do printf '%s=%s ' "$n" "$(grep -qa '^WINDOW_END$' "$OUT/win_final_$n.txt" 2>/dev/null && echo kept || echo missing)"; done)"
# A BAD line is one of two things (tests/mpath/pathload.py verify): 'content' -- the read returned
# other bytes, the filesystem handing back wrong data -- or 'read_error=' -- the read failed.  Only
# the first, and a MISSING file, is CORRUPTION.  A failed read is UNREADABLE: an outage, which in
# lapq_bwc1 lap 3 was the reader's own shutdown after win_end was taken (verify_test2_on_test3.txt,
# all 1737 lines read_error=EIO; win_final_test3.txt shows test3's P975-EVICT-WEDGE shutdown), and
# grading that CORRUPTION misreported an availability failure as lost data.  read_errors= on the
# VERIFY line gives the count; a verify from before that field existed falls back to its detail
# lines, which are capped at 200, so there the remainder counts as content (CORRUPTION, fail-closed).
# Each unreadable verify carries its reader's LOSS-line count in its final window, so the outage is
# attributed (or shown unattributed: a reader that kept its mount failing reads is its own defect).
vbad=0; vunr=0; vsum=""; vunr_sum=""
for f in "$OUT"/verify_*_on_*.txt; do
    [ -e "$f" ] || continue
    l=$(grep -a '^VERIFY files=' "$f" | tail -1)
    b=$(sed -n 's/.* bad=\([0-9]*\).*/\1/p' <<<"$l"); m=$(sed -n 's/.* missing=\([0-9]*\).*/\1/p' <<<"$l")
    re=$(sed -n 's/.* read_errors=\([0-9]*\).*/\1/p' <<<"$l")
    [ -n "$re" ] || re=$(grep -ac '^BAD .* read_error=' "$f")
    [ -n "$b" ] && [ "$re" -gt "$b" ] && re=$b
    vname=$(basename "$f" .txt | sed 's/^verify_//')
    if [ -z "$b" ] || [ -z "$m" ] || [ "$m" != 0 ] || [ $(( b - re )) != 0 ]; then
        vbad=$((vbad + 1))
    elif [ "$re" != 0 ]; then
        vunr=$((vunr + 1))
        reader=${vname##*_on_}
        # a reader that could not answer for its final window has none (FINAL WINDOWS says so): '?'
        c='?'; [ -e "$OUT/win_final_$reader.txt" ] && count_file_into c "$OUT/win_final_$reader.txt" "$LOSS"
        vunr_sum="$vunr_sum $vname:$re@reader_lost=$c"
    fi
    vsum="$vsum $vname:$(sed -n 's/.*files=\([0-9]*\) ok=\([0-9]*\) bad=\([0-9]*\) missing=\([0-9]*\).*/\1\/\2\/\3\/\4/p' <<<"$l")/re=$re"
done
for n in $vunv_list; do vsum="$vsum ${n}:UNVERIFIED"; done

# the grading, from captures that crossed
# X's id: the one peer every other node saw disconnect
nsurv=$(echo $SURV | wc -w)
xslot=""
if [ "$CAW" = 1 ]; then
    # disk/caw: X's slot is the one slot every survivor's end window declared unresponsive (after the destroy), and
    # its node id the victim= / node= a survivor's fencing intent or recovery line gives that slot
    scands=$(for n in $SURV; do grep -a -o 'node in slot [0-9]* is no longer responding (heartbeat expired' "$OUT/win_end_$n.txt" | awk '{print $4}' | sort -u; done | sort | uniq -c | awk -v k="$nsurv" '$1 == k {print $2}')
    [ "$(echo $scands | wc -w)" = 1 ] || result INVALID 4 "why=caw_slot_every_survivor_declared=[$(echo $scands)]"
    xslot=$scands
    cands=$(for n in $SURV; do grep -a -o -E "P236-FENCE-INTENT slot=$xslot victim=[0-9]+|P163-RECOVERY-COMPLETE slot=$xslot node=[0-9]+" "$OUT/win_end_$n.txt"; done | sed 's/.*=//' | sort -u)
    [ "$(echo $cands | wc -w)" = 1 ] || result INVALID 4 "why=caw_node_of_slot_${xslot}=[$(echo $cands)]"
else
    cands=$(for n in $SURV; do grep -a -o 'TCP peer [0-9]* disconnected -- deferring death' "$OUT/win_after_$n.txt" | awk '{print $3}' | sort -u; done | sort | uniq -c | awk -v k="$nsurv" '$1 == k {print $2}')
    [ "$(echo $cands | wc -w)" = 1 ] || result INVALID 4 "why=peers_every_other_node_saw_disconnect=[$(echo $cands)]"
fi
xid=$cands
ctime() {  # <window file> <pattern>: seconds from the cut mark to the first line matching, or -
    awk -v c="$CUTMARK" -v p="$2" 'index($0, c) && t0 == "" {match($0, /^\[ *[0-9.]+\]/); t0 = substr($0, 2, RLENGTH - 2) + 0}
        t0 != "" && $0 ~ p {match($0, /^\[ *[0-9.]+\]/); printf "%.1f", substr($0, 2, RLENGTH - 2) - t0; f = 1; exit}
        END {if (!f) printf "-"}' "$1"
}
decl=""; fence=0; hbx=0; lost=0; rej=0
for n in $SURV; do
    w="$OUT/win_after_$n.txt"
    if [ "$CAW" = 1 ]; then
        # disk/caw: the slot's death declaration, after the destroy, from the end window (seconds from the cut)
        decl="$decl $n:$(ctime "$OUT/win_end_$n.txt" "node in slot $xslot is no longer responding")"
    else
        decl="$decl $n:$(ctime "$w" "P-TCPDEATH-DEFERRED node=$xid ")"
    fi
    count_file_into c "$w" "P236-FENCEKIND node=$xid "; fence=$((fence + c))
    count_file_into c "$w" "P-PR-FENCE preempt"; fence=$((fence + c))
    count_file_into c "$w" "heartbeat expired"; hbx=$((hbx + c))
    count_file_into c "$w" "$LOSS"; lost=$((lost + c))
    count_file_into c "$w" "P164-DEAD-REJECT connect node=$xid "; rej=$((rej + c))
done
wx="$OUT/win_after_$X.txt"
count_file_into xdecl "$wx" 'P-TCPDEATH-DEFERRED node='
count_file_into xfence "$wx" 'P236-FENCEKIND node=\|P-PR-FENCE preempt'
count_file_into xlost "$wx" "$LOSS"
count_file_into xrej "$wx" 'P164-DEAD-REJECT connect'
xmnt=$(sed -n 's/^MOUNTED=//p' "$OUT/mounted_after_$X.txt")
# the end windows run from the same mark, so they hold the earlier ones: counted once, from them
endlost=0; recov=0; noinc=0; lleft=0; lsusp=0
for n in $SURV; do
    we="$OUT/win_end_$n.txt"
    count_file_into c "$we" "$LOSS"; endlost=$((endlost + c))
    count_file_into c "$we" 'P163-RECOVERY-COMPLETE'; recov=$((recov + c))
    # the UDP lease's own path (a long hold reaches it: SUSPECT ~360 s, DEAD 600 s, dlm/lease.c)
    count_file_into c "$we" 'P238-FENCE-NOINC'; noinc=$((noinc + c))
    count_file_into c "$we" 'has left the cluster (no heartbeat for'; lleft=$((lleft + c))
    count_file_into c "$we" 'may be unreachable (missed'; lsusp=$((lsusp + c))
done
stalls=""
for n in $SURV; do
    off=$(clock_off "$n")
    l=$(python3 tests/mpath/pathload.py stall "$OUT/load_$n/ops.log" $(( tcut + off )) $(( theal + AFTER_S * 1000 + off )))
    stalls="$stalls $n:$(sed -n 's/.*max_ms=\([0-9]*\).*completed_in_window=\([0-9]*\).*/\1ms\/\2ops/p' <<<"$l")"
done
ended=0; pend=0; pr=""
for n in $SURV; do
    e=${pend_after[$n]}
    if [ "$e" = pending ]; then pend=$((pend + 1)); else ended=$((ended + 1)); fi
    pr="$pr $n:${e}@$(probe_res "$n")"
done
pend_end=""
for n in $SURV; do
    e=$(probe_end "$n")
    if [ "$e" = pending ]; then pend_end="$pend_end $n:pending"; else pend_end="$pend_end $n:+$(( (e + tcut - tdest) / 1000 ))s_after_destroy@$(probe_res "$n")"; fi
done
fields="srcversion=$(sed -n 's/^srcversion=//p' "$OUT/version_$X.txt") x=$X xid=$xid declared_s=[${decl# }] x_declared=$xdecl"
fields="$fields fence_lines_for_x=$fence x_fence_lines=$xfence hb_expired_during=$hbx keys=$k_before/$k_hold/$k_after/$k_end"
fields="$fields x_mounted_after_heal=${xmnt:-none} x_lost_lines=$xlost survivor_lost_by_heal=$lost survivor_lost=$endlost reject=$rej/$xrej"
fields="$fields lease_suspect=$lsusp lease_left=$lleft fence_noinc=$noinc"
fields="$fields probes_at_heal_plus_${AFTER_S}s=[${pr# }] x_probe=${pend_after[$X]}@$(probe_res "$X")"
fields="$fields probes_after_destroy=[${pend_end# }] recovery_complete_lines=$recov stalls=[${stalls# }] verify=[${vsum# }] unverified=$vunv"
fields="$fields corrupt_verifies=$vbad unreadable_verifies=$vunr unreadable=[${vunr_sum# }]"
[ "$vbad" = 0 ] || result CORRUPTION 5 "$fields"
[ "$vunr" = 0 ] || result UNREADABLE 6 "$fields"
if [ "$pend" = "$(echo $SURV | wc -w)" ] && [ "$fence" = 0 ] && [ "$k_hold" = "$k_before" ] && [ "$k_after" = "$k_before" ] && [ -n "$xmnt" ]; then
    result PERSISTS 0 "$fields"
elif [ "$ended" -ge 1 ]; then
    result ENDED 0 "$fields"
else
    result MIXED 1 "$fields"
fi
