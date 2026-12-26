#!/bin/bash
# dir_p13_free_lap.sh -- one lap of
# D-P13-PROBE-READS-A-PLATTER-FREE-REGIONS-STALE-BYTES-AS-A-DURABLE-DIRENT, on a prepared rig of
# two or more nodes (both named nodes mounted at /mnt/shared: `./run.sh <config> --group <g>
# prep_cluster` first).
#
# The P13-COLLIDE placement probe (xfs/libxfs/xfs_dir2_data.c, xfs_dir2_data_log_entry) reads the
# platter copy of a directory block at the in-core placement offset and parses whatever bytes sit
# there as a dirent.  On the platter that offset can lie inside a free region (only a region's first
# two bytes carry the free tag; its interior keeps old bytes) or, on a block-form image, in the leaf
# entries and tail.  H-P13FREE: every P13-COLLIDE naming bytes no process created comes from such an
# offset.  The module now prints where the offset falls in the platter's own layout
# (platter=entry|inside|free|leaf|unparsed|other on P13-COLLIDE) and, with dir_probe_p13_walk=1 (the
# default), prints P-DIRPROBE-P13-NOTENTRY instead of P13-COLLIDE for a free or leaf offset on a
# block this node did not initialise; dir_probe_p13_notentry_n counts those cases either way.
#
# The lap makes both shapes in a fresh directory D on node A, the only writer: (1) A creates N1
# entries, D stays in block form (one 4 KiB block: st_blocks 8); (2) B lists D, which on the TCP
# lock manager is what makes A's release drain write D's block to the LUN (a block-form image with
# its leaf entries at the end), and B must count all N1 names; (3) A creates N2 more, D converts to
# leaf form (st_blocks 16 or more) and the next entries land in the old leaf area of the data
# block, where the platter still holds the block-form leaf entries (platter=leaf); A sleeps
# PRINT_WINDOW_S (the probes print at most 10 lines per call site every 5 s); (4) B lists D again,
# which writes the data block whose free region still holds old leaf bytes, and must count N1+N2;
# (5) A creates N3 more into that region (platter=free).  watch_ino on A names D during the lap (the
# probes run only on the watched directory) and is put back afterwards; watch_light must be 0.
# A's kernel log from a mark written before (1) is then read.
#
#   RESULT: REPORTED   a P13-COLLIDE line with platter=free or platter=leaf: the false report
#   RESULT: RETAGGED   no such line, a P-DIRPROBE-P13-NOTENTRY line, and dir_probe_p13_notentry_n
#                      moved: the offsets were met and reported as holding no entry
#   RESULT: UNEXPOSED  no line of either kind and the counter did not move: no placement met a
#                      platter offset outside the platter's entries, so nothing was measured
#   RESULT: MIXED      both kinds of line
#   RESULT: ABORT ...  a node not mounted, a module without the switch, watch_light on, a phase
#                      that failed, D not in block form after (1) or not in leaf form after (3), or
#                      B not seeing every name (the block was never published)
# Recorded, not graded: P13-COLLIDE lines with platter=entry or inside (a durable entry at the
# offset: in a single-writer lap with no removal there should be none, and any is read at once),
# unparsed and other, P-DIRPROBE-RESIDUE lines (a new data block's newborn residue), and the
# window's xfs_dir2_data_log_entry suppression totals.
#
# Usage: tests/dir_p13_free_lap.sh <node-A> <node-B> [N1] [N2] [N3]   (defaults 110 40 30)
# Env:   DIR_PROBE_P13_WALK  0 or 1: written to A's dir_probe_p13_walk before the lap (unset: the
#                            module's own value, read and printed, never written)
# Bound, derived: 180 creates in one directory (~15 ms each on this rig: ~3 s), two listings by B
# (one lock hand-off each way, about a second each), the 6 s sleep, about fifteen ssh calls bounded
# at 25-60 s each that return in about a second, and the kernel-log read: ~25 s typical; a queue
# line bounds it at 120 s.
# Evidence: /mxfs/evidence/dir_p13_free/<UTC stamp>_<A>/
# Exit: 0 RETAGGED, 1 REPORTED or MIXED, 3 UNEXPOSED, 2 ABORT.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
A=${1:?node A}
B=${2:?node B}
N1=${3:-110}
N2=${4:-40}
N3=${5:-30}
MNT=/mnt/shared
# the kernel's DEFAULT_RATELIMIT_INTERVAL (5 s) behind pr_debug_ratelimited, plus 1 s
PRINT_WINDOW_S=6
T=$(printf '%04x' $((RANDOM & 0xffff)))
D="$MNT/p13f$T"
MARK="P13FLAP-MARK-$(date -u +%Y%m%dT%H%M%SZ)-$T"
OUT="/mxfs/evidence/dir_p13_free/$(date -u +%Y%m%dT%H%M%SZ)_$A"
mkdir -p "$OUT" || { echo "RESULT: ABORT no evidence directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
P="/sys/module/mxfs/parameters"
WATCH0=""
restore() {
    [ -n "$WATCH0" ] && on "$A" 25 "echo $WATCH0 > $P/watch_ino" >/dev/null
    on "$A" 60 "rm -rf $D" >/dev/null
}
abort() { restore; echo "RESULT: ABORT $* evidence=$OUT"; exit 2; }
create() {  # <first> <last>: A creates q<T>c<NNN> for NNN in first..last, prints blocks and size
    on "$A" 60 "cd $D || exit 9
for i in \$(seq $1 $2); do : > q${T}c\$(printf %03d \$i) || exit 3; done
echo CREATE_OK blocks=\$(stat -c %b .) size=\$(stat -c %s .)"
}
field() { grep -ao "$1=[0-9]*" <<<"$2" | head -1 | cut -d= -f2; }

for h in "$A" "$B"; do
    [ "$(on "$h" 25 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || abort "$h has no mxfs mount on $MNT"
done
VA=$(on "$A" 25 "cat /sys/module/mxfs/srcversion")
VB=$(on "$B" 25 "cat /sys/module/mxfs/srcversion")
read -r WATCH0 LIGHT <<<"$(on "$A" 25 "echo \$(cat $P/watch_ino $P/watch_light 2>/dev/null)")"
[ -n "${LIGHT:-}" ] || abort "could not read watch_ino and watch_light on $A"
[ "$LIGHT" = 0 ] || abort "watch_light=$LIGHT on $A: the heavy placement probes are off"
if [ -n "${DIR_PROBE_P13_WALK:-}" ]; then
    on "$A" 25 "echo $DIR_PROBE_P13_WALK > $P/dir_probe_p13_walk" >/dev/null \
        || abort "could not set dir_probe_p13_walk on $A"
    SRC=set
else
    SRC=module
fi
read -r SW N0 <<<"$(on "$A" 25 "echo \$(cat $P/dir_probe_p13_walk $P/dir_probe_p13_notentry_n 2>/dev/null)")"
[ -n "${N0:-}" ] || abort "the module on $A has no dir_probe_p13_walk / dir_probe_p13_notentry_n (srcversion $VA)"

DINO=$(on "$A" 25 "mkdir $D && stat -c %i $D")
[ -n "$DINO" ] || abort "could not create $D on $A"
on "$A" 25 "echo $DINO > $P/watch_ino" >/dev/null || abort "could not set watch_ino on $A"
echo "P13F_DEV A=$A B=$B srcversion_a=$VA srcversion_b=$VB dir_probe_p13_walk=$SW src=$SRC watch_ino_before=$WATCH0 dir=$D ino=$DINO n=$N1/$N2/$N3 tag=$T" | tee "$OUT/dev.txt"

on "$A" 25 "echo '$MARK' > /dev/kmsg" >/dev/null || abort "could not write the kernel-log mark on $A"
c1=$(create 1 "$N1"); r1=$?
b1=$(on "$B" 40 "ls -f $D | grep -c '^q${T}c'")
c2=$(create $((N1 + 1)) $((N1 + N2))); r2=$?
sleep "$PRINT_WINDOW_S"
b2=$(on "$B" 40 "ls -f $D | grep -c '^q${T}c'")
c3=$(create $((N1 + N2 + 1)) $((N1 + N2 + N3))); r3=$?
printf '%s\nB_SEEN_1=%s\n%s\nB_SEEN_2=%s\n%s\n' "$c1" "${b1:-?}" "$c2" "${b2:-?}" "$c3" > "$OUT/phases.txt"
sleep 1
on "$A" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$A.txt"
read -r SW1 N1C <<<"$(on "$A" 25 "echo \$(cat $P/dir_probe_p13_walk $P/dir_probe_p13_notentry_n 2>/dev/null)")"
restore
grep -aq "$MARK" "$OUT/dmesg_$A.txt" || abort "the kernel-log mark is not in $A's dmesg (ring wrapped?)"
[ "$r1" = 0 ] && grep -q CREATE_OK <<<"$c1" || abort "phase 1 creates failed rc=$r1: $(tr '\n' ' ' <<<"$c1")"
[ "$(field blocks "$c1")" = 8 ] || abort "D is not in block form after phase 1 (st_blocks $(field blocks "$c1"))"
[ "${b1:-x}" = "$N1" ] || abort "$B saw ${b1:-?} of $N1 names after phase 1, so the block was never published"
[ "$r2" = 0 ] && grep -q CREATE_OK <<<"$c2" || abort "phase 3 creates failed rc=$r2: $(tr '\n' ' ' <<<"$c2")"
[ "$(field blocks "$c2")" -ge 16 ] 2>/dev/null || abort "D did not convert to leaf form in phase 3 (st_blocks $(field blocks "$c2"))"
[ "${b2:-x}" = $((N1 + N2)) ] || abort "$B saw ${b2:-?} of $((N1 + N2)) names after phase 3"
[ "$r3" = 0 ] && grep -q CREATE_OK <<<"$c3" || abort "phase 5 creates failed rc=$r3: $(tr '\n' ' ' <<<"$c3")"

f="$OUT/dmesg_$A.txt"
coll() { grep -a 'P13-COLLIDE' "$f" | grep -ac "ino=$DINO .*platter=$1 "; }
c_free=$(coll free); c_leaf=$(coll leaf); c_entry=$(coll entry); c_inside=$(coll inside)
c_unparsed=$(coll unparsed); c_other=$(coll other)
c_noplatter=$(grep -a 'P13-COLLIDE' "$f" | grep -a "ino=$DINO " | grep -avc 'platter=')
ne=$(grep -a 'P-DIRPROBE-P13-NOTENTRY' "$f" | grep -ac "ino=$DINO ")
ne_free=$(grep -a 'P-DIRPROBE-P13-NOTENTRY' "$f" | grep -ac "ino=$DINO .*platter=free ")
ne_leaf=$(grep -a 'P-DIRPROBE-P13-NOTENTRY' "$f" | grep -ac "ino=$DINO .*platter=leaf ")
resid=$(grep -a 'P-DIRPROBE-RESIDUE' "$f" | grep -ac "ino=$DINO ")
supp=$(grep -aoE 'xfs_dir2_data_log_entry: [0-9]+ callbacks suppressed' "$f" | awk '{s += $2} END {print s + 0}')
d_ne=$(( ${N1C:-0} - ${N0:-0} ))
bad=$(grep -acE 'BUG:|Oops|hung_task|blocked for more than|Shutting down filesystem|Corruption of in-memory|I/O error' "$f")
fl=$((c_free + c_leaf))
if [ "$fl" -gt 0 ] && [ "$ne" -gt 0 ]; then
    verdict=MIXED; rc=1
elif [ "$fl" -gt 0 ]; then
    verdict=REPORTED; rc=1
elif [ "$ne" -gt 0 ] && [ "$d_ne" -gt 0 ]; then
    verdict=RETAGGED; rc=0
elif [ "$ne" -eq 0 ] && [ "$d_ne" -eq 0 ]; then
    verdict=UNEXPOSED; rc=3
else
    verdict=MIXED; rc=1
fi
echo "P13F_LAP switch=$SW1 src=$SRC blocks=$(field blocks "$c1")/$(field blocks "$c2")/$(field blocks "$c3") b_seen=$b1/$b2 collide_free=$c_free collide_leaf=$c_leaf collide_entry=$c_entry collide_inside=$c_inside collide_unparsed=$c_unparsed collide_other=$c_other collide_noplatter=$c_noplatter notentry=$ne notentry_free=$ne_free notentry_leaf=$ne_leaf notentry_n=+$d_ne residue=$resid suppressed=$supp worse_lines=$bad" | tee "$OUT/lap.txt"
echo "RESULT: $verdict srcversion=$VA switch=$SW1 src=$SRC collide_free_leaf=$fl notentry=$ne notentry_n=+$d_ne collide_entry_inside=$((c_entry + c_inside)) worse_lines=$bad evidence=$OUT"
exit "$rc"
