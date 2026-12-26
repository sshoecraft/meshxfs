#!/bin/bash
#
# chk_clean_lap_grade.sh — grade the chk_clean laps of a lap queue: per lap,
# the departures that were not clean (tools/chk_clean_departures.sh), the row's
# verdict, and the kernel-log counts an A/B on a whole-cluster unmount reads.
#
# Usage: tests/chk_clean_lap_grade.sh LABEL LAP [LAP ...]
#
# The nodes' kernlogs are followed kmsg and carry the lines of earlier laps, so
# every count is read only from lines stamped inside the lap's own window: from
# the run directory's start stamp (run_chk_clean_<UTC stamp>-<group>) to 600 s
# after it (the row's manifest budget is 180 s).
#
# Per lap it prints:
#   LAP <n> arm=<defaults|module arguments> dir=<run dir>
#   the non-clean departure lines and the TOTAL line
#   the row's PASS/FAIL line, cut
#   exits: P-HOFF-FREQ-EXIT exit= counts, defer_view_owner_is_sender=<n>
#   marks: counts of P-DEPART-RETARGET-DEPARTED, P-RREL-DEPART-WANTED,
#          P-DEPART-UNCLEAN, P-BOOT-REFUSING
#          and P-TAUTH-HANDOFF / P-TAUTH-ACTIVATE (the pages moved)
# The arm is the lap's queue line's MXFS_EXTRA_MODARGS, "defaults" without one.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
LABEL=${1:?usage: LABEL LAP [LAP ...]}
shift
EV=/mxfs/evidence
for n in "$@"; do
    con=$EV/lapq_${LABEL}_$n.console
    d=$(grep -ao -m1 "$EV/run_chk_clean_[^[:space:]]*" "$con" 2>/dev/null)
    line=$(grep -v '^#' "$EV/lapq_$LABEL.queue" | grep '^[0-9]' | sed -n "${n}p")
    arm=$(printf '%s\n' "$line" | sed -n 's/.*MXFS_EXTRA_MODARGS="\([^"]*\)".*/\1/p' | tr ' ' ',')
    arm=${arm:-defaults}
    echo "LAP $n arm=$arm dir=${d:-none}"
    if [ -z "$d" ] || [ ! -d "$d" ]; then
        echo "  no chk_clean run directory in $con"
        continue
    fi
    timeout 120 "$REPO/tools/chk_clean_departures.sh" "$d" 2>&1 | grep -v 'verdict=clean\|^==' | cut -c1-260
    grep -a 'chk_clean' "$con" | grep -a ' PASS \| FAIL ' | head -1 | cut -c1-220
    stamp=$(basename "$d" | sed -n 's/^run_chk_clean_\([0-9T]*Z\).*/\1/p')
    for f in "$d"/kernlog_*.gz; do zcat "$f"; done | python3 -c '
import sys, re, collections, datetime
t0 = datetime.datetime.strptime(sys.argv[1], "%Y%m%dT%H%M%SZ")
t1 = t0 + datetime.timedelta(seconds=600)
ex = collections.Counter(); own = 0
marks = collections.Counter()
names = ["P-DEPART-RETARGET-DEPARTED", "P-RREL-DEPART-WANTED", "P-DEPART-UNCLEAN", "P-BOOT-REFUSING",
         "P-TAUTH-HANDOFF page", "P-TAUTH-ACTIVATE page"]
for l in sys.stdin.buffer:
    l = l.decode("latin-1")
    m = re.match(r"\[\w{3} (\w{3}) +(\d+) (\d\d:\d\d:\d\d) (\d{4})\]", l)
    if not m:
        continue
    t = datetime.datetime.strptime(" ".join(m.groups()), "%b %d %H:%M:%S %Y")
    if t < t0 or t > t1:
        continue
    for k in names:
        if k in l:
            marks[k] += 1
    m = re.search(r"P-HOFF-FREQ-EXIT .*sender=(\d+)/\S+ exit=(\S+).*ask_owner=(\d+)", l)
    if m:
        ex[m.group(2)] += 1
        if m.group(2) == "defer-view" and m.group(1) == m.group(3):
            own += 1
print("  exits:", dict(ex.most_common(8)), "defer_view_owner_is_sender=%d" % own)
print("  marks:", " ".join("%s=%d" % (k, marks[k]) for k in names))
' "$stamp"
done
