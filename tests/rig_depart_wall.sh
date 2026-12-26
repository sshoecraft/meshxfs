#!/bin/bash
# rig_depart_wall.sh — how long a clean unmount of one node takes while its
# peers stay mounted, on a prepared shared-LUN rig of two or more nodes
# (N/net/mesh/direct: `./run.sh N/net/mesh/direct --pool prep_cluster` first,
# inside the lap queue that holds the pool nodes), and what it costs the
# survivors.  The rig twin of tests/pve_depart_wall.sh.
#
# With three or more nodes the departing node's pages are re-homed over a view
# of two or more survivors, so a survivor's request can be routed to ANOTHER
# survivor, which must take the page itself; every judge of page ownership has
# to agree with the request routing for that to work (on two nodes every
# mapping agrees, so only three or more can show a judge that does not).  Each
# survivor runs the workload and is graded, and its route line counts the three
# symptoms of a judge that disagrees: a request parked because the view names
# another owner (P960-PARK-NOT-OWNER), a page ask refused because this node
# thinks the departer still owns it (P-TAUTH-HANDOFF-DEFER), and hand-offs for a
# view change (P-TAUTH-HANDOFF why=view-change, which ping-pong if a scan and
# the routing disagree).
#
# On this rig (0.85.1, 2026-09-13) such an unmount took 35-80 s, handing ~6700
# ledger pages to the survivor one at a time, while the survivor's lock
# requests to the departing master went unanswered (its superblock-cover
# worker retried an EX acquire for 32 s).  Since 0.90.111 a departure hands
# pages for at most tauth_depart_budget_ms (default 2000) and the survivor
# takes over the rest on GOODBYE.
#
# Setup (once): with both nodes mounted, node A creates NFILES files so that
# it serves ledger pages (each create records a grant at the page's master).
# Each lap: the survivor runs a create+stat loop; the departing node is
# unmounted (`umount`, timed to its return: on this rig the unmount runs the
# whole teardown before it returns); both kernel logs are read for the window;
# the departed node mounts again.  Departures alternate between the nodes.
# A lap FAILS on an unmount over UMOUNT_BUDGET or with an error, a survivor
# lock request given up on, a survivor takeover refused or missing when pages
# were left, a survivor workload error, or a survivor operation over
# SURVIVOR_OP_BUDGET_MS.
#
# Usage: tests/rig_depart_wall.sh
# Env:
#   MXFS_NODE_LIST  "A,B[,C...]", the nodes a run.sh --pool prep was run on (a
#                   lap queue's '#@pool N' hands them over); A departs first,
#                   then each node in list order, round robin, the others
#                   surviving.  There is no default: a node list of this
#                   script's own could name VMs another run holds.  With two
#                   nodes every line and file is as it was before more were
#                   allowed; with more, each survivor's fields are prefixed with
#                   its name and joined with ' | ', and its kernel log is
#                   kmsg-<lap>-survivor-<name>.txt.
#   LAPS            departures (default 4)
#   NFILES          files A creates in the setup (default 3000, ~375 pages; 0 = skip)
#   UMOUNT_BUDGET   seconds for one unmount (default 60: native XFS unmounts
#                   in about a second; the hand-off is bounded at 2 s and the
#                   teardown measured 3-16 s on the DRBD pairs)
#   SURVIVOR_OP_BUDGET_MS  slowest survivor create+stat allowed (default 15000)
#   BUDGET_MS       set tauth_depart_budget_ms on both nodes first (unset: the
#                   module's own); a small one leaves pages for the survivor's
#                   takeover, which a rig departure otherwise finishes in 2 s
#   GOODBYE_DELAY_MS  arm dbg_goodbye_rx_delay_ms on the survivor before each
#                   departure, so the retire worker's settle of the departing
#                   record lands before the GOODBYE is processed
#   SETTLED_GONE    set tauth_settled_gone on both nodes (0 = the control arm:
#                   a settled record's slot still counts in the election)
#   SEED_S          seconds for the seed's creates (default 900); a large
#                   NFILES needs it derived from the create pace
#   KEEP_SEED=1     leave the seed in place at the end instead of removing it
#                   (a forced prep that formats the volume follows)
#   REMOUNT_PARAMS  name=value[,...] integer module parameters set on the
#                   departer only, after its unmount and right before its
#                   remount (one-shot test arms), read back
#   SURVIVOR_PARAMS name=value[,...] integer test arms written on each survivor
#                   right before each departure (one-shot injectors a PARAMS
#                   setting at the start would spend on earlier traffic, e.g.
#                   dbg_rrel_stall_n=4), read back, and set back to 0 on each
#                   survivor once the departer's unmount has returned
#   SURVIVOR_HOLD_PARAMS name=value[,...] integer test arms written on each
#                   survivor with SURVIVOR_PARAMS, right before each departure,
#                   read back, and left armed THROUGH the departer's remount:
#                   set back to 0 only once the remount's result is read.  For
#                   a stand-in that must still be acting while the departed
#                   node mounts again (dbg_tauth_store_delay_ms as a slow
#                   store: SURVIVOR_PARAMS would disarm it at the unmount's
#                   return, and the survivor would then apply whatever the
#                   departure left at the rig's own store pace before the
#                   remount asks for anything)
#   TAKEOVER_SETTLE_MAX_S  at most how long the lap waits, after the unmount,
#                   for the survivors' page takeovers to go quiet before it
#                   reads the logs and remounts (default 120).  A lap that
#                   measures the remount against what the departure left
#                   behind sets it small, the same in every arm, so the
#                   remount is not held back until the survivor has finished
#   HOFF_LATE_MAX_S at most how long a lap with SURVIVOR_HOLD_PARAMS waits,
#                   after the remount's logs are read and the stand-in is off,
#                   for each survivor's page hand-off queue to go quiet (its
#                   dl_hoff_frozen_stale_n unchanged over 2 s) before the
#                   'late' counter read (default 17: a departure's ~2,047
#                   FROZENs at the 6.3 ms an activation measured without the
#                   stand-in, 12.9 s, and two 2 s samples)
#   REMOUNT_ROOT_LOAD=1  each survivor creates and removes files in the volume's
#                   root directory for the whole of each remount, so the
#                   remount's root lookup has to ask for the root inode's grant
#   DYNDBG=1        every module debug line on, on both nodes, from just before
#                   each departure until its window is read, as
#                   tests/pve_depart_wall.sh runs the physical pair: 'DLM
#                   shutting down' and P-GOODBYE-SENT (the departure's phases)
#                   are debug lines.  0 (default) leaves them off, so a lap
#                   can show what the logging itself costs a departure
#   PARAMS          name=value[,name=value...] module parameters (integers)
#                   written on both nodes before the seed, each read back; a
#                   lap's arm, e.g. PARAMS=dl_rel_pending_fifo=1,dl_relall_page_batch=0
#                   (commas, so a lap-queue line needs no quoting).  A
#                   parameter the loaded module does not have is a FAIL
# Each lap prints four lines: the release-all's phases; the unmount and the
# survivor's workload with the verdict; then the remote phase's acknowledgement
# counts (P-RELALL-ACKS), the page batch's (P-RELALL-PREREL, when it ran), what
# the departure left held (P-RELALL-WIRED, a debug line) and the ledger lines
# that would show a release gone wrong on either node (own release stale,
# release stuck, local release failed, ghost, double grant) with the survivor's
# purge of the departed node (P-TAUTH-PURGE, a debug line unless it took 1 s).
# A release stuck or failed on the departing node, or a double grant on either,
# FAILS the lap.  The fourth line, route=[...], is what dl_depart_route_around
# did: the departure's P-DEPART-ROUTE-ANNOUNCE and -SERVED and its -RELEASE-FAIL
# count, and the survivor's -RX, -DONE and -RX-STALE ('none' with the switch
# off), then dl_depart_bootstrap_skip's passes over the departer on the
# survivor and the survivor's slow acquire attempts parked on an UNOWNED page,
# and joins=[...]: the departer's P-SHUTDOWN-JOINS, each worker join's end in
# ms after 'DLM shutting down' and whether dl_shutdown_wake_workers woke them,
# and judges=[park_not_owner= handoff_defer= viewchange_handoffs=], the
# survivor's counts of the three page-ownership symptoms named at the top.
# With more than two nodes the survivor fields of that line are grouped per
# survivor in survivors=[<name>: ... | <name>: ...].  The line also carries
# asks_by=[<node id>=<asks> ...], the page asks the departer served per asking
# node (P-DEPART-ROUTE-ASK; with three or more nodes, every survivor among them
# is the exposure), and handoff_repeat_pages, the survivor pages handed for a
# view change more than once in the lap over all survivors (the ping-pong; the
# pages are kept in handoff-<lap>.pages).  It is recorded, and graded by the
# queue that runs the lap.  The fifth line,
# conn=[...], is what each connection held when it was torn down (the
# P-PEER-* lines' unread, unacknowledged and unsent bytes), whether the
# survivor processed the GOODBYE or took the departure up from the disk path
# (P163-CLEAN-DEPART), its release queue as that purge began
# (P-DEPART-PURGE-RRQ), and the departed node's releases that found no record;
# also recorded, not graded here.
# Around each remount the lap prints 'hoff_counters <when> <node>: [...]': the
# module's read-only page hand-off counters (dl_hoff_*_n: asks sent, answers
# received, FREEZE_REQs the handler was entered for and how it left each,
# FROZENs activated from a view that had moved on), counted since the module
# load, on every node just before the remount ('before-remount') and the moment
# it returns, before any stand-in is disarmed ('after-remount'), and with
# SURVIVOR_HOLD_PARAMS once more on each survivor when its hand-off queue has
# gone quiet ('late').  The differences say what each node asked, was asked and
# answered inside the remount, and what the survivor still had queued when it
# ended.  '[none]': the loaded module has no such counters.  The survivors'
# hand-off worker's ask-wait probe (P-HRX-ASK-WAIT) is on by its format for the
# remount, and each survivor's P-HOFF-* and P-HRX-ASK-WAIT lines up to the late
# read are kept in kmsg-<lap>-remount-survivor-late-<name>.txt.  Recorded, and
# graded by the queue that runs the lap.
# Evidence: /mxfs/evidence/rig_depart_wall/<UTC stamp>/
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the pool nodes this departure runs on, from a lap queue with #@pool N (tests/lap_queue.sh)}
IFS=, read -r -a NODES <<<"$NL"
N=${#NODES[@]}
[ "$N" -ge 2 ] || { echo "MXFS_NODE_LIST=[$NL] names one node; a departure needs two or more" >&2; exit 2; }
A=${NODES[0]}
B=${NODES[1]}
LAPS=${LAPS:-4}
NFILES=${NFILES:-3000}
UMOUNT_BUDGET=${UMOUNT_BUDGET:-60}
SURVIVOR_OP_BUDGET_MS=${SURVIVOR_OP_BUDGET_MS:-15000}
SEED_S=${SEED_S:-900}
KEEP_SEED=${KEEP_SEED:-0}
DYNDBG=${DYNDBG:-0}
REMOUNT_ROOT_LOAD=${REMOUNT_ROOT_LOAD:-0}
REMOUNT_PARAMS=${REMOUNT_PARAMS:-}
case $REMOUNT_PARAMS in *[!A-Za-z0-9_=,]*) echo "REMOUNT_PARAMS=[$REMOUNT_PARAMS]: name=value[,name=value...] with integer values" >&2; exit 2 ;; esac
SURVIVOR_PARAMS=${SURVIVOR_PARAMS:-}
case $SURVIVOR_PARAMS in *[!A-Za-z0-9_=,]*) echo "SURVIVOR_PARAMS=[$SURVIVOR_PARAMS]: name=value[,name=value...] with integer values" >&2; exit 2 ;; esac
SURVIVOR_HOLD_PARAMS=${SURVIVOR_HOLD_PARAMS:-}
case $SURVIVOR_HOLD_PARAMS in *[!A-Za-z0-9_=,]*) echo "SURVIVOR_HOLD_PARAMS=[$SURVIVOR_HOLD_PARAMS]: name=value[,name=value...] with integer values" >&2; exit 2 ;; esac
TAKEOVER_SETTLE_MAX_S=${TAKEOVER_SETTLE_MAX_S:-120}
case $TAKEOVER_SETTLE_MAX_S in ''|*[!0-9]*) echo "TAKEOVER_SETTLE_MAX_S=[$TAKEOVER_SETTLE_MAX_S]: seconds, an integer" >&2; exit 2 ;; esac
HOFF_LATE_MAX_S=${HOFF_LATE_MAX_S:-17}
case $HOFF_LATE_MAX_S in ''|*[!0-9]*) echo "HOFF_LATE_MAX_S=[$HOFF_LATE_MAX_S]: seconds, an integer" >&2; exit 2 ;; esac
MNT=/mnt/shared
EVID="/mxfs/evidence/rig_depart_wall/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVID" || exit 2
bad=0

on() {  # <host> <cmd> [timeout]
    timeout "${3:-60}" "$SSHP" "$1" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
mounted() { on "$1" "grep -c ' $MNT mxfs ' /proc/mounts" 20; }
# dyndbg <+p|-p>: every debug line the module's logger prints, on or off, on
# both nodes (its debug lines share the logger's two pr_debug formats)
dyndbg() {
    local h
    [ "$DYNDBG" = 1 ] || return 0
    for h in "${NODES[@]}"; do
        on "$h" "echo 'module mxfs format \"%s%pV\" $1' > /proc/dynamic_debug/control && echo DD_OK" 20 | grep -q DD_OK \
            || say "dynamic debug $1 refused on $h"
    done
}
# hold_disarm: every SURVIVOR_HOLD_PARAMS arm back to 0 on the nodes it was
# written to (HOLD_ON, set at each departure).  Also run at exit, so a lap that
# dies between a departure and its remount does not leave a stand-in armed for
# whatever the queue runs next on these nodes.
HOLD_ON=()
hold_disarm() {
    local h kv
    [ -n "$SURVIVOR_HOLD_PARAMS" ] || return 0
    for h in "${HOLD_ON[@]}"; do
        for kv in ${SURVIVOR_HOLD_PARAMS//,/ }; do
            on "$h" "echo 0 > /sys/module/mxfs/parameters/${kv%%=*}" 20 > /dev/null
        done
    done
    HOLD_ON=()
}
trap 'hold_disarm; dyndbg -p' EXIT

for h in "${NODES[@]}"; do
    [ "$(mounted "$h")" = 1 ] || { say "FAIL: $h has no mxfs mount on $MNT; prepare the rig first"; exit 1; }
done
DEV=$(on "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" { print \$1 }' /proc/mounts" 20)
[ -n "$DEV" ] || { say "FAIL: cannot read the mounted device"; exit 1; }
if [ -n "${BUDGET_MS:-}" ]; then
    for h in "${NODES[@]}"; do
        on "$h" "echo $BUDGET_MS > /sys/module/mxfs/parameters/tauth_depart_budget_ms" 20 >/dev/null
    done
fi
if [ -n "${SETTLED_GONE:-}" ]; then
    for h in "${NODES[@]}"; do
        on "$h" "echo $SETTLED_GONE > /sys/module/mxfs/parameters/tauth_settled_gone" 20 >/dev/null
    done
fi
params_set=""
p_list=${PARAMS:-}
for kv in ${p_list//,/ }; do
    k=${kv%%=*}
    v=${kv#*=}
    case $k in ''|*[!A-Za-z0-9_]*) say "FAIL: PARAMS entry [$kv] is not name=value"; exit 1 ;; esac
    case $v in ''|*[!0-9]*) say "FAIL: PARAMS entry [$kv] has no integer value"; exit 1 ;; esac
    for h in "${NODES[@]}"; do
        got=$(on "$h" "echo $v > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k" 20)
        [ "$got" = "$v" ] || { say "FAIL: $h: $k=$v read back [$got]"; exit 1; }
    done
    params_set="$params_set $k=$v"
done
builds=""
for h in "${NODES[@]}"; do builds="$builds $(on "$h" 'cat /sys/module/mxfs/srcversion' 20)"; done
others=""
[ "$N" -gt 2 ] && others=" others=${NODES[*]:2}"
say "nodes A=$A B=$B$others dev=$DEV builds:$builds budget_ms: $(on "$A" 'cat /sys/module/mxfs/parameters/tauth_depart_budget_ms' 20) relall_threads: $(on "$A" 'cat /sys/module/mxfs/parameters/dl_relall_threads' 20) dyndbg=$DYNDBG params=[${params_set# }]"

if [ "$NFILES" -gt 0 ]; then
    t=$(date +%s)
    on "$A" "mkdir -p $MNT/rdw-seed && cd $MNT/rdw-seed && for i in \$(seq 1 $NFILES); do echo x > s\$i || exit 1; done; echo SEED_OK" "$SEED_S" | grep -q SEED_OK || { say "FAIL: the seed did not complete within ${SEED_S}s"; exit 1; }
    say "seed: $NFILES files on $A in $(( $(date +%s) - t ))s"
fi

# a lap's survivor kernel log and workload directory: a two-node run keeps the
# names it always had
skm() { if [ "$N" = 2 ]; then echo "$EVID/kmsg-$tag-survivor.txt"; else echo "$EVID/kmsg-$tag-survivor-$1.txt"; fi; }
wdir() { if [ "$N" = 2 ]; then echo "$MNT/rdw-wl-$lap"; else echo "$MNT/rdw-wl-$lap-$1"; fi; }
cq() {  # <kmsg file> <tag>: the last such line's counts, 'none' if none
    local l
    l=$(grep -a "$2 node=" "$1" | tail -1 | grep -aoE 'err=-?[0-9]+ inq=[0-9]+ outq=[0-9]+ unsent=[0-9]+')
    echo "$(grep -ac "$2 node=" "$1")x[${l:-none}]"
}
hoffc() {  # <host>: the module's page hand-off counters on one line, 'none' if it has none
    local l
    l=$(on "$1" "cd /sys/module/mxfs/parameters 2>/dev/null && grep -H . dl_hoff_*_n 2>/dev/null | tr '\n' ' '" 20)
    l=${l% }
    echo "${l:-none}"
}

for lap in $(seq 1 "$LAPS"); do
    dep=${NODES[$(( (lap - 1) % N ))]}
    SURS=()
    for h in "${NODES[@]}"; do [ "$h" = "$dep" ] || SURS+=("$h"); done
    tag="lap$lap-$dep"
    for sur in "${SURS[@]}"; do
        wd=$(wdir "$sur")
        on "$sur" "rm -f /root/rdw.stop /root/rdw.log; mkdir -p $wd; nohup setsid bash -c 'd=$wd; i=0; while [ ! -e /root/rdw.stop ]; do t0=\$(date +%s%N); echo x > \$d/f\$i; stat \$d/f\$((i / 2)) > /dev/null; echo \$(( (\$(date +%s%N) - t0) / 1000000 )) \$((t0 / 1000000)); i=\$((i + 1)); done > /root/rdw.log 2>&1' > /dev/null 2>&1 < /dev/null & echo WL_STARTED" 20 | grep -q WL_STARTED \
            || say "$tag: survivor workload did not start$([ "$N" = 2 ] || echo " on $sur")"
    done
    sleep 3
    if [ -n "${GOODBYE_DELAY_MS:-}" ]; then
        for sur in "${SURS[@]}"; do
            on "$sur" "echo $GOODBYE_DELAY_MS > /sys/module/mxfs/parameters/dbg_goodbye_rx_delay_ms" 20 >/dev/null
        done
    fi
    dyndbg +p
    t_start=$(on "$dep" "date +%s" 20)
    # the one-shot arms go in last, right before the umount, and a count (a
    # name ending _n) after every other value, so the injector it starts
    # fires on the departure's traffic with its settings in place (lapq_rbx3:
    # written first and ~23 s early, four 30 s holds fired at the old 5 s on
    # workload releases and were over before the barrier began)
    if [ -n "$SURVIVOR_PARAMS" ]; then
        sp_order=()
        for kv in ${SURVIVOR_PARAMS//,/ }; do case ${kv%%=*} in *_n) ;; *) sp_order+=("$kv") ;; esac; done
        for kv in ${SURVIVOR_PARAMS//,/ }; do case ${kv%%=*} in *_n) sp_order+=("$kv") ;; esac; done
        for sur in "${SURS[@]}"; do
            for kv in "${sp_order[@]}"; do
                k=${kv%%=*} v=${kv#*=}
                got=$(on "$sur" "echo $v > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k" 20)
                [ "$got" = "$v" ] && say "$tag SURVIVOR_PARAMS $k=$v on $sur" \
                    || say "$tag SURVIVOR_PARAMS $k=$v on $sur read back [$got]"
            done
        done
    fi
    if [ -n "$SURVIVOR_HOLD_PARAMS" ]; then
        HOLD_ON=("${SURS[@]}")
        for sur in "${SURS[@]}"; do
            for kv in ${SURVIVOR_HOLD_PARAMS//,/ }; do
                k=${kv%%=*} v=${kv#*=}
                got=$(on "$sur" "echo $v > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k" 20)
                [ "$got" = "$v" ] && say "$tag SURVIVOR_HOLD_PARAMS $k=$v on $sur" \
                    || say "$tag SURVIVOR_HOLD_PARAMS $k=$v on $sur read back [$got]"
            done
        done
    fi
    out=$(on "$dep" "T0=\$(date +%s%N); timeout $UMOUNT_BUDGET umount $MNT; echo UMOUNT_RC=\$?; echo UMOUNT_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))" $((UMOUNT_BUDGET + 30)))
    urc=$(grep -ao 'UMOUNT_RC=[0-9]*' <<<"$out" | cut -d= -f2)
    ums=$(grep -ao 'UMOUNT_MS=[0-9]*' <<<"$out" | cut -d= -f2)
    if [ -n "$SURVIVOR_PARAMS" ]; then
        for sur in "${SURS[@]}"; do
            for kv in ${SURVIVOR_PARAMS//,/ }; do
                on "$sur" "echo 0 > /sys/module/mxfs/parameters/${kv%%=*}" 20 > /dev/null
            done
        done
    fi
    # the survivors take over what the departure left: wait until 3 s pass
    # with no new page made theirs (at most TAKEOVER_SETTLE_MAX_S, 120 s
    # unless the lap says otherwise)
    n_prev=-1 t2=$(date +%s)
    while [ $(( $(date +%s) - t2 )) -lt "$TAKEOVER_SETTLE_MAX_S" ]; do
        n_now=0
        for sur in "${SURS[@]}"; do
            c=$(on "$sur" "journalctl -k --since @$t_start --no-pager -o cat | grep -acE 'P-TAUTH-PAGE-MINE page=.*via=(frozen-msg|takeover|orphan-sweep)'" 30)
            case $c in ''|*[!0-9]*) c=0 ;; esac
            n_now=$(( n_now + c ))
        done
        [ "$n_now" = "$n_prev" ] && break
        n_prev=$n_now
        sleep 3
    done
    dyndbg -p
    declare -A WL=() SK=()
    for sur in "${SURS[@]}"; do
        WL[$sur]=$(on "$sur" "touch /root/rdw.stop; sleep 2; cp /root/rdw.log /root/rdw-$tag.log; awk -v ts=$t_start '/^[0-9]+ [0-9]+\$/ { n++; if (\$1 > m) { m = \$1; ms = \$2 / 1000 - ts } if (\$1 > 1000) { s++; slow = slow sprintf(\" %d@%+.1f\", \$1, \$2 / 1000 - ts) } } !/^[0-9]+ [0-9]+\$/ { e++ } END { printf \"ops=%d slowest_ms=%d at=%+.1fs over_1s=%d [%s ] errors=%d\", n, m, ms, s, slow, e }' /root/rdw.log; rm -rf $(wdir "$sur")" 300)
    done
    on "$dep" "journalctl -k --since @$t_start --no-pager -o short-unix" 60 > "$EVID/kmsg-$tag.txt"
    for sur in "${SURS[@]}"; do
        SK[$sur]=$(skm "$sur")
        on "$sur" "journalctl -k --since @$t_start --no-pager -o short-unix" 60 > "${SK[$sur]}"
    done
    depart=$(grep -a 'P-TAUTH-DEPART node=' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'pages_left=[0-9]+ workers=[0-9]+ ms=[0-9]+ pages=[0-9]+')
    left_n=$(grep -aoE '^pages_left=[0-9]+' <<<"${depart:-}" | cut -d= -f2)
    served=$(grep -a 'P-GOODBYE-SENT' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'teardown_freeze_served=[0-9]+')
    drops=$(grep -ac 'P-TEARDOWN-MSG-DROP' "$EVID/kmsg-$tag.txt")
    # where the departure's release of its grants spent its time (warning
    # lines, printed whatever DYNDBG is); the GOODBYE's phases need DYNDBG=1
    relall=$(grep -a 'P-RELALL-WALL' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'released=[0-9]+ ms=[0-9]+ local=[0-9]+ threads=[0-9]+')
    phases=$(grep -a 'P-RELALL-PHASES' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'remote=[0-9]+ remote_ms=[0-9]+ remote_max_ms=[0-9]+ local=[0-9]+ local_ms=[0-9]+ part_ms_min=[0-9]+ part_ms_max=[0-9]+ local_max_ms=[0-9]+')
    unacked=$(grep -a 'P-TAUTH-RELEASE-WAIT unacked=' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'unacked=[0-9]+')
    gbye=$(grep -a 'P-GOODBYE-SENT' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'since_shutdown_ms=[0-9]+ relall_end_ms=[0-9]+ handoff_ms=[0-9]+')
    acks=$(grep -a 'P-RELALL-ACKS' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'fifo=[0-9]+ remote=[0-9]+ lockwait_us=[0-9]+ send_us=[0-9]+ ack_searches=[0-9]+ ack_steps=[0-9]+ ack_steps_max=[0-9]+ pending_now=[0-9]+ pending_max=[0-9]+')
    prerel=$(grep -a 'P-RELALL-PREREL' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'pages=[0-9]+ commits=[0-9]+ ops=[0-9]+ applied=[0-9]+ stale=[0-9]+ refused=[0-9]+ promoted=[0-9]+ threads=[0-9]+ ms=[0-9]+ part_ms_max=[0-9]+ commit_max_ms=[0-9]+ walk_left=[0-9]+( stores=[0-9]+)?')
    wired=$(grep -a 'P-RELALL-WIRED' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'released=-?[0-9]+ ack_rc=-?[0-9]+ held_after=[0-9]+')
    led=$(awk '/P-TAUTH-OWN-REL-STALE/ {a++} /P-TAUTH-RELEASE-STUCK/ {b++} /P-TAUTH-LOCAL-RELEASE-FAIL/ {c++} /P-TAUTH-GHOST/ {d++} /P-TAUTH-DOUBLE-GRANT/ {e++} END {printf "own_rel_stale=%d release_stuck=%d local_release_fail=%d ghost=%d double_grant=%d", a, b, c, d, e}' "$EVID/kmsg-$tag.txt")
    verdict=PASS
    [ "${urc:-1}" = 0 ] && [ "${ums:-0}" -le $((UMOUNT_BUDGET * 1000)) ] || { verdict=FAIL; bad=1; }
    grep -q 'release_stuck=0 local_release_fail=0 ghost=[0-9]* double_grant=0' <<<"$led" || { verdict=FAIL; bad=1; }
    # each survivor: its takeover, lock failures, ledger, purge and workload
    # (graded), and its route, judge and connection fields (kept for the lines
    # below)
    tkline="" notboot=0 lockfail=0 p36=0 tk_all="" wl_all="" sled_all="" purge_all=""
    declare -A RT=() JG=() CN=()
    for sur in "${SURS[@]}"; do
        sk=${SK[$sur]}
        wl=${WL[$sur]}
        tk=$(grep -a 'P-TAUTH-TAKEOVER departed=' "$sk" | tail -1 | grep -aoE 'pages_prepared=[0-9]+|total_ms=[0-9]+' | tr '\n' ' ')
        tkline="$tkline$tk"
        nb=$(grep -ac 'P-TAUTH-TAKEOVER-NOTBOOT' "$sk")
        lf=$(grep -acE 'lock request failed after [0-9]+ retries|P-ACQ-LADDER-END' "$sk")
        pr=$(grep -ac 'P36-RETRY' "$sk")
        notboot=$(( notboot + nb )); lockfail=$(( lockfail + lf )); p36=$(( p36 + pr ))
        sled=$(awk '/P-TAUTH-GHOST/ {d++} /P-TAUTH-DOUBLE-GRANT/ {e++} END {printf "ghost=%d double_grant=%d", d, e}' "$sk")
        purge=$(grep -a 'P-TAUTH-PURGE node=' "$sk" | grep -aoE 'node=[0-9]+ slot=-?[0-9]+ cleared=-?[0-9]+' | tr '\n' ' ')
        slow=$(grep -aoE 'slowest_ms=[0-9]+' <<<"$wl" | cut -d= -f2)
        grep -q 'double_grant=0' <<<"$sled" || { verdict=FAIL; bad=1; }
        grep -q 'errors=0' <<<"$wl" || { verdict=FAIL; bad=1; }
        [ "${slow:-0}" -le "$SURVIVOR_OP_BUDGET_MS" ] || { verdict=FAIL; bad=1; }
        # dl_depart_route_around: this survivor's take of the announcement
        rrx=$(grep -a 'P-DEPART-ROUTE-RX node=' "$sk" | tail -1 | grep -aoE 'new=[0-9]+ woken=[0-9]+ leaving_here=[0-9]+')
        rdone=$(grep -a 'P-DEPART-ROUTE-DONE' "$sk" | tail -1 | grep -aoE 'rx=[0-9]+ woken=[0-9]+ unsent=[0-9]+')
        rstale=$(grep -ac 'P-DEPART-ROUTE-RX-STALE' "$sk")
        # dl_depart_bootstrap_skip: the survivor's election passing over the
        # announced departer (a rate-limited warning), and the survivor's acquire
        # attempts of 250 ms or more that parked on an UNOWNED page (P-ACQ-ATTEMPT-SLOW
        # site=8 no bootstrap node to ask, site=9 the bootstrap node asked; debug
        # lines, rate-limited, so DYNDBG=1 and a count that is a lower bound)
        bskip=$(grep -ac 'P-BOOTSTRAP-SKIP-DEPARTING' "$sk")
        upark8=$(grep -a 'P-ACQ-ATTEMPT-SLOW' "$sk" | grep -ac ' site=8 ')
        upark9=$(grep -a 'P-ACQ-ATTEMPT-SLOW' "$sk" | grep -ac ' site=9 ')
        RT[$sur]="survivor_rx=[${rrx:-none}] survivor_done=[${rdone:-none}] survivor_rx_stale=$rstale"
        RT[$sur.b]="bootstrap_skip=$bskip survivor_unowned_slow=[noroute=$upark8 asked=$upark9]"
        # the page-ownership judges against the request routing (the header says why)
        JG[$sur]="judges=[park_not_owner=$(grep -ac 'P960-PARK-NOT-OWNER' "$sk") handoff_defer=$(grep -ac 'P-TAUTH-HANDOFF-DEFER' "$sk") viewchange_handoffs=$(grep -a 'P-TAUTH-HANDOFF page=' "$sk" | grep -ac 'why=view-change')]"
        prrq=$(grep -a 'P-DEPART-PURGE-RRQ' "$sk" | grep -aoE 'why=[^ ]+ queued=[0-9]+ from_node=[0-9]+ busy=[0-9]+' | tr '\n' ' ')
        CN[$sur]="send_teardown=$(cq "$sk" P-PEER-SEND-TEARDOWN) rx_disconnect=$(cq "$sk" P-PEER-RX-DISCONNECT) goodbye_rx=$(grep -ac 'P-GOODBYE-RX' "$sk") clean_depart=$(grep -acE 'P163-CLEAN-DEPART slot=' "$sk") purge_rrq=[${prrq% }] release_no_record=$(grep -ac 'no GRANTED entry found' "$sk")"
        if [ "$N" = 2 ]; then
            tk_all=${tk:-none} wl_all=$wl sled_all=$sled purge_all=${purge% }
        else
            p=""
            [ -n "$wl_all" ] && p=" | "
            tk_all="$tk_all$p$sur: ${tk:-none}"
            wl_all="$wl_all$p$sur: $wl"
            sled_all="$sled_all$p$sur: $sled"
            purge_all="$purge_all$p$sur: ${purge% }"
        fi
    done
    [ "$lockfail" = 0 ] && [ "$notboot" = 0 ] || { verdict=FAIL; bad=1; }
    [ "${left_n:-0}" -gt 0 ] && [ -z "$tkline" ] && { verdict=FAIL; bad=1; }
    say "$tag relall=[${relall:-none}] phases=[${phases:-none}] release_wait=[${unacked:-none}] goodbye=[${gbye:-none}]"
    say "$tag umount_rc=${urc:-?} umount_ms=${ums:-?} ${depart:-no P-TAUTH-DEPART line} survivor_takeover=[$tk_all] notboot=$notboot survivor_lock_failures=$lockfail survivor_p36_retries=$p36 ${served:-teardown_freeze_served=n/a} teardown_drops=$drops survivor_workload: $wl_all -> $verdict"
    say "$tag acks=[${acks:-none}] prerel=[${prerel:-none}] wired=[${wired:-none}] ledger=[$led] survivor_ledger=[$sled_all] survivor_purge=[$purge_all]"
    # dl_depart_route_around: the departure's announcement and the page asks it
    # served, and each survivor's take of the announcement, bootstrap passes and
    # judges (above); recorded, not graded here: a queue's own rules grade them
    rann=$(grep -a 'P-DEPART-ROUTE-ANNOUNCE' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'peers=-?[0-9]+ since_shutdown_ms=[0-9]+')
    rsrv=$(grep -a 'P-DEPART-ROUTE-SERVED' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'asks=[0-9]+ released=[0-9]+ release_fail=[0-9]+ ask_max_ms=[0-9]+ since_announce_ms=[0-9]+')
    rrelf=$(grep -ac 'P-DEPART-ROUTE-RELEASE-FAIL' "$EVID/kmsg-$tag.txt")
    # the page asks the departer served, per asking node id (P-DEPART-ROUTE-ASK):
    # with three or more nodes, every survivor appearing here is the exposure,
    # each having taken pages of the departer for requests routed to it
    asks_by=$(grep -aoE 'P-DEPART-ROUTE-ASK page=[0-9]+ asker=[0-9]+' "$EVID/kmsg-$tag.txt" | sed -E 's/.*asker=//' | sort | uniq -c | awk '{ printf "%s%s=%s", (NR > 1 ? " " : ""), $2, $1 }')
    # a survivor page handed for a view change more than once in the lap, over
    # all survivors' logs: the ping-pong of a hand-off scan that disagrees with
    # the request routing (one hop after the view change is the re-home)
    for sur in "${SURS[@]}"; do
        grep -a 'P-TAUTH-HANDOFF page=' "${SK[$sur]}" | grep -a 'why=view-change' | grep -aoE 'page=[0-9]+'
    done > "$EVID/handoff-$tag.pages"
    hrep=$(sort "$EVID/handoff-$tag.pages" | uniq -d | wc -l)
    # dl_shutdown_wake_workers: the departer's worker joins ahead of its
    # announcement, each join's end in ms after 'DLM shutting down'
    # (P-SHUTDOWN-JOINS, an info line; 'none' on a module without it)
    rjoin=$(grep -a 'P-SHUTDOWN-JOINS' "$EVID/kmsg-$tag.txt" | tail -1 | grep -aoE 'wake=-?[0-9]+ withdrawn=[0-9]+ withdraw=[0-9]+ tcpdeath=[0-9]+ handoff=[0-9]+ pr=[0-9]+ settle=[0-9]+ retire=[0-9]+ depart=[0-9]+ inspect=[0-9]+ join=[0-9]+ caw=[0-9]+')
    if [ "$N" = 2 ]; then
        sur=${SURS[0]}
        say "$tag route=[announce=[${rann:-none}] served=[${rsrv:-none}] release_fail_lines=$rrelf ${RT[$sur]}] ${RT[$sur.b]} joins=[${rjoin:-none}] ${JG[$sur]} asks_by=[${asks_by:-none}] handoff_repeat_pages=$hrep"
    else
        sv=""
        for sur in "${SURS[@]}"; do
            [ -n "$sv" ] && sv="$sv | "
            sv="$sv$sur: ${RT[$sur]} ${RT[$sur.b]} ${JG[$sur]}"
        done
        say "$tag route=[announce=[${rann:-none}] served=[${rsrv:-none}] release_fail_lines=$rrelf asks_by=[${asks_by:-none}]] survivors=[$sv] handoff_repeat_pages=$hrep joins=[${rjoin:-none}]"
    fi
    # what each connection held when it was torn down (P-PEER-SEND-TEARDOWN,
    # -RX-DISCONNECT, -STOP-SHUT, -STOP-CLOSE: bytes unread, unacknowledged and
    # unsent), whether each survivor processed the GOODBYE, what its release
    # queue still held as the departure's purge began (P-DEPART-PURGE-RRQ), and
    # the departed node's releases that found no record (a debug line):
    # recorded, graded by the queue that runs the lap
    dconn="send_teardown=$(cq "$EVID/kmsg-$tag.txt" P-PEER-SEND-TEARDOWN) rx_disconnect=$(cq "$EVID/kmsg-$tag.txt" P-PEER-RX-DISCONNECT) stop_shut=$(cq "$EVID/kmsg-$tag.txt" P-PEER-STOP-SHUT) stop_close=$(cq "$EVID/kmsg-$tag.txt" P-PEER-STOP-CLOSE)"
    sv=""
    for sur in "${SURS[@]}"; do
        if [ "$N" = 2 ]; then sv=" | survivor: ${CN[$sur]}"; else sv="$sv | survivor $sur: ${CN[$sur]}"; fi
    done
    say "$tag conn=[departer: $dconn$sv]"
    t1=$(date +%s)
    # the barrier's clock is a probe (dynamic debug): on, by its format only,
    # for the remount, whatever DYNDBG is
    on "$dep" "echo 'module mxfs format \"P-BARRIER-CLOCK\" +p' > /proc/dynamic_debug/control" 20 >/dev/null
    # REMOUNT_ROOT_LOAD=1: each survivor creates and removes files in the
    # volume's root directory for the remount's whole length, so it holds the
    # root inode's grant while the remount comes up and the remount's root
    # lookup has to ask for it (the natural failure's shape: the survivor held
    # AG 0 and the root when the remount's lookup came).  Without load the root
    # lookup met no wait, and its deadline was never tested (lapq_dmr2's
    # control laps mounted at 25.6-26.3 s).
    if [ "$REMOUNT_ROOT_LOAD" = 1 ]; then
        for sur in "${SURS[@]}"; do
            on "$sur" "rm -f /root/rdw.rootstop; nohup bash -c 'i=0; while [ ! -e /root/rdw.rootstop ]; do i=\$((i+1)); echo x > $MNT/rdw-root-\$i && rm -f $MNT/rdw-root-\$i; done' >/dev/null 2>&1 & echo ROOTLOAD_STARTED" 20 | grep -q ROOTLOAD_STARTED || say "$tag root load did not start on $sur"
        done
    fi
    # REMOUNT_PARAMS=name=value[,...]: integer module parameters set on the
    # departer only, after its unmount and just before its remount (one-shot test
    # arms that a PARAMS setting at the start could spend on an earlier acquire,
    # or arm on the survivor too), read back
    if [ -n "$REMOUNT_PARAMS" ]; then
        for kv in ${REMOUNT_PARAMS//,/ }; do
            k=${kv%%=*} v=${kv#*=}
            got=$(on "$dep" "echo $v > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k" 20 | tail -1)
            [ "$got" = "$v" ] || say "$tag REMOUNT_PARAMS $k=$v on $dep read back [$got]"
        done
    fi
    # the survivors' hand-off worker names an ask it dequeued a second or more
    # late (a probe, on by its format only, as the barrier's clock above), and
    # every node's hand-off counters are read just before the remount
    for sur in "${SURS[@]}"; do
        on "$sur" "echo 'module mxfs format \"P-HRX-ASK-WAIT\" +p' > /proc/dynamic_debug/control" 20 >/dev/null
    done
    for h in "$dep" "${SURS[@]}"; do
        say "$tag hoff_counters before-remount $h: [$(hoffc "$h")]"
    done
    t_mount=$(on "$dep" "date +%s.%N" 20)
    mrc=$(on "$dep" "T0=\$(date +%s%N); mount -t mxfs $DEV $MNT; echo MOUNT_RC=\$? MOUNT_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))" 300 | grep -ao 'MOUNT_RC=[0-9]* MOUNT_MS=[0-9]*')
    # the same counters the moment the remount returns, the survivors first and
    # before any stand-in is disarmed: once it is off a survivor works through
    # whatever it still had queued within seconds
    for h in "${SURS[@]}" "$dep"; do
        say "$tag hoff_counters after-remount $h: [$(hoffc "$h")]"
    done
    if [ -n "$SURVIVOR_HOLD_PARAMS" ]; then
        # how armed each stand-in still was when the remount's result came
        # back, then off
        for sur in "${SURS[@]}"; do
            for kv in ${SURVIVOR_HOLD_PARAMS//,/ }; do
                say "$tag SURVIVOR_HOLD_PARAMS ${kv%%=*} on $sur at the remount's end: [$(on "$sur" "cat /sys/module/mxfs/parameters/${kv%%=*}" 20)] (armed ${kv#*=})"
            done
        done
        hold_disarm
    fi
    say "$tag remount began at ${t_mount:-unread} ($dep's clock), $(( $(date +%s) - t2 ))s after the unmount returned"
    if [ "$REMOUNT_ROOT_LOAD" = 1 ]; then
        for sur in "${SURS[@]}"; do
            on "$sur" "touch /root/rdw.rootstop; sleep 1; rm -f $MNT/rdw-root-*; echo ok" 30 >/dev/null
        done
    fi
    on "$dep" "echo 'module mxfs format \"P-BARRIER-CLOCK\" -p' > /proc/dynamic_debug/control" 20 >/dev/null
    # The remount's own kernel lines, on both nodes, read whatever its outcome:
    # the departure's window above ends before the mount, so a remount that
    # failed left nothing readable (D-DEPARTED-NODE-DID-NOT-MOUNT-AGAIN-AFTER-A-
    # CLEAN-UNMOUNT-CAUSE-UNREAD, lapq_sgd7 line 2).  Printed: the admission
    # barrier's clock, the admission holds, the root lookup's deadline and the
    # acquire deadlines, and the survivor's take of the joiner.
    on "$dep" "journalctl -k --since @$((t1 - 1)) --no-pager -o short-unix" 60 > "$EVID/kmsg-$tag-remount-$dep.txt"
    for sur in "${SURS[@]}"; do
        on "$sur" "journalctl -k --since @$((t1 - 1)) --no-pager -o short-unix" 60 > "$EVID/kmsg-$tag-remount-survivor-$sur.txt"
    done
    # With a stand-in held through the remount, a survivor's hand-off worker can
    # still hold what the departure and the remount queued on it when the logs
    # above are read.  Wait (bounded, HOFF_LATE_MAX_S) until its count of
    # FROZENs activated from a view that had moved on stops rising, then read
    # the counters once more and keep its hand-off lines up to then: asks that
    # were queued behind that work are dequeued, and counted, only now.
    if [ -n "$SURVIVOR_HOLD_PARAMS" ]; then
        t_late=$(date +%s) s_prev=unread s_now=unread late_quiet=0
        while [ $(( $(date +%s) - t_late )) -lt "$HOFF_LATE_MAX_S" ]; do
            s_now=""
            for sur in "${SURS[@]}"; do
                s_now="$s_now $(on "$sur" "cat /sys/module/mxfs/parameters/dl_hoff_frozen_stale_n 2>/dev/null" 20)"
            done
            [ "$s_now" = "$s_prev" ] && { late_quiet=1; break; }
            s_prev=$s_now
            sleep 2
        done
        for sur in "${SURS[@]}"; do
            say "$tag hoff_counters late $sur: [$(hoffc "$sur")] ($(( $(date +%s) - t_late ))s after the remount's logs were read, quiet=$late_quiet last frozen_stale sample [${s_now# }])"
            on "$sur" "journalctl -k --since @$((t1 - 1)) --no-pager -o short-unix | grep -a 'P-HOFF-\|P-HRX-ASK-WAIT\|P-GOODBYE-DRAIN' | cut -c1-600" 60 > "$EVID/kmsg-$tag-remount-survivor-late-$sur.txt"
        done
    fi
    for sur in "${SURS[@]}"; do
        on "$sur" "echo 'module mxfs format \"P-HRX-ASK-WAIT\" -p' > /proc/dynamic_debug/control" 20 >/dev/null
    done
    rk="$EVID/kmsg-$tag-remount-$dep.txt"
    rbar=$(grep -a 'P-BARRIER-CLOCK' "$rk" | tail -1 | grep -aoE 'result=[a-z_-]+ wait_ms=[0-9]+ bound_ms=[0-9]+ overrun_ms=[0-9]+ rounds=[0-9]+ last_round_ms=[0-9]+ total_ms=[0-9]+')
    radm=$(grep -aoE 'P-OBL-ADMIT-[A-Z]+ [^-]*' "$rk" | sed 's/ *$//' | sort | uniq -c | awk '{ $1 = $1 "x"; print }' | tr '\n' ';')
    rroot=$(grep -a 'P-MOUNT-ROOT-DEADLINE' "$rk" | tail -1 | grep -aoE 'rc=-?[0-9]+ deadline_ms=[0-9]+ since_mount_ms=[0-9]+')
    racq=$(grep -ac 'P-ACQ-DEADLINE\|P-LKRETRY-DEADLINE' "$rk")
    say "$tag remount=[${mrc:-no MOUNT_RC} barrier=[${rbar:-none}] admit_holds=[${radm:-none}] root_deadline=[${rroot:-none}] acq_deadline_lines=$racq]"
    case $mrc in MOUNT_RC=0\ *) ;; *) say "FAIL: $dep did not mount again"; bad=1; break ;; esac
    say "$tag $dep mounted again after $(( $(date +%s) - t1 ))s"
done
[ "$NFILES" -gt 0 ] && [ "$KEEP_SEED" != 1 ] && on "$A" "rm -rf $MNT/rdw-seed" 900 >/dev/null
[ "$bad" = 0 ] && say "RESULT: PASS" || say "RESULT: FAIL"
exit "$bad"
