#!/usr/bin/env python3
"""One line per md-* run across several rows: its rates beside what every node, the drive and
KVM were doing during each phase, so a rate that moved between rows (or boots) can be read
against what moved with it.

  bench/cmpbench/mdrows.py [--hostdisk F] [--kvmstat F] [--turbostat F] [--imc F] [--vcpu F] [--wl md-shared] <invocation-dir>...

Per run: the reported rates (report.py: create is mdtest's stonewall figure), then per phase
and node the node's own read latency (the whole iSCSI path), write latency and CPU seconds
(user+sys, all vCPUs) from node/mdsnap.sh, the drive's read latency over the phase from a
hostdisk.py file, and from a kvmstat.py file each guest's EPT mappings (4K/2M count, NX splits)
at the phase's start.  Fields a run did not record print as '-'.
"""
import argparse
import glob
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import imcstat  # noqa: E402
import mdphase  # noqa: E402
import report  # noqa: E402
import vcpustat  # noqa: E402


def kvm_at(path, t):
    """{vm: (pages_4k, pages_2m, nx_lpage_splits)} from the last sample at or before t."""
    best = {}
    if not path:
        return best
    for line in open(path):
        p = line.split()
        if len(p) < 3:
            continue
        try:
            ts = float(p[0])
        except ValueError:
            continue
        if ts <= t:
            d = dict(kv.partition("=")[::2] for kv in p[2:])
            best[p[1]] = (d.get("pages_4k", "-"), d.get("pages_2m", "-"), d.get("nx_lpage_splits", "-"))
    return best


# pin.sh's layout for two 3-vCPU guests, for a row that did not record its own
CORE_GROUPS = (("vcpus", range(2, 8)), ("io", (8, 9)), ("vdisk", (10, 11)), ("iscsi", (12, 13)))


def core_groups(inv):
    """The host cores' roles in this row, from its config.txt PIN_APPLIED line (pin.sh), plus
    'sib': the hyperthread siblings of the vCPU cores, which pin.sh leaves to the host."""
    try:
        line = next(x for x in open(os.path.join(inv, "config.txt")) if x.startswith("PIN_APPLIED "))
    except (OSError, StopIteration):
        return CORE_GROUPS
    groups = []
    for kv in line.split()[1:]:
        k, _, v = kv.partition("=")
        a, _, b = v.partition("-")
        if a.isdigit() and b.isdigit():
            groups.append((k, range(int(a), int(b) + 1)))
    sib = []
    for c in dict(groups).get("vcpus", ()):
        try:
            s = open(f"/sys/devices/system/cpu/cpu{c}/topology/thread_siblings_list").read().strip()
        except OSError:
            continue
        sib += [int(x) for x in s.split(",") if x.isdigit() and int(x) != c]
    if sib:
        groups.append(("sib", sib))
    return tuple(groups) or CORE_GROUPS


def turbo_window(path, t0, t1, groups=CORE_GROUPS):
    """Per core group over [t0, t1]: busy% and busy-weighted MHz from a turbostat file (columns
    found by its header: Time_Of_Day_Seconds, CPU, Busy%, Bzy_MHz), and each vCPU and sibling
    core's own busy%."""
    acc, per, idx = {}, {}, None
    for line in open(path):
        p = line.split()
        if p and p[0] == "Time_Of_Day_Seconds":
            idx = {name: i for i, name in enumerate(p)}
            continue
        if not idx or len(p) != len(idx) or not p[idx["CPU"]].isdigit():
            continue
        try:
            t, cpu = float(p[idx["Time_Of_Day_Seconds"]]), int(p[idx["CPU"]])
            busy, mhz = float(p[idx["Busy%"]]), float(p[idx["Bzy_MHz"]])
        except (ValueError, KeyError):
            continue
        if t0 <= t <= t1:
            for g, cores in groups:
                if cpu in cores:
                    a = acc.setdefault(g, [0.0, 0.0, 0])
                    a[0] += busy
                    a[1] += busy * mhz
                    a[2] += 1
                    if g in ("vcpus", "sib"):
                        c = per.setdefault(cpu, [0.0, 0])
                        c[0] += busy
                        c[1] += 1
    s = " ".join(f"{g}:{a[0] / a[2]:.0f}%@{a[1] / a[0]:.0f}MHz" for g, a in
                 ((g, acc[g]) for g, _ in groups if g in acc) if a[0] and a[2])
    if per:
        s += " cores " + ",".join(f"{c}={v[0] / v[1]:.0f}%" for c, v in sorted(per.items()))
    return s


def run_line(inv, rdir, wl, hfile, kfile, tfile=None, ifile=None, vfile=None):
    m = report.metrics(rdir, wl)
    rates = " ".join(f"{k}={v['agg']:.1f}" for k, v in m.items()
                     if isinstance(v, dict) and isinstance(v.get("agg"), (int, float)))
    out = [f"{os.path.basename(os.path.normpath(inv))}/{os.path.basename(rdir)} {rates}"]
    nodes = {}
    for f in sorted(glob.glob(os.path.join(rdir, "mdsnap.*"))):
        ps = mdphase.pairs(mdphase.parse(f))
        if ps:
            nodes[f.rsplit(".", 1)[1]] = ps
    names = mdphase.phase_names(rdir)
    for i, name in enumerate(names):
        spans = [v[i] for v in nodes.values() if i < len(v)]
        if not spans:
            continue
        t0 = min(p[0]["t"] for p in spans)
        t1 = max(p[1]["t"] for p in spans)
        cells = []
        for n, v in nodes.items():
            if i >= len(v):
                continue
            a, b = v[i]
            d = {k: b[k] - a[k] for k in b if k in a and isinstance(b[k], int)}
            rl = f"{d['read_ms'] / d['reads'] * 1000:.0f}" if d.get("reads") and "read_ms" in d else "-"
            wl_ = f"{d['write_ms'] / d['writes'] * 1000:.0f}" if d.get("writes") and "write_ms" in d else "-"
            cpu = f"{(d['cpu_user'] + d['cpu_sys']) / 100:.1f}" if "cpu_sys" in d else "-"
            cells.append(f"{n}:r{rl}/w{wl_}us/cpu{cpu}s")
        drive = "-"
        if hfile:
            hw = mdphase.host_window(hfile, t0, t1)
            drive = next((x.split("=")[1] for x in hw.split() if x.startswith("read_lat=")), "-")
        kv = kvm_at(kfile, t0)
        kvs = " ".join(f"{vm}:4k={a}/2m={b}/nx={c}" for vm, (a, b, c) in sorted(kv.items()))
        out.append(f"   {name:7s} {t1 - t0:6.1f}s {' '.join(cells)} drive:r{drive} {kvs}")
        if tfile:
            out.append(f"   {'':7s} host cores {turbo_window(tfile, t0, t1, core_groups(inv))}")
        if ifile:
            # the bench guests' memory is bound to node 0, i.e. socket 0's channels
            out.append(f"   {'':7s} {imcstat.window(ifile, t0, t1, 'S0')}")
        if vfile:
            # the vCPU each node's mdtest rank ran on (mdsnap's rank_cpu at the phase's start)
            for n, v in nodes.items():
                rc = re.search(r"\brank_cpu=(\d+)", v[i][0].get("at", "")) if i < len(v) else None
                if rc:
                    out.append(f"   {'':7s} {vcpustat.window(vfile, n, rc.group(1), t0, t1)}")
    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--hostdisk")
    ap.add_argument("--kvmstat")
    ap.add_argument("--turbostat", help="turbostat samples of the bench cores (busy%% and MHz per core group)")
    ap.add_argument("--imc", help="imcstat.py samples: each memory channel's share of socket 0's DRAM reads")
    ap.add_argument("--vcpu", help="vcpustat.py samples: guest-mode cycles, instructions and misses of each rank's vCPU")
    ap.add_argument("--wl", default="md-shared")
    ap.add_argument("rows", nargs="+")
    a = ap.parse_args()
    for inv in a.rows:
        for rdir in sorted(glob.glob(os.path.join(inv, a.wl, "r*"))):
            ok, why, _ = report.gate_ok(rdir)
            if not ok:
                print(f"{os.path.basename(os.path.normpath(inv))}/{os.path.basename(rdir)} FAIL {why}")
                continue
            print(run_line(inv, rdir, a.wl, a.hostdisk, a.kvmstat, a.turbostat, a.imc, a.vcpu))


if __name__ == "__main__":
    main()
