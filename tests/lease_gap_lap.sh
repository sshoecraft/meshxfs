#!/bin/bash
# tests/lease_gap_lap.sh <configuration> <group> [row]
#
# Measures the gaps between the lease beacons of a loaded cluster with no fault: each node of the
# TCP lock manager sends one over UDP every 500 ms (dlm/lease.c), and the ruling on a lock-network
# partition (docs/rulings/silent-peer-death-under-the-stall-limit.md, "A lock-network partition
# with both disk heartbeats live") makes the longest gap a LIVE peer shows under load the input to
# any shorter partition timer: the 40 s reconnect grace and the 19-25 s TCP takes to drop a
# connection cannot be cut below it without fencing live nodes.  Nothing had measured it.
# For D-SILENT-PEER-DEATH-TAKES-35S-TO-DETECT-SO-SURVIVORS-STALL-OVER-30S.
#
# A fresh prep of <group> at <configuration>, a mark in every node's kernel log, the <row>
# (default sustained_io, the load under which this host's guests were measured stalling) with
# every node's kernel log kept by run.sh, then every node unmounted at once, which prints each
# node's P-LEASE-TX-GAP-SUMMARY and one P-LEASE-RX-GAP-SUMMARY per peer (dlm/lease.c,
# MXFS_LEASE_GAP_LOG_MS in dlm/lease.h).  Each node's kernel log from the mark on is saved to
# /mxfs/evidence/lease_gap/<stamp>_<config>_<group>/kmsg_<node>.txt.gz and read for:
#   LGAP <node> rx_summaries=<n of N-1 peers> rx_beacons=<summed> rx_max_ms=<largest over peers>
#        rx_hist_s=<summed [<1 1-2 2-4 4-8 8-16 >=16]> rx_gap_lines=<P-LEASE-RX-GAP lines>
#        rx_line_max_ms=<largest of them> tx_beacons=<n> tx_max_ms=<n> tx_hist_s=<...>
#        tx_gap_lines=<n> tx_line_max_ms=<n> umount_rc=<n> umount_ms=<n>
#   LGAP_LAP config= group= row= prep_rc= row_rc= nodes= measured=<nodes with a TX summary>
#        umount_fail=<n> worst_rx_ms=<largest rx_max_ms> worst_tx_ms=<largest tx_max_ms> evidence=<dir>
# The summaries cover the lease's whole life (the prep's mount, the row, the unmount); the gap
# lines print during it, at MXFS_LEASE_GAP_LOG_MS (1.5 s) or more, at most 400 a module load.
# A node with no TX summary measured nothing (the build lacks the instrument, or its lease did not
# stop before its log was read): its LGAP line says measured=0 and it never reads as a zero gap.
#
# Exit: the row's rc; 3 when the prep failed (no row ran); 4 when a node's unmount failed or no
# node measured anything; 2 on a usage error.
#
# Bound for a lap queue line (derived): run.sh's prep_cluster budget 300 s + the row's budget
# (sustained_io 136 s, tests/suite/manifest) + two run.sh invocations' preflight, markers, record
# and kept kernel logs ~60 s (tests/hb_withdraw_verify_lap.sh's, measured) + the unmount 60 s (a
# lone member's unmount takes 1-2.3 s, tests/criteria/TIMEOUT_BUDGETS.md; 60 s is a hang) + the
# marks, the followers and the log pulls 10 + 15 + 30 s = 606 s.
set -u
CONFIG=${1:-}
GROUP=${2:-}
ROW=${3:-sustained_io}
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "LGAP_LAP_FAIL usage: $0 <configuration> <group> [row]"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
nodes=$(tools/mxfs_lab.sh group "$GROUP") || { echo "LGAP_LAP_FAIL group $GROUP has no nodes"; exit 2; }
[ -n "$nodes" ] || { echo "LGAP_LAP_FAIL group $GROUP has no nodes"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/lease_gap/${stamp}_${CONFIG//\//-}_${GROUP}"
mkdir -p "$EV" || { echo "LGAP_LAP_FAIL cannot make $EV"; exit 2; }
MARK="LGAP-MARK-$stamp"
echo "LGAP_LAP_START config=$CONFIG group=$GROUP row=$ROW evidence=$EV $(date -u +%FT%TZ)"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null
prep_rc=$?
row_rc=-
if [ "$prep_rc" != 0 ]; then
    echo "LGAP_LAP config=$CONFIG group=$GROUP row=$ROW prep_rc=$prep_rc row_rc=- nodes=0 measured=0 umount_fail=0 worst_rx_ms=- worst_tx_ms=- evidence=$EV $(date -u +%FT%TZ)"
    exit 3
fi

# Each node's kernel log is followed from here to the end of the lap, into a file on the node: the
# lap used to read dmesg after the unmount, and a node whose ring buffer wrapped during the row no
# longer held the mark, so it kept nothing (lapq_lgm2: the first node of both dir_reuse_coherency
# laps, test7 and test3, empty logs, while their summaries had printed).  dd, not cat: a reader
# that falls behind the ring reads EPIPE once and goes on from the oldest record, which ends cat.
KL=/root/lgap.$stamp.kmsg
for n in $nodes; do
    a=$(tools/mxfs_lab.sh addr "$n")
    timeout 15 tools/mxfs_sshpass.sh "$a" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec dd if=/dev/kmsg of=$KL bs=8192 conv=noerror status=none' > /dev/null 2>&1 < /dev/null & echo started" < /dev/null > "$EV/follow_$n.out" 2>&1 &
done
wait
sleep 1
# the mark: everything from here on is this lap's row and unmount
for n in $nodes; do
    a=$(tools/mxfs_lab.sh addr "$n")
    timeout 10 tools/mxfs_sshpass.sh "$a" "echo '$MARK' > /dev/kmsg" < /dev/null > "$EV/mark_$n.out" 2>&1 &
done
wait

MXFS_KEEP_ARTIFACTS=1 ./run.sh "$CONFIG" --group "$GROUP" "$ROW" < /dev/null
row_rc=$?

# every node unmounted at once (prep's teardown shape), each bounded, each with its own rc and wall
for n in $nodes; do
    a=$(tools/mxfs_lab.sh addr "$n")
    (
        t0=$(date +%s%N)
        timeout 60 tools/mxfs_sshpass.sh "$a" "timeout 55 umount $MNT" < /dev/null > "$EV/umount_$n.out" 2>&1
        rc=$?
        echo "$rc $(( ($(date +%s%N) - t0) / 1000000 ))" > "$EV/umount_$n.rc"
    ) &
done
wait

sleep 1
for n in $nodes; do
    a=$(tools/mxfs_lab.sh addr "$n")
    ( timeout 30 tools/mxfs_sshpass.sh "$a" "kill \$(cat $KL.pid) 2>/dev/null; awk -v m='$MARK' 'index(\$0, m) {keep = 1} keep' $KL; rm -f $KL $KL.pid" < /dev/null 2>/dev/null \
        | gzip -1 > "$EV/kmsg_$n.txt.gz" ) &
done
wait

measured=0; ufail=0; worst_rx=-1; worst_tx=-1; count=0
for n in $nodes; do
    count=$((count + 1))
    read -r urc ums < "$EV/umount_$n.rc" 2>/dev/null || { urc=-; ums=-; }
    [ "$urc" = 0 ] || ufail=$((ufail + 1))
    # A row that unmounts and mounts again (or reloads the module) gives a node more than one
    # lease life, each ending in its own summaries: every life is summed, its longest gap kept,
    # and lives= says how many TX summaries there were.  rx_summaries counts distinct peers.
    line=$(python3 - "$EV/kmsg_$n.txt.gz" <<'EOF'
import gzip, re, sys
rx = {}; tx = []; rxl = []; txl = []
num = lambda pat, s: int(re.search(pat, s).group(1)) if re.search(pat, s) else None
hist_of = lambda s: [int(x) for x in re.findall(r"(?:<1|1-2|2-4|4-8|8-16|>=16):(\d+)", s)]
with gzip.open(sys.argv[1], "rt", errors="replace") as f:
    for line in f:
        if "P-LEASE-RX-GAP-SUMMARY" in line:
            rx.setdefault(num(r"\bnode (\d+)", line), []).append(
                (num(r"beacons=(\d+)", line), num(r"max_gap_ms=(\d+)", line), hist_of(line)))
        elif "P-LEASE-TX-GAP-SUMMARY" in line:
            tx.append((num(r"beacons=(\d+)", line), num(r"max_gap_ms=(\d+)", line), hist_of(line)))
        elif "P-LEASE-RX-GAP " in line:
            rxl.append(num(r"gap_ms=(\d+)", line) or 0)
        elif "P-LEASE-TX-GAP " in line:
            txl.append(num(r"gap_ms=(\d+)", line) or 0)
def summed(lives):
    hist = [0] * 6
    for b, m, h in lives:
        for i, v in enumerate(h[:6]):
            hist[i] += v
    return (sum(b or 0 for b, m, h in lives), max((m or 0 for b, m, h in lives), default=-1), hist)
rx_lives = [life for lives in rx.values() for life in lives]
rx_beacons, rx_max, rx_hist = summed(rx_lives) if rx_lives else (0, -1, [0] * 6)
out = [f"rx_summaries={len(rx)}", f"rx_beacons={rx_beacons}", f"rx_max_ms={rx_max}",
       "rx_hist_s=[" + " ".join(map(str, rx_hist)) + "]", f"rx_gap_lines={len(rxl)}",
       f"rx_line_max_ms={max(rxl) if rxl else '-'}"]
if tx:
    tx_beacons, tx_max, tx_hist = summed(tx)
    out += [f"tx_beacons={tx_beacons}", f"tx_max_ms={tx_max}", "tx_hist_s=[" + " ".join(map(str, tx_hist)) + "]"]
else:
    out += ["tx_beacons=-", "tx_max_ms=-", "tx_hist_s=-"]
out += [f"tx_gap_lines={len(txl)}", f"tx_line_max_ms={max(txl) if txl else '-'}", f"lives={len(tx)}"]
print(" ".join(out))
EOF
)
    echo "LGAP $n $line umount_rc=$urc umount_ms=$ums"
    case "$line" in
        *"tx_max_ms=-"*) ;;
        *)  measured=$((measured + 1))
            t=$(echo "$line" | sed -n 's/.*tx_max_ms=\([0-9]*\).*/\1/p')
            [ -n "$t" ] && [ "$t" -gt "$worst_tx" ] && worst_tx=$t ;;
    esac
    r=$(echo "$line" | sed -n 's/.*rx_max_ms=\([0-9-]*\).*/\1/p')
    [ -n "$r" ] && [ "$r" != "-1" ] && [ "$r" -gt "$worst_rx" ] && worst_rx=$r
done
echo "LGAP_LAP config=$CONFIG group=$GROUP row=$ROW prep_rc=$prep_rc row_rc=$row_rc nodes=$count measured=$measured umount_fail=$ufail worst_rx_ms=$worst_rx worst_tx_ms=$worst_tx evidence=$EV $(date -u +%FT%TZ)"
[ "$ufail" = 0 ] && [ "$measured" -gt 0 ] || exit 4
exit "$row_rc"
