#!/bin/bash
# d_unpub_offlist_probe.sh — D-SURVIVOR-REFUSES-A-VICTIM-TXN-WITH-CLASSLESS-DIR-
# IMAGES-AND-QUARANTINES-AGS, the producer half, without a death.  The survivor
# refused a fenced victim's transaction because three images of one directory
# were captured classless (AUTH_NOT_HELD, st=11): the victim had created the
# directory (UNPUBLISHED_EX), its publish drain had taken it off the
# unpublished list (xfs/xfs_mxfs_publish.c, the pop before the master-EX claim),
# and its authority was still UNPUBLISHED_EX at every later dirty.  This lap
# measures whether that state is produced on a live 2-node pair and why:
#
#   V (the creator) makes a parent directory, then directories under it, each
#   grown past shortform (60 entries of 40-character names: block format, so
#   DIR_DATA and its leaf/free blocks are dirtied), while W lists the parent and
#   every child it can see, so V's publish drain runs on W's BASTs and pops the
#   children while V is still filling them.
#
# The kernel's own lines on V are the measurement:
#   P239-UNPUB-OFFLIST   an image of an inode off the unpublished list whose
#                        authority is still UNPUBLISHED_EX (captured classless),
#                        once per inode (pal/linux/xfs_buf_item.c)
#   P-PUB-DIR-NOTDURABLE a directory the drain popped whose claim left it
#                        without DURABLE_EX: rc, auth state, try code, the grant
#                        result's status/epoch/mode/kind, short/ok totals
#                        (xfs/xfs_mxfs_publish.c)
# EXPOSED = at least one P239-UNPUB-OFFLIST for a directory.  The lap grades
# nothing about the filesystem: it names the producer for the fix.
#
# H-DIR3 (2026-11-05): the drain pops a child whose create has not reached
# xfs_finish_inode_setup (XFS_INEW); its INCORE lookup refuses it, the claim
# takes no grant result and nothing is installed.  P-PUB-DIR-NOTDURABLE now says
# which (iget_rc=, lc= the cache's lifecycle of the number: INEW, ABSENT, ...),
# and mxfs.pub_dir_inew_n counts the INEW ones.  Two switches stage it:
#   MKDIR_DELAY_MS=<ms>  V's dbg_mkdir_setup_delay_ms (pal/linux/xfs_iops.c):
#                        each mkdir sleeps that long between xfs_create and
#                        xfs_finish_inode_setup, no inode lock held, so W's
#                        parent BASTs land in the INEW window (0, off: before)
#   READ_CHILDREN=0      W only reads the parent (ls -f: readdir, no stat), so
#                        a popped child is never BASTed and keeps whatever
#                        authority the drain left it, as in path_fenced_return,
#                        whose survivor never touched the victim's children
#                        (1, the default: W lists every child, as before)
# H-DIR3 SUPPORTED: lc=INEW NOTDURABLE lines and P239-UNPUB-OFFLIST for those
# same directories.  REFUTED: lc=INEW pops whose directories never capture an
# off-list image though V keeps filling them, or OFFLIST directories none of
# which the drain popped INEW.  (Supported 2026-11-05 by lapq_hd3a: 40 of 40 in
# each staged lap, none unstaged.)
#
# DEATH=1 (0, the default: no death, as before) adds the consumer half: V's
# power is cut a few seconds after its build, while its log still holds the
# build's transactions (the log is covered only by the 30 s log worker), and W
# replays V's slice as the survivor.  W's own lines grade the replay:
#   P227-FR-REFUSED-WHY ... why: classless=N  a transaction refused for classless
#                                           images (the failing row's refusal)
#   P241-RECOV-TERMINAL*                    the slice terminally refused
#   P240-QUAR-IMPORT ... ag_mask=           the victim's AGs quarantined (the
#                                           mask's bits; fswide=1 counts 1)
#   P226-ICENSUS-SPLIT ... quarantine=N     AGs quarantined (N > 0)
#   P163-RECOVERY-COMPLETE                  the recovery finished
# 'DEATH REFUSED' when any of the first four appears, 'DEATH CLEAN' when the
# recovery completed with none of them, 'DEATH UNRESOLVED' when neither came
# inside the bound.  V is left powered off; the next lap's prep powers it up.
#
# INEW_WAIT_MS=<ms> writes V's pub_dir_inew_wait_ms before its build (unset:
# the build's own default, read and printed): the drain fix's switch, which
# waits that long for a popped directory's create to clear XFS_INEW before
# claiming it (xfs/xfs_mxfs_publish.c; 0 claims at once, the same-build
# control).  'MEASURED V drain wait' gives the setting and what the build did
# with it: pub_dir_inew_waited_n / pub_dir_inew_timeout_n moved over the build,
# and V's P-PUB-DIR-INEW-WAITED/-TIMEOUT/-GONE lines (the longest waited_ms).
#
# Env: PREP_GROUP=g2 CONFIG=2/net/mesh/direct NDIR=40 NENT=60 MKDIR_DELAY_MS=0
#      READ_CHILDREN=1 DEATH=0 INEW_WAIT_MS= MXFS_CONFIG_LOCK_WAIT_S (passed to
#      run.sh's prep)
# Usage: tests/d_unpub_offlist_probe.sh <label> [W=test1] [V=test2]
# Exit 0 = measured (EXPOSED or not, printed), 2 = ABORT (precondition).
#
# derived time budget: prep, graded by run.sh against its own 300 s budget
# (31-34 s measured on g2) + V's build: NDIR x (mkdir + NENT creates) = 2440
# creates at the 6-18 ms a single writer's create measures on 2-node TCP
# (D-SINGLE-WRITER-CREATE-PACE...) ~45 s worst, bounded 120 s, W's reader runs
# beside it + the captures ~10 s => caller bound 460 s, plus MKDIR_DELAY_MS x
# NDIR for the staged sleeps (200 ms x 40 = 8 s, inside V's 130 s bound).
# DEATH=1 adds V's destroy (20 s) + W's recovery wait, bounded 60 s (the death
# window, about 12.8 s, plus a recovery measured up to 13 s under load, twice)
# + W's capture (30 s) = 110 s: a caller bound of 580 s.
# A timeout IS a failure.
set -u
LABEL=${1:?label}; W=${2:-test1}; V=${3:-test2}
PREP_GROUP=${PREP_GROUP:-g2}; CONFIG=${CONFIG:-2/net/mesh/direct}
NDIR=${NDIR:-40}; NENT=${NENT:-60}
MKDIR_DELAY_MS=${MKDIR_DELAY_MS:-0}; READ_CHILDREN=${READ_CHILDREN:-1}; DEATH=${DEATH:-0}
INEW_WAIT_MS=${INEW_WAIT_MS:-}
case "$INEW_WAIT_MS" in ''|*[!0-9]*) [ -z "$INEW_WAIT_MS" ] || { echo "ABORT: INEW_WAIT_MS must be a number of ms (got '$INEW_WAIT_MS')"; exit 2; } ;; esac
cd "$(dirname "$0")/.." || exit 2
. "$(dirname "$0")/lib/rig.sh"
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_unpub_offlist_$LABEL
mkdir -p "$OUT"
SV=$(modinfo mxfs.ko 2>/dev/null | sed -n 's/^srcversion: *//p')
echo "=== d_unpub_offlist_probe label=$LABEL W=$W V=$V group=$PREP_GROUP config=$CONFIG ndir=$NDIR nent=$NENT mkdir_delay_ms=$MKDIR_DELAY_MS read_children=$READ_CHILDREN death=$DEATH inew_wait_ms=${INEW_WAIT_MS:-default} tree_sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
strings -a mxfs.ko | grep -q 'P239-UNPUB-OFFLIST blkno=' || { echo "ABORT: the tree's mxfs.ko has no P239-UNPUB-OFFLIST (a build without the instrument)"; echo "RESULT: label=$LABEL ABORT stage=build evidence=$OUT"; exit 2; }

# ── 1. a fresh filesystem on both nodes ──
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$PREP_GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
[ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "ABORT: prep_cluster did not report OK (rc=$prc, $OUT/prep.log)"; echo "RESULT: label=$LABEL ABORT stage=prep evidence=$OUT"; exit 2; }
for n in $W $V; do
    got=$(rs 20 "$n" "cat /sys/module/mxfs/srcversion; grep -c ' $MNT mxfs ' /proc/mounts" | tr '\n' ' ')
    echo "  INFO $n: $got"
    set -- $got
    [ "${1:-}" = "$SV" ] && [ "${2:-}" = 1 ] || { echo "ABORT: $n is not on the tree's build $SV and mounted ($got)"; echo "RESULT: label=$LABEL ABORT stage=deploy evidence=$OUT"; exit 2; }
done
MARK="MXFS-UOP-$LABEL-$(date +%s)"
for n in $W $V; do rs 10 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done
PDIR=$MNT/uop_$LABEL
# V's staged INEW window (the prep's module load reset it to 0)
P=/sys/module/mxfs/parameters
if [ "$MKDIR_DELAY_MS" != 0 ]; then
    got=$(rs 15 "$V" "[ -w $P/dbg_mkdir_setup_delay_ms ] && echo $MKDIR_DELAY_MS > $P/dbg_mkdir_setup_delay_ms; cat $P/dbg_mkdir_setup_delay_ms 2>/dev/null" | tail -1)
    [ "$got" = "$MKDIR_DELAY_MS" ] || { echo "ABORT: $V did not take dbg_mkdir_setup_delay_ms=$MKDIR_DELAY_MS (read '${got:-nothing}': a build without the lever?)"; echo "RESULT: label=$LABEL ABORT stage=lever evidence=$OUT"; exit 2; }
    echo "  INFO $V dbg_mkdir_setup_delay_ms=$got"
fi
# the drain fix's switch on V (the prep's module load set the build's default)
if [ -n "$INEW_WAIT_MS" ]; then
    got=$(rs 15 "$V" "[ -w $P/pub_dir_inew_wait_ms ] && echo $INEW_WAIT_MS > $P/pub_dir_inew_wait_ms; cat $P/pub_dir_inew_wait_ms 2>/dev/null" | tail -1)
    [ "$got" = "$INEW_WAIT_MS" ] || { echo "ABORT: $V did not take pub_dir_inew_wait_ms=$INEW_WAIT_MS (read '${got:-nothing}': a build without the drain fix?)"; echo "RESULT: label=$LABEL ABORT stage=lever evidence=$OUT"; exit 2; }
fi
IWMS=$(rs 15 "$V" "cat $P/pub_dir_inew_wait_ms 2>/dev/null" | tail -1)
echo "  INFO $V pub_dir_inew_wait_ms=${IWMS:-absent}"
# pub_dir_inew_waited_n pub_dir_inew_timeout_n, '-' where the build has none
iwcnt() {
    rs 15 "$V" "for f in pub_dir_inew_waited_n pub_dir_inew_timeout_n; do cat $P/\$f 2>/dev/null || echo -; done | tr '\n' ' '"
}
IW0=$(iwcnt)
CNT0=$(rs 15 "$V" "cat $P/pub_dir_inew_n $P/dbg_mkdir_setup_delay_n 2>/dev/null | tr '\n' ' '")

# ── 2. V creates, W reads ──
rs 20 "$V" "mkdir -p $PDIR && sync -f $PDIR && stat -c %i $PDIR" > "$OUT/parent.txt"
echo "  INFO parent $PDIR ino=$(tr -dc '0-9' < "$OUT/parent.txt")"
# W's reader: list the parent and every child (READ_CHILDREN=1), or read only the
# parent's entries (=0: ls -f, a readdir with no stat), until V's done file appears (bounded)
if [ "$READ_CHILDREN" = 0 ]; then
    rs 140 "$W" "for i in \$(seq 1 1200); do ls -f $PDIR > /dev/null 2>&1; [ -e $PDIR/.done ] && break; sleep 0.1; done; echo READER_END passes=\$i" > "$OUT/reader.txt" 2>&1 &
else
    rs 140 "$W" "for i in \$(seq 1 1200); do ls -la $PDIR > /dev/null 2>&1; for d in $PDIR/d*; do [ -d \"\$d\" ] && ls \"\$d\" > /dev/null 2>&1; done; [ -e $PDIR/.done ] && break; sleep 0.1; done; echo READER_END passes=\$i" > "$OUT/reader.txt" 2>&1 &
fi
RPID=$!
T0=$(date +%s)
rs 130 "$V" "python3 - <<'EOF'
import os
p = '$PDIR'
made = 0
for i in range($NDIR):
    d = os.path.join(p, 'd%03d' % i)
    os.mkdir(d)
    for j in range($NENT):
        open(os.path.join(d, ('e%03d_' % j) + 'n' * 36), 'w').close()
    made += 1
fd = os.open(p, os.O_RDONLY); os.fsync(fd); os.close(fd)
open(os.path.join(p, '.done'), 'w').close()
print('BUILD dirs=%d entries=%d' % (made, made * $NENT))
EOF" > "$OUT/build.txt" 2>&1
brc=$?
wait "$RPID"; rrc=$?
echo "  MEASURED V build: rc=$brc wall=$(( $(date +%s) - T0 ))s $(grep -a '^BUILD' "$OUT/build.txt") ; W reader rc=$rrc $(grep -a READER_END "$OUT/reader.txt")"
grep -aq '^BUILD dirs=' "$OUT/build.txt" || { echo "ABORT: V's build did not finish: $(head -c 300 "$OUT/build.txt")"; echo "RESULT: label=$LABEL ABORT stage=build-dirs evidence=$OUT"; exit 2; }
if [ "$DEATH" = 1 ]; then
    # V keeps dirtying every directory it built until its power is cut: one
    # create in each, then an fsync of that directory (a log force, which puts
    # the transaction in the on-disk log without writing the metadata back), so
    # the replay meets the directories' latest images as the failing row's
    # survivor met its frozen writer's.  No sync here: a sync at this point left
    # hd3d's victims with their log covered and nothing for the replay to meet.
    rs 45 "$V" "timeout 40 python3 - <<'EOF'
import os, sys, time
p = '$PDIR'
dirs = sorted(d for d in os.listdir(p) if d.startswith('d'))
t0 = time.time()
r = 0
while time.time() - t0 < 35:
    for d in dirs:
        dp = os.path.join(p, d)
        open(os.path.join(dp, ('x%05d_' % r) + 'm' * 36), 'w').close()
        fd = os.open(dp, os.O_RDONLY); os.fsync(fd); os.close(fd)
    r += 1
    print('ROUND %d t=%.2f' % (r, time.time() - t0), flush=True)
EOF" > "$OUT/dirtier.txt" 2>&1 &
    DIRTY_PID=$!
else
    rs 20 "$V" "sync" > /dev/null
fi
CNT1=$(rs 15 "$V" "cat $P/pub_dir_inew_n $P/dbg_mkdir_setup_delay_n 2>/dev/null | tr '\n' ' '")
echo "  MEASURED V counters (pub_dir_inew_n dbg_mkdir_setup_delay_n): before [${CNT0}] after [${CNT1}]"
[ "$MKDIR_DELAY_MS" != 0 ] && rs 15 "$V" "echo 0 > $P/dbg_mkdir_setup_delay_ms" > /dev/null

# ── 3. V's lines since the mark ──
for n in $V $W; do
    rs 30 "$n" "dmesg | sed -n \"/$MARK/,\\\$p\"; echo DMESG_END" > "$OUT/dmesg_$n.txt"
done
grep -aq '^DMESG_END$' "$OUT/dmesg_$V.txt" || { echo "ABORT: no complete kernel log from $V"; echo "RESULT: label=$LABEL ABORT stage=capture evidence=$OUT"; exit 2; }
# the drain fix over V's build: its counters' movement and its own lines
IW1=$(iwcnt)
dlt() { case "$1$2" in ''|*[!0-9]*) echo - ;; *) echo $(( $2 - $1 )) ;; esac; }
set -- $IW0; IWW0=${1:--}; IWT0=${2:--}
set -- $IW1; IWW1=${1:--}; IWT1=${2:--}
IWL=$(python3 - "$OUT/dmesg_$V.txt" <<'EOF'
import re, sys
lines = open(sys.argv[1], errors='replace').read().splitlines()
w = [l for l in lines if 'P-PUB-DIR-INEW-WAITED ' in l]
t = [l for l in lines if 'P-PUB-DIR-INEW-TIMEOUT ' in l]
g = [l for l in lines if 'P-PUB-DIR-INEW-GONE ' in l]
mx = 0
for l in w + t + g:
    m = re.search(r'\bwaited_ms=(\d+)', l)
    if m:
        mx = max(mx, int(m.group(1)))
print('lines waited=%d timeout=%d gone=%d max_waited_ms=%d' % (len(w), len(t), len(g), mx))
EOF
)
IWX="inew_wait_ms=${IWMS:-absent} inew_waited=$(dlt "$IWW0" "$IWW1") inew_timeout=$(dlt "$IWT0" "$IWT1")"
echo "  MEASURED V drain wait: $IWX ($IWL)"

# ── 4. DEATH=1: V's power is cut with the build in its log; W replays V's slice ──
DEATH_LINE=""
if [ "$DEATH" = 1 ]; then
    WMARK="MXFS-UOP-DEATH-$LABEL-$(date +%s)"
    rs 10 "$W" "echo '$WMARK' > /dev/kmsg" > /dev/null
    # the power is cut once the dirtier has finished two rounds (every
    # directory dirtied twice and its log forced), bounded 20 s
    for i in $(seq 1 40); do
        grep -aq '^ROUND 2 ' "$OUT/dirtier.txt" 2>/dev/null && break
        sleep 0.5
    done
    DROUNDS=$(grep -a -c '^ROUND ' "$OUT/dirtier.txt" 2>/dev/null)
    [ "${DROUNDS:-0}" -ge 2 ] || { echo "ABORT: V's dirtier finished ${DROUNDS:-0} round(s) in 20 s ($(head -c 300 "$OUT/dirtier.txt"))"; echo "RESULT: label=$LABEL ABORT stage=dirtier evidence=$OUT"; exit 2; }
    TD=$(date +%s)
    timeout 20 virsh -c qemu:///system destroy "$V" > "$OUT/destroy_$V.txt" 2>&1
    wait "$DIRTY_PID" 2>/dev/null
    echo "  STAGE V's dirtier: $(grep -a '^ROUND ' "$OUT/dirtier.txt" | tail -1) before the power cut"
    st=$(timeout 15 virsh -c qemu:///system domstate "$V" 2>/dev/null | head -1)
    [ "$st" = "shut off" ] || { echo "ABORT: $V is '$st' after virsh destroy ($(cat "$OUT/destroy_$V.txt"))"; echo "RESULT: label=$LABEL ABORT stage=death evidence=$OUT"; exit 2; }
    echo "  STAGE $V destroyed $(( TD - T0 ))s after its build began"
    # W's recovery of V's slice: complete or terminal, bounded 60 s (header)
    while [ $(( $(date +%s) - TD )) -lt 60 ]; do
        rs 15 "$W" "dmesg | sed -n \"/$WMARK/,\\\$p\" | grep -a -c -E 'P163-RECOVERY-COMPLETE|P241-RECOV-TERMINAL'" > "$OUT/w_recov_poll.txt" 2>/dev/null
        [ "$(tr -dc '0-9' < "$OUT/w_recov_poll.txt")" -gt 0 ] 2>/dev/null && break
        sleep 3
    done
    TW=$(( $(date +%s) - TD ))
    rs 30 "$W" "dmesg | sed -n \"/$WMARK/,\\\$p\"; echo DMESG_END" > "$OUT/dmesg_${W}_death.txt"
    grep -aq '^DMESG_END$' "$OUT/dmesg_${W}_death.txt" || { echo "ABORT: no complete kernel log from $W after the death"; echo "RESULT: label=$LABEL ABORT stage=death-capture evidence=$OUT"; exit 2; }
    DEATH_LINE=$(python3 - "$OUT/dmesg_${W}_death.txt" "$TW" <<'EOF'
import re, sys
lines = open(sys.argv[1], errors='replace').read().splitlines()
refused = [l for l in lines if 'P227-FR-REFUSED-WHY ' in l]
# the kernel writes 'why: classless=N' (a blank after the colon); the old
# match on 'why:classless' counted none of them (lapq_hd3e: 0 of 17)
classless = [l for l in refused if re.search(r'why:\s*classless=', l)]
terminal = [l for l in lines if 'P241-RECOV-TERMINAL' in l]
quar = 0
for l in lines:
    if 'P226-ICENSUS-SPLIT ' in l:
        m = re.search(r'\bquarantine=(\d+)', l)
        if m:
            quar = max(quar, int(m.group(1)))
    # the quarantine the failing row named: its AG mask's bits
    if 'P240-QUAR-IMPORT ' in l:
        m = re.search(r'\bag_mask=0x([0-9a-fA-F]+)', l)
        if m:
            quar = max(quar, bin(int(m.group(1), 16)).count('1'))
        elif re.search(r'\bfswide=1\b', l):
            quar = max(quar, 1)
complete = [l for l in lines if 'P163-RECOVERY-COMPLETE' in l]
# what the replay met: its transactions, the classless images among them, and
# the slice's log span (head_blk - tail_blk); a replay that met no classless
# image cannot have refused one, so it exposes nothing either way
tok = [l for l in lines if 'P227-TOKENSUM ' in l]
cl_sum = 0
for l in tok:
    m = re.search(r'\bclassless=(\d+)', l)
    if m:
        cl_sum += int(m.group(1))
span = '?'
for l in lines:
    if 'P309-LOGTAIL foreign' in l:
        h = re.search(r'\bhead_blk=(\d+)', l)
        t = re.search(r'\btail_blk=(\d+)', l)
        if h and t:
            span = str(int(h.group(1)) - int(t.group(1)))
if classless or terminal or quar:
    verdict = 'REFUSED'
elif complete:
    verdict = 'CLEAN'
else:
    verdict = 'UNRESOLVED'
print('DEATH %s: W refused=%d (why:classless %d) terminal=%d quarantine_max=%d recovery_complete=%d replay_txns=%d replay_classless=%d log_span_blk=%s waited_s=%s'
      % (verdict, len(refused), len(classless), len(terminal), quar, len(complete), len(tok), cl_sum, span, sys.argv[2]))
for l in (classless[:2] + terminal[:2] + complete[:1]):
    print('  LINE ' + l[:300])
EOF
)
    echo "  MEASURED $DEATH_LINE" | head -1
    echo "$DEATH_LINE" | tail -n +2
fi
python3 - "$OUT/dmesg_$V.txt" "$LABEL" "$OUT" "$IWX" <<'EOF' | tee "$OUT/summary.txt"
import re, sys
path, label, out, iwx = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
lines = open(path, errors='replace').read().splitlines()
off = [l for l in lines if 'P239-UNPUB-OFFLIST ' in l]
nd = [l for l in lines if 'P-PUB-DIR-NOTDURABLE ' in l]
def f(l, k):
    m = re.search(r'\b' + k + r'=(\S+)', l)
    return m.group(1) if m else '?'
# directory buffer types: XFS_BLFT_DIR_BLOCK_BUF (10) .. XFS_BLFT_DA_NODE_BUF (15)
dirs = [l for l in off if f(l, 'blft') in ('10', '11', '12', '13', '14', '15')]
tries = {}
for l in nd:
    k = 'rc=%s auth=%s try=%s gst=%s gmode=%s gkind=%s' % (f(l, 'rc'), f(l, 'auth'), f(l, 'try'), f(l, 'gst'), f(l, 'gmode'), f(l, 'gkind'))
    tries[k] = tries.get(k, 0) + 1
offtry = {}
for l in off:
    k = 'blft=%s try=%s try_line=%s line=%s clr=%s' % (f(l, 'blft'), f(l, 'try'), f(l, 'try_line'), f(l, 'line'), f(l, 'clr'))
    offtry[k] = offtry.get(k, 0) + 1
# H-DIR3: the lifecycle the drain's INCORE lookup met, and whether the INEW pops
# are the directories that later captured off-list images
lcs = {}
for l in nd:
    lcs[f(l, 'lc')] = lcs.get(f(l, 'lc'), 0) + 1
inew = set(f(l, 'ino') for l in nd if f(l, 'lc') == 'INEW')
offino = set(f(l, 'ino') for l in dirs)
print('  MEASURED H-DIR3: NOTDURABLE by lc %s; INEW pops %d, off-list directories %d, both %d, off-list not popped INEW %d'
      % (' '.join('%s=%d' % kv for kv in sorted(lcs.items())) or '-', len(inew), len(offino), len(inew & offino), len(offino - inew)))
last_nd = nd[-1] if nd else ''
print('  MEASURED V: P239-UNPUB-OFFLIST=%d (directory blft: %d) P-PUB-DIR-NOTDURABLE=%d (last short=%s ok=%s)'
      % (len(off), len(dirs), len(nd), f(last_nd, 'short') if nd else '-', f(last_nd, 'ok') if nd else '-'))
for k, v in sorted(tries.items(), key=lambda x: -x[1])[:10]:
    print('  INFO NOTDURABLE %dx %s' % (v, k))
for k, v in sorted(offtry.items(), key=lambda x: -x[1])[:10]:
    print('  INFO OFFLIST %dx %s' % (v, k))
for l in (off[:3] + nd[:3]):
    print('  LINE ' + l[:300])
for l in lines:
    if 'P239-OWNAUTH n=' in l or 'P240-AUTHCAP ' in l:
        last = l
print('  INFO last census: %s' % (last[:300] if any('P239-OWNAUTH n=' in l or 'P240-AUTHCAP ' in l for l in lines) else 'none'))
print('RESULT: label=%s MEASURED exposed=%d offlist=%d offlist_dir=%d notdurable=%d %s evidence=%s'
      % (label, 1 if dirs else 0, len(off), len(dirs), len(nd), iwx, out))
EOF
if [ "$DEATH" = 1 ]; then
    # the death's verdict first, then the producer's numbers from the summary
    echo "RESULT: label=$LABEL $(echo "$DEATH_LINE" | head -1 | cut -d: -f1) $(grep -a '^RESULT' "$OUT/summary.txt" | tail -1 | sed 's/^RESULT: label=[^ ]* //')"
    exit 0
fi
rs 30 "$V" "rm -rf $PDIR" > /dev/null 2>&1
exit 0
