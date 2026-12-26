#!/bin/bash
# tests/hb_withdraw_verify_lap.sh <ctrl|fix> <configuration> <group>
#
# One lap of the whole-record verification of
# D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132: a fresh prep of
# <group> at <configuration> with the record's five heartbeat switches given at insmod, the
# sustained_io row (1 MiB O_DIRECT QD32 sequential write then read, 60 s each, every node
# behind barriers) with every node's kernel log kept, then one HWVN line per node reading the
# switches back from the module that ran the row.
#
# Each switch is the same-build control of one part of the fix, so 'ctrl' (all 0) is the
# heartbeat and lease behaviour of the 0.90.132 release that withdrew both nodes, and 'fix'
# (all 1) is the tree's default:
#   dl_hb_table_read           the monitor reads the heartbeat table in one command per pass
#                              (0: 63 serial single-slot reads between two beats)
#   dl_fence_sweep_table_read  the fence-retry sweep reads the table once (0: one locked read
#                              per slot)
#   dl_sweep_table_unlocked    the sweep's table read holds no disklock context lock (0: held
#                              across the read)
#   dl_hb_slot_reads           the monitor reads each other slot with its own command, all at
#                              once, so no read overlaps two nodes' beats (0: one table read)
#   dl_auth_suspend            a lease deadline suspends the mount until a beat lands (0: the
#                              authority closes and the mount withdraws)
# With dl_hb_table_read=0 the monitor takes the single-slot reads whatever dl_hb_slot_reads
# says (dlm/disklock.c, the MONITOR pass); the control sets both to 0 so its HWVN line says
# exactly what ran.
#
# The switches go in MXFS_EXTRA_MODARGS (a variant: part of the prep's identity), exported so
# the row's own run.sh invocation sees the same variant its prep was made with.
#
# Prints 'HWVN <node> <table_read> <fence_sweep_table_read> <sweep_unlocked> <slot_reads>
# <auth_suspend> <slot_reads_n>' per node (tests/sweep_lock_ab_grade.py reads them) and
# 'HWV_LAP arm=<arm> config=<c> group=<g> prep_rc=<n> row_rc=<n>'.  Exits with the row's
# rc; 3 when the prep failed (no row ran); 2 on a usage error.
#
# Bound for a lap queue line: run.sh's prep_cluster budget 300 s + sustained_io's 136 s +
# two invocations' preflight, markers, record and kept kernel logs ~60 s (lapq_hsb1's 500 s
# lines, measured 255 s a lap) + up to 60 s more for a prep whose teardown has to power-cycle
# nodes a control lap left withdrawn = 560 s; the readback runs inside the rest (at most
# 15 s per node, in practice under 1 s each).
set -u
ARM=${1:-}
CONFIG=${2:-}
GROUP=${3:-}
case "$ARM" in
    ctrl) v=0 ;;
    fix)  v=1 ;;
    *) echo "HWV_LAP_FAIL usage: $0 ctrl|fix <configuration> <group>"; exit 2 ;;
esac
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "HWV_LAP_FAIL usage: $0 ctrl|fix <configuration> <group>"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
nodes=$(tools/mxfs_lab.sh group "$GROUP") || { echo "HWV_LAP_FAIL group $GROUP has no nodes"; exit 2; }
[ -n "$nodes" ] || { echo "HWV_LAP_FAIL group $GROUP has no nodes"; exit 2; }

export MXFS_EXTRA_MODARGS="dl_hb_table_read=$v dl_fence_sweep_table_read=$v dl_sweep_table_unlocked=$v dl_hb_slot_reads=$v dl_auth_suspend=$v"
echo "HWV_LAP_START arm=$ARM config=$CONFIG group=$GROUP modargs=[$MXFS_EXTRA_MODARGS] $(date -u +%FT%TZ)"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null
prep_rc=$?
row_rc=-
if [ "$prep_rc" = 0 ]; then
    MXFS_KEEP_ARTIFACTS=1 ./run.sh "$CONFIG" --group "$GROUP" sustained_io < /dev/null
    row_rc=$?
fi

P=/sys/module/mxfs/parameters
for n in $nodes; do
    a=$(tools/mxfs_lab.sh addr "$n")
    echo "HWVN $n $(timeout 15 tools/mxfs_sshpass.sh "$a" cat $P/dl_hb_table_read $P/dl_fence_sweep_table_read $P/dl_sweep_table_unlocked $P/dl_hb_slot_reads $P/dl_auth_suspend $P/dl_hb_slot_reads_n < /dev/null 2>&1 | tr '\n' ' ')"
done
echo "HWV_LAP arm=$ARM config=$CONFIG group=$GROUP prep_rc=$prep_rc row_rc=$row_rc $(date -u +%FT%TZ)"
[ "$prep_rc" = 0 ] || exit 3
exit "$row_rc"
