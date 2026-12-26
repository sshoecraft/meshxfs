#!/bin/bash
#
# release_rest_chain.sh <label> <srcversion> [first step] — every release run that follows the
# integrity suite, one step after another, detached, on one build:
#
#   boards     the 18 release boards in two chains side by side (2 and 4 nodes; 16 and 8 nodes), on
#              VMs from the pool (tests/boards_stage_chain.sh)
#   drbd       the DRBD release verification (tests/drbd_release_verify.sh)
#   platforms  the packaged rounds and hung-node tests on every released platform
#              (tests/full_verify.sh STEPS=platforms), on dist/<VERSION>
#   pve        the Proxmox VE suites, one per claimed kernel (tests/queues/pve_release_suites.queue)
#   unmount16  the 16-node whole-cluster unmount laps, alone on the pool disk
#              (tests/queues/chk_clean_16_tcp_direct.queue)
#   kernel     KERNEL_ROUND="<platform> <kernel>": the packaged rounds on a kernel no release claims yet
#              (tests/platform_kernel_round.sh); nothing without it
#   integrity  INTEGRITY_ROWS="<nodes>:<row> ...": the integrity rows the freeze chain was not given, for a
#              campaign that runs the riskiest rows first and the boards before the others; nothing without it
#
# One at a time after the boards: run beside them, the DRBD rig's disk load failed a 16-node board's
# unmount row and the platform guests took the host's memory (2026-12-20).
#
# <srcversion> is the build being released.  Every step is refused unless the tree's mxfs.ko is that
# build and dist/<VERSION> is this tree's source: DRBD, Proxmox and the platform rounds read the tree
# and the packages, not the frozen copy the boards load.
#
# [first step] starts there (a resumed chain).  Touch /mxfs/evidence/release_rest_<label>.stop to
# end the chain after the step that is running.  A step that fails does not stop the ones after it.
#
# SKIP_BOARDS="<configuration> ..." leaves out boards already run on this build.
#
# AFTER=<release_freeze_<label>.out or another release_rest_<label>.out> AFTER_PID=<its process>: wait for that
# chain's FREEZE_DONE or REST_DONE first (a row that has to run again, behind the chain that is running).  A chain
# that stopped early, or whose process is gone without the line, ends this one too.  A failed row in it does
# not: rows fail on defects that do not block, and only a reader of the run can tell.
#
# Launch detached: setsid nohup tests/release_rest_chain.sh ... < /dev/null > /dev/null 2>&1 &
# Output: /mxfs/evidence/release_rest_<label>.out: "REST_STEP <name> rc=<n>" as each ends, and last
# "REST_DONE".  Nothing is graded here: tools/release_status.py --gate reads each run's own record.
#
set -u
LABEL=${1:?label} SV=${2:?srcversion of the release build} FIRST=${3:-boards}
cd "$(dirname "$0")/.." || exit 2
E=/mxfs/evidence
O=$E/release_rest_$LABEL.out
V=$(cat VERSION)
STEPS="boards drbd platforms pve unmount16 kernel integrity"
case " $STEPS " in *" $FIRST "*) ;; *) echo "first step: one of $STEPS" >&2; exit 2 ;; esac
exec >> "$O" 2>&1
say() { echo "REST $(date '+%F %T') $*"; }

ready() {   # the build under test is still the release build, and the host may take a run
    local have
    have=$(modinfo -F srcversion mxfs.ko)
    [ "$have" = "$SV" ] || { say "the tree's mxfs.ko is $have, not $SV"; return 1; }
    tools/dist_tree_check.sh "$V" > /dev/null || { say "dist/$V is not this tree's source"; return 1; }
    [ ! -e .rig_halt ] || { say "the rig is halted (.rig_halt)"; return 1; }
    [ ! -e "$E/release_rest_$LABEL.stop" ] || { say "stop file present"; return 1; }
}
left() {    # <stage>...: the stages without the SKIP_BOARDS boards, one per line; an empty stage goes
    local st b out
    for st in "$@"; do
        out=""
        for b in ${st//,/ }; do
            case " ${SKIP_BOARDS:-} " in *" ${b%@*} "*) ;; *) out+=",$b" ;; esac
        done
        [ -z "$out" ] || echo "${out#,}"
    done
}
boards() {
    local ko a b A B
    ko=$E/modules/mxfs_${V}_$(tr '[:upper:]' '[:lower:]' <<<"$SV").ko
    [ -f "$ko" ] || cp -p mxfs.ko "$ko" || return 1
    [ "$(modinfo -F srcversion "$ko")" = "$SV" ] || { say "$ko is not $SV"; return 1; }
    export MXFS_KO=$ko
    mapfile -t A < <(left \
        "2/net/mesh/direct@pool,4/net/mesh/direct@pool,2/disk/caw/direct@pool,4/disk/caw/direct@pool" \
        "2/net/mesh/mpath@pool,4/net/mesh/mpath@pool,2/disk/caw/mpath@pool,4/disk/caw/mpath@pool" \
        "2/net/mesh/direct4k@pool,2/disk/caw/direct4k@pool")
    mapfile -t B < <(left \
        "16/net/mesh/mpath@pool" "16/net/mesh/direct@pool" "16/disk/caw/mpath@pool" "16/disk/caw/direct@pool" \
        "8/net/mesh/direct@pool,8/disk/caw/direct@pool" "8/net/mesh/mpath@pool,8/disk/caw/mpath@pool")
    say "boards: ${A[*]} | ${B[*]}"
    [ "${#A[@]}" = 0 ] || MXFS_POOL_WAIT_S=5400 tests/boards_stage_chain.sh "${LABEL}a" "${A[@]}" &
    a=$!
    [ "${#B[@]}" = 0 ] || MXFS_POOL_WAIT_S=7000 tests/boards_stage_chain.sh "${LABEL}b" "${B[@]}" &
    b=$!
    wait "$a"; wait "$b"
    unset MXFS_KO
    ! grep -aE '^STAGE_RC [0-9]+ [1-9]' "$E/boards_stage_${LABEL}a.out" "$E/boards_stage_${LABEL}b.out"
}
drbd() { tests/drbd_release_verify.sh "$V"; }
platforms() {
    STEPS=platforms PLATFORM_GROUPS="pve9,debian13 pve92,debian12 ubuntu2404 rhel9,ubuntu2604" \
        tests/full_verify.sh "$V" > "$E/full_verify_run_${V}_$LABEL.out" 2>&1
}
pve() { tests/lap_queue.sh "${LABEL}pve" tests/queues/pve_release_suites.queue > "$E/lapq_${LABEL}pve.out" 2>&1; }
unmount16() { tests/lap_queue.sh "${LABEL}cc" tests/queues/chk_clean_16_tcp_direct.queue > "$E/lapq_${LABEL}cc.out" 2>&1; }
kernel() {
    [ -n "${KERNEL_ROUND:-}" ] || { say "kernel: no KERNEL_ROUND"; return 0; }
    # shellcheck disable=SC2086  # "<platform> <kernel>" is two words
    tests/platform_kernel_round.sh $KERNEL_ROUND
}
integrity() {
    local r up rc bad=0
    for r in ${INTEGRITY_ROWS:-}; do
        ready || return 1
        # the suite refuses to start while any guest is up
        up=$(timeout 30 virsh -c qemu:///system list --name | grep . | tr '\n' ' ')
        # shellcheck disable=SC2086  # the list is words
        [ -z "$up" ] || timeout 300 scripts/lab_power.sh down $up | tail -1
        integrity/release_run.sh --nodes "${r%%:*}" --row "${r#*:}" < /dev/null
        rc=$?
        [ "$rc" = 0 ] || bad=1
        echo "REST_ROW ${r%%:*} ${r#*:} rc=$rc $(date '+%F %T')"
    done
    return "$bad"
}

say "start version=$V srcversion=$SV first=$FIRST"
if [ -n "${AFTER:-}" ]; then
    say "waiting for the end of $AFTER"
    until grep -qE '^(FREEZE|REST)_DONE' "$AFTER" 2>/dev/null; do
        if [ -e .rig_halt ] || [ -e "$E/release_rest_$LABEL.stop" ]; then
            echo "REST_DONE stopped while waiting: the rig is halted or the stop file is there"; exit 1
        fi
        if [ -n "${AFTER_PID:-}" ] && [ ! -d "/proc/$AFTER_PID" ]; then
            sleep 5     # its last lines may still be on their way
            grep -qE '^(FREEZE|REST)_DONE' "$AFTER" 2>/dev/null && break
            echo "REST_DONE stopped: pid $AFTER_PID is gone and $AFTER has no end line"; exit 1
        fi
        sleep 20
    done
    if grep -qE '^(FREEZE|REST)_DONE stopped' "$AFTER"; then
        echo "REST_DONE stopped: $(grep -E '^(FREEZE|REST)_DONE' "$AFTER" | tail -1)"; exit 1
    fi
fi
on=0
for s in $STEPS; do
    [ "$s" = "$FIRST" ] && on=1
    [ "$on" = 1 ] || continue
    ready || { echo "REST_DONE stopped before $s"; exit 1; }
    say "step $s"
    "$s"; rc=$?
    echo "REST_STEP $s rc=$rc $(date '+%F %T')"
done
echo "REST_DONE"
