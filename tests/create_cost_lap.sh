#!/bin/bash
# tests/create_cost_lap.sh <configuration> <group> [count]
#
# Where one node's file creates in its own directory spend their time, with its peer mounted and
# with the peer gone, for D-2NETMESH-MDTEST-PRIVATE-CREATE-168-OPS-210X-SLOWER-THAN-XFS-0-90-132:
# mdtest's private-directory create ran at ~84 files/s a node on two nodes (~12 ms a create;
# native XFS 35,221/s on the same rig), and the record's next step is that profile.  Also read by
# D-2NETMESH-CONCURRENT-UNTAR-UNDER-SHARED-PARENT-OVER-450S-VS-XFS-9S-0-90-132, whose extract is
# the same creates.
#
# A fresh prep of <group> at <configuration>, whose first node is A (the creator) and second B,
# then three arms in this order, each in a fresh directory of its own under the mount:
#   peer   A creates <count> empty files, B mounted and idle
#   both   A and B each create <count> empty files at once, each in its own directory (mdtest
#          md-private's shape: one rank per node)
#   alone  B unmounted, A creates <count> empty files
# A create is tests/create_cost_probe.sh's with FSYNC=0: open(O_CREAT|O_EXCL), close, no write
# and no fsync, as mdtest's file create.  Each creating node's probe prints its COST line (wall
# per create, the open's p50/p90, block reads/writes/flushes and TCP segments out/in per create)
# and the stack samples of its creating thread; around it the lap reads the node's XFS counters
# (/proc/fs/mxfs/stat: log writes, log forces, synchronous transactions), and in the peer arm
# B's LUN and TCP counters over the same window (B masters about half of the new inodes' locks
# at two nodes, so a commit made for A at B shows there and not on A).  After the peer and
# alone arms, tests/ftrace_create_probe.sh on A with xfs_create as the graph root names every
# callee of 1 ms or more over 50 more creates (function_graph, sleep time included).
#
# Prints, per creating node and arm:
#   CCL arm=<a> node=<n> count= wall_ms_per= open_ms_p50= open_ms_p90= reads_per= writes_per=
#       flushes_per= tcp_out_per= tcp_in_per= log_writes_per= log_forces_per= trans_sync_per=
#       ra_queued_per= ra_granted_per= ra_denied_per= ra_err_per= ra_consumed_per= ra_capped_per=
#       [peer_reads_per= peer_writes_per= peer_flushes_per= peer_tcp_out_per= peer_tcp_in_per=]
#       ds_flush_per= ds_gen0_per= gen_slowraise= gen_pubraise= gen_fastraise= gen_engage=
#       selfpub_kept= selfpub_refused=
#   (ra_*: the node's reserve-ahead counters per create, TCP only: ra_consumed_per near 1 means
#   nearly every create found its new number's grant requested ahead.  ds_*, per create: the
#   per-modify directory flushes mxfs_dlm_dir_durable_signal ran (a log force and directory
#   block writes, disk/caw only), and its calls on a block/leaf/node directory that it held off
#   only because the directory's gen was 0.  gen_*, counts over the arm: directory gen raises
#   by the slow path's reload gate, those of them at the directory's own publish, by the
#   cached-EX fast path's tenure checks, and the 0 -> 1 raise at a first data-fork read.
#   selfpub_*: the publishes dir_selfpub_keep kept cached or left to the reload.  A field reads
#   "-" when the loaded module has no such counter.  D-SINGLE-WRITER-CREATE-PACE-6-TO-18MS-ON-
#   2CAW-SO-THE-LMU-LAP-OVERRAN-360S, H-CCW1.)
#   CCL_STACK arm=<a> node=<n> <the probe's STACK lines, verbatim>
#   CCL_SWITCH dir_selfpub_keep want=<SELFPUB> A=<read back> B=<read back>   (SELFPUB set only)
#   CCL_FAULTS A=<n> B=<n>   fault lines (BUG, Oops, hung task, blocked task, in-memory
#       corruption, filesystem shutdown, stack guard) in each node's kernel log since the
#       lap's mark, written right after the prep; the logs are kept as dmesg_<node>.txt
# and at the end
#   CCL_LAP config= group= prep_rc= peer_ms= both_ms_a= both_ms_b= alone_ms= measured=<arms
#       with a COST line, of 4 node-arms> faults=<A+B> evidence=<dir>
# A node-arm with no COST line measured nothing (its probe failed or ran out its bound): its CCL
# line says so and it never reads as a fast create.  Every probe's raw output is kept in the
# evidence directory, /mxfs/evidence/create_cost/<stamp>_<config>_<group>/.
#
# Env: SELFPUB=0|1 sets dir_selfpub_keep on both nodes right after the prep
# (tests/fleet_set_params.sh, which reads it back); a node that does not read back that value
# ends the lap before any arm runs.  Unset, the switch is left as the module loaded it.
#
# Exit: 0 when all four node-arms measured; 3 when the prep failed (nothing ran); 4 when a
# node-arm measured nothing or B's unmount failed; 5 when SELFPUB was not in force on both
# nodes (nothing ran); 2 on a usage error.
#
# Bound for a lap queue line (derived): run.sh's prep_cluster budget 300 s + three arms, each
# bounded at its ssh: <count> creates at twice the bench's measured 12 ms (count 2000: 48 s) +
# 10 s of probe start and summary = 58 s, x3 = 174 s + two ftrace probes at 70 s (their own
# ssh bound 60 s + 10) = 140 s + B's unmount 60 s (a lone member's unmount takes 1-2.3 s,
# tests/criteria/TIMEOUT_BUDGETS.md) + the counter reads, device reads, the trace-root check
# and the two tracer resets, 15 ssh calls at 10 s = 150 s, + the kernel-log mark on each node
# (10 s each) and each node's log since it (40 s each) = 100 s: 924 s; with SELFPUB set, the
# switch's set-and-read-back (one ssh per node in parallel, 40 s + 20 s for the script) makes
# it 984 s.  A create slower than 24 ms at count 2000 runs its arm out: that arm is a FAIL with
# no COST line, not a longer wait.
set -u
CONFIG=${1:-}
GROUP=${2:-}
COUNT=${3:-2000}
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "CCL_LAP_FAIL usage: $0 <configuration> <group> [count]"; exit 2; }
case $COUNT in ''|*[!0-9]*) echo "CCL_LAP_FAIL count must be a number: $COUNT"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
# the group's nodes, one word each whether the lab file lists them on one line or many
set -- $(tools/mxfs_lab.sh group "$GROUP")
A=${1:-}; B=${2:-}
[ -n "$A" ] && [ -n "$B" ] || { echo "CCL_LAP_FAIL group $GROUP has fewer than two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "CCL_LAP_FAIL no address for $A or $B"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/create_cost/${stamp}_${CONFIG//\//-}_${GROUP}"
mkdir -p "$EV" || { echo "CCL_LAP_FAIL cannot make $EV"; exit 2; }
# per arm: count creates at 24 ms each (twice the bench's ~12 ms) + 10 s
ARM_S=$(( COUNT * 24 / 1000 + 10 ))
echo "CCL_LAP_START config=$CONFIG group=$GROUP A=$A B=$B count=$COUNT arm_bound_s=$ARM_S evidence=$EV $(date -u +%FT%TZ)"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
if [ "$prep_rc" != 0 ]; then
    echo "CCL_LAP config=$CONFIG group=$GROUP prep_rc=$prep_rc peer_ms=- both_ms_a=- both_ms_b=- alone_ms=- measured=0 evidence=$EV $(date -u +%FT%TZ)"
    exit 3
fi

# a node's LUN device and srcversion, as its mount names it
for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    timeout 10 "$SSH" "$addr" "findmnt -n -o SOURCE $MNT; cat /sys/module/mxfs/srcversion" < /dev/null > "$EV/dev_$n.txt" 2>/dev/null
done
DEVA=$(sed -n 1p "$EV/dev_A.txt"); DEVB=$(sed -n 1p "$EV/dev_B.txt")
echo "CCL_DEV A=$A dev=$DEVA srcversion=$(sed -n 2p "$EV/dev_A.txt") B=$B dev=$DEVB srcversion=$(sed -n 2p "$EV/dev_B.txt")"
[ -n "$DEVA" ] && [ -n "$DEVB" ] || { echo "CCL_LAP config=$CONFIG group=$GROUP prep_rc=$prep_rc peer_ms=- both_ms_a=- both_ms_b=- alone_ms=- measured=0 evidence=$EV reason=no-mount-after-prep $(date -u +%FT%TZ)"; exit 4; }

# dir_selfpub_keep on both nodes when SELFPUB is set, read back before any arm runs
if [ -n "${SELFPUB+x}" ]; then
    case $SELFPUB in 0|1) ;; *) echo "CCL_LAP_FAIL SELFPUB must be 0 or 1: $SELFPUB"; exit 2 ;; esac
    timeout 60 tests/fleet_set_params.sh "dir_selfpub_keep=$SELFPUB" "$A,$B" "$EV/selfpub.txt" < /dev/null > "$EV/selfpub.out" 2>&1
    sa=$(grep "^$A " "$EV/selfpub.txt" 2>/dev/null | grep -o 'dir_selfpub_keep=[0-9]*' | tail -1 | cut -d= -f2)
    sb=$(grep "^$B " "$EV/selfpub.txt" 2>/dev/null | grep -o 'dir_selfpub_keep=[0-9]*' | tail -1 | cut -d= -f2)
    echo "CCL_SWITCH dir_selfpub_keep want=$SELFPUB A=${sa:--} B=${sb:--}"
    if [ "${sa:-}" != "$SELFPUB" ] || [ "${sb:-}" != "$SELFPUB" ]; then
        echo "CCL_LAP config=$CONFIG group=$GROUP prep_rc=$prep_rc peer_ms=- both_ms_a=- both_ms_b=- alone_ms=- measured=0 evidence=$EV reason=switch-not-in-force $(date -u +%FT%TZ)"
        exit 5
    fi
fi

# the lap's mark in both kernel logs: every fault line after it is this lap's
MARK="CCLLAP-MARK-$stamp"
for addr in "$AA" "$BA"; do
    timeout 10 "$SSH" "$addr" "echo '$MARK' > /dev/kmsg" < /dev/null > /dev/null 2>&1
done

# counters on a node: its LUN's completed reads/writes/flushes, TCP segments out/in, and the
# module's XFS log and transaction counters, one line
snap() {  # <addr> <dev> <out>
    # RA: the reserve-ahead counters (xfs/xfs_mxfs_dlm.c), queued granted denied err consumed
    # capped, so a create that found its number's grant requested ahead counts in consumed.
    # DS: the durable signal's flushes and gen-0 holds, then the directory gen raises (slow
    # path, at publish, fast path, first read) and dir_selfpub_keep's kept/refused, an x for
    # each counter the loaded module does not have, so no later field shifts into its place
    timeout 10 "$SSH" "$1" "d=\$(basename \$(readlink -f $2)); awk '{print \"BLK\", \$1, \$5, (\$15 == \"\" ? 0 : \$15)}' /sys/block/\$d/stat; awk '/^Tcp:/ && \$2 ~ /^[0-9]/ {print \"TCP\", \$12, \$11}' /proc/net/snmp; grep -E '^(log|trans) ' /proc/fs/mxfs/stat; P=/sys/module/mxfs/parameters; echo RA \$(cat \$P/resv_ahead_queued \$P/resv_ahead_granted \$P/resv_ahead_denied \$P/resv_ahead_err \$P/resv_ahead_consumed \$P/resv_ahead_capped 2>/dev/null); echo DS \$(for p in dsig_flush dsig_gen0 dir_gen_slowraise dir_gen_pubraise dir_gen_fastraise dir_gen_engage dir_selfpub_kept dir_selfpub_refused; do cat \$P/\$p 2>/dev/null || echo x; done)" < /dev/null > "$3" 2>/dev/null
}
# run the probe on a node into <out>, bounded
probe() {  # <addr> <dev> <dir> <out>
    timeout "$ARM_S" "$SSH" "$1" "FSYNC=0 bash /src/mxfs/tests/create_cost_probe.sh $3 $2 $COUNT 0" < /dev/null > "$4" 2>&1
    echo "rc=$?" >> "$4"
}

declare -A WALL
measured=0
# <arm> <node letter> <probe out> <before> <after> [<peer before> <peer after>]
report() {
    local arm=$1 who=$2 out=$3 node=$A
    [ "$who" = B ] && node=$B
    local cost
    cost=$(grep -m1 '^COST ' "$out")
    if [ -z "$cost" ]; then
        echo "CCL arm=$arm node=$node count=$COUNT measured=0 $(grep -m1 '^rc=' "$out") -- no COST line: this arm measured nothing"
        WALL[$arm$who]=-
        return
    fi
    measured=$((measured + 1))
    local extra
    extra=$(python3 - "$4" "$5" "${6:-}" "${7:-}" "$COUNT" <<'EOF'
import sys
def rd(p):
    v = {}
    if not p:
        return None
    try:
        for line in open(p):
            f = line.split()
            if f and f[0] in ("BLK", "TCP", "log", "trans", "RA", "DS"):
                # a counter the module lacks reads x: None, so its field prints "-"
                v[f[0]] = [int(x) if x.lstrip("-").isdigit() else None for x in f[1:]]
    except OSError:
        return None
    return v
b, a, pb, pa, n = rd(sys.argv[1]), rd(sys.argv[2]), rd(sys.argv[3]), rd(sys.argv[4]), int(sys.argv[5])
out = []
def d(x, y, key, i):
    try:
        return "%.3f" % ((y[key][i] - x[key][i]) / n)
    except (KeyError, IndexError, TypeError):
        return "-"
# /proc/fs/mxfs/stat: log = writes blocks noiclogs force force_sleep; trans = sync async empty
out.append("log_writes_per=" + d(b, a, "log", 0))
out.append("log_forces_per=" + d(b, a, "log", 3))
out.append("trans_sync_per=" + d(b, a, "trans", 0))
# reserve-ahead (TCP only): RA = queued granted denied err consumed capped
out.append("ra_queued_per=" + d(b, a, "RA", 0))
out.append("ra_granted_per=" + d(b, a, "RA", 1))
out.append("ra_denied_per=" + d(b, a, "RA", 2))
out.append("ra_err_per=" + d(b, a, "RA", 3))
out.append("ra_consumed_per=" + d(b, a, "RA", 4))
out.append("ra_capped_per=" + d(b, a, "RA", 5))
def c(x, y, key, i):
    try:
        return "%d" % (y[key][i] - x[key][i])
    except (KeyError, IndexError, TypeError):
        return "-"
# DS = dsig_flush dsig_gen0 slowraise pubraise fastraise engage selfpub_kept selfpub_refused
out.append("ds_flush_per=" + d(b, a, "DS", 0))
out.append("ds_gen0_per=" + d(b, a, "DS", 1))
out.append("gen_slowraise=" + c(b, a, "DS", 2))
out.append("gen_pubraise=" + c(b, a, "DS", 3))
out.append("gen_fastraise=" + c(b, a, "DS", 4))
out.append("gen_engage=" + c(b, a, "DS", 5))
out.append("selfpub_kept=" + c(b, a, "DS", 6))
out.append("selfpub_refused=" + c(b, a, "DS", 7))
if pb is not None or pa is not None:
    out.append("peer_reads_per=" + d(pb, pa, "BLK", 0))
    out.append("peer_writes_per=" + d(pb, pa, "BLK", 1))
    out.append("peer_flushes_per=" + d(pb, pa, "BLK", 2))
    out.append("peer_tcp_out_per=" + d(pb, pa, "TCP", 0))
    out.append("peer_tcp_in_per=" + d(pb, pa, "TCP", 1))
print(" ".join(out))
EOF
)
    # the probe's COST fields, renamed where its name says less than it measures
    local fields
    fields=$(echo "$cost" | sed -e 's/^COST //' -e 's/create_ms_p50=/open_ms_p50=/' -e 's/ p90=/ open_ms_p90=/')
    echo "CCL arm=$arm node=$node $fields $extra"
    WALL[$arm$who]=$(echo "$cost" | sed -n 's/.*wall_ms_per=\([0-9.]*\).*/\1/p')
    grep '^STACK ' "$out" | sed "s/^/CCL_STACK arm=$arm node=$node /"
}

# arm 1: peer -- A creates, B mounted and idle
snap "$AA" "$DEVA" "$EV/peer_A_before.txt"; snap "$BA" "$DEVB" "$EV/peer_B_before.txt"
probe "$AA" "$DEVA" "$MNT/ccl_${stamp}_peer_A" "$EV/peer_A.probe"
snap "$AA" "$DEVA" "$EV/peer_A_after.txt"; snap "$BA" "$DEVB" "$EV/peer_B_after.txt"
report peer A "$EV/peer_A.probe" "$EV/peer_A_before.txt" "$EV/peer_A_after.txt" "$EV/peer_B_before.txt" "$EV/peer_B_after.txt"
# the graph root must be a traceable function of the loaded module: an unknown name leaves
# set_graph_function empty, and function_graph then traces every function in the kernel
roots=$(timeout 10 "$SSH" "$AA" "T=/sys/kernel/tracing; [ -d \$T/events ] || T=/sys/kernel/debug/tracing; grep -c -E '^xfs_create \[mxfs\]' \$T/available_filter_functions" < /dev/null 2>/dev/null | tr -dc 0-9)
echo "CCL_FTRACE_ROOT node=$A xfs_create_in_mxfs=${roots:-0}"
ftrace_arm() {  # <arm>
    if [ "${roots:-0}" -ge 1 ]; then
        timeout 70 tests/ftrace_create_probe.sh "$A" 50 10 xfs_create < /dev/null > "$EV/$1_A.ftrace" 2>&1
        echo "CCL_FTRACE arm=$1 node=$A rc=$? out=$EV/$1_A.ftrace $(grep -m1 '^CREATE_LOOP' "$EV/$1_A.ftrace")"
        # a probe cut off by its bound leaves the tracer on: every later create would be traced
        timeout 10 "$SSH" "$AA" "T=/sys/kernel/tracing; [ -d \$T/events ] || T=/sys/kernel/debug/tracing; echo 0 > \$T/tracing_on; echo nop > \$T/current_tracer; echo > \$T/set_graph_function; cat \$T/current_tracer" < /dev/null > "$EV/$1_A.ftrace_off" 2>&1
    else
        echo "CCL_FTRACE arm=$1 node=$A rc=- -- xfs_create is not a traceable function of the loaded module: not run"
    fi
}
ftrace_arm peer

# arm 2: both -- A and B each create in a directory of their own, at once
snap "$AA" "$DEVA" "$EV/both_A_before.txt"; snap "$BA" "$DEVB" "$EV/both_B_before.txt"
probe "$AA" "$DEVA" "$MNT/ccl_${stamp}_both_A" "$EV/both_A.probe" &
probe "$BA" "$DEVB" "$MNT/ccl_${stamp}_both_B" "$EV/both_B.probe" &
wait
snap "$AA" "$DEVA" "$EV/both_A_after.txt"; snap "$BA" "$DEVB" "$EV/both_B_after.txt"
report both A "$EV/both_A.probe" "$EV/both_A_before.txt" "$EV/both_A_after.txt"
report both B "$EV/both_B.probe" "$EV/both_B_before.txt" "$EV/both_B_after.txt"

# arm 3: alone -- B unmounted, A creates
t0=$(date +%s%N)
timeout 60 "$SSH" "$BA" "timeout 55 umount $MNT" < /dev/null > "$EV/umount_B.out" 2>&1
urc=$?
echo "CCL_UMOUNT node=$B rc=$urc ms=$(( ($(date +%s%N) - t0) / 1000000 ))"
if [ "$urc" = 0 ]; then
    snap "$AA" "$DEVA" "$EV/alone_A_before.txt"
    probe "$AA" "$DEVA" "$MNT/ccl_${stamp}_alone_A" "$EV/alone_A.probe"
    snap "$AA" "$DEVA" "$EV/alone_A_after.txt"
    report alone A "$EV/alone_A.probe" "$EV/alone_A_before.txt" "$EV/alone_A_after.txt"
    ftrace_arm alone
else
    echo "CCL arm=alone node=$A count=$COUNT measured=0 -- $B's unmount failed (rc=$urc): this arm did not run"
    WALL[aloneA]=-
fi

# each node's kernel log since the mark, and its fault lines
fa=-; fb=-
for n in A B; do
    addr=$AA; node=$A; [ "$n" = B ] && { addr=$BA; node=$B; }
    timeout 40 "$SSH" "$addr" "dmesg | sed -n \"/$MARK/,\\\$p\"" < /dev/null > "$EV/dmesg_$node.txt" 2>/dev/null
    if grep -aq "$MARK" "$EV/dmesg_$node.txt"; then
        f=$(grep -acE 'BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory|Shutting down filesystem|stack guard page' "$EV/dmesg_$node.txt")
    else
        f=nolog
    fi
    if [ "$n" = A ]; then fa=$f; else fb=$f; fi
done
echo "CCL_FAULTS A=$fa B=$fb"
case "$fa$fb" in *[!0-9]*) faults=unread ;; *) faults=$((fa + fb)) ;; esac
echo "CCL_LAP config=$CONFIG group=$GROUP prep_rc=$prep_rc peer_ms=${WALL[peerA]:--} both_ms_a=${WALL[bothA]:--} both_ms_b=${WALL[bothB]:--} alone_ms=${WALL[aloneA]:--} measured=$measured faults=$faults evidence=$EV $(date -u +%FT%TZ)"
[ "$measured" = 4 ] && [ "$urc" = 0 ] || exit 4
exit 0
