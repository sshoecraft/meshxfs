#!/usr/bin/env python3
"""defects_lap_state.py — for every open defect record, the lap queues its text
names and where each one stands now, so a queue that finished while nobody was
looking is graded instead of waiting in the chain's history.

A record's next step says 'QUEUED as lapq_X' when it hands its question to the
rig; the answer lands in /mxfs/evidence/lapq_X.log hours later, often after the
session that queued it has ended.  Nothing else joins the two: the ledger does
not read the logs and the logs do not name the record.  This reads both.

For each record it lists every lapq label its text names, in order of first
mention, with the state of that label's log:
  WAITING   a waiter (tests/lap_queue_chain.sh) for the label is alive
  RUNNING   its tests/lap_queue.sh runner is alive
  CUT       the log has QUEUE START, no QUEUE DONE, and no runner (killed)
  DONE      the log has QUEUE DONE (its time and pass count shown)
  NOLOG     no log and no waiter: never started, or started and lost
A record whose LAST named label is DONE, and whose text names that label only
in the passage that queued it (no later mention), is marked UNGRADED: its
answer is in, and nothing in the record has read it yet.

Usage: tools/defects_lap_state.py [--ungraded] [<id-substring> ...]
  --ungraded   only the records marked UNGRADED
Reads data/defects.json (never writes it) and /mxfs/evidence/lapq_*.log;
finds waiters from /proc/<pid>/stat and, for a task already known to be a
waiter and not in D sleep, its cmdline, as tests/lap_queue_insert.sh does (a
wedged task's cmdline blocks its reader; comm and stat never do).
"""
import json
import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EVID = "/mxfs/evidence"
LABEL_RE = re.compile(r"lapq_([A-Za-z0-9]+)(?![A-Za-z0-9_])")


def queue_labels():
    """(labels with a live tests/lap_queue_chain.sh waiter, labels with a live
    tests/lap_queue.sh runner).  A script run as a command has its own name,
    cut to 15 bytes, as its comm: 'lap_queue_chain' and 'lap_queue.sh'."""
    waiting, running = set(), set()
    for p in os.listdir("/proc"):
        if not p.isdigit():
            continue
        try:
            with open("/proc/%s/stat" % p) as fh:
                st = fh.read()
        except OSError:
            continue
        # comm is in parentheses and may hold spaces; the state follows it
        rp = st.rfind(")")
        comm = st[st.find("(") + 1:rp]
        rest = st[rp + 2:].split()
        if comm not in ("lap_queue_chain", "lap_queue.sh") or not rest or rest[0] == "D":
            continue
        try:
            with open("/proc/%s/cmdline" % p, "rb") as fh:
                argv = fh.read().split(b"\0")
        except OSError:
            continue
        argv = [a.decode("utf-8", "replace") for a in argv if a]
        if len(argv) >= 5 and argv[1].endswith("tests/lap_queue_chain.sh"):
            waiting.add(argv[4])
        elif len(argv) >= 3 and argv[1].endswith("tests/lap_queue.sh"):
            running.add(argv[2])
    return waiting, running


def log_state(label, queues):
    waiting, running = queues
    path = os.path.join(EVID, "lapq_%s.log" % label)
    if not os.path.exists(path):
        return ("WAITING", "") if label in waiting else ("NOLOG", "")
    start = done = None
    try:
        with open(path, errors="replace") as fh:
            for line in fh:
                if line.startswith("QUEUE START"):
                    start = line.split()[-1]
                elif line.startswith("QUEUE DONE"):
                    done = line.strip()
    except OSError:
        return ("NOLOG", "")
    if done:
        m = re.search(r"laps=(\d+) pass=(\d+) wall=(\d+)s (\S+)", done)
        return ("DONE", "%s laps=%s pass=%s" % (m.group(4), m.group(1), m.group(2)) if m else done)
    if label in running:
        return ("RUNNING", "since %s" % start if start else "")
    if label in waiting:
        return ("WAITING", "(an older log exists)")
    return ("CUT", "started %s, no QUEUE DONE and no runner" % start if start else "")


def main(argv):
    only_ungraded = "--ungraded" in argv
    wants = [a for a in argv[1:] if a != "--ungraded"]
    with open(os.path.join(REPO, "data", "defects.json")) as fh:
        recs = json.load(fh)["defects"]
    queues = queue_labels()
    for r in recs:
        if wants and not any(w in r["id"] for w in wants):
            continue
        text = " ".join(str(r.get(k, "")) for k in ("evidence", "next"))
        labels = []
        for m in LABEL_RE.finditer(text):
            if m.group(1) not in labels:
                labels.append(m.group(1))
        if not labels:
            if not only_ungraded:
                print("%s  %-8s no lap queue named" % (r["id"], r["severity"]))
            continue
        last = labels[-1]
        st, info = log_state(last, queues)
        mentions = len(re.findall(r"lapq_%s(?![A-Za-z0-9_])" % re.escape(last), text))
        ungraded = st == "DONE" and mentions <= 1
        if only_ungraded and not ungraded:
            continue
        print("%s  %-8s last=%s %s %s%s" % (r["id"], r["severity"], last, st, info,
                                           "  UNGRADED" if ungraded else ""))
        if not only_ungraded:
            for lab in labels[:-1]:
                s2, i2 = log_state(lab, queues)
                print("      also %s %s %s" % (lab, s2, i2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
