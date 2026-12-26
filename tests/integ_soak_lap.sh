#!/bin/bash
# tests/integ_soak_lap.sh <configuration>
#
# The integrity suite's integ-soak (integrity/wl/integ.sh, unchanged) on a rig lane's pool pair instead of
# a cmpbench row.  integrity/suite.sh's VM tracks take clyde's rig lock exclusive (harness/row.sh: no rig
# run may be running), so while lap queues hold 2-node lanes on the pool no integ-soak row can start; this
# lap runs the same workload, the same verifier and the same stall limit on the lane's own two nodes, on a
# fresh prep of <configuration>, beside the other lanes.
#
# What integ-soak does (integ.sh's header): INTEG_SOAK_S (default 1800) of contention on both nodes at
# once: temp files renamed over 64 shared names, shared names unlinked, read and listed; and a counter
# file behind a POSIX lock (lockf LOCK_EX), O_DIRECT read, incremented, fsynced, every value written
# logged ("INC <v>" in each node's ledger, soak.<node>).  Every value must be written exactly once (a
# duplicate is a lost update: two nodes held the 'exclusive' lock at once), every shared name must hold a
# file renamed there, no operation may take longer than data/release_policy.json's stall limit.
#
# Its two nodes are the VM pool's: a lap queue with '#@pool 2' (tests/lap_queue.sh) hands them over in
# MXFS_POOL_NODES.  integ.sh reaches them through tools/mxfs_sshpass.sh, and runs integrity/node/stampio.py
# from the rig tree every node mounts at /src/mxfs.
#
# Lines it prints:
#   SOAK_DEVICES A: ... B: ...        each node's mount source, srcversion, cluster_flock, cluster_plock as
#                                     loaded, and its P-PLOCK-READY/UNAVAILABLE line
#   SOAK_COUNTER incs=<n> distinct=<n> written_twice_or_more=<n> max=<n> gaps=<n> verdict=PASS|FAIL
#                                     read here from both ledgers, independent of verify-soak: PASS when
#                                     every value 1..max is written exactly once
#   SOAK_INTEG <line>                 integ.sh's own INTEG lines (per node and per verifying reader)
#   SOAK_KMSG node=<n> hits=<n>       kernel-log lines between the start and end marks matching the
#                                     integrity patterns.  The log comes from a /dev/kmsg follower started
#                                     before the start mark, never from dmesg at the end: a 1800 s soak
#                                     wraps the guest's ring (lapq_smf1 laps 6, 8, 10: dmesg held no start
#                                     mark, so every capture was empty and hits=0 measured nothing)
#   SOAK_CHK rc=<n>                   the cold chk_mxfs -n of A's device after both clean unmounts, as
#                                     the integrity suite's row runs it (check.log)
#   RESULT: PASS ...                  integ.sh exit 0, SOAK_COUNTER PASS, no kernel-log hit, chk rc 0
#   RESULT: FAIL ...                  anything else that measured; the failing parts are named
#   RESULT: INVALID <why>             the lap could not measure (prep failed, a node had no mount, no
#                                     kernel-log follower, a kernel log without both marks)
# Exit: 0 PASS, 1 FAIL, 3 the prep failed, 4 INVALID, 2 usage.
#
# Bound for a lap queue line (derived): run.sh's prep_cluster budget 300 s; followers, devices and marks
# 2 x 10 s; integ-soak's own bound, integrity/suite.sh wl_bound: INTEG_SOAK_S + 240 = 2040 s at the
# default; the host-side ledger read 20 s; two kernel-log pulls (end mark, follower stop, copy of a log the
# size of a 1800 s soak's) 2 x 60 s; two unmounts 2 x 40 s; the cold check 130 s.
# 300 + 20 + 2040 + 20 + 120 + 80 + 130 = 2710 s at INTEG_SOAK_S=1800.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration> (its two nodes are the pool's, MXFS_POOL_NODES)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
eval "$(python3 tools/configuration.py shell "$CONFIG")" || { echo "RESULT: INVALID not a configuration: $CONFIG"; exit 2; }
[ "$CFG_NODES" = 2 ] || { echo "RESULT: INVALID $CONFIG is not a 2-node configuration"; exit 2; }
SOAK_S=${INTEG_SOAK_S:-1800}
case $SOAK_S in ''|*[!0-9]*|0) echo "RESULT: INVALID INTEG_SOAK_S must be a positive whole number of seconds: $SOAK_S"; exit 2 ;; esac
WL_BOUND=$((SOAK_S + 240))
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/integ_soak/${stamp}_${CONFIG//\//-}_${A}-${B}"
OUT="$EV/integ-soak/r1"
mkdir -p "$OUT" || { echo "RESULT: INVALID cannot make $OUT"; exit 2; }
MARK="SOAKLAP-$stamp-$$"
KL=/root/soaklap_$stamp.kmsg
# integrity/harness/row.sh's KPAT, the MXFS-relevant part, and its information-only exclusions
KPAT='Shutting down filesystem|withdraw|Internal error|BUG:|Oops|blocked for more than|hung_task|Corruption detected|Corruption of in-memory|corruption detected|I/O error|soft lockup|WARNING: CPU'
KPAT_INFO='P-LEASE-WITHDRAWN-RENEWAL|P-SHUTDOWN-JOINS'
echo "SOAK_LAP_START config=$CONFIG A=$A B=$B soak_s=$SOAK_S evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    rcmd "$addr" 10 "$EV/dev_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo SOAK_FOLLOW pid=\$(cat $KL.pid 2>/dev/null); echo SOAK_DEV=\$(findmnt -n -o SOURCE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion) cluster_flock=\$(cat /sys/module/mxfs/parameters/cluster_flock 2>/dev/null || echo absent) cluster_plock=\$(cat /sys/module/mxfs/parameters/cluster_plock 2>/dev/null || echo absent); dmesg | grep -a -E 'P-PLOCK-(READY|UNAVAILABLE)' | tail -1 | sed 's/^/SOAK_PLOCK_STATE /'; echo 0 > /sys/module/mxfs/parameters/skip_dblfree_count 2>/dev/null; echo '$MARK' > /dev/kmsg"
done
echo "SOAK_DEVICES A: $(grep -a '^SOAK_' "$EV/dev_A.txt" | tr '\n' ' ') B: $(grep -a '^SOAK_' "$EV/dev_B.txt" | tr '\n' ' ')"
grep -aq '^SOAK_DEV=/' "$EV/dev_A.txt" && grep -aq '^SOAK_DEV=/' "$EV/dev_B.txt" || { echo "RESULT: INVALID a node had no mount after the prep"; exit 4; }
for n in A B; do
    grep -aq '^SOAK_FOLLOW pid=[0-9]' "$EV/dev_$n.txt" || { echo "RESULT: INVALID no kernel-log follower on $n: $(grep -a '^SOAK_FOLLOW' "$EV/dev_$n.txt")"; exit 4; }
done
DEV=$(grep -a -o '^SOAK_DEV=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)

# integ.sh as harness/row.sh runs it: <wl> <out> <mnt> <nodes...>, its bound in CB_BOUND
CB_SSH="$PWD/$SSH" CB_NODE_CB=/src/mxfs/integrity CB_NODE_H=/src/mxfs/harness CB_BOUND=$WL_BOUND \
    INTEG_SOAK_S=$SOAK_S timeout "$WL_BOUND" integrity/wl/integ.sh integ-soak "$OUT" "$MNT" "$AA" "$BA" > "$OUT/workload.log" 2>&1
wl_rc=$?
echo "SOAK_WORKLOAD rc=$wl_rc log=$OUT/workload.log"
grep -a -E '^(INTEG |SOAK |DNF |CMPBENCH_INTEG_FAIL|soak on )' "$OUT/workload.log" | sed 's/^/SOAK_INTEG /'

# the counter's property, from both ledgers, independent of verify-soak
counter=$(timeout 20 python3 - "$OUT/soak.$AA" "$OUT/soak.$BA" <<'EOF'
import sys
c = {}
for p in sys.argv[1:]:
    try:
        f = open(p, errors="replace")
    except OSError:
        print("incs=0 distinct=0 written_twice_or_more=0 max=0 gaps=0 verdict=FAIL missing_ledger=%s" % p)
        sys.exit(0)
    for line in f:
        w = line.split()
        if len(w) == 2 and w[0] == "INC":
            try:
                v = int(w[1])
            except ValueError:
                continue
            c[v] = c.get(v, 0) + 1
n = sum(c.values())
dup = sum(1 for k in c.values() if k > 1)
mx = max(c, default=0)
gaps = sum(1 for v in range(1, mx + 1) if v not in c)
ok = n > 0 and dup == 0 and gaps == 0
print("incs=%d distinct=%d written_twice_or_more=%d max=%d gaps=%d verdict=%s" % (n, len(c), dup, mx, gaps, "PASS" if ok else "FAIL"))
EOF
)
echo "SOAK_COUNTER ${counter:-verdict=FAIL no_read}"

hits=0
unread=""
for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    rcmd "$addr" 60 "$EV/kmsg_$n.txt" "echo '$MARK-END' > /dev/kmsg; sleep 1; kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid"
    grep -aq "$MARK\$" "$EV/kmsg_$n.txt" && grep -aq "$MARK-END" "$EV/kmsg_$n.txt" || unread="$unread $n"
    h=$(grep -a -E "$KPAT" "$EV/kmsg_$n.txt" | grep -a -v -E "$KPAT_INFO" | grep -a -vc 'no corruption')
    echo "SOAK_KMSG node=$n hits=$h"
    grep -a -E "$KPAT" "$EV/kmsg_$n.txt" | grep -a -v -E "$KPAT_INFO" | grep -a -v 'no corruption' | head -5 | sed 's/^/    /'
    hits=$((hits + h))
    # D-2CAW-SOAK-FREE-FROM-A-STALE-EXTENT-MAP-SKIPPED-ONLY-BECAUSE-STILL-FREE: frees the stale-map
    # guard skipped (a free from an extent map the node should not hold).  Reported, not graded:
    # the counter (reset at the start) covers lines the ring lost; the lines name the freeing inode.
    rcmd "$addr" 10 "$EV/skipdbl_$n.txt" "echo SKIP_CTR=\$(cat /sys/module/mxfs/parameters/skip_dblfree_count 2>/dev/null || echo absent)"
    echo "SOAK_SKIP_DBLFREE node=$n $(grep -a '^SKIP_CTR=' "$EV/skipdbl_$n.txt" || echo 'SKIP_CTR=no_read') lines=$(grep -a -c 'P3-SKIP-DBLFREE ' "$EV/kmsg_$n.txt")"
    grep -a 'P3-SKIP-DBLFREE' "$EV/kmsg_$n.txt" | head -6 | sed 's/^/    /'
done
for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    rcmd "$addr" 40 "$EV/umount_$n.txt" "timeout 35 umount $MNT; echo SOAK_UMOUNT rc=\$?"
    echo "SOAK_UMOUNT node=$n $(grep -a '^SOAK_UMOUNT' "$EV/umount_$n.txt" || echo 'no line')"
done
chk_rc=none
if grep -aq '^SOAK_UMOUNT rc=0' "$EV/umount_A.txt" && grep -aq '^SOAK_UMOUNT rc=0' "$EV/umount_B.txt" && [ -n "$DEV" ]; then
    rcmd "$AA" 130 "$EV/chk.txt" "timeout 120 /src/mxfs/tools/chk_mxfs -n $DEV; echo SOAK_CHK_RC=\$?"
    chk_rc=$(grep -a -o '^SOAK_CHK_RC=[0-9]*' "$EV/chk.txt" | cut -d= -f2)
fi
echo "SOAK_CHK $DEV on A rc=${chk_rc:-none} $(grep -a 'ERROR\|clean' "$EV/chk.txt" 2>/dev/null | head -2 | tr '\n' ' ' | cut -c1-200)"

[ -z "$unread" ] || { echo "RESULT: INVALID a kernel log without both marks:$unread (evidence=$EV)"; exit 4; }
why=""
[ "$wl_rc" = 0 ] || why="$why workload_rc=$wl_rc"
case $counter in *verdict=PASS*) ;; *) why="$why counter" ;; esac
[ "$hits" = 0 ] || why="$why kmsg_hits=$hits"
[ "${chk_rc:-none}" = 0 ] || why="$why chk_rc=${chk_rc:-none}"
if [ -z "$why" ]; then
    echo "RESULT: PASS integ-soak config=$CONFIG $counter evidence=$EV"
    exit 0
fi
echo "RESULT: FAIL${why} config=$CONFIG $counter evidence=$EV"
exit 1
