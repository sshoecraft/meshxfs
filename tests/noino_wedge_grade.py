#!/usr/bin/env python3
"""Read the no-inode fence's freeze and wedge evidence out of integrity/benchmark row runs.

    python3 tests/noino_wedge_grade.py <row-dir>... [--workload devtree]

A row dir is $INTEGRITY_STATE/results/<track>/<row>/<N>n/<stamp> (or the benchmark's).  For every
run r<k> of the workload, every node's kernel_log.<node>.txt (or dmesg.<node>.txt) is read and this
prints, per node: how many lines the log kept and whether it starts at the run's mark; the counts of
the fence's lines; the largest stall a P-NOINO-DRAIN-RETRY reported; every P-NOINO-WEDGE-ITEM line
verbatim with what its fields say about why xfsaild could not write the item (pinned, which lock is
held and by whom, the AG metadata interlock); every P-NOINO-WEDGE-HOLDER line with the stack that
follows it and whether that stack holds an xfs_trans_ frame; every P-ILOCK-HOLD-SLOW line.  Then a
run line: EXPOSED when a fence's minimum stayed frozen through four bounded pushes (a stall of 4 or
more, or any wedge report), REPRODUCED when a node shut down on P-NOINO-RELFENCE-WEDGE.

It also reads the directory-room walk (xfs/xfs_inode.c mxfs_secure_dir_room): every
P-DIR-ROOM-SLOW line (a walk of dir_room_slow_ms or longer, 1000 ms by default) is counted with its
longest wall, the longest are printed verbatim, and a wedge holder whose stack is inside
mxfs_secure_dir_room is flagged.  Each row's arm is read back from steps/describe.<node>: the
MODARGS line harness/node/fs.sh prints with every CMPBENCH_MXFS_MODARGS argument's live value (no
line means the row ran without extra arguments; its arm is then the switch's default as the PARAMS
line read it from the loaded module).  The last table sums the runs per arm.

It grades no hypothesis: it prints the lines and the fields the queue header's readings name, for
the reader to grade (/mxfs/evidence/lapq_nrw1.queue, lapq_drt1.queue, the record
D-NOINO-RELEASE-WEDGE-SHUT-A-NODE-DOWN-UNDER-4-NODE-DEVTREE-CHURN-0-90-134).  A log that does not
start at its mark, or that kept exactly 5000 lines (the gate's default tail), is flagged: a count
from it may be missing the run's start.
"""
import glob
import os
import re
import sys

COUNTED = [
    "P-NOINO-DRAIN-RETRY",
    "P-NOINO-LISTDRAIN",
    "P-NOINO-CONVOY ",
    "P-NOINO-CONVOY-CHAIN",
    "P-NOINO-DRAIN-STUCK",
    "P-NOINO-RELFENCE-WEDGE",
    "P-NOINO-WEDGE-ITEM",
    "P-NOINO-WEDGE-HOLDER",
    "P-ILOCK-HOLD-SLOW",
    "P-DIR-ROOM-SLOW",
    "Shutting down filesystem",
]
FIELD = re.compile(r"(\w+)=(\S+)")
STALL = re.compile(r"P-NOINO-DRAIN-RETRY .*\bstall=(\d+)")
ROOM_MS = re.compile(r"P-DIR-ROOM-SLOW .*\bms=(\d+)")
ROOM_SHOWN = 8
# xfs/xfs_inode.c mxfs_dir_room_note prints at most this many a module load: a node at it
# walked slowly more often than its count says
ROOM_BUDGET = 400
ILOCK_MS = re.compile(r"P-ILOCK-HOLD-SLOW .*\bheld_ms=(\d+)")
STACK_LINE = re.compile(r"^\[\s*[\d.]+\]\s+(\?\s+)?[\w.]+\+0x[0-9a-f]+/0x[0-9a-f]+|Call Trace:|^\[\s*[\d.]+\]\s+<TASK>|task:")


def as_int(value, default=None):
    try:
        return int(value, 0)
    except (TypeError, ValueError):
        return default


def item_reading(line):
    """What a P-NOINO-WEDGE-ITEM line's fields say about why the item was not written."""
    fields = dict(FIELD.findall(line))
    if " BUF " in line:
        pin = as_int(fields.get("pin"), 0)
        sema = as_int(fields.get("sema"), 1)
        refused = fields.get("agmeta_refused") == "1"
        why = []
        if pin > 0:
            why.append(f"PINNED(pin={pin})")
        if sema <= 0:
            why.append(f"LOCKED(lock_pid={fields.get('lock_pid')} lock_ip={fields.get('lock_ip')} age_ms={fields.get('lock_age_ms')})")
        if refused:
            why.append(f"AGMETA-REFUSED(ag_cached={fields.get('ag_cached')} ag_holders={fields.get('ag_holders')})")
        if not why:
            why.append("UNPINNED-UNLOCKED-NOT-REFUSED")
        return f"BUF ops={fields.get('ops')} agno={fields.get('agno')} " + " ".join(why)
    if " INODE " in line:
        ipin = as_int(fields.get("ipin"), 0)
        bpin = as_int(fields.get("bp_pin"), 0)
        bsema = as_int(fields.get("bp_sema"), 1)
        ilocked = fields.get("ilocked")
        why = []
        if ipin > 0 or bpin > 0:
            why.append(f"PINNED(ipin={ipin} bp_pin={bpin})")
        if bsema <= 0:
            why.append(f"CLUSTER-LOCKED(bp_lock_pid={fields.get('bp_lock_pid')} bp_lock_ip={fields.get('bp_lock_ip')} age_ms={fields.get('bp_lock_age_ms')})")
        if ilocked == "1":
            why.append(f"ILOCKED(last_excl={fields.get('ilk_wr_pid')} at={fields.get('ilk_wr_at')} age_ms={fields.get('ilk_wr_age_ms')})")
        if not why:
            why.append("UNPINNED-UNLOCKED")
        return f"INODE tgt_ino={fields.get('tgt_ino')} iflags={fields.get('iflags')} " + " ".join(why)
    if " EFI " in line:
        return f"EFI owner_pid={fields.get('owner_pid')} ag0={fields.get('ag0')}"
    return f"OTHER type={fields.get('type')} intent={fields.get('intent')}"


def read_log(path):
    with open(path, "r", errors="replace") as f:
        lines = f.read().splitlines()
    out = []
    counts = {k: 0 for k in COUNTED}
    max_stall = 0
    room = []
    ilock = []
    for line in lines:
        for k in COUNTED:
            if k in line:
                counts[k] += 1
        m = STALL.search(line)
        if m:
            max_stall = max(max_stall, int(m.group(1)))
        m = ROOM_MS.search(line)
        if m:
            room.append((int(m.group(1)), line.strip()))
        m = ILOCK_MS.search(line)
        if m:
            ilock.append(int(m.group(1)))
    first = next((l for l in lines if l.strip()), "")
    marked = "CMPBENCH-MARK" in first
    out.append(f"    lines={len(lines)} starts_at_mark={'yes' if marked else 'NO'}"
               + ("  CAPPED-AT-5000(the start may be missing)" if len(lines) == 5000 else ""))
    out.append("    counts: " + " ".join(f"{k.strip()}={v}" for k, v in counts.items()))
    out.append(f"    max_retry_stall={max_stall}")
    room_max = max((ms for ms, _ in room), default=0)
    sites = {}
    arms = {}
    for _, line in room:
        fields = dict(FIELD.findall(line))
        sites[fields.get("site", "?")] = sites.get(fields.get("site", "?"), 0) + 1
        arms[fields.get("trylock_first", "?")] = arms.get(fields.get("trylock_first", "?"), 0) + 1
    out.append(f"    dir_room_slow={len(room)} max_ms={room_max} sum_ms={sum(ms for ms, _ in room)}"
               + " sites=[" + " ".join(f"{s}:{n}" for s, n in sorted(sites.items())) + "]"
               + " trylock_first=[" + " ".join(f"{a}:{n}" for a, n in sorted(arms.items())) + "]"
               + (f"  SATURATED-AT-{ROOM_BUDGET}(the count is a floor)" if len(room) >= ROOM_BUDGET else ""))
    out.append(f"    ilock_hold_slow={len(ilock)} max_held_ms={max(ilock, default=0)} sum_held_ms={sum(ilock)}")
    for ms, line in sorted(room, key=lambda r: -r[0])[:ROOM_SHOWN]:
        out.append(f"    ROOM  {line}")
    holders_in_room = 0
    for i, line in enumerate(lines):
        if "P-NOINO-WEDGE-ITEM" in line:
            out.append(f"    ITEM  {line.strip()}")
            out.append(f"          -> {item_reading(line)}")
        elif "P-NOINO-WEDGE-HOLDER" in line:
            out.append(f"    HOLDER {line.strip()}")
            stack = []
            for nxt in lines[i + 1:i + 60]:
                if STACK_LINE.search(nxt):
                    stack.append(nxt.strip())
                elif stack:
                    break
            trans = any("xfs_trans_" in s for s in stack)
            in_room = any("mxfs_secure_dir_room" in s for s in stack)
            holders_in_room += 1 if in_room else 0
            out.append(f"          stack_lines={len(stack)} has_xfs_trans_frame={'yes' if trans else 'no'}"
                       f" in_room_walk={'yes' if in_room else 'no'}")
            for s in stack[:40]:
                out.append(f"          | {s}")
        elif "P-ILOCK-HOLD-SLOW" in line or "P-NOINO-RELFENCE-WEDGE" in line or "P-NOINO-DRAIN-STUCK" in line:
            out.append(f"    LINE  {line.strip()}")
    exposed = max_stall >= 4 or counts["P-NOINO-WEDGE-ITEM"] > 0
    return {
        "out": out,
        "exposed": exposed,
        "wedge": counts["P-NOINO-RELFENCE-WEDGE"] > 0,
        "marked": marked,
        "room": len(room),
        "room_max": room_max,
        "room_saturated": len(room) >= ROOM_BUDGET,
        "ilock": len(ilock),
        "ilock_max": max(ilock, default=0),
        "holders_in_room": holders_in_room,
        "items": counts["P-NOINO-WEDGE-ITEM"],
    }


def row_arm(row):
    """The row's MODARGS as every node's describe step read them back, or why there is no one arm.

    A row run without extra arguments has no MODARGS line; its arm is then the module's own default
    of the switch, as the describe step's PARAMS line read it from the loaded module
    ('default dir_room_trylock_first=<v>'), or (none) when that line does not carry it (a package
    or harness from before the switch was added to it)."""
    seen = {}
    for path in sorted(glob.glob(os.path.join(row, "steps", "describe.*"))):
        if path.endswith(".rc"):
            continue
        node = os.path.basename(path).split(".", 1)[1]
        with open(path, errors="replace") as f:
            text = f.read().splitlines()
        lines = [l.strip() for l in text if l.startswith("MODARGS")]
        if lines:
            seen[node] = lines[0][len("MODARGS"):].strip()
            continue
        dflt = None
        for l in text:
            if l.startswith("PARAMS"):
                m = re.search(r"\bdir_room_trylock_first=(\S*)", l)
                if m and m.group(1):
                    dflt = m.group(1)
        seen[node] = "default dir_room_trylock_first=%s" % dflt if dflt is not None else "(none)"
    if not seen:
        return "(no describe step)", seen
    values = set(seen.values())
    if len(values) == 1:
        return values.pop(), seen
    return "MIXED", seen


def main(argv):
    workload = "devtree"
    rows = []
    i = 0
    while i < len(argv):
        if argv[i] == "--workload" and i + 1 < len(argv):
            workload = argv[i + 1]
            i += 2
            continue
        rows.append(argv[i])
        i += 1
    if not rows:
        print(__doc__.strip())
        return 2
    runs = 0
    per_arm = {}
    for row in rows:
        arm, seen = row_arm(row)
        print(f"=== ROW {row}")
        print(f"  arm: {arm}  (" + " ".join(f"{n}=[{v}]" for n, v in sorted(seen.items())) + ")")
        for run in sorted(glob.glob(os.path.join(row, workload, "r*"))):
            runs += 1
            print(f"=== RUN {run}")
            gate = os.path.join(run, "gate.txt")
            void = False
            if os.path.exists(gate):
                with open(gate, errors="replace") as f:
                    for g in f.read().splitlines():
                        print(f"  gate: {g}")
                        # harness/row.sh: the workload's input changed (SOURCE_CHANGED); the
                        # kernel logs still measured the filesystem, the integrity check did not
                        void |= g.startswith("VOID")
            else:
                print("  gate: (no gate.txt)")
            logs = sorted(glob.glob(os.path.join(run, "kernel_log.*.txt")))
            if not logs:
                logs = sorted(glob.glob(os.path.join(run, "dmesg.*.txt")))
            if not logs:
                print("  NO KERNEL LOG KEPT: this run measured nothing here")
                continue
            any_exposed = any_wedge = False
            all_marked = True
            room = room_max = holders_in_room = items = ilock = ilock_max = saturated = 0
            for log in logs:
                print(f"  node {os.path.basename(log)}")
                got = read_log(log)
                for o in got["out"]:
                    print(o)
                any_exposed |= got["exposed"]
                any_wedge |= got["wedge"]
                all_marked &= got["marked"]
                room += got["room"]
                room_max = max(room_max, got["room_max"])
                saturated += 1 if got["room_saturated"] else 0
                ilock += got["ilock"]
                ilock_max = max(ilock_max, got["ilock_max"])
                holders_in_room += got["holders_in_room"]
                items += got["items"]
            print(f"  RUN {os.path.basename(run)}: logs={len(logs)} all_start_at_mark={'yes' if all_marked else 'NO'} "
                  f"void={'yes' if void else 'no'} "
                  f"EXPOSED={'yes' if any_exposed else 'no'} REPRODUCED={'yes' if any_wedge else 'no'} "
                  f"DIR_ROOM_SLOW={room} max_ms={room_max} saturated_nodes={saturated} "
                  f"ILOCK_HOLD_SLOW={ilock} max_held_ms={ilock_max} "
                  f"WEDGE_ITEMS={items} HOLDERS_IN_ROOM_WALK={holders_in_room}")
            a = per_arm.setdefault(arm, {"runs": 0, "unmarked": 0, "void": 0, "exposed": 0, "reproduced": 0,
                                         "room": 0, "room_max": 0, "saturated": 0, "ilock": 0,
                                         "ilock_max": 0, "items": 0, "holders_in_room": 0})
            a["runs"] += 1
            a["void"] += 1 if void else 0
            a["unmarked"] += 0 if all_marked else 1
            a["exposed"] += 1 if any_exposed else 0
            a["reproduced"] += 1 if any_wedge else 0
            a["room"] += room
            a["room_max"] = max(a["room_max"], room_max)
            a["saturated"] += saturated
            a["ilock"] += ilock
            a["ilock_max"] = max(a["ilock_max"], ilock_max)
            a["items"] += items
            a["holders_in_room"] += holders_in_room
    print(f"=== {runs} run(s) of {workload} read from {len(rows)} row dir(s)")
    for arm, a in sorted(per_arm.items()):
        print(f"ARM [{arm}] runs={a['runs']} not_all_marked={a['unmarked']} void={a['void']} exposed={a['exposed']} "
              f"reproduced={a['reproduced']} dir_room_slow={a['room']} max_ms={a['room_max']} "
              f"saturated_nodes={a['saturated']} ilock_hold_slow={a['ilock']} max_held_ms={a['ilock_max']} "
              f"wedge_items={a['items']} holders_in_room_walk={a['holders_in_room']}")
    return 0 if runs else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
