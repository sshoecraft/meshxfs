#!/bin/bash
# fio_buf_parallel_read_probe.sh — does fio-own-buf's read phase stop following the 870's per-read
# latency when its reads run in parallel?
#
#   tests/fio_buf_parallel_read_probe.sh <jobs> <runs>
#
# Runs `cmpbench.sh v-sata xfs 1 fio-own-buf` <runs> times with CMPBENCH_BUF_READ_JOBS=<jobs>
# (wl/fio.sh; 1 is the qualified single-reader job), each under tests/cmpbench_run_monitor.sh,
# into $BENCH_STATE/results-dev/bufread<jobs>/ (harness/state.sh).  Then prints one line per run: read IOPS, the
# guest's device latency per read (fio disk_util read_ticks/read_ios) and the drive's own
# per-read wait over the same 60 s (clyde iostat, sda r_await).  The hypothesis holds only if
# the IOPS stay within the band while the drive's wait varies as it did single-reader
# (80-90 us); IOPS that move with the drive's wait disprove it.
set -u
JOBS="$1"; RUNS="$2"
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CB="$REPO/bench/cmpbench"
. "$REPO/harness/state.sh"
DEV="$BENCH_STATE/results-dev/bufread$JOBS"
mkdir -p "$DEV"
for ((k = 1; k <= RUNS; k++)); do
    S=$(date -u +%Y%m%dT%H%M%SZ)
    M="$DEV/monitor.$S"
    setsid nohup "$REPO/tests/cmpbench_run_monitor.sh" "$M" test11 230 < /dev/null > /dev/null 2>&1 &
    CMPBENCH_BUF_READ_JOBS="$JOBS" CMPBENCH_RESULTS="$DEV" \
        "$CB/cmpbench.sh" v-sata xfs 1 fio-own-buf > "$DEV/run.$S.log" 2>&1
    echo "run $k rc=$? $S $(date -u +%T)"
    R=$(ls -d "$DEV"/v-sata/xfs/1n/*/ | tail -1)
    python3 - "$R" "$M" <<'EOF'
import json, sys, re, time
R, M = sys.argv[1].rstrip('/'), sys.argv[2]
t = open(f'{R}/fio-own-buf/r1/rand_read_buf.json').read()
j = json.loads(t[t.index('{'):])
c = [x for x in j['client_stats'] if x.get('jobname') != 'All clients'][0]
du = j['disk_util'][0]
s = c['job_start'] / 1000; e = s + c['job_runtime'] / 1000
ts = None; hdr = None; xs = []
for l in open(f'{M}/host.iostat'):
    l = l.rstrip()
    m = re.match(r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)', l)
    if m:
        ts = time.mktime(time.strptime(m.group(1), '%Y-%m-%dT%H:%M:%S')); continue
    if l.startswith('Device'):
        hdr = l.split(); continue
    f = l.split()
    if hdr and f and f[0] == 'sda' and ts and s <= ts <= e:
        xs.append(dict(zip(hdr, f)))
aw = sum(float(d['r_await']) for d in xs) / len(xs) * 1000 if xs else float('nan')
ut = sum(float(d['%util']) for d in xs) / len(xs) if xs else float('nan')
aq = sum(float(d['aqu-sz']) for d in xs) / len(xs) if xs else float('nan')
print(f"  {R.split('/')[-1]} read_iops={c['read']['iops']:.1f} "
      f"guest_dev_lat={du['read_ticks'] / max(du['read_ios'], 1) * 1000:.1f}us "
      f"drive_r_await={aw:.1f}us drive_util={ut:.1f}% drive_queue={aq:.2f} iostat_n={len(xs)}")
EOF
    sed 's/^/  drive /' "$M/host.smart" 2>/dev/null
done
echo "PROBE_DONE $(date -u +%FT%TZ)"
