#!/bin/bash
# foreign_replay_ag_lap.sh — while a survivor replays a dead node's journal
# slice into an allocation group's headers, can a live node change that AG?
#
# WHY THIS EXISTS.  During a foreign replay the surviving node writes the AG
# header blocks (AGF, AGI, the free-space and inode btrees) of the AGs the
# victim held at death, and it holds no grant of its own for them: PROBE-A
# (pal/linux/xfs_buf.c, AG-META-WRITE-NOT-HELD) fires on every such write
# (D-FOREIGN-REPLAY-WRITES-AG-HEADERS-WITHOUT-THE-AG-LOCK).  The code says what
# stands in for the lock: an AG image is applied only for an AG the victim held
# at death (xfs/xfs_log_recover.c, the token verdict against the fence-time
# manifest), and the victim's grant on it stays in force until the
# recovery-complete ladder releases it after the replay (on COMPARE AND WRITE
# its slot bit until mxfs_dlm_caw_purge_node, on the TCP lock manager the
# frozen master-table grant until v5_dead_grants_retire).  On two nodes the
# only peer is the dead one, so nothing tested that a live third node is kept
# out.  This lap does.
#
# SHAPE (four nodes: V the victim, the others survivors):
#   1. prep the group; each node's heartbeat slot from its kernel log.
#   2. V creates NF files, each NF_MB MiB allocated, and syncs: their inodes
#      and blocks are in V's AGs.  Each survivor then changes the mode of its
#      share of them (file i to survivor i mod 3), so it holds those inodes'
#      grants and V's go back.
#   3. V runs a create-and-allocate load in the files' own directory, unsynced,
#      so its journal holds changes to the headers of the AG the files are in
#      (a new directory's inodes go to another AG, and a file's near its
#      directory's); V is destroyed under it.
#   4. At once, each survivor truncates its share to 0, every file of it
#      concurrently (each file's extents freed in the file's AG under that AG's
#      grant), timing every truncate on its own clock.  Concurrent, so every
#      truncate is issued while the replay runs, not only a survivor's first.
#   5. The replayer is the survivor that logs P163-RECOVERY-COMPLETE for V's
#      slot.  Its ladder entry, after the slice replay, is that line's time
#      less its total= ms.  The AGs the replay wrote are the agno= of its
#      PROBE-A lines in the same span.
#   EXPOSED: the replay wrote the header of an AG for which a survivor other
#      than the replayer issued a truncate before the ladder entry.
#   PASS: every such truncate completed at or after the ladder entry (less
#      ERR_MS for the clock offsets); every truncate returned 0; no survivor
#      shut down; the offline chk_mxfs of the volume is clean.
#   FAIL: a live survivor's change to a replayed AG completed before the replay
#      had finished, a truncate failed, a survivor shut down, or chk_mxfs found
#      damage.
#
# THE GRANT, NOT THE RETURN (FRAG_GRANT_TRACE=1, the default).  A truncate
# returns late whether its AG was kept from it or every operation stalled
# across the silent death, so its return time does not show the exclusion: in
# lap frx18t10 truncates of files wholly in AGs the replay never wrote waited as
# long (data/reviews/P20261024-b9e4be.md).  Each survivor's module prints
# P-AG-FRESH-GRANT at each fresh cluster grant of an AG (mxfs.dbg_ag_grant_trace,
# written at run time from before V's load and cleared on every exit), stamped
# on that node's own clock.  A non-replayer's first grant after the kill of an
# AG the replay wrote must come at or after the ladder entry (less ERR_MS); the
# first grants of AGs the replay did not write, between the death's declaration
# and the ladder entry, are printed beside them as the comparison.  An exposed
# truncate whose AG shows no fresh grant after the kill on its node is an
# ABORT: the instrument measured nothing.  FRAG_GRANT_TRACE=0 times nothing but
# the truncates, as before.
#
# WHICH COMPARISON COMPARES.  In 23 exposed laps over both lock managers every
# comparison grant was also held to the ladder entry, which shows the replayed
# AG excluded but not by what: the victim's own frozen grant or slot bit holds
# back exactly the AGs it held at death, and a hold of every grant would look
# the same if each comparison AG was one the victim held too.  The survivor
# that writes the fence-time manifest prints the AGs the victim held at death
# (P-RMAN-AGS ag_mask=, ag_hi= for AG 64 and up), and each comparison grant is
# printed with 'held by the victim at death: yes|no'.  A grant of an AG it did
# not hold, held back to the entry, is a hold of more than the victim's grants;
# one granted before the entry is the per-AG exclusion shown.
#
# AN AG THE VICTIM NEVER HELD (FRA_CMP=1, the default).  The six laps of
# lapq_fra3 printed the manifest, and every comparison grant in them was in an
# AG the victim held at death, so none decided anything: the comparisons were
# the files' spill into the next AG, still the victim's.  So the comparison is
# staged: survivors 2 and 3 (the creators) each allocate NC files of their own
# in a directory of their own, so in AGs of their own by the per-node allocation
# affinity, and each truncates the other's after its OWN declaration of the
# death (its 'heartbeat expired after' line), so the grant it needs, a fresh
# grant of a live peer's AG, is asked inside the window between the declaration
# and the ladder entry, the window the per-holder gate (recovery_blocked_cb,
# dlm/dlm.c, asked of the holder or master node, not cluster-wide) and a hold
# of every grant would tell apart.  Granted before the ladder entry: the
# per-AG exclusion shown; held back to it: a hold of more than the victim's
# grants (on the TCP lock manager also an AG whose lock master was the victim;
# CAW has no master, so its laps decide).  FRA_CMP=0 stages none, as before.
#
# Times across nodes: each node's kernel time is turned into its wall clock
# from /proc/uptime and date read together, and every node's wall clock into
# this host's with tests/lib/rig.sh clock_measure (ssh round trip, best of 3).
# ERR_MS covers both.
#
# the budget rule (derived): prep of four nodes, measured 60-95 s, bound 150 +
# geometry and slots 4 x 20 + V's creates (NF x NF_MB MiB allocated, under a
# second) and sync, bound 60 + the survivors' mode changes 3 x 30 + V's load
# start 30 + 4 s of load + detection (17 checks, 34.8 s measured) + recovery
# (7-9 s measured) + the truncates, which wait for it: bound 120 + kernel logs
# 3 x 30 + unmounts 3 x 70 + chk_mxfs of the volume, bound 180 + V back up
# (lab_power, BOOT_S 240) = about 1290 s, plus the wait for the recovery's
# line when the truncates return before it (4b, at most 53 s from the kill) =
# about 1343 s, plus the survivors' kernel-log followers (FRAG_KEEP_KMSG): each
# started and its mark seen within 30 s, the three copied at once within 60 s and
# stopped within 15 s each, 3 x 30 + 60 + 3 x 15 = 195 s, about 1538 s, plus the
# four nodes' power-up before the prep (step 0), bound 102 s, about 1640 s, plus
# the comparison (FRA_CMP): the two creators' files at once, 30 s, and their
# extents at once, 60 s, about 1730 s; the comparison truncates run inside the
# truncates' 120 s (each waits at most CMP_DECL_S, 60 s, for its declaration).
# The measured lap is 155 s, inside a batch's 420 s bound with or without them.
#
# Usage: tests/foreign_replay_ag_lap.sh <label>
# Env:   MXFS_NODE_LIST (four nodes, the last the victim), MXFS_CONFIG
#        (4/disk/caw/direct), MXFS_GROUP, NF (48), NF_MB (4), ERR_MS (50),
#        FRA_CMP (1), NC (6 comparison files per creator), CMP_DECL_S (60)
# Leaves V booted and unformed into the cluster, the survivors unmounted: the
# next lap's prep forms the group again.
# Exit 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
# the tree root is the directory above this lap that holds run.sh and tools/mxfs_lab.sh
HERE="$(cd "$(dirname "$0")" && while { [ ! -f run.sh ] || [ ! -f tools/mxfs_lab.sh ]; } && [ "$(pwd)" != / ]; do cd ..; done; pwd)"
[ -f "$HERE/tools/mxfs_lab.sh" ] || { echo "ABORT: no tree root above $0"; exit 2; }
cd "$HERE" || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:?MXFS_NODE_LIST (four nodes)}
export MXFS_CONFIG=${MXFS_CONFIG:-4/disk/caw/direct}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 4 ] || { echo "ABORT: MXFS_NODE_LIST names ${#ALL[@]} nodes, the lap needs 4"; exit 2; }
V=${ALL[3]}
SURV=("${ALL[0]}" "${ALL[1]}" "${ALL[2]}")
NF=${NF:-48}
NF_MB=${NF_MB:-4}
ERR_MS=${ERR_MS:-50}
MNT=/mnt/shared
D=$MNT/.fragag_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_fragag_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
MARK="FRAGAG-MARK-$LABEL-$$"
echo "=== foreign_replay_ag_lap label=$LABEL config=$MXFS_CONFIG victim=$V survivors=${SURV[*]} nf=$NF nf_mb=$NF_MB err_ms=$ERR_MS $(date -u +%FT%TZ) ==="
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
field(){ grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
# the survivors' whole kernel logs (FRAG_KEEP_KMSG=1, the default): the
# filtered extract of step 5 keeps none of the phases between the death's
# declaration and the recovery's publication (the fence, the certificate, the
# seal, the election, the stability proof, the replay, the TCP takeover), and
# on 4/net/mesh/direct those took 16.3 s of a 30.9 s stall that nothing could
# then divide.  A follower per survivor from before V's load, copied gzipped
# into the evidence as kmsg_<node>_fromnode.gz and stopped on every exit path
# so none runs on into the next lap.  FRAG_KEEP_KMSG=0 follows nothing, as
# before.
KFILE=/root/fragag_$LABEL.kmsg
FOLLOWING=()
follow_stop() {
    local n
    for n in "${FOLLOWING[@]}"; do
        rs 15 "$n" "[ -s $KFILE.pid ] && kill \$(cat $KFILE.pid) 2>/dev/null; rm -f $KFILE $KFILE.pid" >/dev/null
    done
    FOLLOWING=()
}
TRACING=()
trace_off() {
    local n
    for n in "${TRACING[@]}"; do
        rs 15 "$n" "echo 0 > /sys/module/mxfs/parameters/dbg_ag_grant_trace" >/dev/null
    done
    TRACING=()
}
abort() { follow_stop; trace_off; echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }

# ---- 0. the four nodes are up before the bounded prep: the prep's 150 s is from
# preps on nodes already up, and run.sh powers off nodes up inside it (14-77 s
# measured on 2026-11-04; D-LAP-PREP-BOUNDS-OMIT-THEIR-NODES-POWER-UP), so the lap
# powers them up first under a bound of its own, 102 s (twice the 51 s worst group
# power-up of the 2026-10-24 lanes, as tests/live_holder_shard_lap.sh).
# EXPOSED-OFF names the nodes that were off when the lap started.
# FRA_POWER_FIRST=0 leaves the power-up to run.sh inside the prep's bound, as
# before: the control.  The host power lock another lane's power-up holds is
# waited out by lab_power.sh (at most its BOOT_S, 240 s) and recorded, and
# lap_wait_bounded takes that wait out of the 102 s
# (D-LAB-POWER-HOST-LOCK-WAIT-COUNTED-AGAINST-LAP-POWER-UP-BOUNDS).
off=""
for n in "${ALL[@]}"; do
    st=$(timeout 15 virsh -c qemu:///system domstate "$n" 2>/dev/null | head -1)
    [ "$st" = running ] || off="$off $n"
done
[ -n "$off" ] && echo "EXPOSED-OFF: members powered off at the lap's start:$off"
if [ "${FRA_POWER_FIRST:-1}" != 0 ]; then
    . tests/lib/lap_wait_bound.sh
    lap_wait_bounded 102 $((102 + 240)) "$OUT/power_up.waits" scripts/lab_power.sh up "${ALL[@]}" < /dev/null > "$OUT/power_up.log" 2>&1
    urc=$?
    echo "STAGE power-up rc=$urc wall=$(el)s waited=$(lap_wait_total "$OUT/power_up.waits")s $(tail -1 "$OUT/power_up.log" | cut -c1-140)"
    [ $urc = 0 ] || abort power-up "power-up of ${ALL[*]} rc=$urc ($OUT/power_up.log)"
fi

# ---- 1. the group, the device, each node's slot
GROUPARG=()
[ -n "${MXFS_GROUP:-}" ] && GROUPARG=(--group "$MXFS_GROUP")
MXFS_FORCE_PREP=1 timeout -k 10 150 ./run.sh "$MXFS_CONFIG" "${GROUPARG[@]}" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s  $(grep -am1 'prep OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
# FRA_PREP_ONLY=1 grades that first prep alone and ends there, for the A/B of
# D-LAP-PREP-BOUNDS-OMIT-THEIR-NODES-POWER-UP (FRA_POWER_FIRST=0 the control):
# EXPOSED-OFF above is the exposure; 'LAP fra_prep PASS' when the prep returned 0
# inside its 150 s, 'LAP fra_prep FAIL' when it did not (rc 124: it overran).
if [ "${FRA_PREP_ONLY:-0}" = 1 ]; then
    if [ "$prc" = 0 ]; then
        echo "LAP fra_prep PASS: prep_cluster returned 0 inside its 150 s bound (lap wall $(el)s)"
        exit 0
    fi
    echo "LAP fra_prep FAIL: prep_cluster rc=$prc inside its 150 s bound (124 = it overran; lap wall $(el)s)"
    exit 1
fi
[ $prc = 0 ] || abort prep "prep_cluster rc=$prc"
DEV=$(rs 15 "$V" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" 2>/dev/null | tr -d '\r\n')
[ -n "$DEV" ] || abort device "$V has no mxfs mount at $MNT"
declare -A SLOT
for n in "${ALL[@]}"; do
    measure "$n" 20 "$OUT/${n}_slot.txt" '^SLOT_END$' "$n's heartbeat slot" \
        "echo $MARK > /dev/kmsg; dmesg | grep -a 'claimed heartbeat slot' | tail -1 | sed -n 's/.*claimed heartbeat slot \([0-9]*\).*/SLOT=\1/p'; echo SLOT_END"
    SLOT[$n]=$(field "$OUT/${n}_slot.txt" SLOT)
    [ -n "${SLOT[$n]}" ] || abort slots "cannot read $n's heartbeat slot"
    clock_measure "$n" || abort clocks "cannot read $n's clock"
done
echo "STAGE slots: $(for n in "${ALL[@]}"; do printf '%s=%s ' "$n" "${SLOT[$n]}"; done)"
# inode number -> AG: ino >> (agblklog + inopblog), the mkfs-time geometry
# chk_mxfs --geometry prints from a live node without exclusion
measure "$V" 20 "$OUT/geometry.txt" 'agcount' "the volume's geometry" \
    "/src/$(basename "$PWD")/tools/chk_mxfs --geometry $DEV 2>&1"
AGBLKLOG=$(grep -aoE 'agblklog=[0-9]+' "$OUT/geometry.txt" | head -1 | cut -d= -f2)
INOPBLOG=$(grep -aoE 'inopblog=[0-9]+' "$OUT/geometry.txt" | head -1 | cut -d= -f2)
[ -n "$AGBLKLOG" ] && [ -n "$INOPBLOG" ] || abort geometry "no agblklog/inopblog in $OUT/geometry.txt"
AGSHIFT=$(( AGBLKLOG + INOPBLOG ))
echo "STAGE geometry agblklog=$AGBLKLOG inopblog=$INOPBLOG agshift=$AGSHIFT"

# ---- 2. V's files, and each survivor takes the grants of its share
measure "$V" 60 "$OUT/V_files.txt" '^FILES_END$' "V's files" \
    "mkdir -p $D/v || exit 1; i=0; while [ \$i -lt $NF ]; do f=$D/v/f\$i; fallocate -l ${NF_MB}M \$f || break; echo FILE \$i \$(stat -c %i \$f); i=\$((i+1)); done; sync -f $MNT; echo FILES_END"
[ "$(cnt "$OUT/V_files.txt" '^FILE ')" = "$NF" ] || abort files "V made $(cnt "$OUT/V_files.txt" '^FILE ') of $NF files"
declare -A AGOF INOAG
while read -r _ i ino; do INOAG[$i]=$(( ino >> AGSHIFT )); done < <(grep -a '^FILE ' "$OUT/V_files.txt")
echo "STAGE V's files: $NF inodes in AGs $(printf '%s\n' "${INOAG[@]}" | sort -n | uniq -c | awk '{printf "%s(x%s) ", $2, $1}')"
# A truncate frees the file's extents under the grant of the AG that holds them, and
# writes that AG's headers (AGF, the free-space btrees); the inode's own AG gets no
# header write from it.  The inode's AG and its data's AG are not one AG on every
# configuration: on 4/net/mesh/direct two laps of b20261024-0f5859 had every inode in
# AG 11 while V's load (same directory) wrote AGs 3 and 4, and graded VACUOUS by the
# inode's AG.  So each file's extents are read and a truncate is in every AG its
# extents are in.  xfs_io's bmap refuses the mount as a foreign filesystem, so the
# extents come from FIEMAP (filefrag -v, in filesystem blocks); the module's iomap
# adds the envelope ahead of the XFS region to every address
# (pal/linux/xfs_iomap.c, bt_sector_offset), so a block's AG is (physical -
# xfs_data_offset/blocksize) / agblocks, from the geometry read above.
# FRA_MAP=inode maps by the inode's AG, as before: the control.
BSIZE=$(grep -aoE 'blocksize=[0-9]+' "$OUT/geometry.txt" | head -1 | cut -d= -f2)
AGBLOCKS=$(grep -aoE 'agblocks=[0-9]+' "$OUT/geometry.txt" | head -1 | cut -d= -f2)
DATAOFF=$(grep -aoE 'xfs_data_offset=[0-9]+' "$OUT/geometry.txt" | head -1 | cut -d= -f2)
[ -n "$BSIZE" ] && [ -n "$AGBLOCKS" ] && [ -n "$DATAOFF" ] || abort geometry "no blocksize/agblocks/xfs_data_offset in $OUT/geometry.txt"
[ $(( DATAOFF % BSIZE )) = 0 ] || abort geometry "xfs_data_offset $DATAOFF is not a whole number of $BSIZE-byte blocks"
OFFB=$(( DATAOFF / BSIZE ))
measure "$V" 60 "$OUT/V_extents.txt" '^EXT_END$' "V's files' extents" \
    "for i in \$(seq 0 $((NF - 1))); do filefrag -v $D/v/f\$i > /tmp/fragag_ext.txt 2>&1; echo EXTRAW \$i \$(grep -c '^ *[0-9]*:' /tmp/fragag_ext.txt) \$(grep -m1 'blocks of' /tmp/fragag_ext.txt); echo EXT \$i \$(awk -v off=$OFFB -v agb=$AGBLOCKS '\$1 ~ /^[0-9]+:\$/ {p=\$4; sub(/\\.\\.\$/, \"\", p); q=\$5; sub(/:\$/, \"\", q); print int((p - off) / agb); print int((q - off) / agb)}' /tmp/fragag_ext.txt | sort -un | tr '\n' ' '); done; echo EXT_END"
grep -a '^EXTRAW ' "$OUT/V_extents.txt" | grep -av "blocks of $BSIZE bytes" | head -1 | grep -q . && \
    abort extents "filefrag reported extents in other than $BSIZE-byte blocks ($OUT/V_extents.txt)"
declare -A EXTAG
while read -r _ i ags; do EXTAG[$i]=$ags; done < <(grep -a '^EXT ' "$OUT/V_extents.txt")
noext=0
for i in $(seq 0 $((NF - 1))); do
    case "${EXTAG[$i]:-}" in ''|*[!0-9\ ]*) noext=$((noext+1)) ;; esac
done
echo "STAGE V's files' data extents in AGs: $(for i in $(seq 0 $((NF - 1))); do echo "${EXTAG[$i]:-none}"; done | tr ' ' '\n' | grep -v '^$' | sort -n | uniq -c | awk '{printf "%s(x%s) ", $2, $1}') (files with no AG read: $noext)"
[ "$noext" = 0 ] || abort extents "$noext of $NF files' extents have no AG read ($OUT/V_extents.txt)"
for i in $(seq 0 $((NF - 1))); do
    if [ "${FRA_MAP:-extent}" = inode ]; then AGOF[$i]=${INOAG[$i]}; else AGOF[$i]=${EXTAG[$i]}; fi
done
echo "STAGE truncates mapped by the $( [ "${FRA_MAP:-extent}" = inode ] && echo "inode's AG (FRA_MAP=inode)" || echo "data extents' AGs" )"
for j in 0 1 2; do
    n=${SURV[$j]}
    list=$(for i in $(seq 0 $((NF - 1))); do [ $((i % 3)) = $j ] && printf '%s ' "$i"; done)
    measure "$n" 30 "$OUT/${n}_take.txt" '^TAKE_END$' "$n takes its share" \
        "ok=0; for i in $list; do chmod 0600 $D/v/f\$i && ok=\$((ok+1)); done; sync -f $MNT; echo TOOK=\$ok; echo TAKE_END"
    ck "$n took its share" "$(field "$OUT/${n}_take.txt" TOOK)" "$(echo $list | wc -w)"
done
[ $fails = 0 ] || abort take "a survivor could not take its share"

# ---- 2c. the comparison files (FRA_CMP, see the header): creator k (survivor k,
# k = 1, 2) allocates NC files in $D/c<k>, in parallel; their AGs from FIEMAP as
# V's; survivor 3-k truncates them after the kill
NC=${NC:-6}
CMP_DECL_S=${CMP_DECL_S:-60}
declare -A CMPAG CMPAGS_OF
if [ "${FRA_CMP:-1}" != 0 ]; then
    for k in 1 2; do
        n=${SURV[$k]}
        ( measure "$n" 30 "$OUT/C${k}_files.txt" '^CFILES_END$' "$n's comparison files" \
            "mkdir -p $D/c$k || exit 1; i=0; while [ \$i -lt $NC ]; do f=$D/c$k/c\$i; fallocate -l ${NF_MB}M \$f || break; echo CFILE \$i \$(stat -c %i \$f); i=\$((i+1)); done; sync -f $MNT; echo CFILES_END" ) > "$OUT/C${k}_files.out" 2>&1 &
    done
    wait
    for k in 1 2; do
        grep -aq '^ABORT' "$OUT/C${k}_files.out" && { cat "$OUT/C${k}_files.out"; abort cmpfiles "${SURV[$k]}'s comparison files were not captured"; }
        [ "$(cnt "$OUT/C${k}_files.txt" '^CFILE ')" = "$NC" ] || abort cmpfiles "${SURV[$k]} made $(cnt "$OUT/C${k}_files.txt" '^CFILE ') of $NC comparison files"
    done
    for k in 1 2; do
        n=${SURV[$k]}
        ( measure "$n" 60 "$OUT/C${k}_extents.txt" '^CEXT_END$' "$n's comparison files' extents" \
            "for i in \$(seq 0 $((NC - 1))); do filefrag -v $D/c$k/c\$i > /tmp/fragag_cext.txt 2>&1; echo CEXTRAW \$i \$(grep -c '^ *[0-9]*:' /tmp/fragag_cext.txt) \$(grep -m1 'blocks of' /tmp/fragag_cext.txt); echo CEXT \$i \$(awk -v off=$OFFB -v agb=$AGBLOCKS '\$1 ~ /^[0-9]+:\$/ {p=\$4; sub(/\\.\\.\$/, \"\", p); q=\$5; sub(/:\$/, \"\", q); print int((p - off) / agb); print int((q - off) / agb)}' /tmp/fragag_cext.txt | sort -un | tr '\n' ' '); done; echo CEXT_END" ) > "$OUT/C${k}_extents.out" 2>&1 &
    done
    wait
    for k in 1 2; do
        grep -aq '^ABORT' "$OUT/C${k}_extents.out" && { cat "$OUT/C${k}_extents.out"; abort cmpextents "${SURV[$k]}'s comparison extents were not captured"; }
        grep -a '^CEXTRAW ' "$OUT/C${k}_extents.txt" | grep -av "blocks of $BSIZE bytes" | head -1 | grep -q . && \
            abort cmpextents "filefrag reported comparison extents in other than $BSIZE-byte blocks ($OUT/C${k}_extents.txt)"
        while read -r _ i ags; do CMPAG[$k:$i]=$ags; done < <(grep -a '^CEXT ' "$OUT/C${k}_extents.txt")
        cnoext=0
        for i in $(seq 0 $((NC - 1))); do
            case "${CMPAG[$k:$i]:-}" in ''|*[!0-9\ ]*) cnoext=$((cnoext+1)) ;; esac
        done
        [ "$cnoext" = 0 ] || abort cmpextents "$cnoext of ${SURV[$k]}'s $NC comparison files have no AG read ($OUT/C${k}_extents.txt)"
        # the AGs survivor 3-k takes fresh grants of when it truncates creator k's files
        CMPAGS_OF[${SURV[$((3 - k))]}]=$(for i in $(seq 0 $((NC - 1))); do echo "${CMPAG[$k:$i]}"; done | tr ' ' '\n' | grep -v '^$' | sort -un | tr '\n' ' ')
        echo "STAGE comparison files of ${SURV[$k]} ($NC, $D/c$k): data extents in AGs [${CMPAGS_OF[${SURV[$((3 - k))]}]}], truncated by ${SURV[$((3 - k))]} after its declaration"
    done
fi

# ---- 3. V's unsynced load, and V's death
if [ "${FRAG_KEEP_KMSG:-1}" != 0 ]; then
    for n in "${SURV[@]}"; do
        FOLLOWING+=("$n")
        kmsg_follow_start "$n" "$MARK-FOLLOW" "$KFILE"
    done
fi
if [ "${FRAG_GRANT_TRACE:-1}" != 0 ]; then
    for n in "${SURV[@]}"; do
        TRACING+=("$n")
        measure "$n" 15 "$OUT/${n}_grant_trace.txt" '^TRACE=' "$n's AG grant trace" \
            "echo 1 > /sys/module/mxfs/parameters/dbg_ag_grant_trace; echo TRACE=\$(cat /sys/module/mxfs/parameters/dbg_ag_grant_trace)"
        [ "$(field "$OUT/${n}_grant_trace.txt" TRACE)" = 1 ] || abort trace "$n did not take dbg_ag_grant_trace=1 ($(cat "$OUT/${n}_grant_trace.txt"))"
    done
    echo "STAGE AG grant trace on: ${SURV[*]}"
fi
measure "$V" 30 "$OUT/V_load.txt" '^LOAD_STARTED$' "V's load" \
    "nohup setsid bash -c 'i=0; while :; do fallocate -l 1M $D/v/l\$i; i=\$((i+1)); done' </dev/null >/dev/null 2>&1 & echo LOAD_STARTED"
sleep 4
measure "$V" 20 "$OUT/V_load_n.txt" '^LOADN=' "V's load is writing" "echo LOADN=\$(ls -f $D/v | grep -c '^l')"
ckge "V's load made files" "$(field "$OUT/V_load_n.txt" LOADN)" 10
[ $fails = 0 ] || abort load "V's load did not run"
virsh -c qemu:///system destroy "$V" > "$OUT/destroy.txt" 2>&1 || abort kill "virsh destroy $V: $(cat "$OUT/destroy.txt")"
T_KILL=$(date +%s%3N)
echo "STAGE $V destroyed at host ms $T_KILL (+$(el)s)"

# ---- 4. the survivors' truncates, all at once
for j in 0 1 2; do
    n=${SURV[$j]}
    list=$(for i in $(seq 0 $((NF - 1))); do [ $((i % 3)) = $j ] && printf '%s ' "$i"; done)
    # creator 3-j's comparison files, once this node has declared the death itself
    # (CMPDECL <host ms> <polls>; polls = CMP_DECL_S x 5 means it never saw it)
    cmpcmd=""
    if [ "${FRA_CMP:-1}" != 0 ] && [ "$j" != 0 ]; then
        k=$(( 3 - j ))
        cmpcmd="( cw=0; until dmesg | sed -n '/$MARK/,\$p' | grep -aq 'heartbeat expired after'; do cw=\$((cw+1)); [ \$cw -ge $((CMP_DECL_S * 5)) ] && break; sleep 0.2; done; echo CMPDECL \$(date +%s%3N) \$cw; for i in \$(seq 0 $((NC - 1))); do ( t0=\$(date +%s%3N); truncate -s 0 $D/c$k/c\$i; rc=\$?; t1=\$(date +%s%3N); echo CMP $k \$i \$t0 \$t1 \$rc ) & done; wait ) & "
    fi
    ( measure "$n" 120 "$OUT/${n}_trunc.txt" '^TRUNC_END$' "$n's truncates" \
        "for i in $list; do ( t0=\$(date +%s%3N); truncate -s 0 $D/v/f\$i; rc=\$?; t1=\$(date +%s%3N); echo OP \$i \$t0 \$t1 \$rc ) & done; ${cmpcmd}wait; echo TRUNC_END" ) > "$OUT/${n}_trunc.out" 2>&1 &
done
wait
for n in "${SURV[@]}"; do
    grep -aq '^ABORT' "$OUT/${n}_trunc.out" && { cat "$OUT/${n}_trunc.out"; abort truncates "$n's truncates were not captured"; }
done
echo "STAGE truncates returned at +$(el)s"

# ---- 4b. the recovery has completed somewhere before the logs are read
# A truncate that needs nothing the victim held returns before the replay ends,
# so the logs read at once could hold no P163-RECOVERY-COMPLETE yet, and the lap
# failed that no survivor replayed
# (D-FOREIGN-REPLAY-AG-LAP-READS-SURVIVOR-LOGS-BEFORE-P163-AND-FINDS-NO-REPLAYER).
# Wait for the line on some survivor, bounded from the kill: detection at the
# longest window a node may run (17 checks, 34.8 s measured) plus twice the
# recovery's measured 7-9 s, 53 s.  None in that bound is an ABORT: the lap
# measured nothing, it is not a verdict on the replay.  LAP_WAIT_P163=0 reads at
# once, as before: the control.
P163_BOUND_MS=53000
if [ "${LAP_WAIT_P163:-1}" != 0 ]; then
    seen=""
    while [ -z "$seen" ]; do
        for n in "${SURV[@]}"; do
            # rs reports filt's status, not the remote command's: read a token
            if rs 10 "$n" "dmesg | sed -n '/$MARK/,\$p' | grep -aq 'P163-RECOVERY-COMPLETE slot=${SLOT[$V]} ' && echo P163_SEEN" | grep -q '^P163_SEEN$'; then
                seen=$n; break
            fi
        done
        [ -n "$seen" ] && break
        [ $(( $(date +%s%3N) - T_KILL )) -ge $P163_BOUND_MS ] && \
            abort recovery "no survivor logged P163-RECOVERY-COMPLETE for $V's slot ${SLOT[$V]} within ${P163_BOUND_MS} ms of the kill"
        sleep 2
    done
    echo "STAGE recovery complete on $seen by +$(( $(date +%s%3N) - T_KILL )) ms after the kill"
fi

# ---- 5. each survivor's kernel log since the mark, on its own clock
for n in "${SURV[@]}"; do
    measure "$n" 30 "$OUT/${n}_kmsg.txt" '^KMSG_END$' "$n's kernel log since the mark" \
        "echo CLK \$(date +%s%3N) \$(cut -d' ' -f1 /proc/uptime); dmesg | sed -n '/$MARK/,\$p' | grep -a 'P163-RECOVERY-COMPLETE\|PROBE-A AG-META-WRITE-NOT-HELD\|PROBE-A-REPLAY\|P-AG-FRESH-GRANT\|P-RMAN-AGS \|heartbeat expired after\|no longer responding\|Filesystem has been shut down\|Corruption\|BUG:\|Oops' | cut -c1-500; echo KMSG_END"
done
trace_off
if [ "${#FOLLOWING[@]}" -gt 0 ]; then
    for n in "${FOLLOWING[@]}"; do
        ( rs 60 "$n" "gzip -c $KFILE > /src/$(basename "$PWD")/$OUT/kmsg_${n}_fromnode.gz" >/dev/null 2>&1 ) &
    done
    wait
    for n in "${FOLLOWING[@]}"; do
        [ -s "$OUT/kmsg_${n}_fromnode.gz" ] && echo "  INFO $n's whole kernel log from before V's load is in $OUT/kmsg_${n}_fromnode.gz" \
            || echo "  WARN $n's whole kernel log was not copied into $OUT"
    done
    follow_stop
fi
# host ms of a kernel line of node n: its [uptime] through the node's CLK line,
# then the node's clock offset
kms() {  # kms <node> <kernel seconds>
    local f="$OUT/$1_kmsg.txt" w u
    read -r _ w u < <(grep -a '^CLK ' "$f" | head -1)
    python3 -c "print(int(round($w - ($u - $2) * 1000 - $(clock_off "$1"))))"
}
R=""; RC_LINE=""
for n in "${SURV[@]}"; do
    l=$(grep -a "P163-RECOVERY-COMPLETE slot=${SLOT[$V]} " "$OUT/${n}_kmsg.txt" | tail -1)
    [ -n "$l" ] && { R=$n; RC_LINE=$l; }
done
[ -n "$R" ] || { echo "  no survivor logged P163-RECOVERY-COMPLETE for $V's slot ${SLOT[$V]}"; fails=$((fails+1)); }
if [ -n "$R" ]; then
    rc_k=$(sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p' <<<"$RC_LINE")
    total=$(grep -aoE 'total=[0-9]+' <<<"$RC_LINE" | cut -d= -f2)
    T_RC=$(kms "$R" "$rc_k")
    T_ENTRY=$(( T_RC - total ))
    echo "STAGE replayer $R: recovery complete at host ms $T_RC (+$(( T_RC - T_KILL )) ms after the kill), ladder entry $T_ENTRY (total=$total)"
    # the AGs the replay wrote: PROBE-A on the replayer between the kill and the ladder entry,
    # PROBE-A-REPLAY where the module reports a replay's image apart (probe_a_replay_apart)
    REPLAY_AGS=$(grep -a 'PROBE-A AG-META-WRITE-NOT-HELD\|PROBE-A-REPLAY' "$OUT/${R}_kmsg.txt" | while read -r line; do
        k=$(sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p' <<<"$line"); t=$(kms "$R" "$k")
        [ "$t" -ge "$T_KILL" ] && [ "$t" -le "$T_ENTRY" ] && grep -aoE 'agno=[0-9]+' <<<"$line" | cut -d= -f2
    done | sort -un | tr '\n' ' ')
    echo "STAGE AGs the replay wrote (PROBE-A on $R): [${REPLAY_AGS}]; its PROBE-A lines recov=1 $(cnt "$OUT/${R}_kmsg.txt" 'PROBE-A AG-META-WRITE-NOT-HELD.* recov=1') recov=0 $(cnt "$OUT/${R}_kmsg.txt" 'PROBE-A AG-META-WRITE-NOT-HELD.* recov=0') replay $(cnt "$OUT/${R}_kmsg.txt" 'PROBE-A-REPLAY')"
fi
# the AGs the victim held at death, from the fence-time manifest (P-RMAN-AGS, printed
# by the survivor that wrote it, the replayer first); the comparison grants are classed by it
HELD_AGS=""; HELD_HI=""; HELD_ON=""
for n in ${R:+"$R"} "${SURV[@]}"; do
    l=$(grep -a 'P-RMAN-AGS ' "$OUT/${n}_kmsg.txt" 2>/dev/null | tail -1)
    [ -n "$l" ] || continue
    m=$(grep -aoE 'ag_mask=0x[0-9a-f]+' <<<"$l" | cut -d= -f2)
    HELD_HI=$(grep -aoE 'ag_hi=[0-9]+' <<<"$l" | cut -d= -f2)
    HELD_AGS=$(python3 -c "m = int('${m:-0x0}', 16); print(' '.join(str(i) for i in range(64) if m >> i & 1))")
    HELD_ON=$n
    break
done
if [ -n "$HELD_ON" ]; then
    echo "STAGE AGs the victim held at death (P-RMAN-AGS on $HELD_ON): [${HELD_AGS}] ag_hi=${HELD_HI:-?}"
else
    echo "STAGE AGs the victim held at death: no survivor printed P-RMAN-AGS (a build before the probe), comparisons unclassed"
fi

# ---- 5b. the grants (FRAG_GRANT_TRACE): each non-replayer's first fresh grant
# of each AG after the kill, on its own clock, against the ladder entry
declare -A GFIRST GWAIT
early_grant=0; cmp_held=0; cmp_free=0; cmp_free_late=0
# the staged comparison (FRA_CMP): grants of the creators' AGs, the victim not holding them
cmpc_free=0; cmpc_win=0; cmpc_late=0; cmpc_pre=0
if [ -n "$R" ] && [ "${FRAG_GRANT_TRACE:-1}" != 0 ]; then
    for n in "${SURV[@]}"; do
        [ "$n" = "$R" ] && continue
        decl=""
        l=$(grep -a 'heartbeat expired after' "$OUT/${n}_kmsg.txt" | head -1)
        [ -n "$l" ] && decl=$(kms "$n" "$(sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p' <<<"$l")")
        while read -r line; do
            k=$(sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p' <<<"$line"); t=$(kms "$n" "$k")
            [ "$t" -ge "$T_KILL" ] || continue
            a=$(grep -aoE ' ag=[0-9]+' <<<"$line" | head -1 | cut -d= -f2)
            if [ -n "$a" ] && [ -z "${GFIRST[$n:$a]:-}" ]; then
                GFIRST[$n:$a]=$t
                GWAIT[$n:$a]=$(grep -aoE 'wait_ms=[0-9]+' <<<"$line" | head -1 | cut -d= -f2)
            fi
        done < <(grep -a 'P-AG-FRESH-GRANT' "$OUT/${n}_kmsg.txt")
        for key in "${!GFIRST[@]}"; do
            [ "${key%%:*}" = "$n" ] || continue
            a=${key#*:}; t=${GFIRST[$key]}
            case " $REPLAY_AGS " in
            *" $a "*)
                echo "  GRANT $n AG$a (replayed): +$(( t - T_KILL )) ms after the kill, $(( t - T_ENTRY )) ms from the ladder entry"
                [ "$t" -lt $(( T_ENTRY - ERR_MS )) ] && early_grant=$((early_grant+1)) ;;
            *)
                held=unknown
                if [ -n "$HELD_ON" ]; then
                    case " $HELD_AGS " in *" $a "*) held=yes ;; *) held=no ;; esac
                    [ "$a" -ge 64 ] && held=unknown
                fi
                case $held in
                yes) cmp_held=$((cmp_held+1)) ;;
                no) cmp_free=$((cmp_free+1)); [ "$t" -ge $(( T_ENTRY - ERR_MS )) ] && cmp_free_late=$((cmp_free_late+1)) ;;
                esac
                staged=""
                case " ${CMPAGS_OF[$n]:-} " in
                *" $a "*)
                    staged=", staged comparison"
                    if [ "$held" = no ]; then
                        cmpc_free=$((cmpc_free+1))
                        if [ "$t" -ge $(( T_ENTRY - ERR_MS )) ]; then cmpc_late=$((cmpc_late+1))
                        elif [ -n "$decl" ] && [ "$t" -ge "$decl" ]; then cmpc_win=$((cmpc_win+1))
                        else cmpc_pre=$((cmpc_pre+1)); fi
                    fi ;;
                esac
                echo "  GRANT $n AG$a (not replayed, comparison, held by the victim at death: $held$staged): +$(( t - T_KILL )) ms after the kill, $(( t - T_ENTRY )) ms from the ladder entry${decl:+, $(( t - decl )) ms after $n declared the death}, wait_ms=${GWAIT[$n:$a]:-?}" ;;
            esac
        done
    done
    echo "STAGE comparison grants: in AGs the victim held at death $cmp_held; in AGs it did not hold $cmp_free, of them held back to the ladder entry $cmp_free_late"
    if [ "${FRA_CMP:-1}" != 0 ]; then
        # the item-(b) reading: a grant inside [own declaration, ladder entry) of an AG
        # the victim did not hold is the per-AG exclusion; all of them at or after the
        # entry is a hold of more than the victim's grants
        if [ "$cmpc_win" -gt 0 ]; then dec="PER-AG: $cmpc_win grant(s) of a live peer's AG between the declaration and the ladder entry"
        elif [ "$cmpc_late" -gt 0 ]; then dec="HELD: every staged comparison grant ($cmpc_late) waited to the ladder entry"
        else dec="UNDECIDED: no staged comparison grant inside or after the window"; fi
        echo "STAGE staged comparison: grants of the creators' AGs the victim did not hold $cmpc_free (before the declaration $cmpc_pre, between it and the ladder entry $cmpc_win, at or after the entry $cmpc_late): $dec"
    fi
fi

# ---- 6. the verdict
exposed=0; early=0; bad=0; tot=0; maxms=0; nogrant=0
for j in 0 1 2; do
    n=${SURV[$j]}
    off=$(clock_off "$n")
    while read -r _ i t0 t1 rc; do
        tot=$((tot+1)); [ "$rc" = 0 ] || bad=$((bad+1))
        h0=$(( t0 - off )); h1=$(( t1 - off ))
        [ $((t1 - t0)) -gt $maxms ] && maxms=$((t1 - t0))
        [ -n "$R" ] && [ "$n" != "$R" ] || continue
        inrep=""
        for a in ${AGOF[$i]}; do
            case " $REPLAY_AGS " in *" $a "*) inrep="$inrep $a" ;; esac
        done
        [ -n "$inrep" ] || continue
        if [ "$h0" -lt "$T_ENTRY" ]; then
            exposed=$((exposed+1))
            if [ "${FRAG_GRANT_TRACE:-1}" != 0 ]; then
                for a in $inrep; do
                    [ -n "${GFIRST[$n:$a]:-}" ] || nogrant=$((nogrant+1))
                done
            fi
            if [ "$h1" -lt $(( T_ENTRY - ERR_MS )) ]; then
                early=$((early+1))
                echo "  EARLY $n truncated f$i (AG${inrep}) by host ms $h1, $(( T_ENTRY - h1 )) ms before the replay's ladder entry"
            fi
        fi
    done < <(grep -a '^OP ' "$OUT/${n}_trunc.txt")
done
echo "STAGE truncates: $tot of $NF, failed=$bad, in a replayed AG issued during the replay by a non-replayer: $exposed, completed before it ended: $early"
echo "max_stall_ms=$maxms"
ctot=0; cbad=0; cmaxms=0
if [ "${FRA_CMP:-1}" != 0 ]; then
    for j in 1 2; do
        n=${SURV[$j]}
        off=$(clock_off "$n")
        read -r _ dms dpolls < <(grep -a '^CMPDECL ' "$OUT/${n}_trunc.txt" | head -1)
        if [ -z "${dpolls:-}" ]; then echo "  CMP $n: no CMPDECL line"
        elif [ "$dpolls" -ge $((CMP_DECL_S * 5)) ]; then echo "  CMP $n: never saw its own declaration in ${CMP_DECL_S} s; its comparison truncates ran after that wait"
        else echo "  CMP $n: own declaration seen at host ms $(( dms - off )) (+$(( dms - off - T_KILL )) ms after the kill${T_ENTRY:+, $(( dms - off - T_ENTRY )) ms from the ladder entry}), $dpolls poll(s)"; fi
        while read -r _ k i t0 t1 rc; do
            ctot=$((ctot+1)); [ "$rc" = 0 ] || cbad=$((cbad+1))
            [ $((t1 - t0)) -gt $cmaxms ] && cmaxms=$((t1 - t0))
        done < <(grep -a '^CMP [0-9]' "$OUT/${n}_trunc.txt")
    done
    echo "STAGE comparison truncates: $ctot of $((2 * NC)), failed=$cbad, longest ${cmaxms} ms"
fi
[ "$nogrant" = 0 ] || abort grant-trace "$nogrant exposed truncate/AG pair(s) show no fresh grant of that AG after the kill on the truncating node: the grant trace measured nothing"
if [ -n "$R" ] && [ "$exposed" = 0 ]; then
    echo "  no survivor other than the replayer changed an AG the replay was writing, so nothing here tests the exclusion"
    echo "RESULT: VACUOUS label=$LABEL stage=no-overlap wall=$(el)s evidence=$OUT"
    exposed_vac=1
else
    exposed_vac=0
    [ -n "$R" ] && echo "EXPOSED: $exposed truncate(s) by live survivors in AGs [$REPLAY_AGS] were issued while $R replayed $V's slice"
fi
ck "every survivor truncate was captured" "$tot" "$NF"
ck "every truncate returned 0" "$bad" 0
if [ "${FRA_CMP:-1}" != 0 ]; then
    ck "every comparison truncate was captured" "$ctot" "$((2 * NC))"
    ck "every comparison truncate returned 0" "$cbad" 0
fi
ck "no live survivor changed a replayed AG before the replay ended" "$early" 0
[ "${FRAG_GRANT_TRACE:-1}" != 0 ] && [ -n "$R" ] && \
    ck "no live survivor was granted a replayed AG before the replay ended (P-AG-FRESH-GRANT)" "$early_grant" 0
[ -n "$R" ] && ck "$R reported its replay's AG header images apart (PROBE-A-REPLAY), none as an unheld write" \
    "$(cnt "$OUT/${R}_kmsg.txt" 'PROBE-A AG-META-WRITE-NOT-HELD.* recov=1')" 0
for n in "${SURV[@]}"; do
    # a node that is not replaying writes an AG header only under its own grant
    [ "$n" = "$R" ] || ck "$n (not the replayer) wrote no AG header without its grant" \
        "$(cnt "$OUT/${n}_kmsg.txt" 'PROBE-A AG-META-WRITE-NOT-HELD')" 0
    ck "$n did not shut down" "$(cnt "$OUT/${n}_kmsg.txt" 'Filesystem has been shut down\|Corruption')" 0
    ck "$n: zero BUG / Oops" "$(cnt "$OUT/${n}_kmsg.txt" '[^E]BUG:\|^BUG:\|Oops')" 0
done
# the volume, offline
for n in "${SURV[@]}"; do
    measure "$n" 70 "$OUT/${n}_umount.txt" '^UMOUNT_RC=' "$n's unmount" "timeout 60 umount $MNT; echo UMOUNT_RC=\$?"
    ck "$n unmounted" "$(field "$OUT/${n}_umount.txt" UMOUNT_RC)" 0
done
measure "${SURV[0]}" 180 "$OUT/chk.txt" '^CHK_RC=' "chk_mxfs of the volume" \
    "timeout 170 /src/$(basename "$PWD")/tools/chk_mxfs -n $DEV > /tmp/fragag_chk.txt 2>&1; echo CHK_RC=\$?; tail -5 /tmp/fragag_chk.txt"
ck "chk_mxfs finds the volume clean" "$(field "$OUT/chk.txt" CHK_RC)" 0
scripts/lab_power.sh up "$V" > "$OUT/victim_up.txt" 2>&1 || echo "  INFO $V did not come back up: $(tail -1 "$OUT/victim_up.txt")"

[ "$exposed_vac" = 1 ] && [ $fails = 0 ] && exit 3
if [ $fails = 0 ]; then
    echo "LAP foreign_replay_ag PASS: $exposed live truncate(s) in replayed AGs all waited for the replay ($R, $(( T_ENTRY - T_KILL )) ms after the kill); chk clean"
else
    echo "LAP foreign_replay_ag FAIL: $fails check(s) failed (exposed=$exposed early=$early failed_ops=$bad replayer=${R:-none})"
fi
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
