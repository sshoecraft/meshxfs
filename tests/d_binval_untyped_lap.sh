#!/bin/bash
# d_binval_untyped_lap.sh — D-BTREE-BLOCK-FREED-UNLOGGED-CARRIES-AN-UNTYPED-
# CANCEL-SURVIVOR-REFUSES-SLICE on the 2-node TCP rig: a btree block a
# transaction read and frees without logging it (the right sibling a join
# absorbs, the child an inode root absorbs) has no buffer type when its CANCEL
# record's authority proof is captured, the capture fails closed (class NONE,
# st=6 INCOMPLETE), and a survivor's foreign replay refuses the transaction and
# then the whole slice (/mxfs/evidence/20261103T212240Z_intents2tcp_ksctlA).
#
# One lap = a fresh prep, the victim's switch set, an AIL push loop on the
# victim, then one unchanged tests/d_intents_2tcp_open_efi.sh lap (MODE=complete:
# V builds 8 fragmented files, W publishes them, V removes them in parallel and
# is destroyed inside an EFD hold, W replays V's slice), then the grade below.
#   ARM=ctl  V runs with mxfs.binval_type_freed=0: a block freed unlogged keeps
#            no type (P-BINVAL-UNTYPED-CTL on V).  REPRODUCED when W's replay
#            refuses a CANCEL image classless (P227-FR-REFUSED-IMAGE flags with
#            bit 0x2, why=classless) whose blkno V named in P-BINVAL-UNTYPED-CTL.
#   ARM=fix  V runs with mxfs.binval_type_freed=1 (the default): the freeing
#            path types the block (P-BINVAL-TYPED on V).  PASS when the open-EFI
#            lap passes (rc 0), W refuses no CANCEL image classless, and W
#            admitted at least one CANCEL whose blkno V named in P-BINVAL-TYPED
#            (P-FR-CANCEL-ADMITTED): the typed cancel was replayed, not absent.
# EXPOSED needs at least one such V line after V's 'P-EFD-HOLD start': the held
# EFI pins V's log tail, so a free after it is inside the slice W replays.
#
# The push loop (tests/lib/node_ail_push_loop.sh, PUSH_MS, default 20) writes
# /sys/kernel/debug/mxfs/<dev>/ail_push on V: each push writes the AIL back and
# retires the written buffers' log items, so a block read later carries a fresh,
# untyped item.  It did not make the natural race (one capture in 274432 in the
# ksctlA lap) frequent: six laps with it, zero untyped frees in either arm
# (/mxfs/evidence/lapq_bv1.log, free_typed=0 free_untyped_ctl=0 in every
# victim's last P240-AUTHCAP), because a removal burst keeps its btree blocks in
# the CIL, out of the AIL's reach.  It dies with V at the destroy; the EXIT trap
# stops it by its pidfile if the lap ends before that.
#
# VJOIN=1 (the default) makes the exposure certain: the open-EFI lap runs with
# VJOIN=1, so V builds a published file whose bmbt leaves 1 and 2 are full and,
# inside its EFD hold, punches both to minrecs, checkpoints them, pushes the AIL
# and punches once more: leaf 2 is read with a fresh item and freed unlogged by
# the join (tests/lib/node_btree_join.sh; first shot in both arms on test2,
# /mxfs/evidence/btj_probe_g2.txt).  VJOIN=0 leaves only the natural race.
#
# Env: ARM=ctl|fix (required)  PUSH_MS=20  VJOIN=1  PREP_GROUP=g2
#      CONFIG=2/net/mesh/direct  MXFS_CONFIG_LOCK_WAIT_S (passed to run.sh's prep)
# Usage: ARM=ctl|fix tests/d_binval_untyped_lap.sh <label> [W=test1] [V=test2]
# Exit 0 = the arm's expectation met (ctl REPRODUCED, fix PASS), 1 = not met,
#      2 = ABORT (precondition), 3 = INCONCLUSIVE (not exposed).
#
# derived time budget: prep, graded by run.sh against its own 300 s budget
# (31 s measured on g2, plus whatever host power-up and pool-lock waits other
# lanes cause) + switch and loop ~10 s + the open-EFI lap's own caller bound
# 420 s (MODE=complete, its header) + grade ~5 s => caller bound 735 s.  A
# timeout IS a failure.
set -u
LABEL=${1:?label}; W=${2:-test1}; V=${3:-test2}
ARM=${ARM:-}; PUSH_MS=${PUSH_MS:-20}; PREP_GROUP=${PREP_GROUP:-g2}; VJOIN=${VJOIN:-1}
CONFIG=${CONFIG:-2/net/mesh/direct}
case "$ARM" in ctl) KNOB=0 ;; fix) KNOB=1 ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
case "$PUSH_MS" in ''|*[!0-9]*) echo "ABORT: PUSH_MS must be a number (got '$PUSH_MS')"; exit 2 ;; esac
case "$VJOIN" in 0|1) ;; *) echo "ABORT: VJOIN must be 0 or 1 (got '$VJOIN')"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
PIDF=/run/mxfs_binval_ailpush.pid
. "$(dirname "$0")/lib/rig.sh"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_binval_untyped_$LABEL
mkdir -p "$OUT"
echo "=== d_binval_untyped_lap label=$LABEL arm=$ARM W=$W V=$V push_ms=$PUSH_MS vjoin=$VJOIN group=$PREP_GROUP config=$CONFIG out=$OUT $(date -u +%FT%TZ) ==="

stop_loop() { rs 10 "$V" "test -r $PIDF && kill \$(cat $PIDF) 2>/dev/null; rm -f $PIDF; echo stopped" >/dev/null 2>&1; }
trap stop_loop EXIT

# ── 1. a fresh filesystem on both nodes ──
# No outer timeout: run.sh enforces prep_cluster's own budget (tests/suite/
# manifest, 300 s) and grades an overrun itself; an outer bound also counted
# the host power-lock and pool-lock waits other lanes cause (the open-EFI lap
# ksfix2 ABORTed at 150 s with a 31 s prep behind 114 s of such waits).
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$PREP_GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
[ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "ABORT: prep_cluster did not report OK (rc=$prc, $OUT/prep.log)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=prep evidence=$OUT"; exit 2; }

# ── 2. the victim's switch, and the push loop on the victim ──
SV=$(modinfo mxfs.ko 2>/dev/null | sed -n 's/^srcversion: *//p')
for n in $W $V; do
    info=$(rs 20 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion) knob=\$(test -w $P/binval_type_freed && echo 1 || echo 0) push=\$(ls /sys/kernel/debug/mxfs/*/ail_push 2>/dev/null | wc -l)" | tr -d '\n')
    echo "  INFO $n $info"
    [[ "$info" == *"sv=$SV"* ]] || { echo "ABORT: $n srcversion != tree $SV"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=build evidence=$OUT"; exit 2; }
    [[ "$info" == *"knob=1"* ]] || { echo "ABORT: $n has no writable binval_type_freed (a build without the switch)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob evidence=$OUT"; exit 2; }
done
[[ "$(rs 15 "$V" "ls /sys/kernel/debug/mxfs/*/ail_push 2>/dev/null | wc -l" | tr -dc '0-9')" -ge 1 ]] 2>/dev/null || { echo "ABORT: no debugfs ail_push on $V"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=debugfs evidence=$OUT"; exit 2; }
got=$(rs 15 "$V" "echo $KNOB > $P/binval_type_freed && cat $P/binval_type_freed" | tr -dc '0-9')
[ "$got" = "$KNOB" ] || { echo "ABORT: could not set binval_type_freed=$KNOB on $V (read '$got')"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=knob evidence=$OUT"; exit 2; }
echo "  INFO $V binval_type_freed=$got ($([ "$KNOB" = 0 ] && echo 'CONTROL: blocks freed unlogged stay untyped' || echo 'FIX: blocks freed unlogged are typed'))"
rs 15 "$V" "rm -f $PIDF; setsid nohup /src/mxfs/tests/lib/node_ail_push_loop.sh $PUSH_MS $PIDF >/dev/null 2>&1 < /dev/null & sleep 1; test -r $PIDF && kill -0 \$(cat $PIDF) && echo looping" | grep -q looping || { echo "ABORT: the AIL push loop did not start on $V"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=loop evidence=$OUT"; exit 2; }
echo "  INFO $V AIL push loop running every ${PUSH_MS} ms"

# ── 3. the open-EFI lap, unchanged ──
# PREP_GROUP is cleared for it: a queue line's PREP_GROUP=g2 is in this lap's
# environment, and the open-EFI lap preps again when it sees one, reloading the
# module after step 2 set the victim's switch, so every control arm ran with the
# switch back at its default (lap bvjctl1: P-BINVAL-TYPED on V after
# 'binval_type_freed=0'; the bv1 laps' consoles each show that inner
# 'MEASURED prep (group g2)').  A console that still shows one ABORTs below.
timeout -k 5 420 env PREP_GROUP= MODE=complete TRANSPORT=tcp VJOIN=$VJOIN tests/d_intents_2tcp_open_efi.sh "${LABEL}i" "$W" "$V" > "$OUT/harness.console" 2>&1; hrc=$?
HEV=$(grep -ao ' out=[^ ]*' "$OUT/harness.console" | head -1 | cut -d= -f2)
echo "  MEASURED open-EFI lap: rc=$hrc evidence=${HEV:-none} ($(grep -a '^RESULT' "$OUT/harness.console" | tail -1 | cut -c1-200))"
grep -aq 'MEASURED prep (group' "$OUT/harness.console" && { echo "ABORT: the open-EFI lap prepped again after the victim's switch was set (the switch is reset by the module reload)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=reprep hrc=$hrc evidence=$OUT"; exit 2; }
[ "$VJOIN" = 1 ] && echo "  MEASURED join on $V: $(grep -a 'MEASURED VJOIN BTJ-RESULT\|MEASURED VJOIN BTJ-PHASEA' "$OUT/harness.console" | sed 's/^  MEASURED VJOIN //' | cut -c1-200 | tr '\n' ' ')"
[ -n "$HEV" ] && [ -d "$HEV" ] || { echo "ABORT: the open-EFI lap left no evidence directory"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=harness hrc=$hrc evidence=$OUT"; exit 2; }
VLOG=$HEV/dmesg_${V}_prekill.txt; WLOG=$HEV/dmesg_${W}.txt
[ -s "$VLOG" ] || { echo "ABORT: no victim pre-kill log $VLOG (the lap ended before the kill)"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=vlog hrc=$hrc evidence=$OUT"; exit 2; }
[ -s "$WLOG" ] || { echo "ABORT: no survivor log $WLOG"; echo "RESULT: label=$LABEL arm=$ARM ABORT stage=wlog hrc=$hrc evidence=$OUT"; exit 2; }

# ── 4. the grade, from the two nodes' own lines ──
python3 - "$ARM" "$VLOG" "$WLOG" "$hrc" "$LABEL" "$OUT" <<'EOF' | tee "$OUT/grade.txt"
import re, sys
arm, vlog, wlog, hrc, label, out = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5], sys.argv[6]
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
def v_set(tag):
    before, after = set(), set()
    for l in vl:
        if tag + ' blkno=' not in l:
            continue
        m = re.search(tag + r' blkno=(\d+)', l); t = ts_re.match(l)
        if not m:
            continue
        b = int(m.group(1))
        if hold_ts is not None and t and float(t.group(1)) >= hold_ts:
            after.add(b)
        else:
            before.add(b)
    return before, after
typed_b, typed_a = v_set('P-BINVAL-TYPED')
untyp_b, untyp_a = v_set('P-BINVAL-UNTYPED-CTL')
authcap = [l for l in vl if 'P240-AUTHCAP' in l]
last = authcap[-1] if authcap else ''
def field(l, k):
    m = re.search(r'\b' + k + r'=(\d+)', l)
    return int(m.group(1)) if m else None
refused_cancel, refused_other = {}, 0
for l in wl:
    if 'P227-FR-REFUSED-IMAGE' not in l or 'blkno=' not in l:
        continue
    fl = re.search(r'flags=0x([0-9a-f]+)', l); bk = re.search(r'blkno=(\d+)', l)
    if fl and bk and (int(fl.group(1), 16) & 0x2) and 'why=classless' in l:
        refused_cancel[int(bk.group(1))] = l.split('P227-FR-REFUSED-IMAGE', 1)[1].strip()[:200]
    else:
        refused_other += 1
admitted = set(int(m.group(1)) for l in wl for m in [re.search(r'P-FR-CANCEL-ADMITTED blkno=(\d+)', l)] if m)
terminal = sum(1 for l in wl if 'P241-RECOV-TERMINAL ' in l)
complete = sum(1 for l in wl if 'P163-RECOVERY-COMPLETE' in l)
print('  MEASURED victim: hold_ts=%s typed=%d (after hold %d) untyped_ctl=%d (after hold %d) last P240-AUTHCAP noblft=%s free_typed=%s free_untyped_ctl=%s'
      % (hold_ts, len(typed_b | typed_a), len(typed_a), len(untyp_b | untyp_a), len(untyp_a),
         field(last, 'noblft'), field(last, 'free_typed'), field(last, 'free_untyped_ctl')))
print('  MEASURED survivor: refused classless CANCEL images=%d other refused images=%d admitted CANCELs=%d P241-RECOV-TERMINAL=%d P163-RECOVERY-COMPLETE=%d'
      % (len(refused_cancel), refused_other, len(admitted), terminal, complete))
for b, txt in sorted(refused_cancel.items())[:8]:
    print('  INFO refused CANCEL blkno=%d victim_untyped=%s :: %s' % (b, 'yes' if b in (untyp_a | untyp_b) else 'no', txt))
if hold_ts is None:
    print('RESULT: label=%s arm=%s ABORT stage=no-hold-line hrc=%d evidence=%s' % (label, arm, hrc, out)); sys.exit(2)
if arm == 'ctl':
    if typed_a or typed_b:
        print('  FAIL the control arm logged P-BINVAL-TYPED: the switch did not take')
        print('RESULT: label=%s arm=ctl NOT-MET wrong-arm hrc=%d evidence=%s' % (label, hrc, out)); sys.exit(1)
    if not untyp_a:
        print('RESULT: label=%s arm=ctl INCONCLUSIVE exposed=0 untyped_after_hold=0 hrc=%d evidence=%s' % (label, hrc, out)); sys.exit(3)
    matched = sorted(set(refused_cancel) & (untyp_a | untyp_b))
    seen_adm = sorted(admitted & untyp_a)
    if matched:
        print('  PASS control reproduced: W refused classless CANCEL image(s) V freed untyped: %s' % matched[:8])
        print('RESULT: label=%s arm=ctl REPRODUCED exposed=1 matched=%d untyped_after_hold=%d refused_cancel=%d terminal=%d hrc=%d evidence=%s'
              % (label, len(matched), len(untyp_a), len(refused_cancel), terminal, hrc, out)); sys.exit(0)
    print('  FAIL control exposed (%d untyped frees after the hold) but no refused CANCEL matches them; admitted among them: %s'
          % (len(untyp_a), seen_adm[:8]))
    print('RESULT: label=%s arm=ctl NOT-REPRODUCED exposed=1 untyped_after_hold=%d refused_cancel=%d admitted_untyped=%d terminal=%d hrc=%d evidence=%s'
          % (label, len(untyp_a), len(refused_cancel), len(seen_adm), terminal, hrc, out)); sys.exit(1)
# fix arm
if untyp_a or untyp_b:
    print('  FAIL the fix arm logged P-BINVAL-UNTYPED-CTL: the switch did not take')
    print('RESULT: label=%s arm=fix NOT-MET wrong-arm hrc=%d evidence=%s' % (label, hrc, out)); sys.exit(1)
proved = sorted(admitted & typed_a)
fails = []
if refused_cancel:
    fails.append('W refused %d CANCEL image(s) classless' % len(refused_cancel))
if hrc != 0:
    fails.append('the open-EFI lap failed (rc=%d)' % hrc)
if fails:
    for f in fails:
        print('  FAIL ' + f)
    print('RESULT: label=%s arm=fix FAIL exposed=%d typed_after_hold=%d admitted_typed=%d refused_cancel=%d terminal=%d hrc=%d evidence=%s'
          % (label, 1 if proved else 0, len(typed_a), len(proved), len(refused_cancel), terminal, hrc, out)); sys.exit(1)
if not proved:
    print('RESULT: label=%s arm=fix INCONCLUSIVE exposed=0 typed_after_hold=%d admitted_typed=0 hrc=%d evidence=%s'
          % (label, len(typed_a), hrc, out)); sys.exit(3)
print('  PASS W admitted %d CANCEL(s) V typed at the free, refused none classless: %s' % (len(proved), proved[:8]))
print('RESULT: label=%s arm=fix PASS exposed=1 typed_after_hold=%d admitted_typed=%d refused_cancel=0 terminal=%d hrc=0 evidence=%s'
      % (label, len(typed_a), len(proved), terminal, out)); sys.exit(0)
EOF
grc=${PIPESTATUS[0]}
exit "$grc"
