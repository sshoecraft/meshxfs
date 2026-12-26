#!/bin/bash
# guard_census — no single-node fast path may be added without being classified.
#
# WHY THIS IS A BOARD CRITERION AND NOT A CODE-REVIEW HABIT.
#
# `mxfs_v5_dlm_is_single_node()` answers "am I alone right now". Dozens of
# guards ask it when the question they need answered is whether anybody else
# can still hold — or have left behind — a view of the metadata in hand. Every
# guard of the first kind switches itself off at the instant a departed peer's
# residue is on the platter and nobody is left to publish or invalidate it.
#
# The class has been declared closed TWICE, each time by fixing one call site:
#
#   D-0904  a survivor's pending peer-invalidations dropped on a single-node
#           fast path. Fixed at one site, closed FIXED AND VERIFIED. The rest
#           were never swept.
#   D-0949  the guard that keeps a fully-free inode chunk instead of returning
#           its blocks to the AG free pool. Measured: 187 chunks deleted by a
#           sole survivor in ONE lap — and it had never printed a line in the
#           project's history, because its only probe sat inside a branch
#           requiring not-multi-node while itself requiring multi-node.
#
# Both closures were honest about the site they fixed and neither stopped the
# class regrowing, because nothing counted the others. This row counts them.
#
# WHAT PASSING MEANS, EXACTLY. Every guard in the tree appears in the reviewed
# inventory at tests/criteria/sole_survivor_sites.json. That is a much weaker
# claim than "every guard is safe" and must never be read as the stronger one:
# a guard in the inventory is not thereby correct, it is thereby KNOWN. What
# this row prevents is a NEW one appearing without anyone deciding whether the
# work it skips has consequences that outlive the membership change.
#
# WHAT FAILING MEANS. Someone added a single-node fast path, or an existing
# function grew one. Classify it — does the skipped work leave durable state, a
# cached obligation, or anything a future or rejoining peer can observe? — and
# only then re-run `tools/sole_survivor_audit.py --baseline`. Regenerating the
# baseline to clear the red is the same act as widening a timeout to make a
# test pass.
#
# The check FAILS CLOSED: a missing inventory, a missing tool or a missing
# python3 is a failure, not a pass. A gate that goes quiet when it cannot
# answer is the exact failure mode this whole defect class is made of.
#
# derived time budget: a static walk of ~465k lines of C.  The one-line matcher took under one
# second; the census that reads every form (conditions over several lines, negated guards, wrappers,
# cached locals; 2026-11-25) measured 3.3 s for this whole row on clyde, 6.6 s doubled. The manifest
# budget is 20 s; anything near that is a finding.
#
# WHAT A FAIL KEEPS.  The census names each unclassified guard as file::function
# on a NEW or GREW line.  Those names are the only thing a FAIL can be read from,
# and run.sh keeps none of a row's stdout, so a FAIL on the board once said only
# new=2 and the two guards had to be reconstructed from the archived module's
# call graph.  The row now keeps them twice: in the RESULT (measured carries
# new=N[file::fn,...] grown=N[file::fn,...], which the board records) and, whole,
# in $MXFS_GUARD_CENSUS_OUT (default /root/guard_census.txt on the node), which
# run.sh's artifact pull brings into the run's evidence directory.
#
# MXFS_GUARD_INVENTORY overrides the inventory path.  MXFS_GUARD_FORCE_DROP=
# <file::function> (TEST ONLY, never on a board run) censuses against a copy of
# the inventory without that entry: a forced FAIL that proves the names are kept
# through the row (pass it in MXFS_TEST_ENV, which run.sh records as the run's
# variant).  The RESULT says forced_drop= whenever it is set.
SUITE_TEST_NAME=guard_census
NODES="${MXFS_NODES:-1}"
REPO="${MXFS_REPO:-/src/mxfs}"
AUDIT="$REPO/tools/sole_survivor_audit.py"
INV="${MXFS_GUARD_INVENTORY:-$REPO/tests/criteria/sole_survivor_sites.json}"
KEEP="${MXFS_GUARD_CENSUS_OUT:-/root/guard_census.txt}"

emit(){ echo "RESULT: $1 | test=$SUITE_TEST_NAME | nodes=$NODES | measured=$2 | reason=${3:-}"; }

command -v python3 >/dev/null 2>&1 || {
    emit FAIL "python3=missing" "the census cannot run, so it refuses"; exit 1; }
[ -f "$AUDIT" ] || {
    emit FAIL "audit=missing" "no $AUDIT — the census cannot run, so it refuses"; exit 1; }
[ -f "$INV" ] || {
    emit FAIL "inventory=missing" "no $INV — an absent inventory is not an empty one"; exit 1; }

forced=""
if [ -n "${MXFS_GUARD_FORCE_DROP:-}" ]; then
    fdir=$(mktemp -d)
    python3 - "$INV" "$fdir/inventory.json" "$MXFS_GUARD_FORCE_DROP" <<'EOF' || {
import json, sys
d = json.load(open(sys.argv[1]))
if sys.argv[3] not in d.get('sites', {}):
    sys.exit('no inventory entry ' + sys.argv[3])
del d['sites'][sys.argv[3]]
json.dump(d, open(sys.argv[2], 'w'))
EOF
        emit FAIL "forced_drop=$MXFS_GUARD_FORCE_DROP" "the forced-drop copy could not be made"; exit 1; }
    INV="$fdir/inventory.json"
    forced=" forced_drop=$MXFS_GUARD_FORCE_DROP"
fi

out=$(python3 "$AUDIT" --root "$REPO" --check --inventory "$INV" 2>&1); rc=$?
total=$(printf '%s' "$out" | sed -n 's/^OK \([0-9]*\) guards.*/\1/p' | head -1)
newn=$(printf '%s\n' "$out" | grep -c '^NEW ')
grewn=$(printf '%s\n' "$out" | grep -c '^GREW ')
# names: the file::function token on each NEW/GREW line (the first token holding ::)
names(){ printf '%s\n' "$out" | grep -E "^$1 " | awk '{for(i=2;i<=NF;i++) if(index($i,"::")){print $i; break}}' | paste -sd, -; }
newl=$(names NEW); grewl=$(names GREW)

# the whole census output, kept for the run's evidence; a write that fails is
# said in the RESULT, never silently dropped
kept="kept=$KEEP"
{ echo "guard_census $(date -u +%Y-%m-%dT%H:%M:%SZ) rc=$rc inventory=$INV"; printf '%s\n' "$out"; } > "$KEEP" 2>/dev/null \
    || kept="kept=FAILED($KEEP)"

if [ "$rc" -eq 0 ]; then
    emit PASS "guards=${total:-?} new=0 grown=0 $kept$forced"
else
    printf '%s\n' "$out" | grep -E '^(NEW|GREW) '
    emit FAIL "new=$newn[$newl] grown=$grewn[$grewl] $kept$forced" "a single-node fast path was added without being classified; classify it, then re-baseline"
fi
exit 0
