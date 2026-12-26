#!/bin/bash
# d_getbuf_binval_lap.sh — D-GETBUF-BINVAL-SITES-CAPTURE-AN-UNREAD-UNTYPED-
# CANCEL-SURVIVOR-REFUSES-SLICE on the 2-node TCP rig: a block a freeing path
# takes with xfs_trans_get_buf (a remote symlink's block at its inactivation, an
# attribute fork's leaf and node blocks at theirs) has a fresh, untyped log item
# whenever its previous item was retired by writeback, so its CANCEL's authority
# proof is captured INCOMPLETE (class NONE), and a survivor's foreign replay
# refuses the transaction and then the whole slice.  The fix binds the freeing
# operation to the invalidation and re-checks it there
# (docs/rulings/getbuf-binval-operation-bound-cancel-authority.md).
#
# One lap = a fresh prep, the victim's switches set, then one
# tests/d_intents_2tcp_open_efi.sh lap with MODE=complete VGETBUF=1 (V builds
# remote symlinks and leaf- and node-format attribute files, W reads them, V
# removes them inside its EFD hold and is destroyed, W replays V's slice:
# tests/lib/node_getbuf_reach.sh), then the grade below.
#   ARM=ctl    mxfs.binval_bind=0 on V: every site logs P-BINVAL-UNBOUND-CTL.
#              REPRODUCED when W refuses a CANCEL image classless
#              (P227-FR-REFUSED-IMAGE, flags bit 0x2, why=classless) whose blkno
#              V named in a P-BINVAL-UNBOUND-CTL line after its hold.
#   ARM=fix    mxfs.binval_bind=1 (the default): every site logs P-BINVAL-BOUND.
#              PASS when the open-EFI lap passes (rc 0), W refuses no CANCEL
#              image classless, and W admitted (P-FR-CANCEL-ADMITTED) at least one
#              CANCEL whose blkno V named in a P-BINVAL-BOUND line after its hold.
#   ARM=forge  binval_bind=1 and the TEST ONLY mxfs.dbg_binval_bind_forge=1 on V:
#              every inode-fork binding names the next file offset, so the
#              invalidation must refuse it (P-BINVAL-BIND-REFUSED) and the CANCEL
#              stays non-proving.  PASS when V logged a refusal after its hold, W
#              refused at least one of those blocks' CANCELs classless and
#              admitted none of them: a wrong binding proves nothing.
# EXPOSED needs at least one such V line after V's 'P-EFD-HOLD start': the held
# EFI pins V's log tail, so a site call after it is inside the slice W replays.
#
# SITE=dirshard (D-AGFL-POP-AND-DIRSHARD-HOLDER-GETBUF-FREES-CAPTURE-AN-UNTYPED-
# CANCEL, the dirshard holder site; default SITE=inact, the three inactivation
# sites only): the prep formats with -D (the sharding gates), V gets
# mxfs.dirshard_mkdir_enable=1, and V's build adds two sharded directories of 16
# containers (VGETBUF_SHARD=2) that W lists and reads the INFO of and V rmdirs
# inside its hold; each rmdir frees its locator holder's manifest block through
# get_buf (site=dirshard-holder).  Every arm's verdict must then hold for a
# block of that site: the control's matched refusal, the fix's matched
# admission, the forge's matched refusal.  Each container free logs the
# manifest block, so the holder free that follows meets a typed item and its
# CANCEL proves from the type in BOTH arms (dsctl1-3 on 18A7ADCA: the holder
# CANCELs were admitted unbound); the site's untyped case needs that item
# retired first, so SITE=dirshard also runs V's removal with
# VGETBUF_RETIRE=1 (TEST ONLY mxfs.dbg_dirshard_holder_hold_ms, a log force
# and two AIL pushes between the containers' frees and the holder's).
#
# SITE=agfl (the same record's AGFL-pop site): V's build adds a sparse file W
# reads, and inside its hold V writes one O_DIRECT block into the file's hole
# with the TEST ONLY mxfs.dbg_agfl_pop_userdata=1, which sends that one-block
# user-data allocation down xfs_alloc_ag_vextent_small's freelist branch: the
# popped AGFL block is taken with get_buf and invalidated (site=agfl-userdata).
# The forge arm uses dbg_binval_bind_forge=2 (the AGFL-pop binding names the
# next agbno), which the invalidation must refuse.
#
# The open-EFI lap runs with PREP_GROUP cleared: one that preps again reloads
# the module and resets the switches set here.
#
# Env: ARM=ctl|fix|forge (required)  PREP_GROUP=g2  CONFIG=2/net/mesh/direct
#      MXFS_CONFIG_LOCK_WAIT_S (passed to run.sh's prep)
# Usage: ARM=... tests/d_getbuf_binval_lap.sh <label> [W=test1] [V=test2]
# Exit 0 = the arm's expectation met (ctl REPRODUCED, fix PASS, forge PASS),
#      1 = not met, 2 = ABORT (precondition), 3 = INCONCLUSIVE (not exposed).
#
# derived time budget: prep, graded by run.sh against its own 300 s budget
# (31 s measured on g2, plus whatever host power-up and pool-lock waits other
# lanes cause) + switches ~5 s + the open-EFI lap's own caller bound 420 s
# (MODE=complete, its header; VGETBUF adds the reach files' build, retirement
# and read, ~6 s, and the removals, at most 60 s bounded) + grade ~5 s =>
# caller bound 735 s; queue bound 1035 s as for the btree lap, which has the
# same shape.  A timeout IS a failure.
set -u
LABEL=${1:?label}; W=${2:-test1}; V=${3:-test2}
ARM=${ARM:-}; PREP_GROUP=${PREP_GROUP:-g2}
CONFIG=${CONFIG:-2/net/mesh/direct}
case "$ARM" in
    ctl) BIND=0; FORGE=0 ;;
    fix) BIND=1; FORGE=0 ;;
    forge) BIND=1; FORGE=1 ;;
    *) echo "ABORT: ARM must be ctl, fix or forge (got '$ARM')"; exit 2 ;;
esac
SITE=${SITE:-inact}
NAGFL=0; RETIRE=0; SITE_KNOB=""
case "$SITE" in
    inact) NSHARD=0; REQ_SITE=""; MKFS_OPTS=${MXFS_MKFS_OPTS:-} ;;
    dirshard) NSHARD=2; RETIRE=1; REQ_SITE=dirshard-holder; MKFS_OPTS=-D; SITE_KNOB=dbg_dirshard_holder_hold_ms ;;
    agfl) NSHARD=0; NAGFL=1; REQ_SITE=agfl-userdata; MKFS_OPTS=${MXFS_MKFS_OPTS:-}; SITE_KNOB=dbg_agfl_pop_userdata
          [ "$ARM" = forge ] && FORGE=2 ;;
    *) echo "ABORT: SITE must be inact, dirshard or agfl (got '$SITE')"; exit 2 ;;
esac
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
. "$(dirname "$0")/lib/rig.sh"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_getbuf_binval_$LABEL
mkdir -p "$OUT"
echo "=== d_getbuf_binval_lap label=$LABEL arm=$ARM site=$SITE W=$W V=$V group=$PREP_GROUP config=$CONFIG mkfs_opts='$MKFS_OPTS' out=$OUT $(date -u +%FT%TZ) ==="
restore() { rs 10 "$V" "test -w $P/dbg_binval_bind_forge && echo 0 > $P/dbg_binval_bind_forge; for k in dbg_agfl_pop_userdata dbg_dirshard_holder_hold_ms; do test -w $P/\$k && echo 0 > $P/\$k; done" >/dev/null 2>&1; }
trap restore EXIT

# ── 1. a fresh filesystem on both nodes ──
# No outer timeout: run.sh enforces prep_cluster's own budget (tests/suite/
# manifest, 300 s) and grades an overrun itself.
MXFS_MKFS_OPTS="$MKFS_OPTS" MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$PREP_GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
[ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "ABORT: prep_cluster did not report OK (rc=$prc, $OUT/prep.log)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=prep evidence=$OUT"; exit 2; }

# ── 2. the victim's switches ──
SV=$(modinfo mxfs.ko 2>/dev/null | sed -n 's/^srcversion: *//p')
for n in $W $V; do
    info=$(rs 20 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion) bind=\$(test -w $P/binval_bind && echo 1 || echo 0) forge=\$(test -w $P/dbg_binval_bind_forge && echo 1 || echo 0)" | tr -d '\n')
    echo "  INFO $n $info"
    [[ "$info" == *"sv=$SV"* ]] || { echo "ABORT: $n srcversion != tree $SV"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=build evidence=$OUT"; exit 2; }
    [[ "$info" == *"bind=1"* && "$info" == *"forge=1"* ]] || { echo "ABORT: $n has no writable binval_bind / dbg_binval_bind_forge (a build without the fix)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob evidence=$OUT"; exit 2; }
done
got=$(rs 15 "$V" "echo $BIND > $P/binval_bind && echo $FORGE > $P/dbg_binval_bind_forge && echo \$(cat $P/binval_bind)\$(cat $P/dbg_binval_bind_forge)" | tr -dc '0-9')
[ "$got" = "$BIND$FORGE" ] || { echo "ABORT: could not set binval_bind=$BIND dbg_binval_bind_forge=$FORGE on $V (read '$got')"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob evidence=$OUT"; exit 2; }
echo "  INFO $V binval_bind=$BIND dbg_binval_bind_forge=$FORGE ($(case $ARM in ctl) echo 'CONTROL: get_buf frees keep no binding' ;; fix) echo 'FIX: get_buf frees carry their binding' ;; forge) [ "$FORGE" = 2 ] && echo 'FORGE: the AGFL-pop binding names the next agbno and must be refused' || echo 'FORGE: every inode-fork binding names the next file offset and must be refused' ;; esac))"
if [ -n "$SITE_KNOB" ]; then
    rs 15 "$V" "test -w $P/$SITE_KNOB && echo present" | grep -q present || { echo "ABORT: $V has no writable $SITE_KNOB (a build without the SITE=$SITE reach switch)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob evidence=$OUT"; exit 2; }
fi
if [ "$NSHARD" -gt 0 ]; then
    got=$(rs 15 "$V" "test -w $P/dirshard_mkdir_enable && echo 1 > $P/dirshard_mkdir_enable && cat $P/dirshard_mkdir_enable" | tr -dc 'YN01')
    case "$got" in 1|Y) ;; *) echo "ABORT: could not set dirshard_mkdir_enable=1 on $V (read '$got')"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob evidence=$OUT"; exit 2 ;; esac
    feat=$(grep -ac 'mkfs_mxfs.*-D\|dirshard' "$OUT/prep.log")
    echo "  INFO $V dirshard_mkdir_enable=$got (SITE=dirshard: $NSHARD sharded directories of 16 containers; prep lines naming -D/dirshard: $feat)"
fi

# ── 3. the open-EFI lap with the reach files ──
timeout -k 5 420 env PREP_GROUP= MODE=complete TRANSPORT=tcp VGETBUF=1 VGETBUF_SHARD=$NSHARD VGETBUF_AGFL=$NAGFL VGETBUF_RETIRE=$RETIRE tests/d_intents_2tcp_open_efi.sh "${LABEL}i" "$W" "$V" > "$OUT/harness.console" 2>&1; hrc=$?
HEV=$(grep -ao ' out=[^ ]*' "$OUT/harness.console" | head -1 | cut -d= -f2)
echo "  MEASURED open-EFI lap: rc=$hrc evidence=${HEV:-none} ($(grep -a '^RESULT' "$OUT/harness.console" | tail -1 | cut -c1-200))"
grep -aq 'MEASURED prep (group' "$OUT/harness.console" && { echo "ABORT: the open-EFI lap prepped again after the victim's switches were set"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=reprep hrc=$hrc evidence=$OUT"; exit 2; }
echo "  MEASURED reach on $V: $(grep -a 'INFO VGETBUF: \|MEASURED VGETBUF GBR-RESULT' "$OUT/harness.console" | sed 's/^  //' | cut -c1-220 | tr '\n' ' ')"
[ -n "$HEV" ] && [ -d "$HEV" ] || { echo "ABORT: the open-EFI lap left no evidence directory"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=harness hrc=$hrc evidence=$OUT"; exit 2; }
VLOG=$HEV/dmesg_${V}_prekill.txt; WLOG=$HEV/dmesg_${W}.txt
[ -s "$VLOG" ] || { echo "ABORT: no victim pre-kill log $VLOG (the lap ended before the kill)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=vlog hrc=$hrc evidence=$OUT"; exit 2; }
[ -s "$WLOG" ] || { echo "ABORT: no survivor log $WLOG"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=wlog hrc=$hrc evidence=$OUT"; exit 2; }

# ── 4. the grade, from the two nodes' own lines ──
python3 - "$ARM" "$VLOG" "$WLOG" "$hrc" "$LABEL" "$OUT" "$REQ_SITE" <<'EOF' | tee "$OUT/grade.txt"
import re, sys
arm, vlog, wlog, hrc, label, out = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5], sys.argv[6]
req_site = sys.argv[7]
site_of = {}
ts_re = re.compile(r'^\[\s*(\d+\.\d+)\]')
def lines(path):
    with open(path, 'r', errors='replace') as f:
        return f.read().splitlines()
vl, wl = lines(vlog), lines(wlog)
hold_ts = None
for l in vl:
    if 'P-EFD-HOLD start' in l:
        m = ts_re.match(l)
        if m:
            hold_ts = float(m.group(1))
        break
def v_after(tag):
    after, sites = set(), {}
    for l in vl:
        if tag + ' ' not in l:
            continue
        m = re.search(r'\bblkno=(\d+)', l); t = ts_re.match(l); s = re.search(r'\bsite=(\S+)', l)
        if not m or hold_ts is None or not t or float(t.group(1)) < hold_ts:
            continue
        b = int(m.group(1)); after.add(b)
        if s:
            sites[s.group(1)] = sites.get(s.group(1), 0) + 1
            site_of[b] = s.group(1)
    return after, sites
def site_gap(blocks):
    # the required site among a verdict's matched blocks ('' when none is required)
    if not req_site:
        return ''
    got = sorted(b for b in blocks if site_of.get(b) == req_site)
    print('  MEASURED required site %s among the matched blocks: %d %s' % (req_site, len(got), got[:8]))
    return '' if got else 'no matched block of site=%s' % req_site
def reached(blocks):
    # V logged the required site after its hold (always true when none is required)
    return not req_site or any(site_of.get(b) == req_site for b in blocks)
bound, bound_sites = v_after('P-BINVAL-BOUND')
ctl, ctl_sites = v_after('P-BINVAL-UNBOUND-CTL')
refused_v, ref_sites = v_after('P-BINVAL-BIND-REFUSED')
unused, _ = v_after('P-BINVAL-BIND-UNUSED')
refused_cancel, refused_other = {}, 0
# every CANCEL record W judged, by block: (lsn, 'refused'|'admitted').  A block number can be freed
# more than once in one slice (a btree block freed, later put on the AGFL and popped again), and
# only the last free is the one V's hold made: agforge1 graded FAIL on an earlier, legitimately
# admitted CANCEL of the same block whose forged one W had refused.
cancels = {}
def lsn_of(l):
    m = re.search(r'lsn=0x([0-9a-f]+)', l)
    return int(m.group(1), 16) if m else -1
for l in wl:
    if 'P227-FR-REFUSED-IMAGE' not in l or 'blkno=' not in l:
        continue
    fl = re.search(r'flags=0x([0-9a-f]+)', l); bk = re.search(r'blkno=(\d+)', l)
    if fl and bk and (int(fl.group(1), 16) & 0x2) and 'why=classless' in l:
        refused_cancel[int(bk.group(1))] = l.split('P227-FR-REFUSED-IMAGE', 1)[1].strip()[:200]
        cancels.setdefault(int(bk.group(1)), []).append((lsn_of(l), 'refused'))
    else:
        refused_other += 1
admitted = set()
for l in wl:
    m = re.search(r'P-FR-CANCEL-ADMITTED blkno=(\d+)', l)
    if m:
        admitted.add(int(m.group(1)))
        cancels.setdefault(int(m.group(1)), []).append((lsn_of(l), 'admitted'))
def last_cancel(b):
    # W's verdict on the latest CANCEL record of block b in the slice ('' when it judged none)
    return max(cancels[b])[1] if cancels.get(b) else ''
terminal = sum(1 for l in wl if 'P241-RECOV-TERMINAL ' in l)
complete = sum(1 for l in wl if 'P163-RECOVERY-COMPLETE' in l)
print('  MEASURED victim after its hold (hold_ts=%s): bound=%d %s unbound_ctl=%d %s bind_refused=%d %s bind_unused=%d'
      % (hold_ts, len(bound), bound_sites, len(ctl), ctl_sites, len(refused_v), ref_sites, len(unused)))
print('  MEASURED survivor: refused classless CANCEL images=%d other refused images=%d admitted CANCELs=%d P241-RECOV-TERMINAL=%d P163-RECOVERY-COMPLETE=%d'
      % (len(refused_cancel), refused_other, len(admitted), terminal, complete))
for b, txt in sorted(refused_cancel.items())[:8]:
    who = 'bound' if b in bound else 'unbound_ctl' if b in ctl else 'bind_refused' if b in refused_v else 'none'
    print('  INFO refused CANCEL blkno=%d victim_line=%s :: %s' % (b, who, txt))
if hold_ts is None:
    print('RESULT: label=%s arm=%s ABORT stage=no-hold-line hrc=%d evidence=%s' % (label, arm, hrc, out)); sys.exit(2)
if arm == 'ctl':
    if bound or refused_v:
        print('  FAIL the control arm logged P-BINVAL-BOUND or -BIND-REFUSED: the switch did not take')
        print('RESULT: label=%s arm=ctl NOT-MET wrong-arm hrc=%d evidence=%s' % (label, hrc, out)); sys.exit(1)
    if not ctl:
        print('RESULT: label=%s arm=ctl INCONCLUSIVE exposed=0 unbound_after_hold=0 hrc=%d evidence=%s' % (label, hrc, out)); sys.exit(3)
    if not reached(ctl):
        print('RESULT: label=%s arm=ctl INCONCLUSIVE exposed=0 site=%s not reached after the hold (unbound_after_hold=%d %s) hrc=%d evidence=%s' % (label, req_site, len(ctl), ctl_sites, hrc, out)); sys.exit(3)
    matched = sorted(set(refused_cancel) & ctl)
    gap = site_gap(matched) if matched else ''
    if gap:
        print('  FAIL control reproduced on other sites only: %s' % gap)
        print('RESULT: label=%s arm=ctl NOT-REPRODUCED exposed=1 site=%s matched=%d unbound_after_hold=%d refused_cancel=%d terminal=%d hrc=%d evidence=%s'
              % (label, req_site, len(matched), len(ctl), len(refused_cancel), terminal, hrc, out)); sys.exit(1)
    if matched:
        print('  PASS control reproduced: W refused classless CANCEL image(s) of blocks V freed through get_buf unbound: %s' % matched[:8])
        print('RESULT: label=%s arm=ctl REPRODUCED exposed=1 matched=%d unbound_after_hold=%d refused_cancel=%d terminal=%d hrc=%d evidence=%s'
              % (label, len(matched), len(ctl), len(refused_cancel), terminal, hrc, out)); sys.exit(0)
    print('  FAIL control exposed (%d unbound get_buf frees after the hold) but no refused CANCEL matches them; admitted among them: %s'
          % (len(ctl), sorted(admitted & ctl)[:8]))
    print('RESULT: label=%s arm=ctl NOT-REPRODUCED exposed=1 unbound_after_hold=%d refused_cancel=%d admitted_unbound=%d terminal=%d hrc=%d evidence=%s'
          % (label, len(ctl), len(refused_cancel), len(admitted & ctl), terminal, hrc, out)); sys.exit(1)
if arm == 'forge':
    if ctl:
        print('  FAIL the forge arm logged P-BINVAL-UNBOUND-CTL: binval_bind did not take')
        print('RESULT: label=%s arm=forge NOT-MET wrong-arm hrc=%d evidence=%s' % (label, hrc, out)); sys.exit(1)
    if not refused_v:
        print('RESULT: label=%s arm=forge INCONCLUSIVE exposed=0 bind_refused_after_hold=0 bound=%d hrc=%d evidence=%s' % (label, len(bound), hrc, out)); sys.exit(3)
    if not reached(refused_v):
        print('RESULT: label=%s arm=forge INCONCLUSIVE exposed=0 site=%s not reached after the hold (bind_refused=%d %s) hrc=%d evidence=%s' % (label, req_site, len(refused_v), ref_sites, hrc, out)); sys.exit(3)
    # judged on the latest CANCEL of each block whose binding V refused (V's forged free is its
    # last free of that block: V is destroyed inside the hold)
    for b in sorted(refused_v):
        if len(cancels.get(b, [])) > 1:
            print('  INFO block %d has %d CANCEL records in the slice: %s'
                  % (b, len(cancels[b]), ', '.join('lsn=0x%x %s' % x for x in sorted(cancels[b]))))
    wrong_admit = sorted(b for b in refused_v if last_cancel(b) == 'admitted')
    refused_match = sorted(b for b in refused_v if last_cancel(b) == 'refused')
    if wrong_admit:
        print('  FAIL W admitted CANCEL(s) whose forged binding V refused: %s' % wrong_admit[:8])
    if not refused_match:
        print('  FAIL W refused none of the forged blocks\' CANCELs classless')
    gap = site_gap(refused_match) if refused_match else ''
    if gap:
        print('  FAIL ' + gap)
    if wrong_admit or not refused_match or gap:
        print('RESULT: label=%s arm=forge FAIL exposed=1 bind_refused=%d refused_match=%d wrong_admit=%d terminal=%d hrc=%d evidence=%s'
              % (label, len(refused_v), len(refused_match), len(wrong_admit), terminal, hrc, out)); sys.exit(1)
    print('  PASS every forged binding V refused stayed non-proving: W refused %s classless and admitted none of them' % refused_match[:8])
    print('RESULT: label=%s arm=forge PASS exposed=1 bind_refused=%d refused_match=%d wrong_admit=0 terminal=%d hrc=%d evidence=%s'
          % (label, len(refused_v), len(refused_match), terminal, hrc, out)); sys.exit(0)
# fix arm
if ctl or refused_v:
    print('  FAIL the fix arm logged P-BINVAL-UNBOUND-CTL or -BIND-REFUSED (switch not taken, or a true binding refused)')
    print('RESULT: label=%s arm=fix NOT-MET unbound=%d bind_refused=%d hrc=%d evidence=%s' % (label, len(ctl), len(refused_v), hrc, out)); sys.exit(1)
proved = sorted(admitted & bound)
fails = []
if refused_cancel:
    fails.append('W refused %d CANCEL image(s) classless' % len(refused_cancel))
if hrc != 0:
    fails.append('the open-EFI lap failed (rc=%d)' % hrc)
site_reached = reached(bound)
gap = site_gap(proved) if proved and site_reached else ''
if gap:
    fails.append(gap)
if fails:
    for f in fails:
        print('  FAIL ' + f)
    print('RESULT: label=%s arm=fix FAIL exposed=%d bound_after_hold=%d admitted_bound=%d refused_cancel=%d terminal=%d hrc=%d evidence=%s'
          % (label, 1 if proved else 0, len(bound), len(proved), len(refused_cancel), terminal, hrc, out)); sys.exit(1)
if not site_reached:
    print('RESULT: label=%s arm=fix INCONCLUSIVE exposed=0 site=%s not reached after the hold (bound_after_hold=%d %s) hrc=%d evidence=%s'
          % (label, req_site, len(bound), bound_sites, hrc, out)); sys.exit(3)
if not proved:
    print('RESULT: label=%s arm=fix INCONCLUSIVE exposed=0 bound_after_hold=%d admitted_bound=0 hrc=%d evidence=%s'
          % (label, len(bound), hrc, out)); sys.exit(3)
print('  PASS W admitted %d CANCEL(s) of blocks V freed through get_buf with their binding, refused none classless: %s' % (len(proved), proved[:8]))
print('RESULT: label=%s arm=fix PASS exposed=1 bound_after_hold=%d admitted_bound=%d refused_cancel=0 terminal=%d hrc=0 evidence=%s'
      % (label, len(bound), len(proved), terminal, out)); sys.exit(0)
EOF
grc=${PIPESTATUS[0]}
exit "$grc"
