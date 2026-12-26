#!/usr/bin/env python3
"""What the lock manager did with a file while lines appended to it were lost.

  tests/lost_append_window.py <evidence directory of tests/member_churn_load_lap.sh> <arm> [<before ms> [<after ms>]]

Takes the LOST ranges of the arm's check, the time each of those lines was written (T lines of the ledgers) and the file's
inode number (INO lines), and prints, for each file with a loss, every node's kernel log lines about that inode from
<before> ms (200) before the first lost line to <after> ms (400) after the last, all nodes in one order, with the lost and the kept
writes among them.  A node's kernel time is turned into real time with its MCL-CLOCK line.  Lines that only repeat what an
earlier one of the same node and kind said are counted, not printed.  --all (anywhere): every kernel line that names the
inode, whatever its kind, and every line about the membership, repeats too.  Runs on the lab host.
"""
import glob
import re
import sys

KEEP = re.compile(r"mxfs: (P74-GRANT|P-DGEX|P7B-BASTNOTIFY|P7S-BAST-FIRE|P-TAUTH-[A-Z-]+|P52-GRANT-FREE|P146-RELDUR|P147-PREUNLOCK|"
                  r"P977-REL-MARK|P-REL-[A-Z-]+|P-NAK-[A-Z-]+|P958-[A-Z-]+|P-RELOAD[A-Z-]*|P[0-9A-Z]*-?RELOAD[A-Z0-9-]*|P-LKTIMEOUT[A-Z-]*|DLM_TRACE)")
VIEW = re.compile(r"mxfs: .*(active nodes|view_seq|joined|departed|left the|PAGE-HANDOFF|P-VIEW|membership)", re.I)
STAMP = re.compile(r"^\[ *([0-9]+\.[0-9]+)\] (.*)")


def main():
    every = "--all" in sys.argv
    if every:
        sys.argv.remove("--all")
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    top, arm = sys.argv[1], sys.argv[2]
    before, after = [float(x) * 1000 for x in (sys.argv[3:5] + ["200", "400"][len(sys.argv[3:5]):])]
    inos, writes, lost = {}, {}, set()
    for line in open("%s/a%s.make.txt" % (top, arm), errors="replace"):
        w = line.split()
        if w[:1] == ["INO"]:
            inos[w[1].rsplit("/", 1)[1]] = w[2]
    for path in glob.glob("%s/a%s.ledger_*.txt" % (top, arm)):
        for line in open(path, errors="replace"):
            w = line.split()
            if w[:1] == ["T"]:
                writes[(w[1], w[2], int(w[3]))] = int(w[4])
    for line in open("%s/a%s.verify_1.txt" % (top, arm), errors="replace"):
        w = line.split()
        if w[:1] == ["LOST"]:
            a, b = w[3].split("-")
            lost |= {(w[1], w[2], n) for n in range(int(a), int(b) + 1)}
    logs = {}
    for path in sorted(glob.glob("%s/a%s.kmsg_*.txt" % (top, arm))):
        node, off, rows = path.rsplit("_", 1)[1][:-4], None, []
        for line in open(path, errors="replace"):
            m = STAMP.match(line)
            if not m:
                continue
            clock = re.search(r"MCL-CLOCK real=([0-9]+)", m.group(2))
            if clock:
                off = int(clock.group(1)) / 1000 - float(m.group(1)) * 1e6
            rows.append((float(m.group(1)) * 1e6, m.group(2)))
        logs[node] = (off or 0, rows)
    for f in sorted({k[0] for k in lost}):
        when = sorted(writes[k] for k in lost if k[0] == f and k in writes)
        if not when:
            print("%s: no time known for its lost lines" % f)
            continue
        t0, t1, ino = when[0] - before, when[-1] + after, inos.get(f)
        rows = [(t, "node %s" % k[1].split(".")[0], "%s line %s.%d" % ("LOST" if k in lost else "kept", k[1], k[2]))
                for k, t in writes.items() if k[0] == f and t0 <= t <= t1]
        skipped = 0
        for node, (off, lines) in logs.items():
            seen = {}
            for t, text in lines:
                t += off
                if t < t0 or t > t1:
                    continue
                if every:
                    if not re.search(r"\bino[= ]?%s\b" % ino, text) and (not VIEW.search(text) or "ino=" in text):
                        continue
                elif KEEP.search(text) and re.search(r"\bino=%s\b" % ino, text):
                    kind = KEEP.search(text).group(1)
                    same = re.sub(r"(realns|total|n|age_ms|dur_ms)=\S+", "", text)
                    if seen.get(kind) == same:
                        skipped += 1
                        continue
                    seen[kind] = same
                elif not VIEW.search(text) or "ino=" in text:
                    continue
                rows.append((t, "node %s" % node, text[:230]))
        print("== %s ino=%s: %d lines lost, written between 0 and %.1f ms; %d repeats left out" % (
            f, ino, len([k for k in lost if k[0] == f]), (when[-1] - when[0]) / 1000, skipped))
        for t, who, text in sorted(rows):
            print("%9.1f %s  %s" % ((t - when[0]) / 1000, who, text))


if __name__ == "__main__":
    main()
