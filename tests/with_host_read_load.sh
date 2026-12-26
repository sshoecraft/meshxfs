#!/bin/bash
# with_host_read_load.sh <label> <seconds> <cmd...> — run <cmd> while the host's
# rig drive carries a sequential read load, and stop the load when <cmd> ends.
#
# The rig's pool LUNs all live on one SATA drive (sda).  Recovery-path and
# mount-path latencies that a quiet rig hides (serial whole-table scans: the
# CAW purge, the fence-time manifest collect) appear when that drive is busy,
# as it was when lapq_pme3c7's fenced-return row stalled survivors 51-66 s.
# This puts a reproducible load on it: fio, read-only, O_DIRECT, sequential
# 1 MiB at QD16 on a pool LUN image the pool reports FREE (the load the 4K
# merge lap's LOAD=1 applies, tests/fourkn_merge_disk_load_ab.sh), for at most
# <seconds>, plus `iostat -x 1 sda` beside it.  The load never touches a LUN in
# use, and is read-only.
#
# Prints LOAD start/stop lines and the iostat utilization summary; exits with
# <cmd>'s own status (2 when no free image can be found).
# Bound: <seconds> caps the load; <cmd>'s own bound is its own.
# host_load_lock: self
# The host-wide load lock (tests/lib/host_load_lock.sh): EXCLUSIVE for the whole run (this always loads sda), so the
# load never runs beside another lane's lap and waits for theirs.  HOSTLOAD_LOCK=0: the control.
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    exec "$(dirname "$0")/lib/host_load_lock.sh" with exclusive "$(basename "$0") $*" "$0" "$@"
fi
set -u
LABEL=${1:?label}
SECS=${2:?seconds}
shift 2
[ $# -ge 1 ] || { echo "usage: $0 <label> <seconds> <cmd...>" >&2; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_hostload_$LABEL
mkdir -p "$OUT" || exit 2
lun=$(timeout 20 tools/lun_pool.sh status | awk '$5 == "free" {print $1; exit}')
img=/home/steve/disks/pool/$lun.img
[ -n "$lun" ] && [ -f "$img" ] || { echo "HOSTLOAD ABORT label=$LABEL no free pool LUN image to read ($lun)"; exit 2; }
iostat -x -y -t 1 sda > "$OUT/iostat_sda.txt" 2>&1 &
ios=$!
fio --name=load --filename="$img" --readonly --rw=read --direct=1 --bs=1M --iodepth=16 \
    --ioengine=libaio --time_based --runtime="$SECS" --output="$OUT/fio_load.txt" > /dev/null 2>&1 &
fiop=$!
trap 'kill $fiop $ios 2>/dev/null' EXIT
echo "HOSTLOAD start $(date -u +%FT%TZ) label=$LABEL img=$img secs=$SECS out=$OUT"
sleep 3
# Every run under this wrapper is loaded, so it is a variant: run.sh records MXFS_TEST_ENV
# (tests/lib/run_variant.sh) and the board never grades a release from it; lapq_frs1's controls under it landed as
# plain default path_fenced_return runs (D-HARNESS-HOST-LOAD-AND-PATH-FLAP-ARMS-BOARD-AS-PLAIN-DEFAULT-RUNS).  run.sh
# hands MXFS_TEST_ENV to every row as NAME=value assignments, so the term is one assignment with no spaces that no
# row reads.
export MXFS_TEST_ENV="${MXFS_TEST_ENV:+$MXFS_TEST_ENV }MXFS_INJECT_HOST_LOAD=read_1M_qd16_odirect_${SECS}s"
"$@"
rc=$?
kill $fiop $ios 2>/dev/null
wait $fiop $ios 2>/dev/null
util=$(awk '$1 == "sda" {n++; if ($NF + 0 >= 90) h++} END {printf "%d of %d s at >= 90%% util", h, n}' "$OUT/iostat_sda.txt")
echo "HOSTLOAD stop $(date -u +%FT%TZ) label=$LABEL rc=$rc sda: $util"
exit $rc
