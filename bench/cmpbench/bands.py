#!/usr/bin/env python3
"""How much a benchmark test wanders on its own, and whether one run of it moved.

A test is qualified once: run twice from the defined starting state on the simplest filesystem
that runs it.  Every benchmark row starts its nodes from the guest saved for its filesystem
(vmsnap.sh) and a single run is judged against the previous row's, so the two qualifying runs
come from two rows (bench/cmpbench/qualify.sh: cmpbench.sh twice with CMPBENCH_REPS=1); two runs
inside one fresh boot agreed to 0.1% on md-shared create while fresh boots differed by up to 6%,
by where each boot put the guest's code.  Two runs that disagree
mean the test is broken and gets fixed; more runs would add nothing.  Two that agree pass it,
and every single run after that is itself compared with the run before, so a test that only
wanders now and then is caught the next time it runs.  The spread of the qualifying runs is the
test's own noise on this platform.  From then on every
filesystem gets one run, and a run is judged against that filesystem's previous run of the same
row: a move larger than the test's noise is a finding to explain, never a sample to average.

  bands.py qualify [--wl <w>[,<w>...]] <invocation-dir>...
                                                    record each metric's spread in bands.json,
                                                    over every passed run of every row given
                                                    (the rows must share one platform); with
                                                    --wl, only those workloads' bands
  bands.py prev <invocation-dir> <workload>         the newest earlier row beside it, on the same
                                                    platform, in which that workload passed:
                                                    what its single run is judged against
                                                    (exit 1 and nothing printed if none)
  bands.py spread <invocation-dir>...               print each run's gate and each metric's values
                                                    and spread, recording nothing
  bands.py verdict <bar_pct> <invocation-dir>...    exit 0 iff every run passed and every metric's
                                                    spread is within bar_pct (1 otherwise)
  bands.py check <invocation-dir> <previous-dir> [workload]
                                                    compare one run with the previous one;
                                                    exit 0 all within noise, 1 a deviation,
                                                    3 cannot judge (no band, other platform)
  bands.py show                                     the recorded bands

<invocation-dir> is one cmpbench.sh row: results/<track>/<row>/<N>n/<stamp>/.  Its platform is
config.txt's LUN, guest, code placement and pinning lines and the node kernel.  Two qualifying
rows on different platforms fail the verdict, and a run is compared only with a previous row on
the same platform, down to the saved guest it started from (GUEST SNAPSHOT: the same code on the
same physical pages); otherwise the check refuses instead of judging.

A band is kept under the platform without its code-placement lines (GUEST CODE, GUEST SNAPSHOT),
so a band qualified on one filesystem judges every filesystem's rows on the same nodes, each row
started from its own saved guest.  A test with no band there is judged by its newest band
measured on the same LUN and the same nodes (names, vCPUs, memory) under earlier settings, and the
check says which: every setting changed since was made because it took variation away (memory
binding, 2 MiB mappings, code placement), so an earlier band is at least as wide as the test's
noise now.
"""
import hashlib
import json
import os
import re
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import report  # noqa: E402

BANDS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bands.json")
# A move smaller than this is never called, however quiet a test qualified.  1% failed XFS
# fio-own rand_write on its own reference platform: four runs with nothing changed gave 58878,
# 58414, 59096 and 58946 IOPS (1.16% apart), and two back-to-back single runs judged against the
# same row moved +1.2% (a deviation) and +0.9% (passed).  Clyde's quiet check reads the host
# only before and after a run, so whatever the host does during one is part of the noise.
FLOOR_PCT = 2.0


def platform(inv):
    """The platform lines of a row's config.txt, and a short key over them."""
    keep = []
    try:
        for line in open(os.path.join(inv, "config.txt")):
            if line.startswith(("LUN ", "GUEST ", "PIN_APPLIED")):
                keep.append(line.strip())
    except OSError:
        pass
    try:
        keep += sorted({l.split()[3] for l in open(os.path.join(inv, "nodes.txt")) if len(l.split()) > 3})
    except OSError:
        pass
    return hashlib.sha1("\n".join(keep).encode()).hexdigest()[:12], keep


# The platform lines that say where the guests' code sits: a run is compared only with a row
# whose code sat exactly where its did, but a band is kept without them.
CODE_LINES = ("GUEST CODE ", "GUEST SNAPSHOT ")


def band_key(inv):
    """The key a row's band is kept under: its platform without the code-placement lines."""
    lines = [l for l in platform(inv)[1] if not l.startswith(CODE_LINES)]
    return hashlib.sha1("\n".join(lines).encode()).hexdigest()[:12], lines


def nodeset(lines):
    """The LUN line and each guest's name, vCPUs and memory: what a band's nodes were."""
    lun = tuple(l for l in lines if l.startswith("LUN "))
    guests = tuple(sorted(re.sub(r" mem_alloc=\S*", "", l) for l in lines if re.match(r"GUEST \S+ vcpus=", l)))
    return lun, guests


def stamp(entry):
    """The newest row stamp in a band's source rows."""
    s = re.findall(r"\d{8}T\d{6}Z", entry.get("source", "") if entry else "")
    return max(s) if s else ""


def carried(lines, wl, m):
    """The newest band for wl/m measured on the same LUN and nodes under other settings, and the
    key it is kept under; (None, None) if there is none."""
    want, best, bkey = nodeset(lines), None, None
    for key, b in load().items():
        e = b.get(wl, {}).get(m)
        if e and nodeset(b.get("platform", [])) == want and (best is None or stamp(e) > stamp(best)):
            best, bkey = e, key
    return best, bkey


def values(inv):
    """{workload: {metric: [value per passed run]}} for one row."""
    out = {}
    for wl in sorted(os.listdir(inv)):
        wdir = os.path.join(inv, wl)
        if not os.path.isdir(wdir) or wl in ("steps", "describe"):
            continue
        for rep in sorted(os.listdir(wdir)):
            rdir = os.path.join(wdir, rep)
            if not rep.startswith("r") or not os.path.isdir(rdir):
                continue
            ok, _, _ = report.gate_ok(rdir)
            if not ok:
                continue
            for m, v in report.metrics(rdir, wl).items():
                x = v.get("agg") if isinstance(v, dict) else v
                if isinstance(x, (int, float)):
                    out.setdefault(wl, {}).setdefault(m, []).append(float(x))
    return out


def load():
    try:
        return json.load(open(BANDS))
    except (OSError, ValueError):
        return {}


def merged(invs):
    """values() of several rows, run lists joined in the order the rows are given."""
    out = {}
    for inv in invs:
        for wl, ms in values(inv).items():
            for m, v in ms.items():
                out.setdefault(wl, {}).setdefault(m, []).extend(v)
    return out


def rows_summary(invs):
    """{workload: {metric: [one result per row]}}: each row's result is report.summary over its
    passed runs (the mean for a workload that runs several times per row, else its one run), so
    a qualification compares what a benchmark row reports, row against row."""
    out = {}
    for inv in invs:
        for wl, ms in values(inv).items():
            for m, v in ms.items():
                out.setdefault(wl, {}).setdefault(m, []).append(report.summary(wl, v))
    return out


def qualify(invs, only=None):
    for i in invs:
        if not platform(i)[1]:
            refuse(f"{i} has no platform lines (no config.txt): it never ran")
    keys = {platform(i)[0] for i in invs}
    if len(keys) != 1:
        refuse(f"the rows ran on different platforms ({' '.join(sorted(keys))})")
    key, lines = band_key(invs[0])
    bands = load()
    for wl, ms in rows_summary(invs).items():
        if only and wl not in only:
            continue
        for m, v in ms.items():
            if len(v) < 2:
                print(f"{wl} {m}: only {len(v)} row(s) with a passed run, not recorded")
                continue
            med = statistics.median(v)
            spread = (max(v) - min(v)) / med * 100 if med else 0.0
            bands.setdefault(key, {"platform": lines}).setdefault(wl, {})[m] = {
                "spread_pct": round(spread, 2), "n": len(v), "median": round(med, 3),
                "source": " ".join(os.path.relpath(i, os.path.dirname(BANDS)) for i in invs)}
            print(f"{wl:18s} {m:24s} n={len(v)} median={med:.1f} spread={spread:.1f}%")
    json.dump(bands, open(BANDS, "w"), indent=1, sort_keys=True)
    print(f"platform {key}: {BANDS}")


def spread(invs):
    """Every run's gate verdict, then each metric's per-run values and spread; nothing recorded."""
    for inv in invs:
        for wl in sorted(os.listdir(inv)):
            wdir = os.path.join(inv, wl)
            if not os.path.isdir(wdir) or wl in ("steps", "describe"):
                continue
            for rep in sorted(os.listdir(wdir)):
                rdir = os.path.join(wdir, rep)
                if rep.startswith("r") and os.path.isdir(rdir):
                    ok, why, _ = report.gate_ok(rdir)
                    tag = f"{os.path.basename(os.path.normpath(inv))}/{rep}" if len(invs) > 1 else rep
                    print(f"{wl:18s} {tag}  {'PASS' if ok else 'FAIL ' + why}")
    for wl, ms in merged(invs).items():
        for m, v in ms.items():
            if m.endswith("_MiBs"):
                continue
            med = statistics.median(v)
            sp = (max(v) - min(v)) / med * 100 if med and len(v) > 1 else float("nan")
            print(f"{wl:18s} {m:16s} {' '.join(f'{x:.1f}' for x in v):30s} spread={sp:.2f}%")


def verdict(bar, invs):
    """Exit 0 iff every run of the rows passed its gate and every metric's spread is within
    bar percent; print what decided it.  A pass/fail workload (no metrics) passes on its gates."""
    bad = []
    # A row with no runs at all (stopped at its revert, attach or format) has nothing that can
    # fail, and once passed a qualification it never measured.
    for inv in invs:
        runs = [r for wl in os.listdir(inv) if os.path.isdir(os.path.join(inv, wl)) and wl not in ("steps", "describe")
                for r in os.listdir(os.path.join(inv, wl)) if r.startswith("r") and os.path.isdir(os.path.join(inv, wl, r))]
        if not runs:
            bad.append(f"{os.path.basename(os.path.normpath(inv))} holds no run")
        if not platform(inv)[1]:
            bad.append(f"{os.path.basename(os.path.normpath(inv))} has no platform lines (no config.txt)")
    # Two rows on different platforms (another LUN, guest layout, pinning, or the guests' code at
    # other addresses) measure two things: their agreement qualifies nothing.
    base = set(platform(invs[0])[1])
    for inv in invs[1:]:
        other = set(platform(inv)[1])
        if other != base:
            bad.append(f"{os.path.basename(os.path.normpath(inv))} ran on another platform than "
                       f"{os.path.basename(os.path.normpath(invs[0]))}: only there "
                       f"[{' | '.join(sorted(other - base))}], only in the first "
                       f"[{' | '.join(sorted(base - other))}]")
    for inv in invs:
        for wl in sorted(os.listdir(inv)):
            wdir = os.path.join(inv, wl)
            if not os.path.isdir(wdir) or wl in ("steps", "describe"):
                continue
            for rep in sorted(os.listdir(wdir)):
                rdir = os.path.join(wdir, rep)
                if rep.startswith("r") and os.path.isdir(rdir):
                    ok, why, _ = report.gate_ok(rdir)
                    if not ok:
                        bad.append(f"{wl} {os.path.basename(os.path.normpath(inv))}/{rep} FAIL {why}")
    for wl, ms in rows_summary(invs).items():
        for m, v in ms.items():
            if m.endswith("_MiBs"):
                continue
            if len(v) < 2:
                bad.append(f"{wl} {m}: {len(v)} row(s) with a passed run")
                continue
            med = statistics.median(v)
            sp = (max(v) - min(v)) / med * 100 if med else 0.0
            print(f"{wl:18s} {m:16s} {' '.join(f'{x:.1f}' for x in v):30s} spread={sp:.2f}%")
            if sp > bar:
                bad.append(f"{wl} {m}: spread {sp:.2f}% > {bar:g}%")
    for b in bad:
        print(f"VERDICT_FAIL {b}")
    if not bad:
        print(f"VERDICT_OK every run passed, every spread within {bar:g}%")
    sys.exit(1 if bad else 0)


def refuse(why):
    print(f"BANDS_REFUSED: {why}")
    sys.exit(3)


def prev(inv, wl):
    """The newest earlier row in inv's own track/row/N directory, on inv's platform, in which wl
    passed its gate; None if there is none.  Per workload, not per row: a row with one failed run
    (a GFS2 withdraw in md-shared's unmount voids that run alone) is still the previous run of
    every workload that passed in it, and a row whose every run must pass to count would leave
    the next row with nothing to be judged against."""
    inv = os.path.normpath(inv)
    parent, me = os.path.dirname(inv), os.path.basename(inv)
    key = platform(inv)[0]
    for d in sorted(os.listdir(parent), reverse=True):
        cand = os.path.join(parent, d)
        # stamps (20261101T161601Z) sort in time order: only rows that started before this one
        if d >= me or not os.path.isdir(os.path.join(cand, wl)) or platform(cand)[0] != key:
            continue
        wdir = os.path.join(cand, wl)
        if any(report.gate_ok(os.path.join(wdir, r))[0]
               for r in sorted(os.listdir(wdir)) if r.startswith("r")):
            return cand
    return None


def check(inv, prev, only=None):
    key, _ = platform(inv)
    pkey, _ = platform(prev)
    if key != pkey:
        refuse(f"{inv} and {prev} ran on different platforms or saved guests ({key} vs {pkey})")
    bkey, lines = band_key(inv)
    bands = load().get(bkey, {})
    cur, old = values(inv), values(prev)
    bad = judged = 0
    for wl, ms in cur.items():
        if only and wl != only:
            continue
        for m, v in ms.items():
            b, src = bands.get(wl, {}).get(m), ""
            if b is None:
                b, ckey = carried(lines, wl, m)
                src = f", band from platform {ckey} {stamp(b)}" if b else ""
            if b is None or m not in old.get(wl, {}):
                print(f"UNJUDGED   {wl} {m}: {'no band' if b is None else 'no previous run'}")
                continue
            # Row against row: each side's result over its passed runs (report.summary: the mean
            # for a workload that runs several times per row, else its one run).
            a, c = report.summary(wl, old[wl][m]), report.summary(wl, v)
            move = (c - a) / a * 100 if a else 0.0
            tol = max(b["spread_pct"], FLOOR_PCT)
            verdict = "DEVIATION" if abs(move) > tol else "OK"
            bad += verdict == "DEVIATION"
            judged += 1
            print(f"{verdict:10s} {wl} {m}: {a:.1f} -> {c:.1f} ({move:+.1f}%, test noise {tol:.1f}%{src})")
    if bad:
        sys.exit(1)
    if not judged and only and not cur.get(only) and not old.get(only):
        # A workload that reports no metric (a guests-<G> run of the linked-clone harness before
        # 0.90.137) is decided by its gate alone: there is nothing for a band to judge.
        print(f"PASSFAIL   {only}: no metric, judged by its gate alone")
        sys.exit(0)
    if not judged:
        refuse(f"nothing could be judged on platform {bkey}")
    sys.exit(0)


def show():
    for key, b in load().items():
        print(f"platform {key}")
        for line in b.get("platform", []):
            print(f"  {line}")
        for wl, ms in sorted(b.items()):
            if wl == "platform":
                continue
            for m, x in sorted(ms.items()):
                print(f"  {wl:18s} {m:24s} spread={x['spread_pct']:.1f}% n={x['n']} ({x['source']})")


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:2] == ["qualify", "--wl"] and len(a) >= 4:
        qualify(a[3:], set(a[2].split(",")))
    elif a[:1] == ["qualify"] and len(a) >= 2:
        qualify(a[1:])
    elif a[:1] == ["prev"] and len(a) == 3:
        p = prev(a[1], a[2])
        if p:
            print(p)
        sys.exit(0 if p else 1)
    elif a[:1] == ["spread"] and len(a) >= 2:
        spread(a[1:])
    elif a[:1] == ["verdict"] and len(a) >= 3:
        verdict(float(a[1]), a[2:])
    elif a[:1] == ["check"] and len(a) in (3, 4):
        check(a[1], a[2], a[3] if len(a) == 4 else None)
    elif a[:1] == ["show"]:
        show()
    else:
        sys.exit(__doc__)
