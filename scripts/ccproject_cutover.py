#!/usr/bin/env python3
"""Declare data/criteria.json's board-level fields for ccproject_criteria.py.

ccproject reads three things from the board itself that tools/criteria.py keeps in code:

    axis      "config": the per_config map is the board's matrix
    statuses  tools/criteria.py's statuses (ABORTED and INFRA among them), so a result
              ccproject writes is checked against the same set
    failing   the marks that make a row FAIL, as tools/criteria.py's roll-up reads them

Written under the board's own lock with tools/criteria.py's reader and writer, so a run
recording results at the same moment loses nothing. Idempotent: it prints what it set and
writes only when something changed.

    scripts/ccproject_cutover.py [--dry-run]
"""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import criteria  # noqa: E402  (tools/criteria.py)

FAILING = ["FAIL", "BLOCKED", "ABORTED", "INCOMPLETE", "INFRA"]


def main() -> int:
    dry = "--dry-run" in sys.argv[1:]
    held = criteria.lock_board(criteria.SPEC)
    data = criteria.read_board(criteria.SPEC)
    wanted = {"axis": "config", "statuses": list(criteria.STATUSES),
              "green": list(criteria.GREEN), "failing": FAILING}
    changed = {k: v for k, v in wanted.items() if data.get(k) != v}
    for key, value in wanted.items():
        print("%-9s %s%s" % (key, value, "" if key in changed else "  (already set)"))
    if not changed or dry:
        print("nothing written" if not changed else "dry run: nothing written")
        return 0
    data.update(changed)
    criteria.write_board(criteria.SPEC, data)
    del held
    print("wrote %s" % criteria.SPEC)
    return 0


if __name__ == "__main__":
    sys.exit(main())
