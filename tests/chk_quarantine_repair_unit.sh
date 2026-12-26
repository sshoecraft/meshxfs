#!/bin/bash
# chk_quarantine_repair_unit.sh — chk_mxfs --accept-quarantine-loss against a
# forged quarantine on an image file, no cluster needed
# (docs/quarantine-repair.md).
#
# The image lives on tmpfs (/dev/shm) and the archive on this host's disk
# (/var/tmp), so the archive is provably on storage the image does not share.
# The quarantine is forged with tools/recov_forge mkguard (--feat 0x18: the
# victim's feature block says TCP on DRBD, as a real guard's copy of the victim
# record does).  Stages:
#   refusals   a wrong digest, a guard with no feature block (transport
#              unknown), an archive destination on tmpfs: each refuses, and
#              the guard sector and the slice are left byte-identical; the
#              tmpfs one took the lock first and must hand it back (IDLE,
#              journal ABANDONED)
#   repair     the whole repair: the slot cleared, the slice's lifecycle
#              ZEROING, the bootstrap record IDLE, a cold check clean
#   twice      the same repair started while the first is live: refused
#   readback   a read-back that differs (chk_put_sector, chk_zero_slice; TEST
#              ONLY CHK_MXFS_TEST_READBACK_DIFF) keeps the offline-run mark;
#              control CHK_MXFS_READBACK_KEEPS_MARK=0 clears it
#   clone      the journalled resume (--clear-bootstrap) of a stopped repair
#              whose mark names this machine's identity under another boot id:
#              on a block device it is taken over only when this machine's boot
#              record lists that boot; control MXFS_OFF_BOOT_PROOF=0 takes it.
#              And the same stopped repair's mark made the ORIGINAL's of a
#              memory-state clone (this machine-id, boot, PID namespace and
#              pid, another hardware UUID folded into its host identity),
#              the boot listed: refused; control MXFS_OFF_HOST_HARDWARE=0
#              (the machine-id alone, record and reader) takes it
#   crash      MXFS_CHK_REPAIR_CRASH_AT at every durable transition (and half
#              way through the slice overwrite): the volume refuses mounts
#              (REFUSED) from LOSS_ACCEPTED on, --clear-bootstrap refuses
#              after the loss and abandons before it, and a re-run finishes
#
# Usage: tests/chk_quarantine_repair_unit.sh <label>
#        CHK / MKFS / FORGE name the tools under test; QUNIT_ONLY=<stage,...>
#        runs only the named stages.
# Exit 0 PASS, 1 FAIL, 2 INFRA/ABORT.  Needs `sudo -n` for the loop device
# mkfs_mxfs formats (it formats block devices only).
# Budgets: one repair is ~21 s here (two 10 s heartbeat windows dominate);
# a check of the 512 MiB image ~1 s.  ACCEPT 60, CHK 30.  Whole run: 646 s
# measured (2026-11-27, 73 checks), bounded at 11 minutes.  On 2026-11-28, with
# rig lanes loading the host (load average 28-50), the stages run apart took
# refusals+repair 61-63 s, twice+readback+clone 349-381 s, crash 249 s: 661 s,
# at the bound; a whole run under that load overran it (killed during clone).
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
IMG=/dev/shm/mxfs_qrepair_unit.img
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
# the archives are evidence and are never deleted: one fresh directory per run
ARCH=/var/tmp/mxfs_qrepair_unit/$STAMP
# CHK / MKFS / FORGE: the tools under test (a frozen copy, scripts/freeze_tools.sh, when the tree's are in use)
CHK=${CHK:-tools/chk_mxfs}
MKFS=${MKFS:-tools/mkfs_mxfs}
FORGE=${FORGE:-tools/recov_forge}
OUT=${QUNIT_EVID:-/mxfs/evidence/${STAMP}_qrepair_unit_$LABEL}
ACCEPT=60
CHKT=30
mkdir -p "$OUT" "$ARCH"
fails=0
ck() { if [ "$2" = "$3" ]; then echo "  PASS $1 ($2)"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails+1)); fi; }
[ -x "$CHK" ] && [ -x "$MKFS" ] && [ -x "$FORGE" ] || { echo "ABORT: build tools/chk_mxfs, tools/mkfs_mxfs and tools/recov_forge first (or name them: CHK, MKFS, FORGE)"; exit 2; }
sudo -n true 2>/dev/null || { echo "ABORT: sudo -n is not available (the loop device)"; exit 2; }

LOOP=
TL1=
TL2=
cleanup() {
    local l
    for l in "$LOOP" "$TL1" "$TL2"; do [ -n "$l" ] && sudo -n losetup -d "$l" 2>/dev/null; done
    rm -f /dev/shm/mxfs_qrepair_unit.img
}
trap cleanup EXIT

# geometry the assertions need, from the tool's own read of the envelope
dl_off() { $CHK --geometry "$IMG" | sed -n 's/.*disklock_offset=\([0-9]*\).*/\1/p' | head -1; }
fresh() {   # <tag> [--feat F]: a fresh format with a forged quarantine in slot 0
    local tag=$1; shift
    rm -f /dev/shm/mxfs_qrepair_unit.img
    truncate -s 512M "$IMG" || return 1
    LOOP=$(sudo -n losetup -f --show "$IMG") || return 1
    # two slices: four 64 MiB slices do not fit the internal log of a
    # 512 MiB image (mkfs refuses), and the forge names slice 0 anyway
    sudo -n "$MKFS" -f -n 2 "$LOOP" > "$OUT/mkfs_$tag.txt" 2>&1 || { echo "  mkfs failed: $(tail -2 "$OUT/mkfs_$tag.txt")"; return 1; }
    sync
    sudo -n losetup -d "$LOOP"; LOOP=
    "$FORGE" "$IMG" mkguard 0 --fsgen 0x1234 --node 4242 --epoch 7 --oc valid "$@" > "$OUT/forge_$tag.txt" 2>&1 || { echo "  forge failed: $(tail -2 "$OUT/forge_$tag.txt")"; return 1; }
}
digest() { $CHK --show-quarantine "$IMG" | awk '/VERDICT DIGEST/ {print $3; exit}'; }
state()  { $CHK --bootstrap "$IMG" | sed -n 's/^BOOTSTRAP state=\([A-Z_]*\).*/\1/p'; }
slot0()  { local o; o=$(dl_off); dd if="$IMG" bs=512 skip=$((o / 512)) count=1 2>/dev/null | sha256sum | cut -c1-16; }
zero512=$(head -c 512 /dev/zero | sha256sum | cut -c1-16)
# the primary superblock's sb_inprogress (the offline run claim's mark): the envelope's xfs_data_offset is the u64 at
# byte 88 of struct mxfs_ondisk_super; 'set', 'clear', or 'nosb' when no superblock sits there
inprog() { python3 -c 'import struct,sys; f=open(sys.argv[1],"rb"); e=f.read(4096); o=struct.unpack_from("<Q",e,88)[0]; f.seek(o); s=f.read(512); print("nosb" if s[0:4]!=b"MXSB" else ("set" if s[126] else "clear"))' "$IMG"; }
accept() {  # <tag> <digest> <archive> [env...]: rc
    local tag=$1 dg=$2 ar=$3; shift 3
    env "$@" timeout $ACCEPT "$CHK" --accept-quarantine-loss 0 --confirm "$dg" --archive-to "$ar" "$IMG" > "$OUT/accept_$tag.txt" 2>&1
    echo $?
}
cold() {    # <tag>: rc of a full check-only pass
    timeout $CHKT "$CHK" -n "$IMG" > "$OUT/chk_$1.txt" 2>&1
    echo $?
}
echo "=== chk_quarantine_repair_unit label=$LABEL chk=$CHK ($(md5sum "$CHK" | cut -c1-12)) $(date -u +%FT%TZ) ==="
# QUNIT_ONLY=<stage>[,<stage>...] runs only those stages (refusals repair twice readback clone crash); unset: all.
# The stage bodies are not indented under their `if want`.
# the boot record every tool run on a loop device lists its boot in (tools/mxfs_offline.h THIS MACHINE'S BOOTS): this
# run's own file, never the host's /var/lib/mxfs one
BOOTS=$OUT/boots
want() { [ -z "${QUNIT_ONLY:-}" ] && return 0; case ",$QUNIT_ONLY," in *",$1,"*) return 0 ;; esac; return 1; }

# ---- refusals
if want refusals; then
fresh refusals --feat 0x18 || exit 2
DG=$(digest); G0=$(slot0)
[ ${#DG} = 16 ] || { echo "ABORT: no verdict digest on the forged image"; exit 2; }
ck "control: the forged image checks clean apart from its quarantine" "$(cold control)" 0
rc=$(accept wrongdigest 0123456789ABCDEF "$ARCH/wrong.txt")
ck "wrong digest: refused" "$rc/$(slot0)/$(state)" "4/$G0/IDLE"
rc=$(accept tmpfsarchive "$DG" /dev/shm/mxfs_qrepair_unit_archive.txt)
ck "archive on tmpfs: refused, lock handed back, guard untouched" "$rc/$(slot0)/$(state)" "4/$G0/IDLE"
ck "archive on tmpfs: journal ABANDONED" "$(grep -c 'repair journal: ABANDONED' "$OUT/accept_tmpfsarchive.txt")" 1
fresh nofeat || exit 2
DG=$(digest); G0=$(slot0)
rc=$(accept nofeat "$DG" "$ARCH/nofeat.txt")
ck "no feature block: refused before the lock" "$rc/$(slot0)/$(state)" "4/$G0/IDLE"
ck "no feature block: names the transport" "$(grep -c 'does not show the TCP' "$OUT/accept_nofeat.txt")" 1
fi  # refusals

# ---- the whole repair
if want repair; then
fresh repair --feat 0x18 || exit 2
DG=$(digest)
rc=$(accept repair "$DG" "$ARCH/repair.txt")
ck "repair: completes" "$rc" 0
ck "repair: slot 0 is a zero record" "$(slot0)" "$zero512"
ck "repair: bootstrap record IDLE" "$(state)" IDLE
ck "repair: cold check clean" "$(cold repair)" 0
ck "repair: slice 0 lifecycle ZEROING (the next claimant re-zeroes it)" "$(grep -c '1 ZEROING' "$OUT/chk_repair.txt")" 1
ck "repair: no quarantine left" "$($CHK --show-quarantine "$IMG" | grep -c 'quarantined verdicts    0')" 1
ck "repair: archive + slice image on disk" "$(ls "$ARCH/repair.txt" "$ARCH/repair.txt.slice" 2>/dev/null | wc -l)" 2
fi  # repair

# ---- the same repair started twice: a second run started while the first is live (held right after it journalled
# LOSS_ACCEPTED, CHK_MXFS_TEST_HOLD) finds the journal naming the first run and the first run's mark -- named, not
# dead (its pid lives on this host) -- and must refuse without writing; the first then finishes.  Each run goes
# through its own loop device over the one image (MXFS_OFF_TEST_LOOP, the harness's stand-in for two nodes), so
# neither the image flock nor O_EXCL stands between the second run and the owner proof it grades.  Graded on the
# outcome: the mark's owner record (pid and token, at byte 384 of the superblock sector) is still the first run's
# after the second, and the second wrote nothing.  CONTROL: CHK_MXFS_TEST_OWNER_PROOF=0 (the token match alone, the
# code before the proof) must take the live run's mark over.  The takeover it then makes passes a second proof of the
# same fact, the claim snapshot's own (tools/mxfs_offline.h: a run RUNNING on this host is never taken over), so the
# control switches that one off too (MXFS_OFF_TAKEOVER_PROOF=0): with only the first off, the second refused the
# takeover and the control wrote nothing (measured 2026-11-27 on the tree before and after the owner-proof change).
# owner <img>: "pid token" of the primary superblock's offline-run owner record, or "none"
owner() { python3 -c 'import struct,sys; f=open(sys.argv[1],"rb"); e=f.read(4096); o=struct.unpack_from("<Q",e,88)[0]; f.seek(o+384); r=f.read(112); print("%d %x" % (struct.unpack_from("<I",r,12)[0], struct.unpack_from("<Q",r,88)[0]) if r[0:8]==b"MXOFFRUN" else "none")' "$IMG"; }
twice() {   # <tag> [env for the second run...]: prints "<owner while held> | <owner after the second> | rc2"
    local tag=$1 o1 o2 rc2 t; shift
    fresh "$tag" --feat 0x18 || return 1
    DG=$(digest)
    # (a subshell: the parent's cleanup never sees these two, so every exit path here detaches them)
    TL1=$(sudo -n losetup -f --show "$IMG") || return 1
    TL2=$(sudo -n losetup -f --show "$IMG") || { sudo -n losetup -d "$TL1"; return 1; }
    ( sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" CHK_MXFS_TEST_HOLD=LOSS_ACCEPTED:45 timeout $((ACCEPT + 45)) "$CHK" --accept-quarantine-loss 0 --confirm "$DG" --archive-to "$ARCH/${tag}1.txt" "$TL1" > "$OUT/accept_${tag}1.txt" 2>&1; echo "RC=$?" >> "$OUT/accept_${tag}1.txt" ) &
    t=0; while [ "$t" -lt 300 ] && ! grep -q 'TEST HOLD at LOSS_ACCEPTED for' "$OUT/accept_${tag}1.txt" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
    [ "$t" -lt 300 ] || { wait; sudo -n losetup -d "$TL1"; sudo -n losetup -d "$TL2"; echo "never-held"; return 0; }
    o1=$(owner)
    # the same --archive-to as the first run (the journal names it; another path refuses before the owner proof)
    sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" "$@" timeout $ACCEPT "$CHK" --accept-quarantine-loss 0 --confirm "$DG" --archive-to "$ARCH/${tag}1.txt" "$TL2" > "$OUT/accept_${tag}2.txt" 2>&1
    rc2=$?
    o2=$(owner)
    wait
    sudo -n losetup -d "$TL1"; sudo -n losetup -d "$TL2"; TL1=; TL2=
    echo "$o1 | $o2 | $rc2"
}
if want twice; then
R=$(twice twice)
O1=${R%% |*}; O2=$(echo "$R" | cut -d'|' -f2 | sed 's/^ //; s/ $//'); RC2=${R##*| }
echo "  twice: owner while held [$O1], after the second run [$O2], second rc $RC2"
ck "twice: the first run held its mark (an owner record)" "$( [ "$O1" != none ] && [ -n "$O1" ] && [ "$R" != never-held ] && echo 1 || echo 0)" 1
ck "twice: the second run refused (nonzero, nothing taken over)" "$( [ "$RC2" != 0 ] && ! grep -q 'taking it over' "$OUT/accept_twice2.txt" && echo 1 || echo 0)" 1
ck "twice: the mark's owner after the second run is still the first run" "$O2" "$O1"
ck "twice: the second run wrote no journal phase" "$(grep -c 'repair journal: .* (durable)' "$OUT/accept_twice2.txt")" 0
rc1=$(sed -n 's/^RC=//p' "$OUT/accept_twice1.txt")
ck "twice: the first run finishes" "$rc1/$(state)/$(slot0)" "0/IDLE/$zero512"
ck "twice: cold check clean" "$(cold twice)" 0
R=$(twice twicectl CHK_MXFS_TEST_OWNER_PROOF=0 MXFS_OFF_TAKEOVER_PROOF=0)
echo "  twice control (owner proof off): owner while held [${R%% |*}], after [$(echo "$R" | cut -d'|' -f2)], second rc ${R##*| }"
ck "twice control: without the owner proof the second run takes the live run's mark over" "$(grep -c 'taking it over' "$OUT/accept_twicectl2.txt")" 1
ck "twice control: and writes under the live run (a journal phase of its own: exposed)" "$( [ "$(grep -c 'repair journal: .* (durable)' "$OUT/accept_twicectl2.txt")" -ge 1 ] && echo 1 || echo 0)" 1

fi  # twice

# ---- a read-back that differs keeps the mark (D-CHK-READBACK-MISMATCH-DOES-NOT-KEEP-THE-MARK).  The repair flushes
# and reads back what it wrote (its journal and record sectors: chk_put_sector; the zeroed slice: chk_zero_slice); a
# read-back that differs is a write the target acknowledged and lost.  CHK_MXFS_TEST_READBACK_DIFF=<site> (TEST ONLY)
# flips one byte of what that site read back, once.  CONTROL (CHK_MXFS_READBACK_KEEPS_MARK=0, the code before): the run
# stops rc 4 and its release clears the offline-run mark over the lost write.  FIX: rc 4, the mark kept, the exit says
# the volume stays marked and names chk_mxfs -y -r.  Then the way on, in both arms: chk_mxfs -y -r (the mark's owner is
# this host's, gone) and the same repair again, which must finish clean.
if want readback; then
for site in put_sector zero_slice; do
    for arm in ctl fix; do
        tag=rb_${site}_$arm
        fresh "$tag" --feat 0x18 || exit 2
        DG=$(digest)
        keep=1; [ "$arm" = ctl ] && keep=0
        rc=$(accept "$tag" "$DG" "$ARCH/$tag.txt" CHK_MXFS_TEST_READBACK_DIFF=$site CHK_MXFS_READBACK_KEEPS_MARK=$keep)
        ip=$(inprog)
        inj=$(grep -c 'read-back is made to differ' "$OUT/accept_$tag.txt")
        said=$(grep -c 'stays marked in progress' "$OUT/accept_$tag.txt")
        names=$(grep -c 'run chk_mxfs -y -r' "$OUT/accept_$tag.txt")
        echo "  READBACK $site $arm rc=$rc injected=$inj mark_after=$ip exit_says_marked=$said names_y_r=$names"
        if [ "$arm" = ctl ]; then
            ck "readback $site control: the mismatch stops the run and the mark is cleared over it (exposed)" "$rc/$inj/$ip" "4/1/clear"
        else
            ck "readback $site fix: the mismatch stops the run, the mark is kept, the exit says so" "$rc/$inj/$ip/$said/$names" "4/1/set/1/1"
        fi
        timeout $CHKT "$CHK" -y -r "$IMG" > "$OUT/chk_${tag}_yr.txt" 2>&1; ryr=$?
        ck "readback $site $arm: chk_mxfs -y -r ends with the mark clear" "$( { [ "$ryr" = 0 ] || [ "$ryr" = 1 ]; } && echo ok || echo "rc$ryr")/$(inprog)" "ok/clear"
        rc=$(accept "${tag}_rerun" "$DG" "$ARCH/$tag.txt")
        ck "readback $site $arm: the repair run again finishes" "$rc/$(state)/$(slot0)/$(inprog)" "0/IDLE/$zero512/clear"
        ck "readback $site $arm: cold check clean" "$(cold "${tag}_rerun")" 0
    done
done
fi  # readback

# ---- the journalled resume asks this machine's boot record on a block device (D-OFFLINE-CLAIM-OWNER-PROOF-PASSES-
# FOR-A-MEMORY-CLONE; third code review of the claim, M1).  --clear-bootstrap and a re-run of the repair take the
# stopped run's mark over with no -r when the repair journal names it and its owner is shown dead.  A machine cloned
# with this one's /etc/machine-id runs under another boot id, and that read as "an earlier boot of this host, so
# dead".  A repair is stopped at ARCHIVED on a loop device (a block device: on an image file the flock decides, as
# before), its mark's boot id is rewritten to one this machine never ran (tests/offline_mark_write.py edit boot=: the
# token the journal names is kept), and --clear-bootstrap runs:
#   fix, the boot not in the boot record        refused: rc 4, the lock (REFUSED) and the mark stay
#   CONTROL (MXFS_OFF_BOOT_PROOF=0)             taken over: rc 0, the record IDLE, the mark clear
#   fix, the boot listed beside this machine's hardware UUID (the line the tool itself wrote for this boot, with the
#   forged boot id)                             taken over: rc 0, IDLE, clear
if want clone; then
rm -f "$BOOTS"
cloned() {  # <tag> [field=value ...]: a repair stopped at ARCHIVED on a loop (TL1), its mark's named fields rewritten
            # (default boot=<F, a forged boot id>: the mark made another boot's)
    local tag=$1; shift
    fresh "$tag" --feat 0x18 || return 1
    DG=$(digest)
    TL1=$(sudo -n losetup -f --show "$IMG") || return 1
    sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" MXFS_CHK_REPAIR_CRASH_AT=ARCHIVED timeout $ACCEPT "$CHK" --accept-quarantine-loss 0 --confirm "$DG" --archive-to "$ARCH/$tag.txt" "$TL1" > "$OUT/accept_$tag.txt" 2>&1
    [ $? = 9 ] || { echo "  $tag: the repair did not stop at ARCHIVED: $(tail -2 "$OUT/accept_$tag.txt" | tr '\n' ' ')"; return 1; }
    F=$(python3 -c 'import os; print(os.urandom(16).hex())')
    [ $# -gt 0 ] || set -- boot="$F"
    sudo -n python3 tests/offline_mark_write.py "$TL1" - - edit "$@" > "$OUT/forge_$tag.txt" 2>&1 || { echo "  $tag: the mark could not be rewritten: $(tail -1 "$OUT/forge_$tag.txt")"; return 1; }
}
clearb() {  # <tag> [env...]: --clear-bootstrap on the loop; rc
    local tag=$1; shift
    sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" "$@" timeout $CHKT "$CHK" --clear-bootstrap "$TL1" > "$OUT/clear_$tag.txt" 2>&1
    echo $?
}
cloned clone1 || exit 2
ck "clone: the stopped repair holds the lock and its mark" "$(state)/$(inprog)" "REFUSED/set"
rc=$(clearb clone_fix_unlisted)
echo "  CLONE fix unlisted: rc=$rc state=$(state) mark=$(inprog) refusal=$(grep -c 'cannot be shown stopped' "$OUT/clear_clone_fix_unlisted.txt") took_over=$(grep -c 'taking it over' "$OUT/clear_clone_fix_unlisted.txt")"
ck "clone fix: a boot this machine's record does not list is not taken over (rc 4, lock and mark stay)" "$rc/$(state)/$(inprog)/$(grep -c 'taking it over' "$OUT/clear_clone_fix_unlisted.txt")" "4/REFUSED/set/0"
rc=$(clearb clone_ctl MXFS_OFF_BOOT_PROOF=0)
echo "  CLONE control: rc=$rc state=$(state) mark=$(inprog) took_over=$(grep -c 'taking it over' "$OUT/clear_clone_ctl.txt")"
ck "clone control: without the boot record the other boot reads as dead and is taken over (exposed)" "$rc/$(state)/$(inprog)/$(grep -c 'taking it over' "$OUT/clear_clone_ctl.txt")" "0/IDLE/clear/1"
sudo -n losetup -d "$TL1"; TL1=
cloned clone2 || exit 2
UUID=$(awk 'NR==1 {print $2}' "$BOOTS" 2>/dev/null)
ck "clone: the tool listed this boot beside the hardware UUID in the harness's boot record" "$( [ ${#UUID} = 36 ] && echo 1 || echo 0)" 1
sudo -n sh -c 'printf "%s %s\n" "$1" "$2" >> "$3"' sh "$F" "$UUID" "$BOOTS"
rc=$(clearb clone_fix_listed)
echo "  CLONE fix listed: rc=$rc state=$(state) mark=$(inprog) took_over=$(grep -c 'taking it over' "$OUT/clear_clone_fix_listed.txt")"
ck "clone fix: the same boot listed beside this machine's hardware UUID is an earlier boot of it, taken over" "$rc/$(state)/$(inprog)/$(grep -c 'taking it over' "$OUT/clear_clone_fix_listed.txt")" "0/IDLE/clear/1"
sudo -n losetup -d "$TL1"; TL1=
# The memory-state clone that has itself marked (the same record's residual): the stopped repair's own boot IS in this
# machine's boot record beside its hardware UUID (the run listed it), its pid is gone, and its mark is made the
# ORIGINAL's -- the same machine-id, boot id, PID namespace, pid and token, written by a machine whose hardware UUID is
# another (tests/offline_mark_write.py edit machine=this hw=<uuid>).  The host identity folds the hardware UUID in
# (tools/mxfs_offline.h THE HOST IDENTITY A MARK CARRIES):
#   fix                                         another machine's: refused, rc 4, the lock (REFUSED) and the mark stay
#   CONTROL (MXFS_OFF_HOST_HARDWARE=0, and the record the original writes under it: the machine-id alone)
#                                               "this boot, listed, its pid gone": taken over, rc 0, IDLE, clear
HW2=$(python3 -c 'import uuid; print(uuid.uuid4())')
cloned clonehw machine=this hw="$HW2" || exit 2
ck "clonehw: the stopped repair holds the lock and its mark" "$(state)/$(inprog)" "REFUSED/set"
ck "clonehw: its boot is listed in this machine's boot record (the state of a clone that has itself marked)" "$(grep -c "^$(tr -d - < /proc/sys/kernel/random/boot_id) " "$BOOTS" 2>/dev/null)" 1
rc=$(clearb clonehw_fix)
echo "  CLONEHW fix: rc=$rc state=$(state) mark=$(inprog) refusal=$(grep -c 'cannot be shown stopped' "$OUT/clear_clonehw_fix.txt") took_over=$(grep -c 'taking it over' "$OUT/clear_clonehw_fix.txt")"
ck "clonehw fix: a mark from a machine with another hardware UUID is not taken over (rc 4, lock and mark stay)" "$rc/$(state)/$(inprog)/$(grep -c 'cannot be shown stopped' "$OUT/clear_clonehw_fix.txt")/$(grep -c 'taking it over' "$OUT/clear_clonehw_fix.txt")" "4/REFUSED/set/1/0"
sudo -n python3 tests/offline_mark_write.py "$TL1" - - edit machine=this hw=none > "$OUT/forge_clonehw_ctl.txt" 2>&1
ck "clonehw control: the record rewritten as the original writes it without the fold" "$(grep -c 'MARK_OK.* hw=none' "$OUT/forge_clonehw_ctl.txt")" 1
rc=$(clearb clonehw_ctl MXFS_OFF_HOST_HARDWARE=0)
echo "  CLONEHW control: rc=$rc state=$(state) mark=$(inprog) took_over=$(grep -c 'taking it over' "$OUT/clear_clonehw_ctl.txt")"
ck "clonehw control: by the machine-id alone the original's mark reads as this machine's own stopped run and is taken over (exposed)" "$rc/$(state)/$(inprog)/$(grep -c 'taking it over' "$OUT/clear_clonehw_ctl.txt")" "0/IDLE/clear/1"
sudo -n losetup -d "$TL1"; TL1=
fi  # clone

# ---- crash at every durable transition, then a re-run
if want crash; then
for P in LOCKED ARCHIVED LOSS_ACCEPTED SLICE_HALF SLICE_RESET_COMPLETE CHECK_COMPLETE SLOT_CLEARED; do
    fresh "crash_$P" --feat 0x18 || exit 2
    DG=$(digest); G0=$(slot0); AR="$ARCH/crash_$P.txt"
    rc=$(accept "crash_$P" "$DG" "$AR" MXFS_CHK_REPAIR_CRASH_AT=$P)
    want_state=REFUSED; [ "$P" = LOCKED ] && want_state=IDLE
    want_slot=$G0; [ "$P" = SLOT_CLEARED ] && want_slot=$zero512
    ck "crash at $P: exits there, mounts refused, slot as it was" "$rc/$(state)/$(slot0)" "9/$want_state/$want_slot"
    case "$P" in
        ARCHIVED)
            # before the loss: the lock may be handed back, the guard stays
            timeout $CHKT "$CHK" --clear-bootstrap "$IMG" > "$OUT/clear_$P.txt" 2>&1; crc=$?
            ck "crash at $P: --clear-bootstrap abandons the unaccepted repair" "$crc/$(state)/$(slot0)" "0/IDLE/$G0"
            # the abandoned run's archive stays; the fresh run writes its own
            AR="$ARCH/crash_$P.retry.txt" ;;
        LOSS_ACCEPTED|SLICE_HALF)
            timeout $CHKT "$CHK" --clear-bootstrap "$IMG" > "$OUT/clear_$P.txt" 2>&1; crc=$?
            ck "crash at $P: --clear-bootstrap refuses an accepted loss" "$crc/$(state)" "4/REFUSED"
            # the refusal leaves the stopped repair's offline-run mark as it found it (tools/mxfs_offline.h): the
            # half-repaired volume stays closed to every other offline writer until the re-run finishes
            ck "crash at $P: the stopped repair's mark is still set after the refusal" "$(inprog)" set ;;
    esac
    rc=$(accept "rerun_$P" "$DG" "$AR")
    ck "crash at $P: the re-run finishes" "$rc/$(state)/$(slot0)" "0/IDLE/$zero512"
    ck "crash at $P: cold check clean" "$(cold "rerun_$P")" 0
done
fi  # crash

echo "RESULT: $([ $fails = 0 ] && echo PASS || echo FAIL) label=$LABEL fails=$fails evidence=$OUT"
[ $fails = 0 ]
