#!/bin/bash
# sole_survivor_steps_lap.sh -- one lap for the steps a sole survivor used to skip (the D-SOLE-SURVIVOR-*
# records) on a prepared rig of two nodes (both mounted at /mnt/shared: `./run.sh <config> --pool
# prep_cluster` first).
#
# A sole survivor is a node that had a peer and is alone now.  Every step keyed on "single-node now"
# switched off at the peer's departure although what the survivor cached, queued or kept while it had a
# peer was still there.  ARM sets sole_survivor_multi on A before the peer leaves: 1 (the module's
# default) keeps a mount that has had a peer on the multi-node arms; 0 is the control, alone now answers
# single-node as before.
#
# The lap (A = the survivor, the first node named; B = the peer that departs):
#   1. on A: sole_survivor_multi=ARM, sole_survivor_count=1, read back; the three counters read
#      (sole_survivor_multi_n, sole_survivor_ran_n, sole_survivor_skipped_n); MXFS-MEMBERSHIP printed
#   2. A makes directories D1 and D2 with NA files each and a tree TA (4 subdirectories x NT files),
#      lists all of them with stat (names, dentries and directory blocks cached on A), and looks up one
#      absent name in D1 and D2 (a cached negative dentry for step 6's create)
#   3. B, in D1 and D2: creates NB files, removes A's first NR files, syncs.  B, in TA: removes every
#      file whose index is 0 mod 4, creates NT/2 new files per subdirectory, renames every file whose
#      index is 1 mod 4, syncs.  B lists everything (the truth before B leaves) and makes its own tree TB
#   4. A stats the directory D2 itself (not a name in it): one acquire of D2's lock after B's changes,
#      while B is still a member.  D1 and TA are not touched by A between B's changes and B's departure
#   5. B unmounts cleanly; A's membership beacon must read active_count=1 within 30 s
#   6. A, alone, with no lookup or listing first: in D1 and D2 removes its last file, renames its
#      second-last, and creates the name whose negative dentry it cached; in TA removes every file
#      whose index is 2 mod 4 and creates NT/4 new files per subdirectory; removes B's tree TB whole;
#      truncates and rewrites two of B's files; syncs
#   7. A lists everything (A's view).  B mounts again (cold: it reads the platter) and lists everything
#      (the platter's view).  Expected names are computed from steps 2, 3 and 6.
#   8. tests/fleet_offline_chk.sh: both unmount, a cold tools/chk_mxfs -n, both mount again
#   9. A's knobs restored; fault lines from both nodes' kernel logs since the lap's mark
#
#   RESULT: LOST   the platter's view lacks a name that must exist or holds one that must not (a dirent
#                  B committed was dropped, or one it removed came back), or a file's content differs
#   RESULT: STALE  the platter is as expected but A's own view of it is not
#   RESULT: CLEAN  both views equal the expected set, both rewritten files read back, chk clean, no
#                  fault line
#   RESULT: OTHER  anything else (the line says what)
#   RESULT: ABORT  a precondition or a step's command failed (stage= says which)
# The line carries, per directory group, missing= and extra= counts for the platter's and A's view, the
# three counters' deltas on A across steps 6-7 (multi_n, and ran=/skipped= as site:count lists), the
# cold check's verdict and fault_lines=.
#
#
# SSS_MORE=1 adds the objects the lap above does not have (unset or 0: the lap above, unchanged).  Its
# flat directories stay in block format and its files are one extent each, so the leaf, node and
# extent-tree steps of a directory were never reached.  The added objects, same pattern:
#   2+. A makes E1 and E2 with NE files each, created alternately (one file in E1, one in E2, each with
#       content) under PADW+1-character names, so the two directories' blocks and the files' data
#       blocks interleave on the platter: 15 entries fill a 4096-byte directory block at a 240-character
#       name, NE=540 is 36 data blocks (node format starts past ~496 entries) and more than the 21
#       extents a 512-byte inode holds inline (extent-tree format); L1 with NL such files (leaf format:
#       more than one data block, one leaf block).  A lists them with stat and looks up one absent name.
#   3+. B, alternately in E1 and E2: NEB more files; in L1: NLB more; removes A's first NR files in each;
#       makes HB with 8 files and prints their file handles (tests/handle_take.py); syncs.
#   4+. A stats E2 itself (as D2), and makes PV, a directory of NP files B never sees (made after B's
#       last listing): a directory whose in-core generation is still 0.  E1 and L1 are not touched by A.
#   5+. a second kernel-log mark on both nodes just before B unmounts (the longer lap can wrap the ring).
#   6+. A, alone, with no lookup or listing first: in E1 and E2 removes its last file, renames its
#       second-last, creates the name whose negative dentry it cached, looks up a name that never
#       existed and creates NG more long-named files (the directory grows by a block); the same without
#       the growth in L1; lists PV and creates in it; syncs.  Then A opens HB's eight files by handle
#       (tests/handle_reopen.py open): A has never looked HB up, so each is an untrusted cache miss.
#   7+. after A's view: A drops its dentry and inode caches (inodes leave through reclaim holding their
#       grants) and stays idle until the log worker has covered the log once (the superblock is logged
#       and written), at most 65 s: two 30 s periods of the worker and one 5 s poll.
# The line then also carries more=1, the idle wait, the handle opens and how many marks A's log holds.
#
# Usage: ARM=0|1 [SSS_MORE=1] tests/sole_survivor_steps_lap.sh [<node-A> <node-B>]
#   (no nodes named: the first two of MXFS_POOL_NODES, as a lap queue with '#@pool 2' hands them over)
# Bound, derived: ~40 ssh calls at ~1 s; creates and removes of a few hundred small files a step (1-5 s
# each on the rig); B's clean unmount (1-5 s); the membership wait (30 s at most); B's remount (85 s
# per tests/remount_node.sh try, ~5 s healthy); the cold check (tests/fleet_offline_chk.sh: ~60 s
# typical, 335 s at every cap): ~3 min typical; a queue line bounds it at 540 s.
# Bound with SSS_MORE=1, derived from lapq_ssm1's laps (44 and 47 s each; steps 2-3 were 616 file
# operations in 8 s = 77/s with two nodes, step 6 was 171 in 4 s = 42/s alone; a listing of 369 names
# with their hashes took 3 s = 8.1 ms a name) with long-named operations allowed a quarter of those
# rates (19 a second with two nodes, 10.7 alone): A's 1125 creates in E1, E2 and L1 59 s, B's 350
# operations 19 s, A's 40 creates in PV 3 s, A's 54 alone 6 s, twelve more ssh calls at ~1 s, the idle
# wait 65 s, three listings of 1906 names 16 s each instead of 3 (39 s): 540 + 203 = 743 s.  The three
# long steps' own timeouts are those walls plus the 8 s (two nodes) or 4 s (alone) the measured steps
# took whole: 67, 27 and 10 s.
# Evidence: /mxfs/evidence/sole_survivor_steps/<UTC stamp>_<label>/
# Exit: 0 CLEAN, 1 LOST, 2 ABORT, 3 OTHER, 4 STALE.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
if [ "$#" -ge 2 ]; then
    A=$1
    B=$2
else  # inside a lap queue that holds its VMs with '#@pool 2'
    IFS=, read -r A B rest <<<"${MXFS_POOL_NODES:-}"
fi
[ -n "${A:-}" ] && [ -n "${B:-}" ] || { echo "RESULT: ABORT stage=args two nodes are needed: name them, or run from a lap queue with '#@pool 2'"; exit 2; }
ARM=${ARM:?ARM=0 (control) or 1 (a sole survivor stays on the multi-node arms)}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT stage=args ARM must be 0 or 1"; exit 2 ;; esac
NA=${NA:-16}     # A's files per flat directory
NB=${NB:-64}     # B's files per flat directory
NR=${NR:-4}      # A's files B removes per flat directory
NT=${NT:-48}     # files per subdirectory of the tree (a multiple of 4)
MORE=${SSS_MORE:-0}  # 1 = also the node, leaf, extent-tree, private-directory, handle, reclaim and idle steps
case "$MORE" in 0|1) ;; *) echo "RESULT: ABORT stage=args SSS_MORE must be 0 or 1"; exit 2 ;; esac
NE=${NE:-540}    # SSS_MORE: A's files in each of E1 and E2
NEB=${NEB:-150}  # SSS_MORE: B's files in each of E1 and E2
NL=${NL:-45}     # SSS_MORE: A's files in L1
NLB=${NLB:-30}   # SSS_MORE: B's files in L1
NP=${NP:-40}     # SSS_MORE: A's files in PV
NG=${NG:-20}     # SSS_MORE: files A adds alone to each of E1 and E2
PADW=239         # SSS_MORE: a long name is one letter and PADW zero-padded digits
NPY=/src/mxfs/tests  # the tree's tests/ as the nodes see it
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
DD=/sys/kernel/debug/dynamic_debug/control
T=$(printf '%04x' $((RANDOM & 0xffff)))
R=$MNT/sss$T
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
LABEL=${LABEL:-sss$ARM}
MARK="SSSLAP-MARK-$STAMP-$T"
OUT="/mxfs/evidence/sole_survivor_steps/${STAMP}_$LABEL"
mkdir -p "$OUT" || { echo "RESULT: ABORT stage=evidence no directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
view() {  # <host> <file>: every name under R with its type and, for a regular file, its content hash
    on "$1" 90 "cd $R && find . -mindepth 1 \\( -type d -printf 'd %p\\n' \\) -o \\( -type f -printf 'f %p ' -exec sh -c 'md5sum < \"\$1\" | cut -c1-32' x {} \\; \\) | sort" > "$2"
}
counters() {  # <file>: A's three sole-survivor counters, one per line
    on "$A" 20 "cat $P/sole_survivor_multi_n; cat $P/sole_survivor_ran_n; cat $P/sole_survivor_skipped_n" > "$1"
}
restored=0
restore() {
    [ "$restored" = 1 ] && return
    restored=1
    on "$A" 20 "echo ${multi0:-1} > $P/sole_survivor_multi; echo ${count0:-0} > $P/sole_survivor_count; true" > /dev/null
}
abort() { restore; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=$1 $2 evidence=$OUT"; exit 2; }

# 1. precondition and knobs
for h in "$A" "$B"; do
    [ "$(on "$h" 20 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || abort precondition "$h does not have one mxfs mount on $MNT"
done
dev=$(on "$A" 20 "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
k0=$(on "$A" 20 "cat $P/sole_survivor_multi $P/sole_survivor_count 2>/dev/null | tr '\n' ' '")
read -r multi0 count0 <<<"$k0"
[ -n "${count0:-}" ] || abort precondition "A's module lacks sole_survivor_multi or sole_survivor_count (read '$k0', srcversion $(on "$A" 20 "cat /sys/module/mxfs/srcversion"))"
on "$A" 20 "echo $ARM > $P/sole_survivor_multi && echo 1 > $P/sole_survivor_count && echo 'format MXFS-MEMBERSHIP +p' > $DD" > /dev/null
kn=$(on "$A" 20 "cat $P/sole_survivor_multi $P/sole_survivor_count | tr '\n' ' '")
[ "$kn" = "$ARM 1 " ] || abort knobs "A read back '$kn'"
VA=$(on "$A" 20 "cat /sys/module/mxfs/srcversion")
VB=$(on "$B" 20 "cat /sys/module/mxfs/srcversion")
echo "SSS_DEV A=$A B=$B srcversion_a=$VA srcversion_b=$VB arm=$ARM dev=$dev root=$R knobs_before=[multi=$multi0 count=$count0] na=$NA nb=$NB nr=$NR nt=$NT" | tee "$OUT/dev.txt"
[ "$MORE" = 1 ] && echo "SSS_MORE ne=$NE neb=$NEB nl=$NL nlb=$NLB np=$NP ng=$NG padw=$PADW" | tee -a "$OUT/dev.txt"
for h in "$A" "$B"; do on "$h" 20 "echo '$MARK' > /dev/kmsg" > /dev/null; done

# 2. A's directories, cached on A
on "$A" 90 "mkdir -p $R/d1 $R/d2 $R/ta/s0 $R/ta/s1 $R/ta/s2 $R/ta/s3 || exit 1
for d in d1 d2; do for i in \$(seq 0 $((NA - 1))); do echo \$d-a\$i > $R/\$d/a\$i || exit 1; done; done
for s in 0 1 2 3; do for i in \$(seq 0 $((NT - 1))); do echo ta-\$s-\$i > $R/ta/s\$s/t\$i || exit 1; done; done
sync -f $R && find $R -mindepth 1 | xargs stat -c %n > /dev/null && stat $R/d1/c0 $R/d2/c0 > /dev/null 2>&1; true" > /dev/null \
    || abort a-files "A could not make its directories"
n=$(on "$A" 30 "find $R -mindepth 1 -type f | wc -l")
[ "$n" = $((2 * NA + 4 * NT)) ] || abort a-files "A lists '$n' files, not $((2 * NA + 4 * NT))"
if [ "$MORE" = 1 ]; then  # 2+. E1 and E2 grown alternately, and L1
    on "$A" 67 "mkdir -p $R/e1 $R/e2 $R/l1 || exit 1
i=0; while [ \$i -lt $NE ]; do n=\$(printf 'a%0${PADW}d' \$i); echo e1-a\$i > $R/e1/\$n || exit 1; echo e2-a\$i > $R/e2/\$n || exit 1; i=\$((i + 1)); done
i=0; while [ \$i -lt $NL ]; do echo l1-a\$i > $R/l1/\$(printf 'a%0${PADW}d' \$i) || exit 1; i=\$((i + 1)); done
sync -f $R && find $R/e1 $R/e2 $R/l1 -mindepth 1 | xargs stat -c %n > /dev/null && stat $R/e1/c0 $R/e2/c0 $R/l1/c0 > /dev/null 2>&1; true" > /dev/null \
        || abort a-more "A could not make e1, e2 and l1"
    n=$(on "$A" 30 "find $R/e1 $R/e2 $R/l1 -mindepth 1 -type f | wc -l")
    [ "$n" = $((2 * NE + NL)) ] || abort a-more "A lists '$n' files in e1, e2 and l1, not $((2 * NE + NL))"
fi

# 3. B's changes, and the truth before B leaves
on "$B" 120 "for d in d1 d2; do
  for i in \$(seq 0 $((NB - 1))); do echo \$d-b\$i > $R/\$d/b\$i || exit 1; done
  for i in \$(seq 0 $((NR - 1))); do rm $R/\$d/a\$i || exit 1; done
done
for s in 0 1 2 3; do
  for i in \$(seq 0 $((NT - 1))); do
    case \$((i % 4)) in 0) rm $R/ta/s\$s/t\$i || exit 1 ;; 1) mv $R/ta/s\$s/t\$i $R/ta/s\$s/r\$i || exit 1 ;; esac
  done
  for i in \$(seq 0 $((NT / 2 - 1))); do echo tb-\$s-\$i > $R/ta/s\$s/n\$i || exit 1; done
done
mkdir -p $R/tb/x $R/tb/y && for i in \$(seq 0 31); do echo tb\$i > $R/tb/x/f\$i && echo tb\$i > $R/tb/y/f\$i || exit 1; done
sync -f $R" > /dev/null || abort b-files "B's changes failed"
hbh=""
if [ "$MORE" = 1 ]; then  # 3+. B grows E1, E2 and L1, removes A's first files there, makes HB
    on "$B" 27 "mkdir -p $R/hb || exit 1
i=0; while [ \$i -lt $NEB ]; do n=\$(printf 'b%0${PADW}d' \$i); echo e1-b\$i > $R/e1/\$n || exit 1; echo e2-b\$i > $R/e2/\$n || exit 1; i=\$((i + 1)); done
i=0; while [ \$i -lt $NLB ]; do echo l1-b\$i > $R/l1/\$(printf 'b%0${PADW}d' \$i) || exit 1; i=\$((i + 1)); done
for d in e1 e2 l1; do i=0; while [ \$i -lt $NR ]; do rm $R/\$d/\$(printf 'a%0${PADW}d' \$i) || exit 1; i=\$((i + 1)); done; done
for i in 0 1 2 3 4 5 6 7; do echo hb-\$i > $R/hb/h\$i || exit 1; done
sync -f $R" > /dev/null || abort b-more "B's changes in e1, e2, l1 and hb failed"
    hbh=$(on "$B" 20 "python3 $NPY/handle_take.py - $R/hb/h0 $R/hb/h1 $R/hb/h2 $R/hb/h3 $R/hb/h4 $R/hb/h5 $R/hb/h6 $R/hb/h7")
    echo "$hbh" > "$OUT/handles_b.txt"
    [ "$(grep -cE '^[0-9]+ [0-9a-f]+$' <<<"$hbh")" = 8 ] && [ "$(wc -l <<<"$hbh")" = 8 ] \
        || abort b-more "B printed '$(tr '\n' ' ' <<<"$hbh" | cut -c1-200)', not eight file handles"
    on "$B" 20 "stat -c '%n size=%s blocks=%b' $R/e1 $R/e2 $R/l1" > "$OUT/dirs_b.txt"
fi
view "$B" "$OUT/truth_b.txt"
[ -s "$OUT/truth_b.txt" ] || abort b-files "B's listing is empty"

# 4. one acquire of D2 by A after B's changes, while B is a member
on "$A" 20 "stat -c %i $R/d2" > /dev/null || abort a-stat "A could not stat d2"
if [ "$MORE" = 1 ]; then  # 4+. the same for E2, and PV, which B never sees; 5+. the second mark
    on "$A" 20 "stat -c %i $R/e2 > /dev/null && mkdir $R/pv || exit 1
for i in \$(seq 0 $((NP - 1))); do echo pv-\$i > $R/pv/p\$i || exit 1; done
sync -f $R" > /dev/null || abort a-more "A could not stat e2 and make pv"
    for h in "$A" "$B"; do on "$h" 20 "echo '$MARK-B' > /dev/kmsg" > /dev/null; done
fi

# 5. B leaves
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
counters "$OUT/counters_before.txt"

# 6. A, alone, through what it cached
ops=$(on "$A" 120 "e=0
for d in d1 d2; do
  rm $R/\$d/a$((NA - 1)) || e=\$((e + 1))
  mv $R/\$d/a$((NA - 2)) $R/\$d/m$((NA - 2)) || e=\$((e + 1))
  echo \$d-c0 > $R/\$d/c0 || e=\$((e + 1))
done
for s in 0 1 2 3; do
  for i in \$(seq 0 $((NT - 1))); do [ \$((i % 4)) = 2 ] && { rm $R/ta/s\$s/t\$i || e=\$((e + 1)); }; done
  for i in \$(seq 0 $((NT / 4 - 1))); do echo ta2-\$s-\$i > $R/ta/s\$s/q\$i || e=\$((e + 1)); done
done
rm -rf $R/tb || e=\$((e + 1))
echo rewritten-d1 > $R/d1/b0 || e=\$((e + 1))
echo rewritten-ta > $R/ta/s0/n0 || e=\$((e + 1))
sync -f $R || e=\$((e + 1))
echo OPS_ERRS=\$e" 2> "$OUT/ops_err.txt")
echo "$ops" > "$OUT/ops.txt"
ops_errs=$(sed -n 's/^OPS_ERRS=//p' <<<"$ops")
more_note=""
if [ "$MORE" = 1 ]; then  # 6+. the same through E1, E2, L1 and PV, then HB's files by handle
    ops2=$(on "$A" 10 "e=0
for d in e1 e2; do
  rm $R/\$d/\$(printf 'a%0${PADW}d' $((NE - 1))) || e=\$((e + 1))
  mv $R/\$d/\$(printf 'a%0${PADW}d' $((NE - 2))) $R/\$d/m$((NE - 2)) || e=\$((e + 1))
  echo \$d-c0 > $R/\$d/c0 || e=\$((e + 1))
  stat $R/\$d/z0 > /dev/null 2>&1 && e=\$((e + 1))
  i=0; while [ \$i -lt $NG ]; do echo \$d-g\$i > $R/\$d/\$(printf 'g%0${PADW}d' \$i) || e=\$((e + 1)); i=\$((i + 1)); done
done
rm $R/l1/\$(printf 'a%0${PADW}d' $((NL - 1))) || e=\$((e + 1))
mv $R/l1/\$(printf 'a%0${PADW}d' $((NL - 2))) $R/l1/m$((NL - 2)) || e=\$((e + 1))
echo l1-c0 > $R/l1/c0 || e=\$((e + 1))
stat $R/l1/z0 > /dev/null 2>&1 && e=\$((e + 1))
ls $R/pv > /dev/null || e=\$((e + 1))
echo pv-c0 > $R/pv/c0 || e=\$((e + 1))
sync -f $R || e=\$((e + 1))
echo OPS2_ERRS=\$e" 2> "$OUT/ops2_err.txt")
    echo "$ops2" > "$OUT/ops2.txt"
    ops2_errs=$(sed -n 's/^OPS2_ERRS=//p' <<<"$ops2")
    hq=$(sed "s/.*/'&'/" <<<"$hbh" | tr '\n' ' ')
    hop=$(on "$A" 20 "printf '%s\n' $hq > /tmp/sssh$T && python3 $NPY/handle_reopen.py open $MNT /tmp/sssh$T")
    echo "$hop" > "$OUT/handle_open.txt"
    hop=$(grep -a '^HANDLE-OPEN ' <<<"$hop" | tail -1)
    h_tried=$(grep -oE 'tried=[0-9]+' <<<"$hop" | cut -d= -f2)
    h_ok=$(grep -oE ' ok=[0-9]+' <<<"$hop" | cut -d= -f2)
    if [ -n "${ops_errs:-}" ] && [ -n "${ops2_errs:-}" ] && [ "${h_tried:-0}" = 8 ] && [ -n "${h_ok:-}" ]; then
        ops_errs=$((ops_errs + ops2_errs + h_tried - h_ok))
    else
        ops_errs=""
    fi
    more_note=" more=1 ops2_errs=${ops2_errs:-?} handle_open=[${hop#HANDLE-OPEN }]"
fi

# 7. A's view, then the platter's (B mounts cold)
view "$A" "$OUT/view_a.txt"
if [ "$MORE" = 1 ]; then  # 7+. A's inodes leave through reclaim; A idle until the log is covered once
    cover() { on "$A" 20 "cat $P/sole_survivor_ran_n $P/sole_survivor_skipped_n | awk -F, '{s += \$59} END {print s + 0}'"; }
    cov0=$(cover)
    on "$A" 20 "sync -f $R; echo 3 > /proc/sys/vm/drop_caches" > /dev/null
    s2=$SECONDS
    cover_seen=0
    while [ $((SECONDS - s2)) -lt 65 ]; do
        cov1=$(cover)
        # ten seconds first: two periods of the 5 s reclaim worker
        if [ $((SECONDS - s2)) -ge 10 ] && [ -n "$cov1" ] && [ "$cov1" != "$cov0" ]; then cover_seen=1; break; fi
        sleep 5
    done
    more_note="$more_note idle_s=$((SECONDS - s2)) cover_seen=$cover_seen"
fi
counters "$OUT/counters_after.txt"
rb=FAIL
for i in 1 2 3 4 5 6; do
    MXFS_DEV=$dev MXFS_NODE_LIST="$A,$B" "$REPO/tests/remount_node.sh" "sss$T" "$B" > "$OUT/remount_b_$i.txt" 2>&1
    grep -q '^RESULT: PASS' "$OUT/remount_b_$i.txt" && { rb="PASS(try $i)"; break; }
    sleep 5
done
[ "$rb" != FAIL ] && view "$B" "$OUT/view_b.txt"
restore

# the expected set, from steps 2, 3 and 6
python3 - "$NA" "$NB" "$NR" "$NT" "$MORE" "$NE" "$NEB" "$NL" "$NLB" "$NP" "$NG" "$PADW" > "$OUT/expected.txt" <<'EOF'
import hashlib, sys
na, nb, nr, nt = map(int, sys.argv[1:5])
more, ne, neb, nl, nlb, npv, ng, padw = map(int, sys.argv[5:13])
h = lambda s: hashlib.md5((s + "\n").encode()).hexdigest()
out = []
for d in ("d1", "d2"):
    out.append(f"d ./{d}")
    for i in range(nr, na - 2):
        out.append(f"f ./{d}/a{i} {h(f'{d}-a{i}')}")
    out.append(f"f ./{d}/m{na - 2} {h(f'{d}-a{na - 2}')}")
    out.append(f"f ./{d}/c0 {h(f'{d}-c0')}")
    for i in range(nb):
        body = "rewritten-d1" if (d == "d1" and i == 0) else f"{d}-b{i}"
        out.append(f"f ./{d}/b{i} {h(body)}")
out.append("d ./ta")
for s in range(4):
    out.append(f"d ./ta/s{s}")
    for i in range(nt):
        if i % 4 == 1:
            out.append(f"f ./ta/s{s}/r{i} {h(f'ta-{s}-{i}')}")
        elif i % 4 == 3:
            out.append(f"f ./ta/s{s}/t{i} {h(f'ta-{s}-{i}')}")
    for i in range(nt // 2):
        body = "rewritten-ta" if (s == 0 and i == 0) else f"tb-{s}-{i}"
        out.append(f"f ./ta/s{s}/n{i} {h(body)}")
    for i in range(nt // 4):
        out.append(f"f ./ta/s{s}/q{i} {h(f'ta2-{s}-{i}')}")
if more:  # steps 2+, 3+, 4+ and 6+
    long = lambda t, i: f"{t}{i:0{padw}d}"
    for d, n_a, n_b, n_g in (("e1", ne, neb, ng), ("e2", ne, neb, ng), ("l1", nl, nlb, 0)):
        out.append(f"d ./{d}")
        for i in range(nr, n_a - 2):
            out.append(f"f ./{d}/{long('a', i)} {h(f'{d}-a{i}')}")
        out.append(f"f ./{d}/m{n_a - 2} {h(f'{d}-a{n_a - 2}')}")
        out.append(f"f ./{d}/c0 {h(f'{d}-c0')}")
        for i in range(n_b):
            out.append(f"f ./{d}/{long('b', i)} {h(f'{d}-b{i}')}")
        for i in range(n_g):
            out.append(f"f ./{d}/{long('g', i)} {h(f'{d}-g{i}')}")
    out.append("d ./pv")
    for i in range(npv):
        out.append(f"f ./pv/p{i} {h(f'pv-{i}')}")
    out.append(f"f ./pv/c0 {h('pv-c0')}")
    out.append("d ./hb")
    for i in range(8):
        out.append(f"f ./hb/h{i} {h(f'hb-{i}')}")
print("\n".join(sorted(out)))
EOF
LC_ALL=C sort -o "$OUT/expected.txt" "$OUT/expected.txt"
diffs() {  # <view file> -> "missing=N extra=N" against the expected set
    [ -s "$1" ] || { echo "missing=? extra=?"; return; }
    LC_ALL=C sort "$1" > "$1.sorted"
    echo "missing=$(LC_ALL=C comm -23 "$OUT/expected.txt" "$1.sorted" | tee "$1.missing" | wc -l) extra=$(LC_ALL=C comm -13 "$OUT/expected.txt" "$1.sorted" | tee "$1.extra" | wc -l)"
}
pd=$(diffs "$OUT/view_b.txt")
ad=$(diffs "$OUT/view_a.txt")
cdelta=$(python3 - "$OUT/counters_before.txt" "$OUT/counters_after.txt" <<'EOF'
import sys
def rd(p):
    try:
        l = [x.strip() for x in open(p) if x.strip()]
        return int(l[0]), [int(x) for x in l[1].split(",")], [int(x) for x in l[2].split(",")]
    except Exception:
        return None
b, a = rd(sys.argv[1]), rd(sys.argv[2])
if not b or not a:
    print("multi_n=? ran=? skipped=?")
else:
    f = lambda x, y: ",".join(f"{i}:{q - p}" for i, (p, q) in enumerate(zip(x, y)) if q != p) or "none"
    print(f"multi_n={a[0] - b[0]} ran={f(b[1], a[1])} skipped={f(b[2], a[2])}")
EOF
)

# 8. the cold check
chk="not-run"
if [ "$rb" != FAIL ]; then
    "$REPO/tests/fleet_offline_chk.sh" "$A" "$B" "sss$T" > "$OUT/offline_chk.txt" 2>&1
    chk=$(grep -a '^RESULT:' "$OUT/offline_chk.txt" | tail -1 | awk '{print $2}')
fi

# 9. faults
for h in "$A" "$B"; do
    on "$h" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$h.txt"
done
faults=$(cat "$OUT/dmesg_$A.txt" "$OUT/dmesg_$B.txt" | grep -acE 'BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory|stack guard page|xfs_do_force_shutdown|Shutting down filesystem')
sole_line=$(grep -ac 'P-SOLE-SURVIVOR' "$OUT/dmesg_$A.txt")

line="alone_after_s=$alone_s ops_errs=${ops_errs:-?} platter=[$pd] a_view=[$ad] $cdelta sole_survivor_lines=$sole_line remount_b=$rb chk=${chk:-none} fault_lines=$faults"
# SSS_MORE: two marks in A's log = it holds the whole lap; one = the ring wrapped past the first
[ "$MORE" = 1 ] && line="$line$more_note kmsg_marks_a=$(grep -ac "$MARK" "$OUT/dmesg_$A.txt")"
echo "SSS_LAP arm=$ARM $line" | tee "$OUT/lap.txt"
if [ "$rb" = FAIL ] || [ "$pd" = "missing=? extra=?" ] || [ "$ad" = "missing=? extra=?" ]; then
    verdict=OTHER; rc=3
elif [ "$pd" != "missing=0 extra=0" ]; then
    verdict=LOST; rc=1
elif [ "$ad" != "missing=0 extra=0" ]; then
    verdict=STALE; rc=4
elif [ "${ops_errs:-1}" = 0 ] && [ "$chk" = CLEAN ] && [ "$faults" = 0 ]; then
    verdict=CLEAN; rc=0
else
    verdict=OTHER; rc=3
fi
echo "RESULT: $verdict label=$LABEL arm=$ARM srcversion=$VA $line evidence=$OUT"
exit "$rc"
