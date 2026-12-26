#!/usr/bin/env python3
"""rrc_lap_decompose.py -- the per-lap phase decomposition of a 4-node network-partition lap
queue (tests/net_partition_minority_lap.sh run through tools' lap queue), as
D-3PLUS-NODE-SURVIVOR-STALL-OVER-30S-WHEN-THE-REPLAYERS-STORAGE-IS-SLOW's READs require it.

Usage: tests/rrc_lap_decompose.py /mxfs/evidence/lapq_<label>.log [lap ...]

For each lap whose console (/mxfs/evidence/lapq_<label>_<lap>.console) carries a RESULT line:
the arm (the MXFS_EXTRA_MODARGS the queue log shows for it), the lap's verdict and survivor
stalls, the rig's sda write-back throttle at the lap's start and at the cut, and, in ms after
the cut on one clock (each node's kernel time plus the median of realns - kernel time over its
own window; the cut is the median of the survivors' NPM-CUT lines):

  detection  X's first lost peer link, P-TCP-MINORITY-SEEN count and first, P-TCP-MINORITY-HOLD
             count, P-TCP-MINORITY-WITHDRAW, P163-WITHDRAW-STAMP and its via=, the first
             survivor's P163-WITHDRAW-SEEN
  seal       P236-FENCE-CERTIFIED (node), P-RMAN-COLLECT-TAUTH ms=, P236-FENCE-SEALED
  replay     'elected' (node, and whether it is the prover), P-FRSTAB-CERT-ARM /
             -CERT-SEEN-ARM / -PREFETCH / -EARLY-DROPPED, P-FRSTAB-STABLE's walls, the
             replay's completion, P163-RECOVERY-COMPLETE and its step walls
  tail       per survivor: P163-RECOVERED (or its own RECOVERY-COMPLETE) and its lag after the
             first COMPLETE, the 'why=view-change' hand-offs and 'status=12' bounces after it,
             and its stalled operation (the op in load_<node>/ops.log spanning the cut with the
             longest duration): start and end after the cut, and its end after the RECOVERED line

Every number names the file and line it came from.  Read-only; prints to stdout.
"""
import glob
import gzip
import os
import re
import statistics
import sys

EV = "/mxfs/evidence"
KS = re.compile(r"^\[\s*(\d+\.\d+)\]")
RN = re.compile(r"realns=(\d+)")


def open_text(path):
    """path, or its .gz once tests/lib/queue_compress.sh (QUEUE DONE) or tools/compress_evidence.py replaced it"""
    if not os.path.exists(path) and os.path.exists(path + ".gz"):
        return gzip.open(path + ".gz", "rt", errors="replace")
    return open(path, errors="replace")


def exists_text(path):
    return os.path.exists(path) or os.path.exists(path + ".gz")


def load(path):
    out = []
    with open_text(path) as f:
        for i, line in enumerate(f, 1):
            m = KS.match(line)
            out.append((i, float(m.group(1)) if m else None, line.rstrip("\n")))
    return out


def offset(lines):
    d = [int(RN.search(l).group(1)) / 1e9 - k for _, k, l in lines if k is not None and RN.search(l)]
    return (statistics.median(d), len(d)) if d else (None, 0)


def lap_dirs(label):
    out = {}
    for c in glob.glob(f"{EV}/{label}_*.console"):
        m = re.search(rf"{re.escape(label)}_(\d+)\.console$", c)
        if not m:
            continue
        txt = open(c, errors="replace").read()
        if not re.search(r"^RESULT", txt, re.M):
            continue
        ev = re.findall(r"evidence=(/mxfs/evidence/net_partition_minority/\S+)", txt)
        if ev:
            out[int(m.group(1))] = (c, ev[-1], re.search(r"^RESULT.*$", txt, re.M).group(0))
    return out


def arms(qlog):
    out = {}
    if not os.path.exists(qlog):
        return out
    for line in open(qlog, errors="replace"):
        m = re.search(r"QUEUE lap=(\d+) starting.*?cmd=\[(.*)", line)
        if m:
            a = re.search(r'MXFS_EXTRA_MODARGS="([^"]*)"', m.group(2))
            out[int(m.group(1))] = a.group(1) if a else "DEFAULTS"
    return out


def decompose(lap, arm, console, d, result):
    print(f"\n######## lap {lap}  arm={arm}")
    print(f"  dir={d}")
    print(f"  {result[:400]}")
    with open_text(f"{d}/summary.txt") as f:
        summ = f.read()
    for tag in ("RIG_SDA_IO", "AT_CUT RIG_SDA_IO"):
        m = re.search(rf"\] {tag} .*?wbt_lat_usec=(\S+)", summ)
        print(f"  {tag.split()[0] if tag != 'RIG_SDA_IO' else 'START'} wbt_lat_usec={m.group(1) if m else 'NOT LOGGED'}")
    x = re.search(r" x=(\S+) ", result).group(1)
    # The survivors are whatever nodes the pool gave the lap: every win_end_<node>.txt but X's.  A fixed node list
    # silently decomposed nothing once the pool handed out test1-test4 (lapq_rrc4w1).
    survivors = sorted(set(n for n in (re.sub(r"^win_end_(.*)\.txt(\.gz)?$", r"\1", os.path.basename(p))
                                       for p in glob.glob(f"{d}/win_end_*.txt") + glob.glob(f"{d}/win_end_*.txt.gz"))
                           if n != x))
    files = {x: f"win_after_{x}.txt"}
    files.update({n: f"win_end_{n}.txt" for n in survivors})
    W, off = {}, {}
    for n, f in files.items():
        p = f"{d}/{f}"
        if not exists_text(p):
            print(f"  MISSING {f}")
            continue
        W[n] = load(p)
        off[n], k = offset(W[n])
        print(f"  clock {n}: {f} realns_lines={k} offset={off[n]}")
    if any(off.get(n) is None for n in W):
        print("  NO CLOCK for a node: decomposition skipped")
        return None

    def t(n, k):
        return (k + off[n]) * 1000.0

    cuts = []
    for n in survivors:
        for i, k, l in W[n]:
            if k is not None and "NPM-CUT-" in l:
                cuts.append(t(n, k))
                break
    if not cuts:
        print("  NO NPM-CUT line on a survivor: decomposition skipped")
        return None
    T0 = statistics.median(cuts)
    print(f"  cut: median of {len(cuts)} survivors' NPM-CUT, spread {max(cuts) - min(cuts):.0f} ms")

    def after_cut(n):
        seen = False
        for i, k, l in W[n]:
            if k is None:
                continue
            if not seen:
                seen = t(n, k) >= T0 - 1
                if not seen:
                    continue
            yield i, k, l

    def first(n, pat):
        rx = re.compile(pat)
        for i, k, l in after_cut(n):
            if rx.search(l):
                return i, t(n, k) - T0, l
        return None

    def count(n, pat, frm_ms=-1e18):
        rx = re.compile(pat)
        return sum(1 for i, k, l in after_cut(n) if t(n, k) - T0 >= frm_ms and rx.search(l))

    def show(label, n, hit, extra=""):
        if hit:
            i, ms, l = hit
            print(f"    {label:28} {n:6} {files[n]}:{i:<7} {ms:+9.0f}  {extra}")
        else:
            print(f"    {label:28} {n:6} NONE")

    rec = {"lap": lap, "arm": arm}
    print("  detection")
    show("X first lost peer link", x, first(x, r"peer: node \d+ disconnected|TCP peer \d+ disconnected"))
    print(f"    {'P-TCP-MINORITY-SEEN count':28} {x:6} {count(x, r'P-TCP-MINORITY-SEEN')}")
    print(f"    {'P-TCP-MINORITY-HOLD count':28} {x:6} {count(x, r'P-TCP-MINORITY-HOLD')}")
    show("P-TCP-MINORITY-SEEN first", x, first(x, r"P-TCP-MINORITY-SEEN"))
    h = first(x, r"P-TCP-MINORITY-WITHDRAW")
    show("P-TCP-MINORITY-WITHDRAW", x, h, (re.search(r"held_ms=\d+", h[2]).group(0) if h and re.search(r"held_ms=\d+", h[2]) else ""))
    h = first(x, r"P163-WITHDRAW-STAMP")
    show("P163-WITHDRAW-STAMP", x, h, (re.search(r"rc=-?\d+( via=\S+)?", h[2]).group(0) if h else ""))
    ws = [(n, first(n, r"P163-WITHDRAW-SEEN")) for n in survivors]
    ws = [(n, hh) for n, hh in ws if hh]
    if ws:
        n, hh = min(ws, key=lambda z: z[1][1])
        show("first survivor WITHDRAW-SEEN", n, hh)
        rec["seen"] = hh[1]
    else:
        print("    first survivor WITHDRAW-SEEN  NONE")
    print("  seal")
    prover = None
    for n in survivors:
        hh = first(n, r"P236-FENCE-CERTIFIED")
        if hh:
            prover = n
            show("P236-FENCE-CERTIFIED", n, hh)
            hc = first(n, r"P-RMAN-COLLECT-TAUTH")
            show("P-RMAN-COLLECT-TAUTH", n, hc, (re.search(r" ms=\d+", hc[2]).group(0).strip() if hc and re.search(r" ms=\d+", hc[2]) else ""))
            show("P236-FENCE-SEALED", n, first(n, r"P236-FENCE-SEALED"))
            break
    print("  replay")
    replayer = None
    for n in survivors:
        hh = first(n, r"mxfs: elected")
        if hh and first(n, r"foreign replay of slot \d+ complete"):
            replayer = n
            show("elected", n, hh, "prover" if n == prover else "NOT the prover")
    if not replayer:
        print("    replayer                     NONE found")
    else:
        n = replayer
        for tag in ("P-FRSTAB-CERT-ARM", "P-FRSTAB-CERT-SEEN-ARM", "P-FRSTAB-PREFETCH", "P-FRSTAB-EARLY-DROPPED"):
            show(tag, n, first(n, re.escape(tag) + r"\b"))
        hh = first(n, r"P-FRSTAB-STABLE")
        show("P-FRSTAB-STABLE", n, hh, " ".join(re.findall(r"(?:wall_ms|waited_ms|passes|trusted|early|prefetch\w*)=\S+", hh[2])) if hh else "")
        show("replay complete", n, first(n, r"foreign replay of slot \d+ complete"))
        hh = first(n, r"P163-RECOVERY-COMPLETE")
        show("P163-RECOVERY-COMPLETE", n, hh, hh[2][hh[2].index("ms: "):][:160] if hh and "ms: " in hh[2] else "")
        if hh:
            rec["complete"] = hh[1]
    print("  tail")
    c0 = rec.get("complete")
    worst = 0
    for n in survivors:
        hr = first(n, r"P163-RECOVERED") or first(n, r"P163-RECOVERY-COMPLETE")
        lag = (hr[1] - c0) if (hr and c0 is not None) else None
        vc = count(n, r"why=view-change", hr[1]) if hr else None
        s12 = count(n, r"status=12\b", hr[1]) if hr else None
        ops = []
        p = f"{d}/load_{n}/ops.log"
        if exists_text(p):
            for line in open_text(p):
                q = line.split()
                if len(q) >= 3 and q[0].isdigit() and q[1].isdigit():
                    ops.append((int(q[0]), int(q[1]), q[2], q[3] if len(q) > 3 else ""))
        span = [o for o in ops if o[0] <= T0 <= o[1]]
        op = max(span, key=lambda o: o[1] - o[0]) if span else None
        if op:
            worst = max(worst, op[1] - op[0])
        print(f"    {n:6} RECOVERED {files[n]}:{hr[0] if hr else '-'} at {hr[1]:+.0f} lag={lag:+.0f}" if hr and lag is not None
              else f"    {n:6} RECOVERED {'at %+.0f' % hr[1] if hr else 'NONE'}", end="")
        print(f"  view-change={vc} status12={s12}", end="")
        if op:
            print(f"  op={op[2]} {op[3]} dur={op[1] - op[0]} start={op[0] - T0:+.0f} end={op[1] - T0:+.0f}"
                  + (f" end-RECOVERED={op[1] - T0 - hr[1]:+.0f}" if hr else ""))
        else:
            print("  op=NONE spanning the cut")
    rec["worst"] = worst
    return rec


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    qlog = sys.argv[1]
    label = os.path.basename(qlog)[:-4] if qlog.endswith(".log") else os.path.basename(qlog)
    want = {int(a) for a in sys.argv[2:]}
    laps = lap_dirs(label)
    arm = arms(qlog)
    recs = []
    for lap in sorted(laps):
        if want and lap not in want:
            continue
        c, d, res = laps[lap]
        r = decompose(lap, arm.get(lap, "?"), c, d, res)
        if r:
            recs.append(r)
    print("\n######## summary (ms after the cut)")
    print(f"  {'lap':>4} {'first SEEN':>10} {'COMPLETE':>9} {'worst stall':>11}  arm")
    for r in recs:
        print(f"  {r['lap']:>4} {r.get('seen', float('nan')):>10.0f} {r.get('complete', float('nan')):>9.0f} "
              f"{r['worst']:>11}  {r['arm']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
