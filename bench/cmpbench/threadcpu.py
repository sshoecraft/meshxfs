#!/usr/bin/env python3
"""Where a bench guest's host threads run, sampled: which CPU each of its QEMU threads (vCPUs,
vhost-net workers, the emulator) was on and how much CPU it used, every interval.

pin.sh pins each vCPU to a core of its own but every guest's emulator and vhost-net threads only
to a SET of cores (8-9 with two 3-vCPU guests).  Inside that set the host scheduler places them,
and where it puts the threads carrying both guests' storage and lock traffic is a candidate for
latency that differs from one boot or run to the next.  This shows the placement as it happened.
It only reads /proc/<pid>/task/<tid>/stat and comm, which are safe to read on clyde (cmdline is
not).

  bench/cmpbench/threadcpu.py sample <interval_s> <seconds> <outfile> <vm>...
        one line per sample: <epoch> then <vm>:<comm>:<tid>=<cpu>/<cpu-ticks> per thread
  bench/cmpbench/threadcpu.py summary <outfile> [t0 t1]
        per thread: the share of samples on each CPU, and its CPU use; and for the vhost
        threads, how often each pair shared a CPU (optionally only between epochs t0 and t1)
"""
import collections
import os
import subprocess
import sys
import time


def qemu_pid(vm):
    r = subprocess.run(["sudo", "-n", "cat", f"/run/libvirt/qemu/{vm}.pid"],
                       capture_output=True, text=True, timeout=10)
    return int(r.stdout.strip()) if r.returncode == 0 and r.stdout.strip() else None


def threads(vm, pid):
    out = []
    for tid in sorted(os.listdir(f"/proc/{pid}/task"), key=int):
        try:
            comm = open(f"/proc/{pid}/task/{tid}/comm").read().strip()
        except OSError:
            continue
        if comm.startswith("vhost-") or comm.startswith("CPU ") or comm.startswith("qemu-system"):
            out.append((vm, comm.replace(" ", "_").replace("/", "_"), int(tid), pid))
    return out


def stat(pid, tid):
    s = open(f"/proc/{pid}/task/{tid}/stat").read()
    f = s[s.rindex(")") + 2:].split()
    # after the comm: f[0] is field 3 (state); utime 14 -> f[11], stime 15 -> f[12], processor 39 -> f[36]
    return int(f[36]), int(f[11]) + int(f[12])


def sample(interval, secs, outfile, vms):
    ts = []
    for vm in vms:
        p = qemu_pid(vm)
        if p is None:
            sys.exit(f"THREADCPU_FAIL: {vm} has no qemu pid")
        ts += threads(vm, p)
    end = time.time() + secs
    nxt = time.time()
    with open(outfile, "w") as f:
        while time.time() < end:
            cells = []
            for vm, comm, tid, pid in ts:
                try:
                    cpu, ticks = stat(pid, tid)
                except OSError:
                    continue
                cells.append(f"{vm}:{comm}:{tid}={cpu}/{ticks}")
            f.write(f"{time.time():.3f} {' '.join(cells)}\n")
            f.flush()
            nxt += interval
            time.sleep(max(0.0, nxt - time.time()))


def summary(outfile, t0=None, t1=None):
    rows = []
    for line in open(outfile):
        p = line.split()
        t = float(p[0])
        if (t0 is not None and t < t0) or (t1 is not None and t > t1):
            continue
        d = {}
        for c in p[1:]:
            k, _, v = c.partition("=")
            cpu, _, ticks = v.partition("/")
            d[k] = (int(cpu), int(ticks))
        rows.append((t, d))
    if len(rows) < 2:
        sys.exit("THREADCPU_FAIL: fewer than two samples in range")
    keys = sorted(set().union(*[set(d) for _, d in rows]))
    span = rows[-1][0] - rows[0][0]
    hz = os.sysconf("SC_CLK_TCK")
    for k in keys:
        cpus = collections.Counter(d[k][0] for _, d in rows if k in d)
        n = sum(cpus.values())
        first = next(d[k][1] for _, d in rows if k in d)
        last = next(d[k][1] for _, d in reversed(rows) if k in d)
        use = (last - first) / hz / span * 100 if span else 0
        where = " ".join(f"cpu{c}={v * 100 // n}%" for c, v in cpus.most_common())
        print(f"{k:40s} busy={use:5.1f}%  {where}")
    vh = [k for k in keys if ":vhost-" in k]
    for i in range(len(vh)):
        for j in range(i + 1, len(vh)):
            same = sum(1 for _, d in rows if vh[i] in d and vh[j] in d and d[vh[i]][0] == d[vh[j]][0])
            print(f"same CPU {same * 100 // len(rows):3d}% of samples: {vh[i]} {vh[j]}")


def main():
    a = sys.argv[1:]
    if a[:1] == ["sample"] and len(a) >= 5:
        sample(float(a[1]), float(a[2]), a[3], a[4:])
    elif a[:1] == ["summary"] and len(a) in (2, 4):
        summary(a[1], *(float(x) for x in a[2:4]))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
