#!/usr/bin/env python3
"""sole_survivor_marker_count.py <kernel-log file>... -- count the residue markers a sole survivor's log holds.

A site counter (sole_survivor_ran_n) says a sole survivor REACHED a step's test and took the multi-node arm.  It
does not say the residue the step exists for was there.  Each step that meets its residue prints its own line;
this counts those lines before and after the survivor's first 'P-SOLE-SURVIVOR' line (the departure), per file.

Output, one line per file:
  MARKERS file=<path> lines=<n> sole_line=<line number or 0> <tag>=<before>/<after> ...
Only tags with a non-zero count are printed; 'none' when every count is zero.  A file without a P-SOLE-SURVIVOR
line counts everything as before.  Exit 0 always (a count, not a verdict); 2 on an unreadable file.

With --since <text>: lines before the first line containing <text> are dropped first (a lap's kernel-log mark).
"""
import re
import sys

# tag -> the site id (enum mxfs_alone_site, dlm/v5_mount.h) whose step prints it when it meets its residue
TAGS = [
    ("P119-NONEX-FLUSH-SKIP", 28),
    ("P17B-EPOCH-GHOST-SKIP", 29),
    ("P25-RESURRECT-SKIP", 30),
    ("P32D-DEADINCARN-SKIP", 31),
    ("P32E-DIREPOCH-FENCE", 32),
    ("P14-SFSIZE-DESYNC", 33),
    ("P977-RELOAD-EXPOSED-MISMATCH", 40),
    ("P-RELOAD-XINCARN-POISON", 40),
    ("P-INACT-LOCAL-EPOCH", 41),
    ("P-RECYCLE-POISONED", 43),
    ("P116-ZOMBIE-ADOPT", 43),
    ("P-DIALLOC-DISKLIVE ", 50),
    ("P-DIALLOC-QUAR-STEP", 50),
    ("P951-VALIDATE-OFF-SOLE", 50),
    ("P-DIFREE-DBL", 54),
    ("P-IUNLINK-RECYCLE-HEAL", 55),
    ("P85-UNL-FOREIGN-RELOAD-SKIP", 56),
    ("P83-UNL-BUCKET-RELOAD", 56),
    ("P3-SKIP-DBLFREE", 57),
    ("P-CR62", 0),
    ("P-SOLE-SURVIVOR", 0),
    ("Shutting down filesystem", 0),
    ("xfs_do_force_shutdown", 0),
]


def count(path, since):
    try:
        with open(path, "rb") as f:
            lines = f.read().decode("utf-8", "replace").splitlines()
    except OSError as e:
        print(f"MARKERS file={path} unreadable: {e}")
        return 2
    if since:
        for i, line in enumerate(lines):
            if since in line:
                lines = lines[i:]
                break
    sole = 0
    for i, line in enumerate(lines):
        if "P-SOLE-SURVIVOR" in line:
            sole = i + 1
            break
    out = []
    for tag, site in TAGS:
        before = after = 0
        for i, line in enumerate(lines):
            if tag in line:
                if sole and i + 1 >= sole:
                    after += 1
                else:
                    before += 1
        if before or after:
            name = re.sub(r"\s+$", "", tag).replace(" ", "_")
            out.append(f"{name}[{site}]={before}/{after}")
    print(f"MARKERS file={path} lines={len(lines)} sole_line={sole} " + (" ".join(out) if out else "none"))
    return 0


def main(argv):
    since = None
    args = argv[1:]
    if len(args) >= 2 and args[0] == "--since":
        since = args[1]
        args = args[2:]
    if not args:
        print(__doc__)
        return 2
    rc = 0
    for p in args:
        rc = max(rc, count(p, since))
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
