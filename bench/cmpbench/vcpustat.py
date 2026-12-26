#!/usr/bin/env python3
"""What a guest's vCPUs execute, counted from the host in guest mode only (perf :G on the vCPU
threads), sampled over time: cycles, instructions, and the misses that tell code placement from
data placement (iTLB walks, instruction-cache misses, branch mispredictions, last-level-cache
misses).

A CPU-bound run that is slower in one boot than another either executed more instructions (a
different path through the code) or the same instructions in more cycles; and if more cycles,
the frontend counters (iTLB, icache, mispredictions) moving says where the code sits matters,
the LLC misses moving says where the data sits does.

  sudo bench/cmpbench/vcpustat.py <vm> <interval_s> <seconds>    (lines on stdout)
  bench/cmpbench/vcpustat.py window <file> <vm> <vcpu> <t0> <t1>  totals of one vCPU inside
                                                                 [t0, t1] (epoch seconds)

The VM may be powered off and on while it runs (a bench row power-cycles its nodes): each time
the VM's QEMU process changes, counting starts again on the new process's vCPU threads.  One
line per vCPU per interval, stamped with the interval's end:

  <epoch> <vm> cpu<n> cycles=<n> instructions=<n> itlb_walks=<n> icache_misses=<n> br_misp=<n> llc_misses=<n>

Needs root (perf_event_paranoid).  Reads only /run/libvirt/qemu/<vm>.pid and the threads'
/proc/<pid>/task/<tid>/comm (never a process's memory maps or command line).
"""
import os
import signal
import subprocess
import sys
import threading
import time

# cycles and instructions take fixed counters; the rest share the four programmable ones and are
# multiplexed (perf scales each to the whole interval)
EVENTS = (("cycles:G", "cycles"), ("instructions:G", "instructions"),
          ("itlb_misses.walk_completed:G", "itlb_walks"), ("icache.misses:G", "icache_misses"),
          ("l2_rqsts.code_rd_miss:G", "l2_code_misses"), ("idq_uops_not_delivered.core:G", "fe_undelivered"),
          ("br_misp_retired.all_branches:G", "br_misp"), ("longest_lat_cache.miss:G", "llc_misses"))
NAME = dict(EVENTS)


def qemu_pid(vm):
    try:
        return open(f"/run/libvirt/qemu/{vm}.pid").read().strip() or None
    except OSError:
        return None


def vcpu_threads(pid):
    """{tid: vcpu index} from the threads' comm ("CPU <n>/KVM")."""
    out = {}
    try:
        for tid in os.listdir(f"/proc/{pid}/task"):
            try:
                c = open(f"/proc/{pid}/task/{tid}/comm").read().strip()
            except OSError:
                continue
            if c.startswith("CPU ") and c.endswith("/KVM"):
                out[tid] = int(c[4:-4])
    except OSError:
        pass
    return out


def count(vm, pid, tids, interval_s, seconds):
    """Run perf on the threads until the seconds are up or the QEMU process changes.  perf runs
    attached to the threads with no workload of its own: a `-- sleep` child would inherit perf's
    stderr and hold the pipe open after perf is stopped, so the reader never saw it end."""
    ev = ",".join(e for e, _ in EVENTS)
    cmd = ["perf", "stat", "--per-thread", "-t", ",".join(tids), "-I", str(int(interval_s * 1000)),
           "-x,", "-e", ev]
    t0 = time.time()
    end = t0 + seconds
    p = subprocess.Popen(cmd, stderr=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
    stop = threading.Event()

    def watch():
        while not stop.wait(1):
            if qemu_pid(vm) != pid or time.time() >= end:
                p.send_signal(signal.SIGINT)
                return
    threading.Thread(target=watch, daemon=True).start()
    cur, acc = None, {}

    def flush():
        for tid in sorted(acc, key=lambda x: tids[x]):
            cells = " ".join(f"{n}={acc[tid].get(n, 0)}" for _, n in EVENTS)
            print(f"{t0 + cur:.3f} {vm} cpu{tids[tid]} {cells}", flush=True)

    for line in p.stderr:
        f = line.strip().split(",")
        # <time>,<comm>-<tid>,<value>,<unit>,<event>,...
        if len(f) < 5:
            continue
        try:
            rel = float(f[0])
        except ValueError:
            continue
        tid = f[1].rsplit("-", 1)[-1]
        if tid not in tids or f[4] not in NAME:
            continue
        try:
            val = int(float(f[2]))
        except ValueError:
            val = 0
        if rel != cur:
            if cur is not None:
                flush()
            cur, acc = rel, {}
        acc.setdefault(tid, {})[NAME[f[4]]] = val
    if cur is not None:
        flush()
    stop.set()
    p.wait()


def sample(vm, interval_s, seconds):
    end = time.time() + seconds
    while time.time() < end:
        pid = qemu_pid(vm)
        tids = vcpu_threads(pid) if pid else {}
        if not tids:
            time.sleep(1)
            continue
        count(vm, pid, {t: v for t, v in tids.items()}, interval_s, end - time.time())
        # the same process still running means perf ended on its own: wait for a change
        while time.time() < end and qemu_pid(vm) == pid:
            time.sleep(1)


def window(path, vm, vcpu, t0, t1):
    tot, n = {}, 0
    for line in open(path):
        p = line.split()
        if len(p) < 4 or p[1] != vm or p[2] != f"cpu{vcpu}":
            continue
        try:
            t = float(p[0])
        except ValueError:
            continue
        if not t0 < t <= t1 + 0.5:
            continue
        n += 1
        for kv in p[3:]:
            k, _, v = kv.partition("=")
            tot[k] = tot.get(k, 0) + int(v)
    if not n or not tot.get("instructions"):
        return f"vcpu {vm}/cpu{vcpu} -"
    ki = tot["instructions"] / 1000
    miss = " ".join(f"{k}/ki={tot[k] / ki:.3f}" for _, k in EVENTS[2:] if k in tot)
    return (f"vcpu {vm}/cpu{vcpu} {n} samples instructions={tot['instructions'] / 1e9:.3f}G "
            f"cycles={tot['cycles'] / 1e9:.3f}G ipc={tot['instructions'] / max(tot['cycles'], 1):.3f} {miss}")


def main():
    a = sys.argv[1:]
    if len(a) == 6 and a[0] == "window":
        print(window(a[1], a[2], a[3], float(a[4]), float(a[5])))
    elif len(a) == 3:
        sample(a[0], float(a[1]), int(a[2]))
    else:
        print(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
