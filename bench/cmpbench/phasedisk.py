#!/usr/bin/env python3
"""What clyde's drive did during each timed phase of a run, beside what the guest saw.

A cold tree walk is a chain of reads, so its time is the number of reads times how long each
took, plus the walk's own CPU.  The guest's read latency (tree.sh's read_us: its block layer,
request start to completion) holds the whole path: the guest's iSCSI initiator, the virtio NIC,
clyde's TCP stack and SCST, the host filesystem under the LUN image and the drive.  The drive's
own latency, from clyde's /proc/diskstats over the same window, splits that path in two: when a
phase's time moves between runs, this says whether the drive's reads slowed or the path to it.

  bench/cmpbench/phasedisk.py <hostdisk-file> <run-dir>...

<hostdisk-file> is bench/cmpbench/hostdisk.py's output for the disk under the LUN, sampled while
the runs ran (its clock is clyde's; each guest's clock is set from clyde's when it is restored).
<run-dir> is a run's r<k>/ directory or anything above it; every timed line found below it with
t0= and t1= (tree.sh's TREE lines, integrity's COPY lines) is reported, in time order:

  <run> <op> s=<phase s> g_reads= g_read_us= h_reads= h_read_us= path_us= h_writes= h_write_us=

h_* are the drive's reads and writes completed between the last sample at or before t0 and the
first at or after t1, and their mean latency; path_us is the guest's mean read latency less the
drive's, what the rest of the path added to each read.  A window with any sample missing on
either side is reported as NO_SAMPLES rather than judged.
"""
import bisect
import os
import re
import sys


def load_samples(path):
    out = []
    for line in open(path):
        p = line.split()
        if not p:
            continue
        try:
            t = float(p[0])
            kv = dict(x.split("=", 1) for x in p[1:])
            out.append((t, int(kv["reads"]), int(kv["read_ms"]), int(kv["writes"]), int(kv["write_ms"])))
        except (ValueError, KeyError):
            continue
    return out


def phases(top):
    """(t0, t1, run, op, s, g_reads, g_read_us) for every timed line below top."""
    found = []
    for d, _, files in os.walk(top):
        for f in files:
            path = os.path.join(d, f)
            try:
                text = open(path, errors="replace").read()
            except OSError:
                continue
            for line in text.splitlines():
                if " t0=" not in line or " t1=" not in line:
                    continue
                kv = dict(m.groups() for m in re.finditer(r"(\w+)=(\S+)", line))
                try:
                    t0, t1 = float(kv["t0"]), float(kv["t1"])
                except (KeyError, ValueError):
                    continue
                op = kv.get("op") or line.split()[0]
                rel = os.path.relpath(path, top)
                found.append((t0, t1, rel, op, kv.get("s", "?"), kv.get("reads"), kv.get("read_us")))
                # integrity's COPY line also splits at tar_end: the extraction, then the syncfs
                # that writes out what the extraction left dirty
                if "tar_end" in kv:
                    try:
                        te = float(kv["tar_end"])
                    except ValueError:
                        continue
                    found.append((t0, te, rel, op + ".extract", f"{te - t0:.3f}", None, None))
                    found.append((te, t1, rel, op + ".sync", f"{t1 - te:.3f}", None, None))
    return sorted(found)


def window(samples, times, t0, t1):
    i = bisect.bisect_right(times, t0) - 1
    j = bisect.bisect_left(times, t1)
    if i < 0 or j >= len(samples):
        return None
    a, b = samples[i], samples[j]
    return b[0] - a[0], b[1] - a[1], b[2] - a[2], b[3] - a[3], b[4] - a[4]


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    samples = load_samples(sys.argv[1])
    if not samples:
        sys.exit(f"PHASEDISK_FAIL: no samples in {sys.argv[1]}")
    times = [s[0] for s in samples]
    for top in sys.argv[2:]:
        for t0, t1, rel, op, s, g_reads, g_read_us in phases(top):
            w = window(samples, times, t0, t1)
            head = f"{os.path.basename(os.path.normpath(top))}/{rel} {op} s={s}"
            if w is None:
                print(f"{head} NO_SAMPLES (t0={t0:.3f} t1={t1:.3f} outside {times[0]:.3f}..{times[-1]:.3f})")
                continue
            span, hr, hrms, hw, hwms = w
            h_read_us = hrms * 1000.0 / hr if hr else 0.0
            h_write_us = hwms * 1000.0 / hw if hw else 0.0
            g = ""
            path_us = ""
            if g_reads is not None and g_read_us is not None:
                g = f" g_reads={g_reads} g_read_us={g_read_us}"
                if hr:
                    path_us = f" path_us={float(g_read_us) - h_read_us:.1f}"
            print(f"{head}{g} h_reads={hr} h_read_us={h_read_us:.1f}{path_us} "
                  f"h_writes={hw} h_write_us={h_write_us:.1f} window_s={span:.2f}")


if __name__ == "__main__":
    main()
