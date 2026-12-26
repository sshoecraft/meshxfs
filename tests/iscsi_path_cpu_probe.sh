#!/bin/bash
# iscsi_path_cpu_probe.sh — where does a bench guest's random I/O spend CPU, second by second?
#
# Through the raw bench LUN from a guest, 4 KiB random I/O swings 21k-51k IOPS from one second
# to the next while the bare drive under it holds 85k flat (platform_qual.sh lun vs host), and
# neither pinning the guest nor the performance governor changed it.  This runs one pinned
# platform_qual.sh lun run of a phase and, every second while it runs, samples:
#   host:  every CPU's busy share (/proc/stat), and the CPU share of each thread on the path —
#          the guest's QEMU tasks (vCPUs, vhost workers, IO) and SCST's iscsird*, iscsiwr*,
#          scstd* and <scstdev>* threads (/proc/<tid>/stat; never cmdline, which can wedge clyde)
#   guest: each vCPU's busy, softirq and iowait share (/proc/stat on the node)
# then lines each second up with fio's IOPS for it, so a thread or CPU that tops out in the slow
# seconds shows itself.
#
#   tests/iscsi_path_cpu_probe.sh <scstdev> <node> [phase]     (phase default rand_write)
#
# Output: $BENCH_STATE/results-qual/probe/<stamp>/ (harness/state.sh)  host.jsonl  guest.txt  table.txt, plus the
# platform_qual run directory it names.

set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
SCSTDEV="${1:-}"; NODE="${2:-}"; PHASE="${3:-rand_write}"
[ -n "$SCSTDEV" ] && [ -n "$NODE" ] || { echo "usage: iscsi_path_cpu_probe.sh <scstdev> <node> [phase]"; exit 2; }
case "$SCSTDEV" in cmpsata) LUN=sata ;; cmpnvme) LUN=nvme ;; *) echo "scstdev is cmpsata or cmpnvme"; exit 2 ;; esac
. "$REPO/harness/state.sh"
OUT="$BENCH_STATE/results-qual/probe/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT" || exit 2
# one platform_qual run: boot/attach (when needed) + 10 s ramp + 60 s measured; sample past it
SAMPLE_S=150

QPID=$(sudo -n cat "/run/libvirt/qemu/$NODE.pid" 2>/dev/null)
[ -n "$QPID" ] || { echo "PROBE_FAIL: $NODE is not running (boot it with platform_qual.sh lun first)"; exit 1; }

python3 - "$QPID" "$SCSTDEV" "$SAMPLE_S" > "$OUT/host.jsonl" <<'EOF' &
import json, os, sys, time
qpid, dev, dur = sys.argv[1], sys.argv[2], int(sys.argv[3])
hz = os.sysconf("SC_CLK_TCK")
def comm(p):
    try: return open(p + "/comm").read().strip()
    except OSError: return None
threads = {}
for t in os.listdir(f"/proc/{qpid}/task"):
    c = comm(f"/proc/{qpid}/task/{t}")
    if c: threads[f"/proc/{qpid}/task/{t}"] = f"qemu:{c}:{t}"
for p in os.listdir("/proc"):
    if not p.isdigit(): continue
    c = comm("/proc/" + p)
    if c and c.startswith(("iscsird", "iscsiwr", "scstd", dev)):
        threads["/proc/" + p] = f"{c}:{p}"
def ticks(path):
    try:
        f = open(path + "/stat").read().rsplit(")", 1)[1].split()
        return int(f[11]) + int(f[12]), int(f[36])     # utime+stime, last cpu
    except (OSError, IndexError, ValueError): return None
def disk(name):
    for l in open("/proc/diskstats"):
        f = l.split()
        if f[2] == name:
            return int(f[3]), int(f[7]), int(f[10]), int(f[11])   # reads, writes, ms writing, in flight
    return None
DISK = "sda" if dev == "cmpsata" else "nvme0n1"
def cpus():
    r = {}
    for l in open("/proc/stat"):
        if l.startswith("cpu") and l[3].isdigit():
            v = list(map(int, l.split()[1:]))
            r[l.split()[0]] = (sum(v) - v[3] - v[4], sum(v))     # busy (minus idle, iowait), total
    return r
prev_t = {k: ticks(k) for k in threads}; prev_c = cpus(); prev_d = disk(DISK)
for _ in range(dur):
    time.sleep(1)
    now = time.time(); cur_t = {k: ticks(k) for k in threads}; cur_c = cpus(); cur_d = disk(DISK)
    dw = cur_d[1] - prev_d[1]
    dd = {"r": cur_d[0] - prev_d[0], "w": dw, "w_ms_avg": round((cur_d[2] - prev_d[2]) / dw, 3) if dw else 0,
          "inflight": cur_d[3]}
    prev_d = cur_d
    th = {}
    for k, name in threads.items():
        a, b = prev_t.get(k), cur_t.get(k)
        if a and b and b[0] > a[0]:
            th[name] = [round((b[0] - a[0]) * 100 / hz), b[1]]
    cb = {c: round((cur_c[c][0] - prev_c[c][0]) * 100 / max(1, cur_c[c][1] - prev_c[c][1]))
          for c in cur_c if c in prev_c}
    print(json.dumps({"t": round(now, 1), "threads": th, "cpu_busy": cb, "disk": dd}), flush=True)
    prev_t, prev_c = cur_t, cur_c
EOF
HOSTPID=$!

# guest: per-vCPU busy / softirq / iowait each second, stamped with the guest's epoch
timeout $((SAMPLE_S + 30)) "$SSH" "$NODE" "for i in \$(seq $SAMPLE_S); do echo T \$(date +%s.%N); grep '^cpu[0-9]' /proc/stat; sleep 1; done" > "$OUT/guest.txt" 2>&1 &
GUESTPID=$!

sleep 2
PQ_PIN=1 PQ_LUN="$LUN" PQ_PHASE="$PHASE" "$REPO/bench/cmpbench/platform_qual.sh" lun 1 "$NODE" > "$OUT/platform_qual.log" 2>&1
echo "platform_qual rc=$?" >> "$OUT/platform_qual.log"
wait "$HOSTPID"; wait "$GUESTPID"
RUN=$(sed -n 's/^layer=.* stamp=\([^ ]*\).*/\1/p' "$OUT/platform_qual.log" | head -1)
RD="$BENCH_STATE/results-qual/$LUN/lun/$PHASE/$RUN"
echo "run dir: $RD" | tee "$OUT/run_dir.txt"

python3 - "$OUT" "$RD" "$PHASE" <<'EOF' | tee "$OUT/table.txt"
import json, sys
out, rd, phase = sys.argv[1], sys.argv[2], sys.argv[3]
side = "write" if "write" in phase else "read"
j = json.load(open(f"{rd}/run1.json"))
job = j["jobs"][0]
start_ms = job.get("job_start")
if start_ms is None:
    sys.exit("fio JSON has no job_start; cannot line seconds up")
# fio's per-second log: msec since the measured window began (job_start is already past the
# ramp), KiB/s; stamped by the guest's clock, which the host and guest samples are compared on
iops = {}
for l in open(f"{rd}/run1_bw.1.log"):
    if not l.strip(): continue
    ms, kib = int(l.split(",")[0]), int(l.split(",")[1])
    iops[int((start_ms + ms) / 1000)] = kib // 4 if "rand" in phase else kib // 1024
host = {int(r["t"]): r for r in map(json.loads, open(f"{out}/host.jsonl"))}
guest, t = {}, None
prev = None
for l in open(f"{out}/guest.txt"):
    p = l.split()
    if not p: continue
    if p[0] == "T":
        t = int(float(p[1])); continue
    if p[0].startswith("cpu"):
        v = list(map(int, p[1:]))
        guest.setdefault(t, {})[p[0]] = v
gk = sorted(guest)
gdelta = {}
for a, b in zip(gk, gk[1:]):
    d = {}
    for c in guest[b]:
        if c not in guest[a]: continue
        x = [y - z for y, z in zip(guest[b][c], guest[a][c])]
        tot = max(1, sum(x))
        d[c] = (round((tot - x[3] - x[4]) * 100 / tot), round(x[6] * 100 / tot), round(x[4] * 100 / tot))
    gdelta[b] = d
unit = "IOPS" if "rand" in phase else "MiB/s"
print(f"sec  {unit:>6}  disk w/s  w_ms  guest vCPU busy/softirq/iowait      host: top threads (% of a CPU @cpu)      busiest host CPU")
for s in sorted(iops):
    h = host.get(s) or host.get(s + 1)
    g = gdelta.get(s) or gdelta.get(s + 1) or {}
    gs = " ".join(f"{c}={v[0]}/{v[1]}/{v[2]}" for c, v in sorted(g.items()))
    if h:
        top = sorted(h["threads"].items(), key=lambda kv: -kv[1][0])[:4]
        ts = " ".join(f"{n.split(':')[0] if not n.startswith('qemu') else n.split(':')[1]}={v[0]}@{v[1]}" for n, v in top)
        bc = max(h["cpu_busy"].items(), key=lambda kv: kv[1])
        bs = f"{bc[0]}={bc[1]}"
        ds = f"{h['disk']['w']:>7}  {h['disk']['w_ms_avg']:>5}"
    else:
        ts, bs, ds = "-", "-", f"{'-':>7}  {'-':>5}"
    print(f"{s % 1000:>3}  {iops[s]:>6}  {ds}  {gs:<34}  {ts:<52}  {bs}")
EOF
