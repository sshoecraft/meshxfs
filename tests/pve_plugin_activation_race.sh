#!/bin/bash
# pve_plugin_activation_race.sh — N activations of one unmounted MXFS storage
# at once on one Proxmox host, as pvestatd's status pass and a pvesm or GUI
# call meet: the plugin must mount the filesystem exactly once
# (D-PVE-PLUGIN-CONCURRENT-ACTIVATIONS-STACK-A-SECOND-MOUNT-OF-THE-STORAGE).
#
# The released plugin's activate_storage checked /proc/mounts and then ran
# mount(8) with nothing between them, so two activations at once both found the
# storage unmounted and both mounted it: the path held two mounts of the one
# filesystem, stacked, and one umount left it mounted.  The tree's plugin
# (frontend/proxmox/MXFSPlugin.pm) holds a lock per device around the check and
# the mount and reads the mount table again once it holds it.
#
# On the first host of a Proxmox platform's verification set (the lab file's
# `nodes <platform>=` line), never on the physical hosts, with a release's
# packages already installed there (an earlier tests/packaged_round.sh) and
# that release's pve-storage-mxfs .deb in dist/<its version>/:
#   1. the platform's whole set up and its cluster quorate (pvesm add and
#      remove need quorum), a pool LUN for the first host, the LUN formatted
#      from it;
#   2. a storage of type mxfs on that LUN limited to the host (--nodes), and the
#      host's pvestatd stopped for the trials, so only the trials activate it;
#   3. TRIALS rounds, each one trial per arm, control first: the arm's plugin
#      file put in /usr/share/perl5/PVE/Storage/Custom/ -- control the installed
#      release's own file (extracted here from its .deb: the plugin before the
#      fix), fix the tree's -- then tests/pve_activation_trial.sh on the host:
#      the storage unmounted, N 'pvesm status --storage <s>' at once, the mxfs
#      mounts on its path counted, then unmounted one by one;
#   4. on every exit: the host's own plugin file as it was before the trials put
#      back, the storage removed, pvestatd started.  The pool allocation is kept
#      (tools/lun_pool.sh).
# Each trial prints 'TRIAL arm=<a> n=<i> mounts=<m> rcs=<exit codes>
# status=<the storage's status each activation printed>'.
# The control REPRODUCED when some trial counted more than one mount.  The fix
# arm holds when every one of its trials counted exactly one mount and every
# activation returned 0.  RESULT: PASS when the control reproduced and the fix
# held; FAIL when the fix stacked a mount or an activation failed; VACUOUS when
# the fix held but the control never stacked (nothing was tested); ABORT when a
# step before or between the trials failed.
#
# CONTROL=tree-norefresh (D-PVE-PLUGIN-MOUNTED-STORAGE-READS-INACTIVE-ON-SECOND-
# HOST-AND-STACKS-A-MOUNT, H-PVE1) makes the control the tree's own plugin with
# its one line tagged 'post-mount refresh' removed, so the arms differ by that
# line only, and grades the status the activations printed instead of the mount
# count: Proxmox's storage_info hands activate_storage and then status() one
# cache, and without the refresh the activation that mounted the storage reports
# it inactive.  The control REPRODUCED when some trial printed inactive with
# exactly one mount after it; the fix holds when every activation of every fix
# trial printed active, counted one mount and returned 0.  RESULT: PASS, FAIL,
# VACUOUS (no control trial printed inactive) and ABORT as above.  Run it with
# N=1: one activation a trial, nothing concurrent.
#
# derived bound: the set up (tools/vm_pool.sh, BOOT_S 240, its hosts in
# parallel) + quorum (QUORUM_S 20 and its ssh 20) + the pool
# allocation (its lock wait 60) + mkfs 120 + pvesm add and the plugin checks
# 4 x 60 + per trial: N activations, each one mount of an idle one-node volume
# (~5 s; a serialized activation waits for the one ahead), bounded at 55 s each,
# and the unmount loop, at most N + 2 umounts of 10 s (100 at N=8), the trial
# bounded at 170 s: 170 x 2 arms x TRIALS (10) = 3400 + teardown 3 x 60 = about
# 4280 s.
#
# Usage: tests/pve_plugin_activation_race.sh <platform> [label]
#   e.g. tests/pve_plugin_activation_race.sh pve9 par1
# Env: N (8) activations a trial, TRIALS (10) rounds
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
. "$REPO/tools/mxfs_lab.sh"
PLAT=${1:?usage: pve_plugin_activation_race.sh <platform> [label]}
LABEL=${2:-par}
N=${N:-8}
TRIALS=${TRIALS:-10}
CONTROL=${CONTROL:-release}
case "$CONTROL" in release|tree-norefresh) ;; *) echo "RESULT: ABORT CONTROL must be release or tree-norefresh, not '$CONTROL'"; exit 2 ;; esac
QUORUM_S=20  # corosync joins a two-node membership within token 3 s + consensus 3.6 s of the peer's start, x2 plus pmxcfs's sync
SSH="$REPO/tools/mxfs_sshpass.sh"
STORE=actrace
MP=/mnt/pve/$STORE
PLUG=/usr/share/perl5/PVE/Storage/Custom/MXFSPlugin.pm
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_pvectr_$LABEL
mkdir -p "$OUT" || exit 2
say() { echo "[$(date -u +%H:%M:%S)] $*"; }
on() {  # <node> <cmd> [timeout]
    timeout "${3:-60}" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
A=""
STATE=none   # none -> added (storage added, pvestatd stopped, plugin swapped)
teardown() {
    [ "$STATE" = added ] || return 0
    STATE=none
    on "$A" "cp -p /root/MXFSPlugin.pm.installed $PLUG; md5sum $PLUG; pvesm remove $STORE; echo REMOVE_RC=\$?; for k in \$(seq 1 $((N + 2))); do grep -q ' $MP mxfs ' /proc/mounts || break; timeout 10 umount $MP; done; systemctl start pvestatd; echo PVESTATD=\$(systemctl is-active pvestatd)" 120 > "$OUT/teardown.txt" 2>&1
    say "teardown: $(tr '\n' ' ' < "$OUT/teardown.txt")"
}
abort() { say "ABORT: $2"; teardown; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
trap 'teardown' EXIT

SET=$(lab_nodes "$PLAT") || abort set "no verification set for $PLAT in the lab file"
set -- $SET
A=$1
case "$A" in pve*) ;; *) abort set "$PLAT is not a Proxmox platform ($SET)" ;; esac
say "=== pve_plugin_activation_race label=$LABEL platform=$PLAT host=$A n=$N trials=$TRIALS evidence=$OUT"

# pvesm add and remove take pmxcfs's cluster lock, which needs quorum, and a
# platform's set is one Proxmox cluster (pve9: two hosts, no QDevice, expected
# votes 2), so the whole set comes up, not only the host the trials run on.
tools/vm_pool.sh up $SET > "$OUT/up.log" 2>&1 || abort up "$SET did not come up: $(tail -2 "$OUT/up.log" | tr '\n' ' ')"
q=$(on "$A" "for i in \$(seq 1 $QUORUM_S); do pvecm status 2>/dev/null | grep -q '^Quorate: *Yes' && { echo QUORATE \$i; exit 0; }; sleep 1; done; pvecm status 2>&1 | grep -E '^(Quorate|Expected votes|Total votes):'" $((QUORUM_S + 20)))
echo "$q" > "$OUT/quorum.txt"
grep -q '^QUORATE' <<<"$q" || abort quorum "$A's cluster was not quorate within ${QUORUM_S}s of $SET up: $(tr '\n' ' ' <<<"$q")"
say "$A's cluster quorate (${q#QUORATE } s after $SET up)"
TREE_MD5=$(md5sum < frontend/proxmox/MXFSPlugin.pm | cut -d' ' -f1)
if [ "$CONTROL" = release ]; then
    REL=$(on "$A" "dpkg-query -W -f='\${Version}' pve-storage-mxfs 2>/dev/null; echo" 30 | head -1)
    [ -n "$REL" ] || abort release "$A has no pve-storage-mxfs installed: run tests/packaged_round.sh $PLAT first"
    DEB=$REPO/dist/$REL/pve-storage-mxfs_${REL}_all.deb
    [ -f "$DEB" ] || abort release "$A runs pve-storage-mxfs $REL and $DEB is not here, so its plugin cannot be the control"
    X=$(mktemp -d "$OUT/release_deb.XXXX")
    dpkg-deb -x "$DEB" "$X" || abort release "dpkg-deb -x $DEB failed"
    CTLPLUG=$X$PLUG
    [ -f "$CTLPLUG" ] || abort release "$DEB holds no $PLUG"
    grep -q 'mxfs_activation_lock' "$CTLPLUG" && abort release "the release's plugin ($REL) already locks its activations, so it is no control"
    grep -q 'mxfs_activation_lock' frontend/proxmox/MXFSPlugin.pm || abort release "the tree's plugin does not lock its activations"
    CTLWHAT="the plugin of release $REL"
else
    # the tree's plugin less its one tagged line, and nothing else
    [ "$(grep -c 'post-mount refresh$' frontend/proxmox/MXFSPlugin.pm)" = 1 ] \
        || abort control "the tree's plugin has not exactly one line tagged 'post-mount refresh'"
    CTLPLUG=$OUT/MXFSPlugin.pm.norefresh
    grep -v 'post-mount refresh$' frontend/proxmox/MXFSPlugin.pm > "$CTLPLUG"
    [ "$(diff frontend/proxmox/MXFSPlugin.pm "$CTLPLUG" | grep -c '^[<>]')" = 1 ] \
        || abort control "the control differs from the tree's plugin by more than its refresh line"
    CTLWHAT="the tree's plugin without its post-mount refresh"
fi
CTL_MD5=$(md5sum < "$CTLPLUG" | cut -d' ' -f1)
say "control ($CONTROL): $CTLWHAT (md5 $CTL_MD5); fix: the tree's (md5 $TREE_MD5)"
"$SSH" "$(lab_addr "$A")" SCP "$CTLPLUG" /root/MXFSPlugin.pm.control > "$OUT/scp.log" 2>&1 || abort scp "copy of the control plugin to $A: $(tail -1 "$OUT/scp.log")"
"$SSH" "$(lab_addr "$A")" SCP "$REPO/frontend/proxmox/MXFSPlugin.pm" /root/MXFSPlugin.pm.tree >> "$OUT/scp.log" 2>&1 || abort scp "copy of the tree's plugin to $A: $(tail -1 "$OUT/scp.log")"
"$SSH" "$(lab_addr "$A")" SCP "$REPO/tests/pve_activation_trial.sh" /root/pve_activation_trial.sh >> "$OUT/scp.log" 2>&1 || abort scp "copy of the trial script to $A: $(tail -1 "$OUT/scp.log")"
# the host's own plugin, kept so the teardown leaves it as it was found
out=$(on "$A" "cp -p $PLUG /root/MXFSPlugin.pm.installed && echo INSTALLED_KEPT; md5sum /root/MXFSPlugin.pm.control /root/MXFSPlugin.pm.tree $PLUG; for f in control tree; do cp -p /root/MXFSPlugin.pm.\$f /tmp/MXFSPlugin_check.pm; perl -I/usr/share/perl5 -c /tmp/MXFSPlugin_check.pm 2>&1 | sed \"s/^/PERLC \$f: /\"; done" 60)
echo "$out" > "$OUT/plugins.txt"
grep -q '^INSTALLED_KEPT' <<<"$out" || abort plugin "could not keep a copy of $A's installed plugin"
grep -q "^$CTL_MD5  /root/MXFSPlugin.pm.control" <<<"$out" || abort plugin "the control plugin did not arrive whole on $A"
grep -q "^$TREE_MD5  /root/MXFSPlugin.pm.tree" <<<"$out" || abort plugin "the tree's plugin did not arrive whole on $A"
grep -q '^PERLC control: .*syntax OK' <<<"$out" || abort plugin "perl -c of the control plugin on $A: $(grep '^PERLC control' <<<"$out" | tail -1)"
grep -q '^PERLC tree: .*syntax OK' <<<"$out" || abort plugin "perl -c of the tree's plugin on $A: $(grep '^PERLC tree' <<<"$out" | tail -1)"
[ "$CONTROL" = release ] && ! grep -q "^$CTL_MD5  $PLUG" <<<"$out" && say "  note: $A's installed plugin file differs from release $REL's (it is put back at the end)"

LINE=$(tools/lun_pool.sh alloc --owner "$BASHPID" --what "pve_plugin_activation_race $LABEL $PLAT" "$A" 2>"$OUT/lun.err") || abort lun "no pool LUN for $A: $(tail -1 "$OUT/lun.err")"
LUN=$(sed -n 's/.* dev=\([^ ]*\).*/\1/p' <<<"$LINE")
[ -n "$LUN" ] || abort lun "the pool's answer named no device: $LINE"
say "pool LUN for $A: $LINE"
out=$(on "$A" "mkfs.mxfs -f $LUN > /tmp/actrace_mkfs.log 2>&1; echo MKFS_RC=\$?; tail -3 /tmp/actrace_mkfs.log" 120)
echo "$out" > "$OUT/mkfs.txt"
grep -q '^MKFS_RC=0' <<<"$out" || abort mkfs "mkfs.mxfs $LUN on $A: $(tail -2 <<<"$out" | tr '\n' ' ')"

out=$(on "$A" "pvesm status --storage $STORE >/dev/null 2>&1 && pvesm remove $STORE; systemctl stop pvestatd; echo PVESTATD=\$(systemctl is-active pvestatd); pvesm add mxfs $STORE --blockdevice $LUN --path $MP --shared 1 --content images --nodes $A; echo ADD_RC=\$?" 120)
echo "$out" > "$OUT/add.txt"
STATE=added
grep -q '^ADD_RC=0' <<<"$out" || abort add "pvesm add mxfs $STORE on $A: $(tail -2 <<<"$out" | tr '\n' ' ')"
grep -q '^PVESTATD=inactive' <<<"$out" || abort add "pvestatd did not stop on $A: $(grep PVESTATD <<<"$out")"

c_stack=0; c_trials=0; f_bad=0; f_trials=0; f_failed_act=0
c_stale=0; f_notactive=0   # trials whose activations printed inactive (control) / anything but active (fix)
for i in $(seq 1 "$TRIALS"); do
    for arm in control fix; do
        case $arm in control) src=/root/MXFSPlugin.pm.control; want=$CTL_MD5 ;; fix) src=/root/MXFSPlugin.pm.tree; want=$TREE_MD5 ;; esac
        out=$(on "$A" "cp -p $src $PLUG && md5sum $PLUG; bash /root/pve_activation_trial.sh $STORE $MP $N" 170)
        echo "$out" > "$OUT/trial_${arm}_$i.txt"
        grep -q "^$want  $PLUG" <<<"$out" || abort plugin "the $arm plugin was not in place for trial $i: $(head -1 <<<"$out")"
        before=$(sed -n 's/^BEFORE \([0-9]*\).*/\1/p' <<<"$out")
        m=$(sed -n 's/^TRIALRES mounts=\([0-9]*\).*/\1/p' <<<"$out")
        rcs=$(sed -n 's/^TRIALRES .* rcs=\([^ ]*\).*/\1/p' <<<"$out")
        left=$(sed -n 's/^UMOUNTS [0-9]* left=\([0-9]*\).*/\1/p' <<<"$out")
        [ "$before" = 0 ] || abort trial "the storage was still mounted ($before) before trial $arm $i"
        [ -n "$m" ] && [ -n "$rcs" ] || abort trial "no TRIALRES line from trial $arm $i: $(tail -2 <<<"$out" | tr '\n' ' ')"
        [ "$left" = 0 ] || abort trial "the storage could not be unmounted after trial $arm $i (left=$left)"
        st=$(sed -n 's/^TRIALRES .* status=\([^ ]*\).*/\1/p' <<<"$out")
        echo "TRIAL arm=$arm n=$i mounts=$m rcs=$rcs status=${st:-none} $(sed -n 's/^TRIALRES .*\(ms=[0-9]*\).*/\1/p' <<<"$out")"
        grep '^ERR ' <<<"$out" | head -3 | sed 's/^/  /'
        nonzero=$(tr ',' '\n' <<<"$rcs" | grep -cv '^0$')
        if [ "$arm" = control ]; then
            c_trials=$((c_trials + 1)); [ "$m" -gt 1 ] && c_stack=$((c_stack + 1))
            [ "$m" = 1 ] && tr ',' '\n' <<<"$st" | grep -qx inactive && c_stale=$((c_stale + 1))
        else
            f_trials=$((f_trials + 1)); [ "$m" = 1 ] || f_bad=$((f_bad + 1))
            f_failed_act=$((f_failed_act + nonzero))
            tr ',' '\n' <<<"${st:-none}" | grep -qvx active && f_notactive=$((f_notactive + 1))
        fi
    done
done
say "control: $c_stack of $c_trials trials stacked a mount, $c_stale printed the storage inactive with one mount; fix: $f_bad of $f_trials trials did not count exactly one mount, $f_failed_act activation(s) failed, $f_notactive printed it other than active"
teardown
trap - EXIT
if [ "$CONTROL" = tree-norefresh ]; then
    # H-PVE1: graded on what the activations printed
    tail="control_stale=$c_stale/$c_trials fix_not_active=$f_notactive/$f_trials fix_not_one=$f_bad/$f_trials fix_failed_activations=$f_failed_act"
    if [ "$f_notactive" -gt 0 ] || [ "$f_bad" -gt 0 ] || [ "$f_failed_act" -gt 0 ]; then
        echo "RESULT: FAIL label=$LABEL control=$CONTROL $tail evidence=$OUT"; exit 1
    fi
    if [ "$c_stale" = 0 ]; then
        echo "RESULT: VACUOUS label=$LABEL control=$CONTROL $tail (no control activation printed the storage inactive: nothing was tested) evidence=$OUT"; exit 3
    fi
    echo "RESULT: PASS label=$LABEL control=$CONTROL $tail evidence=$OUT"; exit 0
fi
if [ "$f_bad" -gt 0 ] || [ "$f_failed_act" -gt 0 ]; then
    echo "RESULT: FAIL label=$LABEL control_stacked=$c_stack/$c_trials fix_not_one=$f_bad/$f_trials fix_failed_activations=$f_failed_act evidence=$OUT"
    exit 1
fi
if [ "$c_stack" = 0 ]; then
    echo "RESULT: VACUOUS label=$LABEL control_stacked=0/$c_trials fix_not_one=0/$f_trials (the control never stacked a mount: nothing was tested) evidence=$OUT"
    exit 3
fi
echo "RESULT: PASS label=$LABEL control_stacked=$c_stack/$c_trials fix_not_one=0/$f_trials fix_failed_activations=0 evidence=$OUT"
exit 0
