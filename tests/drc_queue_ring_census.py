#!/usr/bin/env python3
"""tests/drc_queue_ring_census.py <lap-queue-log> [first-lap] -- per dir_reuse_path_flap.sh row of a tests/lap_queue.sh queue,
read straight from the row's evidence (never from the queue's RESULT line alone, which a row killed at its lap
bound never prints):

  run      run.sh's dir_reuse_coherency verdict line (the run.log beside the row) and its kept-artifact directory
  nodes    every node's RESULT record in that directory (logs/<node>): rounds, the failing reason (distinct reasons
           with their counts) and the worst max_stall_ms
  rings    summed over every node's kept kernel ring (kernlog_<node>.gz), windowed to this row only -- a ring holds
           the guest's whole boot, so lines are counted from the artifact's UTC start stamp to the next lap's start,
           by the ring's '[Sun Nov  8 16:38:18 2026]' guest-UTC stamps:
             content      mxfs-drc-CONTENT ... MISMATCH (a cold read returning other bytes: the record's shape)
             drcfail      mxfs-drc-FAIL
             roundfail    ROUND_FAIL (any) and ROUND_FAIL with readdir=N/N lookup_fail=0 (the round-7 shape)
             genflip      P-RECYCLE-GEN-FLIP by decided= and by regular-file shell (incore_mode=0100644)
             ringflip     P-RING-GEN-FLIP (an open shell of another incarnation the old ring order flags)
             poisoned     P-RECYCLE-POISONED by outcome=, and those with stale_in=0
             ownerfree    P-FREE-OWNER-SUSPECT, P3-SKIP-DBLFREE, mxfs-drc-XOVERLAP
             fault        'blocked for more than', BUG:, Oops, shutdown ('Shutting down filesystem' / force_shutdown /
                          'Filesystem has been shut down'), 'I/O error', 'Corruption'
             rounds_min   the least PHASE=ls-done count over the nodes (the rounds every node finished)
             create_ms    the worst mxfs-drc-CREATEMS max_ms= / mxfs-drc-SLOWCREATE ms=, and the SLOWCREATE count
  forks    from the row's 'fork audit counters' line (absent when the row was killed before it): the switch values
           seen on every node (gen_g1, gen_g2, reread, sideread, adopt_refuse, prw, rland, pcwg, ipu, tee, rhold,
           fp_left) and the since-load sums of flip_reg, flip_regshell, flip_open, rp_kept, rp_adopted, rp_refused
Reads files only.  Written for D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE (lapq_e32b).
"""
import collections
import glob
import gzip
import os
import re
import sys

MON = {m: i for i, m in enumerate("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split(), 1)}
STAMP = re.compile(r"^\[\w{3} (\w{3}) +(\d+) (\d+):(\d+):(\d+) (\d{4})\]")
SWITCHES = ("gen_g1", "gen_g2", "reread", "sideread", "adopt_refuse", "prw", "rland", "pcwg", "ipu", "tee",
            "rhold", "fp_left")
SUMS = ("flip_reg", "flip_regshell", "flip_open", "rp_kept", "rp_adopted", "rp_refused")
FAULTS = (("hung", re.compile(r"blocked for more than")), ("bug", re.compile(r"\bBUG:")),
          ("oops", re.compile(r"\bOops\b")),
          ("shutdown", re.compile(r"Shutting down filesystem|force_shutdown|Filesystem has been shut down")),
          ("ioerr", re.compile(r"I/O error")), ("corrupt", re.compile(r"Corruption")))


def stamp_key(line):
    m = STAMP.match(line)
    if not m or m.group(1) not in MON:
        return None
    mon, day, hh, mi, ss, yr = m.groups()
    return "%s%02d%02d%s%s%s" % (yr, MON[mon], int(day), hh, mi, ss)


def iso_key(iso):
    return re.sub(r"[-:TZ]", "", iso)[:14]


def laps_of(log):
    laps = []
    for line in open(log, errors="replace"):
        m = re.match(r"QUEUE lap=(\d+) starting .*cmd=\[(.*)\] (\S+Z)$", line.rstrip())
        if m:
            laps.append({"lap": int(m.group(1)), "cmd": m.group(2), "start": m.group(3)})
            continue
        m = re.match(r"QUEUE lap=(\d+) rc=(\d+) wall=(\d+)s", line)
        if m and laps and laps[-1]["lap"] == int(m.group(1)):
            laps[-1]["rc"] = int(m.group(2))
            laps[-1]["wall"] = int(m.group(3))
        m = re.match(r"QUEUE DONE .* (\S+Z)$", line.rstrip())
        if m:
            laps.append({"lap": None, "start": m.group(1)})
    return laps


def ring_census(path, st, en):
    c = collections.Counter()
    ld = 0
    cmax = 0
    key = None
    with gzip.open(path, "rt", errors="replace") as f:
        for line in f:
            k = stamp_key(line)
            if k:
                key = k
            if key is None or key < st or key > en:
                continue
            if "mxfs-DRCph" in line and "PHASE=ls-done" in line:
                ld += 1
            if "mxfs-drc-CONTENT" in line and "MISMATCH" in line:
                c["content"] += 1
            if "mxfs-drc-FAIL" in line:
                c["drcfail"] += 1
            if "ROUND_FAIL" in line:
                c["roundfail"] += 1
                m = re.search(r"readdir=(\d+)/(\d+) lookup_fail=0", line)
                if m and m.group(1) == m.group(2):
                    c["roundfail_shape"] += 1
            if "P-RECYCLE-GEN-FLIP" in line:
                m = re.search(r"decided=(\w+)", line)
                c["genflip_" + (m.group(1) if m else "?")] += 1
                if "incore_mode=0100644" in line:
                    c["genflip_regshell"] += 1
            if "P-RING-GEN-FLIP" in line:
                c["ringflip"] += 1
            if "P-RECYCLE-POISONED " in line:
                m = re.search(r"outcome=(\w+)", line)
                c["poisoned_" + (m.group(1) if m else "?")] += 1
                if " stale_in=0 " in line:
                    c["poisoned_stale_in0"] += 1
            if "P-FREE-OWNER-SUSPECT" in line:
                c["owner_suspect"] += 1
            if "P3-SKIP-DBLFREE" in line:
                c["skip_dblfree"] += 1
            if "mxfs-drc-XOVERLAP" in line:
                c["xoverlap"] += 1
            if "mxfs-drc-SLOWCREATE" in line:
                c["slowcreate"] += 1
                m = re.search(r" ms=(\d+)", line)
                if m:
                    cmax = max(cmax, int(m.group(1)))
            if "mxfs-drc-CREATEMS" in line:
                m = re.search(r" max_ms=(\d+)", line)
                if m:
                    cmax = max(cmax, int(m.group(1)))
            for name, rx in FAULTS:
                if rx.search(line):
                    c["fault_" + name] += 1
                    if c["fault_" + name] <= 2:
                        c["sample:" + os.path.basename(path) + ": " + line.strip()[:220]] += 1
    return c, ld, cmax


def node_results(logs):
    reasons = collections.Counter()
    rounds = []
    stall = 0
    for f in sorted(glob.glob(os.path.join(logs, "test*"))):
        if not re.search(r"/test\d+$", f):
            continue
        for line in open(f, errors="replace"):
            if line.startswith("RESULT:"):
                m = re.search(r"rounds=(\d+)", line)
                if m:
                    rounds.append(int(m.group(1)))
                m = re.search(r"max_stall_ms=(\d+)", line)
                if m:
                    stall = max(stall, int(m.group(1)))
                m = re.search(r"reason=(.*)$", line.strip())
                r = re.sub(r"\(\d+ in \d+s\)", "(N in Ts)", m.group(1)) if m else "?"
                reasons[line.split("|")[0].strip() + " " + r] += 1
    return reasons, rounds, stall


def forks_of(evdir):
    path = os.path.join(evdir, "log")
    if not os.path.exists(path):
        return None
    line = None
    for l in open(path, errors="replace"):
        if "fork audit counters:" in l:
            line = l
    if line is None:
        return None
    seen = collections.defaultdict(set)
    sums = collections.Counter()
    nodes = 0
    for tok in line.split("fork audit counters:", 1)[1].split():
        node, _, kv = tok.partition(":")
        nodes += 1
        for pair in kv.split(","):
            k, _, v = pair.partition("=")
            if k in SWITCHES:
                seen[k].add(v)
            if k in SUMS:
                try:
                    sums[k] += int(v)
                except ValueError:
                    sums[k + "_unread"] += 1
    return nodes, {k: sorted(v) for k, v in seen.items()}, sums


def main():
    log = sys.argv[1]
    first = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    laps = laps_of(log)
    tot = collections.Counter()
    for i, lap in enumerate(laps):
        if lap["lap"] is None or "dir_reuse_path_flap.sh" not in lap.get("cmd", ""):
            continue
        if lap["lap"] < first:
            continue
        m = re.search(r"dir_reuse_path_flap\.sh (\S+)", lap["cmd"])
        label = m.group(1)
        ev = sorted(glob.glob("/mxfs/evidence/*_drcflap_%s" % label))
        print("== lap %d %s rc=%s wall=%ss" % (lap["lap"], label, lap.get("rc"), lap.get("wall")))
        if not ev:
            print("  no evidence directory")
            continue
        evdir = ev[-1]
        runlog = open(os.path.join(evdir, "run.log"), errors="replace").read()
        row = re.findall(r"^  (?:PASS|FAIL|FLAKY|SKIP)  dir_reuse_coherency.*$", runlog, re.M)
        print("  run: " + (row[-1].strip()[:300] if row else "no verdict line"))
        lm = re.findall(r"logs: (/mxfs/evidence/run_dir_reuse_coherency_\S+)", runlog)
        if not lm or not os.path.isdir(lm[-1]):
            print("  no kept-artifact directory")
            continue
        logs = lm[-1]
        reasons, rounds, stall = node_results(logs)
        print("  nodes=%d rounds min/max=%s/%s max_stall_ms=%d" % (
            len(rounds), min(rounds) if rounds else "-", max(rounds) if rounds else "-", stall))
        for r, n in reasons.most_common():
            print("    %dx %s" % (n, r[:200]))
        st = iso_key(re.search(r"(\d{8}T\d{6}Z)", os.path.basename(logs)).group(1))
        en = iso_key(laps[i + 1]["start"]) if i + 1 < len(laps) else "99999999999999"
        rc = collections.Counter()
        lds = []
        cmax = 0
        for f in sorted(glob.glob(os.path.join(logs, "kernlog_*.gz"))):
            c, ld, cm = ring_census(f, st, en)
            rc.update(c)
            lds.append(ld)
            cmax = max(cmax, cm)
        samples = [k for k in rc if k.startswith("sample:")]
        counts = {k: v for k, v in rc.items() if not k.startswith("sample:")}
        print("  rings=%d window=%s..%s rounds_min=%s create_max_ms=%d %s" % (
            len(lds), st, en, min(lds) if lds else "-", cmax,
            " ".join("%s=%d" % kv for kv in sorted(counts.items())) or "(no counted line)"))
        for s in samples[:6]:
            print("    " + s[7:])
        fk = forks_of(evdir)
        if fk is None:
            print("  forks: no 'fork audit counters' line (row killed before it)")
        else:
            nodes, seen, sums = fk
            print("  forks: nodes=%d switches=%s sums=%s" % (
                nodes, " ".join("%s=%s" % (k, "/".join(v)) for k, v in sorted(seen.items())),
                " ".join("%s=%d" % kv for kv in sorted(sums.items()))))
        tot.update(counts)
        tot["rows"] += 1
        if lds:
            tot["rounds_min_sum"] += min(lds)
    print("== TOTAL " + " ".join("%s=%d" % kv for kv in sorted(tot.items())))


if __name__ == "__main__":
    main()
