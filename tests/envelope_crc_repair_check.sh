#!/bin/bash
# tests/envelope_crc_repair_check.sh <outdir> -- chk_mxfs's envelope CRC repair, offline, on loop devices.
#
# WHY.  chk_mxfs in repair mode recomputed the envelope super's CRC over whatever the envelope held, before any of its
# region checks: a field damaged from outside MXFS's writers (the CRC then stale, which the mount refuses) came out of
# one repair run with a good CRC, and the mount followed it (D-CHK-MXFS-REPAIR-RESTAMPS-THE-ENVELOPE-CRC-OVER-DAMAGED-
# CONTENT).  The repair now recomputes the CRC only over fields the volume's own region headers prove
# (tools/chk_mxfs.c envelope_fields_proven); CHK_MXFS_ENVELOPE_PROOF=0 is the control (as before).
#
# WHAT.  At 512- and 4096-byte logical blocks, per case a FRESH volume (mkfs_mxfs -f -n 4 on a 2 GiB loop), its
# envelope saved, ONE field damaged with the CRC left stale (tests/envelope_field_damage.py), then:
#   chk_mxfs -n (rc)  ->  chk_mxfs -y or -a (rc, what it printed)  ->  the envelope read back (CRC state, sha)
#   ->  the primary superblock's sb_inprogress  ->  chk_mxfs -n again (rc)
# in two arms: control (CHK_MXFS_ENVELOPE_PROOF=0) and fix (the default).
# Cases: disklock_offset disklock_size tauth_size node_count uuid reserved (a field damaged) and crc (the stored CRC
# alone wrong, content intact); -y for every case, -a (what fsck.mxfs runs at boot) for disklock_offset and crc.
# A case PASSes when its arm does what that arm is said to do:
#   control, any case:        'REPAIRED: MXFS super CRC recomputed', the envelope's CRC good after, the damaged field
#                             still damaged: the defect (for crc: the legitimate repair)
#   fix, a damaged field:     rc 4, 'NOT REPAIRED', the field named, the envelope byte for byte as damaged (nothing
#                             written), sb_inprogress 0 (no claim taken), chk_mxfs -n after still rc 4
#   fix, crc:                 rc 1, REPAIRED, the envelope byte for byte the one mkfs wrote, chk_mxfs -n after rc 0
# One 'CASE <case>-<mode>-<lbs>-<arm> PASS|FAIL ...' line each with every rc and state; 'RESULT: PASS|FAIL'.
# The kernel's mount is NOT run here (no module is loaded on the lab host): "then trusted by the mount" rests on the
# module refusing only a CRC mismatch (pal/linux/xfs_super.c P-ENVELOPE-REFUSED reason=crc) and on the rig lap that
# measured the blessed envelope mounting (/mxfs/evidence/20261124T141545Z_envtorn_et3).
#
# Needs sudo -n (losetup, and the tools and the python helpers on the loop devices), as the other offline checks do.
# BUDGET (clyde, /mxfs/evidence/cards_1127/mkrx_final_b.txt): a format of a 2 GiB loop 52-65 ms, a run that takes the
# offline claim 10.07 s (its 10 s heartbeat window).  Bounds: 2 s for a run with no claim (2 x the wall rounded up to
# a second), 22 s for a run that may take the claim (2 x 11 s).  A bound hit is rc 124 and fails the case.
# 22 claiming runs (18 control, 4 fix) ~ 222 s + 36 fresh formats and ~150 short runs: ~4.5 min.
set -u
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
OUT=${1:?usage: envelope_crc_repair_check.sh <outdir>}
MKFS=${MKFS_BIN:-$REPO/tools/mkfs_mxfs}         # a frozen copy for a proof (scripts/freeze_tools.sh)
CHK=${CHK_BIN:-$REPO/tools/chk_mxfs}
B_FAST=2
B_CLAIM=22
mkdir -p "$OUT" || exit 2
W=$(mktemp -d "${ENVCRC_WORKDIR:-/var/tmp}/envcrc.XXXXXX") || exit 2   # not /mxfs: it carries the rig's LUNs
: > "$W/loops"
cleanup() {
    local l
    # only a loop still backed by one of this run's images (a loop number this run no longer holds may be another
    # harness's device by now)
    while read -r l; do
        [ -n "$l" ] || continue
        case "$(losetup -n -O BACK-FILE "$l" 2>/dev/null)" in "$W"/*) timeout 20 sudo -n losetup -d "$l" 2>/dev/null ;; esac
    done < "$W/loops"
    case "$W" in */envcrc.*) rm -rf -- "$W" ;; esac
}
trap cleanup EXIT
BOOTREC=$W/boots
fails=0
ncase=0
maxfast=0
maxclaim=0
T0=$(date +%s)
echo "tools: MKFS=$MKFS CHK=$CHK"
echo "tools md5: $(md5sum "$MKFS" "$CHK" | tr '\n' ' ')"
case_line() { ncase=$((ncase + 1)); if [ "$2" = PASS ]; then echo "CASE $1 PASS $3"; else echo "CASE $1 FAIL $3"; fails=$((fails + 1)); fi; }
# run <fast|claim> <out> [NAME=value...] <tool> [args]: the tool on the harness's loop under its bound; its rc in RC
run() {
    local kind=$1 o=$2 b t0 ms
    shift 2
    b=$B_FAST; [ "$kind" = claim ] && b=$B_CLAIM
    t0=$(date +%s%N)
    timeout "$b" sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTREC" "$@" > "$o" 2>&1
    RC=$?
    ms=$(( ($(date +%s%N) - t0) / 1000000 ))
    if [ "$kind" = claim ]; then [ "$ms" -gt "$maxclaim" ] && maxclaim=$ms; else [ "$ms" -gt "$maxfast" ] && maxfast=$ms; fi
    [ "$RC" = 124 ] && echo "BOUND HIT: ${b}s $kind run: $*"
    return 0
}
py() { timeout "$B_FAST" sudo -n python3 -B "$@"; }   # -B: root leaves no bytecode in the tree
field_of() { sed -n "s/.* $2=\([^ ]*\).*/\1/p" "$1" | head -1; }
grep_name() {  # the word the fix's refusal names the case's field with
    case "$1" in
        node_count) echo 'xfs_log_node_count:' ;;
        uuid) echo 'fs_uuid:' ;;
        reserved) echo 'reserved bytes' ;;
        *) echo "$1:" ;;
    esac
}

one() {  # <dev> <lbs> <case> <mode y|a> <arm control|fix>
    local L=$1 lbs=$2 c=$3 mode=$4 arm=$5 tag o pre n1 rc n2 sp sd sa ca xoff mark msg ok why ctl repaired notrep named
    tag="$c-$mode-$lbs-$arm"
    o="$OUT/$tag"
    # a fresh volume per case: the loop without MXFS_OFF_TEST_LOOP answers no persistent reservation, so the format
    # waits no heartbeat window (and invalidates the envelope of the previous case's volume first)
    timeout "$B_FAST" sudo -n env MXFS_OFF_BOOT_RECORD="$BOOTREC" "$MKFS" -f -n 4 "$L" > "$o.mkfs" 2>&1 || {
        case_line "$tag" FAIL "mkfs rc=$? ($(tail -1 "$o.mkfs"))"; return; }
    py tests/envelope_edit.py dump "$L" "$W/pristine.env" > "$o.dump" 2>&1
    py tests/envelope_field_damage.py state "$L" > "$o.state0" 2>&1
    sp=$(field_of "$o.state0" sha); xoff=$(field_of "$o.state0" xoff)
    run fast "$o.pre" "$CHK" -n "$L"; pre=$RC
    py tests/envelope_field_damage.py stale "$L" "$c" > "$o.damage" 2>&1
    sd=$(field_of "$o.damage" sha)
    ctl=CHK_MXFS_ENVELOPE_PROOF=1; [ "$arm" = control ] && ctl=CHK_MXFS_ENVELOPE_PROOF=0
    run fast "$o.n1" "$ctl" "$CHK" -n "$L"; n1=$RC
    run claim "$o.repair" "$ctl" "$CHK" "-$mode" "$L"; rc=$RC
    py tests/envelope_field_damage.py state "$L" > "$o.state1" 2>&1
    sa=$(field_of "$o.state1" sha); ca=$(field_of "$o.state1" crc_ok)
    mark=$(py tests/envelope_field_damage.py sbmark "$L" "${xoff:-0}" 2>&1 | sed -n 's/^SBMARK \([0-9]*\).*/\1/p')
    run fast "$o.n2" "$ctl" "$CHK" -n "$L"; n2=$RC
    repaired=$(grep -c 'REPAIRED: MXFS super CRC recomputed' "$o.repair")
    notrep=$(grep -c 'NOT REPAIRED: the envelope' "$o.repair")
    named=$(grep -c -- "- $(grep_name "$c")" "$o.repair")
    msg=$(grep -m1 -E 'REPAIRED: MXFS super CRC|NOT REPAIRED: the envelope' "$o.repair" | cut -c1-60 | sed 's/^ *//')
    ok=0
    if [ "$arm" = control ]; then
        # the defect: any stale-CRC envelope leaves the repair with a good CRC, its content as it was found
        why="the CRC recomputed over the envelope as found"
        [ "$repaired" = 1 ] && [ "$ca" = 1 ] && [ "$sa" != "$sd" ] && [ "$n1" = 4 ] && ok=1
        [ "$c" != crc ] && [ "$sa" = "$sp" ] && ok=0        # a damaged field must still be damaged
    elif [ "$c" = crc ]; then
        why="content proven, CRC repaired, the envelope is mkfs's again"
        [ "$rc" = 1 ] && [ "$repaired" = 1 ] && [ "$ca" = 1 ] && [ "$sa" = "$sp" ] && [ "$n1" = 4 ] && [ "$n2" = 0 ] &&
            [ "$mark" = 0 ] && ok=1
    else
        why="refused, the field named, nothing written"
        [ "$rc" = 4 ] && [ "$repaired" = 0 ] && [ "$notrep" = 1 ] && [ "$named" -ge 1 ] && [ "$ca" = 0 ] &&
            [ "$sa" = "$sd" ] && [ "$n1" = 4 ] && [ "$n2" = 4 ] && [ "$mark" = 0 ] && ok=1
    fi
    [ "$pre" = 0 ] || ok=0
    case_line "$tag" "$([ "$ok" = 1 ] && echo PASS || echo FAIL)" \
        "$why: fresh_chk_rc=$pre n1_rc=$n1 repair_rc=$rc msg=[$msg] field_named=$named crc_after=$ca env_sha fresh=$sp damaged=$sd after=$sa sb_inprogress=$mark n2_rc=$n2"
}

for lbs in 512 4096; do
    truncate -s 2G "$W/v$lbs.img"
    L=$(timeout 20 sudo -n losetup -f --show --direct-io=on -b "$lbs" "$W/v$lbs.img") || {
        case_line "loop-$lbs" FAIL "no loop device"; continue; }
    echo "$L" >> "$W/loops"
    for arm in control fix; do
        for c in disklock_offset disklock_size tauth_size node_count uuid reserved crc; do
            one "$L" "$lbs" "$c" y "$arm"
        done
        for c in disklock_offset crc; do
            one "$L" "$lbs" "$c" a "$arm"
        done
    done
    timeout 20 sudo -n losetup -d "$L"
done

echo "walls: longest run with no claim ${maxfast} ms (bound ${B_FAST}s), longest claiming run ${maxclaim} ms (bound ${B_CLAIM}s); harness $(( $(date +%s) - T0 )) s"
echo "outputs: $OUT (one file set per case: .mkfs .state0 .pre .damage .n1 .repair .state1 .n2)"
if [ "$fails" = 0 ] && [ "$ncase" = 36 ]; then echo "RESULT: PASS envelope_crc_repair_check cases=$ncase"; exit 0; fi
echo "RESULT: FAIL envelope_crc_repair_check cases=$ncase fails=$fails"; exit 1
