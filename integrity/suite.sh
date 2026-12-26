#!/bin/bash
# The integrity suite's driver (integrity/README.md).  Runs on clyde.  One invocation is one track,
# one filesystem row and one node count, run exactly as a benchmark row is (harness/row.sh: the
# same tracks, locks, bring-up, fresh filesystem per run, fsck and kernel-log gate), with the
# integrity workloads instead of the speed ones.  Every workload is pass/fail: what it checks is
# whether data written is the data read back, by whichever node, through whatever the workload
# does to the cluster; it reports no speed.  Results go under
# $INTEGRITY_STATE/results/<track>/<row>/<N>n/<stamp>/ (harness/state.sh: the XDG state
# directory, ~/.local/state/mxfs/integrity, never the source tree).
#
#   integrity/suite.sh <track> <row> <N> [workload...]
#
# tracks:    as bench/cmpbench/cmpbench.sh (v-sata, p-drbd, p-qnap, p-scst)
# rows:      xfs mxfs-caw mxfs-tcp gfs2 ocfs2 cetrafs   (xfs on one node only)
# workloads: md-samename integrity devtree integ-ledger integ-overlap integ-raw integ-churn
#            integ-samefile integ-reflink integ-soak integ-stall integ-vmlife integ-powercut
#            integ-partition (integ-vmlife the pair tracks only; integ-stall, -powercut, -partition
#            the VM tracks only)
#            (default: all of them, power cut and partition last; xfs skips the shared ones)
#
# Env:
#   INTEGRITY_RESULTS=<dir>  where this invocation's rows go (default $INTEGRITY_STATE/results)
#   CMPBENCH_INTEG_SEED=<n>  the seed of stampio's choices and of the power-cut and partition
#                            moments (default 1): a failing run replays exactly
#   CMPBENCH_POWERCUTS=<n>   integ-powercut's cycles (default 5)
#   INTEG_SOAK_S=<s>         integ-soak's duration (default 1800); its bound follows it
#   INTEG_VMLIFE_REBOOT=1    integ-vmlife also reboots each pve host in turn (off by default)
#   CMPBENCH_MXFS_RELEASE=<v> the MeshXFS package the rows require (default: the tree's VERSION, the
#                            release candidate; the benchmark's own default is harness/row.sh's)
#   CMPBENCH_PLATFORM=rig    run on the pool's rig VMs, booted fresh, with the release package
#                            installed for the row (harness/row.sh): the suite's 16-node rows, past
#                            the 8 bench VMs; needs CMPBENCH_MXFS_DEB
#   and the row settings bench/cmpbench/cmpbench.sh documents (CMPBENCH_NODES, CMPBENCH_KEEP_UP,
#   CMPBENCH_RESTORE_EACH, CMPBENCH_SNAPSHOT, ...), read by harness/row.sh.
# When a row finishes, integrity/RESULTS.md is regenerated (integrity/report.py --out).

set -u
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$CB/.." && pwd)"
. "$REPO/harness/state.sh"
export CB_SSH="$REPO/tools/mxfs_sshpass.sh"

SUITE_TAG=INTEGRITY
SUITE_REL=integrity
SUITE_RESULTS="${INTEGRITY_RESULTS:-$INTEGRITY_STATE/results}"
# The workloads that power-cut or partition a node run last: they reboot nodes, and nothing after
# them should run on a rejoined cluster.
SUITE_ALL_WL="md-samename integrity devtree integ-ledger integ-overlap integ-raw integ-churn integ-samefile integ-append integ-reflink integ-soak integ-stall integ-vmlife integ-powercut integ-partition"
SUITE_SHARED_WL="md-samename integ-overlap integ-raw integ-partition"
# Never on the physical pair: it is never powered off or cut off from here.
SUITE_VM_ONLY_WL="integ-stall integ-powercut integ-partition"
# A VM's life on the Proxmox pair's storage: the pair only.
SUITE_PHYS_ONLY_WL="integ-vmlife"
# devtree reads its trees from the QNAP's source share: a row running it takes the QNAP (harness/row.sh).
SUITE_QNAP_WL="devtree integ-vmlife"
# CetraFS (a VMFS replacement): the large-file workloads only; stock mkfs.cetra holds one inode per
# 4 MiB, capped at 65536 by design, so the file-count ones do not apply.
# A pass/fail row may run on the rig platform (harness/row.sh CMPBENCH_PLATFORM), and how the host backs a
# guest's memory decides nothing here: it moves speeds, and this suite takes none.
SUITE_PLATFORM_RIG=1
SUITE_THP_FLOOR=0
SUITE_CETRA_WL="integ-ledger integ-overlap integ-raw integ-samefile integ-reflink integ-powercut integ-partition"

# Wall-clock bound of one run of each workload, in seconds; reaching it is a DNF, a result.
wl_bound() {
    case "$1" in
        md-samename)        echo 300 ;;
        integrity)          echo 1500 ;;
        # Every node copies and checks the same 1.9 GB of trees on the one shared drive, so the
        # wall follows the node count: the largest check took 155, 250 and 437 s at 4, 8 and 16
        # nodes on-disk locks, 153 and 203 s at 4 and 8 on the network lock manager (2026-12-22),
        # with the drive 99.9% busy.  1800 s up to 8 nodes, in proportion above.  It bounds the
        # run and is no verdict on a stall: wl/devtree.sh times every operation for that.
        devtree)            echo $(( 1800 * (${N:-1} > 8 ? N : 8) / 8 )) ;;
        # not yet derived: wl/integ.sh's own steps (60-120 s of writing, a
        # verify per node, 5 power-cut cycles of ~5 min each)
        integ-ledger)       echo 900 ;;
        integ-overlap|integ-raw) echo 600 ;;
        integ-churn)        echo 900 ;;
        # twice the slowest measured wall: 194 s on 1-node XFS, 209 s on 2-node GFS2 (v-sata,
        # 2026-11-02; three 60 s modes, each with its cache drop, ledger copy and verify per node)
        integ-samefile)     echo 420 ;;
        # not yet derived: 60 s of load, then a cache drop, ledger copy and verify on every node at once
        integ-append)       echo 420 ;;
        # twice the slowest measured wall: 37 s on 1-node XFS, 76 s on 2-node OCFS2 (v-sata, 2026-11-02)
        integ-reflink)      echo 152 ;;
        # time-bound: its own duration, plus twice ~120 s of setup, cache drop, ledger copy and verify
        integ-soak)         echo $(( ${INTEG_SOAK_S:-1800} + 240 )) ;;
        # twice the slowest measured wall: 192 s on 1-node XFS (rode through), 507 s on 2-node OCFS2
        # (the stalled node lost the filesystem and was power-cycled back in) (v-sata, 2026-11-02)
        integ-stall)        echo 1014 ;;
        # not yet measured: two full clones (~45 s each on the QNAP, guests-*), boots, the
        # snapshot and rollback, devtree push and check (~400 s at 2 guests, guests-* 0.90.136),
        # 120 s of writes across two migrations: ~1000 s, twice that; with the reboots, 1200 s more
        integ-vmlife)       echo $(( 2000 + ${INTEG_VMLIFE_REBOOT:-0} * 1200 )) ;;
        integ-powercut)     echo 2400 ;;
        integ-partition)    echo 1200 ;;
    esac
}

# Every integrity workload runs once a row: it is pass/fail, and a second pass of a passed run
# says nothing the first did not.  CMPBENCH_REPS still repeats it, for a diagnostic.
wl_reps() { echo "${CMPBENCH_REPS:-1}"; }

wl_cmd() {
    case "$1" in
        md-samename) echo "$CB/wl/samename.sh" ;;
        integrity)   echo "$CB/wl/integrity.sh" ;;
        devtree)     echo "$CB/wl/devtree.sh" ;;
        integ-vmlife) echo "$CB/wl/vmlife.sh" ;;
        integ-*)     echo "$CB/wl/integ.sh" ;;
    esac
}

# The owner reads the suite's results in the tree: when a row finishes, its report is regenerated
# into integrity/RESULTS.md from every result under SUITE_RESULTS (integrity/report.py --out).  It is
# generated, never hand-edited, as bench/RESULTS.md is; the raw run evidence stays out of the tree.
suite_done() {
    if python3 "$CB/report.py" --results "$SUITE_RESULTS" --out "$CB/RESULTS.md"; then
        echo "  report: $CB/RESULTS.md"
    else
        echo "  report: integrity/report.py failed; $CB/RESULTS.md not updated"
    fi
}

# The MeshXFS package the integrity rows require on every node is the release candidate, the tree's
# own VERSION, unless the caller names one: the suite grades the build about to ship.  The benchmark
# keeps harness/row.sh's own default (bench/cmpbench/cmpbench.sh does not set this).
: "${CMPBENCH_MXFS_RELEASE:=$(cat "$REPO/VERSION")}"
export CMPBENCH_MXFS_RELEASE

. "$REPO/harness/row.sh"
