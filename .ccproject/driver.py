"""MXFS's ccproject driver.

ccproject_criteria.py and ccproject_defects.py serve MXFS's release state through this file. The
data stays where the rig writes it (`data/criteria.json`, its run ledger
`data/criteria.runs.jsonl`, `data/defects.json`; `.ccproject/config.json` points there), and
every MXFS rule comes from the code the harness already runs: `tools/criteria.py` grades a cell
from the run ledger, `tools/defects.py` decides a defect's reach and whether it blocks a release.
Nothing here re-implements either, so a session and the harness cannot disagree about a verdict.

What each hook carries over:

- `applies`  the configurations a row exists on (applies_to, min/max nodes).
- `grade`    a cell's mark from the run ledger on one build: required passes, unresolved
             INCOMPLETE/INFRA runs, failures a defect names, settled runs.
- `roll_up`  a row's mark from its cells', as tools/criteria.py rolls them up (UNKNOWN, not
             PARTIAL, when nothing is green and nothing failed).
- `before_result` / `on_result`
             a recorded result as tools/criteria.py records it: --build required, an unknown status
             recorded as FAIL rather than refused, a budget overrun or an operation stall over the
             policy limit recorded FAIL, the outcome, and the run appended to the ledger first.
- `blocks`   a filesystem defect rated integrity or stability that reaches the configuration
             (`--at`, or the board's `--cell`).
- `unrated`  the gate's NOTE counts the filesystem records with no bar that reach it.
- `on_write` / `on_remove`
             a defect's reach, bar, scope and named runs; a removal needs a disposition and
             retires the runs the record names.
- commands   criteria: incidents, rates, lap, rows, runs, amend, infra, unamend, unretire;
             defects: retire.

The harness (run.sh and the scripts beside it) still calls tools/criteria.py and
tools/defects.py directly; both tools write the same files under the same lock names as
ccproject, so neither can save over the other.
"""
import argparse
import os
import sys
from pathlib import Path

API = 1

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import criteria as board  # noqa: E402  (tools/criteria.py)
import defects as queue  # noqa: E402  (tools/defects.py)

#: `ccproject`, the tool module that loaded this file, is set on this module before it runs.


def tool() -> str:
    """Which ccproject tool loaded this driver: "criteria" or "defects"."""
    return "criteria" if ccproject.FILENAME == "criteria.json" else "defects"


def check_paths() -> None:
    """The file ccproject reads must be the one tools/criteria.py and tools/defects.py read.
    They differ when MXFS_SPEC or MXFS_DEFECTS points the tools at a replayed copy, and then a
    session would get ccproject's answer from one file graded with rules read from another."""
    if tool() == "criteria":
        mine, theirs, knob = ccproject.board_path(), board.SPEC, "MXFS_SPEC"
    else:
        mine, theirs, knob = ccproject.ledger_path(), queue.LEDGER, "MXFS_DEFECTS"
    if Path(mine).resolve() != Path(theirs).resolve():
        sys.exit("%s: ccproject reads %s and tools/%s.py reads %s (%s); a replay runs the "
                 "tools directly" % (tool(), mine, tool(), theirs, knob))


def primary_only(config: str) -> None:
    """ccproject writes data/criteria.json. A configuration whose results live on a board of its
    own (data/configurations.json attaches.<a>.board, or MXFS_CRIT) is recorded by its rig through
    tools/criteria.py, which writes that board; written here, the result would land on the wrong
    board and grade nothing."""
    own = board.board_for(config)
    if Path(own).resolve() != Path(board.SPEC).resolve():
        sys.exit("criteria: results at %s are kept on %s; its rig records them with "
                 "tools/criteria.py update" % (config, os.path.relpath(own, ROOT)))


# ---------------------------------------------------------------------------------------------
# criteria
# ---------------------------------------------------------------------------------------------

def applies(data, row):
    return [config for config in board.CONFIGS if board.applies(row, config)]


def grade(data, row, value, record, build):
    build = build or ""
    if value is not None:
        return board.grade(row, value, build, board.board_for(value))["mark"]
    #: A row with no cell yet: every configuration it applies to, each graded on its own board
    #: (the module's default board follows the command line, which here is ccproject's).
    return roll_up(data, row, [board.grade(row, config, build, board.board_for(config))["mark"]
                               for config in board.CONFIGS if board.applies(row, config)])


def roll_up(data, row, marks):
    """tools/criteria.py roll_up: PASS only when every configuration is, FAIL on any failing
    mark, PARTIAL with some green, else UNKNOWN."""
    if not marks:
        return "UNKNOWN"
    if all(mark in board.GREEN for mark in marks):
        return "PASS"
    if any(mark in ("FAIL", "BLOCKED", "ABORTED", "INCOMPLETE", "INFRA") for mark in marks):
        return "FAIL"
    if any(mark in board.GREEN for mark in marks):
        return "PARTIAL"
    return "UNKNOWN"


def before_result(data, row, value, results, args):
    """tools/criteria.py cmd_update's rules, applied to the result before ccproject writes it."""
    if value is None:
        sys.exit("criteria: a measurement needs --at CONFIGURATION saying which configuration it "
                 "was measured on; a status with no configuration is how one column's green gets "
                 "read as the whole matrix")
    config = board.parse_at(value)
    primary_only(config)
    if not results.get("build") and config != board.BASELINE:
        sys.exit("criteria: --build is required: a result that names no build cannot be graded "
                 "against any release (the run's module srcversion, read from the nodes)")
    raw = str(results.get("status") or "").upper().strip().replace("_", " ")
    reason = results.get("reason") or ""
    status = raw
    if raw and raw not in board.STATUSES:
        #: Never refuse a result: a refused write leaves the PENDING marker to outlive it, and
        #: finalize then discards what may have been a hang.
        status = "FAIL"
        reason = "status %s, recorded as FAIL%s%s" % (raw, "; " if reason else "", reason)
    previous = board.cell_of(row, config)
    status = status or str(previous.get("status", "UNKNOWN"))
    outcome = str(args.outcome or "").upper().strip() or board.outcome_of(status, reason)
    if outcome and outcome not in board.OUTCOMES:
        sys.exit(f"criteria: outcome {outcome!r}; expected one of {list(board.OUTCOMES)}")
    applied = args.applied_budget if args.applied_budget else board.budget_of(row)
    overrun = ""
    if args.elapsed_s is not None:
        if args.calibrate:
            reason = ("[CALIBRATION: budget not enforced, elapsed=%ss]%s%s"
                      % (args.elapsed_s, " " if reason else "", reason))
        elif applied and args.elapsed_s > applied and status in board.GREEN:
            status, outcome = "FAIL", "FAIL"
            reason = ("budget exceeded: elapsed=%ss > budget=%ss (functional checks passed)%s%s"
                      % (args.elapsed_s, applied, "; " if reason else "", reason))
            overrun = ("  OVERRUN: %ss against a %ss budget — recorded FAIL, not PASS"
                       % (args.elapsed_s, applied))
    measured = results["measured"] if "measured" in results else previous.get("measured", "")
    stall = board.stall_over_limit(measured)
    if stall and outcome == "PASS":
        status, outcome = "FAIL", "FAIL"
        reason = ("operation stall %d ms is over the %d s limit "
                  "(data/release_policy.json stall_limit_s): a stability defect%s%s"
                  % (stall, int(board.policy().get("stall_limit_s", 30)), "; " if reason else "",
                     reason))
    results["status"] = status
    results["measured"] = measured
    if reason:
        results["reason"] = reason
    args.mxfs_result = {"config": config, "outcome": outcome, "applied": applied,
                        "raw": raw if raw and raw != status else "", "overrun": overrun,
                        "variant": args.variant or ("calibrate" if args.calibrate else "")}


def rebuild(record: dict) -> None:
    """Empty a cell ccproject has just written, keeping its display history, so tools/criteria.py
    write_cell lays it out exactly as the harness's own writes are laid out."""
    history = record.get("history")
    record.clear()
    if history:
        record["history"] = history


def on_result(data, row, value, record, args):
    if getattr(args, "cmd", None) == "finalize":
        return settle(row, value, record)
    result = args.mxfs_result
    config = result["config"]
    fields = dict(record)
    rebuild(record)
    iso = board.fresh_iso(row, config, board.SPEC)
    cell = board.write_cell(row, config, fields.get("status"), fields.get("measured", ""),
                            fields.get("reason", ""), args.elapsed_s, fields.get("build") or "",
                            iso=iso, outcome=result["outcome"], raw_status=result["raw"],
                            budget_s=result["applied"], run_id=fields.get("run_id"),
                            batch=args.batch, variant=result["variant"],
                            evidence=fields.get("evidence"), seed=args.seed,
                            platform=args.platform, kernel=args.kernel)
    if fields.get("window"):
        cell["window"] = fields["window"]
    #: The ledger first, flushed to disk; ccproject saves the board after this returns, so the
    #: board can never get ahead of the record of the run.
    if result["outcome"]:
        board.append_ledger(board.SPEC, [board.run_record(config, row.get("id"), cell,
                                                          result["outcome"])])
    print("recorded %s [%s] %s (outcome %s) at %s" % (row["id"], config, cell["status"],
                                                     result["outcome"] or "-", iso))
    if result["overrun"]:
        print(result["overrun"])


def settle(row, value, record):
    """A marker a dead run left, as tools/criteria.py finalize records it: in flight -> ABORTED
    (an INCOMPLETE outcome, an incident until a reviewed disposition says why), never reached ->
    NOT RUN (UNREACHED), with the run appended to the ledger."""
    if value is None:
        return
    started = str(record.get("status", "")).upper() == "INCOMPLETE"
    if started:
        status, outcome = "ABORTED", "INCOMPLETE"
        text = ("run died while this test was executing — result unknown; an incident until a "
                "reviewed disposition says why (it may have wedged the node)")
    else:
        status, outcome = "NOT RUN", "UNREACHED"
        text = "sweep ended before reaching this test — not a result"
    marker = {k: record.get(k) for k in board.MARKER_FIELDS if record.get(k)}
    rebuild(record)
    written = board.write_cell(row, value, status, "", text, None, marker.pop("build", ""),
                               iso=board.fresh_iso(row, value, board.SPEC), outcome=outcome,
                               **marker)
    board.append_ledger(board.SPEC, [board.run_record(value, row.get("id"), written, outcome)])


# ---------------------------------------------------------------------------------------------
# defects
# ---------------------------------------------------------------------------------------------

def blocks(data, entry, args):
    """Blocks a release: a filesystem defect rated integrity or stability, reaching the
    configuration asked about (every configuration when none is named)."""
    if not queue.release_blocker(entry):
        return False
    at = getattr(args, "at", None) or getattr(args, "cell", None)
    if at:
        return queue.blocks(entry, *queue.parse_at(at))
    return True


def unrated(data, entry, args):
    """For the gate's NOTE: a filesystem record with no bar yet, reaching the configuration asked
    about. It does not block, and the count keeps it visible rather than silently passed."""
    if not queue.unrated(entry):
        return False
    at = getattr(args, "at", None)
    if at:
        return queue.blocks(entry, *queue.parse_at(at))
    return True


def on_write(data, entry, args, command):
    """tools/defects.py add/update for the fields ccproject does not know: reach (nodes, config,
    platform), the release bar (impact, impact_why), scope, the board runs a record names, and its
    reproducer. Returns whether any of them changed."""
    changed = []
    if command == "add":
        queue.check_impact(args.impact, args.impact_why)
        if args.nodes is not None and args.nodes < 1:
            sys.exit("defects: -N/--nodes is the smallest cluster it was seen on; at least 1")
        #: The fail-closed defaults are written, not left absent: a record nobody has classified
        #: blocks every release, and says so in its own fields.
        order = dict(entry)
        entry.clear()
        for key in ("id", "severity"):
            entry[key] = order.pop(key)
        entry["nodes"] = queue.DEFAULT_NODES if args.nodes is None else args.nodes
        entry["config"] = args.config or queue.DEFAULT_CONFIG
        entry.update(order)
        if args.impact:
            entry["impact"] = str(args.impact).lower()
            entry["impact_why"] = args.impact_why
        if args.platform:
            entry["platform"] = args.platform.lower()
        if args.scope:
            entry["scope"] = args.scope
        if args.reproducer:
            entry["reproducer"] = args.reproducer
        queue.add_cells(entry, args)
        return True
    for field in ("nodes", "config", "platform", "impact", "impact_why", "scope"):
        value = getattr(args, field, None)
        if value is not None and value != "":
            entry[field] = value.lower() if field in ("config", "platform", "impact", "scope") \
                else value
            changed.append(field)
    changed += queue.add_cells(entry, args)
    changed += queue.drop_cells(data, entry, args)
    if args.reproducer:
        entry["reproducer"] = args.reproducer
        changed.append("reproducer")
    if "impact" in changed:
        queue.check_impact(entry["impact"], entry.get("impact_why"))
    elif "impact_why" in changed and not entry.get("impact"):
        sys.exit("defects: --impact-why is the reason for a bar, and this record has none. "
                 "Set both, with -I/--impact.")
    #: Setting reach by hand means someone read the record: the only thing that upgrades a
    #: keyword-sweep guess to a claim the release gate can rest on.
    if {"nodes", "config", "platform"} & set(changed):
        entry["reach_source"] = "evidence"
    if "nodes" in changed and int(entry["nodes"]) < 1:
        sys.exit("defects: -N/--nodes is the smallest cluster it was seen on; at least 1")
    return bool(changed)


def on_remove(data, entry, args):
    """A defect leaves only on a disposition, and the board runs it names are retired with it."""
    if not (args.fixed or args.disproved):
        sys.exit("defects: remove needs --fixed (FIXED AND VERIFIED: the proven cause is fixed and "
                 "the reproducer ran clean) or --disproved (direct evidence that it was not an "
                 "MXFS defect)")
    return queue.retire_cells(entry, "fixed" if args.fixed else "disproved", args.why)


class AtGate(argparse.Action):
    """`--at C` asks what blocks a release at C, so it implies --gate."""

    def __call__(self, parser, namespace, values, option_string=None):
        namespace.at = values
        namespace.gate = True


# ---------------------------------------------------------------------------------------------
# parsers
# ---------------------------------------------------------------------------------------------

def options(parser):
    check_paths()
    if tool() == "defects":
        parser.add_argument("--at", action=AtGate, metavar="NODES[/CLASS[/METHOD[/ATTACH]]][@PLATFORM]",
                            help="what blocks a release at those configurations, e.g. "
                                 "2/net/mesh/direct, 2/disk or 2/net/mesh/direct@pve9; implies "
                                 "--gate")


def run_on_board(fn):
    """A tools/criteria.py annotation, under the lock of the board it appends to. When that is
    the file ccproject has already locked, the hold is handed over (two holds of one flock from
    one process would wait on each other); a board of its own (the configuration's rig board) is
    locked here, as tools/criteria.py's own main would."""
    def command(data, args):
        if Path(board.CRITERIA).resolve() == Path(ccproject.board_path()).resolve():
            board.lock_handle = ccproject.lock_handle
        else:
            board.take_lock()
        return fn(data, args)
    return command


def commands(sub):
    if tool() == "criteria":
        criteria_commands(sub)
    else:
        defects_commands(sub)


def criteria_commands(sub):
    update = sub.choices["update"]
    update.add_argument("-e", "--elapsed-s", type=int, dest="elapsed_s",
                        help="wall seconds; over the budget records FAIL, not PASS")
    update.add_argument("--outcome", help=f"one of {list(board.OUTCOMES)}, when the harness knows "
                                          "better than the status says")
    update.add_argument("--applied-budget", type=int, dest="applied_budget",
                        help="the budget the harness applied (scaled by node count, or the soak's "
                             "length); the row's own budget when absent")
    update.add_argument("--calibrate", action="store_true",
                        help="a run establishing a budget that does not exist yet: recorded as a "
                             "variant, never grading a release")
    update.add_argument("--batch", help="the declared verification batch this run is a lap of")
    update.add_argument("--variant", help="what made this run not the plain build: it grades "
                                          "nothing")
    update.add_argument("--seed", help="the run's random seed, where the row takes one")
    update.add_argument("--platform", help="the platform the nodes ran (data/platforms.json key)")
    update.add_argument("--kernel", help="the nodes' kernel release")

    def readonly(name, fn, help_text):
        parser = sub.add_parser(name, help=help_text)
        parser.set_defaults(driver_command=fn, driver_readonly=True)
        return parser

    p = readonly("incidents", lambda data, args: board.cmd_incidents(args),
                 "every FAIL, INCOMPLETE or INFRA nothing accounts for; exit 1 while any")
    p.add_argument("--at", metavar="CONFIGURATION")
    p.add_argument("--board", action="append",
                   help="a board file instead of the release boards (repeatable)")
    p = readonly("rates", lambda data, args: board.cmd_rates(args),
                 "each row's recorded failure rate (scheduling only)")
    p.add_argument("--at", metavar="CONFIGURATION")
    p = readonly("lap", lambda data, args: board.cmd_lap(args),
                 "one run.sh run's own verdict, from the runs it recorded")
    p.add_argument("run_id")
    p = readonly("rows", lambda data, args: board.cmd_rows(data, args),
                 "the matrix as TSV, for the harness dispatch loop")
    p.add_argument("--at", metavar="CONFIGURATION")
    p = readonly("runs", lambda data, args: board.show_one(
                     board.find(data, args.id),
                     board.Paint(sys.stdout.isatty() and not args.no_colour), args.build or ""),
                 "one criterion at every configuration, with its recorded runs and their stamps")
    p.add_argument("id")

    def annotation(name, fn, help_text, text_flag, text_help):
        parser = sub.add_parser(name, help=help_text)
        parser.set_defaults(driver_command=run_on_board(fn))
        parser.add_argument("id")
        parser.add_argument("--at", metavar="CONFIGURATION", required=True)
        parser.add_argument("--iso", required=True, help="the run's stamp, as `runs` prints it")
        parser.add_argument(text_flag, required=True, help=text_help,
                            dest=text_flag.lstrip("-").replace("-", "_"))

    annotation("amend", board.cmd_amend, "annotate one recorded FAIL as the detector's fault",
               "--detector-defect", "what the detector got wrong, the evidence the cluster did "
               "the right thing, and the detector fix already in the tree")
    annotation("infra", board.cmd_infra, "annotate one run as an infrastructure fault", "--why",
               "the positive evidence, from outside MXFS, that the rig failed first")
    annotation("unamend", lambda data, args: board.withdraw(data, args, "detector_defect",
                                                            "unamended"),
               "take back an amendment whose case did not hold", "--why",
               "what was measured that shows the amendment's case was wrong")
    annotation("unretire", lambda data, args: board.withdraw(data, args, "retired_by",
                                                             "unretired"),
               "take back a retirement whose fix did not hold", "--why",
               "what was measured that shows the fix did not hold")


def defects_commands(sub):
    for name in ("add", "update"):
        parser = sub.choices[name]
        parser.add_argument("-N", "--nodes", type=int,
                            help="smallest cluster it was observed on (default %d)"
                                 % queue.DEFAULT_NODES)
        parser.add_argument("-C", "--config", type=queue.config_pattern,
                            help="class/method/attach pattern the evidence reaches, e.g. disk/caw "
                                 "(default %s)" % queue.DEFAULT_CONFIG)
        parser.add_argument("-P", "--platform", choices=queue.PLATFORMS,
                            help="platform it reaches, from data/platforms.json (default %s)"
                                 % queue.DEFAULT_PLATFORM)
        parser.add_argument("--scope", choices=queue.SCOPES,
                            help="what it is a defect in (default %s); a harness defect never "
                                 "blocks a release" % queue.DEFAULT_SCOPE)
        parser.add_argument("-I", "--impact", choices=queue.IMPACTS,
                            help="the release bar it crosses; %s block a release"
                                 % " and ".join(queue.IMPACT_BLOCKS))
        parser.add_argument("--impact-why", dest="impact_why",
                            help="what was measured that establishes that bar; required with -I")
        parser.add_argument("--cell", action="append", metavar="CONFIG:ROW:ISO",
                            help="a board run this record accounts for (repeat for each)")
        parser.add_argument("--collateral", action="append", metavar="CONFIG:ROW:ISO=EVIDENCE",
                            help="a board run that failed because of this defect, with the log "
                                 "evidence of the dependency (repeat for each)")
        parser.add_argument("--reproducer", help="the test that reaches the cause, and how")
    update = sub.choices["update"]
    update.add_argument("--drop-cell", dest="drop_cell", action="append",
                        metavar="CONFIG:ROW:ISO",
                        help="stop naming a run a standing disposition settles or another open "
                             "record names (repeat; needs --drop-why)")
    update.add_argument("--drop-why", dest="drop_why",
                        help="--drop-cell: the run's own evidence that this record's cause did "
                             "not fail it")

    retire = sub.add_parser("retire", help="settle board runs that a record already removed "
                                           "accounted for but never named")
    retire.set_defaults(driver_command=lambda data, args: queue.cmd_retire(data, args))
    retire.add_argument("id", help="the removed record's id, as CHANGELOG.md names it")
    retired_as = retire.add_mutually_exclusive_group(required=True)
    retired_as.add_argument("--fixed", action="store_true")
    retired_as.add_argument("--disproved", action="store_true")
    retire.add_argument("--cell", action="append", metavar="CONFIG:ROW:ISO", required=True)
    retire.add_argument("--why", required=True,
                        help="which of the record's runs this was, from the run's own evidence")
