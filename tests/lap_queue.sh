#!/bin/bash
# tests/lap_queue.sh — run a list of rig laps in order, detached, each under
# the bound its OWN header derives, one console per lap and one summary line
# per lap a driver reads back.
#
# WHY IT EXISTS.  The rig is serial: every lap here re-preps the fleet, and
# several destroy and reboot both domains, so two cannot overlap.  A campaign
# that has four or five unrun laps queued therefore either leaves the rig idle
# between them while a session does something else, or is driven by hand one
# call at a time.  The per-arm sweeps in this directory
# (fence_crash_cuts_sweep.sh, fence_partition_sweep.sh,
# authority_handoff_phase_sweep.sh) each solve that for ONE harness by
# hard-coding it; this is the same loop with the harness and its bound read
# from a queue file instead, so a mixed queue needs no new sweep script.
#
# THE BOUND IS NOT THIS SCRIPT'S TO CHOOSE.  Every lap in this tree derives its
# own caller bound in its header, from measured infrastructure plus the
# workload's native-XFS equivalent, and prints it there.  The queue file
# carries that number and nothing else; this script never invents one, never
# rounds one, and never retries or re-runs a lap that overran.  An overrun is
# the lap's failure and is recorded as rc=124 with whatever RESULT line the
# console holds.
#
# WAITING ON ANOTHER LANE IS NOT THE LAP'S WORK.  A lap's run.sh can wait on
# locks other lanes hold: its configuration's run lock (as long as the line's
# MXFS_CONFIG_LOCK_WAIT_S lets it), a power-up's host hold (240 s) and the LUN
# pool lock (60 s).  Each such wait is written to MXFS_LAP_WAIT_FILE, set here
# to /mxfs/evidence/lapq_<label>_<n>.waits, and the lap runs under
# lap_wait_watch (tests/lib/lap_wait_bound.sh): it ends once its wall less
# those waits passes its bound, or at a ceiling of the bound plus the waits one
# run can record.  Under a bare `timeout <bound>`, five lanes of
# 2/net/mesh/direct started together on 2026-11-04 had three laps killed at
# their 540 s bound between read-back rounds, after waiting 124-221 s for the
# configuration's run lock before their prep
# (D-LAP-QUEUE-BOUND-COUNTS-OTHER-LANES-LOCK-WAITS).  LAPQ_WAIT_BOUND=0 is that
# bare bound, the control; it still records the waits.
#
# A LAP'S VERDICT DOES NOT STOP THE QUEUE.  Each lap's own prep restores the
# fleet, so a FAIL, ABORT or VACUOUS is recorded and the next lap starts.  What
# DOES stop the queue is a lap that could not be started at all (no such file,
# not executable): that is a queue-file defect, not a measurement, and running
# the rest of the queue past it would bury it.
#
# THE QUEUE FILE.  One lap per line, blank lines and lines beginning with '#'
# ignored:
#
#     <bound-seconds> <command...>
#
# e.g.
#
#     1200 tests/admitted_write_parked_across_fence.sh s130a
#     950  tests/post_closure_renewal_at_peer.sh s130b
#     1000 tests/nonfallible_transition_stall.sh s130c
#
# The command is run from the tree root with the environment this script was
# started with, so per-lap env goes in the command itself (`SITE=data ...`).
#
# A queue that needs lab VMs takes them from the pool with one more line,
#
#     #@pool <count> [<role>] [grace=<s>] [from=<vm,...>]
#
# (see THE QUEUE'S VMS COME FROM THE POOL, below); its laps then name no node.
# from= restricts the take to the VMs listed (tests/lib/vmpool.sh vmpool_take
# --from), still of the role; without it, any VM of the role, as before.  It is
# for a queue that must not carry a placement variable: e.g. lapq_rcb7 keeps
# its pair off the NUMA-bound bench guests test11-18.
# A queue that deploys a build other than the tree's current mxfs.ko names it,
#
#     #@module <path>
#
# (see THE QUEUE'S MODULE, below); a build step's saved copy is pinned for the
# laps after it without one.
# A run of consecutive laps that keeps its cluster mounted from one lap to the
# next is an ARM, marked by a line before its first lap and one after its last:
#
#     #@arm begin <name>
#     3420 ... tests/tree_walk_stacks_lap.sh rcl4c1 < /dev/null
#     480 tests/fleet_hold_grants.sh ...
#     60 tests/fleet_set_params.sh ...
#     740 REMOUNT=1 tests/pool_volume_check.sh rcl4c1 < /dev/null
#     60 tests/fleet_set_params.sh ...
#     #@arm end
#
# (see AN ARM HOLDS THE HOST-LOAD LOCK FROM ITS FIRST LAP TO ITS LAST, below).
# <name> is [A-Za-z0-9_.-] (default: the arm's number).  Arms do not nest, an
# arm has at least one lap, every begin has its end, and a loader (a lap marked
# '# host_load_lock: self') cannot be inside one: the queue refuses the file.
# WHICH QUEUES DECLARE ARMS: every run of laps that leaves its cluster mounted
# for the next lap.  The rcl family (a tree walk, a grant hold, the switches, a
# volume check, the disarm: lapq_rcl3.queue lines 37-41 and each arm after) and
# the dpf family (a forced prep, a grant hold, the switches, a volume check, the
# disarm: lapq_dpf1.queue lines 42-46 and each arm after), and any queue built
# the same way (a prep or mounting lap followed by laps that drive the mounted
# cluster: tests/fleet_hold_grants.sh, tests/fleet_set_params.sh,
# tests/pool_volume_check.sh).  A lap that preps, runs and unmounts inside
# itself (a run.sh row, a with_host_load.sh lap) needs none.  Keep an arm to the
# laps that need the mount: a loader waits for the whole arm.
#
# THE LOG.  /mxfs/evidence/lapq_<label>.log gets
#     QUEUE START label=<l> laps=<n> [pool=<vm,...> role=<r>] <utc>
#     QUEUE lap=<n> starting bound=<s>s ceiling=<s>s cmd=[<command>] <utc>
#     QUEUE lap=<n> rc=<rc> wall=<s>s waited=<s>s <the lap's RESULT line, or none> console=<path>
#     QUEUE DONE laps=<n> pass=<n> wall=<s>s <utc>
# and, for an arm (below),
#     QUEUE arm=<name> laps=<f>-<l> asking the host-load lock shared ... summed bounds=<s>s hold=<s>s wait_cap=<s>s <utc>
#     QUEUE arm=<name> granted after <s>s <utc>   (or NOT granted: its laps are recorded rc=75 and not run)
#     QUEUE arm=<name> released (<why>) after lap <n> held=<s>s <utc>
# A lap can take at most its ceiling, so a wait for this queue to finish is
# bounded by the sum of its laps' ceilings, not of their bounds.
# LAPQ_EVIDENCE_DIR puts the log, consoles and wait files elsewhere (default
# /mxfs/evidence; tests/lap_queue_arm_selftest.sh uses a mktemp directory).
# HOSTLOAD_LOCK_LIB names the host-load lock library to source and run (default
# tests/lib/host_load_lock.sh; a staged copy can be proved before it replaces
# the live one, which every running queue's laps execute).
#
# Usage: nohup setsid tests/lap_queue.sh <label> <queue-file> \
#            > /mxfs/evidence/lapq_<label>.out 2>&1 &
set -u
LABEL=${1:?label}
QFILE=${2:?queue-file}
cd "$(dirname "$0")/.." || exit 2
[ -r "$QFILE" ] || { echo "no such queue file: $QFILE" >&2; exit 2; }
EVD=${LAPQ_EVIDENCE_DIR:-/mxfs/evidence}
LOG=$EVD/lapq_$LABEL.log
s0=$(date +%s); n=0; pass=0
HLL_LIB=${HOSTLOAD_LOCK_LIB:-tests/lib/host_load_lock.sh}
. tests/lib/lap_wait_bound.sh
. "$HLL_LIB"

# Read the whole queue first and refuse it as a whole if any entry is
# unrunnable.  Discovering that on lap 4, after three laps and an hour of rig
# time, would be a queue-file defect paid for in measurements.
LAPS=()
POOL_COUNT="" POOL_ROLE="" POOL_GRACE="" POOL_FROM="" MODULE_PIN=""
# arms: ARM_OPEN is the arm a lap read now belongs to (its number), empty outside one; per arm its name, first and last
# lap, summed bounds, and hold (summed ceilings: what its shared hold can last)
ARM_OPEN="" ARMN=0
ARM_NAME=() ARM_FIRST=() ARM_LAST=() ARM_BOUNDS=() ARM_HOLD=()
while IFS= read -r line || [ -n "$line" ]; do
    stripped=${line#"${line%%[![:space:]]*}"}
    case $stripped in
        '#@pool'*)
            read -r POOL_COUNT pool_rest <<<"${stripped#'#@pool'}"
            case $POOL_COUNT in
                ''|*[!0-9]*|0) echo "queue pool line needs a positive VM count: [$line]" >&2; exit 2 ;;
            esac
            for w in $pool_rest; do
                case $w in
                    grace=*)
                        POOL_GRACE=${w#grace=}
                        case $POOL_GRACE in
                            ''|*[!0-9]*) echo "queue pool line's grace is not a whole number of seconds: [$line]" >&2; exit 2 ;;
                        esac ;;
                    from=*)
                        POOL_FROM=${w#from=}
                        case $POOL_FROM in
                            ''|*[!A-Za-z0-9,_.-]*) echo "queue pool line's from= is not a comma list of VM names: [$line]" >&2; exit 2 ;;
                        esac ;;
                    *=*) echo "queue pool line has an unknown setting [$w]: [$line]" >&2; exit 2 ;;
                    *)
                        [ -z "$POOL_ROLE" ] || { echo "queue pool line names two roles: [$line]" >&2; exit 2; }
                        POOL_ROLE=$w ;;
                esac
            done
            continue ;;
        '#@module'*)
            read -r MODULE_PIN module_rest <<<"${stripped#'#@module'}"
            [ -n "$MODULE_PIN" ] && [ -z "$module_rest" ] || { echo "queue module line needs exactly one path: [$line]" >&2; exit 2; }
            [ -f "$MODULE_PIN" ] || { echo "queue module line names no file: [$MODULE_PIN]" >&2; exit 2; }
            # an object that lost objtool's rewrite links cleanly and panics every node that loads it
            tools/ko_jump_label_check.py "$MODULE_PIN" >&2 || { echo "queue module is a bad build (above): [$MODULE_PIN]" >&2; exit 2; }
            continue ;;
        '#@arm'*)
            read -r arm_word arm_name arm_rest <<<"${stripped#'#@arm'}"
            case $arm_word in
                begin)
                    [ -z "$ARM_OPEN" ] || { echo "queue arm line begins an arm inside arm ${ARM_NAME[$ARM_OPEN]}, which has no '#@arm end' yet: [$line]" >&2; exit 2; }
                    [ -z "$arm_rest" ] || { echo "queue arm begin line takes one name: [$line]" >&2; exit 2; }
                    ARMN=$((ARMN + 1))
                    arm_name=${arm_name:-$ARMN}
                    case $arm_name in
                        *[!A-Za-z0-9_.-]*) echo "queue arm name is not [A-Za-z0-9_.-]: [$line]" >&2; exit 2 ;;
                    esac
                    ARM_NAME[$ARMN]=$arm_name ARM_FIRST[$ARMN]=0 ARM_LAST[$ARMN]=0 ARM_BOUNDS[$ARMN]=0 ARM_HOLD[$ARMN]=0
                    ARM_OPEN=$ARMN ;;
                end)
                    [ -n "$ARM_OPEN" ] || { echo "queue arm line ends an arm none began: [$line]" >&2; exit 2; }
                    [ -z "$arm_name" ] || { echo "queue arm end line takes nothing more: [$line]" >&2; exit 2; }
                    [ "${ARM_FIRST[$ARM_OPEN]}" != 0 ] || { echo "queue arm ${ARM_NAME[$ARM_OPEN]} has no lap: [$line]" >&2; exit 2; }
                    ARM_OPEN="" ;;
                *) echo "queue arm line is '#@arm begin <name>' or '#@arm end': [$line]" >&2; exit 2 ;;
            esac
            continue ;;
        ''|'#'*) continue ;;
    esac
    case $stripped in
        *[[:space:]]*) ;;
        *) echo "queue line is a bound with no command: [$line]" >&2; exit 2 ;;
    esac
    bound=${stripped%%[[:space:]]*}
    cmd=${stripped#*[[:space:]]}
    cmd=${cmd#"${cmd%%[![:space:]]*}"}
    case $bound in
        ''|*[!0-9]*) echo "queue line has no numeric bound: [$line]" >&2; exit 2 ;;
    esac
    # the script is the first word of the command that is not VAR=value.
    # Only the leading word is tested: matched against the whole remaining
    # command, an '=' in any later argument (--knobs name=0) made every word
    # before it look like an assignment and named an argument as the script.
    # The configuration lock wait the line gives its run.sh is read from the
    # same leading assignments; a line that sets none inherits this queue's.
    lw=${MXFS_CONFIG_LOCK_WAIT_S:-0}
    script=$cmd
    while :; do
        w=${script%% *}
        case ${w%%=*} in
            "$w"|''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) break ;;
        esac
        [ "${w%%=*}" = MXFS_CONFIG_LOCK_WAIT_S ] && lw=${w#*=}
        [ "$w" = "$script" ] && break
        script=${script#* }
    done
    script=${script%% *}
    [ -x "$script" ] || { echo "queue line names a script that is not executable: [$script] from [$line]" >&2; exit 2; }
    # run.sh reads anything but a plain number as no wait (tests/lib/runlock.sh)
    case $lw in ''|*[!0-9]*) lw=0 ;; esac
    # a loader takes the host-load lock itself ('# host_load_lock: self'); the queue leaves it to it.  Any word of
    # the command that names such a script counts, so a loader started through a wrapper (tests/lib/preflight_wait.sh
    # 600 tests/rrc_fit_pick.sh ...) is not wrapped in this queue's shared hold, under which it could not go exclusive.
    # A lap that neither loads sda nor measures ('# host_load_lock: none' in its script, or HOSTLOAD_LAP=none on its
    # line) takes no lock: it runs at once beside a loader (hll_lap_mode, tests/lib/host_load_lock.sh)
    hmode=$(hll_lap_mode "$cmd")
    if [ -n "$ARM_OPEN" ]; then
        # a loader needs the lock exclusive, and the arm holds it shared for its whole span: it could never be granted
        [ "$hmode" != self ] || { echo "queue line runs a loader ('# host_load_lock: self') inside arm ${ARM_NAME[$ARM_OPEN]}, which holds the host-load lock shared until its last lap: end the arm before it: [$line]" >&2; exit 2; }
        lapi=$(( ${#LAPS[@]} + 1 ))
        [ "${ARM_FIRST[$ARM_OPEN]}" != 0 ] || ARM_FIRST[$ARM_OPEN]=$lapi
        ARM_LAST[$ARM_OPEN]=$lapi
        ARM_BOUNDS[$ARM_OPEN]=$(( ARM_BOUNDS[ARM_OPEN] + bound ))
        # the lap's ceiling (below: bound + configuration-lock wait + 240 s power-up hold + 60 s pool lock) and the 15 s
        # host census before it, + 1 s to start it
        ARM_HOLD[$ARM_OPEN]=$(( ARM_HOLD[ARM_OPEN] + bound + lw + 240 + 60 + 15 + 1 ))
    fi
    LAPS+=("$bound	$lw	$hmode	${ARM_OPEN:-0}	$cmd")
done < "$QFILE"
[ "${#LAPS[@]}" -gt 0 ] || { echo "queue file has no laps: $QFILE" >&2; exit 2; }
[ -z "$ARM_OPEN" ] || { echo "queue arm ${ARM_NAME[$ARM_OPEN]} has no '#@arm end': $QFILE" >&2; exit 2; }

# THE NODES STAY UP FOR THE QUEUE.  A group run.sh shuts its nodes off once it
# has exited and nothing holds them for tools/vm_pool.sh's grace (600 s), and
# most laps hold no VM of their own: a lap that ran past the grace after its own
# prep lost both nodes mid-lap (lapq_jmb1, 2026-11-04,
# D-LAP-QUEUE-LAP-NODES-SHUT-OFF-MID-LAP-BY-ITS-PREPS-DEFERRED-VM-RELEASE).
# run.sh's release waits for the pid named here instead, so the grace starts
# when the queue ends.  LAPQ_VMHOLD=0 leaves it unset: the control.
if [ "${LAPQ_VMHOLD:-1}" = 1 ]; then
    export MXFS_VMHOLD_PID=$$
else
    unset MXFS_VMHOLD_PID
fi

# THE QUEUE'S VMS COME FROM THE POOL.  A queue that needs lab VMs says how many,
# and of what role, in a '#@pool <count> [<role>]' line (role rig when none is
# named), and never names them: a list in the queue cannot know which VMs
# another session's runs hold.  They are taken here for the queue's whole life
# (tests/lib/vmpool.sh: each VM's node lock and hold, let go when this script
# exits), started, and handed to every lap: MXFS_POOL_NODES and MXFS_NODE_LIST
# name them and MXFS_POOL_HOLDER names this queue, so run.sh --pool runs on them
# as its group and a lap script that drives nodes itself reads MXFS_NODE_LIST.
# Once the queue has exited they are shut off after tools/vm_pool.sh's grace
# (600 s), or the line's own 'grace=<s>' ('#@pool 2 grace=0'): 0 shuts them off
# as soon as the queue exits, for a queue whose successor needs clyde with no VM
# running (a benchmark window's rows refuse to start beside any other VM, and
# give up after a few minutes of waiting).  Each run.sh a lap starts keeps its
# own release at the default grace; it finds the VMs already off and does nothing.
# LAPQ_POOL_WAIT_S: how long the take may wait for VMs other runs hold (default
# 0: refuse at once, naming each holder).  A queue the pool cannot serve runs no
# lap and still writes QUEUE DONE, so the queue chained behind it is not left
# waiting out its bound for a queue that will never run.
POOL_NOTE=""
if [ -n "$POOL_COUNT" ]; then
    . tests/lib/vmpool.sh
    # in this shell, never a subshell: the locks it takes live as long as the queue
    if ! vmpool_take "lap_queue.sh $LABEL ($QFILE)" "$POOL_COUNT" --role "${POOL_ROLE:-rig}" \
            ${POOL_FROM:+--from "$POOL_FROM"} --wait "${LAPQ_POOL_WAIT_S:-0}" >> "$LOG" 2>&1; then
        echo "QUEUE REFUSED label=$LABEL: the pool had no $POOL_COUNT VM(s) of role ${POOL_ROLE:-rig} for it (above); no lap run $(date -u +%FT%TZ)" >> "$LOG"
        echo "QUEUE DONE laps=0 pass=0 wall=$(( $(date +%s) - s0 ))s refused=pool $(date -u +%FT%TZ)" >> "$LOG"
        exit 3
    fi
    MXFS_POOL_NODES=$(IFS=,; echo "${VMPOOL_NODES[*]}")
    MXFS_NODE_LIST=$MXFS_POOL_NODES
    MXFS_POOL_HOLDER=$$
    export MXFS_POOL_NODES MXFS_NODE_LIST MXFS_POOL_HOLDER
    if ! tools/vm_pool.sh up "${VMPOOL_NODES[@]}" >> "$LOG" 2>&1; then
        echo "QUEUE REFUSED label=$LABEL: tools/vm_pool.sh up ${VMPOOL_NODES[*]} failed (above); no lap run $(date -u +%FT%TZ)" >> "$LOG"
        echo "QUEUE DONE laps=0 pass=0 wall=$(( $(date +%s) - s0 ))s refused=power $(date -u +%FT%TZ)" >> "$LOG"
        exit 3
    fi
    # never a child of this shell: it waits for this queue to exit
    ( setsid tools/vm_pool.sh release --after $$ ${POOL_GRACE:+--grace "$POOL_GRACE"} "${VMPOOL_NODES[@]}" </dev/null >/dev/null 2>&1 & )
    POOL_NOTE=" pool=$MXFS_POOL_NODES role=${POOL_ROLE:-rig}${POOL_GRACE:+ grace=$POOL_GRACE}${POOL_FROM:+ from=$POOL_FROM}"
fi
# THE QUEUE'S MODULE.  Every prep deploys run.sh's MXFS_KO, by default the tree's
# mxfs.ko, which any worker's build replaces under every other worker's running
# queue (lapq_ssv2 lap 8 loaded lapq_sgd3's 17:12:25Z build, 2026-11-08).  So a
# queue pins one file for its laps: a '#@module <path>' line, else MXFS_KO from
# this script's environment, and from the lap after a build step
# (scripts/queue_build_module.sh, whose RESULT ends 'ko=<path>', its saved copy)
# that copy.  Each lap's summary line names the pinned build (module=).
[ -n "$MODULE_PIN" ] && export MXFS_KO="$MODULE_PIN"
module_note() { [ -n "${MXFS_KO:-}" ] && echo " module=$(modinfo -F srcversion "$MXFS_KO" 2>/dev/null)@$MXFS_KO"; }
echo "QUEUE START label=$LABEL laps=${#LAPS[@]} vmhold=${MXFS_VMHOLD_PID:-off}$POOL_NOTE$(module_note) $(date -u +%FT%TZ)" >> "$LOG"
# AN ARM HOLDS THE HOST-LOAD LOCK FROM ITS FIRST LAP TO ITS LAST (tests/lib/host_load_lock.sh, ARMS).  Taken per lap,
# the lock kept a loader from starting beside a lap, but an arm's cluster stayed mounted while its next lap waited
# behind the loader, and the write storm reset the guests' iSCSI sessions under the idle mounts: lapq_cq1 lap 6's storm
# voided an arm of lapq_rcl3 and one of lapq_dpf1 on 2026-11-23 (D-HOST-LOAD-LOCK-LEAVES-MULTI-LAP-ARMS-MOUNTED-UNDER-
# ANOTHER-LANES-STORM).  So the queue takes the lock SHARED, here in its own shell, before the arm's first lap, and lets
# it go after its last; the arm's laps run under it (HOSTLOAD_LOCK_HELD=shared: run.sh and every nested taker take
# nothing) and wait for no lock.  The hold's deadline is the arm's laps' ceilings summed (ARM_HOLD); the wait for it is
# bounded like a loader's (hll_cap arm), printed on the first lap's 'starting' line as wait_cap= and added to that lap's
# ceiling, recorded in that lap's wait file (so its waited= shows it, once), and never counted by the lap's own bound:
# the lap starts after the grant.  Its console carries the arm's summed bounds and the HOSTLOAD-LOCK grant line; a
# loader waiting behind the arm names it (arm=<name>:laps<f>-<l>:bounds<s>s:hold<s>s) in its own console's 'waits' line.
# Lap verdicts do not end an arm: a lap that fails, aborts or is ended at its bound is recorded and the arm's next lap
# runs, as outside an arm.  Every way out lets the hold go:
#   - after the arm's last lap: arm_release, whatever that lap's rc;
#   - the queue exits early (an error, TERM/INT/HUP, each trapped to exit): the EXIT trap's arm_release;
#   - the queue is killed outright (SIGKILL, no trap runs): the holder process notices its caller gone within 0.2 s;
#   - and in both of the last two, a lap still running (its pid in the keep file, written by host_load_lock.sh keep)
#     keeps the hold until it ends, never past the arm's deadline, so it does not run on unlocked.
# HOSTLOAD_LOCK=0 takes no arm hold either (the control).
ARM_HELD="" ARM_FAILED="" ARM_T=0
arm_release() {  # <why>: let the arm's shared hold go, or leave it to its holder while the arm's lap still runs
    [ -n "$ARM_HELD" ] || return 0
    local a=$ARM_HELD
    ARM_HELD=""
    if [ "$1" != "its last lap" ] && hll_keep_alive "$HLL_ST.keep"; then
        echo "QUEUE arm=${ARM_NAME[$a]} left to its holder (pid $HLL_HOLDER_PID) on $1: lap $n still runs; the holder lets go when that lap ends, or at the arm's deadline $(date -u +%FT%TZ)" >> "$LOG"
        return 0
    fi
    hll_release
    echo "QUEUE arm=${ARM_NAME[$a]} released ($1) after lap $n held=$(( $(date +%s) - ARM_T ))s $(date -u +%FT%TZ)" >> "$LOG"
}
if [ "$ARMN" -gt 0 ]; then
    trap 'arm_release "the queue exiting"' EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    trap 'exit 129' HUP
fi
PRE_NAME=() PRE_MATCH=() PRE_LAP=() PRE_UNLESS=()
for entry in "${LAPS[@]}"; do
    n=$((n+1)); s=$(date +%s)
    bound=${entry%%	*}
    rest=${entry#*	}
    lw=${rest%%	*}
    rest=${rest#*	}
    hmode=${rest%%	*}
    rest=${rest#*	}
    armi=${rest%%	*}
    cmd=${rest#*	}
    con=$EVD/lapq_${LABEL}_$n.console
    wf=$EVD/lapq_${LABEL}_$n.waits
    # the waits one run can record: its configuration lock, a power-up's hold
    # (scripts/clyde_preflight.sh, 240 s), the pool lock (tools/lun_pool.sh, 60 s)
    ceiling=$(( bound + lw + 240 + 60 ))
    # THE HOST-LOAD LOCK (tests/lib/host_load_lock.sh).  Every lap holds it SHARED for its run and an injected sda
    # load holds it EXCLUSIVE, so a load never runs beside another lane's lap (lapq_hsl1's write load voided
    # lapq_gbd8w4b, lapq_pta1 and lapq_pta2 laps on 2026-11-18, D-HOST-LOAD-LAP-RUNS-BESIDE-OTHER-LANES-LAPS-WITH-NO-
    # EXCLUSION).  A lap whose script takes it itself ('# host_load_lock: self': with_host_load.sh and the other
    # loaders) is left to do so, so it never waits on this queue's own hold.  The lap's run ceiling above is its hold
    # (its deadline in the lock's records); the wait it can meet is derived from the holders and waiting loaders as
    # it starts (hll_cap with the lap's mode: a loader's cap carries the turns it can meet), recorded in the lap's wait
    # file like any other lane's lock, and added to the ceiling.  A 'none' lap takes no lock and waits for none.
    # HOSTLOAD_LOCK=0: the control, no lock.
    hlcap=0 hnote="off" armcap=0 armfirst=0 armrec=""
    if [ "${HOSTLOAD_LOCK:-1}" != 0 ]; then
        hnote=$hmode
        case $hmode in
            self) hll_init 2>/dev/null && hlcap=$(hll_cap exclusive) ;;
            shared) hll_init 2>/dev/null && hlcap=$(hll_cap shared) ;;
        esac
        # a lap of an arm waits for no lock: the arm's hold, taken before its first lap, covers it (above)
        if [ "$armi" != 0 ]; then
            hnote="arm:${ARM_NAME[$armi]}" hlcap=0
            if [ "$n" = "${ARM_FIRST[$armi]}" ]; then
                armfirst=1
                hll_init 2>/dev/null && armcap=$(hll_cap arm)
            fi
        fi
    fi
    export HOSTLOAD_LOCK_HOLD_S=$ceiling HOSTLOAD_LOCK_MAX_WAIT_S=$hlcap MXFS_LAPQ_LABEL=$LABEL MXFS_LAPQ_LAP=$n
    # a prep the host-safety preflight refuses ONLY for a busy host (another lane's heavy phase) is tried again inside
    # the power-up bound the ceiling above already carries, instead of costing the lap (tests/lib/preflight_gate.sh;
    # lapq_agt13 lost two arms of an A/B to 17-21 s refusals that cleared a minute later).  LAPQ_PREFLIGHT_BUSY_WAIT=0:
    # the control, a refusal ends the lap's run.sh as before
    [ "${LAPQ_PREFLIGHT_BUSY_WAIT:-1}" != 0 ] && export MXFS_PREFLIGHT_BUSY_WAIT=1
    ceiling=$(( ceiling + hlcap ))
    [ "${LAPQ_WAIT_BOUND:-1}" = 0 ] && ceiling=$bound
    lapcmd=(bash -c "$cmd")
    [ "$hnote" = shared ] && lapcmd=("$HLL_LIB" with shared "lapq_$LABEL lap $n" bash -c "$cmd")
    # the first lap of an arm: its ceiling and wait_cap carry the arm's wait, taken before the lap starts (above)
    echo "QUEUE lap=$n starting bound=${bound}s ceiling=$(( ceiling + armcap ))s host_load_lock=$hnote wait_cap=$(( hlcap + armcap ))s turn_div=$(hll_turn_div) cmd=[$cmd] $(date -u +%FT%TZ)" >> "$LOG"
    # The console's first line is the host's I/O pressure as the lap starts
    # (HOSTIO ..., tools/clyde_io_census.py): sda carries every lane's LUNs and
    # guest images, and a lap under a saturated host reads as a slow MXFS
    # (lapq_csd6 ran entirely under a session's 400 GB grep of /mxfs/evidence,
    # D-RIG-SESSION-RECURSIVE-READ-OF-THE-EVIDENCE-TREE-SATURATES-SDA-UNDER-LAPS).
    sudo -n timeout 15 python3 -I tools/clyde_io_census.py --brief 1 > "$con" 2>&1 ||
        echo "HOSTIO census failed rc=$?" >> "$con"
    # kill-after 0: a lap ended at its bound runs its own cleanup to the end,
    # as it did under the bare timeout.  A loader lap ('self') can have its lock wait extended after a turn
    # (tests/lib/host_load_lock.sh, WHAT A LOADER MEETS AFTER A TURN), recorded in its wait file: its hard ceiling
    # grows by that much (LAP_WAIT_EXTENDABLE, a plain shell variable, so the lap itself does not inherit it)
    LAP_WAIT_EXTENDABLE=0
    [ "$hnote" = self ] && LAP_WAIT_EXTENDABLE=1
    if [ "$armfirst" = 1 ]; then
        ARM_FAILED=""
        an=${ARM_NAME[$armi]} af=${ARM_FIRST[$armi]} al=${ARM_LAST[$armi]}
        echo "QUEUE arm=$an laps=$af-$al asking the host-load lock shared for the arm's span: summed bounds=${ARM_BOUNDS[$armi]}s hold=${ARM_HOLD[$armi]}s (its laps' ceilings) wait_cap=${armcap}s $(date -u +%FT%TZ)" >> "$LOG"
        echo "HOSTLOAD-LOCK arm $an (laps $af-$al of lapq_$LABEL) asks: summed lap bounds ${ARM_BOUNDS[$armi]} s, held at most ${ARM_HOLD[$armi]} s (the laps' ceilings), wait bound ${armcap} s $(date -u +%FT%TZ)" >> "$con"
        : > "$wf"
        ta=$(date +%s)
        # in this shell, never a subshell: the hold (HLL_* and its holder process) lives until arm_release
        if HOSTLOAD_LOCK_HOLD_S=${ARM_HOLD[$armi]} HOSTLOAD_LOCK_MAX_WAIT_S=$armcap MXFS_LAP_WAIT_FILE=$wf \
                HOSTLOAD_LOCK_ARM="$an:laps$af-$al:bounds${ARM_BOUNDS[$armi]}s:hold${ARM_HOLD[$armi]}s" \
                hll_acquire arm "lapq_$LABEL arm $an laps $af-$al" >> "$con" 2>&1; then
            ARM_HELD=$armi ARM_T=$(date +%s)
            echo "QUEUE arm=$an granted after $(( ARM_T - ta ))s $(date -u +%FT%TZ)" >> "$LOG"
        else
            ARM_FAILED=$armi
            echo "QUEUE arm=$an NOT granted after $(( $(date +%s) - ta ))s: laps $af-$al are recorded rc=75 and not run, never unlocked (lap $af's console names the holders) $(date -u +%FT%TZ)" >> "$LOG"
        fi
        # lap_wait_watch starts the lap's wait file afresh: the arm's wait is put back after the lap (charged once, here)
        armrec=$(cat "$wf" 2>/dev/null)
    fi
    # A FAILED PRECONDITION IS SHARED (D-WITH-HOST-LOAD-CHECKS-FREE-SPACE-ONLY-AFTER-THE-EXCLUSIVE-LOCK-WAIT): a lap that
    # ended 'RESULT: NOT-RUN precondition=<p> skip_match=<token>' (tests/with_host_load.sh: too little free space for
    # its scratch) names what every later lap carrying <token> in its command would meet too; those are recorded
    # not run instead of each waiting its lock out into the same refusal (lapq_ctx1 laps 2 and 3: 444 s and 764 s
    # of waiting, then exit 2).  LAPQ_SKIP_FAILED_PRECOND=0 is the control: every lap runs.
    skipby=""
    if [ "${LAPQ_SKIP_FAILED_PRECOND:-1}" != 0 ]; then
        for pi in "${!PRE_MATCH[@]}"; do
            case $cmd in
                *"${PRE_MATCH[$pi]}"*)
                    # skip_unless=<word>: a line carrying that word does not share the precondition (a LOAD=0 control
                    # with the same shape starts no load and needs no scratch)
                    [ -n "${PRE_UNLESS[$pi]}" ] && [[ " $cmd " == *" ${PRE_UNLESS[$pi]} "* ]] && continue
                    skipby=$pi; break ;;
            esac
        done
    fi
    if [ "$armi" != 0 ] && [ "$ARM_FAILED" = "$armi" ]; then
        [ "$armfirst" = 1 ] || echo "RESULT: ABORT host_load_lock: arm ${ARM_NAME[$armi]} (laps ${ARM_FIRST[$armi]}-${ARM_LAST[$armi]}) was not granted the host-load lock (lap ${ARM_FIRST[$armi]}'s console); this lap was not run" >> "$con"
        rc=75
    elif [ -n "$skipby" ]; then
        echo "RESULT: NOT-RUN precondition=${PRE_NAME[$skipby]} skipped: lap ${PRE_LAP[$skipby]} of this queue failed it (its command and this one both carry '${PRE_MATCH[$skipby]}'); this lap was not run" >> "$con"
        rc=75
    else
        # a lap of a held arm runs under the arm's hold, its pid in the holder's keep file (above)
        [ "$armi" != 0 ] && [ "$ARM_HELD" = "$armi" ] &&
            lapcmd=(env HOSTLOAD_LOCK_HELD=shared "$HLL_LIB" keep "$HLL_ST.keep" bash -c "$cmd")
        lap_wait_watch "${LAPQ_WAIT_BOUND:-1}" 0 "$bound" "$ceiling" "$wf" "${lapcmd[@]}" >> "$con" 2>&1
        rc=$?
    fi
    [ -n "$armrec" ] && printf '%s\n' "$armrec" >> "$wf"
    waited=$(lap_wait_total "$wf")
    rfull=$(grep -a '^RESULT' "$con" | tail -1)
    r=$(cut -c1-300 <<<"$rfull")
    echo "QUEUE lap=$n rc=$rc wall=$(( $(date +%s) - s ))s waited=${waited}s ${r:-no RESULT line}$(module_note) console=$con" >> "$LOG"
    [ "$rc" = 0 ] && pass=$((pass+1))
    # a precondition this lap found failed, for the laps after it (A FAILED PRECONDITION IS SHARED, above)
    if [ -z "$skipby" ] && [[ $rfull =~ ^RESULT:\ NOT-RUN\ precondition=([^ ]+)\ .*skip_match=([^ ]+) ]]; then
        PRE_NAME+=("${BASH_REMATCH[1]}") PRE_MATCH+=("${BASH_REMATCH[2]}") PRE_LAP+=("$n")
        echo "QUEUE precondition ${BASH_REMATCH[1]} failed at lap $n: later laps whose command carries '${BASH_REMATCH[2]}' are recorded not run$([ "${LAPQ_SKIP_FAILED_PRECOND:-1}" = 0 ] && echo ' (LAPQ_SKIP_FAILED_PRECOND=0: they run)') $(date -u +%FT%TZ)" >> "$LOG"
        un=""; [[ $rfull =~ \ skip_unless=([^ ]+) ]] && un=${BASH_REMATCH[1]}
        PRE_UNLESS+=("$un")
    fi
    if [ "$armi" != 0 ] && [ "$n" = "${ARM_LAST[$armi]}" ]; then
        if [ "$ARM_HELD" = "$armi" ]; then
            echo "HOSTLOAD-LOCK arm ${ARM_NAME[$armi]} released after its last lap $n (rc=$rc): held $(( $(date +%s) - ARM_T )) s $(date -u +%FT%TZ)" >> "$con"
            arm_release "its last lap"
        fi
        ARM_FAILED=""
    fi
    case $rfull in
        'RESULT: PASS build '*' ko='*)
            ko=${rfull##* ko=}; ko=${ko%% *}
            if [ -f "$ko" ]; then
                export MXFS_KO="$ko"
                echo "QUEUE module pinned for the laps after $n:$(module_note)" >> "$LOG"
            else
                echo "QUEUE module NOT pinned: lap $n named ko=$ko, which is not a file" >> "$LOG"
            fi ;;
    esac
done
echo "QUEUE DONE laps=$n pass=$pass wall=$(( $(date +%s) - s0 ))s $(date -u +%FT%TZ)" >> "$LOG"
# the queue's own run directories' large text, gzipped losslessly once its laps are over (tests/lib/queue_compress.sh;
# D-RIG-EVIDENCE-DISK-MXFS-AT-17G-FREE-NO-RETENTION-BOUND-STORM-LAPS-ABORT).  LAPQ_COMPRESS_AT_DONE=0 is the control.
# DETACHED, so this queue ends now and its VM pool and hold go to a chained queue at once: the subshell closes every
# descriptor it inherited (the pool and host-load locks are flocks on open descriptors) and 'setsid -f' forks the
# compressor off with none of them; the compressor waits 130 s, then runs as a host loader under the exclusive lock with
# a hold and timeout derived from the bytes it found, and appends its 'QUEUE COMPRESS' line to this log.
if [ "${LAPQ_COMPRESS_AT_DONE:-1}" != 0 ]; then
    (
        self=$(readlink -f -- "$0")
        for fdp in /proc/$BASHPID/fd/*; do
            fd=${fdp##*/}
            case $fd in ''|*[!0-9]*) continue ;; esac
            [ "$fd" -gt 2 ] || continue
            [ "$(readlink -- "$fdp" 2>/dev/null)" = "$self" ] && continue
            eval "exec $fd>&-" 2>/dev/null
        done
        LAPQ_EVIDENCE_DIR=$EVD LAPQ_QUEUE_START=$s0 exec setsid -f tests/lib/queue_compress.sh --after-done "$LABEL" \
            >> "$LOG" 2>&1 < /dev/null
    )
fi
