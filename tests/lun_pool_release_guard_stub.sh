#!/bin/bash
# tests/lun_pool_release_guard_stub.sh -- the refusal path of tools/lun_pool.sh's release guard, with no rig.
#
# D-LUN-POOL-RELEASES-A-MOUNTED-CLUSTERS-LUN: lapq_rdf2 lap 3 released lun13 while the 4-node ladr24 cluster still
# had it mounted -- no node answered LOGOUT_OK and release_work emptied the initiator group anyway, so every node lost
# its disk under a live mount.  The guard (LUN_POOL_RELEASE_GUARD=1, the default) must refuse to empty the group while
# any node reports a mount or a loaded module, or does not answer while its VM runs, and must fail the release with a
# reason that names the node.  This sources tools/lun_pool.sh with LUN_POOL_SOURCE_ONLY=1 (its functions only) and
# drives release_work with the node side (ssh_n), the VM state (virsh) and the target side (set_initiators,
# drbd_guard) replaced by stubs, so nothing on the rig is touched: no ssh, no SCST write, no lock, no log line.
#
# Prints one CASE line per case and 'RESULT: PASS' or 'RESULT: FAIL <cases>'.
set -u
cd "$(dirname "$0")/.." || exit 2
REPO=$(pwd)
LUN_POOL_SOURCE_ONLY=1
. "$REPO/tools/lun_pool.sh" || { echo "RESULT: FAIL cannot source tools/lun_pool.sh"; exit 2; }

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
T="$work/targets"                       # release_work empties the group only if the target directory exists
mkdir -p "$T/$(tgt_of 99)"
LOCKLOG=/dev/null                       # release_times appends here
LOCK_T0=""
CALLS="$work/calls"

# the stubs: what each node answers to the unmount-and-logout snippet, and each VM's state
declare -A ANSWER VMSTATE
ssh_n() { [ -n "${ANSWER[$1]+x}" ] && printf '%s\n' "${ANSWER[$1]}"; return 0; }
stub_virsh() { [ "$1" = domstate ] && echo "${VMSTATE[$2]:-running}"; }
VIRSH=stub_virsh
drbd_guard() { return 0; }
set_initiators() { echo "set_initiators $*" >> "$CALLS"; return 0; }

fails=""
# case <name> <guard 0|1> <expect rc> <expect group emptied 0|1> <expect text or -> then node=answer=vmstate ...
case_run() {
    local name=$1 guard=$2 want_rc=$3 want_empty=$4 want_text=$5 spec n a s rc out emptied
    shift 5
    ANSWER=(); VMSTATE=(); local nodes=""
    for spec in "$@"; do
        IFS='=' read -r n a s <<<"$spec"
        nodes="$nodes $n"
        [ "$a" != NONE ] && ANSWER[$n]=$a
        VMSTATE[$n]=${s:-running}
    done
    : > "$CALLS"
    RELEASE_GUARD=$guard
    out=$(release_work 99 "${nodes# }" 2>&1); rc=$?
    emptied=0; grep -q '^set_initiators 99' "$CALLS" && emptied=1
    local ok=1
    [ "$rc" = "$want_rc" ] || ok=0
    [ "$emptied" = "$want_empty" ] || ok=0
    [ "$want_text" = - ] || grep -qF -- "$want_text" <<<"$out" || ok=0
    echo "CASE $name guard=$guard rc=$rc emptied=$emptied ok=$ok :: $(tr '\n' ' ' <<<"$out" | cut -c1-240)"
    [ "$ok" = 1 ] || fails="$fails $name"
}

case_run mounted        1 1 0 "test2(mxfs still mounted)"   test1=LOGOUT_OK test2=UNMOUNT_FAIL test3=LOGOUT_OK test4=LOGOUT_OK
case_run module_loaded  1 1 0 "test3(mxfs still loaded)"    test1=LOGOUT_OK test2=LOGOUT_OK test3=MODULE_LOADED
case_run silent_running 1 1 0 "test4(no answer"             test1=LOGOUT_OK test4=NONE=running
case_run silent_off     1 0 1 -                             test1=LOGOUT_OK test4=NONE=shut\ off
case_run all_clean      1 0 1 -                             test1=LOGOUT_OK test2=LOGOUT_OK
case_run control_mounted 0 0 1 "no clean logout from: test2" test1=LOGOUT_OK test2=UNMOUNT_FAIL

# the node snippet itself: with the guard it unloads the module and stops before the logout when it stays
grep -q 'MODULE_LOADED' <<<"$NODE_LOGOUT" && grep -q 'rmmod mxfs' <<<"$NODE_LOGOUT" \
    && echo "CASE snippet_unloads ok=1" || { echo "CASE snippet_unloads ok=0"; fails="$fails snippet_unloads"; }

if [ -z "$fails" ]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL$fails"; exit 1
