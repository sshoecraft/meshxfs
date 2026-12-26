#!/bin/bash
# d_sole_survivor_iunl_lap.sh — D-SOLE-SURVIVOR-REAP-FOLLOWS-A-STALE-UNLINKED-
# POINTER-IFREE-EINVAL-SHUTS-DOWN: the sole survivor of a peer's death keeps
# recording the di_next_unlinked values it commits in the iunlink store
# (xfs_iunlink_update_dinode), but the buffer paths that put them back onto the
# cluster images they install or send (the cold fill, the coherent reread, the
# readahead's first verify, the outgoing write) skipped the overlay whenever the
# mount was single-node.  A cold fill installed the platter's older pointer, an
# iget took it into the in-core inode, the outgoing write destaged it
# (P-IUNLSTORE-FOSSILWR), every later graft was refused as live skew, and the
# reaper followed the pointer to a free inode: P-UNLREM-BACKREF, xfs_ifree -22,
# the node shut down (lap vmhfix1, 166 s after the peer's recovery).  The fix
# applies the store on a mount that has had a peer (mxfs_iunl_store_overlay_at,
# switch mxfs.iunl_overlay_sole, 0 = the old skip, counted).
#
# One lap = one tests/fenced_ledger_rig_lap.sh lap in the shape that showed it
# (INJECT=preempt GRADE=ledger OBS_S=700 FLEDGER_VMHOLD=1: P preempts V's key,
# V is fenced and shuts down, P runs its load alone for minutes), with
# IUNL_OVERLAY_SOLE written to every node before the injection, then the grade
# below from the survivor P's own followed kernel log, after its P-SOLE-SURVIVOR
# line (the survivor's single-node period).
#   ARM=ctl  iunl_overlay_sole=0.  EXPOSED: P-IUNLSTORE-SOLE-SKIP (a sole
#            survivor's image lacked values the store holds, overlay skipped).
#            REPRODUCED: exposed, and a fossil reached the platter
#            (P-IUNLSTORE-FOSSILWR after the sole line).  The shutdown
#            (P-UNLREM-BACKREF, xfs_ifree error) is printed, not required: it
#            needs the reaper to reach the fossil inside the window.
#   ARM=fix  iunl_overlay_sole=1.  EXPOSED: P-IUNLSTORE-SOLE-OVERLAY (the store
#            put a committed pointer back onto a sole survivor's image).  PASS:
#            exposed, no P-IUNLSTORE-SOLE-SKIP, no P-IUNLSTORE-FOSSILWR, no
#            P-UNLREM-BACKREF, no xfs_ifree error, no 'Shutting down
#            filesystem' and no BUG/Oops on P after the sole line, and the
#            fenced-ledger lap itself PASSED (rc 0) -- or it was VACUOUS on its
#            OWN question (stage=no-request / no-close: nothing reached V's
#            ledger after its authority closed, which is another defect's
#            exposure) and the survivor checks that lap skips when it exits
#            VACUOUS pass here instead, from its evidence: P's load reported
#            (a PATHLOAD line, double_grant=0), P's longest operation within
#            the 30 s stall limit (MAXOP_MS), and zero BUG/Oops in every
#            node's followed log.  Any other inner verdict fails the arm.
#
# REGRADE=<this lap's evidence dir> grades a finished lap again from what it
# kept (its harness.console, the fenced-ledger evidence it names, and the
# fenced-ledger verdict read back from that console as its rc: PASS 0, FAIL 1,
# ABORT 2, VACUOUS 3) without running anything on the rig.
#
# Env: ARM=ctl|fix (required)  MXFS_NODE_LIST=test31,test32  MXFS_GROUP=g2d
#      MXFS_CONFIG=2/net/mesh/mpath  OBS_S=700  MXFS_CONFIG_LOCK_WAIT_S (passed on)
# Usage: ARM=... tests/d_sole_survivor_iunl_lap.sh <label>
# Exit 0 = the arm's expectation met (ctl REPRODUCED, fix PASS), 1 = not met,
#      2 = ABORT (precondition), 3 = INCONCLUSIVE (not exposed).
#
# derived time budget: the fenced-ledger lap at OBS_S=700 on a pair, bound
# 1302 s (its OBS_S=40 lap's 642 s + 660 s of window; vmhfix1 took 988 s) + the
# grade's reads of the survivor's log, ~10 s => caller bound 1315 s.  A timeout
# IS a failure.
set -u
LABEL=${1:?label}
ARM=${ARM:-}
case "$ARM" in
    ctl) SOLE=0 ;;
    fix) SOLE=1 ;;
    *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;;
esac
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test31,test32}
export MXFS_GROUP=${MXFS_GROUP:-g2d}
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/mpath}
OBS_S=${OBS_S:-700}
P=${MXFS_NODE_LIST##*,}
REGRADE=${REGRADE:-}
if [ -n "$REGRADE" ]; then
    OUT=${REGRADE%/}
    [ -s "$OUT/harness.console" ] || { echo "ABORT: REGRADE=$OUT holds no harness.console"; exit 2; }
    echo "=== d_sole_survivor_iunl_lap REGRADE label=$LABEL arm=$ARM out=$OUT $(date -u +%FT%TZ) ==="
    case "$(grep -a '^RESULT:' "$OUT/harness.console" | tail -1 | awk '{print $2}')" in
        PASS) hrc=0 ;; FAIL) hrc=1 ;; ABORT) hrc=2 ;; VACUOUS) hrc=3 ;;
        *) echo "ABORT: no fenced-ledger RESULT line in $OUT/harness.console to read its rc from"; exit 2 ;;
    esac
    # the survivor the lap itself named, not this shell's node list
    P=$(sed -n 's/^STAGE keys V=[^ ]* key=[^ ]* P=\([^ ]*\) .*/\1/p' "$OUT/harness.console" | head -1)
    [ -n "$P" ] || { echo "ABORT: no 'STAGE keys' line in $OUT/harness.console names the survivor"; exit 2; }
else
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_soleiunl_$LABEL
mkdir -p "$OUT"
SV=$(modinfo mxfs.ko 2>/dev/null | sed -n 's/^srcversion: *//p')
echo "=== d_sole_survivor_iunl_lap label=$LABEL arm=$ARM iunl_overlay_sole=$SOLE nodes=$MXFS_NODE_LIST group=$MXFS_GROUP config=$MXFS_CONFIG obs_s=$OBS_S tree_sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
strings -a mxfs.ko | grep -q 'P-IUNLSTORE-SOLE-SKIP site=' || { echo "ABORT: the tree's mxfs.ko has no P-IUNLSTORE-SOLE-SKIP (a build without the fix)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=build evidence=$OUT"; exit 2; }

# ── 1. the fenced-ledger lap, the survivor's switch set before the injection ──
timeout -k 5 1302 env INJECT=preempt GRADE=ledger OBS_S="$OBS_S" FLEDGER_VMHOLD=1 IUNL_OVERLAY_SOLE="$SOLE" \
    tests/fenced_ledger_rig_lap.sh "${LABEL}f" > "$OUT/harness.console" 2>&1; hrc=$?
fi
HEV=$(grep -ao 'evidence=/mxfs/evidence/[^ ]*' "$OUT/harness.console" | tail -1 | cut -d= -f2)
echo "  MEASURED fenced-ledger lap: rc=$hrc evidence=${HEV:-none} ($(grep -a '^RESULT' "$OUT/harness.console" | tail -1 | cut -c1-200))"
grep -a "iunl_overlay_sole reads back" "$OUT/harness.console" | sed 's/^/  /' | head -4
[ -n "$HEV" ] && [ -d "$HEV" ] || { echo "ABORT: the fenced-ledger lap left no evidence directory"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=harness hrc=$hrc evidence=$OUT"; exit 2; }
grep -aq "${P}'s iunl_overlay_sole reads back" "$OUT/harness.console" || { echo "ABORT: the lap never set iunl_overlay_sole on $P"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob hrc=$hrc evidence=$OUT"; exit 2; }
grep -a "${P}'s iunl_overlay_sole reads back" "$OUT/harness.console" | grep -aq FAIL && { echo "ABORT: $P's iunl_overlay_sole did not read back $SOLE"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob hrc=$hrc evidence=$OUT"; exit 2; }
PLOG=$HEV/${P}_kmsg.txt
[ -s "$PLOG" ] || { echo "ABORT: no survivor kernel log $PLOG"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=plog hrc=$hrc evidence=$OUT"; exit 2; }

# ── 2. the grade, from the survivor's own lines after its sole-survivor line ──
# (a regrade keeps the first grade and writes its own beside it)
GRADE_FILE=$OUT/grade.txt; [ -n "$REGRADE" ] && GRADE_FILE=$OUT/regrade.txt
python3 - "$ARM" "$PLOG" "$hrc" "$LABEL" "$OUT" "$HEV" "$P" <<'EOF' | tee "$GRADE_FILE"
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
def count(tag):
    return sum(1 for l in after if tag in l)
skip = count('P-IUNLSTORE-SOLE-SKIP ')
over = count('P-IUNLSTORE-SOLE-OVERLAY ')
fossil = count('P-IUNLSTORE-FOSSILWR ')
liveskew = count('P-IUNLSTORE-LIVESKEW ')
backref = count('P-UNLREM-BACKREF ')
ifree = count('xfs_ifree returned error')
shut = count('Shutting down filesystem')
bug = sum(1 for l in after if re.search(r'\bBUG:|\bOops\b|general protection fault', l))
sites = {}
for l in after:
    if 'P-IUNLSTORE-SOLE-OVERLAY ' in l or 'P-IUNLSTORE-SOLE-SKIP ' in l:
        m = re.search(r'\bsite=(\S+)', l)
        if m:
            k = ('skip:' if 'SOLE-SKIP' in l else 'overlay:') + m.group(1)
            sites[k] = sites.get(k, 0) + 1
print('  MEASURED survivor after P-SOLE-SURVIVOR (line %d of %d): sole_skip=%d sole_overlay=%d %s fossil_writes=%d liveskew=%d backref=%d ifree_err=%d shutdown=%d bug=%d'
      % (sole + 1, len(lines), skip, over, sites, fossil, liveskew, backref, ifree, shut, bug))
for tag in ('P-IUNLSTORE-FOSSILWR ', 'P-UNLREM-BACKREF ', 'xfs_ifree returned error', 'Shutting down filesystem'):
    first = next((l for l in after if tag in l), None)
    if first:
        print('  INFO first %s: %s' % (tag.strip(), first[:220]))
if arm == 'ctl':
    if over:
        print('  FAIL the control logged P-IUNLSTORE-SOLE-OVERLAY: the switch did not take')
        print('RESULT: label=%s arm=ctl NOT-MET wrong-arm hrc=%d evidence=%s' % (label, hrc, out)); sys.exit(1)
    if not skip:
        print('RESULT: label=%s arm=ctl INCONCLUSIVE exposed=0 sole_skip=0 fossil_writes=%d hrc=%d evidence=%s' % (label, fossil, hrc, out)); sys.exit(3)
    if fossil:
        print('  PASS control reproduced: the sole survivor skipped %d overlay(s) and destaged %d fossil next pointer(s)%s'
              % (skip, fossil, ' and shut down' if (backref or ifree or shut) else ''))
        print('RESULT: label=%s arm=ctl REPRODUCED exposed=1 sole_skip=%d fossil_writes=%d backref=%d shutdown=%d hrc=%d evidence=%s'
              % (label, skip, fossil, backref, shut, hrc, out)); sys.exit(0)
    print('RESULT: label=%s arm=ctl NOT-REPRODUCED exposed=1 sole_skip=%d fossil_writes=0 backref=%d shutdown=%d hrc=%d evidence=%s'
          % (label, skip, backref, shut, hrc, out)); sys.exit(1)
fails = []
if skip:
    fails.append('P-IUNLSTORE-SOLE-SKIP=%d (the switch did not take)' % skip)
if fossil:
    fails.append('%d fossil write(s) after the sole line' % fossil)
if backref or ifree:
    fails.append('the reaper followed a bad pointer (backref=%d ifree_err=%d)' % (backref, ifree))
if shut:
    fails.append('the survivor shut its filesystem down (%d)' % shut)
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
        # the fenced-ledger lap's own question went unexposed and it exited before
        # its survivor checks: those checks, from its evidence
        lf = os.path.join(hev, '%s_load.txt' % pname)
        load = open(lf, 'r', errors='replace').read() if os.path.exists(lf) else ''
        pl = re.search(r'^PATHLOAD .*\bdouble_grant=(\d+)', load, re.M)
        mo = re.search(r'^MAXOP_MS=(\d+)$', load, re.M)
        kbug = {}
        for kf in sorted(glob.glob(os.path.join(hev, '*_kmsg.txt'))):
            with open(kf, 'r', errors='replace') as f:
                kbug[os.path.basename(kf)] = sum(1 for l in f if re.search(r'^BUG:|[^E]BUG:|kernel BUG at|Oops', l))
        print('  INFO the fenced-ledger lap was VACUOUS on its own question (stage=%s); its survivor checks, from %s: PATHLOAD=%s double_grant=%s MAXOP_MS=%s bug=%s'
              % (m.group(1), hev, 'yes' if pl else 'no', pl.group(1) if pl else '?', mo.group(1) if mo else '?', kbug))
        if not pl:
            fails.append("the survivor's load did not report (no PATHLOAD line in %s)" % lf)
        elif int(pl.group(1)) != 0:
            fails.append("the survivor's load saw double grants (%s)" % pl.group(1))
        if not mo or int(mo.group(1)) > 30000:
            fails.append("the survivor's longest operation %s ms is not within the 30 s stall limit" % (mo.group(1) if mo else '?'))
        if not kbug or any(kbug.values()):
            fails.append('BUG/Oops in the followed logs: %s' % (kbug or 'no kernel log kept'))
    else:
        fails.append('the fenced-ledger lap did not pass (rc=%d: %s)' % (hrc, inner[:120] or 'no RESULT line'))
if fails:
    for f in fails:
        print('  FAIL ' + f)
    print('RESULT: label=%s arm=fix FAIL exposed=%d sole_overlay=%d fossil_writes=%d backref=%d shutdown=%d hrc=%d evidence=%s'
          % (label, 1 if over else 0, over, fossil, backref, shut, hrc, out)); sys.exit(1)
if not over:
    print('RESULT: label=%s arm=fix INCONCLUSIVE exposed=0 sole_overlay=0 hrc=%d evidence=%s' % (label, hrc, out)); sys.exit(3)
print('  PASS the sole survivor put %d committed pointer image(s) back and destaged no fossil; no bad pointer followed, no shutdown' % over)
print('RESULT: label=%s arm=fix PASS exposed=1 sole_overlay=%d fossil_writes=0 backref=0 shutdown=0 hrc=%d evidence=%s'
      % (label, over, hrc, out)); sys.exit(0)
EOF
exit "${PIPESTATUS[0]}"
