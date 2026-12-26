#!/bin/bash
# sustained_io — every node keeps the device queue full for longer than the
# authority lease, and no node's heartbeat may fall behind.
#
# WHY THIS EXISTS (2026-10-28)
#   The released 0.90.132 withdrew every node of the cluster under a plain fio
#   job: 1 MiB O_DIRECT sequential write then read at iodepth 32, 60 s per
#   phase (D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132).
#   Under that load every request waits out the device queue (0.3-0.5 s measured
#   on an SCST LUN and a 1 GbE iSCSI NAS), the heartbeat's monitor pass issued
#   one read per slot, 63 of them in series, and the 30 s lease ran out between
#   two beats with nothing stalled.  fio_perf never saw it: it is size-based and
#   finishes each pass in about 3 s with a sync and cache drop in between, so no
#   criterion held the queue full for as long as the lease.
#
# The work is fixed by time, not by size, because the hazard is the duration:
# each phase runs SIO_PHASE_S seconds (default 60, twice the 30 s lease) on
# every node at once, aligned by barriers.  Each node uses its own file, sized
# so the cluster lays down about 2 GiB in total (as fio_perf does).
#
# PASS iff both phases exit 0 on this node, and since the run's kernel-log mark
# this node logged no heartbeat stall, lease closure, self-fence, withdrawal,
# I/O error or kernel fault, and no monitor pass over half the lease
# (P-HB-MONSLOW).  Bandwidth is reported, not graded: fio_perf_vs_xfs grades it.
SUITE_TEST_NAME=sustained_io
MNT="${1:-/mnt/shared}"; NODES="${MXFS_NODES:-1}"
PHASE_S="${SIO_PHASE_S:-60}"
# SIO_IODEPTH (default 32, the row as graded): fio's queue depth for the prep and
# both phases.  Set only by a lap that sweeps it through MXFS_TEST_ENV, to tell
# heartbeat latency that scales with the bytes in flight at a saturated target
# from latency that does not (D-16NODE-SUSTAINED-IO-AUTHORITY-LEASES-RUN-OUT-
# UNDER-FULL-DATA-LOAD); the row's verdict rules are the same at any depth.
IODEPTH="${SIO_IODEPTH:-32}"
case $IODEPTH in ''|*[!0-9]*|0) IODEPTH=32 ;; esac
HERE="$(dirname "$(readlink -f "$0")")"
source "$HERE/lib.sh"   # coord_barrier + RANK
T="$NODES"

# the suite's record path: tagged src=test and spooled node-locally, so the
# harness takes it ahead of the watchdog's
emit(){ suite_watchdog_stop; suite_emit "$1" test "$2" "${3:-}"; }
command -v fio >/dev/null 2>&1 || { emit FAIL setup "fio not installed"; exit 1; }

SZ_MB=$(( 2048 / T )); [ "$SZ_MB" -lt 256 ] && SZ_MB=256
W="$MNT/.suite_sustained_io.$(hostname).$$"
rm -rf "$W" 2>/dev/null; mkdir -p "$W" || { emit FAIL setup "cannot mkdir $W"; exit 1; }
trap 'rm -rf "$W" /tmp/sustained_io.$$.* 2>/dev/null' EXIT
F="$W/sio.dat"

MARKER="MXFS_SUSTAINED_IO_$(date +%s)_$$"
echo "$MARKER" > /dev/kmsg 2>/dev/null
echo "mxfs-sio iodepth=$IODEPTH phase_s=$PHASE_S" > /dev/kmsg 2>/dev/null

# unmeasured: lay the file down so both phases run on written blocks
fio --name=prep --filename="$F" --size="${SZ_MB}m" --rw=write --bs=1m \
    --ioengine=libaio --direct=1 --iodepth="$IODEPTH" --output-format=json \
    > /tmp/sustained_io.$$.prep.json 2>&1
prep_rc=$?

# run <name> <rw> -> "rc bw_mib clat_max_ms"
run(){
    local j="/tmp/sustained_io.$$.$1.json"
    fio --name="$1" --filename="$F" --size="${SZ_MB}m" --rw="$2" --bs=1m \
        --ioengine=libaio --direct=1 --iodepth="$IODEPTH" --time_based \
        --runtime="$PHASE_S" --output-format=json > "$j" 2>&1
    local rc=$?
    python3 - "$j" "$rc" <<'PY'
import json,sys
rc=sys.argv[2]
try:
    t=open(sys.argv[1]).read(); d=json.loads(t[t.index('{'):])['jobs'][0]
    s=d['read'] if d['read']['io_bytes'] else d['write']
    print(rc, int(s['bw_bytes']/1048576), int(s['clat_ns']['max']/1e6))
except Exception:
    print(rc, 0, 0)
PY
}

[ "$T" -gt 1 ] && coord_barrier "sio_ready" >/dev/null
read w_rc w_bw w_clat <<<"$(run seq_write write)"
[ "$T" -gt 1 ] && coord_barrier "sio_write_done" >/dev/null
read r_rc r_bw r_clat <<<"$(run seq_read read)"

# this run's kernel-log window only
HITFILE="/root/sustained_io_hits.$MARKER.txt"
DPAT='P278-HB-STALL|P290-AUTH|P131-SELF-FENCE|Fenced by the cluster|Shutting down filesystem|I/O error|BUG:|\bOops\b|blocked for more than|Internal error|Corruption'
dmesg 2>/dev/null | awk -v m="$MARKER" 'f{print} $0 ~ m{f=1}' > "$HITFILE.all"
grep -E "$DPAT" "$HITFILE.all" > "$HITFILE"
# a monitor pass over half the lease fails even though the lease held
awk '/P-HB-MONSLOW/ {
        ms = ""; lease = "";
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^monitor_ms=/) ms = substr($i, 12);
            if ($i ~ /^lease_ms=/) lease = substr($i, 10);
        }
        if (ms != "" && lease != "" && ms + 0 > lease / 2) print
     }' "$HITFILE.all" >> "$HITFILE"
rm -f "$HITFILE.all"
hits=$(grep -c . "$HITFILE")
if [ "${hits:-0}" -gt 0 ]; then
    echo "SUSTAINED-IO-HIT-SAMPLE ($(hostname), first 5 of $hits):"
    head -5 "$HITFILE" | sed 's/^/  SIO-HIT: /'
fi

measured="phase_s=$PHASE_S file_mb=$SZ_MB prep_rc=$prep_rc write=${w_bw}MiB/s(rc=$w_rc,clat_max=${w_clat}ms) read=${r_bw}MiB/s(rc=$r_rc,clat_max=${r_clat}ms) kmsg_hits=${hits:-0}"
st=PASS; reason=""
[ "$prep_rc" -ne 0 ] && { st=FAIL; reason="prepare write rc=$prep_rc"; }
[ "$w_rc" -ne 0 ] && { st=FAIL; reason="${reason:+$reason; }seq_write rc=$w_rc"; }
[ "$r_rc" -ne 0 ] && { st=FAIL; reason="${reason:+$reason; }seq_read rc=$r_rc"; }
[ "${hits:-0}" -gt 0 ] && { st=FAIL; reason="${reason:+$reason; }$hits heartbeat/fence/kernel lines"; }
emit "$st" "$measured" "$reason"
[ "$st" = PASS ]
