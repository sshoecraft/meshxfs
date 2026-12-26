#!/bin/bash
# tests/shared_quorum_refusal_lap.sh <configuration> <group>
#
# For D-QUORUM-FROZEN-HOST-LATE-WRITES-AFTER-TAKEOVER: fence=quorum is refused on the shared
# attachment (dlm/v5_mount.c v5_shared_arm, 'P-SHARED-ARM-REFUSED fence=quorum peer='), before
# anything is armed or attached, and fence=manual on the same attachment still mounts.  The shared
# attachment is not a property of vSphere: it is any device that is not DRBD mounted with a fence
# method other than scsipr (v5_shared_attach, dlm/v5_mount.c), so the rig's own LUN reaches the same
# code with the same options the vSphere harness passes (tests/vsphere_shared_fence.sh mount_node:
# -o fence=<method>,peers=<node 1 addr>/<node 2 addr>).
#
# A fresh prep of <group> (formats the LUN and mounts it with the rig's default fencing), both
# nodes unmounted, the LUN's persistent reservations cleared (the shared attachment issues none, and
# a reservation left by the default mount would refuse its writes), the LUN formatted again from
# the first node (a volume no scsipr mount has used, as on the attachment's own platforms), then:
#   QUORUM  each node mounts -o fence=quorum,peers=A/B; both must fail, each logging the
#           fence=quorum refusal, and neither may be mounted after it
#   MANUAL  each node mounts -o fence=manual,peers=A/B; both must mount, each logging
#           P-SHARED-ARM-MANUAL; a file written and fsynced on each must read back with the same
#           md5 on the other; both unmount
# Prints SQR lines per step and
#   SQR_LAP config= group= prep_rc= keys_after_clear= quorum=<REFUSED|NOT-REFUSED>
#           manual=<OK|FAIL> verdict=<VERIFIED|FAILED|INVALID> evidence= <utc>
# VERIFIED: quorum REFUSED on both with the line, nothing mounted after it, and manual OK.
# INVALID: the setup did not take (prep, unmount, the reservation clear, a refusal for another
# reason such as a missing bootstrap region); it says which.
# Evidence: /mxfs/evidence/shared_quorum_refusal/<stamp>_<config>_<group>/.
# Exit: 0 VERIFIED; 1 FAILED; 3 prep failed; 4 INVALID; 2 usage.
#
# Bound for a lap queue line (derived): prep 300 s (run.sh prep_cluster's budget) + two unmounts
# in parallel 60 s + the reservation clear and key read 30 s + the second format 180 s (prep_fs.sh:
# the heartbeat-writer check 3 s, mkfs 9-13 s, chk_mxfs; its bound here is a hang) + two refused
# mounts 2 x 60 s (a refusal is immediate; a mount takes ~5 s,
# D-MOUNT-HAS-A-FIXED-FIVE-SECOND-FLOOR-ON-ANY-LUN, so 60 s is a hang) + two manual mounts 2 x 60 s
# + the cross reads 30 s + two unmounts 60 s + log pulls 30 s = 930 s.
set -u
CONFIG=${1:-}
GROUP=${2:-}
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "SQR_FAIL usage: $0 <configuration> <group>"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
nodes=$(tools/mxfs_lab.sh group "$GROUP") || { echo "SQR_FAIL group $GROUP has no nodes"; exit 2; }
set -- $nodes
[ $# = 2 ] || { echo "SQR_FAIL group $GROUP has $# nodes; the shared attachment is a two-node cluster"; exit 2; }
A=$1; B=$2
AIP=$(tools/mxfs_lab.sh addr "$A"); BIP=$(tools/mxfs_lab.sh addr "$B")
MNT=${MXFS_MNT:-/mnt/shared}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/shared_quorum_refusal/${stamp}_${CONFIG//\//-}_${GROUP}"
mkdir -p "$EV" || { echo "SQR_FAIL cannot make $EV"; exit 2; }
MARK="SQR-MARK-$stamp"
OPTS_Q="fence=quorum,peers=$AIP/$BIP"
OPTS_M="fence=manual,peers=$AIP/$BIP"
on() { timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
say() { echo "[$(date -u +%T)] $*" | tee -a "$EV/summary.txt"; }
lap() { say "SQR_LAP config=$CONFIG group=$GROUP prep_rc=${prep_rc:--} keys_after_clear=${keys:--} quorum=${qv:--} manual=${mv:--} verdict=$1 ${2:-} evidence=$EV $(date -u +%FT%TZ)"; }
say "SQR_LAP_START config=$CONFIG group=$GROUP A=$A($AIP) B=$B($BIP) evidence=$EV"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
[ "$prep_rc" = 0 ] || { lap PREP-FAILED; exit 3; }

declare -A DEV
for n in "$A" "$B"; do
    a=$(tools/mxfs_lab.sh addr "$n")
    DEV[$n]=$(on 15 "$a" "findmnt -n -o SOURCE $MNT" | tail -1)
    on 10 "$a" "echo '$MARK' > /dev/kmsg" > /dev/null
    say "DEV $n ${DEV[$n]:--} srcversion=$(on 10 "$a" "cat /sys/module/mxfs/srcversion" | tail -1)"
done
case "${DEV[$A]}${DEV[$B]}" in */dev/*/dev/*) ;; *) lap INVALID "why=no-live-mount-after-prep"; exit 4 ;; esac

# both unmounted at once, then the LUN's reservations cleared from A and the keys read back
for n in "$A" "$B"; do
    ( on 60 "$(tools/mxfs_lab.sh addr "$n")" "timeout 55 umount $MNT; echo umount_rc=\$?" > "$EV/umount0_$n.out" ) &
done
wait
for n in "$A" "$B"; do say "UMOUNT0 $n $(tr '\n' ' ' < "$EV/umount0_$n.out")"; grep -q '^umount_rc=0$' "$EV/umount0_$n.out" || { lap INVALID "why=unmount-before-the-test"; exit 4; }; done
r=$(on 30 "$AIP" "sg_persist --out --register-ignore --param-sark=0x5eed ${DEV[$A]} >/dev/null 2>&1; echo reg_rc=\$?; sg_persist --out --clear --param-rk=0x5eed ${DEV[$A]} >/dev/null 2>&1; echo clear_rc=\$?; sg_persist --in --read-keys ${DEV[$A]} 2>&1 | tail -3")
echo "$r" > "$EV/pr_clear.txt"
say "PRCLEAR $(echo "$r" | tr '\n' ' ')"
if echo "$r" | grep -q -i 'no registered reservation keys'; then keys=0; else keys=unknown; fi
[ "$keys" = 0 ] || { lap INVALID "why=reservation-keys-left"; exit 4; }

# A fresh format from A before the shared mounts.  The prep's mounts ran under the rig's default
# fencing (scsipr), and each clean release leaves its slot awaiting proof that its PR key is
# retired.  The shared attachment holds no PR context, so it can never classify those keys: its
# admission barrier waits out its 30 s bound and the mount fails EBUSY (lapq_sqr1, all three laps:
# P304-RETIRE-UNKNOWN-STALLED on both slots, P-BARRIER-CLOCK result=bound;
# D-SHARED-ATTACHMENT-MOUNT-FAILS-ON-A-VOLUME-LAST-MOUNTED-UNDER-SCSIPR-FENCING).  The platforms
# the attachment serves never ran scsipr on the volume, so the shared mounts here start on a volume
# no scsipr mount has used: the prep's own tool, slice count (run.sh's pool line) and options.
slices=$(sed -n 's/.*, \([0-9][0-9]*\) log slices) for .*/\1/p' "$EV/prep.log" | head -1)
[ -n "$slices" ] || { lap INVALID "why=no-slice-count-in-the-prep-log"; exit 4; }
r=$(on 180 "$AIP" "MXFS_DEV='${DEV[$A]}' MXFS_LOG_SLICES=$slices MXFS_MKFS_OPTS='${MXFS_MKFS_OPTS:-}' bash /src/mxfs/tests/setup/prep_fs.sh 2>&1 | tail -4")
echo "$r" > "$EV/reformat.txt"
say "REFORMAT slices=$slices $(echo "$r" | tr '\n' ' ' | cut -c1-300)"
grep -q 'FS_PREP_OK' <<<"$r" || { lap INVALID "why=reformat-failed"; exit 4; }

# mount <node> <opts> <tag>: one bounded attempt; prints rc, whether it is mounted after, and
# the node's P-SHARED-ARM lines since the mark
try_mount() {
    local n=$1 o=$2 tag=$3 a
    a=$(tools/mxfs_lab.sh addr "$n")
    on 70 "$a" "timeout 60 mount -t mxfs -o $o ${DEV[$n]} $MNT; echo mount_rc=\$?; findmnt -n $MNT > /dev/null && echo mounted=1 || echo mounted=0; dmesg | sed -n '/$MARK/,\$p' | grep -a -E 'P-SHARED-ARM' | tail -4" > "$EV/${tag}_$n.out"
    say "MOUNT $tag $n $(tr '\n' ' ' < "$EV/${tag}_$n.out" | cut -c1-600)"
}

# QUORUM: refused on both, for the vote's own reason, and nothing left mounted
qv=REFUSED
for n in "$A" "$B"; do
    try_mount "$n" "$OPTS_Q" quorum
    f="$EV/quorum_$n.out"
    grep -q '^mount_rc=0$' "$f" && qv=NOT-REFUSED
    grep -q '^mounted=0$' "$f" || qv=NOT-REFUSED
    if ! grep -q 'P-SHARED-ARM-REFUSED fence=quorum peer=' "$f"; then
        if grep -q 'P-SHARED-ARM-REFUSED' "$f"; then
            lap INVALID "why=refused-for-another-reason-on-$n"; exit 4
        fi
        qv=NOT-REFUSED
    fi
done
say "SQR quorum=$qv"
if [ "$qv" != REFUSED ]; then
    for n in "$A" "$B"; do on 60 "$(tools/mxfs_lab.sh addr "$n")" "timeout 55 umount $MNT" > /dev/null; done
fi

# MANUAL: both mount on the same attachment, each reads the other's fsynced file, both unmount
mv=OK
for n in "$A" "$B"; do
    try_mount "$n" "$OPTS_M" manual
    f="$EV/manual_$n.out"
    grep -q '^mount_rc=0$' "$f" && grep -q '^mounted=1$' "$f" && grep -q 'P-SHARED-ARM-MANUAL' "$f" || mv=FAIL
done
if [ "$mv" = OK ]; then
    for n in "$A" "$B"; do
        on 30 "$(tools/mxfs_lab.sh addr "$n")" "head -c 1048576 /dev/urandom > $MNT/sqr_$n.dat && sync -f $MNT/sqr_$n.dat && md5sum $MNT/sqr_$n.dat" > "$EV/write_$n.out"
    done
    for pair in "$A:$B" "$B:$A"; do
        w=${pair%%:*}; rdr=${pair#*:}
        m1=$(awk '{print $1}' "$EV/write_$w.out" | grep -E '^[0-9a-f]{32}$' | head -1)
        m2=$(on 30 "$(tools/mxfs_lab.sh addr "$rdr")" "md5sum $MNT/sqr_$w.dat" | awk '{print $1}' | grep -E '^[0-9a-f]{32}$' | head -1)
        say "CROSSREAD written_on=$w read_on=$rdr md5_w=${m1:--} md5_r=${m2:--}"
        [ -n "$m1" ] && [ "$m1" = "$m2" ] || mv=FAIL
    done
fi
for n in "$A" "$B"; do
    ( on 60 "$(tools/mxfs_lab.sh addr "$n")" "rm -f $MNT/sqr_$n.dat; timeout 55 umount $MNT; echo umount_rc=\$?" > "$EV/umount1_$n.out" ) &
done
wait
for n in "$A" "$B"; do
    say "UMOUNT1 $n $(tr '\n' ' ' < "$EV/umount1_$n.out")"
    [ "$mv" = OK ] && { grep -q '^umount_rc=0$' "$EV/umount1_$n.out" || mv=FAIL; }
done
for n in "$A" "$B"; do
    on 20 "$(tools/mxfs_lab.sh addr "$n")" "dmesg | sed -n '/$MARK/,\$p'" > "$EV/kmsg_$n.txt"
done
say "SQR manual=$mv"
if [ "$qv" = REFUSED ] && [ "$mv" = OK ]; then lap VERIFIED; exit 0; fi
lap FAILED
exit 1
