#!/usr/bin/env python3
"""What the AG locks did around each stalled operation of a devtree run with probes on.

  ag_stall_timeline.py <run dir>/devtree/r1 [--ag] [--lines N]

Reads kmsg.<node> (integrity/wl/devtree.sh, CMPBENCH_MXFS_PROBES) and opwatch.<node>.  Every node's
kernel clock is put on wall time through the realns= / realms= its own lines carry.  Prints
  EVENT  shutdowns, dead peers and recoveries on any node, in order
  STALL  each OPSTALL: node, start, age, the kernel function it waited in, then what that node's
         rsync logged of its AG waits in the window (attempts that got no grant, unanswered no-queue
         tries, slow AG walks, fresh grants with their wait)
  --ag   for the AG each stall waited on longest, every grant, release tail and refusal of it on
         every node in the window
"""
import argparse
import collections
import glob
import os
import re
import time

EV = re.compile(r"P131-INVAL-REFUSED|Shutting down|hutting down|P-SESSION-POISON|P-TCP-PEER-DEAD|P-PEER-DEAD|"
                r"P-FENCE-OK|P-RECOV\w*-(?:DONE|START|BEGIN)|P-WITHDRAW-QUEUE|declared dead|replay (?:done|complete)|P-SUSPECT")


def hms(t):
    return time.strftime("%H:%M:%S", time.gmtime(t)) + ".%03d" % (t % 1 * 1000)


def load(d):
    lines = collections.defaultdict(list)
    for f in sorted(glob.glob(d + "/kmsg.*")):
        node, raw, offs = f.rsplit(".", 1)[1], [], []
        for line in open(f, errors="replace"):
            m = re.match(r"\[\s*([\d.]+)\] (.*)", line)
            if not m:
                continue
            t, s = float(m[1]), m[2]
            raw.append((t, s))
            r = re.search(r"P12-AGREL-STAGES.* realns=(\d{19})", s)
            if r:
                offs.append(int(r[1]) / 1e9 - t)
        if not offs:
            print("NOCLOCK %s" % node)
            continue
        offs.sort()
        off = offs[len(offs) // 2]
        lines[node] = [(t + off, s) for t, s in raw]
    return lines


def num(key, s):
    m = re.search(r"\b%s=(-?\d+)" % key, s)
    return int(m[1]) if m else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dir")
    ap.add_argument("--ag", action="store_true")
    ap.add_argument("--lines", type=int, default=40)
    a = ap.parse_args()
    lines = load(a.dir)
    ev = sorted((t, n, s) for n, ls in lines.items() for t, s in ls if EV.search(s))
    last = None
    for t, n, s in ev:
        key = (n, s[:40])
        if key != last:
            print("EVENT %s %s %s" % (hms(t), n, s[:170]))
        last = key
    for f in sorted(glob.glob(a.dir + "/opwatch.*")):
        node = f.rsplit(".", 1)[1]
        for line in open(f, errors="replace"):
            m = re.match(r"OPSTALL (\S+) tid=(\d+) comm=(\S+) syscall=(\d+) age_s=([\d.]+) (.*)", line)
            if not m:
                continue
            end = time.mktime(time.strptime(m[1], "%Y-%m-%dT%H:%M:%SZ")) - time.timezone
            t0 = end - float(m[5])
            fns = [x for x in re.findall(r"(\w+)(?:\.\w+)*\+0x", m[6])
                   if not re.search(r"^(msleep|pending_wait|mxfs_pal|dlm_lock|do_sys|x64)", x)]
            print("\nSTALL %s from %s to %s+ call=%s in %s" % (node, hms(t0), hms(end), m[4], " < ".join(fns[1:6])))
            c, per = collections.Counter(), collections.Counter()
            for t, s in lines[node]:
                if not t0 - 0.5 <= t <= end + 0.5 or "comm=" + m[3] not in s:
                    continue
                k = re.search(r"mxfs: (P[\w-]+)", s)
                if not k:
                    continue
                k, ag = k[1], num("ag", s)
                if k == "P-ACQ-ATTEMPT-SLOW" and num("type", s) == 3:
                    c["attempt ag=%s rc=%s left=.. master=%s" % (ag, num("rc", s), num("master", s))] += 1
                    per[ag] += num("att_ms", s)
                elif k == "P-ACQ-NOQUEUE-UNANSWERED":
                    c["unanswered ag=%s master=%s" % (ag, num("master", s))] += 1
                    per[ag] += 1000
                elif k == "P-AG-FRESH-GRANT":
                    c["granted ag=%s wait_ms=%s" % (ag, num("wait_ms", s))] += 1
                elif k in ("P-ALLOC-WALK-SLOW", "P270-AGRESTART-LOOP"):
                    c["%s ms=%s mute=%s" % (k, num("ms", s), num("mute", s))] += 1
            for k, n in c.most_common(12):
                print("   %3d %s" % (n, k))
            if not a.ag or not per:
                continue
            ag = per.most_common(1)[0][0]
            got = sorted((t, n, s) for n, ls in lines.items() for t, s in ls
                         if t0 - 6 <= t <= end + 5 and num("ag", s) == ag and
                         re.search(r"P-AG-FRESH-GRANT|HANDOFF-TAIL|P67-|P-RREQ-(NOQ|DEC)|P12-AGREL-STAGES|P-RRQ-SLOW", s))
            print("   AG %s on every node, %d lines:" % (ag, len(got)))
            for t, n, s in got[:a.lines]:
                print("     %s %-6s %s" % (hms(t), n, re.sub(r"mxfs: | -- .*| realns=\d+", "", s)[:210]))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
