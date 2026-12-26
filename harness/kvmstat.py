#!/usr/bin/env python3
"""What KVM itself reports for each running VM, sampled over time: how the guest's memory is
mapped in the host's EPT, and how its vCPUs exit and halt.

The bench guests' RAM is backed mostly by 2 MiB host pages, but on this host (Broadwell, exposed
to iTLB multihit, kvm.nx_huge_pages=Y) KVM splits a 2 MiB EPT mapping into 512 4 KiB ones
wherever the guest executes code, and a recovery thread re-merges 1/ratio of the split ones
every period.  Where a guest executes from (kernel text, modules, the page-cache pages of every
binary it runs) moves with each boot and each process started, so how much of a guest's memory
the TLB reaches through 2 MiB mappings is not fixed.  This records it next to the runs.

  sudo bench/cmpbench/kvmstat.py <interval_s> <seconds>     (lines on stdout)
  sudo bench/cmpbench/kvmstat.py once                       one sample of every running VM
  bench/cmpbench/kvmstat.py window <file> <t0> <t1>         from a file of samples: each VM's
                                                            mappings at the first and last sample
                                                            inside [t0, t1] (epoch seconds) and
                                                            its counters' rates between them
  sudo bench/cmpbench/kvmstat.py rates <seconds>            every counter KVM keeps for each
                                                            VM, read twice <seconds> apart:
                                                            each one that moved, per second

One line per VM per sample:

  <epoch> <vm> pages_4k=<n> pages_2m=<n> pages_1g=<n> nx_lpage_splits=<n> exits=<n>
        halt_exits=<n> halt_attempted_poll=<n> halt_successful_poll=<n> halt_wakeup=<n>

pages_* (EPT mappings by size) and nx_lpage_splits (2 MiB mappings split for execution, not yet
recovered) are levels now; exits and halt_* count since the VM started.  Needs root: the VM's
statistics are in debugfs (/sys/kernel/debug/kvm/<qemu pid>-<fd>/) and its name in
/run/libvirt/qemu/<vm>.pid.  Reads nothing of any process (no /proc/<pid>/ files).
"""
import glob
import os
import sys
import time

KVM = "/sys/kernel/debug/kvm"
STATS = ("pages_4k", "pages_2m", "pages_1g", "nx_lpage_splits", "exits", "halt_exits",
         "halt_attempted_poll", "halt_successful_poll", "halt_wakeup")


def names():
    """{qemu pid: vm name} from libvirt's pid files."""
    out = {}
    for f in glob.glob("/run/libvirt/qemu/*.pid"):
        try:
            out[open(f).read().strip()] = os.path.basename(f)[:-4]
        except OSError:
            pass
    return out


def sample():
    vm = names()
    t = time.time()
    lines = []
    for d in sorted(glob.glob(os.path.join(KVM, "*-*"))):
        pid = os.path.basename(d).split("-")[0]
        vals = []
        for s in STATS:
            try:
                vals.append(f"{s}={open(os.path.join(d, s)).read().strip()}")
            except OSError:
                vals.append(f"{s}=?")
        lines.append(f"{t:.3f} {vm.get(pid, 'pid' + pid)} {' '.join(vals)}")
    return lines


def every_counter():
    """{vm: {stat: value}} over every single-number file in each VM's debugfs directory."""
    vm = names()
    out = {}
    for d in sorted(glob.glob(os.path.join(KVM, "*-*"))):
        pid = os.path.basename(d).split("-")[0]
        vals = {}
        for f in os.listdir(d):
            p = os.path.join(d, f)
            if not os.path.isfile(p):
                continue
            try:
                v = open(p).read().strip()
            except OSError:
                continue
            if v.lstrip("-").isdigit():
                vals[f] = int(v)
        out[vm.get(pid, "pid" + pid)] = vals
    return out


def rates(secs):
    a, t0 = every_counter(), time.monotonic()
    time.sleep(secs)
    b, t1 = every_counter(), time.monotonic()
    for vm in sorted(b):
        moved = {k: (v - a.get(vm, {}).get(k, v)) / (t1 - t0) for k, v in b[vm].items()}
        print(f"== {vm} over {t1 - t0:.1f}s")
        for k, r in sorted(moved.items(), key=lambda x: -abs(x[1])):
            if r:
                print(f"   {k:28s} {r:12.1f}/s   now {b[vm][k]}")


def window(path, t0, t1):
    rows = {}
    for line in open(path):
        p = line.split()
        if len(p) < 3:
            continue
        try:
            t = float(p[0])
        except ValueError:
            continue
        if t0 <= t <= t1:
            d = {k: int(v) for k, _, v in (kv.partition("=") for kv in p[2:]) if v.isdigit()}
            rows.setdefault(p[1], []).append((t, d))
    if not rows:
        sys.exit(f"KVMSTAT_FAIL: no samples in {path} between {t0} and {t1}")
    for vm in sorted(rows):
        (ta, a), (tb, b) = rows[vm][0], rows[vm][-1]
        span = tb - ta
        lvl = " ".join(f"{k}={a.get(k)}->{b.get(k)}" for k in
                       ("pages_4k", "pages_2m", "nx_lpage_splits"))
        rate = " ".join(f"{k}={(b[k] - a[k]) / span:.0f}/s" for k in
                        ("exits", "halt_exits", "halt_successful_poll", "halt_wakeup")
                        if span > 0 and k in a and k in b)
        print(f"   kvm {vm:8s} {span:5.1f}s {lvl} {rate}")


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "window":
        window(sys.argv[2], float(sys.argv[3]), float(sys.argv[4]))
        return
    if len(sys.argv) == 3 and sys.argv[1] == "rates":
        rates(float(sys.argv[2]))
        return
    if sys.argv[1:] == ["once"]:
        print("\n".join(sample()))
        return
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    step, secs = float(sys.argv[1]), float(sys.argv[2])
    end = time.monotonic() + secs
    while time.monotonic() < end:
        for line in sample():
            print(line, flush=True)
        time.sleep(step)


if __name__ == "__main__":
    main()
