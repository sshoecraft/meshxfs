#!/bin/bash
# tests/offline_writers_check.sh -- chk_mxfs's repairs and mxfs_admin's changes under the offline run claim
# (tools/mxfs_offline.h), on loop devices on this host, no module, no node.
#
# WHY.  D-CHK-MXFS-REPAIR-AND-MXFS-ADMIN-WRITE-WITHOUT-THE-OFFLINE-RUN-EXCLUSION: chk_mxfs's repair writes and
# mxfs_admin's rewrites took no mark-then-look exclusion, so a resize_mxfs (or another offline writer) that ran between
# their read and their write was overwritten by their older image.  Two loop devices over one image stand in for two
# nodes (O_EXCL on one does not see the other; both direct-I/O loops, so each reads what the other wrote).  The rig
# laps (tests/offline_writers_lap.sh) prove the mount side and the transports; this proves the tools' decisions.
#
# CASES (each at 512- and 4096-byte logical blocks, on a fresh 10 GiB format):
#   CLEAN     chk_mxfs -y on a clean volume: rc 0 and the mark clear after it.  With the claim taken at the first write
#             (MXFS_OFF_EARLY_TAKE=0) no claim is taken; taken before the reads (the default) it claims and its end
#             clears the mark.
#   REPAIR    chk_mxfs -y on a volume whose primary sb_fdblocks is off by 1000 (CRC refreshed): it claims, repairs,
#             clears its mark; a later chk -n is clean.
#   CHKRACE   chk_mxfs -y (the same defect) held before its first write (CHK_MXFS_TEST_HOLD=prewrite) while a whole
#             resize_mxfs runs on the second loop.  Control (CHK_MXFS_RUN_EXCLUSION=0): chk writes the superblock image
#             it read before the resize -- the primary's dblocks/agcount go back to the old geometry (exposed).  Fix
#             with the claim taken at the first write (MXFS_OFF_EARLY_TAKE=0): chk refuses (rc 8, the superblock
#             changed), the grown geometry stays.  Early (the claim taken before the reads, the default): the resize
#             meets chk's mark and refuses naming chk_mxfs, and chk repairs the volume it read (rc 1, geometry as read).
#   ADMRACE   mxfs_admin -c <name> held before its first write while a whole resize_mxfs runs on the second loop.
#             Control (MXFS_ADMIN_RUN_EXCLUSION=0): it writes the envelope it read before the resize -- the envelope's
#             xfs_data_size goes back (exposed).  Fix, take at the first write: refused, the grown envelope stays.
#             Early: the resize meets mxfs_admin's mark and refuses naming it; the change lands (rc 0, size as read).
#   The early arms prove the decision (the claim holds through every read); the window itself -- an unregistered
#   writer landing between a run's snapshot and its claim -- needs a SCSI-PR LUN and a writer that checks no mark,
#   which loops cannot stand in for.
#   BOOT      chk_mxfs -a on both loops at once on a volume needing the repair: one repairs, the other prints that
#             another offline writer holds the volume and exits 0; the mark ends clear and chk -n is clean.
#   KILL      chk_mxfs -y held after its claim (CHK_MXFS_TEST_HOLD=claimed) and SIGKILLed: the mark stays, owned by
#             chk_mxfs; chk -n names chk_mxfs -y -r; resize_mxfs refuses naming chk_mxfs -y -r; chk_mxfs -y without -r
#             refuses; chk_mxfs -y -r finishes, the mark ends clear, chk -n clean.
#   FOREIGN   a resize_mxfs stopped at its mark: chk_mxfs -y refuses naming resize_mxfs -r, nothing written.
# THE TAKEOVER'S OWNER PROOF (chk_mxfs -y -r; tools/mxfs_offline.h mxfs_off_owner_state), each with its control -- the
# same binaries with that rule's environment switch off.  The owner records no run of this host can be made to leave
# are written by tests/offline_mark_write.py:
#   LIVE        chk_mxfs -y -r against a LIVE run's mark: refused; -D naming this host refused too.  Control
#               MXFS_OFF_TAKEOVER_PROOF=0: taken over (D-CHK-MXFS-AND-MXFS-ADMIN-R-TAKE-OVER-A-MARK-WITHOUT-PROOF-ITS-
#               RUN-IS-OVER).
#   FOREIGNHOST a mark whose owner record names another machine, no -D: refused, naming -D <that host>.  Control
#               MXFS_OFF_TAKEOVER_PROOF=0: taken over.
#   STALL       what the takeover of a live run costs, shown, not only its rc: chk_mxfs -y stalled INSIDE its first
#               write (MXFS_OFF_TEST_HOLD=midwrite: after that write found the mark still its own, before it writes).
#               Control: the takeover from the second loop runs, repairs and clears the mark; the stalled run then
#               resumes and its superblock write lands on the volume the taker left unmarked -- the sector reads
#               marked by the stalled run again (stalled_write_after_takers=1).  Fix: the takeover is refused (the
#               owner is RUNNING), the sector stays the stalled run's throughout, no such pair of writes exists.
#   CLONE       a mark naming THIS machine's identity and a boot id this machine never ran (a clone that kept
#               /etc/machine-id): refused naming -D unless that boot is in this machine's boot record beside its
#               hardware UUID; listed there, taken over.  Control MXFS_OFF_BOOT_PROOF=0: any other boot under this
#               machine identity reads as an earlier boot of this host and is taken over
#               (D-OFFLINE-CLAIM-OWNER-PROOF-PASSES-FOR-A-MEMORY-CLONE).
#   CLONEHW     the memory-state clone that has itself marked: this boot IS in the taker's boot record beside its
#               hardware UUID, and the mark is the original's (this machine-id, this boot id, this PID namespace, a pid
#               free here) from a machine with another hardware UUID.  Fix: the host identity folds the hardware UUID
#               in, the record reads as another machine's -- refused naming -D, and -D takes it over.  Control
#               MXFS_OFF_HOST_HARDWARE=0 (the identity the machine-id alone on both machines): "this boot, listed, its
#               pid gone", taken over.  The two mixed pairs (one side without a hardware UUID) refuse.
#   DOWNHERE    a mark naming this machine and THIS boot in another PID namespace (a container's run): -D <this
#               host> is refused -- a host running this command is not down for good.  Control
#               MXFS_OFF_DOWN_THIS_BOOT=0: -D takes it over (D-CHK-TAKEOVER-D-ACCEPTED-FOR-THIS-HOST-AND-PID-REUSE-
#               BLOCKS, the -D half).
#   PIDREUSE    a mark whose pid now belongs to a live process that is not the run (its start time is not the one
#               the record carries): taken over.  Control MXFS_OFF_PID_START=0: refused as RUNNING until that process
#               ends.  And a record carrying that process's own start time is refused as RUNNING in the fix too (the
#               same record's other half).
#   OWNMARK     chk_mxfs -a whose second look refuses after its mark landed (a heartbeat record changed in the
#               window MXFS_OFF_TEST_HOLD=marked holds open) on a device with no COMPARE AND WRITE: the mark stays.
#               Control CHK_MXFS_OWN_MARK_EXIT=0: exit 0 'another offline writer holds'.  Fix: exit 4, the text says
#               the mark is this run's own and names chk_mxfs -y -r, which then finishes
#               (D-CHK-POST-LOOK-RESTORE-REFUSED-LEAVES-OWN-MARK-A-EXITS-0, the exit half).
#   RSZDOWN     resize_mxfs -r -D <this host> against a resize_mxfs RUNNING on this host (held after its mark),
#               through a second loop of the same image.  Control MXFS_OFF_DOWN_THIS_BOOT=0: taken over on the
#               hostname alone, the taker resizes under the live run.  Fix: refused ('cannot state a running host
#               down'), the sector unchanged, the live run finishes
#               (D-RESIZE-R-D-TAKES-OVER-A-RUN-OF-THIS-HOST-ON-THE-HOSTNAME-ALONE).
#
# Prints one line per case and 'RESULT: PASS|FAIL offline_writers_check ...'.  Needs sudo -n.  Images in a fresh
# mktemp -d under OWC_WORKDIR (default /var/tmp: /mxfs is the rig's loaded sda), removed at the end.
# BOUND: the cases down to FOREIGN are about 30 formats and 60 tool runs of a second or two each plus 14 holds of
# 6 s: 206 s measured (2026-11-27).  The owner-proof cases add, per block size, 9 formats, about 30 tool runs and 4
# holds (STALL 2 x (12 + 6) s, OWNMARK 2 x 6 s): 55 s measured, 110 s for both.  CLONEHW (a format, six tool runs,
# five marks, no hold) prints its own wall: 1 s and 2 s measured.  With the early-take arms (each ADMRACE arm ~26 s:
# its 16 s hold and the change's liveness proof; each CHKRACE arm ~6 s), ENVCRC and BOOT2: 476 s measured in all
# (2026-11-28, 233 s for the 512-byte half), so the run is bounded at 500 s; every tool call carries its own 120 s
# timeout.
set -u
cd "$(dirname "$0")/.." || exit 2
RESIZE=${RESIZE:-tools/resize_mxfs}
CHK=${CHK:-tools/chk_mxfs}
ADMIN=${ADMIN:-tools/mxfs_admin}
MKFS=${MKFS:-tools/mkfs_mxfs}
W=$(mktemp -d "${OWC_WORKDIR:-/var/tmp}/owc.XXXXXX") || exit 2
fails=0
: > "$W/loops"
cleanup() {
    local l
    # only a loop still backed by one of this run's images: a loop number this run detached long ago may be another
    # harness's device by now, and detaching it there takes that harness's volume away under its tool (measured
    # 2026-11-27: tests/resize_offline_check.sh's exit detached the loop of this harness's STALL case mid-run)
    while read -r l; do
        [ -n "$l" ] || continue
        case "$(losetup -n -O BACK-FILE "$l" 2>/dev/null)" in "$W"/*) timeout 20 sudo -n losetup -d "$l" 2>/dev/null ;; esac
    done < "$W/loops"
    rm -rf -- "$W"
}
trap cleanup EXIT
# the tools refuse a loop device (it could be an image on shared storage) except for a harness's own.  Every run's boot
# record (tools/mxfs_offline.h THIS MACHINE'S BOOTS) is a file of this harness, never the host's /var/lib/mxfs one: the
# tools list this boot there themselves, and the owner-proof cases add a forged boot to it
BOOTS=$W/boots
st() { timeout 120 sudo -n env MXFS_OFF_TEST_LOOP=1 RESIZE_MXFS_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" "$@"; }
newloop() {  # <lbs> <img>: a loop over img, recorded for the cleanup
    local l
    l=$(st losetup -f --show --direct-io=on -b "$1" "$2") || return 1
    echo "$l" >> "$W/loops"
    echo "$l"
}
mkvol() {  # <lbs> <img>: format a fresh 10 GiB image; prints its loop
    local l
    truncate -s 10G "$2"
    l=$(newloop "$1" "$2") || return 1
    st "$MKFS" -f "$l" > "$2.mkfs" 2>&1 || { echo MKFSFAIL; return 1; }
    echo "$l"
}
drop() { local l; for l in "$@"; do timeout 20 sudo -n losetup -d "$l" 2>/dev/null; done; }
# off dblocks agcount from the resize tool's dry run
geom() { st "$RESIZE" -n -v "$1" 2>&1 | awk '/xfs_data_offset=/ {sub(/.*xfs_data_offset=/,""); o=$1} /dblocks=/ {for (i=1;i<=NF;i++) {if ($i ~ /^dblocks=/) {sub(/dblocks=/,"",$i); d=$i} if ($i ~ /^agcount=/) {sub(/agcount=/,"",$i); a=$i}}} END {print o, d, a}'; }
envword() {  # <loop> <byte offset>: a u64 of the envelope
    st python3 -c 'import os,struct,sys; fd=os.open(sys.argv[1],os.O_RDONLY); print(struct.unpack_from("<Q", os.pread(fd,4096,0), int(sys.argv[2]))[0])' "$1" "$2"
}
inprogress() {  # <loop> <off> <lbs>: the primary superblock's sb_inprogress byte
    st python3 -c 'import os,sys; fd=os.open(sys.argv[1],os.O_RDONLY); print(os.pread(fd,int(sys.argv[3]),int(sys.argv[2]))[126])' "$1" "$2" "$3"
}
spoil() {  # <loop> <off> <lbs>: the primary's sb_fdblocks off by 1000, CRC refreshed
    st python3 tools/xfs_block_patch.py "$1" "$2" "$3" 224 144 8 -1000 > /dev/null
}
grow() {  # <img> <loop>: the image grown by two and a half AGs' worth (5 GiB), the loop told
    truncate -s 15G "$1"
    st losetup -c "$2"
}
sbf() {  # <loop> <off>: the primary superblock sector as the platter holds it: "ip=<sb_inprogress> pid=<the owner record's pid, 0 none> gen=<run generation> fdb=<sb_fdblocks>"
    st python3 -c 'import mmap,os,struct,sys
fd=os.open(sys.argv[1],os.O_RDONLY|os.O_DIRECT); m=mmap.mmap(-1,4096); os.preadv(fd,[m],int(sys.argv[2])); s=bytes(m[:512])
pid=struct.unpack_from("<I",s,396)[0] if s[384:392]==b"MXOFFRUN" else 0
gen=struct.unpack_from("<Q",s,504)[0] if s[496:504]==b"MXOFFGEN" else 0
print("ip=%d pid=%d gen=%d fdb=%d" % (s[126],pid,gen,struct.unpack_from(">Q",s,144)[0]))' "$1" "$2"
}
hbflip() {  # <loop>: one byte of heartbeat slot 0's record flipped on the platter (its timestamp field; the envelope's disklock_offset is the u64 at byte 64) -- what a node claiming a slot changes; twice puts it back
    st python3 -c 'import mmap,os,struct,sys
fd=os.open(sys.argv[1],os.O_RDWR|os.O_DIRECT); e=mmap.mmap(-1,4096); os.preadv(fd,[e],0); dl=struct.unpack_from("<Q",e,64)[0]
b=mmap.mmap(-1,4096); os.preadv(fd,[b],dl); b[16]^=0x5a; os.pwritev(fd,[b],dl); os.fsync(fd)' "$1"
}
mark() {  # <loop> <tool> <host> [field=value ...]: an owner record no run of this host can be made to leave
    st python3 tests/offline_mark_write.py "$@"
}
took() { grep -c 'claimed .* for the repair' "$1"; }
THISBOOT=$(tr -d - < /proc/sys/kernel/random/boot_id)

for lbs in 512 4096; do
    # ---- CLEAN
    img=$W/clean_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "CLEAN $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    # a fresh format's lazy sb_fdblocks is corrected by the first -y (the checker counts freeblks + flcount +
    # btreeblks); the second -y finds nothing.  Taking its claim at its first write (MXFS_OFF_EARLY_TAKE=0) it takes
    # none; taking it before its reads (the default) it claims, writes nothing, and its end clears the mark
    st "$CHK" -y "$l" > "$img.chk0" 2>&1
    for et in 0 1; do
        st env MXFS_OFF_EARLY_TAKE=$et "$CHK" -y "$l" > "$img.chk$et" 2>&1; rc=$?
        ip=$(inprogress "$l" "$off" "$lbs")
        cl=$(grep -c 'claimed .* for the repair' "$img.chk$et")
        echo "CLEAN $lbs early_take=$et chk_rc=$rc claimed=$cl inprogress=$ip"
        want=0; [ "$et" = 1 ] && want=1
        { [ "$rc" = 0 ] && [ "$cl" = "$want" ] && [ "$ip" = 0 ]; } || { fails=$((fails + 1)); echo "  FAIL clean $lbs early_take=$et: $(tail -3 "$img.chk$et" | tr '\n' ' ' | cut -c1-300)"; }
    done
    drop "$l"; rm -f "$img"

    # ---- REPAIR
    img=$W/repair_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "REPAIR $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    st "$CHK" -y "$l" > "$img.chk" 2>&1; rc=$?
    ip=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.chk2" 2>&1; rc2=$?
    echo "REPAIR $lbs chk_rc=$rc claimed=$(grep -c 'claimed .* for the repair' "$img.chk") inprogress_after=$ip chk_n_after=$rc2"
    { [ "$rc" = 1 ] && grep -q 'claimed .* for the repair' "$img.chk" && [ "$ip" = 0 ] && [ "$rc2" = 0 ]; } || { fails=$((fails + 1)); echo "  FAIL repair $lbs: $(grep -m3 -E 'ERROR|refused|fdblocks' "$img.chk" | tr '\n' ' ' | cut -c1-300)"; }
    drop "$l"; rm -f "$img"

    # ---- CHKRACE (control, then the claim taken at the first write, then taken before the reads)
    for arm in ctl fix early; do
        img=$W/chkrace_${arm}_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "CHKRACE $arm $lbs setup failed"; fails=$((fails + 1)); continue; }
        read -r off db ac <<<"$(geom "$l")"
        spoil "$l" "$off" "$lbs"
        grow "$img" "$l"
        l2=$(newloop "$lbs" "$img")
        ex=1; [ "$arm" = ctl ] && ex=0
        et=0; [ "$arm" = early ] && et=1
        ( st env CHK_MXFS_RUN_EXCLUSION=$ex MXFS_OFF_EARLY_TAKE=$et CHK_MXFS_TEST_HOLD=prewrite:6 "$CHK" -y "$l" > "$img.chk" 2>&1; echo "RC=$?" >> "$img.chk" ) &
        t=0; while [ "$t" -lt 100 ] && ! grep -q 'TEST HOLD at prewrite for' "$img.chk" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
        st "$RESIZE" -v "$l2" > "$img.rsz" 2>&1; rrc=$?
        wait
        crc=$(sed -n 's/^RC=//p' "$img.chk")
        read -r _ db2 ac2 <<<"$(geom "$l2")"
        echo "CHKRACE $arm $lbs resize_rc=$rrc chk_rc=$crc dblocks=$db->$db2 agcount=$ac->$ac2 refusal=$(grep -c 'changed since this run read it' "$img.chk")"
        if [ "$arm" = ctl ]; then
            # exposed: the resize grew it and chk's write took the primary back to the old geometry
            { [ "$rrc" = 0 ] && [ "$db2" = "$db" ]; } || { fails=$((fails + 1)); echo "  FAIL chkrace control $lbs (not exposed): $(tail -2 "$img.chk" | tr '\n' ' ' | cut -c1-200)"; }
        elif [ "$arm" = early ]; then
            # chk holds its mark through every read: the resize meets it and refuses naming chk_mxfs, nothing of it is
            # written, and chk repairs the volume it read (rc 1) with no resize between its reads and its write
            echo "  CHKRACE early $lbs resize_names_chk=$(grep -c 'chk_mxfs' "$img.rsz") claimed=$(took "$img.chk")"
            { [ "$rrc" != 0 ] && grep -q 'chk_mxfs' "$img.rsz" && [ "$crc" = 1 ] && [ "$db2" = "$db" ] && [ "$(took "$img.chk")" = 1 ]; } || { fails=$((fails + 1)); echo "  FAIL chkrace early $lbs: rsz: $(grep -m2 -E 'refus|chk_mxfs' "$img.rsz" | tr '\n' ' ' | cut -c1-200) chk: $(grep -m3 -E 'refused|changed|claimed' "$img.chk" | tr '\n' ' ' | cut -c1-200)"; }
        else
            { [ "$rrc" = 0 ] && [ "$crc" = 8 ] && [ "$db2" -gt "$db" ] && grep -q 'changed since this run read it' "$img.chk"; } || { fails=$((fails + 1)); echo "  FAIL chkrace fix $lbs: $(grep -m3 -E 'refused|changed|claimed' "$img.chk" | tr '\n' ' ' | cut -c1-300)"; }
        fi
        drop "$l" "$l2"; rm -f "$img"
    done

    # ---- ADMRACE (control, then fix): the envelope's xfs_data_size (struct mxfs_ondisk_super byte 40).  mxfs_admin
    # runs on the image file itself (its liveness proof reads PR keys on any block device, which a loop has none of:
    # it refuses every loop, in both arms), the resize on a loop over the same file
    for arm in ctl fix early; do
        img=$W/admrace_${arm}_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "ADMRACE $arm $lbs setup failed"; fails=$((fails + 1)); continue; }
        grow "$img" "$l"
        l2=$(newloop "$lbs" "$img")
        ds0=$(envword "$l" 40)
        ex=1; [ "$arm" = ctl ] && ex=0
        et=0; [ "$arm" = early ] && et=1
        ( st env MXFS_ADMIN_RUN_EXCLUSION=$ex MXFS_OFF_EARLY_TAKE=$et MXFS_ADMIN_TEST_HOLD=prewrite:16 "$ADMIN" -c owcname "$img" > "$img.adm" 2>&1; echo "RC=$?" >> "$img.adm" ) &
        t=0; while [ "$t" -lt 150 ] && ! grep -q 'TEST HOLD at prewrite for' "$img.adm" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
        st "$RESIZE" -v "$l2" > "$img.rsz" 2>&1; rrc=$?
        ds1=$(envword "$l2" 40)
        wait
        arc=$(sed -n 's/^RC=//p' "$img.adm")
        ds2=$(envword "$l2" 40)
        echo "ADMRACE $arm $lbs resize_rc=$rrc admin_rc=$arc xfs_data_size=$ds0->$ds1 (after the resize)->$ds2 (after mxfs_admin)"
        if [ "$arm" = ctl ]; then
            { [ "$rrc" = 0 ] && [ "$ds1" -gt "$ds0" ] && [ "$ds2" = "$ds0" ]; } || { fails=$((fails + 1)); echo "  FAIL admrace control $lbs (not exposed): $(tail -2 "$img.adm" | tr '\n' ' ' | cut -c1-200)"; }
        elif [ "$arm" = early ]; then
            # mxfs_admin holds its mark from its open: the resize meets it and refuses naming mxfs_admin, nothing of it
            # is written, and the change lands on the volume mxfs_admin read (rc 0, the envelope's size unchanged)
            echo "  ADMRACE early $lbs resize_names_admin=$(grep -c 'mxfs_admin' "$img.rsz")"
            { [ "$rrc" != 0 ] && grep -q 'mxfs_admin' "$img.rsz" && [ "$arc" = 0 ] && [ "$ds1" = "$ds0" ] && [ "$ds2" = "$ds0" ]; } || { fails=$((fails + 1)); echo "  FAIL admrace early $lbs: rsz: $(grep -m2 -E 'refus|mxfs_admin' "$img.rsz" | tr '\n' ' ' | cut -c1-200) adm: $(tail -2 "$img.adm" | tr '\n' ' ' | cut -c1-200)"; }
        else
            { [ "$rrc" = 0 ] && [ "$arc" != 0 ] && [ "$ds2" = "$ds1" ] && grep -q 'changed since this run read it' "$img.adm"; } || { fails=$((fails + 1)); echo "  FAIL admrace fix $lbs: $(grep -m3 -E 'refused|changed' "$img.adm" | tr '\n' ' ' | cut -c1-300)"; }
        fi
        drop "$l" "$l2"; rm -f "$img"
    done

    # ---- BOOT: chk -a on both loops at once
    img=$W/boot_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "BOOT $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    l2=$(newloop "$lbs" "$img")
    ( st env CHK_MXFS_TEST_HOLD=prewrite:3 "$CHK" -a "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
    ( st env CHK_MXFS_TEST_HOLD=prewrite:3 "$CHK" -a "$l2" > "$img.b" 2>&1; echo "RC=$?" >> "$img.b" ) &
    wait
    ra=$(sed -n 's/^RC=//p' "$img.a"); rb=$(sed -n 's/^RC=//p' "$img.b")
    ip=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    # one run repairs (rc 1), the other leaves it to that one (rc 0, 'nothing repaired here').  Loop devices have no
    # COMPARE AND WRITE, so both may mark within the same instant; the one whose mark is overwritten stops at its
    # first superblock write, before writing anything (on SCSI the COMPARE AND WRITE decides it at once: the rig lap)
    noth=$(cat "$img.a" "$img.b" | grep -c 'nothing repaired here')
    echo "BOOT $lbs rc=$ra/$rb left_to_the_other=$noth inprogress_after=$ip chk_n_after=$rn"
    { [ "$noth" = 1 ] && [ "$ip" = 0 ] && [ "$rn" = 0 ] && [ "$(( ra + rb ))" = 1 ]; } || { fails=$((fails + 1)); echo "  FAIL boot $lbs: a: $(tail -2 "$img.a" | tr '\n' ' ' | cut -c1-160) b: $(tail -2 "$img.b" | tr '\n' ' ' | cut -c1-160)"; }
    drop "$l" "$l2"; rm -f "$img"

    # ---- KILL: chk killed holding its claim, then the way back
    img=$W/kill_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "KILL $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    ( exec sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" CHK_MXFS_TEST_HOLD=claimed:30 sh -c 'echo $$ > '"$W/kill.pid"'; exec '"$CHK"' -y '"$l" > "$img.k" 2>&1 ) &
    t=0; while [ "$t" -lt 150 ] && ! grep -q 'TEST HOLD at claimed for' "$img.k" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
    sudo -n kill -9 "$(cat "$W/kill.pid")"; wait
    ip=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.n1" 2>&1
    st "$RESIZE" -v "$l" > "$img.r" 2>&1; rr=$?
    st "$CHK" -y "$l" > "$img.y" 2>&1; ry=$?
    st "$CHK" -y -r "$l" > "$img.yr" 2>&1; ryr=$?
    ip2=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.n2" 2>&1; rn=$?
    echo "KILL $lbs inprogress_after_kill=$ip chk_n_names=$(grep -c 'run chk_mxfs -y -r' "$img.n1") resize_rc=$rr resize_names=$(grep -c 'chk_mxfs -y -r' "$img.r") chk_y_rc=$ry chk_y_r_rc=$ryr false_refusals_after_r=$(grep -c 'refused' "$img.yr") inprogress_after=$ip2 chk_n_after=$rn"
    { [ "$ip" = 1 ] && grep -q 'run chk_mxfs -y -r' "$img.n1" && [ "$rr" = 1 ] && grep -q 'chk_mxfs -y -r' "$img.r" && [ "$ry" = 8 ] && { [ "$ryr" = 0 ] || [ "$ryr" = 1 ]; } && ! grep -q 'refused' "$img.yr" && [ "$ip2" = 0 ] && [ "$rn" = 0 ]; } || { fails=$((fails + 1)); echo "  FAIL kill $lbs: $(tail -2 "$img.yr" | tr '\n' ' ' | cut -c1-200)"; }

    # ---- LIVE: chk -y -r against a LIVE chk run's mark (code review of the claim, F1): it must refuse, saying the
    # owner cannot be shown stopped and naming -D, the mark left the live run's.  The control
    # (MXFS_OFF_TAKEOVER_PROOF=0, the takeover as before the proof) takes the live run's mark over: the defect.
    img=$W/live_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "LIVE $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    ( exec sudo -n env MXFS_OFF_TEST_LOOP=1 MXFS_OFF_BOOT_RECORD="$BOOTS" CHK_MXFS_TEST_HOLD=claimed:25 sh -c 'echo $$ > '"$W/live.pid"'; exec '"$CHK"' -y '"$l" > "$img.live" 2>&1 ) &
    t=0; while [ "$t" -lt 150 ] && ! grep -q 'TEST HOLD at claimed for' "$img.live" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
    # the takeover from a second loop over the same image ("another node": the live run holds the first O_EXCL)
    l2=$(newloop "$lbs" "$img")
    st "$CHK" -y -r "$l2" > "$img.yr" 2>&1; ryr=$?
    # -D naming this very host never takes over a run provably alive here (code re-review of the claim, N4)
    st "$CHK" -y -r -D "$(hostname)" "$l2" > "$img.yrd" 2>&1; ryrd=$?
    ip=$(inprogress "$l2" "$off" "$lbs")
    st env MXFS_OFF_TAKEOVER_PROOF=0 "$CHK" -y -r "$l2" > "$img.ctl" 2>&1; rctl=$?
    wait
    st "$CHK" -y -r "$l" > "$img.fin" 2>&1
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    echo "LIVE $lbs takeover_rc=$ryr names_proof=$(grep -cE 'cannot be shown stopped|RUNNING on this host' "$img.yr") inprogress_while_live=$ip control_rc=$rctl control_took_over=$(grep -c 'claimed .* for the repair' "$img.ctl") chk_n_after=$rn"
    echo "LIVE $lbs -D_on_a_live_owner_rc=$ryrd names_running=$(grep -c 'RUNNING on this host' "$img.yrd")"
    # both loops are on this host, so the owner proof finds the live run RUNNING here (code re-review N4) before it
    # would say 'cannot be shown stopped' and name -D (what a run on another node gets)
    { [ "$ryr" = 8 ] && grep -qE 'cannot be shown stopped|RUNNING on this host' "$img.yr" && [ "$ip" = 1 ] &&
      [ "$ryrd" = 8 ] && grep -q 'RUNNING on this host' "$img.yrd" &&
      { [ "$rctl" = 0 ] || [ "$rctl" = 1 ]; } && [ "$rn" = 0 ]; } ||
        { fails=$((fails + 1)); echo "  FAIL live $lbs: $(tail -2 "$img.yr" | tr '\n' ' ' | cut -c1-200) | control: $(tail -2 "$img.ctl" | tr '\n' ' ' | cut -c1-160)"; }
    drop "$l" "$l2"; rm -f "$img"

    # ---- FOREIGNHOST: the mark of a run on ANOTHER machine (its owner record names a machine identity and a boot
    # that are not this host's), no -D: nothing here can show that run stopped, so -r refuses and names -D <its host>.
    # The control (the takeover as before the proof) takes it over on the operator's -r alone.
    img=$W/fhost_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "FOREIGNHOST $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    mark "$l" 2 otherhost-x > "$img.mark" 2>&1
    st "$CHK" -y -r "$l" > "$img.yr" 2>&1; ryr=$?
    ip=$(inprogress "$l" "$off" "$lbs")
    st env MXFS_OFF_TAKEOVER_PROOF=0 "$CHK" -y -r "$l" > "$img.ctl" 2>&1; rctl=$?
    ip2=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    echo "FOREIGNHOST $lbs fix_rc=$ryr cannot_be_shown_stopped=$(grep -c 'cannot be shown stopped' "$img.yr") names_D=$(grep -c 'state it with -D otherhost-x' "$img.yr") fix_took_over=$(took "$img.yr") inprogress_after_fix=$ip control_rc=$rctl control_took_over=$(took "$img.ctl") inprogress_after_control=$ip2 chk_n_after=$rn"
    { grep -q MARK_OK "$img.mark" && [ "$ryr" = 8 ] && grep -q 'cannot be shown stopped' "$img.yr" && grep -q 'state it with -D otherhost-x' "$img.yr" &&
      [ "$(took "$img.yr")" = 0 ] && [ "$ip" = 1 ] && { [ "$rctl" = 0 ] || [ "$rctl" = 1 ]; } && [ "$(took "$img.ctl")" = 1 ] && [ "$ip2" = 0 ] && [ "$rn" = 0 ]; } ||
        { fails=$((fails + 1)); echo "  FAIL foreignhost $lbs: $(tail -2 "$img.yr" | tr '\n' ' ' | cut -c1-200) | control: $(tail -2 "$img.ctl" | tr '\n' ' ' | cut -c1-160)"; }
    drop "$l"; rm -f "$img"

    # ---- STALL (control, then fix): the takeover of a LIVE run, its consequence shown.  chk -y is stalled inside its
    # first write under the claim (midwrite: the write has found the mark still its own and has not written yet -- no
    # check the stalled process makes can see past that point), and stalled again once its writes are done
    # (prerelease), so the sector can be read between.  sb_at_stall / after_taker / after_stalled_write / end are the
    # primary superblock sector read from the platter (sbf) at those four moments.
    for arm in ctl fix; do
        img=$W/stall_${arm}_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "STALL $arm $lbs setup failed"; fails=$((fails + 1)); continue; }
        read -r off db ac <<<"$(geom "$l")"
        spoil "$l" "$off" "$lbs"
        ( st env MXFS_OFF_TEST_HOLD=midwrite:12,prerelease:6 "$CHK" -y "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
        t=0; while [ "$t" -lt 100 ] && ! grep -q 'TEST HOLD at midwrite for' "$img.a" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
        l2=$(newloop "$lbs" "$img")
        s0=$(sbf "$l2" "$off")
        pf=1; [ "$arm" = ctl ] && pf=0
        st env MXFS_OFF_TAKEOVER_PROOF=$pf "$CHK" -y -r "$l2" > "$img.b" 2>&1; rb=$?
        s1=$(sbf "$l2" "$off")
        t=0; while [ "$t" -lt 100 ] && ! grep -q 'TEST HOLD at prerelease for\|^RC=' "$img.a" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
        s2=$(sbf "$l2" "$off")
        wait
        ra=$(sed -n 's/^RC=//p' "$img.a")
        s3=$(sbf "$l2" "$off")
        st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
        apid=${s0#*pid=}; apid=${apid%% *}
        # the pair: the taker left the volume unmarked, and the sector then reads marked by the stalled run again
        pair=0; case "$s1" in "ip=0 "*) case "$s2" in "ip=1 pid=$apid "*) pair=1 ;; esac ;; esac
        echo "STALL $arm $lbs taker_rc=$rb taker_took_over=$(took "$img.b") taker_refused_running=$(grep -c 'RUNNING on this host' "$img.b") stalled_rc=$ra sb_at_stall=[$s0] after_taker=[$s1] after_stalled_write=[$s2] end=[$s3] stalled_write_after_takers=$pair chk_n_after=$rn"
        if [ "$arm" = ctl ]; then
            { { [ "$rb" = 0 ] || [ "$rb" = 1 ]; } && [ "$(took "$img.b")" = 1 ] && [ "$pair" = 1 ]; } ||
                { fails=$((fails + 1)); echo "  FAIL stall control $lbs (not exposed): a: $(tail -3 "$img.a" | tr '\n' ' ' | cut -c1-240) b: $(tail -2 "$img.b" | tr '\n' ' ' | cut -c1-160)"; }
        else
            { [ "$rb" = 8 ] && grep -q 'RUNNING on this host' "$img.b" && [ "$(took "$img.b")" = 0 ] && [ "$s1" = "$s0" ] && [ "$pair" = 0 ] &&
              [ "$ra" = 1 ] && [ "${s3%% *}" = "ip=0" ] && [ "$rn" = 0 ]; } ||
                { fails=$((fails + 1)); echo "  FAIL stall fix $lbs: a: $(tail -3 "$img.a" | tr '\n' ' ' | cut -c1-240) b: $(tail -2 "$img.b" | tr '\n' ' ' | cut -c1-160) n: $(tail -2 "$img.n" | tr '\n' ' ' | cut -c1-200)"; }
        fi
        drop "$l" "$l2"; rm -f "$img"
    done

    # ---- CLONE: this machine's identity under a boot id this machine never ran.  The record is what a chk_mxfs
    # run on a machine cloned with this one's /etc/machine-id leaves: no run of this host can write it.  The boot
    # record is the harness's own file (BOOTS), which the tools of the cases above listed this boot in themselves; the
    # 'listed' arm adds the forged boot beside the hardware UUID that line carries.
    img=$W/clone_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "CLONE $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    fb=$(python3 -c 'import os; print(os.urandom(16).hex())')
    mark "$l" 2 "$(hostname)" machine=this boot="$fb" pidns=this > "$img.mark" 2>&1
    st "$CHK" -y -r "$l" > "$img.fixu" 2>&1; r1=$?
    ip1=$(inprogress "$l" "$off" "$lbs")
    st env MXFS_OFF_BOOT_PROOF=0 "$CHK" -y -r "$l" > "$img.ctl" 2>&1; r2=$?
    ip2=$(inprogress "$l" "$off" "$lbs")
    spoil "$l" "$off" "$lbs"
    mark "$l" 2 "$(hostname)" machine=this boot="$fb" pidns=this >> "$img.mark" 2>&1
    uuid=$(awk 'NR==1 {print $2}' "$BOOTS" 2>/dev/null)
    st sh -c 'printf "%s %s\n" "$1" "$2" >> "$3"' sh "$fb" "$uuid" "$BOOTS"
    st "$CHK" -y -r "$l" > "$img.fixl" 2>&1; r3=$?
    ip3=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    echo "CLONE $lbs fix_unlisted_rc=$r1 names_D=$(grep -c "state it with -D $(hostname)" "$img.fixu") names_boot_record=$(grep -c 'boot record does not list' "$img.fixu") fix_unlisted_took_over=$(took "$img.fixu") inprogress=$ip1 control_rc=$r2 control_took_over=$(took "$img.ctl") inprogress=$ip2 hardware_uuid_listed=$( [ ${#uuid} = 36 ] && echo 1 || echo 0) fix_listed_rc=$r3 fix_listed_took_over=$(took "$img.fixl") inprogress=$ip3 chk_n_after=$rn"
    { [ "$(grep -c MARK_OK "$img.mark")" = 2 ] && [ "$r1" = 8 ] && grep -q "state it with -D $(hostname)" "$img.fixu" && grep -q 'boot record does not list' "$img.fixu" &&
      [ "$(took "$img.fixu")" = 0 ] && [ "$ip1" = 1 ] && { [ "$r2" = 0 ] || [ "$r2" = 1 ]; } && [ "$(took "$img.ctl")" = 1 ] && [ "$ip2" = 0 ] &&
      [ ${#uuid} = 36 ] && { [ "$r3" = 0 ] || [ "$r3" = 1 ]; } && [ "$(took "$img.fixl")" = 1 ] && [ "$ip3" = 0 ] && [ "$rn" = 0 ]; } ||
        { fails=$((fails + 1)); echo "  FAIL clone $lbs: unlisted: $(tail -2 "$img.fixu" | tr '\n' ' ' | cut -c1-200) | control: $(tail -2 "$img.ctl" | tr '\n' ' ' | cut -c1-120) | listed: $(tail -2 "$img.fixl" | tr '\n' ' ' | cut -c1-160)"; }
    drop "$l"; rm -f "$img"

    # ---- CLONEHW: the memory-state clone that has itself marked.  The taker's boot record lists THIS boot beside the
    # taker's hardware UUID (the tools of the cases above listed it: the state of a clone that has run a marking tool),
    # and the record on the volume is the ORIGINAL's -- this machine-id, this boot id, this PID namespace, a pid that is
    # free here -- written by a machine whose hardware UUID is another.  The host identity folds the hardware UUID in
    # (tools/mxfs_offline.h THE HOST IDENTITY A MARK CARRIES), so the fix reads it as another machine's: refused,
    # naming -D, and -D <its host> is the way on.  Each arm's record is the one the original writes under that arm's
    # code: the control (MXFS_OFF_HOST_HARDWARE=0, the identity the machine-id alone, written and compared) meets a
    # machine-id-alone record, finds "this machine, this boot, listed, its pid gone" and takes the live original's mark
    # over.  Between them, the two mixed pairs, which must refuse and never take over: a record written with no
    # hardware UUID read by a reader that has one, and this machine's own record (its hardware UUID folded in) read by
    # a reader that has none (the control's reader stands in for a machine that cannot read its UUID).
    t0=$SECONDS
    img=$W/clonehw_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "CLONEHW $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    listed=$(grep -c "^$THISBOOT " "$BOOTS" 2>/dev/null)
    fp=$(sh -c 'echo $$')                       # a process that has ended: its pid is free here
    free=$( [ -e "/proc/$fp" ] && echo 0 || echo 1)
    ohw=$(python3 -c 'import uuid; print(uuid.uuid4())')    # the original's hardware UUID: not this machine's
    mark "$l" 2 "$(hostname)" machine=this hw="$ohw" boot=this pidns=this pid="$fp" > "$img.mark" 2>&1
    st "$CHK" -y -r "$l" > "$img.fix" 2>&1; r1=$?
    ip1=$(inprogress "$l" "$off" "$lbs")
    mark "$l" - - edit machine=this hw=none >> "$img.mark" 2>&1
    st "$CHK" -y -r "$l" > "$img.nohww" 2>&1; r2=$?
    mark "$l" - - edit machine=this hw=this >> "$img.mark" 2>&1
    st env MXFS_OFF_HOST_HARDWARE=0 "$CHK" -y -r "$l" > "$img.nohwr" 2>&1; r3=$?
    ip3=$(inprogress "$l" "$off" "$lbs")
    mark "$l" - - edit machine=this hw=none >> "$img.mark" 2>&1
    st env MXFS_OFF_HOST_HARDWARE=0 "$CHK" -y -r "$l" > "$img.ctl" 2>&1; r4=$?
    ip4=$(inprogress "$l" "$off" "$lbs")
    spoil "$l" "$off" "$lbs"
    mark "$l" 2 "$(hostname)" machine=this hw="$ohw" boot=this pidns=this pid="$fp" >> "$img.mark" 2>&1
    st "$CHK" -y -r -D "$(hostname)" "$l" > "$img.fixd" 2>&1; r5=$?
    ip5=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    echo "CLONEHW $lbs this_boot_listed=$listed pid_free=$free fix_rc=$r1 cannot_be_shown_stopped=$(grep -c 'cannot be shown stopped' "$img.fix") names_D=$(grep -c "state it with -D $(hostname)" "$img.fix") fix_took_over=$(took "$img.fix") inprogress=$ip1 writer_without_hw_rc=$r2 took_over=$(took "$img.nohww") reader_without_hw_rc=$r3 took_over=$(took "$img.nohwr") inprogress=$ip3 control_rc=$r4 control_took_over=$(took "$img.ctl") inprogress=$ip4 fix_D_rc=$r5 fix_D_took_over=$(took "$img.fixd") inprogress=$ip5 chk_n_after=$rn wall=$((SECONDS - t0))s"
    { [ "$(grep -c MARK_OK "$img.mark")" = 5 ] && [ "$listed" = 1 ] && [ "$free" = 1 ] &&
      [ "$r1" = 8 ] && grep -q 'cannot be shown stopped' "$img.fix" && grep -q "state it with -D $(hostname)" "$img.fix" && [ "$(took "$img.fix")" = 0 ] && [ "$ip1" = 1 ] &&
      [ "$r2" = 8 ] && grep -q 'cannot be shown stopped' "$img.nohww" && [ "$(took "$img.nohww")" = 0 ] &&
      [ "$r3" = 8 ] && grep -q 'cannot be shown stopped' "$img.nohwr" && [ "$(took "$img.nohwr")" = 0 ] && [ "$ip3" = 1 ] &&
      { [ "$r4" = 0 ] || [ "$r4" = 1 ]; } && [ "$(took "$img.ctl")" = 1 ] && [ "$ip4" = 0 ] &&
      { [ "$r5" = 0 ] || [ "$r5" = 1 ]; } && [ "$(took "$img.fixd")" = 1 ] && [ "$ip5" = 0 ] && [ "$rn" = 0 ]; } ||
        { fails=$((fails + 1)); echo "  FAIL clonehw $lbs: marks: $(grep -c MARK_OK "$img.mark") $(grep -v MARK_OK "$img.mark" | tail -1 | cut -c1-120) | fix: $(tail -2 "$img.fix" | tr '\n' ' ' | cut -c1-200) | writer without: $(tail -1 "$img.nohww" | cut -c1-160) | reader without: $(tail -1 "$img.nohwr" | cut -c1-160) | control: $(tail -2 "$img.ctl" | tr '\n' ' ' | cut -c1-160) | -D: $(tail -2 "$img.fixd" | tr '\n' ' ' | cut -c1-160)"; }
    drop "$l"; rm -f "$img"

    # ---- DOWNHERE: this machine, THIS boot (listed in the boot record by the cases above), another PID namespace --
    # the record a run inside a container on this host leaves.  -D <this host> states a host down for good that is
    # running this very command.
    img=$W/downhere_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "DOWNHERE $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    mark "$l" 2 "$(hostname)" machine=this boot=this pidns=12345 > "$img.mark" 2>&1
    listed=$(grep -c "^$THISBOOT " "$BOOTS" 2>/dev/null)
    st "$CHK" -y -r "$l" > "$img.yr" 2>&1; r0=$?
    st "$CHK" -y -r -D "$(hostname)" "$l" > "$img.yrd" 2>&1; r1=$?
    ip1=$(inprogress "$l" "$off" "$lbs")
    st env MXFS_OFF_DOWN_THIS_BOOT=0 "$CHK" -y -r -D "$(hostname)" "$l" > "$img.ctl" 2>&1; r2=$?
    ip2=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    echo "DOWNHERE $lbs this_boot_listed=$listed no_D_rc=$r0 fix_D_rc=$r1 says_running_host=$(grep -c 'cannot state a running host down' "$img.yrd") fix_took_over=$(took "$img.yrd") inprogress=$ip1 control_D_rc=$r2 control_took_over=$(took "$img.ctl") inprogress=$ip2 chk_n_after=$rn"
    { grep -q MARK_OK "$img.mark" && [ "$listed" = 1 ] && [ "$r0" = 8 ] && [ "$r1" = 8 ] && grep -q 'cannot state a running host down' "$img.yrd" &&
      [ "$(took "$img.yrd")" = 0 ] && [ "$ip1" = 1 ] && { [ "$r2" = 0 ] || [ "$r2" = 1 ]; } && [ "$(took "$img.ctl")" = 1 ] && [ "$ip2" = 0 ] && [ "$rn" = 0 ]; } ||
        { fails=$((fails + 1)); echo "  FAIL downhere $lbs: -D: $(tail -2 "$img.yrd" | tr '\n' ' ' | cut -c1-240) | control: $(tail -2 "$img.ctl" | tr '\n' ' ' | cut -c1-160)"; }
    drop "$l"; rm -f "$img"

    # ---- PIDREUSE: the owner is gone and its pid belongs to another live process (a sleep of this harness).  The
    # record carries the start time the owner had (any that is not that process's); the control knows no start time
    # and reads the pid as the owner RUNNING.  A record carrying the live process's OWN start time is a live owner in
    # the fix too.
    img=$W/pidreuse_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "PIDREUSE $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    sleep 120 & sp=$!
    real=$(awk '{print $22}' "/proc/$sp/stat")
    mark "$l" 2 "$(hostname)" machine=this boot=this pidns=this pid="$sp" start=$((real - 4321)) > "$img.mark" 2>&1
    st env MXFS_OFF_PID_START=0 "$CHK" -y -r "$l" > "$img.ctl" 2>&1; r1=$?
    ip1=$(inprogress "$l" "$off" "$lbs")
    mark "$l" - - edit start="$real" >> "$img.mark" 2>&1
    st "$CHK" -y -r "$l" > "$img.same" 2>&1; r2=$?
    mark "$l" - - edit start=$((real - 4321)) >> "$img.mark" 2>&1
    st "$CHK" -y -r "$l" > "$img.fix" 2>&1; r3=$?
    ip3=$(inprogress "$l" "$off" "$lbs")
    alive=$(kill -0 "$sp" 2>/dev/null && echo 1 || echo 0)
    kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    echo "PIDREUSE $lbs pid=$sp its_start=$real control_rc=$r1 control_says_running=$(grep -c 'RUNNING on this host' "$img.ctl") inprogress=$ip1 fix_same_start_rc=$r2 says_running=$(grep -c 'RUNNING on this host' "$img.same") fix_other_start_rc=$r3 fix_took_over=$(took "$img.fix") inprogress=$ip3 pid_still_alive=$alive chk_n_after=$rn"
    { [ "$(grep -c MARK_OK "$img.mark")" = 3 ] && [ "$r1" = 8 ] && grep -q 'RUNNING on this host' "$img.ctl" && [ "$ip1" = 1 ] &&
      [ "$r2" = 8 ] && grep -q 'RUNNING on this host' "$img.same" && { [ "$r3" = 0 ] || [ "$r3" = 1 ]; } && [ "$(took "$img.fix")" = 1 ] &&
      [ "$ip3" = 0 ] && [ "$alive" = 1 ] && [ "$rn" = 0 ]; } ||
        { fails=$((fails + 1)); echo "  FAIL pidreuse $lbs: control: $(tail -2 "$img.ctl" | tr '\n' ' ' | cut -c1-160) | fix: $(tail -2 "$img.fix" | tr '\n' ' ' | cut -c1-200)"; }
    drop "$l"; rm -f "$img"

    # ---- OWNMARK (control, then fix): chk -a refused by its second look AFTER its mark landed, on a device with no
    # COMPARE AND WRITE to take the mark back with: the mark that stays is this run's own.  The second look is made to
    # refuse by changing one heartbeat record while the run is held between its mark and that look (marked) -- what a
    # node claiming a slot does.  (On a SCSI LUN the restore is a COMPARE AND WRITE a mounting node's reservation can
    # refuse; that needs a rig: tests/chk_boot_race_lap.sh.)
    for arm in ctl fix; do
        img=$W/ownmark_${arm}_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "OWNMARK $arm $lbs setup failed"; fails=$((fails + 1)); continue; }
        read -r off db ac <<<"$(geom "$l")"
        spoil "$l" "$off" "$lbs"
        l2=$(newloop "$lbs" "$img")
        ex=1; [ "$arm" = ctl ] && ex=0
        ( st env CHK_MXFS_OWN_MARK_EXIT=$ex MXFS_OFF_TEST_HOLD=marked:6 "$CHK" -a "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
        t=0; while [ "$t" -lt 100 ] && ! grep -q 'TEST HOLD at marked for' "$img.a" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
        hbflip "$l2"
        wait
        ra=$(sed -n 's/^RC=//p' "$img.a")
        s1=$(sbf "$l2" "$off")
        hbflip "$l2"
        st "$CHK" -y -r "$l" > "$img.yr" 2>&1; ryr=$?
        ip2=$(inprogress "$l" "$off" "$lbs")
        st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
        echo "OWNMARK $arm $lbs chk_a_rc=$ra look_refused=$(grep -c 'heartbeat table changed' "$img.a") mark_stays=$(grep -c 'the mark stays' "$img.a") says_another_holds=$(grep -c 'nothing repaired here' "$img.a") says_own_mark=$(grep -c "this run's OWN mark" "$img.a") names_y_r=$(grep -c 'run chk_mxfs -y -r on this host' "$img.a") sb_after=[$s1] y_r_rc=$ryr inprogress_end=$ip2 chk_n_after=$rn"
        if [ "$arm" = ctl ]; then
            # exposed: exit 0 blaming another writer, with this run's own mark on the volume
            { [ "$ra" = 0 ] && grep -q 'nothing repaired here' "$img.a" && [ "${s1%% *}" = "ip=1" ]; } ||
                { fails=$((fails + 1)); echo "  FAIL ownmark control $lbs (not exposed): $(tail -3 "$img.a" | tr '\n' ' ' | cut -c1-300)"; }
        else
            { [ "$ra" = 4 ] && grep -q "this run's OWN mark" "$img.a" && grep -q 'run chk_mxfs -y -r on this host' "$img.a" && ! grep -q 'nothing repaired here' "$img.a" &&
              [ "${s1%% *}" = "ip=1" ]; } ||
                { fails=$((fails + 1)); echo "  FAIL ownmark fix $lbs: $(tail -3 "$img.a" | tr '\n' ' ' | cut -c1-300)"; }
        fi
        # the way back, in both arms: the stranded mark is this host's own stopped run's
        { { [ "$ryr" = 0 ] || [ "$ryr" = 1 ]; } && [ "$ip2" = 0 ] && [ "$rn" = 0 ]; } ||
            { fails=$((fails + 1)); echo "  FAIL ownmark $arm $lbs (chk -y -r did not finish it): $(tail -2 "$img.yr" | tr '\n' ' ' | cut -c1-240)"; }
        drop "$l" "$l2"; rm -f "$img"
    done

    # ---- RSZDOWN (control, then fix): resize_mxfs -r -D <this host> against a resize that is RUNNING on this host.
    # Run A grows the volume on the first loop and is held after its mark and second look (scanned: nothing edited
    # yet); the takeover comes through a second loop over the same image (another device node of the volume: A holds
    # the first O_EXCL).  Without -D it refuses in both arms (the owner's pid answers).  With -D naming this host the
    # control (MXFS_OFF_DOWN_THIS_BOOT=0: the hostname match alone, as before) takes the live run's mark over and
    # resizes under it; the fix refuses, writes nothing, and A finishes its own run.  sb_at_hold / after_D are the
    # primary superblock sector off the platter (sbf) before and after the -D run.
    for arm in ctl fix; do
        t0=$SECONDS
        img=$W/rszdown_${arm}_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "RSZDOWN $arm $lbs setup failed"; fails=$((fails + 1)); continue; }
        read -r off db ac <<<"$(geom "$l")"
        grow "$img" "$l"
        l2=$(newloop "$lbs" "$img")
        ( st env RESIZE_MXFS_TEST_HOLD=scanned:10 "$RESIZE" -v "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
        t=0; while [ "$t" -lt 100 ] && ! grep -q 'TEST HOLD at scanned for' "$img.a" 2>/dev/null; do sleep 0.2; t=$((t + 1)); done
        held=$(grep -c 'TEST HOLD at scanned for' "$img.a")
        s0=$(sbf "$l2" "$off")
        st "$RESIZE" -r -v "$l2" > "$img.nod" 2>&1; rnod=$?
        dn=1; [ "$arm" = ctl ] && dn=0
        st env MXFS_OFF_DOWN_THIS_BOOT=$dn "$RESIZE" -r -D "$(hostname)" -v "$l2" > "$img.b" 2>&1; rb=$?
        s1=$(sbf "$l2" "$off")
        over=$(grep -c 'TEST HOLD at scanned over' "$img.a")    # A still held when the -D run returned: 0
        wait
        ra=$(sed -n 's/^RC=//p' "$img.a")
        read -r _ db2 ac2 <<<"$(geom "$l2")"
        st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
        apid=${s0#*pid=}; apid=${apid%% *}
        # taken: the sector after the -D run is no longer run A's mark
        taken=1; case "$s1" in "ip="[1-9]*" pid=$apid "*) taken=0 ;; esac
        echo "RSZDOWN $arm $lbs a_held=$held a_still_held_after_D=$((1 - over)) no_D_rc=$rnod no_D_says_running=$(grep -c 'still running on this host' "$img.nod") D_rc=$rb D_taken_over=$(grep -c 'is taken over on -D' "$img.b") D_says_running_host=$(grep -c 'cannot state a running host down' "$img.b") sb_at_hold=[$s0] after_D=[$s1] mark_taken=$taken a_rc=$ra dblocks=$db->$db2 chk_n_after=$rn wall=$((SECONDS - t0))s"
        if [ "$arm" = ctl ]; then
            # exposed: -D naming this host took the mark of a run alive on this host, and the taker resized under it
            { [ "$held" = 1 ] && [ "$over" = 0 ] && [ "$apid" != 0 ] && [ "$rnod" = 1 ] && grep -q 'still running on this host' "$img.nod" &&
              [ "$rb" = 0 ] && grep -q 'is taken over on -D' "$img.b" && [ "$taken" = 1 ]; } ||
                { fails=$((fails + 1)); echo "  FAIL rszdown control $lbs (not exposed): b: $(grep -m2 -E 'refused|taken over' "$img.b" | tr '\n' ' ' | cut -c1-300) a: $(tail -2 "$img.a" | tr '\n' ' ' | cut -c1-200)"; }
        else
            { [ "$held" = 1 ] && [ "$over" = 0 ] && [ "$apid" != 0 ] && [ "$rnod" = 1 ] && grep -q 'still running on this host' "$img.nod" &&
              [ "$rb" = 1 ] && grep -q 'cannot state a running host down' "$img.b" && ! grep -q 'is taken over on -D' "$img.b" &&
              [ "$s1" = "$s0" ] && [ "$taken" = 0 ] && [ "$ra" = 0 ] && [ "$db2" -gt "$db" ] && [ "$rn" = 0 ]; } ||
                { fails=$((fails + 1)); echo "  FAIL rszdown fix $lbs: b: $(grep -m2 -E 'refused|taken over' "$img.b" | tr '\n' ' ' | cut -c1-300) a: $(tail -2 "$img.a" | tr '\n' ' ' | cut -c1-200) n: $(tail -2 "$img.n" | tr '\n' ' ' | cut -c1-160)"; }
        fi
        drop "$l" "$l2"; rm -f "$img"
    done

    # ---- ENVCRC: the first write is early (the envelope's CRC, repaired before the superblock is checked), so the
    # superblock check meets this run's own mark: it must not count it, and the run ends rc 1, the mark clear
    img=$W/envcrc_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "ENVCRC $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    st "$CHK" -y "$l" > /dev/null 2>&1     # the fresh format's lazy counter, first
    # the stored CRC itself broken (struct mxfs_ondisk_super's crc, byte 12): every field is then what the regions
    # prove and the CRC is what is wrong, which chk_mxfs recomputes.  A reserved byte (byte 4000, as this case broke
    # before) is a field nothing proves, which the envelope proof rightly refuses to bless (rc 4, nothing written)
    st python3 -c 'import os,sys; fd=os.open(sys.argv[1],os.O_RDWR); b=bytearray(os.pread(fd,1,12)); b[0]^=0x5a; os.pwrite(fd,bytes(b),12); os.fsync(fd)' "$l"
    st "$CHK" -y "$l" > "$img.chk" 2>&1; rc=$?
    ip=$(inprogress "$l" "$off" "$lbs")
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    echo "ENVCRC $lbs chk_rc=$rc own_mark_noted=$(grep -c "this run's own claim" "$img.chk") inprogress_errors=$(grep -c 'sb_inprogress=' "$img.chk") inprogress_after=$ip chk_n_after=$rn"
    { [ "$rc" = 1 ] && grep -q "this run's own claim" "$img.chk" && ! grep -q 'sb_inprogress=' "$img.chk" && [ "$ip" = 0 ] && [ "$rn" = 0 ]; } || { fails=$((fails + 1)); echo "  FAIL envcrc $lbs: $(grep -m3 -E 'ERROR|sb_inprogress|refused' "$img.chk" | tr '\n' ' ' | cut -c1-300)"; }
    drop "$l"; rm -f "$img"

    # ---- BOOT2: chk -a on both loops at once, the defect OUTSIDE the superblock (AG 1's AGF with its CRC broken):
    # the repair does not rewrite the superblock, so only the run generation a release moves on (MXOFFGEN) tells a
    # later claim's COMPARE AND WRITE that a run happened.  Loops have no COMPARE AND WRITE: the grade here is the
    # outcome (the AGF repaired, the mark clear, chk -n clean, no run exiting with an error); exactly one repairer is
    # graded on SCSI by tests/chk_boot_race_lap.sh
    img=$W/boot2_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "BOOT2 $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    st "$CHK" -y "$l" > /dev/null 2>&1
    ag=$(st "$RESIZE" -n -v "$l" 2>&1 | sed -n 's/.*agblocks=\([0-9]*\).*/\1/p' | head -1)
    st python3 -c 'import os,sys; fd=os.open(sys.argv[1],os.O_RDWR); o=int(sys.argv[2]); b=bytearray(os.pread(fd,1,o)); b[0]^=0x5a; os.pwrite(fd,bytes(b),o); os.fsync(fd)' "$l" $(( off + ag * 4096 + lbs + 100 ))
    l2=$(newloop "$lbs" "$img")
    ( st env CHK_MXFS_TEST_HOLD=prewrite:3 "$CHK" -a "$l" > "$img.a" 2>&1; echo "RC=$?" >> "$img.a" ) &
    ( st env CHK_MXFS_TEST_HOLD=prewrite:3 "$CHK" -a "$l2" > "$img.b" 2>&1; echo "RC=$?" >> "$img.b" ) &
    wait
    ra=$(sed -n 's/^RC=//p' "$img.a"); rb=$(sed -n 's/^RC=//p' "$img.b")
    ip=$(inprogress "$l" "$off" "$lbs")
    gen=$(st python3 -c 'import os,sys,struct; fd=os.open(sys.argv[1],os.O_RDONLY); s=os.pread(fd,512,int(sys.argv[2])); print(struct.unpack_from("<Q",s,504)[0] if s[496:504]==b"MXOFFGEN" else 0)' "$l" "$off")
    st "$CHK" -n "$l" > "$img.n" 2>&1; rn=$?
    echo "BOOT2 $lbs rc=$ra/$rb inprogress_after=$ip run_generation=$gen chk_n_after=$rn"
    { [ "$ip" = 0 ] && [ "$rn" = 0 ] && [ "$gen" -ge 1 ] && { [ "$ra" = 0 ] || [ "$ra" = 1 ]; } && { [ "$rb" = 0 ] || [ "$rb" = 1 ]; }; } || { fails=$((fails + 1)); echo "  FAIL boot2 $lbs: a: $(tail -2 "$img.a" | tr '\n' ' ' | cut -c1-160) b: $(tail -2 "$img.b" | tr '\n' ' ' | cut -c1-160)"; }
    drop "$l" "$l2"; rm -f "$img"
    drop "$l"; rm -f "$img"

    # ---- FOREIGN: a resize stopped at its mark
    img=$W/foreign_$lbs.img; l=$(mkvol "$lbs" "$img") || { echo "FOREIGN $lbs setup failed"; fails=$((fails + 1)); continue; }
    read -r off db ac <<<"$(geom "$l")"
    spoil "$l" "$off" "$lbs"
    grow "$img" "$l"
    st env RESIZE_MXFS_TEST_STOP=mark "$RESIZE" -v "$l" > "$img.r" 2>&1
    st "$CHK" -y "$l" > "$img.y" 2>&1; ry=$?
    echo "FOREIGN $lbs chk_y_rc=$ry names_resize_r=$(grep -c 'resize_mxfs -r' "$img.y") claimed=$(grep -c 'claimed .* for the repair' "$img.y")"
    { [ "$ry" = 8 ] && grep -q 'resize_mxfs -r' "$img.y" && ! grep -q 'claimed .* for the repair' "$img.y"; } || { fails=$((fails + 1)); echo "  FAIL foreign $lbs: $(tail -3 "$img.y" | tr '\n' ' ' | cut -c1-200)"; }
    drop "$l"; rm -f "$img"
done
if [ "$fails" = 0 ]; then echo "RESULT: PASS offline_writers_check"; exit 0; fi
echo "RESULT: FAIL offline_writers_check: $fails case(s) failed"
exit 1
