#!/bin/bash
#
# lab_power.sh — power whole verification sets on and off, so that only the
# guests a step needs are holding the host's memory while it runs.
#
# WHY.  An 8-node release is verified on eight nodes of every platform plus
# the 8-node rig: forty guests of 2-4 GiB each against a 94 GiB host.  They
# cannot all be up at once, and the rig suites grade pace, which a host short
# of memory fails for reasons that have nothing to do with the filesystem.
# So a chain powers a set up before its steps and down after them.
#
# A <set> is one of:
#   <platform>   a key of the lab file's `nodes` line (tools/mxfs_lab.sh):
#                every node of that platform's verification set
#   rig:<N>      the development rig's first N nodes, test1..testN
#   group:<name> a rig group's nodes (the lab file's `group` line)
#   <domain>     one libvirt domain by name
#
# Usage: scripts/lab_power.sh up|down|state <set> [<set> ...]
#   up     start every domain of the sets that is not running, all at once,
#          then wait for each to answer ssh with its boot finished.  Exit 0
#          iff every node is up.
#   down   on every running domain of the sets: unmount its MXFS mounts, take
#          its DRBD resources down (LAB_POWER_DRBD_DOWN=0 leaves them, the
#          control), then an ACPI shutdown, and a destroy for a guest still up
#          past the bound.  Exit 0 iff every domain is shut off.
#   state  one line per domain: its state and, when running, its memory.
#
# Budgets (derived): a lab guest boots to ssh in 20-120 s (scripts/vm_cycle.sh
# measured 60-120 s under load), a RHEL guest waits for an iSCSI login it may
# not get -> BOOT_S=240 per node, all nodes waited for in parallel, so a set
# is up within BOOT_S.  An idle guest honours ACPI in 5-10 s; one unmounting
# first gets 60 s per mount -> SHUTDOWN_S=90 then destroy.
#
set -u

HERE="$(cd "$(dirname "$0")/.." && pwd)"
. "$HERE/tools/mxfs_lab.sh"
SSH="$HERE/tools/mxfs_sshpass.sh"
VIRSH="virsh -c qemu:///system"
FENCE_STATE="${MXFS_FENCE_STATE:-$HOME/.local/state/mxfs-rig-fence}"
BOOT_S=240
SHUTDOWN_S=90
# A power-up floods the host's kernel log (each guest's iSCSI logins), and a lane
# whose prep runs the preflight meanwhile was refused for the rate
# (D-LANE-POWER-UP-FLOODS-THE-HOST-LOG-AND-ANOTHER-LANES-PREFLIGHT-REFUSES-ITS-PREP).
# `up` holds this host-wide lock exclusive from its first start until every domain
# it started answers ssh; scripts/clyde_preflight.sh takes it shared before it
# samples the log rate.  Two power-ups wait for each other at most BOOT_S.
# LAB_POWER_LOCK=0 takes no lock here or in the preflight, as before: the control.
# A power-down floods it too: on 2026-10-24 a lap power-cycling g8b (eight guests)
# every 37 s had nine of another lane's preps refused at ~114 lines/s, each in
# the 3 s after the down began, after the prep's preflight had waited out the
# previous power-up on this lock; the lines were the down's (SCST command threads
# finishing, iSCSI logouts, the bridges' ports removed).  So `down` holds the same
# lock exclusive from its first unmount until every domain is off.
# LAB_POWER_DOWN_LOCK=0 powers down without it, as before: the control of that part.
POWER_LOCK=/tmp/mxfs_host_powerup.lock

say() { echo "[$(date -u +%T)] $*"; }
state() { timeout 30 $VIRSH domstate "$1" 2>/dev/null | head -1; }

expand() {  # <set> -> its domains, one per line
    local s=$1 n i
    case "$s" in
        rig:*)
            n=${s#rig:}
            [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] || { echo "lab_power: bad rig size in '$s'" >&2; return 1; }
            for ((i = 1; i <= n; i++)); do echo "test$i"; done ;;
        group:*)
            n=$(lab_group "${s#group:}") || return 1
            echo "$n" | tr ' ' '\n' ;;
        *)
            if n=$(lab_nodes "$s" 2>/dev/null); then
                echo "$n" | tr ' ' '\n'
            elif [ -n "$(state "$s")" ]; then
                echo "$s"
            else
                echo "lab_power: '$s' is neither a platform in $MXFS_LAB nor a libvirt domain" >&2
                return 1
            fi ;;
    esac
}

wait_ssh() {  # <domain>: 0 once it answers ssh with its boot finished
    local d=$1 a first lasta="" dl out last="" n=0
    first=$(lab_addr "$d")
    a=$first
    dl=$(( SECONDS + BOOT_S ))
    while [ "$SECONDS" -lt "$dl" ]; do
        # sshd answers before the boot is over; /run/nologin is there until
        # it is, and a command run before then carries pam's banner
        out=$(timeout 10 "$SSH" "$a" "test ! -e /run/nologin && echo SSH_UP" </dev/null 2>&1)
        case "$out" in *SSH_UP*) WAIT_NOTE="attempt $((n + 1)) answered at $a; the first lookup gave $first"; return 0 ;; esac
        last=$out lasta=$a n=$((n + 1))
        sleep 3
        # The address again before every attempt: a guest started a moment ago
        # has no DHCP lease yet, and lab_addr then answers with its last resort,
        # the bare lab-domain name, which the resolver does not know.  Looked up
        # once, that name went to every attempt, and the nested Proxmox guests'
        # power-up went its whole budget unanswered after they had addresses
        # (D-LAB-POWER-SSH-PROBE-NEVER-REACHES-A-BOOTED-GUEST-AND-DISCARDS-WHY).
        a=$(lab_addr "$d")
    done
    # Why no attempt answered: the first and the last attempt's addresses, and
    # the last attempt's own words (connect refused, no route, a name that does
    # not resolve).  A guest that had finished booting once went its whole
    # budget unanswered with none of this kept.
    say "$d: $n ssh attempts unanswered (the first to $first, the last to $lasta); the last said: $(printf '%s\n' "$last" | grep -v -e '^Warning: Permanently added' -e '^Unauthorized' -e '^If you' -e '^[[:space:]]*$' | tail -2 | tr '\n' ' ')"
    return 1
}

up_one() {
    local d=$1 t0=$SECONDS
    [ -n "$(state "$d")" ] || { say "$d: no such domain"; return 1; }
    # A fenced node stays down until its survivor releases it
    # (tools/rig_fence_virsh.sh): starting it here would let it rejoin in the
    # middle of the recovery its fence authorised.
    if [ "$(state "$d")" != running ] && [ -e "$FENCE_STATE/$d.inhibit" ]; then
        say "$d: fenced and inhibited ($(head -1 "$FENCE_STATE/$d.inhibit")) — not starting it; its survivor releases it"
        return 1
    fi
    if [ "$(state "$d")" != running ]; then
        timeout 60 $VIRSH start "$d" >/dev/null 2>&1 || { say "$d: did not start"; return 1; }
    fi
    WAIT_NOTE=""
    if wait_ssh "$d"; then
        say "$d: up after $(( SECONDS - t0 )) s ($WAIT_NOTE)"
    else
        say "$d: NOT UP within $BOOT_S s"
        return 1
    fi
}

down_one() {
    local d=$1 a t0=$SECONDS
    # a set named in the lab file before its last nodes are built has
    # nothing to power off there
    [ -n "$(state "$d")" ] || { say "$d: no such domain, nothing to power off"; return 0; }
    [ "$(state "$d")" = "shut off" ] && { say "$d: already off"; return 0; }
    a=$(lab_addr "$d")
    timeout 75 "$SSH" "$a" 'for m in $(grep " mxfs " /proc/mounts | cut -d" " -f2); do timeout 60 umount $m; done' </dev/null >/dev/null 2>&1
    # DRBD down before the guest's own shutdown.  The rig brings DRBD up by
    # hand (drbdadm up), so the guest's systemd orders nothing about it: at the
    # ACPI shutdown open-iscsi.service logs out the pool LUN under it while it is
    # still attached, and lvm2's shutdown scan then reads /dev/drbd0 with its
    # backing disk gone, which DRBD 8.4 answers with a NULL dereference in
    # __drbd_change_sync and a panic
    # (D-DRBD-RIG-NODE-OOPS-IN-DRBD-CHANGE-SYNC-ON-AN-LVM-READ-WHOSE-BACKING-BIO-FAILED:
    # on 2026-10-21 test1's initiator logged out of pool-04, DRBD's backing
    # target, at 04:23:47Z in the same second as its NFS client detached, and it
    # oopsed in lvm and was destroyed here at this script's 90 s bound).  So each
    # configured resource is demoted and taken down first, the MXFS on it already
    # unmounted above.  LAB_POWER_DRBD_DOWN=0 shuts down with DRBD attached, as
    # before: the control.
    if [ "${LAB_POWER_DRBD_DOWN:-1}" != 0 ]; then
        local dr
        dr=$(timeout 40 "$SSH" "$a" 'att() { grep -E "^ *[0-9]+: cs:" /proc/drbd 2>/dev/null | grep -v "cs:Unconfigured"; }
            if [ -n "$(att)" ]; then
                drbdadm secondary all >/dev/null 2>&1
                drbdadm down all >/dev/null 2>&1
                if [ -n "$(att)" ]; then echo "DRBD_DOWN_FAIL $(att | tr -s " " | tr "\n" ";")"; else echo DRBD_DOWN_OK; fi
            else
                echo DRBD_NONE
            fi' </dev/null 2>/dev/null | grep -a -E '^DRBD_(DOWN_OK|DOWN_FAIL|NONE)' | tail -1)
        case "$dr" in
            DRBD_DOWN_OK) say "$d: DRBD taken down before its shutdown" ;;
            DRBD_DOWN_FAIL*) say "$d: DRBD still attached before its shutdown: ${dr#DRBD_DOWN_FAIL }" ;;
        esac
    fi
    timeout 30 $VIRSH shutdown "$d" >/dev/null 2>&1
    while [ "$(state "$d")" != "shut off" ]; do
        if [ $(( SECONDS - t0 )) -ge $SHUTDOWN_S ]; then
            say "$d: still up after $SHUTDOWN_S s, destroying"
            timeout 60 $VIRSH destroy "$d" >/dev/null 2>&1
            break
        fi
        sleep 2
    done
    [ "$(state "$d")" = "shut off" ] || { say "$d: NOT OFF"; return 1; }
    say "$d: off after $(( SECONDS - t0 )) s"
}

state_one() {
    local d=$1 s
    s=$(state "$d")
    if [ "$s" = running ]; then
        echo "$d running $(timeout 30 $VIRSH domstats --balloon "$d" 2>/dev/null | awk -F= '/balloon.maximum=/ {m=$2} /balloon.rss=/ {r=$2} END {printf "max=%.1fG rss=%.1fG", m/1048576, r/1048576}')"
    else
        echo "$d ${s:-absent}"
    fi
}

verb=${1:-}
case "$verb" in up|down|state) shift ;; *) echo "usage: $0 up|down|state <set> [<set> ...]" >&2; exit 2 ;; esac
[ $# -ge 1 ] || { echo "usage: $0 up|down|state <set> [<set> ...]" >&2; exit 2; }

DOMS=()
for s in "$@"; do
    list=$(expand "$s") || exit 2
    for d in $list; do
        case " ${DOMS[*]:-} " in *" $d "*) ;; *) DOMS+=("$d") ;; esac
    done
done

if [ "$verb" = state ]; then
    for d in "${DOMS[@]}"; do state_one "$d"; done
    exit 0
fi

if [ "${LAB_POWER_LOCK:-1}" != 0 ] && { [ "$verb" = up ] || [ "${LAB_POWER_DOWN_LOCK:-1}" != 0 ]; }; then
    exec 9>>"$POWER_LOCK"
    t0=$SECONDS
    # The wait is another lane's power-up or down, not this one's work: it goes to
    # MXFS_LAP_WAIT_FILE when a caller bounding this run set one
    # (tests/lib/lap_wait_bound.sh), as the preflight's wait on the same lock does.
    # Unrecorded, a lap's `timeout 102 lab_power.sh up` counted it: lap bskf3 of
    # lapq_bsk1 (2026-11-05) was killed at 102 s with an empty log while other
    # lanes' laps powered their own nodes up.
    [ -n "${MXFS_LAP_WAIT_FILE:-}" ] && echo "begin $$ $(date +%s.%N) $BOOT_S host power lock ($verb)" >> "$MXFS_LAP_WAIT_FILE"
    # a down waits out at most one power-up (BOOT_S), as a power-up does
    if flock -x -w "$BOOT_S" 9; then
        say "host power lock held for $verb (waited $(( SECONDS - t0 )) s)"
    else
        say "host power lock not taken in $BOOT_S s; powering $verb without it"
    fi
    [ -n "${MXFS_LAP_WAIT_FILE:-}" ] && echo "end $$ $(date +%s.%N)" >> "$MXFS_LAP_WAIT_FILE"
fi

# every domain at once, each with its own exit code
PIDS=()
for d in "${DOMS[@]}"; do
    if [ "$verb" = up ]; then up_one "$d" & else down_one "$d" & fi
    PIDS+=($!)
done
rc=0
for i in "${!PIDS[@]}"; do
    wait "${PIDS[$i]}" || { rc=1; say "${DOMS[$i]}: $verb FAILED"; }
done
say "$verb ${#DOMS[@]} domain(s): $([ $rc = 0 ] && echo ok || echo FAILED)"
exit $rc
