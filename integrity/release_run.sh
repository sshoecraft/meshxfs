#!/bin/bash
# release_run.sh — the integrity suite on the build being released: what a release needs before it
# is published (integrity/release_gate.py, tools/release_status.py --gate).
#
#   integrity/release_run.sh [--after <lap queue log>] [--nodes N[,N...]] [--row ROW] [workload...]
#
#   --after <log>   wait for the lap queue that writes <log> to print QUEUE DONE first: a row needs
#                   clyde to itself (harness/row.sh clyde_quiet) and refuses while any other VM runs
#   --nodes N,...   only these of the release's node counts (a rerun); default, every one
#   --row ROW       only this suite row (mxfs-caw or mxfs-tcp); default, every one
#   workload...     only these (a rerun); default, every workload of integrity/release_gate.py REQUIRED
#
# 1. the track's LUN registered (harness/luns.sh setup sata: SCST objects do not survive a reboot of
#    this host);
# 2. one row per lock manager at every node count the release claims (integrity/release_gate.py
#    sizes(): the release table's integrity rows), smallest first, nodes from the VM pool, on
#    dist/<VERSION>'s own .deb, which each node's preparation installs as a user does.  A size the
#    pool's bench VMs hold runs on them; a larger one on its rig VMs (harness/row.sh
#    CMPBENCH_PLATFORM=rig);
# 3. the grade.  Its last line, INTEGRITY_RELEASE PASS|FAIL, ends this log too.
#
# The development trees come from this site's own copy when it has one (CMPBENCH_DEVTREE_SRC), else
# from the QNAP share wl/devtree.sh names.
#
# Measured 2026-11-06: 51 min (mxfs-caw) and 54 min (mxfs-tcp) for the rows without devtree (8-10
# min), the power cut and the partition.  Every workload has its own bound (integrity/suite.sh).
set -u
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
cd "$REPO" || exit 2
after="" only_n="" only_row=""
while [ $# -gt 0 ]; do
    case $1 in
    --after) after=${2:?--after <lap queue log>}; shift 2 ;;
    --nodes) only_n=${2:?--nodes N[,N...]}; shift 2 ;;
    --row) only_row=${2:?--row ROW}; shift 2 ;;
    *) break ;;
    esac
done
V=$(cat VERSION)
DEB="$REPO/dist/$V/mxfs_${V}_amd64.deb"
say() { echo "RELEASE_INTEGRITY $(date -u +%FT%TZ) $*"; }
stop() { say "STOPPED: $*"; echo "INTEGRITY_RELEASE FAIL version=$V"; exit 1; }

[ -f "$DEB" ] || stop "no release package $DEB"
tools/dist_tree_check.sh "$V" > /dev/null || stop "dist/$V was not built from this tree"
if [ -n "$after" ]; then
    say "waiting for QUEUE DONE in $after"
    until grep -q '^QUEUE DONE' "$after" 2>/dev/null; do
        [ -e .rig_halt ] && stop "the rig is halted (.rig_halt)"
        sleep 15
    done
fi
# the last run's guests may still be shutting down: their own 90 s bound
for i in $(seq 18); do
    up=$(timeout 30 virsh -c qemu:///system list --name | grep -c .)
    [ "$up" = 0 ] && break
    sleep 5
done
[ "$up" = 0 ] || stop "VMs still running: $(timeout 30 virsh -c qemu:///system list --name | tr '\n' ' ')"
scripts/clyde_preflight.sh > /dev/null 2>&1 || stop "the host-safety preflight failed (scripts/clyde_preflight.sh)"
harness/luns.sh setup sata || stop "the track's LUN could not be registered"
[ -z "${CMPBENCH_DEVTREE_SRC:-}" ] && [ -d /src/cmpbench_devtrees ] && export CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees
export CMPBENCH_MXFS_RELEASE="$V" CMPBENCH_MXFS_DEB="$DEB"
wls=${*:-$(python3 -c 'import sys; sys.path.insert(0, "integrity"); import release_gate; print(*release_gate.REQUIRED)')}
nbench=$(tools/vm_pool.sh roles | awk -F= '$1 == "bench" {print $2}' | tr ',' '\n' | grep -c .)
sizes=$(python3 -c 'import sys; sys.path.insert(0, "integrity"); import release_gate; print("\n".join("%d %s" % (n, r) for r, n in release_gate.sizes()))' | sort -n -k1,1 -s)
[ -n "$sizes" ] || stop "the release table names no integrity rows"
[ -n "$only_n" ] && sizes=$(awk -v want=",$only_n," 'index(want, "," $1 ",")' <<<"$sizes")
[ -n "$only_row" ] && sizes=$(awk -v want="$only_row" '$2 == want' <<<"$sizes")
[ -n "$sizes" ] || stop "no integrity row of the release table matches --nodes ${only_n:-any} --row ${only_row:-any}"
while read -r n row; do
    plat=bench; [ "$n" -gt "$nbench" ] && plat=rig
    say "row $row ${n}n ($plat VMs): $wls"
    # shellcheck disable=SC2086  # the list is words
    CMPBENCH_PLATFORM=$plat integrity/suite.sh v-sata "$row" "$n" $wls < /dev/null
    say "row $row ${n}n rc=$?"
done <<<"$sizes"
python3 integrity/release_gate.py
