#!/bin/bash
# tests/envelope_torn_mix_node.sh -- the node side of tests/envelope_torn_mix_lap.sh (run there over ssh; TEST ONLY,
# on a lab LUN nobody keeps).  D-ENVELOPE-4K-WRITE-CAN-TEAR-ON-POWER-LOSS-AT-512-BYTE-LUNS.
#
# THE QUESTION.  Every envelope writer rewrites the 4096-byte envelope super in place with one write; a target that
# promises atomicity per 512-byte sector only may persist any subset of its eight sectors across a power loss.  A guest
# power cut does not tear a write on this rig (the target completes or drops the whole command), so the torn images are
# built here directly: for each writer its envelope before (PRE) and after (POST) is read from the platter, and every
# prefix mix (sectors 0..k-1 POST, the rest PRE, k = 0..8; k = 0 is PRE itself and k = 8 is POST itself) and every
# suffix mix (the last k sectors POST, k = 1..7) is written onto the LUN with dd, on the volume state the writer left,
# and then read back and judged by: the CRC, chk_mxfs -n, mxfs_admin -i, resize_mxfs -n, and a mount (+ unmount).
#
# WRITERS, in order, each on the state the one before left:
#   resize   resize_mxfs grows the volume (the device -- a dm map the lap grew -- is larger than the envelope says),
#            stopped by RESIZE_MXFS_TEST_STOP=envelope just after its step-11 envelope write: the state a power cut
#            during that write leaves, its in-progress mark still on the primary superblock.  After the mixes PRE is
#            put back (the cut before the write) and resize_mxfs -r finishes the run: RESUME line.
#   admin_c  mxfs_admin -c $NAME (the cluster name; a mount must then pass -o cluster=$NAME, given iff the mix's
#            envelope carries the name flag).
#   admin_O  mxfs_admin -O dirshard (its XFS superblocks first, the envelope flag last).
#   upgrade  chk_mxfs -U from an envelope tests/envelope_edit.py set-gen stamped one generation back.
#   repair   chk_mxfs -a over an envelope whose stored CRC tests/envelope_edit.py bad-crc broke (CRC field only).
# After each writer's mixes POST is put back (resize: the RESUME), so the next writer starts from a finished run.
#
# OUTPUT (the lap grades it; every line one record):
#   WRITER w=<w> rc=<rc> wall=<s> | <the tool's last line>
#   ENVDIFF w=<w> bytes=<lo-hi,...> sectors=<s,...> nbytes=<n>
#   MIX w=<w> kind=prefix|suffix k=<k> mask=0x.. class=PRE|POST|OTHER crc_ok= chk_rc= admin_rc= resizen_rc= mount_rc=
#       umount_rc= refused=<first P-... refusal token or none> wall=<s>
#   RESUME rc=<rc> class=PRE|POST|OTHER chk_rc= mount_rc= umount_rc=
#   NODE_DONE fails_to_run=<n>      (an instrument step that could not run: dd, a dump, the mix file)
# Usage: DEV=... T=<tools dir> REPO=<tree> NAME=<cluster name> bash tests/envelope_torn_mix_node.sh
set -u
DEV=${DEV:?DEV}
T=${T:?tools dir}
REPO=${REPO:?tree}
NAME=${NAME:-tornlap}
MNT=${MNT:-/mnt/shared}
ED="python3 $REPO/tests/envelope_edit.py"
W=$(mktemp -d /tmp/envtorn.XXXXXX)
broken=0
now() { date +%s; }
sha_of() { $ED info "$1" | sed -n 's/.* sha=\([0-9a-f]*\).*/\1/p'; }
dump() { $ED dump "$DEV" "$1" > /dev/null || { echo "INSTRUMENT dump of $DEV into $1 failed"; broken=$((broken+1)); }; }
put() {   # put <image file>: one 4096-byte direct write at offset 0, flushed
    dd if="$1" of="$DEV" bs=4096 count=1 oflag=direct conv=notrunc,fsync status=none ||
        { echo "INSTRUMENT dd of $1 onto $DEV failed"; broken=$((broken+1)); }
}
# refusal <kmsg mark>: the first refusal the kernel logged after the mark, as one token (none when it logged none):
# the P-... tag with its reason, the C7 generation gate, the offline-run mark, or the cluster-name check
refusal() {
    dmesg | sed -n "/$1/,\$p" | grep -aE 'refus|C7 gate|Offline file system operation in progress|has no cluster name|cluster name|belongs to cluster' |
        head -1 | sed -E 's/.*(P-ENVELOPE-REFUSED reason=[a-z-]+).*/\1/; t
                          s/.*belongs to cluster.*/CLUSTER-NAME-REQUIRED/; t
                          s/.*has no cluster name.*/CLUSTER-NAME-ABSENT/; t
                          s/.*(P-MOUNT-OFFLINE-TOOL-MARK).*/\1/; t
                          s/.*C7 gate: filesystem cluster_proto_gen=([0-9]+).*/C7-GATE-gen\1/; t
                          s/.*Offline file system operation in progress.*/OFFLINE-RUN-IN-PROGRESS/; t
                          s/.*(P-[A-Z0-9-]+).*/\1/' | cut -c1-60 | tr ' ' '_'
}
# judge <w> <kind> <k> <mask>: one mix, written, read back and judged
judge() {
    local w=$1 kind=$2 k=$3 mask=$4 t0 inf crc cls sha flags name opts mrc urc ref chk adm rsz mk
    t0=$(now)
    $ED mix "$W/$w.pre" "$W/$w.post" "$mask" "$W/mix.bin" > /dev/null ||
        { echo "INSTRUMENT mix $w $mask failed"; broken=$((broken+1)); return; }
    put "$W/mix.bin"
    dump "$W/back.bin"
    inf=$($ED info "$W/back.bin")
    crc=$(sed -n 's/.*crc_ok=\([01]\).*/\1/p' <<<"$inf")
    sha=$(sed -n 's/.* sha=\([0-9a-f]*\).*/\1/p' <<<"$inf")
    flags=$(sed -n 's/.* flags=\(0x[0-9a-f]*\).*/\1/p' <<<"$inf")
    name=$(sed -n 's/.* name=\([^ ]*\).*/\1/p' <<<"$inf")
    if [ "$sha" = "$(sha_of "$W/$w.pre")" ]; then cls=PRE
    elif [ "$sha" = "$(sha_of "$W/$w.post")" ]; then cls=POST
    else cls=OTHER; fi
    timeout 120 "$T/chk_mxfs" -n "$DEV" > "$W/chk.txt" 2>&1; chk=$?
    timeout 30 "$T/mxfs_admin" -i "$DEV" > "$W/adm.txt" 2>&1; adm=$?
    timeout 30 "$T/resize_mxfs" -n "$DEV" > "$W/rsz.txt" 2>&1; rsz=$?
    opts=""
    if [ $(( flags & 0x80 )) != 0 ] && [ "$name" != - ]; then opts="-o cluster=$name"; fi
    mk="ENVTORN-$w-$kind-$k-$$-$RANDOM"
    echo "$mk" > /dev/kmsg
    timeout 120 mount -t mxfs $opts "$DEV" "$MNT" > "$W/mount.txt" 2>&1; mrc=$?
    urc=-
    if [ "$mrc" = 0 ]; then timeout 90 umount "$MNT"; urc=$?; fi
    # a refusal is read only for a mount that was refused (an admitted mount logs lines that say 'refuse' about
    # other things, e.g. P-WPS-REFUSE, which are not its verdict)
    ref=none; [ "$mrc" = 0 ] || ref=$(refusal "$mk")
    echo "MIX w=$w kind=$kind k=$k mask=$mask class=$cls crc_ok=$crc chk_rc=$chk admin_rc=$adm resizen_rc=$rsz mount_rc=$mrc umount_rc=$urc refused=${ref:-none} wall=$(( $(now) - t0 )) | chk: $(tail -1 "$W/chk.txt" | cut -c1-100) | mount: $(tail -1 "$W/mount.txt" | cut -c1-100)"
}
mixes() {   # mixes <w>: the references and every prefix and suffix mix
    local w=$1 k
    $ED diff "$W/$w.pre" "$W/$w.post" | sed "s/^ENVDIFF /ENVDIFF w=$w /"
    $ED subsets "$W/$w.pre" "$W/$w.post" | sed "s/^ENVSUBSETS /ENVSUBSETS w=$w /"
    for k in 0 1 2 3 4 5 6 7 8; do judge "$w" prefix "$k" $(( (1 << k) - 1 )); done
    for k in 1 2 3 4 5 6 7; do judge "$w" suffix "$k" $(( 255 ^ ((1 << (8 - k)) - 1) )); done
}
writer() {  # writer <w> <command...>: PRE, the writer, POST
    local w=$1 t0 rc; shift
    dump "$W/$w.pre"
    t0=$(now)
    "$@" > "$W/$w.out" 2>&1; rc=$?
    echo "WRITER w=$w rc=$rc wall=$(( $(now) - t0 )) | $(grep -av '^$' "$W/$w.out" | tail -1 | cut -c1-160)"
    dump "$W/$w.post"
}

echo "NODE_START dev=$DEV tools=$T name=$NAME $(date -u +%FT%TZ)"
[ -x "$T/chk_mxfs" ] && [ -x "$T/mxfs_admin" ] && [ -x "$T/resize_mxfs" ] ||
    { echo "INSTRUMENT the tools are not at $T"; echo "NODE_DONE fails_to_run=1"; exit 2; }

# resize: stopped just after its envelope write
writer resize env RESIZE_MXFS_TEST_STOP=envelope timeout 120 "$T/resize_mxfs" "$DEV"
mixes resize
put "$W/resize.pre"
t0=$(now)
timeout 120 "$T/resize_mxfs" -r "$DEV" > "$W/resume.txt" 2>&1; rrc=$?
dump "$W/after.bin"
sha=$(sha_of "$W/after.bin")
if [ "$sha" = "$(sha_of "$W/resize.pre")" ]; then cls=PRE; elif [ "$sha" = "$(sha_of "$W/resize.post")" ]; then cls=POST; else cls=OTHER; fi
timeout 120 "$T/chk_mxfs" -n "$DEV" > "$W/chk.txt" 2>&1; crc_chk=$?
timeout 120 mount -t mxfs "$DEV" "$MNT" > "$W/mount.txt" 2>&1; mrc=$?
urc=-; [ "$mrc" = 0 ] && { timeout 90 umount "$MNT"; urc=$?; }
echo "RESUME rc=$rrc class=$cls chk_rc=$crc_chk mount_rc=$mrc umount_rc=$urc wall=$(( $(now) - t0 )) | $(grep -av '^$' "$W/resume.txt" | tail -1 | cut -c1-160)"

writer admin_c timeout 60 "$T/mxfs_admin" -c "$NAME" "$DEV"
mixes admin_c
put "$W/admin_c.post"

writer admin_O timeout 60 "$T/mxfs_admin" -O dirshard "$DEV"
mixes admin_O
put "$W/admin_O.post"

$ED set-gen "$DEV" $(( $($ED show "$DEV" | sed -n 's/.*proto_gen=\([0-9]*\).*/\1/p') - 1 )) | cut -c1-200
writer upgrade timeout 120 "$T/chk_mxfs" -U "$DEV"
mixes upgrade
put "$W/upgrade.post"

$ED bad-crc "$DEV" | cut -c1-200
writer repair timeout 120 "$T/chk_mxfs" -a "$DEV"
mixes repair
put "$W/repair.post"

# control: a synthetic writer whose change spans sectors 0 and 2 (tests/envelope_edit.py poke-reserved).  Its mixes
# must show third images whose CRC fails -- the proof that this instrument sees a tear when there is one -- and one of
# them is then given to chk_mxfs -a, to show what the CRC repair does with a mixed envelope and what a mount does after.
writer control $ED poke-reserved "$DEV"
mixes control
$ED mix "$W/control.pre" "$W/control.post" 0x01 "$W/mix.bin" > /dev/null && put "$W/mix.bin"
dump "$W/torn.bin"
t_inf=$($ED info "$W/torn.bin")
timeout 120 "$T/chk_mxfs" -a "$DEV" > "$W/crep.txt" 2>&1; crrc=$?
dump "$W/torn_rep.bin"
r_inf=$($ED info "$W/torn_rep.bin")
mk="ENVTORN-control-repair-$$-$RANDOM"; echo "$mk" > /dev/kmsg
opts=""
r_flags=$(sed -n 's/.* flags=\(0x[0-9a-f]*\).*/\1/p' <<<"$r_inf"); r_name=$(sed -n 's/.* name=\([^ ]*\).*/\1/p' <<<"$r_inf")
if [ $(( r_flags & 0x80 )) != 0 ] && [ "$r_name" != - ]; then opts="-o cluster=$r_name"; fi
timeout 120 mount -t mxfs $opts "$DEV" "$MNT" > "$W/mount.txt" 2>&1; mrc=$?
urc=-; ref=none
if [ "$mrc" = 0 ]; then timeout 90 umount "$MNT"; urc=$?; else ref=$(refusal "$mk"); fi
echo "CONTROL_REPAIR torn=[$t_inf] chk_a_rc=$crrc repaired=[$r_inf] mount_rc=$mrc umount_rc=$urc refused=${ref:-none} | $(grep -av '^$' "$W/crep.txt" | grep -a 'MXFS super\|REPAIRED' | head -2 | tr '\n' ' ' | cut -c1-200)"
put "$W/control.pre"

timeout 120 "$T/chk_mxfs" -n "$DEV" > "$W/chk.txt" 2>&1
echo "FINAL chk_rc=$? | $(tail -1 "$W/chk.txt" | cut -c1-120)"
rm -rf "$W"
echo "NODE_DONE fails_to_run=$broken"
