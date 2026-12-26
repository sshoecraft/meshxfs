#!/bin/bash
# dir_owed_sole_lap.sh -- one lap of D-SOLE-SURVIVOR-SKIPS-AN-OWED-DIRECTORY-RELOAD-AND-SERVES-THE-STALE-FORK
# (H-OWA1) on a prepared rig of two nodes (both mounted at /mnt/shared: `./run.sh <config> --group <g>
# prep_cluster` first).
#
# H-OWA1: a directory whose reload is owed on node A when its peer B leaves is then served to A's
# operations from the superseded fork, because the owed-reload gate (xfs/xfs_mxfs_ilock.c
# mxfs_ilock_dir_owed_admit) returns before reloading once A is single-node.  ARM sets dir_owed_sole on
# A: 1 runs the gate on a sole survivor as under multi-node membership (the fix), 0 keeps the exit as it
# was (the control).
#
# Where the superseded fork can reach an operation at all: a cached-PR request on a directory marked
# stale is refused by the fast path (mxfs_ilock_fast_path), and the slow path asks for the reload
# again; when that reload lands the fork is fresh whatever the gate does.  So the arms can differ only
# for an operation whose own reload bails after B has gone, and the injector stays armed across B's
# departure for exactly one probe (step 6).  dbg_dir_reload_bail_pct acts on multi-node mounts only,
# so A also sets dbg_dir_reload_bail_sole=1, which lets it act once A is alone: owa2's four laps ran
# without it, no reload bailed after B left, and every post-departure probe found b1 whatever the
# arm.  The lap reads dbg_dir_reload_bail_n around that probe (post_bails=), and grades GATED or
# FRESH only when the probe's reload did bail.
#
# The lap (A = the first node named, B the second):
#   1. on A: dir_owed_sole=ARM, dir_owed_reload_wait_ms=2000 (a refused lookup returns in 2 s, not 10),
#      dbg_dir_reload_bail_pct=0, dbg_dir_reload_bail_sole=1, read back; P-SOLE-SURVIVOR,
#      P-DIR-OWED-LANDED and MXFS-MEMBERSHIP printed (dynamic debug, logging only; the last is left
#      on, run.sh's prep reads it)
#   2. A makes D and 8 files in it and lists D: A's fork of D holds those 8 names; D's inode number
#   3. B creates K=64 files in D, one line each, and syncs: A's fork is now behind the platter
#   4. A looks up a name that does not exist in the mount's root, with the injector off: the root's
#      grant and fork are settled before anything bails.  (Without this, owa1's four laps put the owed
#      reload on the root, inode 128 -- B's lookups through the root took A's grant -- and the probe
#      never reached D.)
#   5. dbg_dir_reload_bail_pct=100 on A (every directory reload bails), then A stats b0: the acquire
#      learns D's fork is stale, the reload bails and records itself owed, and the gate's retries bail
#      too until its 2 s bound.  A's dir_owed_n must have moved, dir_owed_landed_n must not, and A's
#      kernel log since the lap's mark must name D's inode in P-DIR-OWED-UNLANDED and no other inode:
#      else ABORT stage=unexposed
#   6. B unmounts; A's latest MXFS-MEMBERSHIP beacon must read active_count=1 within 30 s; with the
#      injector still at 100, A stats b1 (the post-departure probe): D's reload bails again, and the
#      gate either holds the lookup (ARM=1: EIO at its bound, dir_owed_refused_n moves) or lets it
#      through (ARM=0: served from the owed fork, which lacks b1)
#   7. dbg_dir_reload_bail_pct=0 on A, so a reload asked for from now on can land
#   8. A stats each of B's K names, lists D, and reads two of B's files back
#   9. B mounts again (tests/remount_node.sh), then tests/fleet_offline_chk.sh: both unmount, a cold
#      tools/chk_mxfs -n from A, both mount again
#  10. A's knobs restored, its dynamic debug off; fault lines (BUG, Oops, hung task, corruption) from
#      both nodes' kernel logs since the lap's mark
#
#   RESULT: STALE  the post-departure probe answered ENOENT for a name on the platter, or step 8 found
#                  some of B's names missing or D listed fewer than K+8: A served the superseded fork
#                  (H-OWA1's prediction for ARM=0)
#   RESULT: GATED  the post-departure probe's reload bailed (post_bails >= 1), the probe failed EIO with
#                  dir_owed_refused_n moved across it, and step 8 found all K names, listed K+8 and
#                  read both files back (the fix's prediction)
#   RESULT: FRESH  the post-departure probe's reload bailed and the probe still found b1, and step 8 was
#                  complete: the owed fork was not served even with the reload bailing (falsifies the
#                  hypothesis when ARM=0)
#   RESULT: OTHER  anything else (the line says which step differed)
#   RESULT: ABORT  a precondition or a step's command failed (stage= says which)
# The line also carries both probes' answers, A's dir_owed_* counter deltas across each, the inodes the
# exposure step's owed lines named, the cold check's verdict (chk=), each remount's and fault_lines=.
#
# Usage: ARM=0|1 tests/dir_owed_sole_lap.sh <node-A> <node-B>
# Bound, derived: ~35 ssh calls at ~1 s, B's 64 creates (~1 s), two refused probes (2 s each by the
# knob above), B's clean unmount (1-5 s on the rig, tests/rig_depart_wall.sh), the membership wait
# (30 s at most), 64 stats (~1 s), the remount (85 s per tests/remount_node.sh try, ~5 s healthy) and
# the cold check (tests/fleet_offline_chk.sh: ~60 s typical, 335 s at every cap): ~2 min typical; a
# queue line bounds it at 480 s.
# Evidence: /mxfs/evidence/dir_owed_sole/<UTC stamp>_<label>/
# Exit: 0 GATED, 1 STALE, 2 ABORT, 3 OTHER, 4 FRESH.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
A=${1:?node A}
B=${2:?node B}
ARM=${ARM:?ARM=0 (control) or 1 (the fix)}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT stage=args ARM must be 0 or 1"; exit 2 ;; esac
K=64
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
DD=/sys/kernel/debug/dynamic_debug/control
T=$(printf '%04x' $((RANDOM & 0xffff)))
D=$MNT/owa$T
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
LABEL=${LABEL:-owa$ARM}
MARK="OWALAP-MARK-$STAMP-$T"
OUT="/mxfs/evidence/dir_owed_sole/${STAMP}_$LABEL"
mkdir -p "$OUT" || { echo "RESULT: ABORT stage=evidence no directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
counters() {  # A's owed-gate counters, 'n landed refused unlanded'
    on "$A" 20 "cat $P/dir_owed_n $P/dir_owed_landed_n $P/dir_owed_refused_n $P/dir_owed_unlanded_n 2>/dev/null | tr '\n' ' '"
}
classify() {  # a probe's output -> FOUND | ENOENT | EIO | OTHER
    if grep -q '^PRC=0$' <<<"$1"; then echo FOUND
    elif grep -q 'No such file' <<<"$1"; then echo ENOENT
    elif grep -q 'Input/output error' <<<"$1"; then echo EIO
    else echo OTHER
    fi
}
restored=0
restore() {
    [ "$restored" = 1 ] && return
    restored=1
    on "$A" 20 "echo 0 > $P/dbg_dir_reload_bail_pct; echo ${bsole0:-0} > $P/dbg_dir_reload_bail_sole; echo ${wait0:-10000} > $P/dir_owed_reload_wait_ms; echo ${sole0:-0} > $P/dir_owed_sole; for f in P-SOLE-SURVIVOR P-DIR-OWED-LANDED; do echo \"format \$f -p\" > $DD; done 2>/dev/null; true" > /dev/null
}
abort() { restore; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=$1 $2 evidence=$OUT"; exit 2; }

# 1. precondition and knobs
for h in "$A" "$B"; do
    [ "$(on "$h" 20 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || abort precondition "$h does not have one mxfs mount on $MNT"
done
dev=$(on "$A" 20 "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
k0=$(on "$A" 20 "cat $P/dir_owed_sole $P/dir_owed_reload_wait_ms $P/dbg_dir_reload_bail_pct $P/dir_owed_reload_gate $P/dbg_dir_reload_bail_sole 2>/dev/null | tr '\n' ' '")
read -r sole0 wait0 bail0 gate0 bsole0 <<<"$k0"
[ -n "${bsole0:-}" ] || abort precondition "A's module lacks dir_owed_sole, the owed-gate knobs or dbg_dir_reload_bail_sole (read '$k0', srcversion $(on "$A" 20 "cat /sys/module/mxfs/srcversion"))"
[ "$gate0" = 1 ] || abort precondition "dir_owed_reload_gate is $gate0 on A, not 1: the gate itself is off"
# MXFS-MEMBERSHIP (step 6's signal) is a dynamic-debug line too; run.sh's prep reads it, so it is
# turned on here and left on
on "$A" 20 "echo $ARM > $P/dir_owed_sole && echo 2000 > $P/dir_owed_reload_wait_ms && echo 0 > $P/dbg_dir_reload_bail_pct && echo 1 > $P/dbg_dir_reload_bail_sole && for f in P-SOLE-SURVIVOR P-DIR-OWED-LANDED MXFS-MEMBERSHIP; do echo \"format \$f +p\" > $DD; done" > /dev/null
kn=$(on "$A" 20 "cat $P/dir_owed_sole $P/dir_owed_reload_wait_ms $P/dbg_dir_reload_bail_pct $P/dbg_dir_reload_bail_sole | tr '\n' ' '")
[ "$kn" = "$ARM 2000 0 1 " ] || abort knobs "A read back '$kn'"
VA=$(on "$A" 20 "cat /sys/module/mxfs/srcversion")
VB=$(on "$B" 20 "cat /sys/module/mxfs/srcversion")
echo "OWA_DEV A=$A B=$B srcversion_a=$VA srcversion_b=$VB arm=$ARM dev=$dev dir=$D knobs_before=[sole=$sole0 wait_ms=$wait0 bail=$bail0 gate=$gate0]" | tee "$OUT/dev.txt"
for h in "$A" "$B"; do on "$h" 20 "echo '$MARK' > /dev/kmsg" > /dev/null; done

# 2. A's fork of D: 8 names
r=$(on "$A" 30 "mkdir $D && for i in 0 1 2 3 4 5 6 7; do echo a\$i > $D/a\$i || exit 1; done && sync -f $D && echo n=\$(ls $D | wc -l) ino=\$(stat -c %i $D)")
[ "$(sed -n 's/^n=\([0-9]*\).*/\1/p' <<<"$r")" = 8 ] || abort a-files "A's directory: '$r', not 8 names"
DINO=$(sed -n 's/.* ino=\([0-9]*\)$/\1/p' <<<"$r")
[ -n "$DINO" ] || abort a-files "no inode number for D in '$r'"
echo "D_INO=$DINO" >> "$OUT/dev.txt"

# 3. B's K creates
r=$(on "$B" 60 "for i in \$(seq 0 $((K - 1))); do echo b\$i > $D/b\$i || exit 1; done && sync -f $D && ls $D | wc -l")
[ "$r" = $((K + 8)) ] || abort b-files "B lists '$r' names in D, not $((K + 8))"

# 4. settle the root's grant and fork while nothing bails
warm=$(on "$A" 30 "stat $MNT/owa-none-$T 2>&1; echo PRC=\$?")
echo "$warm" > "$OUT/warm.txt"
[ "$(classify "$warm")" = ENOENT ] || abort warm "the root lookup of a missing name answered '$(tr '\n' ' ' <<<"$warm")'"

# 5. the owed reload, on D
c1=$(counters)
on "$A" 20 "echo 100 > $P/dbg_dir_reload_bail_pct" > /dev/null
probe=$(on "$A" 30 "stat -c %s $D/b0 2>&1; echo PRC=\$?")
echo "$probe" > "$OUT/probe.txt"
c2=$(counters)
read -r n1 l1 f1 u1 <<<"$c1"
read -r n2 l2 f2 u2 <<<"$c2"
[ -n "${u2:-}" ] || abort counters "A's counters read '$c1' / '$c2'"
probe_ans=$(tr '\n' ' ' <<<"$probe" | sed 's/  */ /g; s/ $//')
owed_inos=$(on "$A" 20 "dmesg | sed -n '/$MARK/,\$p' | grep -o 'P-DIR-OWED-UNLANDED ino=[0-9]*' | cut -d= -f2 | sort -u | tr '\n' ','")
owed_inos=${owed_inos%,}
if [ "$n2" -le "$n1" ] || [ "$l2" -gt "$l1" ] || [ "$owed_inos" != "$DINO" ]; then
    abort unexposed "the probe did not leave D's reload owed: dir_owed_n $n1->$n2 landed $l1->$l2, owed lines named inode(s) '${owed_inos:-none}', D is $DINO (probe: $probe_ans)"
fi

# 6. B leaves; the post-departure probe with the injector still armed
u=$(on "$B" 60 "timeout 50 umount $MNT; echo URC=\$?")
echo "$u" > "$OUT/umount_b.txt"
grep -q '^URC=0$' <<<"$u" || abort depart "B's umount: $(tr '\n' ' ' <<<"$u")"
ac=""
s=$SECONDS
while [ $((SECONDS - s)) -lt 30 ]; do
    ac=$(on "$A" 20 "dmesg | awk '/$MARK/{f=1} f && /MXFS-MEMBERSHIP/{m=\$0} END{print m}' | grep -oE 'active_count=[0-9]+' | cut -d= -f2")
    [ "$ac" = 1 ] && break
    sleep 1
done
[ "$ac" = 1 ] || abort alone "A's membership beacon after B's unmount reads active_count='${ac:-none}' after 30 s"
alone_s=$((SECONDS - s))
c5=$(counters)
pb5=$(on "$A" 20 "cat $P/dbg_dir_reload_bail_n")
post=$(on "$A" 30 "stat -c %s $D/b1 2>&1; echo PRC=\$?")
echo "$post" > "$OUT/post.txt"
pb6=$(on "$A" 20 "cat $P/dbg_dir_reload_bail_n")
c6=$(counters)
post_bails=$(( ${pb6:-0} - ${pb5:-0} ))
read -r n5 l5 f5 u5 <<<"$c5"
read -r n6 l6 f6 u6 <<<"$c6"
post_ans=$(tr '\n' ' ' <<<"$post" | sed 's/  */ /g; s/ $//')
post_class=$(classify "$post")

# 7. reloads can land from now on
on "$A" 20 "echo 0 > $P/dbg_dir_reload_bail_pct" > /dev/null

# 8. what A serves
c3=$(counters)
look=$(on "$A" 60 "f=0; e=0; o=0; for i in \$(seq 0 $((K - 1))); do if stat -c %s $D/b\$i > /dev/null 2> /tmp/owa.err; then f=\$((f + 1)); elif grep -q 'No such file' /tmp/owa.err; then e=\$((e + 1)); else o=\$((o + 1)); fi; done; echo found=\$f enoent=\$e other=\$o listed=\$(ls $D | wc -l) read0=\$(cat $D/b0 2>/dev/null) read63=\$(cat $D/b$((K - 1)) 2>/dev/null)")
echo "$look" > "$OUT/look.txt"
c4=$(counters)
read -r n3 l3 f3 u3 <<<"$c3"
read -r n4 l4 f4 u4 <<<"$c4"
found=$(sed -n 's/.*found=\([0-9]*\).*/\1/p' <<<"$look")
enoent=$(sed -n 's/.*enoent=\([0-9]*\).*/\1/p' <<<"$look")
other=$(sed -n 's/.*other=\([0-9]*\).*/\1/p' <<<"$look")
listed=$(sed -n 's/.*listed=\([0-9]*\).*/\1/p' <<<"$look")
read0=$(sed -n 's/.*read0=\([^ ]*\).*/\1/p' <<<"$look")
read63=$(sed -n 's/.*read63=\([^ ]*\).*/\1/p' <<<"$look")
sole_line=$(on "$A" 20 "dmesg | sed -n '/$MARK/,\$p' | grep -c 'P-SOLE-SURVIVOR'")

# 9. B back, then the cold check
rb=FAIL
for i in 1 2 3 4 5 6; do
    MXFS_DEV=$dev MXFS_NODE_LIST="$A,$B" "$REPO/tests/remount_node.sh" "owa$T" "$B" > "$OUT/remount_b_$i.txt" 2>&1
    grep -q '^RESULT: PASS' "$OUT/remount_b_$i.txt" && { rb="PASS(try $i)"; break; }
    sleep 5
done
restore
chk="not-run"
if [ "$rb" != FAIL ]; then
    "$REPO/tests/fleet_offline_chk.sh" "$A" "$B" "owa$T" > "$OUT/offline_chk.txt" 2>&1
    chk=$(grep -a '^RESULT:' "$OUT/offline_chk.txt" | tail -1 | awk '{print $2}')
fi

# 10. faults
for h in "$A" "$B"; do
    on "$h" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$h.txt"
done
faults=$(cat "$OUT/dmesg_$A.txt" "$OUT/dmesg_$B.txt" | grep -acE 'BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory|stack guard page|XFS_DABUF_MAP_HOLE_OK|xfs_do_force_shutdown')

line="d_ino=$DINO probe=[$probe_ans] owed_probe=[n=$n1->$n2 landed=$l1->$l2 refused=$f1->$f2 unlanded=$u1->$u2] owed_inos=$owed_inos alone_after_s=$alone_s post=$post_class post_bails=$post_bails post_probe=[$post_ans] owed_post=[n=$n5->$n6 landed=$l5->$l6 refused=$f5->$f6 unlanded=$u5->$u6] sole_survivor_lines=$sole_line after=[found=${found:-?} enoent=${enoent:-?} other=${other:-?} listed=${listed:-?}/$((K + 8)) read0=${read0:-none} read63=${read63:-none}] owed_after=[n=$n3->$n4 landed=$l3->$l4 refused=$f3->$f4 unlanded=$u3->$u4] remount_b=$rb chk=${chk:-none} fault_lines=$faults"
echo "OWA_LAP arm=$ARM $line" | tee "$OUT/lap.txt"
complete=0
if [ "${found:-0}" = "$K" ] && [ "${listed:-0}" = $((K + 8)) ] && [ "$read0" = b0 ] && [ "$read63" = "b$((K - 1))" ]; then
    complete=1
fi
if [ "$post_class" = ENOENT ] || [ "${enoent:-0}" -gt 0 ] || { [ -n "$listed" ] && [ "$listed" -lt $((K + 8)) ]; }; then
    verdict=STALE; rc=1
elif [ "$post_bails" -ge 1 ] && [ "$post_class" = EIO ] && [ "${f6:-0}" -gt "${f5:-0}" ] && [ "$complete" = 1 ]; then
    verdict=GATED; rc=0
elif [ "$post_bails" -ge 1 ] && [ "$post_class" = FOUND ] && [ "$complete" = 1 ]; then
    verdict=FRESH; rc=4
else
    verdict=OTHER; rc=3
fi
echo "RESULT: $verdict label=$LABEL arm=$ARM srcversion=$VA $line evidence=$OUT"
exit "$rc"
