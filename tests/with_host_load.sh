#!/bin/bash
# host_load_lock: self
# tests/with_host_load.sh <label> <command...> -- run one command (a lap) with clyde's sda saturated by a host-side
# load during its workload, and say whether the load reached saturation.
#
# WHY.  Several records were measured only on a host that other lanes happened to load (hostload 157 and the like):
# D-2CAWMPATH-CHK-CLEAN-UMOUNT-STUCK-60S-IN-CAW-RELEASE-ALL-ON-A-FUA-READ's unmounts took 124 s while every slot
# command took ~0.25-0.3 s.  A control/fix pair needs that condition on purpose and the same in both arms.  The default
# load is the one tests/fourkn_merge_disk_load_ab.sh uses (LOAD=1): fio --readonly, O_DIRECT, sequential 1 MiB at QD16
# on a pool LUN image that tools/lun_pool.sh reports free, with iostat -x of sda at 1 s beside it.  LOAD=0 runs the
# same with no fio (the quiet arm, same accounting).
#
# HOSTLOAD_RW=write makes the load a host-side WRITE instead: fio O_DIRECT sequential 1 MiB writes at QD16 to a
# scratch file of its own on the same filesystem as the pool images (/mxfs/hostload_scratch/write.img, 8 GiB, made by
# fio on first use and kept), never to a pool LUN another lane could take (lapq_hsl1: the noino soak slowed ~800x, no
# beat past 4 s, no op past 30 s; sda aqu-sz mean 42.7).
#
# HOSTLOAD_SHAPE=<jobs>:<iodepth>:<bs_kib>:<rw>[:<rate_mib>] (overrides HOSTLOAD_RW) is the contention arm of
# tests/net_partition_minority_lap.sh with its parameters and its host-safety conditions, taken as they are; its fitted
# shape 32:1024:1024:write:450 is the write storm lapq_bwk4's laps put on sda on 2026-11-18 (sar: 470-494 MB/s writes,
# 100% util, aqu-sz ~64, await 50-60 ms), under which the noino_reclaim soak's beats took 2-4 s and its file operations
# stalled 30-56 s (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR).  fio O_DIRECT on a scratch
# file in /mxfs/contention, each job a 16 GiB region 4 GiB after the last, so the file reaches (jobs-1)*4+16 GiB (140 GiB
# for 32 jobs), removed at the end.  Refused unless mxfs-clyde-guard.service is active, no .rig_halt is present, and
# /mxfs keeps that extent + the preflight floor + 20 GiB free.  The load runs under tests/lib/contention_guard.sh, the
# leader of its own session, which stops it (and removes a shape's scratch) if this script dies by any signal, SIGKILL
# included; HOSTLOAD_LOAD_GUARD=0 starts the load bare, as before (the control).  A watchdog ends the
# load at once when more than 80 tasks are blocked on I/O (procs_blocked) for 5 s in a row and prints
# HOSTLOAD-WATCHDOG-STOP.  Every start and stop goes to /mxfs/evidence/contention.log, as that lap's do.
#
# THE LOCK.  A loaded run holds the host-wide load lock (tests/lib/host_load_lock.sh) EXCLUSIVE from before the
# wrapped command starts (before its prep) to its end, so no other lane's lap runs beside the load and the load waits
# for theirs; it is taken once, exclusive from the start, never shared and then upgraded (an upgrade behind other
# readers can wait forever).  LOAD=0 holds it SHARED, as any lap does.  tests/lap_queue.sh sees the '# host_load_lock:
# self' line above and leaves the lock to this script instead of holding it around the lap.  HOSTLOAD_LOCK=0 is the
# control: no lock, as before.  The `clyde-sda` ccdirector lease is still taken by the worker (one load at a time).
#
# THE LOAD STARTS AFTER THE LAP'S PREP.  The wrapped lap's own prep preflights the host (scripts/clyde_preflight.sh),
# which correctly refuses a saturated host: lapq_hsl2's loaded laps, whose load this script started before the lap,
# ended 'RESULT: INVALID prep failed (rc=3)' after 27 s.  So with LOAD=1 this script exports HOSTLOAD_START_MARK (a path
# in its evidence dir) and starts the load only when that file appears; the wrapped lap touches it once its prep is
# done and its workload is about to start (tests/noino_reclaim_lap.sh does, just before its soak).  A lap that never
# touches it gets no load, and the summary says 'load never started', which a grader reads as not exposed.  The load
# stops when the wrapped command ends.  sda_sat and aqu-sz are reported over the load's own seconds.
#
# Prints: 'HOSTLOAD label=<l> load started <utc> epoch=<s>' when the marker appears, and after the command
# 'HOSTLOAD label=<l> load=<0|1> rc=<command rc> wall=<s> sda_sat=<n>/<m>' (samples at or above 90% util over the
# load's seconds; the whole run for LOAD=0), the aqu-sz line, and, when load=1 and at least half the samples are
# saturated, 'LOAD-SAW-SATURATION'.  Exits with the command's own status (75 when the lock was not granted: the
# command did not run).  The iostat and fio outputs go to /mxfs/evidence/hostload_<label>_<stamp>/ (HOSTLOAD_OUT_DIR
# overrides the parent directory).
# HOSTLOAD_DRYRUN=1 (tests/host_load_lock_selftest.sh only): everything as above except that no fio and no iostat
# start; the load is a 'sleep' stand-in, announced as DRYRUN, so the lock and the marker can be tested off the rig.
# Bounds: the command's own (the caller's queue line bounds the whole); fio's runtime is capped at 7200 s and is
# stopped with the command.  The load starts nothing on the nodes.
set -u
LABEL=${1:?usage: LOAD=0|1 tests/with_host_load.sh <label> <command...>}
shift
[ "$#" -gt 0 ] || { echo "usage: LOAD=0|1 tests/with_host_load.sh <label> <command...>"; exit 2; }
LOAD=${LOAD:-1}
REPO=$(cd "$(dirname "$0")/.." && pwd)
DRY=${HOSTLOAD_DRYRUN:-0}

# THE SPACE A SHAPED LOAD NEEDS, tested BEFORE the lock is asked for and again once it is granted
# (D-WITH-HOST-LOAD-CHECKS-FREE-SPACE-ONLY-AFTER-THE-EXCLUSIVE-LOCK-WAIT: the only test came after the exclusive lock,
# so lapq_ctx1's laps waited 444 s and 764 s for it and then exited 2 in two seconds with no RESULT line, and the
# queue started the next loaded lap into the same refusal).  A refusal prints 'RESULT: NOT-RUN precondition=
# hostload_space ... skip_match=HOSTLOAD_SHAPE=': tests/lap_queue.sh records the lap not run and skips the later laps
# of its queue that carry a shape.  First, scratch files a killed run left (D-RIG-EVIDENCE-DISK-MXFS-AT-17G-FREE-NO-
# RETENTION-BOUND-STORM-LAPS-ABORT: lapq_cq1's f3 left 140 GiB in /mxfs/contention when its run was killed with its
# process tree and its setsid'd fio wrote on) are removed once their writer is proven gone (tests/lib/
# contention_scratch.sh contention_reap: the pid the name carries is gone and nothing holds the file open, or only an
# unguarded fio, which is stopped first).  The space needed is the scratch file's real extent, (jobs-1)*4+16 GiB
# (contention_extent_g: 140 GiB for the 32-job storm), plus the preflight floor, plus 20 GiB.  The test before the
# lock request credits back what running loads' scratch occupies now (contention_live_scratch_g): this run waits for
# their exclusive hold to end, and their files go with it; the test after the grant credits nothing.  The refusal names
# this run's own shape (skip_match=HOSTLOAD_SHAPE=<shape>), so only laps of the same shape are skipped, and
# skip_unless=LOAD=0, so a no-load control line carrying the same shape still runs.
# HOSTLOAD_SPACE_EARLY=0 (the check after the grant only) and HOSTLOAD_REAP_SCRATCH=0 (nothing removed) are the controls.
. "$REPO/tests/lib/contention_scratch.sh"
hostload_extent_g() { contention_extent_g "${HOSTLOAD_SHAPE%%:*}"; }
hostload_space_need() { echo $(( $(hostload_extent_g) + ${MXFS_PREFLIGHT_MIN_FREE_GB:-10} + 20 )); }
hostload_space_ok() {  # <when> [credit_g]: 0 enough free for the shaped load's scratch; else the refusal and its RESULT
    local free_g need credit=${2:-0}
    free_g=$(df -BG --output=avail /mxfs | tail -1 | tr -dc '0-9')
    need=$(hostload_space_need)
    [ $(( ${free_g:-0} + credit )) -ge "$need" ] && return 0
    echo "HOSTLOAD label=$LABEL ABORT: /mxfs has ${free_g}G free (+${credit}G of running loads' scratch), too little for the $(hostload_extent_g)G scratch ($1)"
    echo "RESULT: NOT-RUN precondition=hostload_space free=${free_g}G credit=${credit}G need=${need}G when=$1 label=$LABEL skip_match=HOSTLOAD_SHAPE=$HOSTLOAD_SHAPE skip_unless=LOAD=0"
    return 1
}
if [ "$LOAD" = 1 ] && [ -n "${HOSTLOAD_SHAPE:-}" ] && [ "$DRY" != 1 ] && [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    contention_reap "hostload_$LABEL" /mxfs/evidence/contention.log
    if [ "${HOSTLOAD_SPACE_EARLY:-1}" != 0 ]; then
        hostload_space_ok "before the host-load lock was asked for" "$(contention_live_scratch_g)" || exit 2
    fi
fi

# the lock first: the rest of this script, the lap included, runs under it
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    mode=shared
    [ "$LOAD" = 1 ] && mode=exclusive
    exec "$REPO/tests/lib/host_load_lock.sh" with "$mode" \
        "with_host_load $LABEL load=$LOAD${MXFS_LAPQ_LABEL:+ lapq_$MXFS_LAPQ_LABEL lap ${MXFS_LAPQ_LAP:-?}}" "$0" "$LABEL" "$@"
fi

OUT=${HOSTLOAD_OUT_DIR:-/mxfs/evidence}/hostload_${LABEL}_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"
CLOG=/mxfs/evidence/contention.log
[ "$DRY" = 1 ] && CLOG=$OUT/contention.log
FIOPID=""; IOSPID=""; WDPID=""; STARTPID=""; CFILE=""
# proc_field <pid> <n>: field n of /proc/<pid>/stat (4 = parent, 22 = start time), parsed past the comm's ')'; empty if
# the process is gone
proc_field() {
    local s n=$2
    s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
    s=${s##*) }
    set -- $s                  # $1 is now field 3 (the state)
    shift $(( n - 3 )) 2>/dev/null || return 0
    echo "${1:-}"
}
stop_load() {
    # the starter only while it is still this script's child (once reaped its pid may be another process's)
    [ -n "$STARTPID" ] && [ "$(proc_field "$STARTPID" 4)" = "$$" ] && kill "$STARTPID" 2>/dev/null
    # the load is its own session (setsid; a shape's numjobs children): end the group, then its scratch file
    if [ -s "$OUT/load.pid" ]; then
        FIOPID=$(cat "$OUT/load.pid")
        # the group only: a lone 'kill <pid>' fallback, once the group is gone, could reach a reused pid
        kill -TERM -- "-$FIOPID" 2>/dev/null
    fi
    # the watchdog only while it is the process recorded (pid and start time): it exits with the load and is reaped
    if [ -s "$OUT/watchdog.pid" ]; then
        read -r wdp wdst < "$OUT/watchdog.pid"
        [ -n "${wdst:-}" ] && [ "$(proc_field "$wdp" 22)" = "$wdst" ] && kill "$wdp" 2>/dev/null
    fi
    [ -n "$IOSPID" ] && kill "$IOSPID" 2>/dev/null
    if [ -n "$CFILE" ] && [ -s "$OUT/load.pid" ]; then
        sleep 2
        rm -f -- "$CFILE"
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) STOP label=hostload_$LABEL pid=$FIOPID file_removed=$([ -e "$CFILE" ] && echo NO || echo yes)" >> "$CLOG"
    fi
    [ -s "$OUT/load.pid" ] && date +%s > "$OUT/load_stop.txt"
    rm -f "$OUT/load.pid" "$OUT/watchdog.pid"
    STARTPID=""; IOSPID=""
}
trap stop_load EXIT
# a signal ends the script through its EXIT trap, so the scratch file goes with it (bash runs the trap once the
# foreground lap returns).  A SIGKILL cannot run it: then the load's guard (tests/lib/contention_guard.sh) stops fio and
# removes the file within a second or so, and the next shaped run reaps whatever an unguarded load left (above).
# HOSTLOAD_REAP_SCRATCH=0 leaves the signals as before (the control).
[ "${HOSTLOAD_REAP_SCRATCH:-1}" != 0 ] && { trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP; }
[ "$DRY" = 1 ] || { iostat -x -y -t 1 sda > "$OUT/iostat_sda.txt" 2>&1 & IOSPID=$!; }
date +%s > "$OUT/iostat_start.txt"

RW=${HOSTLOAD_RW:-read}
case $RW in read|write) ;; *) echo "HOSTLOAD label=$LABEL ABORT: HOSTLOAD_RW=$RW (read|write)"; exit 2 ;; esac
SHAPE=${HOSTLOAD_SHAPE:-}
case $SHAPE in ''|[0-9]*:[0-9]*:[0-9]*:*) ;; *) echo "HOSTLOAD label=$LABEL ABORT: HOSTLOAD_SHAPE=$SHAPE (<jobs>:<iodepth>:<bs_kib>:<rw>[:<rate_mib>])"; exit 2 ;; esac

# The load's command line, decided (and every refusal made) before the lap starts; started later, on the marker.
LOADCMD=()
if [ "$LOAD" = 1 ] && [ -n "$SHAPE" ]; then
    IFS=: read -r cj cq cb crw crate <<<"$SHAPE"
    RW="shape_${cj}x${cq}_${cb}k_${crw}${crate:+_${crate}m}"
    if [ "$DRY" != 1 ]; then
        systemctl is-active --quiet mxfs-clyde-guard.service || { echo "HOSTLOAD label=$LABEL ABORT: mxfs-clyde-guard.service is not active"; exit 2; }
        [ ! -e "$REPO/.rig_halt" ] || { echo "HOSTLOAD label=$LABEL ABORT: .rig_halt present"; exit 2; }
        # a run that died while this one waited for the lock may have left its scratch: reap again, then test exactly
        contention_reap "hostload_$LABEL" "$CLOG"
        hostload_space_ok "after the host-load lock was granted" || exit 2
        mkdir -p /mxfs/contention || { echo "HOSTLOAD label=$LABEL ABORT: no /mxfs/contention"; exit 2; }
    fi
    CFILE=/mxfs/contention/hostload_${LABEL}_$$.dat
    cratearg=()
    [ -n "${crate:-}" ] && cratearg=(--rate="${crate}m")
    LOADCMD=(fio --name=hostload --filename="$CFILE" --size=16G --numjobs="$cj" --offset_increment=4G --rw="$crw"
             --bs="${cb}k" --iodepth="$cq" --ioengine=libaio --direct=1 --time_based "${cratearg[@]}" --runtime=7200
             --group_reporting --output="$OUT/fio_load.txt")
    DESC="fio shape $SHAPE (jobs:iodepth:bs_kib:rw:rate) O_DIRECT on $CFILE ($(contention_extent_g "$cj") GiB scratch)"
elif [ "$LOAD" = 1 ] && [ "$RW" = write ]; then
    [ "$DRY" = 1 ] || mkdir -p /mxfs/hostload_scratch
    LOADCMD=(fio --name=load --filename=/mxfs/hostload_scratch/write.img --size=8G --rw=write --direct=1 --bs=1M
             --iodepth=16 --ioengine=libaio --time_based --runtime=7200 --output="$OUT/fio_load.txt")
    DESC="fio O_DIRECT sequential WRITE 1 MiB QD16 on /mxfs/hostload_scratch/write.img (8 GiB scratch)"
elif [ "$LOAD" = 1 ]; then
    if [ "$DRY" = 1 ]; then
        img=/dev/null
    else
        lun=$(timeout 20 "$REPO/tools/lun_pool.sh" status | awk '$5 == "free" {print $1; exit}')
        img=/home/steve/disks/pool/$lun.img
        [ -n "$lun" ] && [ -f "$img" ] || { echo "HOSTLOAD label=$LABEL ABORT: no free pool LUN image to read ($lun)"; exit 2; }
    fi
    LOADCMD=(fio --name=load --filename="$img" --readonly --rw=read --direct=1 --bs=1M --iodepth=16 --ioengine=libaio
             --time_based --runtime=7200 --output="$OUT/fio_load.txt")
    DESC="fio --readonly O_DIRECT sequential 1 MiB QD16 on $img"
fi
[ "$DRY" = 1 ] && [ "${#LOADCMD[@]}" -gt 0 ] && { DESC="DRYRUN (no fio) stand-in for: $DESC"; LOADCMD=(sleep 7200); }

if [ "$LOAD" = 1 ]; then
    export HOSTLOAD_START_MARK=$OUT/start.mark
    echo "HOSTLOAD label=$LABEL load=1 armed: $DESC; starts when the lap touches HOSTLOAD_START_MARK=$HOSTLOAD_START_MARK"
    # the starter: waits for the marker, then starts the load (and a shape's watchdog) in a session of its own
    (
        until [ -e "$HOSTLOAD_START_MARK" ]; do sleep 0.2; done
        if [ "${HOSTLOAD_LOAD_GUARD:-1}" != 0 ]; then
            # the guard leads the load's session and outlives a kill of this script's tree; it removes only a shape's
            # own scratch ('-' otherwise: a pool LUN image or the kept write.img is never removed)
            nohup setsid "$REPO/tests/lib/contention_guard.sh" "$$" "${CFILE:--}" "$CLOG" "hostload_$LABEL" "${LOADCMD[@]}" \
                < /dev/null > /dev/null 2>&1 &
        else
            nohup setsid "${LOADCMD[@]}" < /dev/null > /dev/null 2>&1 &
        fi
        lp=$!
        echo "$lp" > "$OUT/load.pid"
        date +%s > "$OUT/load_start.txt"
        echo "HOSTLOAD label=$LABEL load started $(date -u +%FT%TZ) epoch=$(date +%s.%N) pid=$lp"
        if [ -n "$SHAPE" ]; then
            echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) START label=hostload_$LABEL contention=$SHAPE pid=$lp file=$CFILE size=$(contention_extent_g "$cj")G guard=${HOSTLOAD_LOAD_GUARD:-1}" >> "$CLOG"
            ( n=0; while kill -0 "$lp" 2>/dev/null; do
                  b=$(awk '/^procs_blocked/ {print $2}' /proc/stat)
                  if [ "${b:-0}" -gt 80 ]; then n=$((n + 1)); else n=0; fi
                  if [ "$n" -ge 5 ]; then
                      kill -TERM -- "-$lp" 2>/dev/null
                      echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) WATCHDOG-STOP label=hostload_$LABEL procs_blocked=$b for 5 s" >> "$CLOG"
                      echo "HOSTLOAD-WATCHDOG-STOP procs_blocked=$b" > "$OUT/watchdog.txt"
                      break
                  fi
                  sleep 1
              done ) > /dev/null 2>&1 &
            echo "$! $(proc_field $! 22)" > "$OUT/watchdog.pid"
        fi
        sleep 3
        kill -0 "$lp" 2>/dev/null || echo "HOSTLOAD label=$LABEL ABORT: the load's fio is not running 3 s after its start"
    ) &
    STARTPID=$!
fi
# A loaded arm is a variant: run.sh records MXFS_TEST_ENV (tests/lib/run_variant.sh) and the board never grades a
# release from it, so a FAIL under the injected load cannot turn a release row red and a PASS under it cannot stand
# in for a default run (D-HARNESS-HOST-LOAD-AND-PATH-FLAP-ARMS-BOARD-AS-PLAIN-DEFAULT-RUNS).  run.sh hands
# MXFS_TEST_ENV to every row as NAME=value assignments, so the term is one assignment with no spaces that no row
# reads.  LOAD=0 (no fio) stays a plain run.
[ "$LOAD" = 1 ] && export MXFS_TEST_ENV="${MXFS_TEST_ENV:+$MXFS_TEST_ENV }MXFS_INJECT_HOST_LOAD=${RW}_1M_qd16_odirect"
t0=$(date +%s)
"$@"
rc=$?
wall=$(( $(date +%s) - t0 ))
started=0
[ -s "$OUT/load_start.txt" ] && started=1
stop_load
trap - EXIT
[ "$LOAD" = 1 ] && [ "$started" = 0 ] && echo "HOSTLOAD label=$LABEL load never started: the wrapped command never touched HOSTLOAD_START_MARK (not exposed)"
# the samples graded: the load's own seconds (from its start to its stop), or the whole run with no load
n_sec=0; n_sat=0
if [ -s "$OUT/iostat_sda.txt" ]; then
    io_t=$(cat "$OUT/iostat_start.txt")
    first=1; last=999999
    if [ "$started" = 1 ]; then
        first=$(( $(cat "$OUT/load_start.txt") - io_t + 1 ))
        last=$(( $(cat "$OUT/load_stop.txt" 2>/dev/null || date +%s) - io_t ))
    fi
    grep -E '^sda |Device' "$OUT/iostat_sda.txt" | awk -v f="$first" -v l="$last" '/Device/ {print; next} {n++; if (n >= f && n <= l) print}' > "$OUT/iostat_graded.txt"
    n_sec=$(grep -cE '^sda ' "$OUT/iostat_graded.txt")
    n_sat=$(awk '$1 == "sda" && $NF + 0 >= 90 {n++} END {print n + 0}' "$OUT/iostat_graded.txt")
fi
if [ "$LOAD" = 1 ] && [ "$started" = 0 ]; then n_sec=0; n_sat=0; fi
echo "HOSTLOAD label=$LABEL load=$LOAD rc=$rc wall=${wall}s sda_sat=$n_sat/$n_sec out=$OUT"
[ -s "$OUT/watchdog.txt" ] && cat "$OUT/watchdog.txt"
# the queue depth the drive carried (iostat's aqu-sz column), beside util
[ -s "$OUT/iostat_graded.txt" ] && awk '$1 == "sda" {for (i = 1; i <= NF; i++) if (h[i] == "aqu-sz") {s += $i; n++; if ($i > m) m = $i}}
     /Device/ {for (i = 1; i <= NF; i++) h[i] = $i}
     END {if (n) printf "HOSTLOAD label='"$LABEL"' sda_aqu_sz mean=%.1f max=%.1f samples=%d\n", s / n, m, n}' "$OUT/iostat_graded.txt"
[ "$LOAD" = 1 ] && [ "$n_sec" -gt 0 ] && [ $(( n_sat * 2 )) -ge "$n_sec" ] && echo "LOAD-SAW-SATURATION: sda at >= 90% util in $n_sat of $n_sec seconds"
exit $rc
