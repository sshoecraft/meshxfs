#!/bin/bash
# tests/relcore_eio_grant.sh <label> — question A1Q1 of
# D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE (item
# round7-release-core-write-error-grant): when the BAST-driven release of a regular file's EX grant writes the
# inode core home and that synchronous cluster write FAILS, does a peer get the grant, and read the file, before the
# failing node is fenced and its journal slice replayed?
#
# The landing loop (xfs/xfs_mxfs_bast.c mxfs_bast_write_inode_core_home) used to drop xfs_bwrite's return; a failed
# write stales the buffer, its completion takes the inode item out of the AIL, and the loop reads the core as
# flushed.  xfs_bwrite then force-shuts the mount down (META_IO_ERROR), which unlike mxfs_inode_wedge does not pin
# the grant on disk.
#
# What it does, on the two nodes of the enclosing lap queue's pool (MXFS_NODE_LIST, comma-separated; A = the first,
# B = the second), on a cluster already prepped and mounted at $MNT with a module built with -DMXFS_TEST_INJECT:
#   1. A creates $MNT/.rce_<label>/f.  B then lists the directory and stats f, so the directory's and the root's
#      grants are settled before the write: if B's read had to take the directory from A, the directory's release
#      would flush its whole inode cluster, f's core with it (f is allocated in its parent's chunk), and f's own
#      release would find nothing to write.  After this the only grant B's read asks A for is f's.
#   2. A writes SIZE_KB of random bytes into f.  SYNC=0 (default): no sync, so nothing of the new size or extent
#      list is logged yet; B's request then makes A's release write the pages back (allocation, unwritten conversion
#      and the size update are logged at their ioend), force the log, and wait in its AIL drain while the core is
#      written home.  SYNC=1: dd conv=fsync first; mxfsaild then lands the core before the release (lapq_rce1c/t).
#   3. A arms dbg_relcore_eio_ino with f's number, after the write: the next copy-in of f's core is then the one the
#      release causes, by whichever flusher writes it (on 18 laps, lapq_rce1c/t, rce2c/t, rce3c/t, it was always
#      mxfsaild during the release's AIL drain, never the release's own landing loop), and that write fails at
#      submit as a device error does.  ARM=control also sets dbg_relcore_eio_dry=1: the same arm and take, the write
#      not failed; relcore_inject_dry_n shows f's core was copied in for a write after the arm (the control's
#      exposure).  An EXIT trap disarms both.
#   4. B at once reads f (md5sum on the path, so the lookup and grant are inside the timeout), with no cache drop:
#      the read asks A for f's grant and A's release runs; with ARM=fire the write of f's core fails.  B writes a kmsg mark when the read returns, so its order against B's own recovery
#      lines is read on one clock, and times the read.
#   5. Up to SETTLE_S (a deadline, not a count) the lap waits for A's outcome and B's recovery of A; a fire lap whose
#      injection did not fire stops waiting at once.  Then B drops caches and reads f again.
# Evidence: both nodes' kernel logs since the lap's mark, the knob/counter readings, B's two reads, in $OUT.
#
# RESULT (one line, then exit):
#   DEFECT    a read of B returned other bytes or another size with rc 0 (a short or old file under a whole name:
#             round 7's shape).  exit 1
#   VACUOUS   ARM=fire and the injection did not fire on a write of f's core (P-RELCORE-INJECT-SUBMIT absent or
#             relcore_inject_n 0), or it fired with the platter slot already current (behind=0), or outside a release
#             of f (P-RELCORE-INJECT-REL with neither bast_pending=1 nor relflush=1).  exit 3
#   STALL     no wrong byte, but a read of B failed (rc != 0, or no answer inside its bound) or read 1 took longer
#             than STALL_S (30 s, data/release_policy.json): a stability finding, not an integrity one.  exit 4
#   SAFE      ARM=fire, it fired behind the log, and both reads of B returned exactly A's synced bytes in time.  exit 0
#   CONTROL   ARM=control: nothing fired, the landing loop wrote f's core (relcore_inject_dry_n 1), and both reads
#             matched in time.  exit 0; a control whose landing loop never wrote f's core is VACUOUS.
#   ABORT     a precondition failed (pool, mount, module, knob refused).  exit 2
# The order field (read-before-recovery, recovery-before-read, read-no-recovery) is reported with every verdict:
# a matching read 1 that returned before B recovered A means B was granted f while A held it unlanded, which the
# code reading says cannot happen (the poisoned session refuses A's unlock), so it is flagged on the line.
#
# Env: STICKY (1: once the shot is taken every later write of that cluster fails too, a persistent write error,
#      until the lap disarms right after read 1; 0: one failed write, which an async writer's immediate resubmit
#      heals, lapq_rce4c/t), PRE_ARM_S (3: the wait between A's write and the arm, for the write's own metadata to
#      land first),
#      ARM (fire|control, default fire), SYNC (0|1, default 0), SIZE_KB (1024), READ_S (120), SETTLE_S (120),
#      STALL_S (30), MXFS_MNT (/mnt/shared).
# Budget: the I/O is ~1 MiB (native XFS: milliseconds).  The slow part is the failure: at most the peer-death
# detection, fence and replay of the failing node, measured 35 s detection on mpath (record
# D-SILENT-PEER-DEATH-TAKES-35S-TO-DETECT-SO-SURVIVORS-STALL-OVER-30S) plus a replay of one small slice, ~60 s, x2 =
# READ_S 120; the settle deadline the same.  Caller bound: ~30 s of setup + READ_S + SETTLE_S + READ_S (read 2,
# normally instant) + ~30 s of evidence; the queue line carries 420 s.  A read that runs out its bound is recorded
# (STALL), never retried.
set -u
LABEL=${1:?usage: tests/relcore_eio_grant.sh <label>}
ARM=${ARM:-fire}
case "$ARM" in fire|control) ;; *) echo "RESULT: ABORT label=$LABEL (ARM is fire or control)"; exit 2 ;; esac
SIZE_KB=${SIZE_KB:-1024}
READ_S=${READ_S:-120}
SETTLE_S=${SETTLE_S:-120}
STALL_S=${STALL_S:-30}
SYNC=${SYNC:-0}
STICKY=${STICKY:-1}
PRE_ARM_S=${PRE_ARM_S:-3}
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd); cd "$REPO" || exit 2
SSH=tools/mxfs_sshpass.sh
MNT=${MXFS_MNT:-/mnt/shared}
. "$(dirname "$0")/lib/rig.sh"
filt() { grep -av '^Unauthorized\|^Warning:\|^If you'; }
read -r A B rest <<< "$(echo "${MXFS_NODE_LIST:-}" | tr ',' ' ')"
[ -n "${A:-}" ] && [ -n "${B:-}" ] || { echo "RESULT: ABORT label=$LABEL (MXFS_NODE_LIST needs two nodes: '${MXFS_NODE_LIST:-}')"; exit 2; }
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_rce_$LABEL
mkdir -p "$OUT" || exit 2
P=/sys/module/mxfs/parameters
D="$MNT/.rce_$LABEL"
MARK="RCE-$LABEL-$$"
say() { echo "$(date -u +%FT%TZ) $*"; }
armed=0
disarm() { [ "$armed" = 1 ] && rs 15 "$A" "echo 0 > $P/dbg_relcore_eio_ino; echo 0 > $P/dbg_relcore_eio_dry; echo 0 > $P/dbg_relcore_eio_sticky" >/dev/null 2>&1; armed=0; }
trap disarm EXIT
# one bounded read of f on B: the lookup, the grant and the read all inside timeout; prints rc size md5 dt
bread() {
    rs $(($1 + 15)) "$B" "$2 s=\$(date +%s.%N); o=\$(timeout $1 md5sum $D/f 2>&1); rc=\$?; sz=\$(timeout 10 stat -c %s $D/f 2>/dev/null); e=\$(date +%s.%N); echo '$MARK $3-done' > /dev/kmsg; echo rc=\$rc size=\$sz md5=\${o:0:32} dt=\$(echo \"\$e - \$s\" | bc)"
}
field() { echo "$1" | grep -o "$2=[0-9a-f.]*" | cut -d= -f2; }
say "=== relcore_eio_grant label=$LABEL arm=$ARM A=$A B=$B size_kb=$SIZE_KB out=$OUT ==="
want=$(modinfo -F srcversion "${MXFS_KO:-mxfs.ko}" 2>/dev/null)
for n in $A $B; do
    nsv=$(rs 15 "$n" "cat /sys/module/mxfs/srcversion" | tr -dc 'A-F0-9')
    [ -n "$want" ] && [ "$nsv" = "$want" ] || { echo "RESULT: ABORT label=$LABEL ($n srcversion '$nsv' != '$want' of ${MXFS_KO:-mxfs.ko})"; exit 2; }
    m=$(rs 20 "$n" "mount | grep -q ' on $MNT type mxfs ' && timeout 10 ls $MNT/. >/dev/null && echo mounted")
    [ "$m" = "mounted" ] || { echo "RESULT: ABORT label=$LABEL ($n has no live mxfs mount at $MNT)"; exit 2; }
    rs 12 "$n" "echo '$MARK start' > /dev/kmsg" >/dev/null
done
say "module srcversion $want on $A and $B (${MXFS_KO:-tree mxfs.ko}, sha256 $(sha256sum "${MXFS_KO:-mxfs.ko}" 2>/dev/null | cut -c1-16))"
# 1. the file, then B settles the directory's and root's grants
rs 30 "$A" "rm -rf $D; mkdir -p $D && touch $D/f && sync -f $D && echo ok" | grep -q ok || { echo "RESULT: ABORT label=$LABEL (could not create $D/f on $A)"; exit 2; }
FINO=$(rs 15 "$A" "stat -c %i $D/f" | tr -dc '0-9')
DINO=$(rs 15 "$A" "stat -c %i $D" | tr -dc '0-9')
[ -n "$FINO" ] && [ -n "$DINO" ] || { echo "RESULT: ABORT label=$LABEL (no inode numbers: f='$FINO' dir='$DINO')"; exit 2; }
bs=$(rs 60 "$B" "timeout 40 ls $D >/dev/null && timeout 10 stat -c %s:%i $D/f")
[ "$bs" = "0:$FINO" ] || { echo "RESULT: ABORT label=$LABEL (B could not see $D/f before the write: '$bs')"; exit 2; }
say "B settled the directory: f size:ino=$bs"
# 2. A writes; the source's identity is read on A before B reads
conv=""; [ "$SYNC" = 1 ] && conv="conv=fsync"
src=$(rs 60 "$A" "dd if=/dev/urandom of=/tmp/rce_$LABEL.src bs=1k count=$SIZE_KB status=none && timeout 40 dd if=/tmp/rce_$LABEL.src of=$D/f bs=1M $conv status=none && echo \$(stat -c %s /tmp/rce_$LABEL.src) \$(md5sum < /tmp/rce_$LABEL.src | cut -c1-32)")
read -r SSZ SMD5 <<< "$src"
[ -n "${SMD5:-}" ] || { echo "RESULT: ABORT label=$LABEL (write on $A failed: '$src')"; exit 2; }
say "A wrote $SSZ bytes md5=$SMD5 (sync=$SYNC)"
# 3. the arm, after the write and after the write's own logged metadata (open's truncate, timestamps) has landed,
#    so the copy-in it takes is the one the release causes (lapq_rce4c/t armed at once and took xfsaild's push of
#    that metadata, outside any release, on all six fire laps)
sleep "$PRE_ARM_S"
TARGET=$FINO; DRY=0; [ "$ARM" = control ] && DRY=1
armed=1
kv=$(rs 15 "$A" "echo $DRY > $P/dbg_relcore_eio_dry && echo $STICKY > $P/dbg_relcore_eio_sticky && echo $TARGET > $P/dbg_relcore_eio_ino 2>&1; echo \$(cat $P/dbg_relcore_eio_dry 2>/dev/null || echo absent):\$(cat $P/dbg_relcore_eio_sticky 2>/dev/null || echo absent):\$(cat $P/dbg_relcore_eio_ino 2>/dev/null || echo absent)")
[ "$kv" = "$DRY:$STICKY:$TARGET" ] || { echo "RESULT: ABORT label=$LABEL ($A dry:sticky:ino='$kv', want $DRY:$STICKY:$TARGET: a module without -DMXFS_TEST_INJECT refuses it)"; exit 2; }
say "armed dbg_relcore_eio_ino=$TARGET dry=$DRY sticky=$STICKY on $A $PRE_ARM_S s after the write (file ino $FINO, dir ino $DINO)"
# 4. B reads at once, no cache drop
r1=$(bread "$READ_S" "" read1)
say "B read 1: ${r1:-no answer}"
R1RC=$(field "$r1" rc); R1SZ=$(field "$r1" size); R1MD5=$(field "$r1" md5); R1DT=$(field "$r1" dt)
# the write error ends when read 1 has its answer (or its bound): a sticky region left failing would hold A's
# release for the rest of the lap
sticky_n=$(rs 10 "$A" "cat $P/relcore_sticky_fail_n" | tr -dc '0-9')
disarm
say "disarmed after read 1 (sticky writes failed so far: ${sticky_n:-?})"
# 5. settle, on a deadline
fired_now() { rs 10 "$A" "cat $P/relcore_inject_n" | tr -dc '0-9'; }
# (a fire lap that did not fire stops waiting; the control never waits)
deadline=$(( $(date +%s) + SETTLE_S )); a=0; b=0
while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$ARM" = control ] && break
    [ "$(fired_now)" = 0 ] && { say "settle: the injection did not fire (relcore_inject_n 0 on $A): no wait"; break; }
    a=$(rs 10 "$A" "dmesg | sed -n '/$MARK start/,\$p' | grep -c 'P-RELCORE-WRITE-FAIL\|P136-DRAIN-RESCUE-FAIL\|hutting down filesystem'")
    b=$(rs 10 "$B" "dmesg | sed -n '/$MARK start/,\$p' | grep -c 'P163-RECOVERY-COMPLETE'")
    [ "${a:-0}" -gt 0 ] && [ "${b:-0}" -gt 0 ] && break
    sleep 1
done
say "settle: A write-fail lines=${a:-?}, B recovery-complete lines=${b:-?}, $(( SETTLE_S - (deadline - $(date +%s)) )) s"
r2=$(bread "$READ_S" "echo 3 > /proc/sys/vm/drop_caches;" read2)
say "B read 2: ${r2:-no answer}"
R2RC=$(field "$r2" rc); R2SZ=$(field "$r2" size); R2MD5=$(field "$r2" md5)
disarm
# evidence
for n in $A $B; do
    rs 60 "$n" "dmesg | sed -n '/$MARK start/,\$p'" > "$OUT/kmsg_$n.txt"
    rs 15 "$n" "cd $P && for c in relcore_inject_n relcore_inject_dry_n relcore_sticky_fail_n relcore_inject_missed_n relcore_fail_n relcore_fail_reg_n relcore_fail_wedged_n relcore_fail_unlocked_n relcore_fail_unlock_refused_n drain_rescue_fail_n drain_rescue_fail_shutdown icluster_syncfail_n icluster_syncfail_shutdown dbg_relcore_eio_ino; do printf '%s=%s ' \$c \$(cat \$c 2>/dev/null || echo none); done; echo; grep -c ' $MNT mxfs ' /proc/mounts" > "$OUT/counters_$n.txt"
    say "$n counters: $(head -1 "$OUT/counters_$n.txt") mounted=$(tail -1 "$OUT/counters_$n.txt")"
done
KA=$OUT/kmsg_$A.txt; KB=$OUT/kmsg_$B.txt
SUBMIT=$(grep -ac 'P-RELCORE-INJECT-SUBMIT' "$KA")
INJN=$(grep -o 'relcore_inject_n=[0-9]*' "$OUT/counters_$A.txt" | cut -d= -f2)
DRYN=$(grep -o 'relcore_inject_dry_n=[0-9]*' "$OUT/counters_$A.txt" | cut -d= -f2)
INJ=$(grep -a 'P-RELCORE-INJECT ino=' "$KA" | head -1)
BEHIND=$(echo "$INJ" | grep -o 'behind=[01]' | cut -d= -f2)
REL=$(grep -a 'P-RELCORE-INJECT-REL ino=' "$KA" | head -1)
# in a release of f: a release of f had begun on A (P70-BP ino=f ENTRY after the lap's mark) before the shot.  The
# INJECT-REL line's own bast_pending/relflush cannot say it: the BAST worker consumes bast_pending at the release's
# entry and RELFLUSH is set only after the AIL drain the shot lands in (lapq_rce5c lap 4: the shot 5 ms after
# P70-BP ENTRY with bast_pending=0 relflush=0).
INREL=0
l_shot=$(grep -an 'P-RELCORE-INJECT-REL ino=' "$KA" | head -1 | cut -d: -f1)
l_entry=$(grep -an "P70-BP ino=$FINO ENTRY" "$KA" | cut -d: -f1 | awk -v s="${l_shot:-0}" '$1 < s' | tail -1)
[ -n "$l_shot" ] && [ -n "$l_entry" ] && INREL=1
WRITER=$(echo "$REL" | grep -o 'comm=[^ ]*' | cut -d= -f2)
ASYNC=$(grep -a 'P-RELCORE-INJECT-SUBMIT' "$KA" | head -1 | grep -o 'async=[01]' | cut -d= -f2)
WFAIL=$(grep -ac 'P-RELCORE-WRITE-FAIL' "$KA")
UNLOCK=$(grep -a 'P-RELCORE-FAIL-UNLOCK' "$KA" | grep -o 'rc=-*[0-9]*' | head -1)
WEDGE=$(grep -ac 'P-INODE-WEDGE' "$KA")
ASHUT=$(grep -aic 'shutting down filesystem\|xfs_do_force_shutdown\|Filesystem has been shut down' "$KA")
RFAIL=$(grep -ac 'P136-DRAIN-RESCUE-FAIL' "$KA")
RFIX=$(grep -o 'drain_rescue_fail_shutdown=[0-9a-z]*' "$OUT/counters_$A.txt" | cut -d= -f2)
BREC=$(grep -ac 'P163-RECOVERY-COMPLETE' "$KB")
l_read=$(grep -an "$MARK read1-done" "$KB" | head -1 | cut -d: -f1)
l_rec=$(grep -an 'P163-RECOVERY-COMPLETE' "$KB" | head -1 | cut -d: -f1)
order=none
[ -n "$l_read" ] && [ -n "$l_rec" ] && { [ "$l_read" -lt "$l_rec" ] && order=read-before-recovery || order=recovery-before-read; }
[ -n "$l_read" ] && [ -z "$l_rec" ] && order=read-no-recovery
echo "$INJ" | cut -c1-420 | sed 's/^/  INJECT /'
grep -a 'P-RELCORE-WRITE-FAIL\|P-RELCORE-FAIL-UNLOCK\|P-INODE-WEDGE' "$KA" | head -4 | cut -c1-300 | sed "s/^/  A /"
grep -a 'P163-RECOVERY-COMPLETE' "$KB" | head -2 | cut -c1-250 | sed "s/^/  B /"
m1=0; [ "$R1RC" = 0 ] && [ "$R1SZ" = "$SSZ" ] && [ "$R1MD5" = "$SMD5" ] && m1=1
m2=0; [ "$R2RC" = 0 ] && [ "$R2SZ" = "$SSZ" ] && [ "$R2MD5" = "$SMD5" ] && m2=1
wrong=0
{ [ "$R1RC" = 0 ] && [ "$m1" = 0 ]; } && wrong=1
{ [ "$R2RC" = 0 ] && [ "$m2" = 0 ]; } && wrong=1
slow=0
[ -n "$R1DT" ] && [ "$(echo "$R1DT > $STALL_S" | bc)" = 1 ] && slow=1
flag=""
[ "$m1" = 1 ] && [ "$order" = read-before-recovery ] && [ "${SUBMIT:-0}" -gt 0 ] && flag=" UNEXPLAINED(read 1 matched before B recovered A while A's core write had failed)"
F="label=$LABEL arm=$ARM a=$A b=$B fino=$FINO target=$TARGET src_size=$SSZ src_md5=$SMD5 read1=[rc=${R1RC:-none} size=${R1SZ:-none} match=$m1 dt=${R1DT:-none}] read2=[rc=${R2RC:-none} size=${R2SZ:-none} match=$m2] fired=$SUBMIT inject_n=${INJN:-none} dry_n=${DRYN:-none} in_release=$INREL writer=${WRITER:-none} async=${ASYNC:-none} behind=${BEHIND:-none} wfail=$WFAIL unlock=${UNLOCK:-none} wedge=$WEDGE rescue_fail=$RFAIL rescue_fix=${RFIX:-none} a_shutdown=$ASHUT b_recovery_complete=$BREC order=$order out=$OUT$flag"
[ "$wrong" = 1 ] && { echo "RESULT: DEFECT $F"; exit 1; }
if [ "$ARM" = fire ] && { [ "${SUBMIT:-0}" = 0 ] || [ "${INJN:-0}" = 0 ] || [ "${BEHIND:-0}" != 1 ] || [ "$INREL" != 1 ]; }; then
    echo "RESULT: VACUOUS $F"; exit 3
fi
if [ "$ARM" = control ] && [ "${SUBMIT:-0}" != 0 ]; then echo "RESULT: ABORT $F (control arm fired)"; exit 2; fi
if [ "$ARM" = control ] && [ "${DRYN:-0}" != 1 ]; then echo "RESULT: VACUOUS $F (control: the landing loop never wrote f's core)"; exit 3; fi
if [ "$m1" != 1 ] || [ "$m2" != 1 ] || [ "$slow" = 1 ]; then echo "RESULT: STALL $F"; exit 4; fi
[ "$ARM" = control ] && { echo "RESULT: CONTROL $F"; exit 0; }
echo "RESULT: SAFE $F"; exit 0
