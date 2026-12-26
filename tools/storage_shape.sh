#!/bin/bash
# tools/storage_shape.sh — slow one lane's iSCSI storage path at the host, and only that lane's.
#
# WHY.  D-3PLUS-NODE-SURVIVOR-STALL-OVER-30S-WHEN-THE-REPLAYERS-STORAGE-IS-SLOW is tested at a storage condition
# calibrated to the worst natural observation (lapq_spt2 lap 1; the director's ruling of 2026-11-09).  A per-packet
# delay on each guest's packets to its portal (tests/net_partition_minority_lap.sh STORAGE_DELAY_MS) matched that
# lap's total only by trading phases: it slows every small synchronous command the survivors' own workload issues,
# so their contended lock handoffs after recovery took 13 s instead of 4.4 s.  A busy pool drive slows large
# transfers more than small commands.  This shapes the TARGET'S REPLIES instead: on clyde, the tap device of each of
# the lane's guests gets a netem qdisc with a rate (bandwidth) and a delay, applied only to packets from the guest's
# iSCSI portal's port 3260, so every read's data arrives at that rate and nothing else is touched.  It runs on this
# host's taps only; no other lane's guest or the shared drive is loaded or changed.
#
# THE LANE'S NODES come from tools/vm_pool.sh, never a hand list: MXFS_POOL_NODES (set by tests/lap_queue.sh's
# '#@pool'), each of which must show as held by MXFS_VMHOLD_PID in `tools/vm_pool.sh status`.
#
# Per node: every portal it has an iSCSI session to is read (a multipath node has one per path, and all are shaped,
# or multipath would route around the slow one), the guest NIC that routes to each portal is found, and the tap
# whose MAC matches that NIC (virsh domiflist) is the device shaped.  The qdisc is a 4-band prio whose priomap sends
# every priority to band 1, with netem in band 4, and one u32 filter sends 'ip src <portal> sport 3260' to band 4:
# a default priomap would put some ordinary traffic in a shaped band.
#
# Every apply and remove is logged with a UTC stamp to /mxfs/evidence/storage_shape.log; the taps a lane shaped are
# kept in /mxfs/evidence/storage_shape.<MXFS_VMHOLD_PID>.taps so remove needs nothing but that file.  remove deletes
# each tap's root qdisc and VERIFIES with `tc qdisc show` that no netem and no prio remain, exiting 1 if any does.
#
# SHAPE_NODES=<node,...>: shape only these of the lane's nodes (one node slower than its peers); default, all of them.
#
# Usage: [SHAPE_NODES=<node,...>] tools/storage_shape.sh apply <delay_ms> <rate_mbit> | remove | status
set -u
cd "$(dirname "$0")/.." || exit 2
LOG=/mxfs/evidence/storage_shape.log
HOLD=${MXFS_VMHOLD_PID:-}
TAPS=/mxfs/evidence/storage_shape.${HOLD:-none}.taps
SSH=${SSH:-$PWD/tools/mxfs_sshpass.sh}
VIRSH="virsh -c qemu:///system"
log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) hold=${HOLD:-none} $*" >> "$LOG"; echo "STORAGE_SHAPE $*"; }
rsx() { local t=$1 n=$2; shift 2; timeout "$t" "$SSH" "$n" "$*" < /dev/null 2>/dev/null | grep -av '^Warning\|^Unauthorized\|^If you\|^$'; }
die() { log "FAIL $*"; exit 1; }

nodes_checked() {
    [ -n "$HOLD" ] || die "MXFS_VMHOLD_PID is not set: run from a lap queue's '#@pool' lane"
    [ -n "${MXFS_POOL_NODES:-}" ] || die "MXFS_POOL_NODES is empty: run from a lap queue's '#@pool' lane"
    local st n
    st=$(timeout 60 tools/vm_pool.sh status 2>&1)
    local only=${SHAPE_NODES:-$MXFS_POOL_NODES}
    for n in ${only//,/ }; do
        case ",$MXFS_POOL_NODES," in *",$n,"*) ;; *) die "$n (SHAPE_NODES) is not one of the lane's nodes [$MXFS_POOL_NODES]" ;; esac
        grep -E "^ *$n[[:space:]]" <<<"$st" | grep -q "run: $HOLD " || die "$n is not held by $HOLD in tools/vm_pool.sh status"
        echo "$n"
    done
}

tap_of() {  # <node>: one '<tap> <portal>' line per iSCSI portal the node has a session to
    # A multipath node has a session per path; shaping only the first would leave multipath a fast path to
    # route around the slow one, so every portal is shaped.
    local n=$1 p dev mac tap ps found=0
    ps=$(rsx 20 "$n" "iscsiadm -m session 2>/dev/null | awk '{print \$3}' | cut -d: -f1 | sort -u")
    [ -n "$ps" ] || return 1
    for p in $ps; do
        dev=$(rsx 20 "$n" "ip -o route get $p | sed -n 's/.* dev \\([^ ]*\\).*/\\1/p'")
        mac=$(rsx 20 "$n" "cat /sys/class/net/$dev/address")
        tap=$($VIRSH domiflist "$n" 2>/dev/null | awk -v m="$mac" 'tolower($5) == tolower(m) {print $1}')
        [ -n "$tap" ] || return 1
        echo "$tap $p"; found=$((found + 1))
    done
    [ "$found" -gt 0 ]
}

case ${1:-} in
    apply)
        D=${2:?delay_ms}; R=${3:?rate_mbit}
        case "$D$R" in *[!0-9]*) die "delay_ms and rate_mbit must be whole numbers ($D, $R)" ;; esac
        nodes=$(nodes_checked) || exit 1
        : > "$TAPS"
        for n in $nodes; do
            tps=$(tap_of "$n") || die "no tap found for one of $n's iSCSI paths"
            done_taps=" "; want=0
            while read -r tap portal; do
                # two portals routed over one NIC share a tap: one qdisc, a filter per portal
                if [ "${done_taps#* $tap }" = "$done_taps" ]; then
                    sudo -n tc qdisc del dev "$tap" root 2>/dev/null
                    sudo -n tc qdisc add dev "$tap" root handle 1: prio bands 4 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 &&
                    sudo -n tc qdisc add dev "$tap" parent 1:4 handle 40: netem delay "${D}ms" rate "${R}mbit" limit 100000 ||
                        die "tc qdisc apply failed on $tap ($n)"
                    done_taps="$done_taps$tap "
                    echo "$tap $n $portal" >> "$TAPS"
                fi
                sudo -n tc filter add dev "$tap" protocol ip parent 1:0 prio 4 u32 match ip src "$portal/32" match ip sport 3260 0xffff flowid 1:4 ||
                    die "tc filter apply failed on $tap ($n) for $portal"
                want=$((want + 1))
                q=$(tc qdisc show dev "$tap" | grep netem | head -1)
                f=$(tc filter show dev "$tap" parent 1:0 | grep -c 'flowid 1:4')
                [ -n "$q" ] && [ "$f" -ge 1 ] || die "readback failed on $tap ($n): qdisc=[$q] filters=$f"
                log "APPLY node=$n tap=$tap portal=$portal delay_ms=$D rate_mbit=$R qdisc=[$q] filters=$f"
            done <<<"$tps"
            log "APPLY-NODE node=$n portals_shaped=$want"
        done ;;
    remove)
        [ -s "$TAPS" ] || { log "REMOVE nothing recorded in $TAPS"; exit 0; }
        bad=0
        while read -r tap n portal; do
            sudo -n tc qdisc del dev "$tap" root 2>/dev/null
            left=$(tc qdisc show dev "$tap" 2>/dev/null | grep -E 'netem|prio' | head -1)
            if [ -n "$left" ]; then bad=1; log "REMOVE-FAILED node=$n tap=$tap left=[$left]"
            else log "REMOVE node=$n tap=$tap verified: no netem or prio qdisc left"; fi
        done < "$TAPS"
        [ "$bad" = 0 ] && rm -f "$TAPS"
        exit "$bad" ;;
    status)
        [ -s "$TAPS" ] || { echo "STORAGE_SHAPE none recorded for hold ${HOLD:-none}"; exit 0; }
        while read -r tap n portal; do echo "STORAGE_SHAPE $n $tap $(tc qdisc show dev "$tap" | grep netem | head -1)"; done < "$TAPS" ;;
    *) echo "usage: $0 apply <delay_ms> <rate_mbit> | remove | status"; exit 2 ;;
esac
