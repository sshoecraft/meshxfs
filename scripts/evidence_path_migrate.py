#!/usr/bin/env python3
"""evidence_path_migrate.py -- rewrite references to the rig evidence store to /mxfs/evidence.

The evidence store lives on the /mxfs disk and is exported over NFS on its own;
the host and every node reach it at the same path, /mxfs/evidence.  It is no
longer mounted inside the tree, so a reference to tests/evidence (bare, or
behind a repo-root variable or an absolute tree path) names a directory that
does not exist -- and a harness that mkdir -p's it would quietly put captures
back on the root disk.

Usage:
    scripts/evidence_path_migrate.py [--dry-run] [--include-data] [ROOT]

ROOT defaults to the tree this script is in.  Skipped: .git, .ccloop,
.ccmemory, data unless --include-data (data/defects.json always: its own
writer migrates it), dist, tests/forensics,
CHANGELOG.md (history), *.orig, binary files.  Prints one line per changed
file, then every remaining line that still mentions an evidence directory
by a tree-relative path, for review by hand.
"""
from __future__ import annotations

import argparse
import os
import re
import sys

NEW = "/mxfs/evidence"

SKIP_DIRS = {".git", ".ccloop", ".ccmemory", "__pycache__", "dist"}
SKIP_REL_DIRS = {"data", os.path.join("tests", "forensics")}
SKIP_FILES = {"CHANGELOG.md"}
SKIP_SUFFIXES = (".orig", ".o", ".ko", ".gz", ".png", ".img", ".pyc")

RULES = [
    # os.path.join(REPO, "tests", "evidence")
    (re.compile(r'os\.path\.join\(\s*\w+\s*,\s*"tests"\s*,\s*"evidence"\s*\)'), '"%s"' % NEW),
    # absolute tree paths
    (re.compile(r'/home/steve/src/mxfs/tests/evidence'), NEW),
    (re.compile(r'/src/mxfs/tests/evidence'), NEW),
    # "$REPO"/tests/evidence, "${REPO}"/tests/evidence
    (re.compile(r'"\$\{?\w+\}?"/tests/evidence'), NEW),
    # $REPO/tests/evidence, ${REPO}/tests/evidence
    (re.compile(r'\$\{?\w+\}?/tests/evidence'), NEW),
    # <tree>/tests/evidence in prose
    (re.compile(r'<tree>/tests/evidence'), NEW),
    # ${VAR:-tests/evidence...} defaults
    (re.compile(r'(?<=:-)tests/evidence'), NEW),
    # bare, tree-relative tests/evidence
    (re.compile(r'(?<![\w/.$%-])tests/evidence'), NEW),
    # tests/tauth/*.sh run from tests/tauth: ../evidence
    (re.compile(r'(?<![\w/.])\.\./evidence(?=/)'), NEW),
    # tests/*.sh: $(dirname "$0")/evidence
    (re.compile(r'\$\(dirname "\$0"\)/evidence(?=/)'), NEW),
]

RESIDUAL = re.compile(r'tests/evidence|tests", *"evidence|\.\./evidence/|dirname[^)]*\)/evidence')


def is_text(path: str) -> bool:
    try:
        with open(path, "rb") as f:
            head = f.read(65536)
    except OSError:
        return False
    if b"\0" in head:
        return False
    try:
        head.decode("utf-8")
    except UnicodeDecodeError as e:
        return e.start >= len(head) - 4
    return True


def walk(root: str, include_data: bool):
    skip_rel = SKIP_REL_DIRS - ({"data"} if include_data else set())
    for dirpath, dirs, files in os.walk(root):
        rel = os.path.relpath(dirpath, root)
        dirs[:] = [d for d in dirs
                   if d not in SKIP_DIRS
                   and os.path.normpath(os.path.join(rel, d)) not in skip_rel
                   and not os.path.islink(os.path.join(dirpath, d))]
        for name in files:
            if name in SKIP_FILES and rel == ".":
                continue
            # the defect queue is rewritten only by its own tool:
            # tools/defects.py migrate-evidence-paths
            if name == "defects.json" and rel == "data":
                continue
            if name.endswith(SKIP_SUFFIXES):
                continue
            path = os.path.join(dirpath, name)
            if os.path.islink(path) or not os.path.isfile(path):
                continue
            yield path


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--include-data", action="store_true",
                    help="also the ledgers and config under data/ (never data/defects.json)")
    ap.add_argument("root", nargs="?",
                    default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    args = ap.parse_args()
    me = os.path.abspath(__file__)

    changed = 0
    total = 0
    residual = []
    for path in walk(args.root, args.include_data):
        if os.path.abspath(path) == me or not is_text(path):
            continue
        with open(path, encoding="utf-8", errors="surrogateescape") as f:
            text = f.read()
        new = text
        n = 0
        for rx, rep in RULES:
            new, k = rx.subn(rep, new)
            n += k
        rel = os.path.relpath(path, args.root)
        if n:
            changed += 1
            total += n
            print("%5d  %s" % (n, rel))
            if not args.dry_run:
                st = os.stat(path)
                tmp = path + ".migrate-tmp"
                with open(tmp, "w", encoding="utf-8", errors="surrogateescape") as f:
                    f.write(new)
                os.chmod(tmp, st.st_mode & 0o7777)
                os.replace(tmp, path)
        for i, line in enumerate(new.splitlines(), 1):
            if RESIDUAL.search(line):
                residual.append("%s:%d: %s" % (rel, i, line.strip()[:200]))

    print("%s %d references in %d files" % ("would rewrite" if args.dry_run else "rewrote",
                                             total, changed))
    print("residual (%d):" % len(residual))
    for r in residual:
        print("  " + r)
    return 0


if __name__ == "__main__":
    sys.exit(main())
