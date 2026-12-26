#!/bin/bash
# dir_newborn_probe_lap.sh -- one lap of
# D-DIR-STALEBASE-PROBES-REPORT-A-REUSED-BLOCKS-RESIDUE-AS-DURABLE-DIRENTS, on a prepared 2-node rig
# (both nodes mounted at /mnt/shared: `./run.sh <config> --group <g> prep_cluster` first).
#
# The dir data block placement probes (xfs/libxfs/xfs_dir2_data.c, P13-COLLIDE and P49-STALEBASE)
# compare the in-core block an entry is being added to with a plain read of the same block from the
# platter.  A block this node has just initialised (xfs_dir3_data_init) and not yet written back
# holds on the platter whatever the block held before it was freed, so when a directory shrinks to
# short form and grows again onto its old block, both probes reported the directory's own deleted
# entries as durable dirents about to be clobbered.
#
# The lap grows the mount's root directory (inode 128, inside the probes' default watch range,
# ino <= 256) to block form on node A with NFILES entries named dnp<T>a<N>.  B then lists the root
# directory: on the TCP lock manager a directory block reaches the LUN only when its holder's
# release drain runs for a peer's request (xfs/xfs_mxfs_dir_bmbt.c, the per-operation barriers are
# CAW-only), so without B's request the first batch would never be on the platter for the second
# growth to meet.  B must count all NFILES first-batch names, which is the proof A published them.
# A then empties the directory (back to short form: its data block is freed) and grows it a second
# time with entries named dnp<T>b<N>; XFS's allocator usually hands the just-freed block back,
# whose platter content is then the first batch.  A sleeps PRINT_WINDOW_S before the second growth:
# both probes print through pr_debug_ratelimited (pal/mxfs_probe.h), 10 lines per call site per
# 5 s, and the FIRST growth usually lands on a block still holding an earlier lap's published
# batch (or, after a fresh mkfs, garbage), so its lines spend every call site's burst; without the
# sleep the second growth, the only one that can name THIS lap's first batch, prints nothing
# (D-DNP-LAP-FIRST-GROWTH-SPENDS-THE-PROBE-PRINT-BURST-SO-CONTROL-LAPS-READ-MIXED).  Only a line
# naming a first-batch entry as the PLATTER's content (P13 disk=[...], P49 firstmiss=[...]) is
# graded; the first growth's lines naming another lap's batch, and the window's
# xfs_dir2_data_log_entry suppression notices, are counted and printed, never graded.
# A's kernel log, scoped by a
# mark written before the first growth, is then read for probe lines naming a first-batch entry,
# and A's counters around the lap: dir_probe_newborn_seen (a probe ran on a block this node
# initialised and has not written back), dir_probe_newborn_mismatch (such a probe found the platter
# differing from the in-core block) and dir_probe_residue_n (such a mismatch reported as residue,
# P-DIRPROBE-RESIDUE, instead of as a clobber).  The root directory's size (stat %s) gives its
# form: 4096 or more is block form, less is short form.  The probes run on a multi-node mount only.
#
#   RESULT: REPORTED   a probe named a first-batch entry as a durable dirent (P49-STALEBASE
#                      firstmiss= or P13-COLLIDE disk=): the false report
#   RESULT: RETAGGED   no such line; P-DIRPROBE-RESIDUE named a first-batch entry and the mismatch
#                      counter moved: the residue was met and reported as residue
#   RESULT: UNEXPOSED  no line named a first-batch entry and the mismatch counter did not move: the
#                      second growth did not meet the first's residue, so nothing was measured
#   RESULT: MIXED      both a clobber line and a residue line named first-batch entries
#   RESULT: ABORT ...  a node not mounted, the root directory not in short form at the start, a
#                      growth that did not reach block form, B not seeing every first-batch name
#                      (the first batch was never published), or an emptying that did not return
#                      it to short form
#
# Usage: tests/dir_newborn_probe_lap.sh <node-A> <node-B> [NFILES]
# Env:   DIR_PROBE_NEWBORN_RESIDUE  0 or 1: written to A's dir_probe_newborn_residue before the lap
#                                   (unset: the module's own value, read and printed, never written)
# Bound, derived: three passes of NFILES (64) creates or removes in the root directory, ~15 ms each
# on this rig (~3 s), B's listing (one lock handoff each way, well under a second), the
# PRINT_WINDOW_S (6 s) sleep, ten ssh calls bounded at 25-60 s each that return in about a second,
# and the kernel-log read: ~21 s typical; a queue line bounds it at 120 s.
# Evidence: /mxfs/evidence/dir_newborn_probe/<UTC stamp>_<A>/
# Exit: 0 RETAGGED, 1 REPORTED or MIXED, 3 UNEXPOSED, 2 ABORT.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
A=${1:?node A}
B=${2:?node B}
NFILES=${3:-64}
MNT=/mnt/shared
# the kernel's DEFAULT_RATELIMIT_INTERVAL (5 s) behind pr_debug_ratelimited, plus 1 s
PRINT_WINDOW_S=6
T=$(printf '%04x' $((RANDOM & 0xffff)))
MARK="DNPLAP-MARK-$(date -u +%Y%m%dT%H%M%SZ)-$T"
OUT="/mxfs/evidence/dir_newborn_probe/$(date -u +%Y%m%dT%H%M%SZ)_$A"
mkdir -p "$OUT" || { echo "RESULT: ABORT no evidence directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
abort() { echo "RESULT: ABORT $* evidence=$OUT"; exit 2; }
P="/sys/module/mxfs/parameters"
counters() {  # <host> -> "residue_switch seen mismatch residue_n"
    on "$1" 25 "echo \$(cat $P/dir_probe_newborn_residue $P/dir_probe_newborn_seen $P/dir_probe_newborn_mismatch $P/dir_probe_residue_n 2>/dev/null)"
}

for h in "$A" "$B"; do
    [ "$(on "$h" 25 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || abort "$h has no mxfs mount on $MNT"
done
VA=$(on "$A" 25 "cat /sys/module/mxfs/srcversion")
VB=$(on "$B" 25 "cat /sys/module/mxfs/srcversion")
if [ -n "${DIR_PROBE_NEWBORN_RESIDUE:-}" ]; then
    on "$A" 25 "echo $DIR_PROBE_NEWBORN_RESIDUE > $P/dir_probe_newborn_residue" >/dev/null \
        || abort "could not set dir_probe_newborn_residue on $A"
    SRC=set
else
    SRC=module
fi
c0=$(counters "$A")
read -r sw seen0 mm0 rn0 <<<"$c0"
[ -n "${rn0:-}" ] || abort "the module on $A has no dir_probe_newborn_* counters (srcversion $VA)"
sz0=$(on "$A" 25 "stat -c %s $MNT")
echo "DNP_DEV A=$A B=$B srcversion_a=$VA srcversion_b=$VB dir_probe_newborn_residue=$sw src=$SRC root_size_start=${sz0:-?} nfiles=$NFILES tag=$T" | tee "$OUT/dev.txt"
[ -n "$sz0" ] && [ "$sz0" -lt 4096 ] || abort "the root directory is not in short form at the start (size ${sz0:-?})"

on "$A" 25 "echo '$MARK' > /dev/kmsg" >/dev/null || abort "could not write the kernel-log mark on $A"
# A grows the root directory with batch a and checks block form
growa=$(on "$A" 60 "cd $MNT || exit 9
for i in \$(seq 1 $NFILES); do : > dnp${T}a\$i || exit 3; done
echo GROWA_OK s1=\$(stat -c %s .)")
garc=$?
# B lists it: A's release drain publishes the block, and B's count says it did
seenb=$(on "$B" 40 "ls -f $MNT | grep -c '^dnp${T}a'")
# A empties it, checks short form, grows it with batch b and checks block form
growb=$(on "$A" 60 "cd $MNT || exit 9
for i in \$(seq 1 $NFILES); do rm -f dnp${T}a\$i || exit 4; done
sync
s2=\$(stat -c %s .)
sleep $PRINT_WINDOW_S
for i in \$(seq 1 $NFILES); do : > dnp${T}b\$i || exit 5; done
echo GROWB_OK s2=\$s2 s3=\$(stat -c %s .)")
gbrc=$?
printf '%s\nB_SEEN_FIRST_BATCH=%s\n%s\n' "$growa" "${seenb:-?}" "$growb" > "$OUT/grow.txt"
s1=$(grep -ao 's1=[0-9]*' <<<"$growa" | cut -d= -f2)
s2=$(grep -ao 's2=[0-9]*' <<<"$growb" | cut -d= -f2)
s3=$(grep -ao 's3=[0-9]*' <<<"$growb" | cut -d= -f2)
sleep 1
on "$A" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$A.txt"
c1=$(counters "$A")
read -r sw1 seen1 mm1 rn1 <<<"$c1"
on "$A" 60 "cd $MNT && rm -f dnp${T}b*" >/dev/null
grep -aq "$MARK" "$OUT/dmesg_$A.txt" || abort "the kernel-log mark is not in $A's dmesg (ring wrapped?)"
[ "$garc" = 0 ] && grep -q GROWA_OK <<<"$growa" || abort "the first growth on $A failed rc=$garc: $(tr '\n' ' ' <<<"$growa")"
[ "${s1:-0}" -ge 4096 ] || abort "the first growth did not reach block form (size ${s1:-?})"
[ "${seenb:-x}" = "$NFILES" ] || abort "$B saw ${seenb:-?} of $NFILES first-batch names, so the first batch was never published"
[ "$gbrc" = 0 ] && grep -q GROWB_OK <<<"$growb" || abort "the emptying or second growth on $A failed rc=$gbrc: $(tr '\n' ' ' <<<"$growb")"
[ "${s2:-99999}" -lt 4096 ] || abort "the emptying did not return the root directory to short form (size ${s2:-?})"
[ "${s3:-0}" -ge 4096 ] || abort "the second growth did not reach block form (size ${s3:-?})"

pat="dnp${T}a[0-9]"
p49=$(grep -a 'P49-STALEBASE' "$OUT/dmesg_$A.txt" | grep -ac "firstmiss=\[$pat")
p13=$(grep -a 'P13-COLLIDE' "$OUT/dmesg_$A.txt" | grep -ac "disk=\[$pat")
res=$(grep -a 'P-DIRPROBE-RESIDUE' "$OUT/dmesg_$A.txt" | grep -acE "disk=\[$pat|firstmiss=\[$pat")
p49_all=$(grep -ac 'P49-STALEBASE' "$OUT/dmesg_$A.txt")
p13_all=$(grep -ac 'P13-COLLIDE' "$OUT/dmesg_$A.txt")
# recorded, not graded: lines naming ANOTHER lap's first batch as the platter's content (the first
# growth over an earlier lap's block), and how many probe lines the window's ratelimit suppressed
other=$(grep -aE 'P49-STALEBASE|P13-COLLIDE|P-DIRPROBE-RESIDUE' "$OUT/dmesg_$A.txt" \
    | grep -aE 'disk=\[dnp[0-9a-f]{4}a[0-9]|firstmiss=\[dnp[0-9a-f]{4}a[0-9]' \
    | grep -avcE "disk=\[$pat|firstmiss=\[$pat")
supp=$(grep -aoE 'xfs_dir2_data_log_entry: [0-9]+ callbacks suppressed' "$OUT/dmesg_$A.txt" \
    | awk '{s += $2} END {print s + 0}')
d_seen=$(( ${seen1:-0} - ${seen0:-0} ))
d_mm=$(( ${mm1:-0} - ${mm0:-0} ))
d_rn=$(( ${rn1:-0} - ${rn0:-0} ))
bad=$(grep -acE 'BUG:|Oops|hung_task|blocked for more than|Shutting down filesystem|Corruption of in-memory|I/O error' "$OUT/dmesg_$A.txt")
if [ $((p49 + p13)) -gt 0 ] && [ "$res" -gt 0 ]; then
    verdict=MIXED; rc=1
elif [ $((p49 + p13)) -gt 0 ]; then
    verdict=REPORTED; rc=1
elif [ "$res" -gt 0 ] && [ "$d_mm" -gt 0 ]; then
    verdict=RETAGGED; rc=0
elif [ "$d_mm" -eq 0 ] && [ "$res" -eq 0 ]; then
    verdict=UNEXPOSED; rc=3
else
    verdict=MIXED; rc=1
fi
echo "DNP_LAP switch=$sw1 src=$SRC sizes=$s1/$s2/$s3 b_seen_firstbatch=$seenb p49_firstbatch=$p49 p13_firstbatch=$p13 residue_firstbatch=$res p49_all=$p49_all p13_all=$p13_all other_dnp=$other suppressed=$supp newborn_seen=+$d_seen newborn_mismatch=+$d_mm residue_n=+$d_rn worse_lines=$bad" | tee "$OUT/lap.txt"
echo "RESULT: $verdict srcversion=$VA switch=$sw1 src=$SRC p49=$p49 p13=$p13 residue=$res mismatch=+$d_mm seen=+$d_seen other_dnp=$other suppressed=$supp worse_lines=$bad evidence=$OUT"
exit "$rc"
