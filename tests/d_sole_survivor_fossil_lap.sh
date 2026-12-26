#!/bin/bash
# d_sole_survivor_fossil_lap.sh — D-SOLE-SURVIVOR-REAP-FOLLOWS-A-STALE-UNLINKED-
# POINTER-IFREE-EINVAL-SHUTS-DOWN, its second path: do the unlinked-list insert's
# fossil defences hold on a peer's sole survivor?
#
# xfs_iunlink_insert_inode (xfs/libxfs/xfs_inode_util.c) defends against a prior
# life's di_next_unlinked: F1 resets one found in core at an insert, the reset at
# a non-empty head clears one equal to the head, and F2 logs an INSERT-mode item
# for an empty-bucket insert so the precommit overwrites a fossil left in the
# inode's own slot of its cluster buffer.  All three ran only while the mount had
# a peer.  A sole survivor keeps the platter and caches the cluster wrote, and
# without F2 an inode inserted into an empty bucket keeps its old pointer in its
# slot; the next reload of that unlinked member from the buffer takes the fossil
# into core as its next pointer.  sifix3's survivor showed what that looks like:
# bucket 1 was no longer a list (a cycle, a node with two predecessors) and the
# reaper's removal failed P-UNLREM-BACKREF, xfs_ifree -22, shutdown.  The change
# runs the defences on a mount that has had a peer (switch mxfs.iunl_fossil_sole,
# 1; 0 = only while a peer is a member, the control; iunl_fossil_sole_n /
# iunl_fossil_sole_skip_n count each defence taken / skipped on a sole survivor).
#
# THE EXPOSURE is the module's own fossil injector (iunl_fossil_inject=N, TEST
# ONLY): at each of the next N unlinked-list inserts it plants a prior-life-style
# fossil, walking the five core/buffer combinations of the F1-F4 ruling
# (mode = N % 5).  Written on the survivor P only once its log names it the sole
# survivor (fenced_ledger_rig_lap.sh FLEDGER_SOLE_KNOBS), so every plant lands in
# the single-node period, the same in both arms.  The overlay fix of the first
# path (iunl_overlay_sole=1) is held on in both arms.
#
# One lap = one tests/fenced_ledger_rig_lap.sh lap (INJECT=preempt GRADE=ledger
# FLEDGER_VMHOLD=1 OBS_S, P preempts V's key, V is fenced, P runs its load alone)
# with IUNL_FOSSIL_SOLE set on every node before the injection, then the grade
# from P's followed kernel log after its P-SOLE-SURVIVOR line:
#   EXPOSED   P-IUNL-FOSSIL-INJECT on P after the sole line (fossils planted)
#   ARM=ctl   iunl_fossil_sole=0.  REPRODUCED: exposed, P-IUNL-FOSSIL-SOLE-SKIP
#             (a defence skipped) and the list damaged: P-UNLREM-BACKREF, an
#             xfs_ifree error, P-IUNL-LOGSAME, P-INS-STALE, P84-UNL-RELOAD-LIVE,
#             P-IUNLINK-BUCKETSAME or a shutdown.  Exposed with none of the damage
#             is NOT-REPRODUCED (the planted fossils were never followed).
#   ARM=fix   iunl_fossil_sole=1.  PASS: exposed, the defences took the planted
#             fossils on P (P-IUNL-FOSSIL-ENTRY sole=1, P-IUNL-FOSSIL-RESET sole=1
#             or P-IUNL-PRECOMMIT-INSERT-FOSSIL after the sole line), no
#             P-IUNL-FOSSIL-SOLE-SKIP, none of the damage above, no BUG/Oops, and
#             the fenced-ledger lap passed (or was VACUOUS on its own question, as
#             tests/d_sole_survivor_iunl_lap.sh allows, with P's load reported,
#             double_grant=0 and its longest operation within 30 s).
#
# Env: ARM=ctl|fix (required)  MXFS_NODE_LIST=test31,test32  MXFS_GROUP=g2d
#      MXFS_CONFIG=2/net/mesh/mpath  OBS_S=300  INJECT_N=40
# Usage: ARM=... tests/d_sole_survivor_fossil_lap.sh <label>
# Exit 0 = the arm's expectation met (ctl REPRODUCED, fix PASS), 1 = not met,
#      2 = ABORT, 3 = INCONCLUSIVE (not exposed).
#
# derived time budget: the fenced-ledger lap at OBS_S=40 measured 642 s on a
# pair (tests/d_sole_survivor_iunl_lap.sh); OBS_S=300 adds 260 s of window, the
# sole-survivor wait comes out of it; + the grade's reads ~10 s => the inner lap
# bounded at 902 s, the caller at 915 s.  A timeout IS a failure.
set -u
LABEL=${1:?label}
ARM=${ARM:-}
case "$ARM" in
    ctl) FS=0 ;;
    fix) FS=1 ;;
    *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;;
esac
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test31,test32}
export MXFS_GROUP=${MXFS_GROUP:-g2d}
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/mpath}
OBS_S=${OBS_S:-300}
INJECT_N=${INJECT_N:-40}
P=${MXFS_NODE_LIST##*,}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_solefossil_$LABEL
mkdir -p "$OUT"
SV=$(modinfo mxfs.ko 2>/dev/null | sed -n 's/^srcversion: *//p')
echo "=== d_sole_survivor_fossil_lap label=$LABEL arm=$ARM iunl_fossil_sole=$FS inject=$INJECT_N nodes=$MXFS_NODE_LIST group=$MXFS_GROUP config=$MXFS_CONFIG obs_s=$OBS_S tree_sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
strings -a mxfs.ko | grep -q 'P-IUNL-FOSSIL-SOLE-SKIP ' || { echo "ABORT: the tree's mxfs.ko has no P-IUNL-FOSSIL-SOLE-SKIP (a build without the switch)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=build evidence=$OUT"; exit 2; }

# ── 1. the fenced-ledger lap: the switch on every node before the injection, the
#       injector on P once it is the sole survivor ──
timeout -k 5 902 env INJECT=preempt GRADE=ledger OBS_S="$OBS_S" FLEDGER_VMHOLD=1 \
    IUNL_OVERLAY_SOLE=1 IUNL_FOSSIL_SOLE="$FS" FLEDGER_SOLE_KNOBS="iunl_fossil_inject=$INJECT_N" \
    tests/fenced_ledger_rig_lap.sh "${LABEL}f" > "$OUT/harness.console" 2>&1; hrc=$?
HEV=$(grep -ao 'evidence=/mxfs/evidence/[^ ]*' "$OUT/harness.console" | tail -1 | cut -d= -f2)
echo "  MEASURED fenced-ledger lap: rc=$hrc evidence=${HEV:-none} ($(grep -a '^RESULT' "$OUT/harness.console" | tail -1 | cut -c1-200))"
grep -a "iunl_fossil_sole reads back\|STAGE sole-survivor knobs\|sole-survivor knob" "$OUT/harness.console" | sed 's/^/  /' | head -6
[ -n "$HEV" ] && [ -d "$HEV" ] || { echo "ABORT: the fenced-ledger lap left no evidence directory"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=harness hrc=$hrc evidence=$OUT"; exit 2; }
grep -aq "${P}'s iunl_fossil_sole reads back" "$OUT/harness.console" || { echo "ABORT: the lap never set iunl_fossil_sole on $P"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob hrc=$hrc evidence=$OUT"; exit 2; }
grep -a "${P}'s iunl_fossil_sole reads back" "$OUT/harness.console" | grep -aq FAIL && { echo "ABORT: $P's iunl_fossil_sole did not read back $FS"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob hrc=$hrc evidence=$OUT"; exit 2; }
PLOG=$HEV/${P}_kmsg.txt
[ -s "$PLOG" ] || { echo "ABORT: no survivor kernel log $PLOG"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=plog hrc=$hrc evidence=$OUT"; exit 2; }

# ── 2. the grade, from the survivor's own lines after its sole-survivor line ──
python3 - "$ARM" "$PLOG" "$hrc" "$LABEL" "$OUT" "$HEV" "$P" <<'EOF' | tee "$OUT/grade.txt"
import glob, os, re, sys
arm, plog, hrc, label, out = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
hev, pname = sys.argv[6], sys.argv[7]
with open(plog, 'r', errors='replace') as f:
    lines = f.read().splitlines()
sole = next((i for i, l in enumerate(lines) if 'P-SOLE-SURVIVOR' in l), None)
if sole is None:
    print('  MEASURED survivor: no P-SOLE-SURVIVOR line in %d lines' % len(lines))
    print('RESULT: label=%s arm=%s INCONCLUSIVE stage=never-sole hrc=%d evidence=%s' % (label, arm, hrc, out)); sys.exit(3)
after = lines[sole:]
def count(pat):
    r = re.compile(pat)
    return sum(1 for l in after if r.search(l))
inj = count(r'P-IUNL-FOSSIL-INJECT ')
skip = count(r'P-IUNL-FOSSIL-SOLE-SKIP ')
took = count(r'P-IUNL-FOSSIL-ENTRY .* sole=1 ') + count(r'P-IUNL-FOSSIL-RESET .* sole=1 ') + count(r'P-IUNL-PRECOMMIT-INSERT-FOSSIL ')
damage = {
    'backref': count(r'P-UNLREM-BACKREF '),
    'ifree_err': count(r'xfs_ifree returned error'),
    'logsame': count(r'P-IUNL-LOGSAME '),
    'ins_stale': count(r'P-INS-STALE '),
    'reload_live': count(r'P84-UNL-RELOAD-LIVE '),
    'bucketsame': count(r'P-IUNL-BUCKETSAME '),
    'shutdown': count(r'Shutting down filesystem'),
}
bug = count(r'\bBUG:|\bOops\b|general protection fault')
dmg = sum(damage.values())
print('  MEASURED survivor after P-SOLE-SURVIVOR (line %d of %d): injected=%d defences_skipped=%d fossils_taken=%d damage=%s bug=%d'
      % (sole + 1, len(lines), inj, skip, took, damage, bug))
for tag in ('P-IUNL-FOSSIL-INJECT ', 'P-IUNL-FOSSIL-SOLE-SKIP ', 'P-UNLREM-BACKREF ', 'P-IUNL-LOGSAME ', 'P-INS-STALE ', 'P84-UNL-RELOAD-LIVE ', 'Shutting down filesystem'):
    first = next((l for l in after if tag in l), None)
    if first:
        print('  INFO first %s: %s' % (tag.strip(), first[:230]))
if not inj:
    print('RESULT: label=%s arm=%s INCONCLUSIVE exposed=0 injected=0 hrc=%d evidence=%s' % (label, arm, hrc, out)); sys.exit(3)
if arm == 'ctl':
    if took and not skip:
        print('  FAIL the control took the fossils on the sole survivor: the switch did not take')
        print('RESULT: label=%s arm=ctl NOT-MET wrong-arm injected=%d hrc=%d evidence=%s' % (label, inj, hrc, out)); sys.exit(1)
    if skip and dmg:
        print('  PASS control reproduced: %d defence(s) skipped on the sole survivor and the list damaged %s' % (skip, damage))
        print('RESULT: label=%s arm=ctl REPRODUCED exposed=1 injected=%d skipped=%d damage=%d shutdown=%d hrc=%d evidence=%s'
              % (label, inj, skip, dmg, damage['shutdown'], hrc, out)); sys.exit(0)
    print('RESULT: label=%s arm=ctl NOT-REPRODUCED exposed=1 injected=%d skipped=%d damage=0 hrc=%d evidence=%s'
          % (label, inj, skip, hrc, out)); sys.exit(1)
fails = []
if skip:
    fails.append('P-IUNL-FOSSIL-SOLE-SKIP=%d (the switch did not take)' % skip)
if not took:
    fails.append('no defence took a planted fossil on the sole survivor (P-IUNL-FOSSIL-ENTRY/RESET sole=1 or P-IUNL-PRECOMMIT-INSERT-FOSSIL)')
if dmg:
    fails.append('the list was damaged %s' % damage)
if bug:
    fails.append('BUG/Oops lines: %d' % bug)
if hrc != 0:
    inner = ''
    with open(os.path.join(out, 'harness.console'), 'r', errors='replace') as f:
        for l in f:
            if l.startswith('RESULT:'):
                inner = l.strip()
    m = re.search(r'\bVACUOUS\b.*\bstage=(no-request|no-close)\b', inner)
    if hrc == 3 and m:
        lf = os.path.join(hev, '%s_load.txt' % pname)
        load = open(lf, 'r', errors='replace').read() if os.path.exists(lf) else ''
        pl = re.search(r'^PATHLOAD .*\bdouble_grant=(\d+)', load, re.M)
        mo = re.search(r'^MAXOP_MS=(\d+)$', load, re.M)
        print('  INFO the fenced-ledger lap was VACUOUS on its own question (stage=%s); its survivor checks from %s: PATHLOAD=%s double_grant=%s MAXOP_MS=%s'
              % (m.group(1), hev, 'yes' if pl else 'no', pl.group(1) if pl else '?', mo.group(1) if mo else '?'))
        if not pl:
            fails.append("the survivor's load did not report (no PATHLOAD line in %s)" % lf)
        elif int(pl.group(1)) != 0:
            fails.append("the survivor's load saw double grants (%s)" % pl.group(1))
        if not mo or int(mo.group(1)) > 30000:
            fails.append("the survivor's longest operation %s ms is not within the 30 s stall limit" % (mo.group(1) if mo else '?'))
    else:
        fails.append('the fenced-ledger lap did not pass (rc=%d: %s)' % (hrc, inner[:120] or 'no RESULT line'))
if fails:
    for f in fails:
        print('  FAIL ' + f)
    print('RESULT: label=%s arm=fix FAIL exposed=1 injected=%d taken=%d damage=%d hrc=%d evidence=%s' % (label, inj, took, dmg, hrc, out)); sys.exit(1)
print('  PASS the sole survivor took %d planted fossil(s) at insert; nothing damaged the list, no shutdown' % took)
print('RESULT: label=%s arm=fix PASS exposed=1 injected=%d taken=%d damage=0 hrc=%d evidence=%s' % (label, inj, took, hrc, out)); sys.exit(0)
EOF
exit "${PIPESTATUS[0]}"
