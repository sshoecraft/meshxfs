#!/bin/bash
# tests/create_bufwait_lap.sh <configuration> <group> [count]
#
# Which metadata buffers one node's file creates wait on, with its peer mounted and with the peer
# gone, for D-2NETMESH-MDTEST-PRIVATE-CREATE-168-OPS-210X-SLOWER-THAN-XFS-0-90-132 (and the untar
# record, whose extract is the same creates).  lapq_ccl0's create-cost laps on 2/net/mesh/direct
# measured a create at 1.12 ms with the peer mounted and idle against 0.27 ms with it unmounted,
# 1.45 block reads a create against 0.03, and about half the creating thread's samples in
# xfs_buf_iowait; tests/create_cost_probe.sh keeps only each sample's innermost frame, so which
# buffer is read, and why, was not measured.
#
# A fresh prep of <group> at <configuration> (its first node A creates, its second B is the peer),
# then four arms: peer (B mounted and idle, a fresh directory), peer2 (B still mounted, a second
# fresh directory, right after peer), warm (B still mounted, in the peer arm's directory, over the
# numbers the peer arm freed) and alone (B unmounted, a fresh directory).
# Each arm is
# tests/create_bufwait_probe.sh on A: <count> creates (open(O_CREAT|O_EXCL) + close, no write, no
# fsync, as mdtest's), the module's tracepoint mxfs:xfs_buf_iowait recorded for the creating thread
# with a kernel stack per event, and the thread's whole stack sampled every 10 ms.
#
# The warm arm (H-RSV3, written 2026-11-05 before it ran): on a freshly formatted volume every
# ledger page is unused, and a number's first request on a page the peer masters waits for the page
# to be activated (the peer asks the bootstrap node to prepare it and answers REMASTER; the
# requester parks 4 ms, doubling).  After the peer arm, A records the inode chunks (number >> 6) its
# files took, deletes every file but each 32nd (so every chunk keeps a live inode and is not freed),
# renames the kept ones out of the probe's names (b* to k*), syncs and waits 5 s for the releases
# to land; the warm arm's creates then run in that same directory, because XFS takes a new file's
# inode near its parent's and puts each new directory in the next AG, so a fresh directory would
# mostly carve fresh chunks elsewhere.  They take the freed numbers of those chunks, whose ledger
# pages the peer arm already activated, and still need a fresh grant each.  CBW_REUSE says how many
# of the warm arm's numbers fell in the peer arm's chunks.
# lapq_ftw1 (2026-11-06) measured what that costs: a reused number is not virgin, so the dialloc
# candidate validation reads its home from the platter before handing it out
# (xfs/libxfs/xfs_ialloc.c, skipped by mxfs_dialloc_virgin only for a number this node carved and
# never allocated), and that read took 28-38 of the warm arm's ~77 non-empty samples: the warm arm
# trades first touch for the validation read.
# The peer2 arm (H-RSV4, written 2026-11-06 before it ran): its creates carve fresh chunks in a new
# directory (the next AG), so its numbers are virgin and skip that read, while the ledger pages they
# hash to (dlm/tauth_ledger.c mxfs_tauth_ledger_page: a hash of the resource, not a number range)
# were mostly activated by the peer arm just before.  It is the peer arm with most of its first
# touch removed and nothing added.
# Around every arm the first-touch counters are read on both nodes (dl_retry_remaster_n and
# dl_retry_park_ms on A, dl_handoff_parked_n on B): CBW_FT arm= a_remaster= a_park_ms= b_parked=
# remaster_per= park_ms_per= ("absent" on a module without them).
#
# Prints the probe's lines with the arm in front (CBW <arm> <probe line>), A's
# dir_force_evict_tenure counters across each arm (CBW_DFET arm= switch= skip_lookup= skip_modify=
# evict_run= recorded= skip_per= evict_per=: refreshes that skipped the whole-directory evict, that
# ran it, and complete evicts that recorded the EX grant id; "absent" on a module without them), its
# dl_reserve_held_master counters the same way (CBW_RHM arm= switch= seen= n= seen_per= n_per=:
# reserves of a locally mastered number found held EX before the ledger page's preparation, and
# those answered there), the arm's samples waiting on a ledger page mutex inside a reserve's page
# preparation (CBW_RSV_MUTEX arm= samples= of_nonempty=), then
#   CBW_LAP config= group= prep_rc= peer_ms= peer2_ms= warm_ms= alone_ms= peer_waits_per= peer2_waits_per= warm_waits_per= alone_waits_per= dfet=<switch> rhm=<switch> reuse=<in>/<of> measured=<arms with a COST line, of 4> evidence=<dir>
# Every probe's raw output is kept in /mxfs/evidence/create_bufwait/<stamp>_<config>_<group>/.
#
# Exit: 0 when all four arms measured; 3 when the prep failed (nothing ran); 4 when an arm
# measured nothing or B's unmount failed; 2 on a usage error.
#
# Bound for a lap queue line (derived): run.sh's prep_cluster budget 300 s + four arms, each
# bounded at its ssh: <count> creates at twice the bench's measured 12 ms (count 2000: 48 s) + 10 s
# of probe start + 20 s for the trace's copy and tally = 78 s, x4 = 312 s + B's unmount 60 s (a lone
# member's unmount takes 1-2.3 s, tests/criteria/TIMEOUT_BUDGETS.md) + the device and srcversion
# reads and B's stats read, 3 ssh calls at 10 s = 30 s + the counter reads around each arm (A's
# dir_force_evict_tenure and dl_reserve_held_master counters, 4 ssh calls, and the first-touch
# counters of both nodes, 4 more, each bounded at 10 s) = 80 s an arm, x4 = 320 s + the chunk
# record, the thinning (about 1940 unlinks: 30 s), its sync and 5 s settle, and the reuse count,
# 3 ssh calls at 60 s = 180 s + A's unmount and stats read at the end 60 s: 1262 s.
# A create slower than 24 ms at count 2000 runs its arm out: that arm has no COST line and measured
# nothing, never a longer wait.
set -u
CONFIG=${1:-}
GROUP=${2:-}
COUNT=${3:-2000}
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "CBW_LAP_FAIL usage: $0 <configuration> <group> [count]"; exit 2; }
case $COUNT in ''|*[!0-9]*) echo "CBW_LAP_FAIL count must be a number: $COUNT"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
set -- $(tools/mxfs_lab.sh group "$GROUP")
A=${1:-}; B=${2:-}
[ -n "$A" ] && [ -n "$B" ] || { echo "CBW_LAP_FAIL group $GROUP has fewer than two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "CBW_LAP_FAIL no address for $A or $B"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/create_bufwait/${stamp}_${CONFIG//\//-}_${GROUP}"
mkdir -p "$EV" || { echo "CBW_LAP_FAIL cannot make $EV"; exit 2; }
ARM_S=$(( COUNT * 24 / 1000 + 30 ))
echo "CBW_LAP_START config=$CONFIG group=$GROUP A=$A B=$B count=$COUNT arm_bound_s=$ARM_S evidence=$EV $(date -u +%FT%TZ)"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
if [ "$prep_rc" != 0 ]; then
    echo "CBW_LAP config=$CONFIG group=$GROUP prep_rc=$prep_rc peer_ms=- peer2_ms=- warm_ms=- alone_ms=- peer_waits_per=- peer2_waits_per=- warm_waits_per=- alone_waits_per=- measured=0 evidence=$EV $(date -u +%FT%TZ)"
    exit 3
fi
for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    timeout 10 "$SSH" "$addr" "findmnt -n -o SOURCE $MNT; cat /sys/module/mxfs/srcversion" < /dev/null > "$EV/dev_$n.txt" 2>/dev/null
done
echo "CBW_DEV A=$A dev=$(sed -n 1p "$EV/dev_A.txt") srcversion=$(sed -n 2p "$EV/dev_A.txt") B=$B dev=$(sed -n 1p "$EV/dev_B.txt") srcversion=$(sed -n 2p "$EV/dev_B.txt")"

declare -A WALL WAITS DFET RHM
measured=0
# the first-touch counters on one node: REMASTER answers its acquires got, ms they slept in the
# retry park, decisions it parked on a page not yet its own (a module without them prints nothing)
ft_read() {  # <addr>
    timeout 10 "$SSH" "$1" "P=/sys/module/mxfs/parameters; cat \$P/dl_retry_remaster_n \$P/dl_retry_park_ms \$P/dl_handoff_parked_n 2>/dev/null | tr '\n' ' '" < /dev/null 2>/dev/null
}
# dl_reserve_held_master's exposure on A: the switch, then the reserves of a locally mastered
# number that found this node's EX grant before the ledger page's preparation (seen, either
# setting) and those answered there (n, the switch on).  A module without it prints "absent".
rhm_read() {  # <addr>
    timeout 10 "$SSH" "$1" "P=/sys/module/mxfs/parameters; cat \$P/dl_reserve_held_master \$P/dl_reserve_held_master_seen \$P/dl_reserve_held_master_n 2>/dev/null | tr '\n' ' '" < /dev/null 2>/dev/null
}
# dir_force_evict_tenure's exposure on A: the switch, then the refreshes whose whole-directory
# evict it skipped (lookup, modify), the refreshes that ran the evict, and the complete evicts
# that recorded an EX grant id.  A module without the switch prints nothing here.
dfet_read() {  # <addr>
    timeout 10 "$SSH" "$1" "P=/sys/module/mxfs/parameters; cat \$P/dir_force_evict_tenure \$P/dfet_skip_lookup \$P/dfet_skip_modify \$P/dfet_evict_run \$P/dfet_recorded 2>/dev/null | tr '\n' ' '" < /dev/null 2>/dev/null
}
arm() {  # <arm> [directory, default a fresh one named for the arm]
    local out="$EV/$1_A.probe" dir=${2:-$MNT/cbw_${stamp}_$1} d0 d1 r0 r1 fa0 fa1 fb0 fb1
    d0=$(dfet_read "$AA")
    r0=$(rhm_read "$AA")
    fa0=$(ft_read "$AA"); fb0=$(ft_read "$BA")
    timeout "$ARM_S" "$SSH" "$AA" "bash /src/mxfs/tests/create_bufwait_probe.sh $dir $COUNT" < /dev/null > "$out" 2>&1
    echo "rc=$?" >> "$out"
    fa1=$(ft_read "$AA"); fb1=$(ft_read "$BA")
    echo "CBW_FT arm=$1 $(python3 -c '
import sys
a0, a1, b0, b1, n = sys.argv[1].split(), sys.argv[2].split(), sys.argv[3].split(), sys.argv[4].split(), int(sys.argv[5])
if len(a0) != 3 or len(a1) != 3:
    print("absent"); sys.exit(0)
rm, pk = int(a1[0]) - int(a0[0]), int(a1[1]) - int(a0[1])
bp = int(b1[2]) - int(b0[2]) if len(b0) == 3 and len(b1) == 3 else -1
print("a_remaster=%d a_park_ms=%d b_parked=%d remaster_per=%.3f park_ms_per=%.3f" % (rm, pk, bp, rm / n, pk / n))
' "$fa0" "$fa1" "$fb0" "$fb1" "$COUNT")"
    d1=$(dfet_read "$AA")
    r1=$(rhm_read "$AA")
    # shellcheck disable=SC2086
    DFET[$1]=$(python3 -c '
import sys
a, b, n = sys.argv[1].split(), sys.argv[2].split(), int(sys.argv[3])
if len(a) != 5 or len(b) != 5:
    print("absent"); sys.exit(0)
d = [int(y) - int(x) for x, y in zip(a[1:], b[1:])]
print("switch=%s skip_lookup=%d skip_modify=%d evict_run=%d recorded=%d skip_per=%.3f evict_per=%.3f"
      % (b[0], d[0], d[1], d[2], d[3], (d[0] + d[1]) / n, d[2] / n))
' "$d0" "$d1" "$COUNT")
    echo "CBW_DFET arm=$1 ${DFET[$1]}"
    RHM[$1]=$(python3 -c '
import sys
a, b, n = sys.argv[1].split(), sys.argv[2].split(), int(sys.argv[3])
if len(a) != 3 or len(b) != 3:
    print("absent"); sys.exit(0)
d = [int(y) - int(x) for x, y in zip(a[1:], b[1:])]
print("switch=%s seen=%d n=%d seen_per=%.3f n_per=%.3f" % (b[0], d[0], d[1], d[0] / n, d[1] / n))
' "$r0" "$r1" "$COUNT")
    echo "CBW_RHM arm=$1 ${RHM[$1]}"
    grep -E '^(COST|BUFWAIT_|SAMPLE_|PROBE_ERR)' "$out" | sed "s/^/CBW $1 /"
    # the creating thread's samples waiting on a ledger page's mutex inside an inode-number
    # reserve's page preparation (dl_reserve_held_master's target), of every non-empty sample
    awk -v arm="$1" '
        $1 == "SAMPLE_TOTAL" { for (i = 2; i <= NF; i++) { split($i, kv, "="); t[kv[1]] = kv[2] } }
        $1 == "SAMPLE_CHAIN" && /mxfs_tauth_ledger_page_mine < dlm_page_ensure_mine < dlm_ledger_prepare/ &&
            /mxfs_v5_dlm_inode_reserve_try/ { m += $2 }
        END { printf "CBW_RSV_MUTEX arm=%s samples=%d of_nonempty=%d\n", arm, m, t["samples"] - t["empty"] }
    ' "$out"
    if grep -q '^COST ' "$out"; then
        measured=$((measured + 1))
        WALL[$1]=$(sed -n 's/^COST .*wall_ms_per=\([0-9.]*\).*/\1/p' "$out")
        WAITS[$1]=$(sed -n 's/^BUFWAIT_TOTAL .*per_create=\([0-9.]*\).*/\1/p' "$out")
    else
        echo "CBW $1 measured=0 $(grep -m1 '^rc=' "$out") -- no COST line: this arm measured nothing"
    fi
}
arm peer
# H-RSV4: B still mounted, a second fresh directory: virgin numbers on pages the peer arm activated
arm peer2
# the warm arm's ground: the peer arm's chunks recorded, all but each 32nd file deleted (every chunk
# keeps a live inode), the kept ones renamed b* -> k* (the warm arm's creates reuse the b* names in
# this same directory), synced, 5 s for the releases to land
PD=$MNT/cbw_${stamp}_peer
timeout 60 "$SSH" "$AA" "ls -i $PD | awk '{print int(\$1/64)}' | sort -u > /tmp/cbw_${stamp}_chunks; echo chunks=\$(wc -l < /tmp/cbw_${stamp}_chunks); python3 -c 'import os,sys
d=sys.argv[1]; k=0; kept=0
for n in os.listdir(d):
    if n.startswith(\"b\") and int(n[1:]) % 32:
        os.unlink(os.path.join(d, n)); k += 1
for n in os.listdir(d):
    if n.startswith(\"b\"):
        os.rename(os.path.join(d, n), os.path.join(d, \"k\" + n[1:])); kept += 1
print(\"thinned=%d kept=%d\" % (k, kept))' $PD; sync -f $MNT; sleep 5; echo settled" < /dev/null > "$EV/thin_A.out" 2>&1
echo "CBW_THIN rc=$? $(tr '\n' ' ' < "$EV/thin_A.out")"
arm warm "$PD"
timeout 60 "$SSH" "$AA" "python3 -c 'import os,sys
cold=set(int(x) for x in open(sys.argv[1]))
ns=[e.inode() >> 6 for e in os.scandir(sys.argv[2]) if e.name.startswith(\"b\")]
print(\"reuse=%d/%d\" % (sum(1 for c in ns if c in cold), len(ns)))' /tmp/cbw_${stamp}_chunks $PD" < /dev/null > "$EV/reuse_A.out" 2>&1
reuse=$(grep -o -E 'reuse=[0-9]+/[0-9]+' "$EV/reuse_A.out" | head -1 | sed 's/reuse=//')
if [ -n "$reuse" ]; then
    echo "CBW_REUSE reuse=$reuse"
else
    echo "CBW_REUSE unread: $(tr '\n' ' ' < "$EV/reuse_A.out" | cut -c1-200)"
fi
t0=$(date +%s%N)
timeout 60 "$SSH" "$BA" "timeout 55 umount $MNT" < /dev/null > "$EV/umount_B.out" 2>&1
urc=$?
echo "CBW_UMOUNT node=$B rc=$urc ms=$(( ($(date +%s%N) - t0) / 1000000 ))"
# B's engine prints, as it stops, how many of each message type its receive threads took over
# its mount (the prep and the peer arm): what A's creates asked of an idle peer
timeout 10 "$SSH" "$BA" "dmesg | grep -E 'mxfs: P-[A-Z0-9-]*(STATS|TALLY)' | tail -60" < /dev/null > "$EV/B_rx_stats.txt" 2>/dev/null
sed 's/^/CBW_B_STATS /' "$EV/B_rx_stats.txt"
if [ "$urc" = 0 ]; then
    arm alone
else
    echo "CBW alone measured=0 -- $B's unmount failed (rc=$urc): this arm did not run"
fi
# A's own tallies (every RETRY answer its acquires were given, by reason; its receive threads'
# message counts), which its engine prints only as it stops: unmount A and read them
timeout 60 "$SSH" "$AA" "timeout 55 umount $MNT; echo umount_rc=\$?; dmesg | grep -E 'mxfs: P-[A-Z0-9-]*(STATS|TALLY)' | tail -60" < /dev/null > "$EV/A_stats.txt" 2>/dev/null
sed 's/^/CBW_A_STATS /' "$EV/A_stats.txt"
dfet_sw=$(printf '%s\n' "${DFET[peer]:-}" | sed -n 's/.*switch=\([^ ]*\).*/\1/p')
rhm_sw=$(printf '%s\n' "${RHM[peer]:-}" | sed -n 's/.*switch=\([^ ]*\).*/\1/p')
echo "CBW_LAP config=$CONFIG group=$GROUP prep_rc=$prep_rc peer_ms=${WALL[peer]:--} peer2_ms=${WALL[peer2]:--} warm_ms=${WALL[warm]:--} alone_ms=${WALL[alone]:--} peer_waits_per=${WAITS[peer]:--} peer2_waits_per=${WAITS[peer2]:--} warm_waits_per=${WAITS[warm]:--} alone_waits_per=${WAITS[alone]:--} dfet=${dfet_sw:--} rhm=${rhm_sw:--} reuse=${reuse:--} measured=$measured evidence=$EV $(date -u +%FT%TZ)"
[ "$measured" = 4 ] && [ "$urc" = 0 ] || exit 4
exit 0
