#!/bin/bash
# Metadata workloads of the comparison benchmark (bench/README.md, "Workloads").
# Runs on clyde; node 1 drives mdtest under MPI.  (md-samename, pass/fail, is an integrity
# workload: integrity/wl/samename.sh.)
#
#   wl/md.sh <workload> <outdir> <mnt> <node>...
#
# workload: md-private | md-shared
# Needs CB_SSH, CB_NODE_IPS and CB_NODE_CB from the driver.

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@"); N=${#NODES[@]}; NODE1=${NODES[0]}
: "${CB_SSH:?}" "${CB_NODE_IPS:?}" "${CB_NODE_CB:?}"
STONEWALL_S=60
# Per rank.  A filesystem fast enough to reach it in the stonewall's 60 s creates exactly this
# many; a slower one stops at the stonewall.  It is sized so the files' inodes fit well inside
# the guest's memory: at 2,000,000 they just about filled a 4 GiB guest, and stat's rate then
# depended on how many were reclaimed during it (22% between two runs on XFS).
ITEMS=1000000
# The node-side bound sits inside the driver's (CB_BOUND), so the remote
# work is stopped on the node, not just the ssh client here.
NB=$(( ${CB_BOUND:-900} - 90 ))

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
fail() { echo "CMPBENCH_MD_FAIL: $*"; exit 1; }

ips_csv=$(echo $CB_NODE_IPS | tr ' ' ',')
# Each workload works in a fresh directory of its own; what it leaves is not
# removed in the measured window (a clustered rm -rf of millions of files can
# outlast any workload) and goes with the filesystem at the next mkfs.
base="$MNT/cmpbench/$WL.$(basename "$(dirname "$OUT")").$(basename "$OUT")"
on 120 "$NODE1" "mkdir -p $base && sync" >/dev/null || fail "cannot create $base"

case "$WL" in
md-private|md-shared)
    if [ "$N" -gt 1 ]; then
        pub=$(on 60 "$NODE1" "bash $CB_NODE_CB/node/md_mpi.sh keys" | awk '/^PUBKEY /{print $2}')
        [ -n "$pub" ] || fail "mpi key on $NODE1"
        for n in "${NODES[@]}"; do
            on 60 "$n" "bash $CB_NODE_CB/node/md_mpi.sh trust $pub" | grep -q TRUST_OK || fail "mpi trust on $n"
        done
    fi
    # -Y: each phase ends with a sync, timed with it.  Without it a phase stops the clock with
    # its metadata still unwritten and the next phase pays for it: on XFS with a 4 GiB guest,
    # unlink varied 7.2% between two runs, by how much of create's writeback it inherited.
    # -v prints each rank's item count when the 60 s stonewall expired and the stonewall's
    # time: the create rate (report.py) is what every rank made in it.
    # --saveRankPerformanceDetails writes each rank's own time per phase, so a phase whose ranks
    # finished apart shows it.  Before each phase, and once after mdtest, every node records
    # what its filesystem has done so far (node/mdsnap.sh; bench/cmpbench/mdphase.py reads the
    # differences).  mdtest runs its before-phase command outside the phase's time; its
    # after-phase one would run inside it, so there is none.
    rcsv=/tmp/cmpbench_mdtest_ranks.csv
    snap="bash $CB_NODE_CB/node/mdsnap.sh"
    for n in "${NODES[@]}"; do on 60 "$n" "$snap show" > /dev/null; done
    args="-v -F -C -r -P -Y -n $ITEMS -W $STONEWALL_S -d $base --saveRankPerformanceDetails=$rcsv"
    args="$args '--run-cmd-before-phase=$snap pre $base'"
    # md-private stats each rank's own files.  md-shared does not: in one shared directory a
    # rank's stat of its own files stays on its node (on GFS2 one DLM request per node in the
    # whole phase) and lasted under a second, a local cache figure md-private already measures.
    [ "$WL" = md-private ] && args="$args -T -u"
    on $((NB + 30)) "$NODE1" "timeout -k 10 $NB bash $CB_NODE_CB/node/md_mpi.sh run $ips_csv $args" > "$OUT/mdtest.txt"
    rc=$?
    on 60 "$NODE1" "cat $rcsv && rm -f $rcsv" > "$OUT/ranks.csv"
    for n in "${NODES[@]}"; do on 60 "$n" "$snap end $base; $snap show" > "$OUT/mdsnap.$n"; done
    [ "$rc" = 124 ] && { echo "MDTEST_DNF node bound ${NB}s"; exit 124; }
    grep -q "SUMMARY rate" "$OUT/mdtest.txt" || fail "mdtest produced no summary (rc=$rc): $(tail -5 "$OUT/mdtest.txt" | tr '\n' ' ')"
    exit $rc ;;
*) fail "unknown workload $WL" ;;
esac
