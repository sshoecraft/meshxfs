#!/usr/bin/env python3
"""Every write ccproject makes through .ccproject/driver.py, in a sandbox copy of the tree.

The live board, queue and run ledger are never touched: tools/*.py, data/, CHANGELOG.md and
.ccproject/ are copied into a fresh temporary directory and every command runs there.

    results    a PASS over its budget is recorded FAIL; an unknown status is recorded FAIL, not
               refused; --build is required; each result reaches the run ledger; a configuration
               kept on a board of its own is refused
    markers    pending/finalize settle into ABORTED (INCOMPLETE) and NOT RUN (UNREACHED)
    notes      amend then unamend append the annotation and its withdrawal
    defects    add writes reach defaults; an unrated record is counted in both tools' NOTE;
               update -I needs --impact-why; --cell names a real run;
               remove needs a disposition and retires the runs the record names
    locking    ccproject and tools/defects.py adding at once lose no record

    tests/ccproject_driver_writes.py [--ccproject DIR]
"""
import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

#: One command measures ~0.5 s on the live data (2026-11-07); x2 plus process start.
RUN_TIMEOUT_S = 5

failures = []


def check(ok: bool, what: str) -> None:
    print("%-4s %s" % ("ok" if ok else "FAIL", what))
    if not ok:
        failures.append(what)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ccproject", help="directory holding the ccproject tools")
    args = parser.parse_args()
    found = Path(args.ccproject) if args.ccproject else \
        Path(shutil.which("ccproject_criteria.py") or ".").parent
    cc_criteria, cc_defects = str(found / "ccproject_criteria.py"), str(found / "ccproject_defects.py")
    if not Path(cc_criteria).is_file() or not Path(cc_defects).is_file():
        print("ccproject tools not found; pass --ccproject DIR")
        return 2

    with tempfile.TemporaryDirectory(prefix="ccproject-driver-") as raw:
        tree = Path(raw)
        (tree / "tools").mkdir()
        for source in (ROOT / "tools").glob("*.py"):
            shutil.copy2(source, tree / "tools" / source.name)
        shutil.copytree(ROOT / "data", tree / "data")
        shutil.copytree(ROOT / ".ccproject", tree / ".ccproject",
                        ignore=shutil.ignore_patterns("__pycache__", ".*.lock"))
        shutil.copy2(ROOT / "CHANGELOG.md", tree / "CHANGELOG.md")

        def run(*argv, script=None):
            return subprocess.run([sys.executable, script or cc_criteria, *argv], cwd=tree,
                                  capture_output=True, text=True, timeout=RUN_TIMEOUT_S)

        def ledger():
            return [json.loads(line) for line in
                    (tree / "data" / "criteria.runs.jsonl").read_text().splitlines() if line]

        def cell(row, config):
            board = json.loads((tree / "data" / "criteria.json").read_text())
            entry = next(r for r in board["criteria"] if r["id"] == row)
            return entry["per_config"].get(config, {})

        def queue():
            return json.loads((tree / "data" / "defects.json").read_text())["defects"]

        config, row, build = "2/net/mesh/direct", "posix_single", "SANDBOXBUILD"
        before = len(ledger())

        out = run("update", row, "--at", config, "-s", "PASS", "--build", build, "-e", "100000")
        check(out.returncode == 0 and "OVERRUN" in out.stdout, "over budget: accepted, OVERRUN")
        check(cell(row, config).get("status") == "FAIL"
              and "budget exceeded" in cell(row, config).get("reason", ""),
              "over budget: cell recorded FAIL with the budget reason")
        last = ledger()[-1]
        check(len(ledger()) == before + 1 and last["outcome"] == "FAIL" and last["build"] == build
              and last["row"] == row and last["config"] == config,
              "over budget: run appended to the ledger as FAIL")

        out = run("update", row, "--at", config, "-s", "BUDGET_EXHAUSTED", "--build", build)
        check(out.returncode == 0 and cell(row, config).get("status") == "FAIL"
              and "status BUDGET EXHAUSTED, recorded as FAIL" in cell(row, config).get("reason", ""),
              "unknown status: recorded FAIL, not refused")

        out = run("update", row, "--at", config, "-s", "PASS")
        check(out.returncode == 1 and "--build is required" in out.stderr, "no build: refused")

        out = run("update", row, "--at", config, "-s", "PASS", "--build", build, "-e", "1")
        check(out.returncode == 0 and cell(row, config).get("status") == "PASS"
              and ledger()[-1]["outcome"] == "PASS" and cell(row, config).get("history"),
              "in budget: PASS, ledger PASS, display history kept")

        out = run("update", row, "--at", "2/net/mesh/drbd", "-s", "PASS", "--build", build)
        check(out.returncode == 1 and "kept on" in out.stderr,
              "own-rig configuration: refused, its rig records it")

        run("pending", "fsx", "fio_verify", "--at", config, "--run-id", "SANDBOXRUN",
            "--build", build)
        run("executing", "fsx", "--at", config, "--run-id", "SANDBOXRUN")
        out = run("finalize", "--run-id", "SANDBOXRUN")
        tail = {(e["row"], e["outcome"]) for e in ledger()[-2:]}
        check(out.returncode == 0 and cell("fsx", config).get("status") == "ABORTED"
              and cell("fio_verify", config).get("status") == "NOT RUN"
              and tail == {("fsx", "INCOMPLETE"), ("fio_verify", "UNREACHED")},
              "finalize: ABORTED/INCOMPLETE and NOT RUN/UNREACHED, both in the ledger")

        iso = ledger()[-1]["iso"]
        lines = len((tree / "data" / "criteria.runs.jsonl").read_text().splitlines())
        out = run("infra", "fio_verify", "--at", config, "--iso", iso, "--why", "sandbox")
        check(out.returncode == 1 and "nothing to settle" in out.stderr,
              "infra on an UNREACHED run: refused")
        fail_iso = [e for e in ledger() if e.get("outcome") == "FAIL" and e["row"] == row][-1]["iso"]
        out = run("amend", row, "--at", config, "--iso", fail_iso, "--detector-defect", "sandbox")
        out2 = run("unamend", row, "--at", config, "--iso", fail_iso, "--why", "sandbox")
        notes = [json.loads(x) for x in
                 (tree / "data" / "criteria.runs.jsonl").read_text().splitlines()[lines:]]
        check(out.returncode == 0 and out2.returncode == 0
              and [n.get("note") for n in notes] == ["detector_defect", "withdrawn"],
              "amend then unamend: annotation and withdrawal appended")

        out = run("add", "-m", "Sandbox defect for the driver write test", "--id", "D-SANDBOX",
                  script=cc_defects)
        record = next((d for d in queue() if d["id"] == "D-SANDBOX"), {})
        check(out.returncode == 0 and record.get("nodes") == 1 and record.get("config") == "*/*/*",
              "defects add: fail-closed reach written")
        def note_count(argv, script):
            match = re.search(r"NOTE: (\d+) ", run(*argv, script=script).stdout)
            return int(match.group(1)) if match else 0

        theirs = note_count(["--release", "--at", config], str(tree / "tools" / "defects.py"))
        mine = note_count(["--at", config], cc_defects)
        check(theirs >= 1 and theirs == mine,
              "unrated record: counted in both tools' NOTE (%d and %d)" % (theirs, mine))

        out = run("update", "D-SANDBOX", "-I", "stability", script=cc_defects)
        check(out.returncode == 1 and "--impact-why" in out.stderr, "update -I alone: refused")
        out = run("update", "D-SANDBOX", "-I", "stability", "--impact-why", "sandbox",
                  "-N", "2", "-C", "net/mesh", "--cell", "%s:%s:%s" % (config, row, fail_iso),
                  script=cc_defects)
        record = next((d for d in queue() if d["id"] == "D-SANDBOX"), {})
        check(out.returncode == 0 and record.get("impact") == "stability"
              and record.get("reach_source") == "evidence" and record.get("config") == "net/mesh/*"
              and record.get("cells", [{}])[0].get("iso") == fail_iso,
              "defects update: bar, reach, named run")
        blockers = json.loads(run("--at", config, "--json", script=cc_defects).stdout)["defects"]
        check("D-SANDBOX" in [d["id"] for d in blockers], "defects --at: the new blocker listed")
        out = run("remove", "D-SANDBOX", "--why", "sandbox", script=cc_defects)
        check(out.returncode == 1 and "D-SANDBOX" in [d["id"] for d in queue()],
              "remove without a disposition: refused, record kept")
        out = run("remove", "D-SANDBOX", "--why", "sandbox", "--disproved", script=cc_defects)
        retired = [json.loads(x) for x in
                   (tree / "data" / "criteria.runs.jsonl").read_text().splitlines()][-1]
        check(out.returncode == 0 and "D-SANDBOX" not in [d["id"] for d in queue()]
              and retired.get("note") == "retired_by" and retired.get("iso") == fail_iso,
              "remove --disproved: record gone, its run retired in the ledger")

        count = len(queue())
        procs = [subprocess.Popen([sys.executable, cc_defects, "add", "-m", "cc parallel %d" % n,
                                   "--id", "D-CC-PARALLEL-%d" % n], cwd=tree,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                 for n in range(6)]
        procs += [subprocess.Popen([sys.executable, "tools/defects.py", "add", "-m",
                                    "mxfs parallel %d" % n, "--id", "D-MXFS-PARALLEL-%d" % n],
                                   cwd=tree, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                  for n in range(6)]
        codes = [p.wait(timeout=RUN_TIMEOUT_S * 4) for p in procs]
        check(codes == [0] * 12 and len(queue()) == count + 12,
              "12 concurrent adds from both tools: none lost (%d of 12 landed)"
              % (len(queue()) - count))

    print("%d check(s) failed" % len(failures) if failures else "every check passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
