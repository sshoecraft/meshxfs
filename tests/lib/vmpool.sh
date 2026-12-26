#!/bin/bash
# vmpool.sh — the lab's VMs as a pool that runs take from.  Sourced by tools/vm_pool.sh (the CLI)
# and by every driver that needs lab VMs (harness/row.sh); defines functions only.
#
# A run never names its VMs: it asks for how many, and of what role, and gets VMs nobody holds.
# A fixed node list in a script cannot know which VMs another session's runs hold, so two drivers
# with their own lists either collide on a VM or wait on each other's while the rest of the 32
# stand idle.  The pool knows both, from the locks every run holds.
#
# THE POOL is every libvirt domain on this host that the lab file names (tools/mxfs_lab.sh: rig
# groups, platform sets, roles, fixed addresses).  Any other domain is not the lab's.
#
# IN USE.  A lab VM is in use while any of these flock(2) locks is held (all released by the
# holder's exit, so a crash leaves nothing behind):
#   /tmp/mxfs_node.<vm>.lock    run.sh's node lock (tests/lib/runlock.sh), and every VM taken here
#   /tmp/mxfs_vmhold.<vm>.lock  a hold that outlives one run.sh (vmhold_take: a driver that runs
#                               several), and every VM taken here, held exclusive
#   /tmp/mxfs_run.lock held EXCLUSIVE: a whole-rig run, which may use any rig node (test*), so
#                               every one of them is in use
#
# ROLES.  A `role <name>=<vm>,<vm>,...` line in the lab file names the VMs fit for one kind of run:
#   bench   guests set up as benchmark nodes: root disk off the drive under test, memory bound to
#           one NUMA node (harness/pin.sh, harness/vmxml/).  A VM-track benchmark or integrity row
#           (harness/row.sh) takes only these.
# A platform set (a `nodes` or `pair` line) is also a role of its own name.  Without --role every
# pool VM qualifies.
#
#   vmpool_take <what> <count> [--role <r>] [--from <vm,...>] [--wait <s>]
#       Takes <count> pool VMs nobody holds, of role <r> when given and among <vm,...> when given
#       (in the role's or the list's order), for the CALLER'S lifetime: each VM's node lock and its
#       hold, both exclusive.  All or nothing: short of <count>, it lets go of what it took and
#       returns 1, naming each candidate's holder; with --wait it tries again every 10 s for up to
#       <s> seconds first.  On success VMPOOL_NODES holds the VMs, in order.
#       Call it in the caller's own shell, never in $(...) or a pipeline: a subshell's locks die
#       with the subshell.
#   vmpool_take <what> <count> --wait <s> --gather [...]
#       The same, except that each VM taken is KEPT across the 10 s retries, and the take adds VMs
#       as other runs let go of them until it has <count>; short of <count> after <s> seconds it
#       lets go of all of them.  WHY: an all-or-nothing take of most of the pool (a 32-node run)
#       never succeeds while other lanes cycle small takes, because at no 10 s poll are all 32 free
#       at once (lapq_r32a, 2026-11-07, could not have run beside four 2-node lanes).  One gatherer
#       at a time ($VMPOOL_LOCKDIR/mxfs_vmpool_gather.lock, waited for within <s>): two gatherers
#       each holding part of what both need would wait on each other until both time out.
#       VMPOOL_GATHER=1 in the environment is the same as --gather on the next take.
#       While a gather is in progress its candidates are RESERVED: another take skips them, as if
#       held, until the gather completes or gives up (both release the gather lock).  Without the
#       reservation the gather still starved: lapq_r32c held 28 of 32 for 40 minutes while each
#       pair that freed went to a queue chained behind the one that ended, which took it within
#       the gather's 10 s poll (2026-11-08, 16:48Z and 17:11Z).  The candidate list is in
#       $VMPOOL_LOCKDIR/mxfs_vmpool_gather.want, rewritten each poll.
#   vmpool_give            let go of every VM this shell took (exit does the same)
#   vmpool_hold_down <what> <vm>...
#       For a shutdown (tools/vm_pool.sh idle and release): holds each VM's hold exclusive for the
#       caller's lifetime and sets VMPOOL_DOWN to those it holds, skipping any a run holds.  Held,
#       a VM being shut off is in use to the pool: without it a take saw an unheld VM mid-shutdown
#       as free, took it, and the VM powered off under the taker's first lap (defect session,
#       2026-11-06, a 0-second release grace).
#   vmpool_free [--role <r>] [--from <vm,...>]   the candidates nobody holds right now, one a line
#   vmpool_role <r>        the role's VMs, one a line
#   vmpool_vms             every pool VM, one a line
#   vmpool_holder <vm>     what holds it, or nothing
#   vmpool_state <vm>      its libvirt state
#
# VMPOOL_VIRSH: the virsh command (default `virsh -c qemu:///system`; tools/vm_pool.sh runs it
# under sudo).  VMPOOL_LOCKDIR: where the lock files live (default /tmp, where run.sh and
# runlock.sh keep theirs; tests/vmpool_selftest.sh points it at a directory of its own).

VMPOOL_VIRSH="${VMPOOL_VIRSH:-virsh -c qemu:///system}"
VMPOOL_LOCKDIR="${VMPOOL_LOCKDIR:-/tmp}"
VMPOOL_LAB="${MXFS_LAB:-$(getent passwd "${SUDO_USER:-$(id -un)}" | cut -d: -f6)/.config/mxfslab/lab}"
VMPOOL_NODES=()
VMPOOL_FDS=()

vmpool_named() {  # every VM name the lab file mentions, once each, in file order
    awk '$1=="group" || $1=="nodes" || $1=="pair" || $1=="addr" || $1=="role" {
             for (i = 2; i <= NF; i++) { n = index($i, "="); if (!n) continue
                 if ($1 == "addr") print substr($i, 1, n - 1)
                 else { s = substr($i, n + 1); gsub(",", "\n", s); print s } } }' "$VMPOOL_LAB" | awk 'NF && !seen[$0]++'
}

vmpool_vms() {  # every libvirt domain the lab file names
    local doms
    doms=$(timeout 30 $VMPOOL_VIRSH list --all --name 2>/dev/null | awk 'NF')
    [ -n "$doms" ] || { echo "vmpool: libvirt listed no domains" >&2; return 1; }
    vmpool_named | grep -Fx -f <(printf '%s\n' "$doms")
}

vmpool_role() {  # <role> -> its VMs, one a line, in the lab file's order
    # A `role` line, else the platform set of that name (`nodes`, then `pair`): a platform's
    # verification set is a role too, and copying it into a role line would let the two drift.
    local m k
    for k in role nodes pair; do
        m=$(awk -v k="$k" -v r="$1" '$1==k { for (i = 2; i <= NF; i++) { n = index($i, "=");
                if (n && substr($i, 1, n - 1) == r) { print substr($i, n + 1); found = 1 } } }
                END { exit(found ? 0 : 1) }' "$VMPOOL_LAB") && break
    done
    [ -n "$m" ] || { echo "vmpool: no 'role $1=' (nor a nodes/pair set $1) in $VMPOOL_LAB" >&2; return 1; }
    tr ',' '\n' <<<"$m" | awk 'NF && !seen[$0]++'
}

vmpool_lock_held() {  # <file> <shared|exclusive> -> 0 iff another holder blocks <mode> on it
    local file=$1 flag=-x fd
    [ "$2" = shared ] && flag=-s
    [ -e "$file" ] || return 1
    exec {fd}<"$file" || return 1
    if flock -n $flag "$fd"; then exec {fd}<&-; return 1; fi
    exec {fd}<&-
    return 0
}

vmpool_holder() {  # <vm> -> what holds it, or nothing
    local v=$1
    vmpool_lock_held "$VMPOOL_LOCKDIR/mxfs_node.$v.lock" exclusive && { echo "run: $(head -1 "$VMPOOL_LOCKDIR/mxfs_node.$v.lock")"; return; }
    vmpool_lock_held "$VMPOOL_LOCKDIR/mxfs_vmhold.$v.lock" exclusive && { echo "hold: $(tail -1 "$VMPOOL_LOCKDIR/mxfs_vmhold.$v.lock")"; return; }
    case $v in test*) vmpool_lock_held "$VMPOOL_LOCKDIR/mxfs_run.lock" shared && { echo "whole-rig run: $(head -1 "$VMPOOL_LOCKDIR/mxfs_run.lock")"; return; } ;; esac
}

vmpool_state() { timeout 20 $VMPOOL_VIRSH domstate "$1" 2>/dev/null | head -1; }

vmpool_candidates() {  # <role or ""> <vm,... or ""> -> the pool VMs that qualify, in order
    local role=$1 from=$2 base pool
    pool=$(vmpool_vms) || return 1
    if [ -n "$role" ]; then base=$(vmpool_role "$role") || return 1; else base=$pool; fi
    [ -n "$from" ] && base=$(grep -Fx -f <(tr ',' '\n' <<<"$from") <<<"$base")
    grep -Fx -f <(printf '%s\n' "$pool") <<<"$base"
}

vmpool_free() {  # [--role <r>] [--from <vm,...>] -> the candidates nobody holds
    local role="" from="" v
    while [ $# -gt 0 ]; do
        case $1 in --role) role=$2; shift 2 ;; --from) from=$2; shift 2 ;;
            *) echo "vmpool_free: unknown argument $1" >&2; return 2 ;; esac
    done
    for v in $(vmpool_candidates "$role" "$from"); do
        [ -z "$(vmpool_holder "$v")" ] && echo "$v"
    done
    return 0
}

vmpool_take() {  # <what> <count> [--role <r>] [--from <vm,...>] [--wait <s>] [--gather]
    local what=$1 count=$2 role="" from="" wait_s=0 gather=0 gfd="" t0 v fd hfd cands h last_note=0
    shift 2 || { echo "vmpool_take: usage: vmpool_take <what> <count> [--role r] [--from vms] [--wait s] [--gather]" >&2; return 2; }
    while [ $# -gt 0 ]; do
        case $1 in --role) role=$2; shift 2 ;; --from) from=$2; shift 2 ;; --wait) wait_s=$2; shift 2 ;;
            --gather) gather=1; shift ;;
            *) echo "vmpool_take: unknown argument $1" >&2; return 2 ;; esac
    done
    # VMPOOL_GATHER=1 in the environment asks the same of the first take a driver makes
    # (tests/lap_queue.sh: VMPOOL_GATHER=1 LAPQ_POOL_WAIT_S=<s> nohup setsid tests/lap_queue.sh ...),
    # so a running driver need not be edited to pass --gather: bash reads a running script by
    # byte offset, and lines inserted into it shift what every live copy reads next.  Unset once
    # used, so nothing the driver starts inherits it.
    if [ "${VMPOOL_GATHER:-0}" = 1 ]; then gather=1; unset VMPOOL_GATHER; fi
    case $count in ''|*[!0-9]*|0) echo "vmpool_take: count '$count' is not a positive number" >&2; return 2 ;; esac
    case $wait_s in ''|*[!0-9]*) echo "vmpool_take: --wait '$wait_s' is not seconds" >&2; return 2 ;; esac
    t0=$(date +%s)
    local fds=() nodes=()
    if [ "$gather" = 1 ]; then
        exec {gfd}>>"$VMPOOL_LOCKDIR/mxfs_vmpool_gather.lock" || return 2
        if ! flock -w "$wait_s" -x "$gfd"; then
            echo "VMPOOL_SHORT $what: another gather held $VMPOOL_LOCKDIR/mxfs_vmpool_gather.lock for ${wait_s}s: $(tail -1 "$VMPOOL_LOCKDIR/mxfs_vmpool_gather.lock")"
            exec {gfd}>&-
            return 1
        fi
        echo "$$ $(date -u +%FT%TZ) $what ($count)" >> "$VMPOOL_LOCKDIR/mxfs_vmpool_gather.lock"
        echo "VMPOOL_GATHER $what: gathering $count${role:+ of role $role} for up to ${wait_s}s $(date -u +%FT%TZ)"
    fi
    local reserved=""
    while :; do
        cands=$(vmpool_candidates "$role" "$from") || { for fd in "${fds[@]}"; do exec {fd}>&-; done; [ -n "$gfd" ] && exec {gfd}>&-; return 2; }
        if [ "$gather" = 1 ]; then
            printf '%s\n' $cands > "$VMPOOL_LOCKDIR/mxfs_vmpool_gather.want"
        else
            fds=(); nodes=()
            # a gather in progress reserves its candidates (see --gather)
            reserved=""
            vmpool_lock_held "$VMPOOL_LOCKDIR/mxfs_vmpool_gather.lock" shared \
                && reserved=$(cat "$VMPOOL_LOCKDIR/mxfs_vmpool_gather.want" 2>/dev/null)
        fi
        for v in $cands; do
            [ "${#nodes[@]}" -ge "$count" ] && break
            [ -n "$reserved" ] && grep -qFx "$v" <<<"$reserved" && continue
            [ -z "$(vmpool_holder "$v")" ] || continue
            # The checks above only read; these takes decide: another taker that read the same
            # VM free loses its flock here and moves on to the next.
            exec {fd}>>"$VMPOOL_LOCKDIR/mxfs_node.$v.lock" || continue
            if ! flock -n -x "$fd"; then exec {fd}>&-; continue; fi
            exec {hfd}>>"$VMPOOL_LOCKDIR/mxfs_vmhold.$v.lock" || { exec {fd}>&-; continue; }
            if ! flock -n -x "$hfd"; then exec {hfd}>&-; exec {fd}>&-; continue; fi
            : > "$VMPOOL_LOCKDIR/mxfs_node.$v.lock"
            echo "$$ $(date -u +%FT%TZ) $what" >> "$VMPOOL_LOCKDIR/mxfs_node.$v.lock"
            echo "$$ $(date -u +%FT%TZ) $what" >> "$VMPOOL_LOCKDIR/mxfs_vmhold.$v.lock"
            fds+=("$fd" "$hfd"); nodes+=("$v")
        done
        if [ "${#nodes[@]}" -ge "$count" ]; then
            if [ "$gather" = 1 ]; then
                # in the candidates' order, as a single take hands them out
                local ordered=()
                for v in $cands; do printf '%s\n' "${nodes[@]}" | grep -qFx "$v" && ordered+=("$v"); done
                nodes=("${ordered[@]}")
                exec {gfd}>&-
            fi
            VMPOOL_NODES=("${nodes[@]}")
            VMPOOL_FDS+=("${fds[@]}")
            h=""; [ "$gather" = 1 ] && h=" gathered in $(( $(date +%s) - t0 ))s"
            echo "VMPOOL_TAKEN $what: ${nodes[*]}${role:+ (role $role)}$h"
            return 0
        fi
        if [ "$gather" = 1 ] && [ $(( $(date +%s) - last_note )) -ge 300 ]; then
            echo "VMPOOL_GATHER $what: holding ${#nodes[@]} of $count after $(( $(date +%s) - t0 ))s $(date -u +%FT%TZ)"
            last_note=$(date +%s)
        fi
        if [ $(( $(date +%s) - t0 )) -ge "$wait_s" ]; then
            for fd in "${fds[@]}"; do exec {fd}>&-; done
            [ -n "$gfd" ] && exec {gfd}>&-
            h=free; [ "$gather" = 1 ] && h=gathered
            echo "VMPOOL_SHORT $what: $count needed${role:+ of role $role}${from:+ among $from}, ${#nodes[@]} $h of: $(echo $cands)"
            for v in $cands; do h=$(vmpool_holder "$v"); [ -n "$h" ] && echo "  $v held by $h"; done
            return 1
        fi
        [ "$gather" = 1 ] || for fd in "${fds[@]}"; do exec {fd}>&-; done
        h=$(( wait_s - ($(date +%s) - t0) )); [ "$h" -gt 10 ] && h=10; [ "$h" -lt 1 ] && h=1
        sleep "$h"
    done
}

vmpool_hold_down() {  # <what> <vm>... -> VMPOOL_DOWN: the VMs now held for their shutdown
    local what=$1 v fd; shift
    VMPOOL_DOWN=()
    for v in "$@"; do
        # The hold first, then the node lock checked: a taker takes the node lock first and then
        # the hold, so whichever of us gets the hold second lets go and the VM has one owner.
        exec {fd}>>"$VMPOOL_LOCKDIR/mxfs_vmhold.$v.lock" || continue
        if ! flock -n -x "$fd"; then exec {fd}>&-; continue; fi
        if vmpool_lock_held "$VMPOOL_LOCKDIR/mxfs_node.$v.lock" exclusive; then exec {fd}>&-; continue; fi
        echo "$$ $(date -u +%FT%TZ) $what" >> "$VMPOOL_LOCKDIR/mxfs_vmhold.$v.lock"
        VMPOOL_FDS+=("$fd"); VMPOOL_DOWN+=("$v")
    done
}

vmpool_give() {  # let go of every VM this shell took
    local fd
    for fd in "${VMPOOL_FDS[@]}"; do exec {fd}>&-; done
    VMPOOL_FDS=(); VMPOOL_NODES=()
}
