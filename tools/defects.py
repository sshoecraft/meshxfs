#!/usr/bin/env python3
"""The defect ledger: what is broken and still needs work.

THE ONE WAY IN OR OUT. This file is the only reader and the only writer of `data/defects.json`.
Hand-editing the JSON is how two sessions end up disagreeing about what is open, and how an entry
acquires a field nothing else understands.

IT IS A WORK QUEUE, NEVER AN ARCHIVE. A defect that is fixed is REMOVED and the fix becomes a
`CHANGELOG.md` entry. There is no closed status, no resolved status, no pending-verification status
-- an entry that had one would still be sitting in the queue telling every session it was work.

WHAT REPLACED WHAT. `defects.sh` was read-only by design, so adding an entry or transitioning one
meant hand-editing megabytes of JSON, which is why the `tools/ledger_*.py` files exist: written to
make single edits the reader could not. That whole shape is gone.

EVERY DEFECT NAMES THE CONFIGURATION IT REACHES. A defect observed only at 32 nodes on the CAW
DLM does not block a 2-node TCP release, and a queue that cannot say so makes every release
wait on every defect -- which is how a queue stops being a queue and becomes a wall. Two fields
say it, and they DEFAULT TO BLOCKING EVERYTHING:

    nodes   the SMALLEST cluster the defect has been observed on.  1, 2, 4, 32...
            An entry with nodes=2 blocks a 2-node release and every larger one.
            An entry with nodes=32 blocks nothing smaller than 32.
    config  the configurations the evidence reaches, as a class/method/attach pattern
            (tools/configuration.py): `*/*/*` reaches every one and is the default,
            `disk/caw/*` every CAW configuration whatever the attachment,
            `net/mesh/direct` exactly one.  Narrowing it is a claim about reach and
            needs the evidence to say so, exactly like a severity does.  It replaced a
            `dlm` field whose values were compared to the view by exact string, so a
            record tagged `caw` never appeared in a `cawd` view and the reverse.
    platform  the operating system it reaches: a key of data/platforms.json (pve9,
            rhel9, ...) or `any`, the default.  A defect in the RHEL 9 build does not
            block a Proxmox release; one that has only been seen on the Ubuntu rig
            still blocks every platform until someone shows it cannot reach them.

Narrowing these fields DISPOSES OF NOTHING. It records which release an open defect blocks; the
defect stays open, stays in the queue, and still has to be fixed.

WHAT BLOCKS A RELEASE. The product is a filesystem: the module and its shipped tools (mkfs,
chk, resize). `scope` says what a record is a defect IN: `filesystem`, or `harness` (the test
rig, a lap, a grader, the LUN pool, release tooling). A harness defect never blocks a release:
it stays in the queue as work. `impact` says whether a filesystem defect is one this release
refuses to ship: `integrity` (it corrupts or loses data) or `stability` (it crashes, hangs or
shuts a node down); `verify` (the bar is not yet established) and `noblock` (measured, and it
does neither) do not block. `--release` keeps the filesystem records rated integrity or
stability that reach the configuration, and reports how many reaching filesystem records are
still unrated, so a record nobody has read is visible rather than silently passed. Setting a bar
requires `--impact-why`, because "it does not corrupt data and does not crash a node" is a claim
about what was measured. A bar or a scope DISPOSES OF NOTHING: the defect stays in the queue
until it is fixed or disproved.

    tools/defects.py                          the queue, severity order, one line each
    tools/defects.py -d                       the same queue with each one's next step
    tools/defects.py 2/net/mesh/direct        only what blocks that configuration (also --at)
    tools/defects.py 2/disk                   ... every disk-class configuration at 2 nodes
    tools/defects.py 2/net/mesh/direct --release --gate    exit 1 while anything still blocks it
    tools/defects.py 2/net/mesh/direct@pve9 --release --gate  the same, for one platform
    tools/defects.py show <id>                one entry in full
    tools/defects.py add     -s high -m "..." [-N 2] [-C net/mesh] [-n "next step"] [-w "how it shows"]
    tools/defects.py update  <id> [-s ...] [-m ...] [-N ...] [-C ...] [-n ...] [-w ...]
    tools/defects.py update  <id> --scope filesystem|harness
    tools/defects.py update  <id> -I stability --impact-why "what was measured"
    tools/defects.py update  <id> --cell 4/net/mesh/direct:alloc_witness:2026-10-20T07:38:35Z
    tools/defects.py update  <id> --collateral "4/net/mesh/direct:chk_clean:<iso>=the log line"
    tools/defects.py update  <id> --reproducer "command, and how it reaches the cause"
    tools/defects.py remove  <id> --fixed --why "the proven cause, and the run that shows it fixed"
    tools/defects.py remove  <id> --disproved --why "what was measured and what it said"

EVERY BOARD FAILURE A RECORD ACCOUNTS FOR IS NAMED, NOT DESCRIBED. `--cell CONFIG:ROW:ISO` is
one recorded run of a board row (its stamp exactly as `tools/criteria.py show <row>` prints it),
checked against the board's run ledger when it is given; `--collateral CONFIG:ROW:ISO=<evidence>`
is a run that failed because of this defect without measuring it (a node that could not unmount
behind the hung creates), with the log line that shows the dependency. `tools/criteria.py
incidents` lists every failure on the release boards that no open record names -- from any build,
for as long as it is unnamed.

A REMOVAL IS A DISPOSITION. `remove --fixed` is for a proven cause whose fix was reproduced
clean; `remove --disproved` is for direct evidence that the behaviour was not an MXFS defect.
Either way `--why` states what proved it, and the CHANGELOG.md line is printed to paste.
A removal retires only the runs its record names; a run it accounted for but never named (its
control laps, the board run CHANGELOG.md cites) is settled afterwards against the removed id:
    tools/defects.py retire  <removed-id> --fixed --cell CONFIG:ROW:ISO --why "which run it was"
    tools/defects.py rename  <id> D-NEW-SHORTER-ID-0962   a new id, nothing else changes

AN ID IS AT MOST 80 CHARACTERS. It is minted from the summary, so a summary that opens with a
paragraph mints an id nobody can type, grep for or read in a one-line listing -- and truncating one
is not available, because evidence directories, memories and CHANGELOG entries already name the
record. Over the limit, `add` and `rename` REFUSE and ask for a name: pass `--id D-SHORT-NAME`.
    tools/defects.py --json                   the whole queue, for a script
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import signal
import sys
import time
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import configuration  # noqa: E402  (tools/configuration.py: the only parser of a configuration)

#: `defects.py | head` closes the pipe under us, and python turns that into a traceback on stderr
#: plus a non-zero exit. Restoring the default disposition makes it exit quietly, the way every
#: other command in a pipeline does -- a queue nobody can pipe is a queue nobody greps.
try:
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
except (AttributeError, ValueError):
    pass

ROOT = Path(__file__).resolve().parents[1]
#: `MXFS_DEFECTS` points at another queue file, for replaying recorded queues
#: (tests/release_gate/replay.sh) without touching the live one.
LEDGER = Path(os.environ["MXFS_DEFECTS"]) if os.environ.get("MXFS_DEFECTS") \
    else ROOT / "data" / "defects.json"

#: Ordered worst-first. Anything else sorts last rather than being dropped -- an unfamiliar severity
#: must never make a defect vanish out of the queue.
SEVERITIES = ("critical", "high", "major", "medium", "minor")

#: `*/*/*` is the fail-closed default: it reaches every configuration, so an entry nobody has
#: classified holds up every release rather than quietly sliding out of one.
DEFAULT_NODES = 1
DEFAULT_CONFIG = "*/*/*"

#: The platforms a defect can be scoped to are the keys of data/platforms.json, plus `any`, the
#: fail-closed default. Read from the registry so a platform added there is valid here at once.
DEFAULT_PLATFORM = "any"
PLATFORM_REGISTRY = Path(__file__).resolve().parents[1] / "data" / "platforms.json"


def platform_keys() -> tuple:
    try:
        with open(PLATFORM_REGISTRY) as handle:
            return (DEFAULT_PLATFORM,) + tuple(json.load(handle)["platforms"])
    except (OSError, ValueError, KeyError):
        return (DEFAULT_PLATFORM,)


PLATFORMS = platform_keys()

#: HOW a record's reach was set, which is not the same question as what it was set to.
#:
#: A keyword sweep over a record's prose gives a useful number today; only reading the evidence
#: gives a number you can release on. Recording which one happened lets the queue report both,
#: instead of forcing a choice between a heuristic everyone half-trusts and a 93-record wall
#: nobody starts. `heuristic` is explicitly NOT an adjudication: a record whose text names CAW may
#: still reproduce over TCP, and the sweep only reports that the record does not say so.
REACH_SOURCES = ("default", "heuristic", "evidence")
DEFAULT_SOURCE = "default"

#: What a filesystem defect does, adjudicated per record from its evidence. Only the first two
#: block a release.
IMPACTS = ("integrity", "stability", "verify", "noblock")
IMPACT_BLOCKS = ("integrity", "stability")

#: What a record is a defect in. Only a filesystem defect can block a release; absent reads as
#: `filesystem`, so a record nobody has scoped is never silently a harness one.
SCOPES = ("filesystem", "harness")
DEFAULT_SCOPE = "filesystem"

FIELDS = {"severity": "s", "summary": "m", "next": "n", "evidence": "w",
          "nodes": "N", "config": "C", "platform": "P", "impact": "I", "impact_why": "impact-why",
          "scope": "scope"}

#: Held across the whole read-modify-write of every mutating subcommand. The ledger is one JSON
#: document rewritten whole, so without this two concurrent `remove`s each read the same snapshot,
#: each write their own, and the later write silently resurrects the record the earlier one took
#: out -- both reporting success, in a file that carries no dates, so nothing afterwards shows it
#: happened. Measured 2026-09-17 on a copy of the real ledger.
#: Named `.defects.json.lock`, the name ccproject_defects.py locks this same file under
#: (.ccproject/config.json points it here), so a session's write and the harness's exclude
#: each other.
LOCK = LEDGER.with_name("." + LEDGER.name + ".lock")
MUTATORS = ("add", "update", "remove", "rename", "migrate-config", "retire",
            "migrate-evidence-paths")

#: A save measures ~6 ms on the real 858 KB ledger, so anything still holding the lock after this
#: long is wedged rather than busy, and saying so beats blocking a session forever.
LOCK_WAIT_SECONDS = 30

#: A run named as CONFIG:ROW:ISO may carry a date alone, as the runs the board migration brought
#: into the ledgers do (D-DEFECTS-PARSE-CELL-REFUSES-A-DAY-STAMP-SO-MIGRATED-RUNS-CANNOT-BE-NAMED).
#: MXFS_CELL_DAY_STAMP=0 takes only a full stamp, as before: the control.
CELL_DAY_STAMP = os.environ.get("MXFS_CELL_DAY_STAMP", "1") != "0"

#: For `lift_config` only: what a leading bare configuration must not be mistaken for.
SUBCOMMANDS = ("show", "add", "update", "remove", "rename", "migrate-config",
               "migrate-evidence-paths")
VALUE_FLAGS = ("-s", "--severity", "--at")

#: Shown by show_one in their own form, or kept from the batch era and not shown at all.
ORDERED = ("id", "severity", "scope", "nodes", "config", "platform", "opened", "updated",
           "summary", "evidence", "next", "cells", "collateral", "reproducer", "ab",
           "reproducible", "verified_at", "excepted_at", "batches", "rates", "approvals", "noblock")


#: The open lock file, kept for the process's lifetime so the lock is held until it exits. Nothing
#: reads it; binding it is what stops the handle being closed and the lock dropped mid-command.
lock_handle = None


def take_lock() -> None:
    """Hold an exclusive lock for the whole read-modify-write, or say who is holding it.

    A lock taken around `save` alone would not help: the window that loses a record opens at
    `load`, so the lock has to span both. Waiting is bounded rather than indefinite -- a holder
    that has not finished in far longer than a write takes is wedged, and a session told that can
    act, while one blocked forever inside a tool cannot.
    """
    global lock_handle
    LOCK.parent.mkdir(parents=True, exist_ok=True)
    lock_handle = LOCK.open("w")
    deadline = time.monotonic() + LOCK_WAIT_SECONDS
    announced = False
    while True:
        try:
            fcntl.flock(lock_handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except OSError:
            if time.monotonic() >= deadline:
                sys.exit("defects: %s has been held by another defects.py for %ds. That is far "
                         "longer than a write takes, so it is wedged rather than busy: find the "
                         "holder before retrying." % (LOCK, LOCK_WAIT_SECONDS))
            if not announced:
                print("defects: waiting for another defects.py to finish writing the ledger…",
                      file=sys.stderr)
                announced = True
            time.sleep(0.05)


def load() -> dict:
    if not LEDGER.is_file():
        return {"defects": []}
    try:
        with LEDGER.open() as handle:
            data = json.load(handle)
    except ValueError as exc:
        #: Reachable without the lock only if something wrote the file by a path that is not this
        #: tool. Saying which file and what is wrong with it beats a bare traceback, because the
        #: reader's next move is to look at the file.
        raise SystemExit(f"defects: {LEDGER} is not valid JSON: {exc}")
    data.setdefault("defects", [])
    #: A record written by the earlier append path carries its later history in a stray
    #: `next_step` beside the canonical `next`. Fold it in, oldest first, so one field holds the
    #: whole investigation and a replace cannot lose half of it. The fold is saved by whatever
    #: mutator called `load`; a read-only listing sees the folded view without writing.
    for entry in data["defects"]:
        stray = entry.pop("next_step", None)
        if stray:
            have = entry.get("next") or ""
            entry["next"] = (have + " ===== " if have else "") + stray
    return data


def save(data: dict) -> None:
    """Atomically, so a concurrent READER never sees a half-written queue.

    The non-atomic version left an ~6 ms window per write in which `json.load` raised on a
    truncated document; a reader hitting it saw a corrupt ledger rather than the before or after
    state. The lock serialises writers; this makes readers safe without needing one.
    """
    LEDGER.parent.mkdir(parents=True, exist_ok=True)
    temporary = LEDGER.with_suffix(".json.tmp")
    with temporary.open("w") as handle:
        json.dump(data, handle, indent=2)
        handle.write("\n")
    os.replace(temporary, LEDGER)


def rank(entry: dict) -> tuple:
    severity = str(entry.get("severity", "")).lower()
    position = SEVERITIES.index(severity) if severity in SEVERITIES else len(SEVERITIES)
    return position, str(entry.get("id", ""))


def reach(entry: dict) -> tuple:
    """The configuration this defect has been observed on, with the fail-closed defaults applied.

    A missing field is not "unknown, so skip it" -- it is "nobody has established reach, so it
    blocks everything". Reading it any other way turns an unexamined entry into a silently
    narrowed one, which is the relabel this whole design exists to make impossible.
    """
    try:
        nodes = int(entry.get("nodes", DEFAULT_NODES))
    except (TypeError, ValueError):
        nodes = DEFAULT_NODES
    try:
        pattern = configuration.check_pattern(entry.get("config", DEFAULT_CONFIG))
    except configuration.ConfigurationError:
        pattern = DEFAULT_CONFIG
    return max(nodes, 1), pattern


def platform_of(entry: dict) -> str:
    """The platform a defect reaches, fail-closed: missing or unknown reads as `any`."""
    value = str(entry.get("platform", DEFAULT_PLATFORM)).lower()
    return value if value in PLATFORMS else DEFAULT_PLATFORM


def scope_of(entry: dict) -> str:
    """What the record is a defect in: `filesystem` unless it says `harness`."""
    value = str(entry.get("scope", DEFAULT_SCOPE)).lower()
    return value if value in SCOPES else DEFAULT_SCOPE


def blocks(entry: dict, nodes: int, selector: tuple, platform=None) -> bool:
    """Can this defect be exercised by the configuration(s) `nodes`/`selector` on `platform`?

    It can if the cluster is at least as large as the smallest one the defect was seen on, the
    record's pattern overlaps the configurations the view names, and the defect is not confined
    to some other platform. A field the view left open (`defects.py 8`, `defects.py 8/disk`)
    matches every value, and a `platform` of None means none was named, so every platform counts.
    Whether it stops a release is `release_blocker`.
    """
    seen_nodes, pattern = reach(entry)
    if seen_nodes > nodes:
        return False
    if platform is not None and platform_of(entry) not in ("any", platform):
        return False
    return configuration.overlaps(pattern, selector)


def release_blocker(entry: dict) -> bool:
    """A filesystem defect rated integrity or stability. Nothing else stops a release."""
    return scope_of(entry) == "filesystem" and \
        str(entry.get("impact", "")).lower() in IMPACT_BLOCKS


def unrated(entry: dict) -> bool:
    """A filesystem record with no bar yet: it does not block, and --release says how many."""
    return scope_of(entry) == "filesystem" and not entry.get("impact")


def parse_at(text: str) -> tuple:
    """`2/net/mesh/direct`, `2/disk`, `2/net/mesh/direct@pve9`, or a bare `2` meaning every
    configuration at that size.

    Same notation as the board and the run keys, with `@platform` for the operating system a
    release is for, and trailing fields may be left off to ask about a whole class or method.
    """
    spec, _, platform = str(text).strip().partition("@")
    try:
        nodes, selector = configuration.parse_selector(spec)
    except configuration.ConfigurationError as exc:
        sys.exit(f"defects: {exc}")
    platform = platform.strip().lower() or None
    if platform is not None and platform not in PLATFORMS:
        sys.exit(f"defects: platform {platform!r}; expected one of {list(PLATFORMS)} "
                 f"(data/platforms.json)")
    return nodes, selector, platform


def gate_label(gate: tuple) -> str:
    nodes, selector, platform = gate
    label = configuration.selector_label(nodes, selector)
    return label if platform is None else "%s@%s" % (label, platform)


def lift_config(argv: list) -> list:
    """Accept `defects.py 2/net/mesh/direct` as `--at 2/net/mesh/direct`.

    A session names the configuration far more often than it names a subcommand, and having to
    remember `--at` for the common case is how a tool stops being reached for. The leading
    argument is a configuration only when it starts with digits, so it can never shadow `show`,
    `add`, `update` or `remove`.
    """
    rest, skip = list(argv[1:]), False
    for index, token in enumerate(rest):
        if skip:
            skip = False
            continue
        if token in SUBCOMMANDS:
            break
        if token.startswith("-"):
            #: A flag that takes a value would otherwise have its value read as a node count:
            #: `-s 2` is a severity, not a cluster.
            skip = token in VALUE_FLAGS
            continue
        if not re.fullmatch(r"\d+(?:/[A-Za-z*]+)*(@[a-z0-9]+)?", token):
            break
        #: The old two-token spelling (`defects.py 2 tcp`) is refused by name, not half-parsed
        #: into a bare `2` that silently shows every configuration.
        if index + 1 < len(rest) and re.fullmatch(r"[A-Za-z]+", rest[index + 1]) \
                and rest[index + 1] not in SUBCOMMANDS:
            hint = configuration.retired_hint("%s/%s" % (token, rest[index + 1]))
            sys.exit("defects: give the configuration as one key, e.g. %s/net/mesh/direct%s"
                     % (token, "; " + hint if hint else ""))
        return argv[:1] + rest[:index] + ["--at", token] + rest[index + 1:]
    return argv


def tally(entries: list) -> str:
    """`68 critical, 21 high, 4 major` -- worst first, and an unfamiliar severity is still counted.

    A count by severity is the only line most sessions read. Dropping a severity the tool does not
    recognise would silently shrink the queue, so anything unexpected is named and counted where
    it falls rather than folded into a total that no longer adds up.
    """
    counts: dict[str, int] = {}
    for entry in entries:
        counts[str(entry.get("severity", "unset")).lower()] = \
            counts.get(str(entry.get("severity", "unset")).lower(), 0) + 1
    order = [s for s in SEVERITIES if s in counts] + \
            sorted(k for k in counts if k not in SEVERITIES)
    return ", ".join("%d %s" % (counts[k], k) for k in order)


def source_of(entry: dict) -> str:
    value = str(entry.get("reach_source", DEFAULT_SOURCE)).lower()
    return value if value in REACH_SOURCES else DEFAULT_SOURCE


def config_of(entry: dict) -> str:
    """`2/net/mesh` confirmed from evidence, `2/net/mesh?` set by the keyword sweep, `1/any` never
    looked at. Trailing `*` fields are left off: `disk/caw/*` prints as `disk/caw`.

    The question mark is the whole point of recording provenance: a heuristic reach is a useful
    number and a weak claim, and the queue has to be able to show both at once without the reader
    having to remember which records were adjudicated.
    """
    seen_nodes, pattern = reach(entry)
    while pattern.endswith("/*"):
        pattern = pattern[:-2]
    if pattern == "*":
        pattern = "any"
    mark = "?" if source_of(entry) == "heuristic" else ""
    #: `any` is left off: it is every record's default and would widen every line to say nothing.
    where = "" if platform_of(entry) == DEFAULT_PLATFORM else "@" + platform_of(entry)
    return "%d/%s%s%s" % (seen_nodes, pattern, where, mark)


#: An id is something a person types, greps for, and reads in a one-line queue listing. Past the
#: eighties it stops being a name and starts being the summary again: a 104-character id pushed
#: every other column off the terminal and had to be quoted by hand in every message about it.
#: The limit is a refusal and never a truncation -- silently cutting an id would break every
#: evidence directory, memory and CHANGELOG entry that already refers to the record by name.
MAX_ID = 80


def check_id(new_id: str) -> str:
    """The one gate every id passes, whether minted or given."""
    if len(new_id) > MAX_ID:
        sys.exit("defects: the id is %d characters and the limit is %d:\n  %s\n"
                 "Choose a shorter one with --id: name the defect, do not restate the summary."
                 % (len(new_id), MAX_ID, new_id))
    return new_id


def mint(summary: str, taken) -> str:
    """An id from the summary, because a defect nobody can name is one nobody discusses.

    The old ledger's ids were written by hand and read well -- `D-THE-TRAINER-OPTION-NAMES-A-TRAINER
    -OF-THE-WRONG-CLASS` says what is wrong without opening the entry. This keeps that shape without
    asking for it twice.

    It does NOT shorten a long summary into a fitting id. Dropping words picks the name by counting
    characters, and the word it drops is as likely to be the one that distinguishes this record from
    its neighbour as not. A summary too long to name itself is handed back for a name.
    """
    words = re.findall(r"[A-Za-z0-9]+", summary.upper())[:9]
    base = "D-" + "-".join(words) if words else "D-UNNAMED"
    minted, suffix = base, 2
    while minted in taken:
        minted = f"{base}-{suffix}"
        suffix += 1
    return check_id(minted)


def find(data: dict, wanted: str) -> dict:
    """By exact id, else by unique substring -- ids are long and typing one in full is a chore."""
    wanted = wanted.strip()
    for entry in data["defects"]:
        if str(entry.get("id", "")) == wanted:
            return entry
    low = wanted.lower()
    hits = [e for e in data["defects"] if low in str(e.get("id", "")).lower()]
    if len(hits) == 1:
        return hits[0]
    if not hits:
        sys.exit(f"defects: no entry matches {wanted!r}")
    sys.exit("defects: %r matches %d entries:\n  %s"
             % (wanted, len(hits), "\n  ".join(str(e["id"]) for e in hits)))


def flat(text, width: int) -> str:
    """One line, truncated. Summaries here run to a couple of thousand characters, and a queue
    that wraps every one of them across four lines is a queue nobody scans."""
    line = " ".join(str(text).split())
    return line[:width - 1] + "…" if len(line) > width else line


def wrap(text: str, width: int, indent: str) -> str:
    out, line = [], ""
    for word in str(text).split():
        if line and len(line) + 1 + len(word) > width:
            out.append(line)
            line = word
        else:
            line = (line + " " + word).strip()
    if line:
        out.append(line)
    return ("\n" + indent).join(out)


def show_one(entry: dict) -> None:
    print(entry.get("id", "?"))
    print("  %-10s %s" % ("severity", entry.get("severity", "unset")))
    print("  %-10s %s%s" % ("scope", scope_of(entry), "" if entry.get("scope") else " (default)"))
    if entry.get("impact"):
        print("  %-10s %s — %s" % ("bar", entry["impact"], wrap(entry.get("impact_why",""), 80, " "*13)))
    print("  %-10s %s%s" % ("observed", config_of(entry),
                            "" if "nodes" in entry and "config" in entry
                            else "   (defaulted -- reach not established, blocks every release)"))
    for key in ("opened", "updated"):
        if entry.get(key):
            print("  %-10s %s" % (key, entry[key]))
    for key in ("summary", "evidence", "next"):
        if entry.get(key):
            print("  %-10s %s" % (key, wrap(entry[key], 88, " " * 13)))
    for cell in entry.get("cells") or []:
        print("  %-10s %s:%s:%s" % ("cell", cell["config"], cell["row"], cell["iso"]))
    for cell in entry.get("collateral") or []:
        print("  %-10s %s:%s:%s — %s" % ("collateral", cell["config"], cell["row"], cell["iso"],
                                         wrap(cell.get("why", ""), 70, " " * 13)))
    if entry.get("reproducer"):
        print("  %-10s %s" % ("reproducer", wrap(entry["reproducer"], 88, " " * 13)))
    if entry.get("ab"):
        ab = entry["ab"]
        print("  %-10s fix off failed %d/%d, fix on failed %d/%d, build %s, evidence %s"
              % ("ab", ab["off_fail"], ab["off_laps"], ab["on_fail"], ab["on_laps"],
                 ab["build"], ab["evidence"]))
    if entry.get("reproducible"):
        print("  %-10s %s" % ("reproduces", wrap(entry["reproducible"], 88, " " * 13)))
    for rate in entry.get("rates") or []:
        print("  %-10s %s at %s: %d of %d laps failed (%s)"
              % ("rate", rate.get("row"), rate.get("config"), rate.get("k", 0), rate.get("n", 0),
                 rate.get("date")))
    for key, value in entry.items():
        if key not in ORDERED:
            print("  %-10s %s" % (key, wrap(value, 88, " " * 13)))


def cmd_list(data: dict, args) -> int:
    entries = sorted(data["defects"], key=rank)
    total = len(entries)
    if args.severity:
        entries = [e for e in entries if str(e.get("severity", "")).lower() == args.severity]
    gate = None
    if args.at:
        gate = parse_at(args.at)
        entries = [e for e in entries if blocks(e, *gate)]
    unrated_here = 0
    if args.release:
        #: THE RELEASE BAR: 100% data integrity, and stability (no crashes, hangs, shutdowns or
        #: unmountable volumes), of the filesystem. A defect in the harness, or one that does
        #: neither, does not block a release; it stays in the queue as work.
        unrated_here = sum(1 for e in entries if unrated(e))
        entries = [e for e in entries if release_blocker(e)]
    #: THE ONLY LIST PATH THAT CAN FAIL, AND ONLY WHEN ASKED. Every other one exits 0 whether it
    #: printed 16 records or none, so a script could not tell "clear" from "still blocked" without
    #: parsing the output -- which is how a release gate ends up grepping prose. `--gate` makes the
    #: emptiness of the filtered queue the exit status, and it is opt-in so that no existing caller
    #: starts failing because its queue is not empty.
    verdict = 1 if (args.gate and entries) else 0
    if args.json:
        json.dump({"defects": entries}, sys.stdout, indent=2)
        sys.stdout.write("\n")
        return verdict
    if not entries:
        print("no open defects." if not gate
              else "nothing in the queue blocks a %s release (%d open overall)."
                   % (gate_label(gate), total))
        if unrated_here:
            print("NOTE: %d filesystem record%s reaching it %s no bar yet; rate each from its "
                  "evidence (update -I ... --impact-why)." % (unrated_here,
                  "" if unrated_here == 1 else "s", "has" if unrated_here == 1 else "have"))
        return verdict

    width_id = max(len(str(e.get("id", "?"))) for e in entries)
    width_sev = max(len(str(e.get("severity", "unset"))) for e in entries)
    width_cfg = max(len(config_of(e)) for e in entries)
    #: The rule under the queue is drawn to what was actually printed, not to a guess at the
    #: summary column. A rule wider than the terminal wraps and puts a stray line of dashes under
    #: the total, which reads as a second, empty section.
    ruler = 0
    for number, entry in enumerate(entries, 1):
        head = ("%2d. %-*s  %-*s  %-*s  %s"
                % (number, width_sev, entry.get("severity", "unset"),
                   width_cfg, config_of(entry),
                   width_id, entry.get("id", "?"),
                   "" if args.detail else flat(entry.get("summary", ""), 100)))
        ruler = max(ruler, max(len(line) for line in head.splitlines()))
        print(head)
        if args.detail:
            print("    %s" % wrap(entry.get("summary", ""), 92, " " * 4))
            if entry.get("next"):
                print("    next: %s" % wrap(entry["next"], 86, " " * 10))
            print()
    print("-" * ruler)
    kinds: dict[str, int] = {}
    for e in entries:
        kinds[str(e.get("impact", "unadjudicated")).lower()] = \
            kinds.get(str(e.get("impact", "unadjudicated")).lower(), 0) + 1
    firm = sum(1 for e in entries if source_of(e) == "evidence")
    guess = sum(1 for e in entries if source_of(e) == "heuristic")
    blind = len(entries) - firm - guess
    if gate:
        print("Total: %d of %d open block a %s release — %s"
              % (len(entries), total, gate_label(gate), tally(entries)))
    else:
        print("Total: %d open — %s" % (len(entries), tally(entries)))
    #: A gate number is only as good as how its members got there, so the split is printed with it
    #: rather than left for someone to go and check.
    order = [k for k in ("integrity", "stability", "verify", "noblock", "unadjudicated")
             if k in kinds]
    if order:
        print("       bar:   %s" % ", ".join("%d %s" % (kinds[k], k) for k in order))
    print("       reach: %d from evidence, %d from the keyword sweep (marked ?), %d never examined"
          % (firm, guess, blind))
    if unrated_here:
        print("NOTE: %d more filesystem record%s reaching it %s no bar yet; rate each from its "
              "evidence (update -I ... --impact-why)." % (unrated_here,
              "" if unrated_here == 1 else "s", "has" if unrated_here == 1 else "have"))
    if verdict:
        print("GATE: %d record%s still block%s a %s release."
              % (len(entries), "" if len(entries) == 1 else "s",
                 "s" if len(entries) == 1 else "",
                 gate_label(gate) if gate else "any"))
    return verdict


def cmd_show(data: dict, args) -> int:
    show_one(find(data, args.id))
    return 0


def check_impact(value, why) -> None:
    """A bar is a claim about what was measured, so it does not get set without the measurement.

    `noblock` is the only value that takes a record out of `--release`, which makes it the one
    worth a guard -- but every value gets the same one, because "we have not looked" is also
    something a later reader needs stated rather than inferred from a blank field.
    """
    if value is None:
        return
    if str(value).lower() not in IMPACTS:
        sys.exit(f"defects: impact {value!r}; expected one of {list(IMPACTS)}")
    if not str(why or "").strip():
        sys.exit("defects: -I/--impact needs --impact-why saying what was measured and what it "
                 "said. A bar recorded without one is a relabel, not an adjudication.")


def board_tool():
    """tools/criteria.py as a module, for the board runs a record names. Imported only by the
    commands that touch the board, so listing the queue never depends on it."""
    import criteria  # noqa: E402
    return criteria


def parse_cell(text: str, collateral: bool) -> dict:
    """`CONFIG:ROW:ISO`, or `CONFIG:ROW:ISO=<evidence>` for a collateral run. The stamp has
    colons of its own, so the configuration and the row are the first two fields and the stamp is
    the rest."""
    why = ""
    if collateral:
        text, sep, why = text.partition("=")
        if not sep or not why.strip():
            sys.exit("defects: --collateral needs CONFIG:ROW:ISO=<the log evidence that this run "
                     "failed because of the defect>; a run that only failed at the same time is "
                     "not collateral")
    criteria = board_tool()
    if criteria.RELEASE_STEP_SETTLE:
        #: The stamp is anchored at the end: a release step's row (`release:<step>`) has a colon
        #: of its own, and splitting at the first two colons read row `release` and stamp
        #: `<step>:...`.
        #: A run the board migration brought into a ledger keeps the date its board recorded and
        #: no time (`32/disk/caw/mpath:prep_cluster:2026-09-10`), so such a stamp is a date alone;
        #: MXFS_CELL_DAY_STAMP=0 takes only a full stamp, as before.
        stamp = r"\d{4}-\d\d-\d\d(?:T\d\d:\d\d:\d\dZ)?" if CELL_DAY_STAMP \
            else r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"
        match = re.fullmatch(r"([^:]+):(.+):(" + stamp + ")", text.strip())
        fields = match.groups() if match else None
    else:
        config, sep1, rest = text.strip().partition(":")
        row, sep2, iso = rest.partition(":")
        fields = (config, row, iso) if sep1 and sep2 and iso else None
    if not fields:
        sys.exit(f"defects: {text!r}: a board run is CONFIG:ROW:ISO, e.g. "
                 "4/net/mesh/direct:alloc_witness:2026-10-20T07:38:35Z")
    config, row, iso = fields
    #: A release step's run (tools/release_run.py: row `release:<step>`) is filed under the
    #: configuration the orchestrator gave it, which may be a placeholder such as `1/any`.
    parsed = config if criteria.RELEASE_STEP_SETTLE and row.startswith("release:") \
        else criteria.parse_at(config)
    cell = {"config": parsed, "row": row, "iso": iso}
    if collateral:
        cell["why"] = why.strip()
    return cell


def check_cells(cells: list) -> None:
    """Every named run exists in its board's run ledger and did not pass. A record that names a
    run nobody recorded, or a passing one, accounts for nothing."""
    criteria = board_tool()
    for cell in cells:
        # tools/release_run.py writes every release step's run into the primary ledger, whatever
        # configuration it files it under: the drbd step's, under 2/net/mesh/drbd, was looked for
        # in the DRBD board's and could never be named
        board = criteria.run_board(cell["config"], cell["row"])
        run = criteria.ledger_run(board, cell["config"], cell["row"], cell["iso"])
        if run is None:
            sys.exit("defects: %s at %s records no run stamped %s (recorded: %s)"
                     % (cell["row"], cell["config"], cell["iso"],
                        ", ".join(str(r.get("iso", "?")) for r in
                                  criteria.ledger_runs(board, cell["config"], cell["row"])[:12])))
        if run.get("outcome") == "PASS":
            sys.exit("defects: %s at %s run %s PASSED; a record names the runs that failed"
                     % (cell["row"], cell["config"], cell["iso"]))


def add_cells(entry: dict, args) -> list:
    """Append the runs named by --cell and --collateral to the record, once each."""
    changed = []
    for key, given in (("cells", args.cell or []), ("collateral", args.collateral or [])):
        new = [parse_cell(text, key == "collateral") for text in given]
        if not new:
            continue
        check_cells(new)
        have = entry.setdefault(key, [])
        seen = {(c["config"], c["row"], c["iso"]) for c in have}
        for cell in new:
            if (cell["config"], cell["row"], cell["iso"]) not in seen:
                have.append(cell)
                seen.add((cell["config"], cell["row"], cell["iso"]))
        changed.append(key)
    return changed


def drop_cells(data: dict, entry: dict, args) -> list:
    """Stop naming runs this record's removal must not retire as its own.

    A removal retires every run its record names, as fixed or disproved (retire_cells). A run a
    record names for a failure another cause produced would be settled by a fix that did not end
    it, and a removal was rejected for exactly that (data/reviews/P20261023-5e015a.md, Check 4: a
    DRBD alloc_witness run that fails with or without the fix and whose failure an open major
    record owns). The queue could add a run to a record but never take one away. A run is dropped
    only when it stays accounted for without this record: a standing disposition already settles
    it, or another open record names it, so the incident gate reads it as before. The run's own
    evidence for the drop, and what still accounts for the run, go into this record's evidence."""
    given = getattr(args, "drop_cell", None) or []
    if not given:
        return []
    why = (getattr(args, "drop_why", None) or "").strip()
    if not why:
        sys.exit("defects: --drop-cell needs --drop-why: the run's own evidence that this "
                 "record's cause is not what failed it")
    criteria = board_tool()
    dropped = []
    for text in given:
        cell = parse_cell(text, False)
        key = (cell["config"], cell["row"], cell["iso"])
        field = next((f for f in ("cells", "collateral")
                      if any((c["config"], c["row"], c["iso"]) == key
                             for c in entry.get(f) or [])), None)
        if field is None:
            sys.exit("defects: %s does not name %s" % (entry["id"], text))
        board = criteria.run_board(cell["config"], cell["row"])
        others = [x["id"] for x in data["defects"] if x is not entry and any(
            (c["config"], c["row"], c["iso"]) == key
            for c in (x.get("cells") or []) + (x.get("collateral") or []))]
        standing = criteria.settled(board, *key)
        if standing:
            still = "settled (%s)" % standing
        elif others:
            still = "named by " + ", ".join(others)
        else:
            sys.exit("defects: %s is neither settled nor named by another open record: dropping "
                     "it would leave a failure nothing accounts for" % text)
        entry[field] = [c for c in entry[field] if (c["config"], c["row"], c["iso"]) != key]
        dropped.append("%s:%s:%s, %s" % (key + (still,)))
    note = "%s: no longer names %s: %s" % (date.today().isoformat(), "; ".join(dropped), why)
    have = entry.get("evidence") or ""
    entry["evidence"] = have + [note] if isinstance(have, list) else \
        ((have + " ===== " if have else "") + note)
    return ["cells", "evidence"]


def tree_build() -> str:
    """This tree's mxfs.ko srcversion: the build the named rows must pass on."""
    import subprocess
    try:
        out = subprocess.run(["modinfo", "-F", "srcversion", str(ROOT / "mxfs.ko")],
                             capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return out.stdout.strip() if out.returncode == 0 else ""


def retire_cells(entry: dict, disposition: str, why: str, configs=None) -> list:
    """Append a `retired_by` note for every board run the record names (at `configs`, or
    everywhere), to each board's run ledger, under each board's lock taken in path order.
    Returns the lines to report."""
    criteria = board_tool()
    cells = [c for c in list(entry.get("cells") or []) + list(entry.get("collateral") or [])
             if configs is None or c["config"] in configs]
    by_board: dict = {}
    for cell in cells:
        by_board.setdefault(criteria.run_board(cell["config"], cell["row"]), []).append(cell)
    mark = {"defect": entry["id"], "disposition": disposition, "date": date.today().isoformat(),
            "why": why[:400]}
    handles, report = [], []
    for path in sorted(by_board, key=str):
        handles.append(criteria.lock_board(path))
    for path in sorted(by_board, key=str):
        notes = []
        for cell in by_board[path]:
            if criteria.ledger_run(path, cell["config"], cell["row"], cell["iso"]) is None:
                report.append("%s:%s:%s is not in the run ledger; nothing to retire"
                              % (cell["config"], cell["row"], cell["iso"]))
                continue
            notes.append(criteria.note(cell["config"], cell["row"], cell["iso"], "retired_by", mark))
            report.append("retired %s:%s:%s" % (cell["config"], cell["row"], cell["iso"]))
        criteria.append_ledger(path, notes)
    del handles
    return report


def cmd_add(data: dict, args) -> int:
    if not args.summary:
        sys.exit("defects: add needs -m/--summary saying what is broken")
    check_impact(args.impact, args.impact_why)
    severity = (args.severity or "medium").lower()
    if severity not in SEVERITIES:
        sys.exit(f"defects: severity {severity!r}; expected one of {list(SEVERITIES)}")
    if args.nodes is not None and args.nodes < 1:
        sys.exit("defects: -N/--nodes is the smallest cluster it was seen on; at least 1")

    taken = {str(e.get("id", "")) for e in data["defects"]}
    entry = {"id": check_id(args.id.strip()) if args.id else mint(args.summary, taken),
             "severity": severity,
             "nodes": DEFAULT_NODES if args.nodes is None else args.nodes,
             "config": args.config or DEFAULT_CONFIG,
             "opened": date.today().isoformat(),
             "summary": args.summary}
    if entry["id"] in taken:
        sys.exit(f"defects: {entry['id']} already exists")
    if args.evidence:
        entry["evidence"] = args.evidence
    if args.next:
        entry["next"] = args.next
    if args.impact:
        entry["impact"] = str(args.impact).lower()
        entry["impact_why"] = args.impact_why
    if args.platform:
        entry["platform"] = args.platform.lower()
    if args.scope:
        entry["scope"] = args.scope
    if args.reproducer:
        entry["reproducer"] = args.reproducer
    add_cells(entry, args)

    data["defects"].append(entry)
    save(data)
    print(f"added {entry['id']}  ({config_of(entry)})")
    return 0


def cmd_update(data: dict, args) -> int:
    entry = find(data, args.id)
    changed = []
    #: -w and -n replace. On a record that already holds evidence or a next step, a replace wipes
    #: the history the record is for (2026-10-21: an -w meant to add a second sighting erased the
    #: first's evidence), so it needs --replace; adding goes through -W and -a.
    for field, flag, add in (("evidence", "-w", "-W"), ("next", "-n", "-a")):
        value = getattr(args, field if field != "next" else "next_step", None)
        if value and entry.get(field) and not getattr(args, "replace", False):
            sys.exit(f"defects: {entry['id']} already has {field}; {flag} would replace it. "
                     f"Add to it with {add}, or pass --replace to replace it on purpose")
    for field in FIELDS:
        value = getattr(args, field if field != "next" else "next_step", None)
        if value is not None and value != "":
            entry[field] = value.lower() if field in ("config", "platform", "impact", "scope") \
                else value
            changed.append(field)
    #: A record's next step is its investigation, oldest finding first; every
    #: session so far rebuilt it by hand as "old ===== new" because -n replaces.
    #: The separator is the one those hand-built records already use.
    #: It appends to `next`, the field every other path reads and prints. An earlier version wrote
    #: a separate `next_step`, which `-n` then silently left in place while replacing `next`, so a
    #: record could carry two next-step histories and a replace could destroy the canonical one
    #: while the caller checked the stray one. `load` folds any such field back into `next`.
    #: A record written before the fields were text keeps them as a list of entries (the
    #: 32-node records of 2026-08 and 2026-09); an append to one adds an entry, so the list
    #: neither breaks the append nor is flattened into text it was not written as.
    appended = getattr(args, "append_next", None)
    if appended:
        have = entry.get("next") or ""
        if isinstance(have, list):
            entry["next"] = have + [appended]
        else:
            entry["next"] = (have + " ===== " if have else "") + appended
        changed.append("next")
    #: The same for evidence: a board cell a record accounts for (configuration, row, verdict,
    #: stamp) is added to what the record already cites, never typed over it.
    appended = getattr(args, "append_evidence", None)
    if appended:
        have = entry.get("evidence") or ""
        if isinstance(have, list):
            entry["evidence"] = have + [appended]
        else:
            entry["evidence"] = (have + " ===== " if have else "") + appended
        changed.append("evidence")
    changed += add_cells(entry, args)
    changed += drop_cells(data, entry, args)
    if args.reproducer:
        entry["reproducer"] = args.reproducer
        changed.append("reproducer")
    if not changed:
        sys.exit("defects: update needs at least one of -s/-m/-n/-a/-w/-W/-N/-C/-P/-I/--scope/"
                 "--cell/--collateral/--drop-cell/--reproducer")
    #: Checked against what the record will HOLD, not only against what this call passed, so that
    #: `-I noblock` on a record whose reason was written earlier is accepted while `-I noblock` with
    #: no reason anywhere is not.
    if "impact" in changed:
        check_impact(entry["impact"], entry.get("impact_why"))
    elif "impact_why" in changed and not entry.get("impact"):
        sys.exit("defects: --impact-why is the reason for a bar, and this record has none. "
                 "Set both, with -I/--impact.")
    #: Setting reach BY HAND means someone read the record. That is the only thing that upgrades a
    #: heuristic guess to a claim the release gate can rest on.
    if "nodes" in changed or "config" in changed or "platform" in changed:
        entry["reach_source"] = "evidence"
    if "severity" in changed and str(entry["severity"]).lower() not in SEVERITIES:
        sys.exit(f"defects: severity {entry['severity']!r}; expected one of {list(SEVERITIES)}")
    if "nodes" in changed and int(entry["nodes"]) < 1:
        sys.exit("defects: -N/--nodes is the smallest cluster it was seen on; at least 1")
    entry["updated"] = date.today().isoformat()
    save(data)
    print(f"updated {entry['id']}: {', '.join(changed)}  ({config_of(entry)})")
    return 0


def cmd_remove(data: dict, args) -> int:
    """A defect leaves ONLY on evidence, and what leaves is written down somewhere else.

    `--why` IS NOT OPTIONAL. An entry that cannot say what was measured is not fixed, and removing
    it without that is how a known defect becomes a "known limitation" by attrition -- which is the
    whole reason the ledger exists.
    """
    entry = find(data, args.id)
    if not args.why:
        sys.exit("defects: remove needs --why saying what was measured and what it said")
    disposition = "fixed" if args.fixed else "disproved"
    report = retire_cells(entry, disposition, args.why)
    data["defects"] = [e for e in data["defects"] if e is not entry]
    save(data)

    print(f"removed {entry['id']} ({'FIXED AND VERIFIED' if disposition == 'fixed' else 'DISPROVED'})")
    for line in report:
        print("  " + line)
    print("\nThe fix belongs in CHANGELOG.md. Paste this under today's version:\n")
    print(f"- **{entry.get('summary', entry['id'])}** — {args.why}")
    return 0


def cmd_retire(data: dict, args) -> int:
    """Settle board runs that a record already REMOVED accounted for but never named.

    A removal retires the runs its record names (retire_cells), and only those. A run the record's
    evidence or its CHANGELOG entry describes, but that never went in with --cell (a failure of its
    reproducer, one of its control laps, the board run that first exposed it), stays an incident
    for good: the record that would settle it is gone, and `update --cell` needs an open one.
    Measured 2026-11-04: `tools/criteria.py incidents` listed the 2/net/mesh/mpath
    path_fence_degraded run that CHANGELOG.md names as the evidence of a removed, fixed and
    verified record, and the ten control and fix laps of another. This names such a run against
    the removed record, with the note a removal writes. The record must be out of the queue and
    CHANGELOG.md must name it, so the removal is on record; `--why` says which of the record's
    runs this was, from the run's own evidence."""
    rid = args.id.strip()
    if any(str(e.get("id", "")) == rid for e in data["defects"]):
        sys.exit("defects: %s is still in the queue: name its runs with `update --cell`, and its "
                 "removal retires them" % rid)
    try:
        changelog = (ROOT / "CHANGELOG.md").read_text(errors="replace")
    except OSError as exc:
        sys.exit("defects: cannot read CHANGELOG.md: %s" % exc)
    if rid not in changelog:
        sys.exit("defects: CHANGELOG.md does not name %s; a run is retired only by a removal that "
                 "is on record" % rid)
    if not (args.why or "").strip():
        sys.exit("defects: retire needs --why: which of the removed record's runs this was, from "
                 "the run's own evidence")
    cells = [parse_cell(text, False) for text in args.cell or []]
    if not cells:
        sys.exit("defects: retire needs at least one --cell CONFIG:ROW:ISO")
    check_cells(cells)
    disposition = "fixed" if args.fixed else "disproved"
    report = retire_cells({"id": rid, "cells": cells}, disposition, args.why)
    print("retired against %s (%s)" % (rid, "FIXED AND VERIFIED" if disposition == "fixed"
                                       else "DISPROVED"))
    for line in report:
        print("  " + line)
    print("\nThis changes what the board says. It belongs in CHANGELOG.md:\n")
    print("- **Board: runs of %s retired after its removal** — %s" % (rid, args.why))
    return 0


def cmd_rename(data: dict, args) -> int:
    """A new id for an existing record; nothing else about it changes.

    Ids are minted from the summary and can run to a dozen words, which nobody types and nobody
    reads in a queue listing.  The numeric suffix (`-0962`) is how evidence directories, memories
    and CHANGELOG entries refer to a record, so a rename that drops it must be deliberate: the tool
    warns and keeps going, because the id is the user's to choose.
    """
    entry = find(data, args.id)
    new_id = args.new_id.strip()
    if not re.fullmatch(r"D-[A-Z0-9][A-Z0-9-]*", new_id):
        sys.exit(f"defects: {new_id!r} is not an id of the form D-WORDS-LIKE-THIS[-0962]")
    check_id(new_id)
    if any(str(e.get("id", "")) == new_id for e in data["defects"]):
        sys.exit(f"defects: {new_id} already exists")
    old_id = str(entry.get("id", ""))
    old_suffix = re.search(r"-(\d{3,4})$", old_id)
    if old_suffix and not new_id.endswith("-" + old_suffix.group(1)):
        print(f"warning: {old_id} ends in -{old_suffix.group(1)} and {new_id} does not; "
              "evidence directories and CHANGELOG entries refer to it by that number")
    entry["id"] = new_id
    entry["updated"] = date.today().isoformat()
    save(data)
    print(f"renamed {old_id}\n     -> {new_id}  ({config_of(entry)})")
    return 0


def config_pattern(text: str) -> str:
    """argparse type for -C: a valid class/method/attach pattern, normalised."""
    try:
        return configuration.check_pattern(text)
    except configuration.ConfigurationError as exc:
        raise argparse.ArgumentTypeError(str(exc))


#: What each retired `dlm` value becomes. The attachment is left open (`*`) on every record: none
#: of them recorded which attachment its evidence came from, and a reach is narrowed only from a
#: record's own evidence, never by a migration.
DLM_TO_CONFIG = {"any": "*/*/*", "tcp": "net/mesh/*", "caw": "disk/caw/*",
                 "cawd": "disk/caw/*", "cawp": "disk/caw/*", "xfs": "xfs"}


def cmd_migrate_config(data: dict, args) -> int:
    """ONE TIME: replace each record's `dlm` with a `config` pattern, keeping field order."""
    if any("config" in e for e in data["defects"]):
        sys.exit("defects: %s is already migrated" % LEDGER)
    counts: dict[str, int] = {}
    for position, entry in enumerate(data["defects"]):
        old = str(entry.get("dlm", "any")).lower()
        pattern = DLM_TO_CONFIG.get(old, DEFAULT_CONFIG)
        counts["%s -> %s" % (old, pattern)] = counts.get("%s -> %s" % (old, pattern), 0) + 1
        rebuilt = {}
        for key, value in entry.items():
            if key == "dlm":
                rebuilt["config"] = pattern
            else:
                rebuilt[key] = value
        if "config" not in rebuilt:
            rebuilt["config"] = pattern
        data["defects"][position] = rebuilt
    for line in sorted(counts):
        print("%-24s %d" % (line, counts[line]))
    print("records: %d" % len(data["defects"]))
    if args.dry_run:
        print("dry run: nothing written")
        return 0
    save(data)
    print("migrated %s" % LEDGER)
    return 0


#: The rig evidence store is /mxfs/evidence on the host and on every node; it is no longer mounted
#: inside the tree, so a citation of /mxfs/evidence/X names nothing. X itself did not move.
EVIDENCE_PATH_RULES = (
    (re.compile(r"/mxfs/evidence"), "/mxfs/evidence"),
    (re.compile(r"/mxfs/evidence"), "/mxfs/evidence"),
    (re.compile(r"(?<![\w/.-])/mxfs/evidence"), "/mxfs/evidence"),
)


def rewrite_evidence_paths(value, counter: list):
    if isinstance(value, str):
        for pattern, replacement in EVIDENCE_PATH_RULES:
            value, n = pattern.subn(replacement, value)
            counter[0] += n
        return value
    if isinstance(value, list):
        return [rewrite_evidence_paths(item, counter) for item in value]
    if isinstance(value, dict):
        return {key: rewrite_evidence_paths(item, counter) for key, item in value.items()}
    return value


def cmd_migrate_evidence_paths(data: dict, args) -> int:
    """ONE TIME: cite each evidence file at /mxfs/evidence, where it is, instead of /mxfs/evidence."""
    counter = [0]
    touched = 0
    for position, entry in enumerate(data["defects"]):
        before = counter[0]
        data["defects"][position] = rewrite_evidence_paths(entry, counter)
        if counter[0] != before:
            touched += 1
    print("citations rewritten: %d in %d of %d records" % (counter[0], touched, len(data["defects"])))
    if args.dry_run or not counter[0]:
        print("nothing written")
        return 0
    save(data)
    print("migrated %s" % LEDGER)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description="what is broken and still needs work",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__.split("    tools/defects.py")[0].strip())
    parser.add_argument("-d", "--detail", action="store_true",
                        help="include each one's next step")
    parser.add_argument("-s", "--severity", help="filter the queue by severity")
    parser.add_argument("--at", metavar="NODES[/CLASS[/METHOD[/ATTACH]]][@PLATFORM]",
                        help="only what blocks those configurations, e.g. 2/net/mesh/direct, "
                             "2/disk or 2/net/mesh/direct@pve9. May also be given bare: "
                             "`defects.py 2/net/mesh/direct`")
    parser.add_argument("--release", action="store_true",
                        help="only what blocks a release: filesystem defects rated integrity or "
                             "stability")
    parser.add_argument("--gate", action="store_true",
                        help="exit 1 if anything is left after the filters, 0 if nothing is. "
                             "Without it every list exits 0, empty or not.")
    parser.add_argument("--json", action="store_true", help="the queue as JSON")

    subs = parser.add_subparsers(dest="command")

    show = subs.add_parser("show", help="one entry in full")
    show.add_argument("id")

    add = subs.add_parser("add", help="record a new defect")
    add.add_argument("-s", "--severity", default="medium", choices=SEVERITIES)
    add.add_argument("-m", "--summary", required=True, help="what is broken")
    add.add_argument("-w", "--evidence", help="how it shows, and what was measured")
    add.add_argument("-n", "--next", help="the next step")
    add.add_argument("-N", "--nodes", type=int,
                     help="smallest cluster it was observed on (default %d)" % DEFAULT_NODES)
    add.add_argument("-C", "--config", type=config_pattern,
                     help="class/method/attach pattern the evidence reaches, e.g. disk/caw "
                          "(default %s)" % DEFAULT_CONFIG)
    add.add_argument("-P", "--platform", choices=PLATFORMS,
                     help="platform it reaches, from data/platforms.json (default %s)"
                          % DEFAULT_PLATFORM)
    add.add_argument("--scope", choices=SCOPES,
                     help="what it is a defect in (default %s); a harness defect never blocks "
                          "a release" % DEFAULT_SCOPE)
    add.add_argument("-I", "--impact", choices=IMPACTS,
                     help="the release bar this behaviour crosses; %s block a release"
                          % " and ".join(IMPACT_BLOCKS))
    add.add_argument("--impact-why", dest="impact_why",
                     help="what was measured that establishes that bar; required with -I")
    add.add_argument("--id", help="override the generated id; at most %d characters. "
                     "Required when the summary is too long to name itself." % MAX_ID)
    add.add_argument("--cell", action="append", metavar="CONFIG:ROW:ISO",
                     help="a board run this record accounts for (repeat for each)")
    add.add_argument("--collateral", action="append", metavar="CONFIG:ROW:ISO=EVIDENCE",
                     help="a board run that failed because of this defect, with the log "
                          "evidence of the dependency (repeat for each)")
    add.add_argument("--reproducer", help="the test that reaches the cause, and how")

    update = subs.add_parser("update", help="change an entry")
    update.add_argument("id")
    update.add_argument("-s", "--severity", choices=SEVERITIES)
    update.add_argument("-m", "--summary")
    update.add_argument("-w", "--evidence", help="replace the evidence (needs --replace when the "
                                                 "record has some; -W adds to it)")
    update.add_argument("--replace", action="store_true",
                        help="let -w / -n replace a field that already holds text")
    update.add_argument("-W", "--append-evidence", dest="append_evidence",
                        help="append to the evidence after a ' ===== ' separator instead of "
                             "replacing it")
    update.add_argument("-n", "--next", dest="next_step")
    update.add_argument("-a", "--append-next", dest="append_next",
                        help="append to the next step after a ' ===== ' separator instead of "
                             "replacing it")
    update.add_argument("-N", "--nodes", type=int,
                        help="smallest cluster it was observed on")
    update.add_argument("-C", "--config", type=config_pattern,
                        help="class/method/attach pattern the evidence reaches, e.g. disk/caw")
    update.add_argument("-P", "--platform", choices=PLATFORMS,
                        help="platform it reaches, from data/platforms.json")
    update.add_argument("--scope", choices=SCOPES,
                        help="what it is a defect in; a harness defect never blocks a release")
    update.add_argument("-I", "--impact", choices=IMPACTS,
                        help="the release bar this behaviour crosses; %s block a release"
                             % " and ".join(IMPACT_BLOCKS))
    update.add_argument("--impact-why", dest="impact_why",
                        help="what was measured that establishes that bar; required with -I")
    update.add_argument("--cell", action="append", metavar="CONFIG:ROW:ISO",
                        help="add a board run this record accounts for (repeat for each)")
    update.add_argument("--collateral", action="append", metavar="CONFIG:ROW:ISO=EVIDENCE",
                        help="add a board run that failed because of this defect, with the log "
                             "evidence of the dependency (repeat for each)")
    update.add_argument("--drop-cell", dest="drop_cell", action="append", metavar="CONFIG:ROW:ISO",
                        help="stop naming a run that a standing disposition already settles or "
                             "another open record names (repeat; needs --drop-why)")
    update.add_argument("--drop-why", dest="drop_why",
                        help="--drop-cell: the run's own evidence that this record's cause did "
                             "not fail it")
    update.add_argument("--reproducer", help="the test that reaches the cause, and how")

    remove = subs.add_parser("remove", help="it is fixed or it was never real")
    remove.add_argument("id")
    disposition = remove.add_mutually_exclusive_group(required=True)
    disposition.add_argument("--fixed", action="store_true",
                             help="FIXED AND VERIFIED: the proven cause is fixed and the "
                                  "reproducer ran clean")
    disposition.add_argument("--disproved", action="store_true",
                             help="DISPROVED: direct evidence that it was not an MXFS defect")
    remove.add_argument("--why", required=True,
                        help="what was measured and what it said")

    retire = subs.add_parser("retire",
                             help="settle board runs that a record already removed accounted for "
                                  "but never named")
    retire.add_argument("id", help="the removed record's id, as CHANGELOG.md names it")
    retired_as = retire.add_mutually_exclusive_group(required=True)
    retired_as.add_argument("--fixed", action="store_true",
                            help="the record was removed FIXED AND VERIFIED")
    retired_as.add_argument("--disproved", action="store_true",
                            help="the record was removed DISPROVED")
    retire.add_argument("--cell", action="append", metavar="CONFIG:ROW:ISO", required=True,
                        help="a board run the removed record accounted for (repeat for each)")
    retire.add_argument("--why", required=True,
                        help="which of the record's runs this was, from the run's own evidence")

    rename = subs.add_parser("rename", help="give an entry a new id; nothing else changes")
    rename.add_argument("id")
    rename.add_argument("new_id", help="the new id, D-WORDS-LIKE-THIS-0962 (keep the number); "
                        "at most %d characters" % MAX_ID)

    migrate = subs.add_parser("migrate-config",
                              help="one time: replace each record's dlm field with a config pattern")
    migrate.add_argument("--dry-run", action="store_true")

    migrate_paths = subs.add_parser("migrate-evidence-paths",
                                    help="one time: cite evidence at /mxfs/evidence instead of "
                                         "/mxfs/evidence")
    migrate_paths.add_argument("--dry-run", action="store_true")

    args = parser.parse_args(lift_config(sys.argv)[1:])
    for missing in ("at", "release", "gate", "nodes", "config", "platform", "next_step", "summary",
                    "evidence", "id", "next", "impact", "impact_why", "cell", "collateral",
                    "reproducer", "fixed", "disproved", "scope"):
        if not hasattr(args, missing):
            setattr(args, missing, None)
    #: BEFORE `load`, because the window that loses a record spans the read as well as the write.
    #: Read-only paths do not take it: `save` is atomic, so a reader sees the before or the after
    #: state and never a torn document, and making every listing contend for a lock would make the
    #: one command every session runs able to block.
    if args.command in MUTATORS:
        take_lock()
    data = load()

    if args.command == "show":
        return cmd_show(data, args)
    if args.command == "add":
        return cmd_add(data, args)
    if args.command == "update":
        return cmd_update(data, args)
    if args.command == "remove":
        return cmd_remove(data, args)
    if args.command == "retire":
        return cmd_retire(data, args)
    if args.command == "rename":
        return cmd_rename(data, args)
    if args.command == "migrate-config":
        return cmd_migrate_config(data, args)
    if args.command == "migrate-evidence-paths":
        return cmd_migrate_evidence_paths(data, args)
    return cmd_list(data, args)


if __name__ == "__main__":
    sys.exit(main())
