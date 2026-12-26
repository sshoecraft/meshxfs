#!/bin/bash
# The comparison benchmark's driver (bench/README.md, "Comparison against
# GFS2, OCFS2 and XFS").  Runs on clyde.  One invocation is one track, one
# filesystem row and one node count: it takes and powers the nodes, attaches
# them to the track's LUN, forms the filesystem fresh, runs the workloads,
# checks the filesystem, and leaves every result under
# $BENCH_STATE/results/<track>/<row>/<N>n/<stamp>/ (harness/state.sh: the XDG state
# directory, ~/.local/state/mxfs/bench, never the source tree).
#
# The benchmark measures how fast each filesystem is, and nothing else.  The row machinery
# (tracks, locks, bring-up, the per-run format/check/kernel-log gate) is harness/row.sh, shared
# with the integrity suite (integrity/suite.sh); a run that fails its fsck or whose kernel shuts
# the filesystem down has its numbers thrown out, which is all this benchmark says about integrity.
#
#   bench/cmpbench/cmpbench.sh <track> <row> <N> [workload...]
#
# tracks:    v-sata v-nvme   the VM tracks, on clyde's SCST LUNs
#            p-drbd          the physical pair on its DRBD resource
#            p-qnap p-scst   the physical pair over iSCSI: the QNAP TS-231P's
#                            LUN, or clyde's SCST pve LUN over the LAN
# rows:      xfs mxfs-caw mxfs-tcp gfs2 ocfs2 cetrafs   (xfs runs on one node only; cetrafs
#            only its VM and large-file workloads, on the Proxmox tracks)
# workloads: fio-own fio-own-buf fio-shared-overlap fio-shared-stripe
#            md-private md-shared tree-untar-rm tree-walk   (VM tracks; default: all of them,
#            xfs skips the shared ones)
#            guests-<G>  Proxmox guests on the row's storage: the only workloads of the pair
#                        tracks, named explicitly (wl/guests.sh)
#
# Env:
#   CMPBENCH_REPS=<n>        runs of every workload (a diagnostic; judges nothing).  Unset, each
#                            workload runs once, except those in report.py RUNS (fio-own-buf: 3,
#                            its result the mean).  The row's result for a workload is compared
#                            with the newest earlier row of the same track/row/N on the same
#                            platform in which it passed; a move beyond the test's measured noise
#                            fails that workload (DEVIATION in its last passed run's gate.txt) and
#                            the row carries on.
#   CMPBENCH_COMPARE=<dir>   the row to compare every workload with (default: per workload,
#                            bands.py prev)
#   CMPBENCH_RESULTS=<dir>   where this invocation's rows go (default $BENCH_STATE/results)
#   CMPBENCH_RESTORE_EACH=0  VM tracks: run the workloads back to back in the row's one boot,
#                            instead of starting every run from the row's saved guest (the
#                            default: reset_nodes); a run that leaves a node unusable is followed
#                            by a restore either way
#   CMPBENCH_KEEP_UP=1       leave the nodes powered on at the end
#   CMPBENCH_FRESH_BOOT=0    keep a guest that is already running instead of
#                            power-cycling it before the row (the control)
#   CMPBENCH_SNAPSHOT=0      VM tracks: boot the guests fresh and load the row's modules,
#                            instead of starting them from the row's saved guest (harness/vmsnap.sh;
#                            the default, and a row whose node has none refuses)
#   CMPBENCH_REST_S=<s>      diagnostic: leave the nodes and the drive idle that long before
#                            each run, after its format and cache drop (default: none, rest_s)
#   CMPBENCH_RELOAD_FSMOD="<module>..."  diagnostic: between one run and the next, unload these
#                            kernel modules on every node and load them again, so the next run
#                            executes the filesystem's code from other physical pages in the
#                            same boot: a random 1-512 pages of tmpfs are taken first on the
#                            same vCPU, so the allocator hands the module pages it had not
#                            (each reload's pad and addresses go to the run's gate.txt)

set -u
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$CB/../.." && pwd)"
. "$REPO/harness/state.sh"
export CB_SSH="$REPO/tools/mxfs_sshpass.sh"

SUITE_TAG=CMPBENCH
SUITE_REL=bench/cmpbench
# A measured clyde row runs with the pair idle (harness/row.sh SUITE_CLYDE_ALONE).
SUITE_CLYDE_ALONE=1
SUITE_RESULTS="${CMPBENCH_RESULTS:-$BENCH_STATE/results}"
SUITE_ALL_WL="fio-own fio-own-buf fio-shared-overlap fio-shared-stripe md-private md-shared tree-untar-rm tree-walk"
SUITE_SHARED_WL="fio-shared-overlap fio-shared-stripe md-shared"
SUITE_VM_ONLY_WL=""
# CetraFS is a VMFS replacement (owner, 2026-10-30): only the VM workloads (guests-*) and the
# large-file workloads apply to it, never the file-count ones (tree-*, md-*: stock mkfs.cetra holds
# one inode per 4 MiB, capped at 65536 by design), and only on Proxmox VE 9 hosts on a 7.x pve
# kernel (harness/node/fs.sh cetra_ok refuses anywhere else).
SUITE_CETRA_WL="fio-own fio-own-buf fio-shared-overlap fio-shared-stripe"

# Wall-clock bound of one run of each workload, in seconds.  A run that reaches
# it is stopped (here and, through the bounds the workload scripts pass to the
# nodes, on every node) and recorded as DNF with the bound: that is a result,
# not something to wait out.
wl_bound() {
    case "$1" in
        fio-own)            echo 900 ;;
        # includes the drive's rest between its write and read phases (wl/fio.sh)
        fio-own-buf)        echo $(( 600 + $(rest_s fio-own-buf) )) ;;
        fio-shared-overlap) echo 900 ;;
        fio-shared-stripe)  echo 600 ;;
        md-private|md-shared) echo 900 ;;
        tree-untar-rm)      echo 1200 ;;
        tree-walk)          echo 900 ;;
        guests-*)           guests_bound "${1#guests-}" ;;
    esac
}

# guests_bound <G>: guests-<G>'s bound, twice the wall measured for it, as a line in the guest
# count (two counts fix the line and other counts are read off it), on the harness of 0.90.137
# (full clones, first_write, 15 s ramp and 120 s fio phases, five snapshots, three backups):
#   p-drbd, one node: XFS on pve1 over DRBD, 743 / 869 / 1,127 s at 2 / 4 / 8 guests with one
#     snapshot and one backup, ~60 s more with five and three: 675 s + 64 s a guest, twice that.
#   every other row: 2-node MeshXFS TCP over DRBD, 940 / 1,056 / 1,291 s at 2 / 4 / 8 guests (two
#     rows within 0.5%): 823 s + 58.5 s a guest, twice that.  The QNAP's slower clones and backups
#     add ~2 minutes, inside it.
guests_bound() {
    if [ "$TRACK" = p-drbd ] && [ "$N" = 1 ]; then
        echo $(( 1350 + 128 * $1 ))
    else
        echo $(( 1646 + 117 * $1 ))
    fi
}

# wl_reps <workload>: how many runs it gets in this row.  CMPBENCH_REPS when it is set; otherwise
# the workload's count in report.py RUNS (fio-own-buf: 3, judged and reported by their mean), and
# 1 for every other workload.
wl_reps() {
    if [ -n "${CMPBENCH_REPS:-}" ]; then echo "$CMPBENCH_REPS"; return; fi
    python3 -c "import sys; sys.path.insert(0, '$CB'); import report; print(report.RUNS.get('$1', 1))"
}

wl_cmd() {
    case "$1" in
        fio-*)       echo "$CB/wl/fio.sh" ;;
        md-private|md-shared) echo "$CB/wl/md.sh" ;;
        tree-*)      echo "$CB/wl/tree.sh" ;;
        guests-*)    [ "$PHYS" = 1 ] && echo "$CB/wl/guests.sh" ;;
    esac
}

# On the Proxmox pair only numbers from inside VMs count (owner, 2026-11-02: no admin cares how
# fast the host itself runs a filesystem): a pair track runs guests-* and nothing else, and a
# host workload named for it, or a default list, is refused before anything is touched.
suite_check_wls() {
    local w host=""
    [ "$PHYS" = 1 ] || return 0
    for w in $WLS; do case "$w" in guests-*) ;; *) host="$host $w" ;; esac; done
    [ -z "$host" ] || die "the pair runs VM workloads only (guests-<G>); host workloads refused:$host"
}

# The row's result for a workload (its one run, or the mean of its passed runs for a workload in
# report.py RUNS) is judged against the newest earlier row in which it passed (bands.py prev) by
# the test's own noise.  A move beyond it fails the workload, with each node's kernel log and
# memory state kept beside its last passed run, and the row carries on: a failed test never stops
# the bench, only infrastructure does (a VOID, a failed reset).  Stopping here left every later
# workload of the row unrun over a +1.2% move that XFS's own run-to-run noise produces.  A
# qualification (CMPBENCH_REPS set above 1) judges nothing here.
suite_judge() {
    local wl="$1" jout="$2" prev brc n
    [ "$REPS" = 1 ] || return 0
    prev="${PREV:-$(python3 "$CB/bands.py" prev "$RUN" "$wl")}"
    if [ -z "$prev" ]; then
        echo "UNJUDGED no earlier passed run of $wl in $(dirname "$RUN") on this platform" >> "$jout/gate.txt"
        return 0
    fi
    python3 "$CB/bands.py" check "$RUN" "$prev" "$wl" > "$jout/bands.txt" 2>&1; brc=$?
    sed 's/^/  /' "$jout/bands.txt"
    if [ "$brc" = 1 ]; then
        echo "DEVIATION against $prev" >> "$jout/gate.txt"
        for n in "${NODES[@]}"; do
            on 60 "$n" "dmesg | tail -300; cat /proc/meminfo" > "$jout/deviation.$n.txt"
        done
        echo "  $wl FAILED: DEVIATION (bands.txt); the row carries on"
        failed=1
    elif [ "$brc" != 0 ]; then
        echo "UNJUDGED $(tail -1 "$jout/bands.txt")" >> "$jout/gate.txt"
    fi
}

. "$REPO/harness/row.sh"
