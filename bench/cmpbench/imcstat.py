#!/usr/bin/env python3
"""Each socket's DRAM traffic per memory channel and its uncore clock, sampled over time (the
host's uncore IMC and CBo counters, through perf).

clyde's sockets each carry three 16 GB DIMMs on four channels: two on home agent 0 (uncore_imc_0,
uncore_imc_1) and one on home agent 1's second channel (uncore_imc_5; uncore_imc_4 has no DIMM).
The memory controller cannot interleave that evenly, so different ranges of a node's memory sit
on different channels, and which ranges back a guest's RAM is decided when the guest boots.  The
share of a run's DRAM traffic each channel carried shows where the guest's memory sits.

The uncore (the last-level cache, the ring and the memory controllers' front end) runs on a clock
of its own, which the CPU's power control moves between 1.2 and 2.7 GHz by itself
(intel_uncore_frequency's limits; this CPU reports no current value), so a run bound on cache and
memory latency is as fast as that clock was during it.  CBo 0's clock ticks (event 0x00) over an
interval give each socket's uncore MHz.

  sudo bench/cmpbench/imcstat.py <interval_s> <seconds>        (lines on stdout)
  bench/cmpbench/imcstat.py window <file> <t0> <t1> [S<n>]     per channel inside [t0, t1] (epoch
                                                               seconds): MiB read and written,
                                                               each channel's share of the reads,
                                                               and the uncore's mean and lowest MHz

One line per socket per interval, stamped with the interval's end:

  <epoch> S<n> imc_0=<read MiB>/<write MiB> imc_1=... imc_4=... imc_5=... unc_mhz=<n>

Needs root (perf_event_paranoid); reads nothing of any process.
"""
import glob
import os
import subprocess
import sys
import time


def channels():
    return sorted(os.path.basename(d)[len("uncore_"):] for d in glob.glob("/sys/bus/event_source/devices/uncore_imc_*"))


def sample(interval_s, seconds):
    chans = channels()
    if not chans:
        sys.exit("imcstat: no uncore_imc PMUs")
    ev = ",".join(f"uncore_{c}/cas_count_{d}/" for c in chans for d in ("read", "write"))
    ev += ",uncore_cbox_0/event=0x0/"
    cmd = ["perf", "stat", "-a", "--per-socket", "-I", str(int(interval_s * 1000)), "-x,", "-e", ev,
           "--", "sleep", str(seconds)]
    t0 = time.time()
    p = subprocess.Popen(cmd, stderr=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
    cur, prev, acc = None, 0.0, {}

    def flush():
        for sock in sorted(acc):
            vals = acc[sock]
            cells = " ".join(f"{c}={vals.get((c, 'read'), 0):.2f}/{vals.get((c, 'write'), 0):.2f}" for c in chans)
            unc = vals.get("clockticks", 0) / max(cur - prev, 1e-9) / 1e6
            print(f"{t0 + cur:.3f} {sock} {cells} unc_mhz={unc:.0f}", flush=True)

    for line in p.stderr:
        f = line.strip().split(",")
        if len(f) < 6 or not f[1].startswith("S"):
            continue
        try:
            rel, sock, val, event = float(f[0]), f[1], float(f[3]), f[5]
        except ValueError:
            continue
        if rel != cur:
            if cur is not None:
                flush()
                prev = cur
            cur, acc = rel, {}
        # uncore_imc_0/cas_count_read/ -> ("imc_0", "read"); uncore_cbox_0/event=0x0/ -> clockticks
        name = event.split("/")[0][len("uncore_"):]
        if name.startswith("cbox"):
            acc.setdefault(sock, {})["clockticks"] = val
            continue
        acc.setdefault(sock, {})[(name, event.split("/")[1].rsplit("_", 1)[1])] = val
    if cur is not None:
        flush()
    p.wait()


def window(path, t0, t1, sock="S0"):
    rd, wr, unc, n = {}, {}, [], 0
    for line in open(path):
        p = line.split()
        if len(p) < 3 or p[1] != sock:
            continue
        try:
            t = float(p[0])
        except ValueError:
            continue
        if not t0 < t <= t1 + 0.5:
            continue
        n += 1
        for kv in p[2:]:
            c, _, v = kv.partition("=")
            if c == "unc_mhz":
                unc.append(float(v))
                continue
            r, _, w = v.partition("/")
            rd[c] = rd.get(c, 0.0) + float(r)
            wr[c] = wr.get(c, 0.0) + float(w)
    tot = sum(rd.values())
    if not n or not tot:
        return f"imc {sock} -"
    shares = " ".join(f"{c}={100 * rd[c] / tot:.1f}%" for c in sorted(rd) if rd[c])
    clock = f" uncore {sum(unc) / len(unc):.0f} MHz (lowest {min(unc):.0f})" if unc else ""
    return f"imc {sock} {n} samples read {tot / 1024:.2f} GiB [{shares}] written {sum(wr.values()) / 1024:.2f} GiB{clock}"


def main():
    a = sys.argv[1:]
    if len(a) >= 4 and a[0] == "window":
        print(window(a[1], float(a[2]), float(a[3]), *(a[4:5])))
    elif len(a) == 2:
        sample(float(a[0]), int(a[1]))
    else:
        print(__doc__)
        sys.exit(2)


if __name__ == "__main__":
    main()
