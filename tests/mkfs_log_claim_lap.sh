#!/bin/bash
# tests/mkfs_log_claim_lap.sh <label>
#
# D-1CAW4K-CLUSTER-OPS-TIMING-OVER-10S-WITH-A-5S-MOUNT-GAP, Q2's proof: a format that leaves the XFS log slices as the
# previous filesystem wrote them (mkfs_mxfs -L claim) loses nothing and replays nothing old, because every slice is
# recorded INIT_REQUIRED and its first claimant zeroes and proves it before anything reads it
# (docs/slice-lifecycle.md).  The control is the same lap with -L zero (mkfs zeroes the log area itself).
#
# SHAPE (two nodes from the pool, MXFS_CONFIG; every step a real one, nothing forged):
#   1. power up, prep (a default format U1), both nodes mounted; both write and delete files, the last ones never
#      synced, and both are destroyed at once: both slices hold U1's genuine, dirty log.
#   2. power up; on A: count U1's log record headers per slice (tools/slice_image.py scan) -- slots 0 and 1 >= 50.
#   3. on A: format U2 with MKFS_ARGS (tests/setup/prep_fs.sh, MXFS_MKFS_OPTS), then count U1's headers again.
#      -L claim: they are still there (the format left them: EXPOSED); -L zero: none.
#   4. A then B load and mount U2 (tests/setup/prep_node.sh, the device found by U2's fsid); each mount's window must
#      carry 'P-SLIFE slot=N slice=N before=INIT_REQUIRED after=READY' and no refusal, legacy, mismatched-uuid or
#      corruption line; then U1's headers on the two claimed slices read 0 (the claim zeroed them).
#   5. peer recovery: B writes a witness (a directory and 40 files, synced) and is destroyed; A must list all 40 and
#      read the last one's content (it replays B's slice).
#   6. B powered up and mounted again; B unmounts.  Own-slice recovery: A writes a second witness, synced, and is
#      destroyed; A powered up and mounted alone must list all 40 and read the last one.
#   6b. before any mount has adopted a dead slot: A unmounts (no P-DEPART-UNCLEAN line) and a cold chk_mxfs -n of U2
#      exits 0 -- the verdict; A mounts again for step 6's own-slice part.
#   7. A unmounts; its departure after the adoption is recorded, not graded (a node whose mount adopted a dead slot
#      departs unclean today: D-OWN-SLOT-RECOVERY-THEN-UNMOUNT-DEPARTS-UNCLEAN, which grades it).
# Every collected kernel window and post-boot journal: no shutdown, BUG, Oops, mismatched uuid, corruption line.
#
# Env: MKFS_ARGS ('-L claim' the fix, '-L zero' the control; required), MXFS_CONFIG (default 2/disk/caw/direct4k),
#      MXFS_NODE_LIST or MXFS_POOL_NODES (two nodes, from the lap queue's #@pool 2).
# Prints STAGE / CHECK lines and 'RESULT: PASS|FAIL|ABORT label=...'; exit 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS (the
#   claim arm's format left no U1 header to prove anything with).
#
# Bound (derived): power-ups 3 x 102 s (+ the host power lock, recorded and taken out by lap_wait_bounded) + prep 86
#   (boot_scan_kill_lap's measured bound) + dirtying 60 + format 120 + 5 mounts x 180 + peer recovery wait 120 +
#   scans 4 x 60 + chk 130 + log captures 160 = 2122 s; line bound 2170 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
MKFS_ARGS=${MKFS_ARGS:?MKFS_ARGS (-L claim the fix, -L zero the control)}
# the attached spelling (-Lclaim) is what a lap-queue line can carry: tests/lap_queue.sh splits on spaces
case "$MKFS_ARGS" in '-L claim'|-Lclaim) ARM=claim ;; '-L zero'|-Lzero) ARM=zero ;; *) echo "RESULT: ABORT label=$LABEL stage=args MKFS_ARGS must be '-L claim' / -Lclaim or '-L zero' / -Lzero"; exit 2 ;; esac
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
[ -n "$MXFS_NODE_LIST" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no MXFS_NODE_LIST / MXFS_POOL_NODES"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct4k}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes MXFS_NODE_LIST names ${#ALL[@]} nodes, the lap needs 2"; exit 2; }
A=${ALL[0]}; B=${ALL[1]}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
MNT=/mnt/shared
SI=/src/$TREE/tools/slice_image.py
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_mkfslogclaim_${ARM}_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
# the module the queue pinned (a path the nodes see: /mxfs/evidence/modules is mounted there), else the tree's
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
FAULTRX='shutting down filesystem|Shutting down filesystem|BUG:|Oops|mismatched uuid|[Cc]orruption|P-SLIFE-REFUSED|P-SLIFE-LEGACY|P-SLIFE-ZERO-READBACK|P-SLIFE-ZERO-IO|P227-FR-ATOMIC-SKIP|P227-FR-TORN|P241-RECOV-TERMINAL|P240-QUAR'
echo "=== mkfs_log_claim_lap label=$LABEL arm=$ARM mkfs_args='$MKFS_ARGS' config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

power_up() {  # <tag> <node>...
    local tag=$1; shift
    lap_wait_bounded 102 $((102 + 240)) "$OUT/power_$tag.waits" scripts/lab_power.sh up "$@" < /dev/null > "$OUT/power_$tag.log" 2>&1
    local urc=$?
    echo "STAGE power-up $tag ($*) rc=$urc wall=$(el)s waited=$(lap_wait_total "$OUT/power_$tag.waits")s"
    [ $urc = 0 ] || abort "power-$tag" "power-up of $* rc=$urc ($OUT/power_$tag.log)"
    for n in "$@"; do ensure_src_or_abort "$n"; done
}
destroy() {  # <node>...
    local n st
    for n in "$@"; do timeout 20 virsh -c qemu:///system destroy "$n" > "$OUT/destroy_$n.txt" 2>&1 & done
    wait
    for n in "$@"; do
        st=$(timeout 15 virsh -c qemu:///system domstate "$n" 2>/dev/null | head -1)
        [ "$st" = "shut off" ] || abort destroy "$n is '$st' after virsh destroy"
    done
}
dev_by_fsid_into() {  # <var> <node> <fsid> <tag>
    # right after a power-up the LUN can still be logging in (lapq_mlc2 lap 3: XDEV= on test25 186 s after power-up
    # began): the scan is retried on the node every 2 s for 20 s before it answers empty
    measure "$2" 40 "$OUT/dev_$4.txt" '^XDEV=' "$2's device with fsid $3" \
        "t=0; while [ \$t -lt 10 ]; do for c in /dev/mapper/* /dev/sd[a-z] /dev/sd[a-z][a-z]; do [ -b \"\$c\" ] || continue; case \"\$c\" in /dev/mapper/control) continue ;; esac; sh /src/$TREE/tests/setup/dev_identity.sh \"\$c\" | grep -q ' fsid=$3 ' && { echo XDEV=\$c; exit 0; }; done; sleep 2; t=\$((t + 1)); done; echo XDEV="
    printf -v "$1" '%s' "$(field "$OUT/dev_$4.txt" XDEV)"
    [ -n "${!1}" ] || abort "dev-$4" "no block device on $2 carries fsid $3"
}
fsid_of_into() {  # <var> <node> <dev> <tag>
    measure "$2" 20 "$OUT/ident_$4.txt" '^IDENT ' "$2's LUN identity" \
        "echo $(base64 -w0 < tests/setup/dev_identity.sh) | base64 -d | sh -s '$3'"
    printf -v "$1" '%s' "$(grep -a '^IDENT ' "$OUT/ident_$4.txt" | tail -1 | sed -n 's/.* fsid=\([^ ]*\).*/\1/p')"
    case "${!1}" in ''|none|unreadable) abort "ident-$4" "no MXFS fsid on $2's $3: $(tail -1 "$OUT/ident_$4.txt")" ;; esac
}
scan_into() {  # <var0> <var1> <dev> <uuid> <tag> [current|foreign]: headers in slots 0 and 1 whose uuid is (current)
    # or is not (foreign) <uuid>, read on A through the geometry the device's envelope names now
    local fld=${6:-current}
    rsx 60 "$A" "python3 $SI scan $3 $4 --dev" > "$OUT/scan_$5.txt" 2>&1
    capture_require "$OUT/scan_$5.txt" '^slot=[0-9]+ headers=' "the slice scan ($5) on $A"
    printf -v "$1" '%s' "$(grep -a '^slot=0 ' "$OUT/scan_$5.txt" | grep -oE "$fld=[0-9]+" | cut -d= -f2)"
    printf -v "$2" '%s' "$(grep -a '^slot=1 ' "$OUT/scan_$5.txt" | grep -oE "$fld=[0-9]+" | cut -d= -f2)"
    echo "STAGE scan $5: $fld headers (vs $4) slot0=${!1:-?} slot1=${!2:-?}"
}
mount_node() {  # <node> <dev> <tag>: load + mount U2, the window's lines checked
    local mk="MLC-$3-$LABEL-$$"
    rsx 200 "$1" "echo '$mk' > /dev/kmsg; MXFS_DEV='$2' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1" > "$OUT/mount_$3.txt"
    prep_require "$OUT/mount_$3.txt" "the mount ($3) on $1"
    window_into "$OUT/win_$3.txt" "$1" 40 "$mk"
    echo "STAGE mount $3 on $1: $(grep -a 'P-SLIFE slot=' "$OUT/win_$3.txt" | tail -1 | sed 's/.*MXFS: //' | cut -c1-160)"
}

# ---- 1. U1, genuinely dirty on both slices
power_up u1 "$A" "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s $(grep -am1 'prep OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
[ $prc = 0 ] || abort prep "prep_cluster rc=$prc"
DEV=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] || abort device "$A has no mxfs mount at $MNT after the prep"
rs 30 "$A" "python3 $SI geom $DEV" > "$OUT/geom_u1.txt"
U1=$(sed -n 's/^sb_uuid=//p' "$OUT/geom_u1.txt")
[ -n "$U1" ] || abort geom "no sb_uuid for U1 on $A"
fsid_of_into F1 "$A" "$DEV" u1
echo "STAGE U1 uuid=$U1 fsid=$F1 dev=$DEV"
for h in "$A" "$B"; do
    rsx 120 "$h" "mkdir -p $MNT/fill_$h && cd $MNT/fill_$h && for i in \$(seq 1 3000); do true > f\$i; done; sync -f $MNT; for i in \$(seq 1 2 3000); do rm -f f\$i; done; sync -f $MNT; for i in \$(seq 3001 3500); do true > f\$i; done; ls | wc -l" > "$OUT/fill_$h.txt" 2>&1 &
done
wait
capture_require "$OUT/fill_$A.txt" '^[0-9]+$' "the slice fill on $A"
capture_require "$OUT/fill_$B.txt" '^[0-9]+$' "the slice fill on $B"
destroy "$A" "$B"
echo "STAGE both slices filled ($(tail -1 "$OUT/fill_$A.txt")/$(tail -1 "$OUT/fill_$B.txt") files), $A and $B destroyed at once (+$(el)s)"

# ---- 2. U1's records on the platter
power_up u1b "$A" "$B"
dev_by_fsid_into ADEV "$A" "$F1" a_u1
scan_into o0 o1 "$ADEV" "$U1" before_format
ckge "U1 left records in slot 0's slice" "${o0:-0}" 50
ckge "U1 left records in slot 1's slice" "${o1:-0}" 50
[ $fails = 0 ] || abort fill "the fill left too few U1 records to test with"

# ---- 3. U2 with the arm's mkfs
# U2 takes U1's slice count, so its slices lie exactly over U1's (lapq_mlc1: run.sh's prep made 4 slices of 64 MiB,
# a 32-slice U2 put its log elsewhere and U1's records outside every U2 slice)
NSL=$(sed -n 's/^log_node_count=//p' "$OUT/geom_u1.txt")
[ -n "$NSL" ] || abort geom "no log_node_count for U1"
rsx 150 "$A" "MXFS_DEV=$ADEV MXFS_LOG_SLICES=$NSL MXFS_MKFS_OPTS='$MKFS_ARGS' MXFS_TOOLS_DIR=/src/$TREE/tools MXFS_REPO=/src/$TREE bash /src/$TREE/tests/setup/prep_fs.sh 2>&1 | tail -3" > "$OUT/format.txt" 2>&1
capture_require "$OUT/format.txt" '^(FS_PREP_OK|FS_PREP_FAIL)' "the U2 format on $A"
ck "U2 formatted by $A with $MKFS_ARGS" "$(cnt "$OUT/format.txt" 'FS_PREP_OK')" 1
rs 30 "$A" "python3 $SI geom $ADEV" > "$OUT/geom_u2.txt"
U2=$(sed -n 's/^sb_uuid=//p' "$OUT/geom_u2.txt")
[ -n "$U2" ] && [ "$U2" != "$U1" ] || abort geom "U2 uuid '$U2' missing or equal to U1"
fsid_of_into F2 "$A" "$ADEV" u2
scan_into p0 p1 "$ADEV" "$U1" after_format
exposed=0
if [ "$ARM" = claim ]; then
    [ "${p0:-0}" -ge 50 ] && [ "${p1:-0}" -ge 50 ] && exposed=1
    echo "STAGE claim arm: the format left U1's records in place: slot0=${p0:-?} slot1=${p1:-?} exposed=$exposed"
else
    ck "zero arm: the format zeroed slot 0's U1 records" "${p0:-x}" 0
    ck "zero arm: the format zeroed slot 1's U1 records" "${p1:-x}" 0
fi

# ---- 4. both nodes mount U2: the claim brings each slice to READY first
mount_node "$A" "$ADEV" a1
dev_by_fsid_into BDEV "$B" "$F2" b_u2
mount_node "$B" "$BDEV" b1
for t in a1 b1; do
    ck "$t: the claim took the slice INIT_REQUIRED -> READY" "$(grep -acE 'P-SLIFE slot=[0-9]+ slice=[0-9]+ before=INIT_REQUIRED after=READY' "$OUT/win_$t.txt")" 1
    ck "$t: no refusal / legacy / uuid / corruption / shutdown line" "$(grep -acE "$FAULTRX" "$OUT/win_$t.txt")" 0
done
# every record that is not U2's -- U1's or any older incarnation's -- gone from the two CLAIMED slices (the slots the
# mounts' P-SLIFE lines name; an unclaimed slice keeps what the format left, by design)
SA=$(grep -aoE 'P-SLIFE slot=[0-9]+ slice=[0-9]+ before=' "$OUT/win_a1.txt" | head -1 | sed 's/.*slice=\([0-9]*\).*/\1/')
SB=$(grep -aoE 'P-SLIFE slot=[0-9]+ slice=[0-9]+ before=' "$OUT/win_b1.txt" | head -1 | sed 's/.*slice=\([0-9]*\).*/\1/')
[ -n "$SA" ] && [ -n "$SB" ] || abort slots "no claimed slice in the first mounts' P-SLIFE lines (A='$SA' B='$SB')"
rsx 60 "$A" "python3 $SI scan $ADEV $U2 --dev" > "$OUT/scan_after_claims.txt" 2>&1
capture_require "$OUT/scan_after_claims.txt" '^slot=[0-9]+ headers=' "the slice scan (after_claims) on $A"
q0=$(grep -a "^slot=$SA " "$OUT/scan_after_claims.txt" | grep -oE 'foreign=[0-9]+' | cut -d= -f2)
q1=$(grep -a "^slot=$SB " "$OUT/scan_after_claims.txt" | grep -oE 'foreign=[0-9]+' | cut -d= -f2)
echo "STAGE scan after_claims: other incarnations' headers in A's slice $SA=${q0:-?} B's slice $SB=${q1:-?}"
ck "A's claimed slice $SA holds no other incarnation's record" "${q0:-x}" 0
ck "B's claimed slice $SB holds no other incarnation's record" "${q1:-x}" 0

# ---- 5. peer recovery of B's slice by A
rsx 60 "$B" "mkdir -p $MNT/w_b && cd $MNT/w_b && for i in \$(seq 1 40); do echo wb\$i > f\$i; done; sync -f $MNT/w_b; echo WB_DONE" > "$OUT/witness_b.txt" 2>&1
capture_require "$OUT/witness_b.txt" '^WB_DONE' "the witness on $B"
destroy "$B"
echo "STAGE $B destroyed with its witness synced (+$(el)s)"
MKP="MLC-peer-$LABEL-$$"
rsx 150 "$A" "echo '$MKP' > /dev/kmsg; n=0; for t in \$(seq 1 60); do n=\$(timeout 30 ls $MNT/w_b 2>/dev/null | wc -l); [ \"\$n\" = 40 ] && break; sleep 2; done; echo PEER_N=\$n; echo PEER_F40=\$(timeout 30 cat $MNT/w_b/f40 2>/dev/null)" > "$OUT/peer.txt" 2>&1
capture_require "$OUT/peer.txt" '^PEER_N=' "the peer-recovery read on $A"
window_into "$OUT/win_peer.txt" "$A" 40 "$MKP"
ck "peer recovery: $A lists all 40 of $B's witness files" "$(field "$OUT/peer.txt" PEER_N)" 40
ck "peer recovery: the last witness file has its content" "$(field "$OUT/peer.txt" PEER_F40)" wb40
ck "peer recovery: no refusal / uuid / corruption / shutdown line on $A" "$(grep -acE "$FAULTRX" "$OUT/win_peer.txt")" 0

# ---- 6. B back; then A's own slice
power_up b2 "$B"
dev_by_fsid_into BDEV "$B" "$F2" b_u2b
mount_node "$B" "$BDEV" b2
ck "b2: no refusal / uuid / corruption / shutdown line" "$(grep -acE "$FAULTRX" "$OUT/win_b2.txt")" 0
value_now_into urc "$B" 110 "$OUT/umount_b.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $B" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
ck "$B unmounted" "${urc#UMOUNT_RC=}" 0
# ---- 6b. the cold check, here, before any mount adopts a dead slot: a node whose mount adopted one (A's own-slice
# recovery below, or a lone node recovering a peer) departs unclean with its heartbeat record ACTIVE
# (D-OWN-SLOT-RECOVERY-THEN-UNMOUNT-DEPARTS-UNCLEAN, lapq_mlc2/mlc3, both -L arms), and chk after that can only say
# rc 8 'not a verdict'.  At this point every slice the volume has used was claimed from INIT_REQUIRED, B's was
# replayed by A as a live member, and both nodes leave by ordinary unmounts: the chk is the verdict on U2.
departure_into() {  # <var> <node> <tag>: unmount <node>, its departure window kept, unclean lines counted
    local mk="MLC-umount-$3-$LABEL-$$" u
    rs 15 "$2" "echo '$mk' > /dev/kmsg" > /dev/null
    value_now_into u "$2" 110 "$OUT/umount_$3.txt" '^UMOUNT_RC=[0-9]+$' "the unmount ($3) on $2" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    ck "$2 unmounted ($3)" "${u#UMOUNT_RC=}" 0
    window_into "$OUT/win_umount_$3.txt" "$2" 40 "$mk"
    printf -v "$1" '%s' "$(grep -ac 'P-DEPART-UNCLEAN' "$OUT/win_umount_$3.txt")"
}
departure_into a_unclean1 "$A" a1
ck "$A's unmount before any adoption departed clean (no P-DEPART-UNCLEAN line)" "$a_unclean1" 0
rsx 130 "$A" "timeout 120 /src/$TREE/tools/chk_mxfs -n $ADEV > /tmp/mlc_chk.txt 2>&1; echo CHK_RC=\$?; tail -5 /tmp/mlc_chk.txt; rm -f /tmp/mlc_chk.txt" > "$OUT/chk.txt" 2>&1
capture_require "$OUT/chk.txt" '^CHK_RC=' "the cold chk_mxfs on $A"
ck "cold chk_mxfs -n of U2" "$(field "$OUT/chk.txt" CHK_RC)" 0
mount_node "$A" "$ADEV" a1b
ck "a1b: no refusal / uuid / corruption / shutdown line" "$(grep -acE "$FAULTRX" "$OUT/win_a1b.txt")" 0
rsx 60 "$A" "mkdir -p $MNT/w_a && cd $MNT/w_a && for i in \$(seq 1 40); do echo wa\$i > f\$i; done; sync -f $MNT/w_a; echo WA_DONE" > "$OUT/witness_a.txt" 2>&1
capture_require "$OUT/witness_a.txt" '^WA_DONE' "the witness on $A"
destroy "$A"
echo "STAGE $A destroyed alone with its witness synced (+$(el)s)"
power_up a2 "$A"
dev_by_fsid_into ADEV "$A" "$F2" a_u2b
mount_node "$A" "$ADEV" a2
rsx 60 "$A" "echo OWN_N=\$(ls $MNT/w_a 2>/dev/null | wc -l) OWN_F40=\$(cat $MNT/w_a/f40 2>/dev/null)" > "$OUT/own.txt" 2>&1
capture_require "$OUT/own.txt" '^OWN_N=' "the own-recovery read on $A"
ck "own-slice recovery: $A lists all 40 witness files" "$(field "$OUT/own.txt" OWN_N)" 40
ck "own-slice recovery: the last witness file has its content" "$(field "$OUT/own.txt" OWN_F40)" wa40
ck "a2: no refusal / uuid / corruption / shutdown line" "$(grep -acE "$FAULTRX" "$OUT/win_a2.txt")" 0

# ---- 7. A leaves.  Its own-slice recovery adopted its slot, so its departure is expected unclean today
# (D-OWN-SLOT-RECOVERY-THEN-UNMOUNT-DEPARTS-UNCLEAN): recorded, not graded here -- that defect's own record grades it.
departure_into a_unclean2 "$A" a2
echo "STAGE $A's departure after its own-slice recovery: unclean_lines=$a_unclean2 (D-OWN-SLOT-RECOVERY-THEN-UNMOUNT-DEPARTS-UNCLEAN when > 0)"

summary="arm=$ARM u1_before_format=${o0:-?}/${o1:-?} u1_after_format=${p0:-?}/${p1:-?} u1_after_claims=${q0:-?}/${q1:-?} peer=$(field "$OUT/peer.txt" PEER_N) own=$(field "$OUT/own.txt" OWN_N) chk_rc=$(field "$OUT/chk.txt" CHK_RC) fails=$fails wall=$(el)s evidence=$OUT"
if [ $fails = 0 ] && [ "$ARM" = claim ] && [ $exposed = 0 ]; then echo "RESULT: VACUOUS label=$LABEL $summary"; exit 3; fi
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL $summary"
[ $fails = 0 ]
