#!/bin/bash
# clyde_preflight.sh — HOST-SAFETY gate.  Run before any fleet work.
#
# WHY THIS EXISTS
# ---------------
# clyde was wedged unrecoverably twice inside 24h (2026-08-20 and 2026-08-21),
# both times requiring a manual reset.  Neither wedge was an MXFS filesystem
# bug; both were the host being driven into a state it could not come back
# from, and both had a cheap, observable precondition that nothing was
# checking:
#
#   2026-08-20  SCST's per-IO TRACE_BLOCKING debug prints had been left enabled
#               from an earlier debug session.  1,074,700 host kernel lines in
#               98 minutes went through journald onto clyde's root ext4 — the
#               same filesystem that holds the shared LUN and all 32 guest
#               images — and jbd2 deadlocked.  875 D-state threads, loadavg
#               870, nvme 1.6% busy.  Observable beforehand: the trace mask,
#               and the kernel log rate.
#
#   2026-08-21  A buffer overflow in SCST's PERSISTENT RESERVE IN / READ FULL
#               STATUS handler (fixed in +caw-abort-reclaim.4, see
#               tests/scst_pr_fullstatus_bounds.c) wrote iSCSI TransportID text
#               past the end of a command's data page and into a live QEMU
#               page-table page.  Observable beforehand: the SCST version.
#               Observable 38 minutes before the kill: the target's own
#               "Too big response data len" errors — which is what
#               tools/clyde_kmsg_guard.sh now watches for.
#
#   2026-08-23  SCST core sBUG (host panic, panic_on_oops): a survivor's
#               PREEMPT AND ABORT for a dead node's key queued an abort TM on
#               the victim's iSCSI session while that session was mid
#               scst_unregister_session() (scst_targ.c:6794 "New mgmt cmd
#               while shutting down the session").  Fixed in
#               +caw-abort-reclaim.5 (scst_pr_abort_reg pins the session with
#               percpu_ref_tryget; PR_ABORT_ALL exempt from the READY sBUG).
#               The window opens on EVERY kill-fence whose P&A lands ~60 s
#               after the kill.  Observable beforehand: the SCST version.
#
# Every check here is cheap, read-only, and wedge-safe: it never runs
# `pgrep -f`, `ps aux`, or anything that reads /proc/<pid>/cmdline or maps.
#
# Usage:
#   scripts/clyde_preflight.sh            # gate: exit non-zero if unsafe
#   scripts/clyde_preflight.sh --report   # print findings, always exit 0
#
# Overrides (each logs loudly):
#   MXFS_PREFLIGHT_SKIP=1        skip the whole gate
#   MXFS_PREFLIGHT_ALLOW_TRACE=1 permit a non-default SCST trace mask
#                                (deliberate, time-boxed debug runs only)
#   MXFS_PREFLIGHT_KMSG_SECS=N   kernel-log sample window (default 3)
#   MXFS_PREFLIGHT_KMSG_MAX=N    max kernel lines/sec (default 40)
#   MXFS_PREFLIGHT_MIN_FREE_GB=N free-space floor (default 10)
#   MXFS_PREFLIGHT_MAX_DSTATE=N  max pre-existing D-state tasks (default 20)
set -u

REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
MODE="${1:-gate}"
SCST_ROOT=/sys/kernel/scst_tgt
# The test LUNs are the pool's images (tools/lun_pool.sh): its directory is
# what carries them.
IMG="${MXFS_SCST_IMG:-$("$(dirname "$(readlink -f "$0")")/../tools/mxfs_lab.sh" get paths pool 2>/dev/null)}"
# The guests' disk images live under the lab's qemu_root (on clyde a link into /mxfs, sda); vmdir is only the
# domains' parent directory and sits on the root disk, so measuring it named the wrong device for the images.
VMDIR="${MXFS_VM_DIR:-$("$(dirname "$(readlink -f "$0")")/../tools/mxfs_lab.sh" get paths qemu_root 2>/dev/null)}"
[ -n "$VMDIR" ] || VMDIR="$("$(dirname "$(readlink -f "$0")")/../tools/mxfs_lab.sh" get paths vmdir 2>/dev/null)"

KMSG_SECS="${MXFS_PREFLIGHT_KMSG_SECS:-3}"
KMSG_MAX="${MXFS_PREFLIGHT_KMSG_MAX:-40}"
# The LUN, the 32 guest images and the journal share one filesystem on this
# host.  One limit, in free space: on a disk of fixed size a percentage is the
# same limit stated again, and at 88% of 1.8T it refused runs with 225G free.
# (User decision 2026-10-02: 10G free.)
MIN_FREE_GB="${MXFS_PREFLIGHT_MIN_FREE_GB:-10}"
MAX_DSTATE="${MXFS_PREFLIGHT_MAX_DSTATE:-20}"

fails=0
warns=0
ok()   { printf '  OK    %s\n' "$*"; }
warn() { printf '  WARN  %s\n' "$*"; warns=$((warns + 1)); }
bad()  { printf '  FAIL  %s\n' "$*"; fails=$((fails + 1)); }

if [ "${MXFS_PREFLIGHT_SKIP:-0}" = 1 ]; then
    echo "clyde_preflight: SKIPPED by MXFS_PREFLIGHT_SKIP=1 — the host is unguarded."
    exit 0
fi

echo "=== clyde_preflight ($(date -u '+%Y-%m-%dT%H:%M:%SZ')) ==="

# ---------------------------------------------------------------------------
# 0. Did the kmsg guard halt the rig?  It sets this when the kernel reported
#    damage; clearing it is a deliberate act, never a side effect of a rerun.
# ---------------------------------------------------------------------------
echo "-- rig halt flag"
HALT="${MXFS_RIG_HALT:-$REPO/.rig_halt}"
# Two locations: the repo flag (on /src, so it survives a host reset and is
# where the harness looks) and a host-local one written by the crash latch in
# case /src was not mounted at boot.  Either one halts the rig.
halted=0
for h in "$HALT" /var/lib/mxfs/rig_halt; do
    [ -f "$h" ] || continue
    halted=1
    bad "the rig is HALTED ($h):"
    sed 's/^/        /' "$h"
done
if [ "$halted" -eq 1 ]; then
    bad "  understand the cause, then: tools/clyde_kmsg_guard.sh clear"
else
    ok "no halt flag"
fi

# The halt flag is only as good as the guard that sets it.  The guard runs its
# script from /src, so a boot that comes up without /src mounted leaves it in a
# restart loop (203/EXEC) while every check above still reads clean: on
# 2026-10-16 it was down 47 min after a host reset and nothing here said so.
echo "-- kernel-log guard"
gstate=$(systemctl is-active mxfs-clyde-guard.service 2>/dev/null)
if [ "$gstate" = active ]; then
    ok "mxfs-clyde-guard.service is active"
else
    bad "mxfs-clyde-guard.service is '${gstate:-unknown}', not active — nothing would halt the rig on a flood or a precursor"
    bad "  systemctl status mxfs-clyde-guard.service (is /src mounted?)"
fi

# ---------------------------------------------------------------------------
# 1. Is the host kernel already damaged?
#
# A kernel that has already taken a bad-page or an oops has, by definition,
# had memory corrupted by something.  Layering a 32-node run on top of it is
# how a recoverable fault becomes an unkillable wedge: on 2026-08-21 the oops
# left a vCPU thread dead with irqs disabled, stop_machine never completed,
# and every subsequent RCU grace period stalled forever.
# ---------------------------------------------------------------------------
echo "-- kernel health"
taint=$(cat /proc/sys/kernel/tainted 2>/dev/null || echo 0)
declare -A TAINT_BIT=( [5]="BAD_PAGE" [7]="DIE/oops" [14]="SOFTLOCKUP" [4]="MACHINE_CHECK" )
damaged=""
for b in 4 5 7 14; do
    if [ $(( (taint >> b) & 1 )) -eq 1 ]; then damaged="$damaged ${TAINT_BIT[$b]}"; fi
done
if [ -n "$damaged" ]; then
    bad "kernel is tainted:$damaged (tainted=$taint) — this host needs a reboot"
    bad "  the never-reboot-the-host rule: a session never reboots clyde.  Report it and stop."
else
    ok "no BAD_PAGE / oops / soft-lockup / MCE taint (tainted=$taint)"
fi

# Uninterruptible-sleep tasks.  Read only /proc/<pid>/stat — never cmdline or
# maps (the unkillable-wedge rule: those take each task's mmap_lock and hang forever on a task
# that is itself wedged holding it).
# The state is the field after the ")" that closes comm — comm itself may
# contain spaces and parentheses, so never index by whitespace from the left.
dcount=0
for s in /proc/[0-9]*/stat; do
    st=$(sed -e 's/.*) //' -e 's/ .*//' <"$s" 2>/dev/null) || continue
    [ "$st" = D ] && dcount=$((dcount + 1))
done
if [ "$dcount" -gt "$MAX_DSTATE" ]; then
    bad "$dcount tasks already in uninterruptible sleep (max $MAX_DSTATE) — a wedge is in progress"
else
    ok "$dcount tasks in uninterruptible sleep (max $MAX_DSTATE)"
fi

# ---------------------------------------------------------------------------
# 2. SCST target: does it carry the PR bounds fix, and is its trace mask sane?
# ---------------------------------------------------------------------------
echo "-- SCST target"
sver=$(modinfo scst 2>/dev/null | awk '/^version:/{print $2}')
if [ -z "$sver" ]; then
    warn "scst.ko not installed — nothing to check (no CAW rig on this host?)"
else
    minor=$(printf '%s' "$sver" | sed -n 's/.*+caw-abort-reclaim\.\([0-9]\+\)$/\1/p')
    if [ -z "$minor" ] || [ "$minor" -lt 4 ]; then
        bad "scst $sver predates the PR READ FULL STATUS bounds fix (.4)"
        bad "  that build corrupts host memory once the registrant list"
        bad "  outgrows an initiator's probe buffer — see tests/scst_pr_bounds_check.sh"
    elif [ "$minor" -lt 5 ]; then
        bad "scst $sver predates the PREEMPT-AND-ABORT vs session-teardown fix (.5)"
        bad "  that build panics the host (scst_targ.c:6794 sBUG) when a fence's P&A"
        bad "  races the victim's iSCSI session teardown — 2026-08-23 crash,"
        bad "  D-HOST-SCST-PR-ABORT-SESSION-SHUTDOWN-PANIC-408; see tests/scst_pr_abort_shutdown_race.sh"
    else
        ok "scst $sver carries the PR bounds fix (.4) and the P&A/teardown fix (.5)"
    fi
    # The test-only teardown delay must never be left armed on a rig run.
    pad=$(cat /sys/module/scst/parameters/pr_abort_shutdown_delay_ms 2>/dev/null || echo 0)
    if [ "${pad:-0}" != "0" ]; then
        bad "scst pr_abort_shutdown_delay_ms=$pad is armed (TEST ONLY knob) — every"
        bad "  session teardown sleeps ${pad} ms twice; tests/scst_pr_abort_shutdown_race.sh"
        bad "  must reset it to 0 when it ends"
    fi
fi

if [ -f "$SCST_ROOT/trace_level" ]; then
    # ALLOWLIST, not a hazard list.  A hazard list has to name the dangerous
    # flag correctly and stay current: the first version of this check looked
    # for "blocking", while SCST's token for TRACE_BLOCKING is "block" — it
    # would have missed the exact flag that wedged clyde on 2026-08-20, and
    # would miss any flag added to SCST later.
    #
    # This is the union of SCST_DEFAULT_LOG_FLAGS for the debug and release
    # builds (scst/src/scst_priv.h) MINUS mgmt_dbg: the 32-node re-login/
    # re-register burst at every fleet re-prep prints ~4,400 mgmt_dbg lines in
    # ~30 s (224/s), which trips the kmsg guard's FLOOD trip deterministically
    # (two halts on 2026-08-22; see scripts/scst_setup.sh::reset_trace).
    # Checked on the core mask AND every handler/target mask — the UA and
    # session prints are gated by the handler's and the iscsi target's masks.
    ALLOWED=" out_of_mem minor pid line function special mgmt retry conn "
    hot=""
    for tf in "$SCST_ROOT/trace_level" "$SCST_ROOT"/handlers/*/trace_level \
              "$SCST_ROOT"/targets/*/trace_level; do
        [ -f "$tf" ] || continue
        mask=$(head -1 "$tf" 2>/dev/null)
        for f in $(printf '%s' "$mask" | tr '|' ' '); do
            case "$f" in
                '['*) continue ;;   # sysfs appends a trailing "[key]" marker
            esac
            case "$ALLOWED" in *" $f "*) ;; *) hot="$hot ${tf#$SCST_ROOT/}:$f" ;; esac
        done
    done
    if [ -n "$hot" ]; then
        if [ "${MXFS_PREFLIGHT_ALLOW_TRACE:-0}" = 1 ]; then
            warn "high-volume SCST trace flags enabled:$hot (allowed by override)"
            warn "  turn them off the moment the investigation ends:"
            warn "  sudo scripts/scst_setup.sh reset-trace"
        else
            bad "high-volume SCST trace flags enabled:$hot"
            bad "  per-IO flags wedged clyde on 2026-08-20 (1.07M kernel lines/98min);"
            bad "  mgmt_dbg floods the guard at every 32-node re-prep (2026-08-22 x2)"
            bad "  fix: sudo scripts/scst_setup.sh reset-trace"
        fi
    else
        ok "SCST trace masks (core/handlers/targets) carry no per-IO or mgmt_dbg flags"
    fi
else
    ok "SCST not loaded (no trace mask to check)"
fi

# ---------------------------------------------------------------------------
# 3. Kernel log rate.  A runaway trace point is ~180 lines/s; the rig at rest
#    is well under 1/s.  Sample new messages only.
# ---------------------------------------------------------------------------
echo "-- kernel log rate"
# kernel.dmesg_restrict=1 on this host, so this needs root.  If the sample
# cannot be taken, say so and FAIL — an unreadable log reads exactly like a
# quiet one, and treating "cannot check" as "OK" is how the 2026-08-20 flood
# would sail through this gate.
SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo -n"
if ! $SUDO dmesg --follow-new --help >/dev/null 2>&1 &&
   ! $SUDO dmesg -W --help >/dev/null 2>&1; then
    probe_ok=0
else
    probe_ok=1
fi
# A lane's power-up floods the log while its guests log in (scripts/lab_power.sh
# holds /tmp/mxfs_host_powerup.lock exclusive until every guest answers ssh): wait
# for it, at most its own bound (BOOT_S, 240 s), so the sample is taken after a
# power-up and not inside one.  Neither the threshold nor the window changes, and
# a flood from anything else is refused as before.  LAB_POWER_LOCK=0 waits for none.
# The wait is another lane's, not the run's own work: it is written to
# MXFS_LAP_WAIT_FILE for the batch lap bounding this run, when one set it
# (tools/batch_lap.py, D-BATCH-LAP-BOUND-SPENDS-95S-BEFORE-PREP-UNLOGGED-IN-POOL-LOCK-OR-PREFLIGHT).
if [ "${LAB_POWER_LOCK:-1}" != 0 ]; then
    t0=$SECONDS
    exec 8>>/tmp/mxfs_host_powerup.lock
    [ -n "${MXFS_LAP_WAIT_FILE:-}" ] && echo "begin $$ $(date +%s.%N) 240 power-up (preflight)" >> "$MXFS_LAP_WAIT_FILE"
    if flock -s -w 240 8; then
        [ $(( SECONDS - t0 )) -gt 0 ] && echo "  waited $(( SECONDS - t0 )) s for a power-up to finish"
    else
        echo "  a power-up still held the host lock after 240 s; sampling anyway"
    fi
    [ -n "${MXFS_LAP_WAIT_FILE:-}" ] && echo "end $$ $(date +%s.%N)" >> "$MXFS_LAP_WAIT_FILE"
    # The shared hold is kept through the sample, so a power-up that starts
    # after the wait waits KMSG_SECS for the sample instead of flooding it: with
    # the lock released before the sample, an 8-VM power-up 2 s after it began
    # put 146 attach lines into its 3 s (lap 2 of b20261024-d5be0a,
    # D-LANE-POWER-UP-FLOODS-THE-HOST-LOG-AND-ANOTHER-LANES-PREFLIGHT-REFUSES-ITS-PREP).
    # POWER_LOCK_THROUGH_SAMPLE=0 releases it before the sample, as before: the control.
    [ "${POWER_LOCK_THROUGH_SAMPLE:-1}" = 0 ] && exec 8>&-
fi
lines=$($SUDO timeout "$KMSG_SECS" dmesg --follow-new --notime 2>/dev/null | wc -l)
exec 8>&-
if [ "$probe_ok" -eq 0 ] || ! $SUDO dmesg --notime >/dev/null 2>&1; then
    bad "cannot read the kernel log (dmesg_restrict=$(cat /proc/sys/kernel/dmesg_restrict 2>/dev/null))"
    bad "  the log-rate check is the flood detector — run this with sudo"
    rate=-1
else
    rate=$(( lines / (KMSG_SECS > 0 ? KMSG_SECS : 1) ))
fi
if [ "$rate" -lt 0 ]; then
    :
elif [ "$rate" -gt "$KMSG_MAX" ]; then
    bad "kernel log is producing ~${rate} lines/s (max $KMSG_MAX) over ${KMSG_SECS}s"
    bad "  something is flooding dmesg; find it before starting a fleet run"
else
    ok "kernel log ~${rate} lines/s over ${KMSG_SECS}s (max $KMSG_MAX)"
fi

# ---------------------------------------------------------------------------
# 3b. Host I/O pressure, recorded in the run's console.  The LUN images and the
#     guests' root images share sda, so a host task reading or writing it
#     slows every lap on the rig.  On 2026-11-13 a session's `grep -rln` over
#     /mxfs/evidence (400 GB) read sda at ~540 MB/s from 21:02:11Z to 21:13:11Z,
#     under the whole of queue csd6: its mounts ran 10-200x slower per I/O than
#     the same laps on csd5, and nothing in csd6's consoles showed the host was
#     saturated (D-RIG-SESSION-RECURSIVE-READ-OF-THE-EVIDENCE-TREE-SATURATES-SDA-UNDER-LAPS).
#     It records rather than refuses: a busy sda is a confound for the grader to see,
#     not a host-safety hazard, and a lane's own I/O is meant to load it.
#     The WARN names the top tasks so the source is on the record.
# ---------------------------------------------------------------------------
echo "-- host I/O pressure"
hostio=$($SUDO timeout 15 python3 -I "$REPO/tools/clyde_io_census.py" --brief 1 2>&1)
case $hostio in
    HOSTIO\ *)
        io_full10=$(printf '%s' "$hostio" | sed -n 's/.* io_full10=\([0-9.]*\) .*/\1/p')
        if awk -v v="${io_full10:-0}" 'BEGIN { exit !(v >= 10) }'; then
            warn "host I/O is stalling tasks (io full avg10=${io_full10}%): a lap run now measures a loaded host"
            warn "  $hostio"
        else
            ok "$hostio"
        fi ;;
    *) warn "could not sample host I/O (tools/clyde_io_census.py: ${hostio:-no output})" ;;
esac

# ---------------------------------------------------------------------------
# 4. Free space on every filesystem the rig writes to.
#
# The shared LUN, all 32 guest qcow2 images and the persistent journal share
# ONE ext4 on clyde.  At 92% full that single jbd2 journal is what serialises
# the whole rig; it is also what deadlocked on 2026-08-20.
# ---------------------------------------------------------------------------
echo "-- filesystem headroom"
declare -A seen=()
# Two policies, because the risk is not the same.
#
# LOCAL filesystems on clyde share the jbd2 journal that carries the LUN, the
# guest images and the journal, and that is the thing that deadlocked on
# 2026-08-20 — they get the tight percentage + absolute limits.
#
# NETWORK filesystems (the /src NFS tree) cannot wedge this host's journal.
# A 12TB server sitting at 89% with 1.3TB free is fine; only genuinely running
# out of room there matters, because it breaks builds.  Applying the local
# percentage rule to it produces a blocking failure with no hazard behind it,
# which is exactly the kind of noise that gets a gate switched off.
NET_MIN_FREE_GB="${MXFS_PREFLIGHT_NET_MIN_FREE_GB:-20}"
check_fs() {
    local path="$1" label="$2" src fstype pct free_gb
    [ -e "$path" ] || return 0
    src=$(df -PT "$path" 2>/dev/null | awk 'NR==2{print $1}')
    fstype=$(df -PT "$path" 2>/dev/null | awk 'NR==2{print $2}')
    [ -n "$src" ] || return 0
    [ -n "${seen[$src]:-}" ] && return 0
    seen[$src]=1
    pct=$(df -P "$path" 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')
    free_gb=$(df -PBG "$path" 2>/dev/null | awk 'NR==2{gsub("G","",$4); print $4}')
    case "$fstype" in
        nfs|nfs4|cifs|smb3|fuse.sshfs)
            if [ "${free_gb:-0}" -lt "$NET_MIN_FREE_GB" ]; then
                bad "$label ($src, $fstype): only ${free_gb}G free (>=${NET_MIN_FREE_GB}G) — builds will fail"
            else
                ok "$label ($src, $fstype): ${pct}% used, ${free_gb}G free (remote — not a host-wedge risk)"
            fi
            ;;
        *)
            if [ "${free_gb:-0}" -lt "$MIN_FREE_GB" ]; then
                bad "$label ($src): ${pct}% used, ${free_gb}G free (limit: >=${MIN_FREE_GB}G free)"
                bad "  this filesystem carries the LUN/images/journal — see docs/host-safety.md"
            else
                ok "$label ($src): ${pct}% used, ${free_gb}G free"
            fi
            ;;
    esac
}
check_fs "$IMG"        "test LUN pool"
check_fs "$VMDIR"      "guest images"
# The rig's standing sda setting (blk-wbt off) keeps a full-LUN row from stalling the guests' own root disks past the
# hung-task limit; without it such a row's FAIL measures the rig.  A warning, not a refusal: an A/B of sda settings
# (tests/guest_root_io_lap.sh queues) legitimately runs laps under other settings.
sda_check=$("$REPO/tools/rig_sda_io.sh" check 2>/dev/null)
case $sda_check in
    "RIG_SDA_IO_CHECK ok"*) ok "sda I/O setting: ${sda_check#RIG_SDA_IO_CHECK }" ;;
    *) warn "sda I/O setting is not the rig's standing one (${sda_check:-rig_sda_io.sh check printed nothing}); tools/rig_sda_io.sh standing restores it" ;;
esac
check_fs /var/log      "journal"
check_fs "$REPO"       "source tree"

# Structural warning: the coupling itself, which no threshold can remove.
lun_src=$(df -P "$IMG" 2>/dev/null | awk 'NR==2{print $1}')
vm_src=$(df -P "$VMDIR" 2>/dev/null | awk 'NR==2{print $1}')
log_src=$(df -P /var/log 2>/dev/null | awk 'NR==2{print $1}')
if [ -n "$lun_src" ] && [ "$lun_src" = "$vm_src" ] && [ "$lun_src" = "$log_src" ]; then
    # ACCEPTED CONSTRAINT, not an action item: the operator is not local to
    # this machine and cannot add a device, so the LUN, the guest images and
    # the journal stay on one filesystem with one jbd2 journal.  Stated as a
    # note rather than a warning — a warning that repeats every run and cannot
    # be acted on just teaches people to ignore warnings.  The compensating
    # controls are the tight headroom limits above, the trace-mask check, and
    # the kmsg guard's flood trip.
    printf '  NOTE  LUN + guest images + journal share %s (one jbd2 journal).\n' "$lun_src"
    printf '        Cannot be separated on this host; headroom limits above are\n'
    printf '        set tight because they are the only lever.\n'
fi

# ---------------------------------------------------------------------------
# 5. journald must be capped, so a log flood cannot eat the filesystem the
#    rig runs on even if it does get past the checks above.
# ---------------------------------------------------------------------------
echo "-- journald caps"
jconf=$(grep -hsvE '^\s*#|^\s*$' /etc/systemd/journald.conf /etc/systemd/journald.conf.d/*.conf 2>/dev/null)
if printf '%s' "$jconf" | grep -qi '^SystemMaxUse='; then
    ok "journald has SystemMaxUse set ($(printf '%s' "$jconf" | grep -i '^SystemMaxUse=' | head -1))"
else
    warn "journald has no SystemMaxUse cap — a kernel log flood is unbounded on disk"
fi

# ---------------------------------------------------------------------------
# 6. The guests' panic channel must be open.
#
#    Every node netconsoles its kernel log to this host, and for the whole
#    history of this rig nothing listened on that port -- so every datagram a
#    guest ever sent while dying was discarded here.  That is not a redundant
#    channel: these guests keep no pstore, journald does not retain the boot
#    that crashed, and libvirt logs nothing for a guest that resets itself, so
#    netconsole is the ONLY record a guest panic can leave.  Without it a panic
#    and a node that "just rebooted" are the same observation.
#
#    This does not gate a run -- a missing listener costs evidence, not safety,
#    and refusing to start would trade a certain loss for a possible one.  It
#    starts the listener and says so.
# ---------------------------------------------------------------------------
echo "-- guest panic channel (netconsole)"
if "$REPO/tools/netconsole_listen.sh" status >/dev/null 2>&1; then
    ok "netconsole listener is running — a guest panic will be recorded"
else
    if "$REPO/tools/netconsole_listen.sh" start >/dev/null 2>&1 &&
       "$REPO/tools/netconsole_listen.sh" status >/dev/null 2>&1; then
        ok "netconsole listener was down; started it (/mxfs/evidence/netconsole.log)"
    else
        warn "netconsole listener is DOWN and could not be started — a guest panic in this run will leave NO record anywhere"
    fi
fi

echo
if [ "$MODE" = "--report" ]; then
    echo "clyde_preflight: $fails failure(s), $warns warning(s) (report mode — not gating)"
    exit 0
fi
if [ "$fails" -gt 0 ]; then
    echo "clyde_preflight: FAIL ($fails blocking, $warns warning) — DO NOT START A FLEET RUN"
    exit 1
fi
echo "clyde_preflight: PASS ($warns warning)"
exit 0
