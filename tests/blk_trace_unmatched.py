#!/usr/bin/env python3
"""Where a block request waited, from an ftrace capture of the block events.

Reads a trace (plain or .gz) holding block_bio_queue, block_rq_insert,
block_rq_issue and block_rq_complete, follows each request on one device by
(sector, length) from queue to completion, and prints:

  - per size class (small <= 16 sectors, large otherwise): how long requests
    took from queue to issue and from issue to completion (p50/p99/max);
  - every request still outstanding at the end of the trace, the stage it
    reached and how long it had been there, oldest first.

A request that reached issue and never completed was sent to the driver and
not answered; one that never reached issue was held in the block layer.

  tests/blk_trace_unmatched.py <trace[.gz]> [--dev 8,0] [--top 30]
"""
import argparse
import collections
import gzip
import re

EV = re.compile(r"\s(\d+\.\d+): (block_bio_queue|block_rq_insert|block_rq_issue|block_rq_complete): "
                r"(\d+,\d+) (\S+) (?:\d+ )?(?:\([^)]*\) )?(\d+) \+ (\d+)")
STAGES = ["block_bio_queue", "block_rq_insert", "block_rq_issue", "block_rq_complete"]


def pct(v, p):
    if not v:
        return 0.0
    v = sorted(v)
    return v[min(len(v) - 1, int(p / 100.0 * len(v)))]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("trace")
    ap.add_argument("--dev", default="8,0")
    ap.add_argument("--top", type=int, default=30)
    a = ap.parse_args()
    op = gzip.open if a.trace.endswith(".gz") else open
    # (sector, length) -> list of open requests, each {stage: time, "rwbs": ...}
    open_reqs = collections.defaultdict(list)
    lat = {"small": {"q2i": [], "i2c": []}, "large": {"q2i": [], "i2c": []}}
    counts = collections.Counter()
    last = 0.0
    with op(a.trace, "rt", errors="replace") as f:
        for ln in f:
            m = EV.search(ln)
            if not m or m.group(3) != a.dev:
                continue
            t, ev, rwbs, sec, n = float(m.group(1)), m.group(2), m.group(4), int(m.group(5)), int(m.group(6))
            last = max(last, t)
            counts[ev] += 1
            key = (sec, n)
            if ev == "block_bio_queue":
                open_reqs[key].append({"block_bio_queue": t, "rwbs": rwbs})
                continue
            lst = open_reqs.get(key)
            if not lst:
                # a merged or pre-trace request: track from here
                open_reqs[key].append({ev: t, "rwbs": rwbs})
                lst = open_reqs[key]
            r = next((x for x in lst if ev not in x), lst[-1])
            r[ev] = t
            if ev == "block_rq_complete":
                cls = "small" if n <= 16 else "large"
                q = r.get("block_bio_queue", r.get("block_rq_insert"))
                if q is not None and "block_rq_issue" in r:
                    lat[cls]["q2i"].append(r["block_rq_issue"] - q)
                if "block_rq_issue" in r:
                    lat[cls]["i2c"].append(t - r["block_rq_issue"])
                lst.remove(r)
                if not lst:
                    del open_reqs[key]
    print(f"device {a.dev}: events {dict(counts)}; trace ends at {last:.3f}")
    for cls in ("small", "large"):
        for k in ("q2i", "i2c"):
            v = lat[cls][k]
            print(f"  {cls:5s} {k}: n={len(v):6d} p50={pct(v, 50) * 1000:8.1f}ms p99={pct(v, 99) * 1000:8.1f}ms max={max(v) * 1000 if v else 0:8.1f}ms")
    outs = []
    for (sec, n), lst in open_reqs.items():
        for r in lst:
            stage = max((s for s in STAGES if s in r), key=STAGES.index)
            outs.append((last - r[stage], stage, sec, n, r.get("rwbs", "?"), r))
    outs.sort(reverse=True)
    print(f"outstanding at trace end: {len(outs)} (oldest first, top {a.top})")
    for age, stage, sec, n, rwbs, r in outs[:a.top]:
        q = r.get("block_bio_queue")
        print(f"  age={age:7.3f}s last_stage={stage:17s} {rwbs:4s} sector={sec} +{n}"
              + (f" queued_at={q:.3f}" if q is not None else ""))


if __name__ == "__main__":
    main()
