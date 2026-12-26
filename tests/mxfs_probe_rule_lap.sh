#!/bin/bash
# One lap of the udev part of D-MKFS-FORCE-LEAVES-FOREIGN-SIGNATURES-BLKID-REPORTS-MXFS-AS-OCFS2:
# does udev name a MeshXFS volume by its own envelope when a leftover foreign signature makes
# blkid name it as something else?
#
# blkid has no MXFS prober, so udev's builtin blkid (60-persistent-storage.rules) reports the
# leftover: on the owner's QNAP LUN an OCFS2 superblock at 8 KiB, which 0.90.132's mkfs.mxfs -f
# did not clear. 0.90.132 shipped 60-mxfs-blkid.rules, which set ID_FS_TYPE=mxfs only when
# ID_FS_TYPE was empty and sorted before the builtin, so it never corrected it. The fix ships
# 61-mxfs-probe.rules: after the builtin, it imports mxfs_admin -e (the envelope's own
# ID_FS_*), drops the by-uuid and by-label links the leftover made, and adds the volume's.
#
# The volume: a 2048 MiB sparse image behind a loop device, formatted OCFS2 (mkfs.ocfs2; btrfs,
# whose superblock sits at 64 KiB inside the envelope too, when mkfs.ocfs2 is not installed),
# then by STALE_MKFS -f, a mkfs that keeps the leftover (0.90.132's). The lap requires blkid -p
# to report the leftover before it grades anything (the precondition: there is something for
# udev to get wrong).
#
# Arms, one rule file in /run/udev/rules.d each (volatile: a reboot clears it):
#   fix (default)          packaging/61-mxfs-probe.rules, with the tree's mxfs_admin at
#                          /usr/sbin/mxfs_admin, the path the rule runs
#   PROBE_RULE_CONTROL=1   0.90.132's 60-mxfs-blkid.rules (from its package)
# After 'udevadm control --reload', 'udevadm trigger --action=change' of the loop device and
# 'udevadm settle', the lap reads udev's properties and /dev/disk/by-uuid and by-label:
#   PASS     (fix) ID_FS_TYPE=mxfs, ID_FS_UUID is the envelope's (mxfs_admin -e), the volume's
#            by-uuid link names the loop device, and no link of the leftover's uuid or label does
#   EXPOSED  (control) ID_FS_TYPE is the leftover's type: the record's own failure
#   FAIL     anything else
# A node that has either rule installed under /etc or /lib is refused (that copy would win over
# the lap's /run one, and the lap would grade the node's install). The lap removes its rule and
# reloads, removes the mxfs_admin it installed, and detaches its loop device on every exit.
#
# Run it as root on the node, from a tree holding tests/, packaging/, tools/mxfs_admin and
# dist/0.90.132/mxfs_0.90.132_amd64.deb.
#
# Bounds, measured on test1 (Ubuntu 24.04, systemd-udev 255) 2026-11-03, each step printed
# with its wall: losetup 0.00-0.01 s, mkfs.ocfs2 0.23-0.26 s, the 0.90.132 format 0.09-0.12 s,
# trigger+settle 0.02-0.05 s, mxfs_admin -L 10.1 s (its fixed 10 s recheck). Each bound is
# about twice the slowest, rounded up to a whole second: 1 s for every step but the label's
# (21 s) and the package extraction (2 s); the whole lap took 11.0-11.1 s.
#
# Exit: 0 PASS (fix) / EXPOSED (control), 1 FAIL, 2 could not measure.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
[ "$(id -u)" = 0 ] || { echo "RESULT: ABORT run as root"; exit 2; }
RULE_NEW=$ROOT/packaging/61-mxfs-probe.rules
ADMIN_SRC=$ROOT/tools/mxfs_admin
DEB=$ROOT/dist/0.90.132/mxfs_0.90.132_amd64.deb
for f in "$RULE_NEW" "$ADMIN_SRC" "$DEB"; do
    [ -e "$f" ] || { echo "RESULT: ABORT missing $f"; exit 2; }
done
for d in /etc/udev/rules.d /lib/udev/rules.d /usr/lib/udev/rules.d; do
    for r in 61-mxfs-probe.rules 60-mxfs-blkid.rules; do
        [ -e "$d/$r" ] && { echo "RESULT: ABORT $d/$r is installed on this node; it would win over the lap's rule"; exit 2; }
    done
done
[ -e /run/udev/rules.d/61-mxfs-probe.rules ] || [ -e /run/udev/rules.d/60-mxfs-blkid.rules ] \
    && { echo "RESULT: ABORT a rule of an earlier lap is still in /run/udev/rules.d"; exit 2; }

D=$(mktemp -d /root/mxfs_probe_rule.XXXXXX) || exit 2
LOOP="" RUN_RULE="" ADMIN_PUT=0
cleanup() {
    [ -n "$RUN_RULE" ] && rm -f "$RUN_RULE" && timeout 1 udevadm control --reload
    if [ "$ADMIN_PUT" = 1 ]; then
        rm -f /usr/sbin/mxfs_admin
    fi
    [ -n "$LOOP" ] && timeout 1 losetup -d "$LOOP"
    case "$D" in /root/mxfs_probe_rule.??????) rm -rf -- "$D" ;; esac
}
trap cleanup EXIT

now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.2f", b - a }'; }

timeout 2 dpkg-deb -x "$DEB" "$D/ref" || { echo "RESULT: ABORT cannot extract $DEB"; exit 2; }
STALE_MKFS=$D/ref/usr/sbin/mkfs.mxfs
RULE_OLD=$D/ref/etc/udev/rules.d/60-mxfs-blkid.rules
[ -x "$STALE_MKFS" ] && [ -f "$RULE_OLD" ] || { echo "RESULT: ABORT the 0.90.132 package lacks mkfs.mxfs or 60-mxfs-blkid.rules"; exit 2; }

ARM=fix
[ "${PROBE_RULE_CONTROL:-0}" = 1 ] && ARM=control
echo "INFO arm=$ARM node=$(hostname -s) $(udevadm --version 2>&1 | head -1 | sed 's/^/systemd-udev=/') $(blkid -V 2>&1 | head -1)"
echo "INFO rule-new sha256=$(sha256sum < "$RULE_NEW" | cut -d' ' -f1) rule-old sha256=$(sha256sum < "$RULE_OLD" | cut -d' ' -f1)"
echo "INFO mxfs_admin sha256=$(sha256sum < "$ADMIN_SRC" | cut -d' ' -f1) stale-mkfs sha256=$(sha256sum < "$STALE_MKFS" | cut -d' ' -f1)"

truncate -s 2048M "$D/vol.img" || exit 2
t=$(now)
LOOP=$(timeout 1 losetup -f --show "$D/vol.img")
[ -n "$LOOP" ] || { echo "RESULT: ABORT losetup failed"; exit 2; }
echo "STEP losetup $LOOP s=$(since "$t")"
if command -v mkfs.ocfs2 > /dev/null 2>&1; then
    FMT=ocfs2
    t=$(now); timeout 1 mkfs.ocfs2 -q -F -N 2 -L lapocfs2 "$LOOP" > "$D/foreign.txt" 2>&1; frc=$?
else
    FMT=btrfs
    t=$(now); timeout 1 mkfs.btrfs -q -f -L lapbtrfs "$LOOP" > "$D/foreign.txt" 2>&1; frc=$?
fi
echo "STEP mkfs.$FMT rc=$frc s=$(since "$t")"
[ "$frc" = 0 ] || { cat "$D/foreign.txt"; echo "RESULT: ABORT mkfs.$FMT failed"; exit 2; }
t=$(now); timeout 1 "$STALE_MKFS" -f "$LOOP" > "$D/stale.txt" 2>&1; mrc=$?
echo "STEP 0.90.132 mkfs.mxfs -f rc=$mrc s=$(since "$t")"
[ "$mrc" = 0 ] || { tail -5 "$D/stale.txt"; echo "RESULT: ABORT the stale format failed"; exit 2; }

probe=$(timeout 1 blkid -p -o export -- "$LOOP" 2>/dev/null)
LTYPE=$(printf '%s\n' "$probe" | sed -n 's/^TYPE=//p')
LUUID=$(printf '%s\n' "$probe" | sed -n 's/^UUID=//p')
LLABEL=$(printf '%s\n' "$probe" | sed -n 's/^LABEL=//p')
echo "STEP blkid -p after the stale format: TYPE=${LTYPE:-(none)} UUID=${LUUID:-(none)} LABEL=${LLABEL:-(none)}"
[ "$LTYPE" = "$FMT" ] || { echo "RESULT: ABORT blkid -p does not report the $FMT leftover: nothing for udev to get wrong"; exit 2; }
MUUID=$("$ADMIN_SRC" -e "$LOOP" | sed -n 's/^ID_FS_UUID=//p')
[ -n "$MUUID" ] || { echo "RESULT: ABORT mxfs_admin -e names no MXFS uuid on the volume"; exit 2; }
echo "STEP the envelope's uuid (mxfs_admin -e): $MUUID"

if [ "$ARM" = fix ]; then
    if [ ! -e /usr/sbin/mxfs_admin ]; then
        install -m 755 "$ADMIN_SRC" /usr/sbin/mxfs_admin && ADMIN_PUT=1
    elif ! cmp -s "$ADMIN_SRC" /usr/sbin/mxfs_admin; then
        echo "RESULT: ABORT /usr/sbin/mxfs_admin on this node is another build; the lap does not replace it"
        exit 2
    fi
    RUN_RULE=/run/udev/rules.d/61-mxfs-probe.rules
    SRC_RULE=$RULE_NEW
else
    RUN_RULE=/run/udev/rules.d/60-mxfs-blkid.rules
    SRC_RULE=$RULE_OLD
fi
mkdir -p /run/udev/rules.d
install -m 644 "$SRC_RULE" "$RUN_RULE" || exit 2
timeout 1 udevadm control --reload || { echo "RESULT: ABORT udevadm control --reload failed"; exit 2; }

# udev_view: trigger a change event on the loop device, wait for udev, and read its view
# into UTYPE, UUUID, ULABEL and links
udev_view() {
    local t props journal
    t=$(now)
    timeout 1 udevadm trigger --action=change "$LOOP" || { echo "RESULT: ABORT udevadm trigger failed"; exit 2; }
    timeout 2 udevadm settle -t 1 || { echo "RESULT: ABORT udevadm settle did not finish"; exit 2; }
    echo "STEP trigger+settle s=$(since "$t")"
    props=$(timeout 1 udevadm info -q property --name="$LOOP")
    UTYPE=$(printf '%s\n' "$props" | sed -n 's/^ID_FS_TYPE=//p')
    UUUID=$(printf '%s\n' "$props" | sed -n 's/^ID_FS_UUID=//p')
    ULABEL=$(printf '%s\n' "$props" | sed -n 's/^ID_FS_LABEL=//p')
    echo "UDEV ID_FS_TYPE=${UTYPE:-(none)} ID_FS_UUID=${UUUID:-(none)} ID_FS_LABEL=${ULABEL:-(none)}"
    links=$(find /dev/disk/by-uuid /dev/disk/by-label -maxdepth 1 -type l -lname "*/${LOOP##*/}" 2>/dev/null | sort | tr '\n' ' ')
    echo "UDEV links to ${LOOP##*/}: [${links}]"
    journal=$(journalctl -b --since "-2 min" -u systemd-udevd --no-pager 2>/dev/null | grep -i -E 'mxfs|invalid' | tail -3)
    [ -n "$journal" ] && echo "UDEV udevd log: $journal"
}

# grade_fix PHASE: the fix arm's view against the envelope's (mxfs_admin -e) and the leftover's
grade_fix() {
    local phase=$1 elabel why=""
    elabel=$("$ADMIN_SRC" -e "$LOOP" | sed -n 's/^ID_FS_LABEL=//p')
    [ "$UTYPE" = mxfs ] || why="$why ID_FS_TYPE=${UTYPE:-none};"
    [ "$UUUID" = "$MUUID" ] || why="$why ID_FS_UUID=${UUUID:-none} is not the envelope's $MUUID;"
    [ "$ULABEL" = "$elabel" ] || why="$why ID_FS_LABEL=${ULABEL:-none} is not the envelope's '${elabel}';"
    case " $links " in *" /dev/disk/by-uuid/$MUUID "*) ;; *) why="$why no by-uuid/$MUUID link;";; esac
    if [ -n "$elabel" ]; then
        case " $links " in *" /dev/disk/by-label/$elabel "*) ;; *) why="$why no by-label/$elabel link;";; esac
    fi
    [ -n "$LUUID" ] && case " $links " in *" /dev/disk/by-uuid/$LUUID "*) why="$why the leftover's by-uuid/$LUUID link remains;";; esac
    [ -n "$LLABEL" ] && [ "$LLABEL" != "$elabel" ] && case " $links " in *" /dev/disk/by-label/$LLABEL "*) why="$why the leftover's by-label/$LLABEL link remains;";; esac
    if [ -z "$why" ]; then
        echo "PHASE $phase PASS: udev names the volume mxfs $MUUID label '${elabel}' over blkid's $LTYPE leftover; the leftover's links are gone"
        return 0
    fi
    echo "PHASE $phase FAIL:$why"
    return 1
}

udev_view
if [ "$ARM" = control ]; then
    if [ "$UTYPE" = "$LTYPE" ]; then
        echo "LAP mxfs_probe_rule EXPOSED: under 0.90.132's 60-mxfs-blkid.rules udev names the MeshXFS volume $UTYPE"
        exit 0
    fi
    echo "LAP mxfs_probe_rule FAIL: the control did not show the record's failure (ID_FS_TYPE=${UTYPE:-none})"
    exit 1
fi
bad=0
grade_fix unlabelled || bad=1
# the volume's own label replaces the leftover's. mxfs_admin -L refuses a loop device (it
# answers no PERSISTENT RESERVE IN, so no initiator's exclusion can be proven) and takes an
# image file, where PR does not apply; so the loop device is detached, the image labelled,
# and the image attached again, which also gives udev a block device with nothing cached.
# mxfs_admin -L proves no node can write first: a fixed 10 s heartbeat recheck
# (MXFS_OFF_HB_RECHECK_MS) and then the superblock writes; twice that, 21 s
timeout 1 losetup -d "$LOOP" || { echo "RESULT: ABORT losetup -d failed"; exit 2; }
LOOP=""
timeout 21 "$ADMIN_SRC" -L lapmxfs "$D/vol.img" > "$D/label.txt" 2>&1 \
    || { cat "$D/label.txt"; echo "RESULT: ABORT mxfs_admin -L failed"; exit 2; }
echo "STEP mxfs_admin -L lapmxfs (image): $(tr '\n' ' ' < "$D/label.txt")"
LOOP=$(timeout 1 losetup -f --show "$D/vol.img")
[ -n "$LOOP" ] || { echo "RESULT: ABORT losetup of the labelled image failed"; exit 2; }
echo "STEP the labelled image on $LOOP; blkid -p: $(timeout 1 blkid -p -o export -- "$LOOP" 2>/dev/null | grep -E '^(TYPE|LABEL)=' | tr '\n' ' ')"
udev_view
grade_fix labelled || bad=1
if [ "$bad" = 0 ]; then
    echo "LAP mxfs_probe_rule PASS: unlabelled and labelled, udev names the volume by its envelope over blkid's $LTYPE leftover"
    exit 0
fi
echo "LAP mxfs_probe_rule FAIL"
exit 1
