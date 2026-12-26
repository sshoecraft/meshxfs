#!/bin/bash
# tests/mpath/preempt_abort_landing.sh — after another initiator's PREEMPT AND ABORT returns GOOD, does any
# write the preempted initiator had already sent still LAND on the LUN?  Measured at the SCSI layer, no MXFS.
#
# WHY.  docs/rulings/replayer-recovery-under-slow-storage.md: the replayer's journal-slice stability proof
# (xfs/xfs_log_recover.c mxfs_slice_stabilize, three full reads of the victim's 64 MiB slice, ~21 s on slow
# storage) can be skipped for a PREEMPT_ABORT_PROVEN fence only if the fence closes the victim's write epoch:
# no command the victim sent before the fence adds a change after it, on any path.  The proof exists because
# writes were seen landing about 6 s after an SCST PREEMPT AND ABORT
# (docs/rulings/unstable-slice-read-snapshot-replay.md); the host's SCST now reports a P&A/teardown fix.  This
# lap is the evidence that ruling asks for, one target/topology per lap.
#
# One lap (two pool VMs from a lap queue's '#@pool 2': X the writer, Y the fencer):
#   1. prep the configuration (run.sh <config> --pool prep_cluster), then both nodes unmount;
#   2. every SCSI path of the LUN on X registers KX, on Y KY; Y reserves Write Exclusive - All Registrants
#      (type 7, the reservation MXFS holds);
#   3. X runs PAL_JOBS fio writers, 4 KiB O_DIRECT random writes at iodepth PAL_DEPTH, to a scratch region of
#      PAL_REGION_MB at PAL_OFFSET_MB, each block carrying fio's verify header (offset, sequence, crc);
#   4. after PAL_LOAD_S, with PAL_MUTE=1 every frame toward X on both SAN networks is dropped
#      (scripts/san_net.sh mute) while X's own frames still reach the target, until the cleanup's first
#      snapshot; with PAL_FREEZE=1 X is frozen (virsh suspend) so its in-flight writes sit in the
#      target's queues; after PAL_FREEZE_S Y issues PREEMPT AND ABORT of KX;
#   5. the moment it returns, Y reads the whole region O_DIRECT and records a hash per 4 KiB block (S0);
#      X is thawed (its writers go on trying);
#   6. Y re-reads and re-hashes the region every PAL_POLL_S for PAL_WATCH_S; every block whose hash differs
#      from S0 is a write of X that landed after the fence returned;
#   7. X's writers are stopped, Y clears every registration (PR OUT CLEAR).
#
# Grading (written before any lap): LANDED=<n> blocks changed after S0, first_change_ms after the P&A
# returned.  CLOSED when LANDED=0 over the whole watch; OPEN when LANDED>0 (the fence does not close the write
# epoch on this target/topology: the stability proof may not be skipped for it).  INVALID when X's writers did
# not run (no completed write before the freeze), the P&A did not return GOOD, or KX is still registered after
# it.  A lap where X had no write in flight at the P&A (inflight_at_fence=0) is VACUOUS, never CLOSED.
#
# Bound for a lap queue line (derived): prep 300 s + unmount and registrations 60 s + PAL_LOAD_S 5 + freeze
# PAL_FREEZE_S 5 + the P&A 20 s + S0 and each poll (a 64 MiB O_DIRECT read and hash, ~2 s, 30 s allowed for
# the first) + PAL_WATCH_S 60 + stopping and clearing 60 s = 540 s; 600 s when the victim recovers by itself.
# When the cleanup has to reset the victim (see THE CLEANUP): + its probes twice (6 x 10 s each) + quiescence
# 30 s + soft read 30 s + destroy/start 120 s + boot to a readable map 240 s = 600 + 540 = 1140 s worst; 900 s
# covers a reset whose guest boots in 120 s (scripts/vm_cycle.sh's measured range) with the probes answering.
# PAL_MUTE=1 adds the mute and the unmute, two scripts/san_net.sh calls each (a domiflist and a tc, ~1 s each,
# 30 s bound each): +10 s, 910 s.
#
# Usage (from a lap queue with '#@pool 2'): tests/mpath/preempt_abort_landing.sh <config> pool
# Env: PAL_JOBS (4) PAL_DEPTH (32) PAL_REGION_MB (64) PAL_OFFSET_MB (2048) PAL_LOAD_S (5) PAL_FREEZE (1)
#      PAL_FREEZE_S (5) PAL_POLL_S (1) PAL_WATCH_S (60) PAL_MUTE (0)
# The LUN's scratch region is overwritten: the next run re-preps.
#
# PAL_MUTE=1 is how the cleanup is made to meet a DEGRADED map.  A freeze alone never degrades it: in lapq_palv3
# (2026-11-10, 3 laps, pair 2 frozen 40 s) the victim's map was 'active ready' with 0 in flight at every cleanup,
# because a paused guest's clock does not count the pause (its SCSI timers never expire; lap 3's dmesg
# 'clocksource: Long readout interval ... cs_nsec: 42723337783') and the aborted writes come back as RESERVATION
# CONFLICT, which dm-multipath does not count as a path failure.  Muted, X hears no answer at all: its commands
# time out, SCSI error handling's aborts go unanswered, the nop-outs time out, the iSCSI sessions go into
# recovery and multipath fails the paths and queues -- the state lapq_palv1's cleanup met.  The mute is lifted
# right after the cleanup's first snapshot, so the cleanup's own recovery (soft, else reset) is what is measured.
# The cleanup line's 'degraded=' is read from that snapshot (a path not running/'active ready', anything in
# flight, a D-state task, a probe that hung) and from the soft read.
set -u
CONFIG=${1:-}
GROUP=${2:-}
[ -n "$CONFIG" ] && [ "$GROUP" = pool ] || { echo "PAL_FAIL usage: $0 <configuration> pool, from a lap queue with '#@pool 2'"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "PAL_FAIL MXFS_POOL_NODES is empty: run this from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/../.." || exit 2
set -- ${MXFS_POOL_NODES//,/ }
[ $# -ge 2 ] || { echo "PAL_FAIL the pool handed $# nodes; the lap needs 2"; exit 2; }
X=$1; Y=$2
JOBS=${PAL_JOBS:-4}; DEPTH=${PAL_DEPTH:-32}; REGION_MB=${PAL_REGION_MB:-64}; OFFSET_MB=${PAL_OFFSET_MB:-2048}
LOAD_S=${PAL_LOAD_S:-5}; FREEZE=${PAL_FREEZE:-1}; FREEZE_S=${PAL_FREEZE_S:-5}; POLL_S=${PAL_POLL_S:-1}; WATCH_S=${PAL_WATCH_S:-60}
MUTE=${PAL_MUTE:-0}
KX=0xa1a1a1a1; KY=0xb2b2b2b2
VIRSH="virsh -c qemu:///system"
SSH=${SSH:-$PWD/tools/mxfs_sshpass.sh}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
LABEL="pal-$stamp"
OUT="/mxfs/evidence/preempt_abort_landing/${stamp}_${CONFIG//\//-}"
mkdir -p "$OUT" || { echo "PAL_FAIL cannot make $OUT"; exit 2; }
RUN=/run/pal.$stamp
rsx() { local t=$1 n=$2; shift 2; timeout "$t" "$SSH" "$n" "$*" < /dev/null 2>/dev/null | grep -av '^Warning\|^Unauthorized\|^If you'; }
now_ms() { date +%s%3N; }
say() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/summary.txt"; }
result() { say "PAL config=$CONFIG verdict=$1 ${3:-} evidence=$OUT"; echo "RESULT: $1 label=$LABEL ${3:-} evidence=$OUT"; exit "$2"; }
say "PAL_START config=$CONFIG x=$X y=$Y jobs=$JOBS depth=$DEPTH region_mb=$REGION_MB offset_mb=$OFFSET_MB freeze=$FREEZE freeze_s=$FREEZE_S watch_s=$WATCH_S"
say "$(timeout 20 tools/rig_sda_io.sh status 2>&1 | tr '\n' ' ')"
thawed=1; muted=0
x_mute() {  # <on|off>: every frame toward X on SAN a and b; 0 only when both took
    # 'off' is tried three times per network: one transient virsh domiflist or tc failure must not leave X deaf
    # for the next lap's prep (the lap still fails on unmuted=0 if all three fail)
    local k bad=0 try tries=1
    [ "$1" = off ] && tries=3
    for k in a b; do
        for try in $(seq 1 "$tries"); do
            timeout 30 scripts/san_net.sh mute "$X" "$k" "$1" >> "$OUT/x_mute.txt" 2>&1 && break
            echo "mute $1 $k attempt $try failed at $(date -u +%T.%N)" >> "$OUT/x_mute.txt"
            [ "$try" = "$tries" ] && bad=1 || sleep 2
        done
    done
    echo "mute $1 bad=$bad at $(date -u +%T.%N)" >> "$OUT/x_mute.txt"
    [ "$bad" = 0 ]
}
# THE CLEANUP (D-PAL-LAP-LEAVES-THE-FROZEN-VICTIMS-MPATH-MAP-UNREADABLE-FOR-THE-NEXT-PREP).  The fenced, frozen
# writer's map can be left unusable: lapq_pal1w3 lap 4's next prep read EIO from it ('heartbeat table unreadable
# before mkfs (/dev/mapper/mpatha)'), and in lapq_palv1 lap 1 (2026-11-10) the first cleanup's single ssh command
# (reinstate, 'multipath -r', 'multipath -ll', a read) hung past its 60 s bound three times with no output at all,
# after which the next prep's mkfs step took 279 s instead of 8 s.  'multipath -r' reloads the table, which
# suspends the map, which waits on every I/O it holds -- on a map queueing with no usable path that is forever.  So:
#   1. every probe of X's state goes to its own file under its own bound, before anything is changed;
#   2. Y's reservation stays until X is quiescent (no fio, nothing in flight on the map or its paths): CLEARing
#      while X still holds writes would let them land on the next lap's freshly made filesystem;
#   3. one soft attempt: reinstate each path once (never a table reload), then read the map (WEAR lets an
#      unregistered initiator read), within a bound;
#   4. X not quiescent, or not readable, by then: X is destroyed and started (tools/node_power.sh), the fence still
#      in place, and must boot and read the map within the boot budget;
#   5. only then the CLEAR, and a last read.  Any step that does not finish within its bound fails the lap loudly
#      (exit 5, PAL_CLEANUP_FAIL), so the next prep on this LUN never meets the device silently.
# The outcome is named: soft (X recovered by itself), recovered_by_reset, or failed.
# Bounds (derived): each probe 10 s; quiescence 30 s; soft read 30 s; destroy and start 60 s each, boot to ssh and
# a readable map 240 s (scripts/lab_power.sh's BOOT_S); the CLEAR 20 s; the last read 20 s.
CQ_S=${PAL_QUIESCE_S:-30}; CR_S=${PAL_SOFT_READ_S:-30}; CB_S=${PAL_BOOT_S:-240}
xprobe() {  # <file> <command>: one bounded probe of X's state, stdout+stderr, its rc and when it ended
    # (no '== rc=' line: the probe did not finish within its bound -- it hung on X, or ssh did)
    local f="$OUT/$1"; shift
    { echo "== host_start=$(date -u +%T.%N)"; rsx 10 "$X" "timeout -k 2 8 sh -c '$*' 2>&1; echo \"== rc=\$? at \$(date -u +%T.%N)\""; echo "== host_end=$(date -u +%T.%N)"; } > "$f"
}
# the map's kernel name (dm-N) is resolved ON X: this host has no /dev/mapper/mpatha, and resolving it here gave
# 'mpatha', so lapq_palv2 line 1's probes and quiescence test never read the map's own in-flight count
x_snapshot() {  # <suffix>: what X's storage stack looks like, one file per probe
    local s=$1 DMN="\$(basename \$(readlink -f $DEV))"
    xprobe "x_${s}_sysfs.txt" "for d in $DMN $PX; do echo \$d state=\$(cat /sys/block/\$d/device/state 2>/dev/null) inflight=\$(cat /sys/block/\$d/inflight); done"
    xprobe "x_${s}_dmsetup.txt" "dmsetup info $DEV; dmsetup status $DEV; dmsetup table $DEV"
    xprobe "x_${s}_mpathd.txt" "multipathd show paths format \"%d %t %T %o %C\"; multipathd show maps format \"%n %Q %N %t\""
    xprobe "x_${s}_iscsi.txt" "iscsiadm -m session -P 2"
    xprobe "x_${s}_dstate.txt" "for p in /proc/[0-9]*; do read a b c r < \$p/stat 2>/dev/null || continue; [ \"\$c\" = D ] || continue; echo \"\${p#/proc/} \$(cat \$p/comm) wchan=\$(cat \$p/wchan 2>/dev/null)\"; cat \$p/stack 2>/dev/null; done"
    xprobe "x_${s}_dmesg.txt" "dmesg | tail -80"
}
x_quiet() {  # 0 once X has no fio and nothing in flight on the map or its paths (comm-only pgrep -x)
    local n DMN="\$(basename \$(readlink -f $DEV))"
    n=$(rsx 10 "$X" "f=\$(pgrep -x fio | wc -l); i=0; for d in $DMN $PX; do read r w < /sys/block/\$d/inflight || { echo unread; exit; }; i=\$(( i + r + w )); done; echo \$(( f + i ))")
    [ "$n" = 0 ]
}
x_degraded() {  # what the cleanup's first snapshot shows: the reasons the map was degraded, empty when healthy
    local f why=""
    for f in sysfs dmsetup mpathd iscsi dstate dmesg; do
        grep -aq '^== rc=' "$OUT/x_before_$f.txt" 2>/dev/null || why="$why ${f}_probe_hung"
    done
    grep -aE '^sd[a-z]+ ' "$OUT/x_before_sysfs.txt" 2>/dev/null | grep -avq ' state=running ' && why="$why path_not_running"
    grep -aE '^(sd[a-z]+|dm-[0-9]+) ' "$OUT/x_before_sysfs.txt" 2>/dev/null | grep -avqE ' inflight= 0 0$' && why="$why inflight"
    grep -aE '^sd[a-z]+ ' "$OUT/x_before_mpathd.txt" 2>/dev/null | grep -avq ' active ready ' && why="$why path_not_active_ready"
    grep -avq '^== ' "$OUT/x_before_dstate.txt" 2>/dev/null && why="$why dstate"
    echo $why
}
x_read() {  # <bound>: 0 when X reads the map's first 4 KiB O_DIRECT within the bound (dd's own exit status)
    local r; r=$(rsx $(( $1 + 5 )) "$X" "timeout -k 2 $1 dd if=$DEV of=/dev/null bs=4k count=1 iflag=direct 2>/dev/null; echo rc=\$?")
    [ "$r" = rc=0 ]
}
cleanup() {
    trap - EXIT
    [ "$thawed" = 1 ] || timeout 30 $VIRSH resume "$X" > /dev/null 2>&1
    rsx 20 "$X" "touch $RUN/stop; pkill -x fio; true" > /dev/null
    if [ -z "${DEV:-}" ] || [ -z "${PX:-}" ]; then
        [ "$muted" = 1 ] && { x_mute off || say "CLEANUP $X: the SAN mute did not lift (x_mute.txt)"; }
        # the lap never reached the device: no fence was raised, only the registrations a partial setup made
        [ -n "${YP:-}" ] && rsx 20 "$Y" "sg_persist --out --register-ignore --param-sark=$KY $YP >/dev/null 2>&1; sg_persist --out --clear --param-rk=$KY $YP; echo rc=\$?" > "$OUT/clear_after.txt"
        return
    fi
    local quiet=0 soft=0 reset=0 ok=0 clr outcome t0 t deg unmuted=-
    t0=$(date +%s)
    x_snapshot before
    deg=$(x_degraded)
    if [ "$muted" = 1 ]; then
        # lifted only now, so the snapshot above holds what the mute did and everything after is the cleanup's
        # own recovery; a mute that will not lift leaves X deaf, and the lap fails rather than pass that on
        if x_mute off; then muted=0; unmuted=1; else unmuted=0; fi
        say "CLEANUP $X unmuted=$unmuted degraded_at_snapshot=[${deg}]"
    fi
    t=$(( $(date +%s) + CQ_S ))
    while [ "$(date +%s)" -lt "$t" ]; do x_quiet && { quiet=1; break; }; sleep 2; done
    if [ "$quiet" = 1 ]; then
        if [ "$DEV" = /dev/mapper/mpatha ]; then
            for p in $PX; do rsx 10 "$X" "timeout -k 2 8 multipathd reinstate path $p 2>&1; echo rc=\$?" >> "$OUT/x_reinstate.txt"; done
        fi
        t=$(( $(date +%s) + CR_S ))
        while [ "$(date +%s)" -lt "$t" ]; do x_read 10 && { soft=1; break; }; sleep 2; done
    fi
    say "CLEANUP $X soft: quiescent=$quiet read_ok=$soft after $(( $(date +%s) - t0 )) s"
    if [ "$soft" != 1 ]; then
        x_snapshot stuck
        reset=1
        say "CLEANUP $X reset: destroy and start, Y's reservation still in place"
        tools/node_power.sh destroy "$X" > "$OUT/x_reset.txt" 2>&1; echo "destroy rc=$?" >> "$OUT/x_reset.txt"
        sleep 2
        tools/node_power.sh start "$X" >> "$OUT/x_reset.txt" 2>&1; echo "start rc=$?" >> "$OUT/x_reset.txt"
        t=$(( $(date +%s) + CB_S ))
        while [ "$(date +%s)" -lt "$t" ]; do
            [ "$(rsx 10 "$X" "[ -b $DEV ] && echo dev")" = dev ] && x_read 10 && { ok=1; break; }
            sleep 5
        done
        say "CLEANUP $X reset: map readable=$ok after $(( $(date +%s) - t0 )) s"
    fi
    if [ "$soft" = 1 ] || [ "$ok" = 1 ]; then
        rsx 20 "$Y" "sg_persist --out --register-ignore --param-sark=$KY $YP >/dev/null 2>&1; sg_persist --out --clear --param-rk=$KY $YP; echo rc=\$?" > "$OUT/clear_after.txt"
        clr=$(grep -o 'rc=[0-9]*' "$OUT/clear_after.txt" 2>/dev/null | tail -1)
        ok=0; [ "$clr" = rc=0 ] && x_read 15 && ok=1
    fi
    [ "$unmuted" = 0 ] && ok=0
    if [ "$ok" = 1 ]; then outcome=$([ "$reset" = 1 ] && echo recovered_by_reset || echo soft); else outcome=failed; fi
    [ "$soft" = 1 ] || deg="$deg soft_read_failed"
    deg=$(echo $deg)
    say "CLEANUP $X device $DEV: degraded=$([ -n "$deg" ] && echo 1 || echo 0) why=[${deg}] mute=$MUTE unmuted=$unmuted quiescent=$quiet soft_read_ok=$soft reset=$reset clear=${clr:-none} read_ok=$ok outcome=$outcome after $(( $(date +%s) - t0 )) s"
    if [ "$ok" != 1 ]; then
        say "CLEANUP FAIL: $X cannot read $DEV after the cleanup (outcome=failed); the next lap's prep on this LUN would meet it"
        echo "PAL_CLEANUP_FAIL x=$X dev=$DEV clear=${clr:-none} reset=$reset evidence=$OUT"
        exit 5
    fi
}
trap cleanup EXIT

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || result PREP-FAILED 3 "prep_rc=$?"
for n in "$X" "$Y"; do
    m=$(rsx 60 "$n" "timeout 40 umount /mnt/shared 2>/dev/null; awk '\$3==\"mxfs\"' /proc/mounts | wc -l")
    [ "$m" = 0 ] || result INVALID 4 "why=${n}_still_mounted_or_unreachable($m)"
done
DEV=$(rsx 20 "$X" "if [ -b /dev/mapper/mpatha ]; then echo /dev/mapper/mpatha; else readlink -f /dev/disk/by-path/*iscsi* 2>/dev/null | head -1; fi")
DEVY=$(rsx 20 "$Y" "if [ -b /dev/mapper/mpatha ]; then echo /dev/mapper/mpatha; else readlink -f /dev/disk/by-path/*iscsi* 2>/dev/null | head -1; fi")
[ -n "$DEV" ] && [ -n "$DEVY" ] || result INVALID 4 "why=no_lun_device(x=$DEV,y=$DEVY)"
paths_of() { rsx 20 "$1" "d=\$(basename \$(readlink -f $2)); if [ -d /sys/block/\$d/slaves ] && [ -n \"\$(ls /sys/block/\$d/slaves)\" ]; then ls /sys/block/\$d/slaves; else echo \$d; fi"; }
PX=$(paths_of "$X" "$DEV" | tr '\n' ' '); PY=$(paths_of "$Y" "$DEVY" | tr '\n' ' ')
YP=/dev/${PY%% *}
say "DEVICES x=$X:$DEV paths=[$PX] y=$Y:$DEVY paths=[$PY]"

rsx 20 "$Y" "sg_persist --out --register-ignore --param-sark=$KY $YP >/dev/null 2>&1; sg_persist --out --clear --param-rk=$KY $YP" > "$OUT/clear_before.txt" 2>&1
for p in $PX; do rsx 20 "$X" "sg_persist --out --register-ignore --param-sark=$KX /dev/$p; echo rc=\$?" >> "$OUT/register.txt"; done
for p in $PY; do rsx 20 "$Y" "sg_persist --out --register-ignore --param-sark=$KY /dev/$p; echo rc=\$?" >> "$OUT/register.txt"; done
rsx 20 "$Y" "sg_persist --out --reserve --param-rk=$KY --prout-type=7 $YP; echo rc=\$?" >> "$OUT/register.txt"
rsx 20 "$Y" "sg_persist --in --read-keys $YP; sg_persist --in --read-reservation $YP" > "$OUT/keys_before.txt"
say "REGISTERED rcs=[$(grep -o 'rc=[0-9]*' "$OUT/register.txt" | tr '\n' ' ')] keys_before=$(grep -aci '0x' "$OUT/keys_before.txt")"

# the region Y hashes: one line per 4 KiB block, '<block> <md5>'
HASHPY="import os,sys,mmap,hashlib
d,off,mb=sys.argv[1],int(sys.argv[2])<<20,int(sys.argv[3])
fd=os.open(d,os.O_RDONLY|os.O_DIRECT); buf=mmap.mmap(-1,1<<20); out=[]
for m in range(mb):
    os.preadv(fd,[buf],off+(m<<20))
    for b in range(256): out.append('%d %s'%((m<<8)+b,hashlib.md5(buf[b<<12:(b+1)<<12]).hexdigest()))
print('\n'.join(out))"
rsx 20 "$Y" "mkdir -p $RUN" > /dev/null
rsx 20 "$Y" "cat > $RUN/hash.py <<'PYEOF'
$HASHPY
PYEOF
echo ok" > /dev/null

# writes completed at X's paths (field 5 of /sys/block/<path>/stat): fio keeps its own logs in memory until a
# job ends, so they cannot show that the writers are running (lapq_pal1w1 lap 1)
writes_x() { rsx 15 "$X" "n=0; for p in $PX; do set -- \$(cat /sys/block/\$p/stat); n=\$(( n + \$5 )); done; echo \$n"; }
w0=$(writes_x)
rsx 30 "$X" "rm -rf $RUN; mkdir -p $RUN; for j in \$(seq 1 $JOBS); do nohup setsid fio --name=pal\$j --filename=$DEV --rw=randwrite --bs=4k --iodepth=$DEPTH --ioengine=libaio --direct=1 --offset=${OFFSET_MB}M --size=${REGION_MB}M --time_based --runtime=600 --verify=crc32c --verify_backlog=0 --do_verify=0 --randseed=\$j --write_lat_log=$RUN/lat\$j --log_avg_msec=0 > $RUN/fio\$j.out 2>&1 < /dev/null & done; echo started" > "$OUT/writers.txt"
sleep "$LOAD_S"
w1=$(writes_x)
done_before=$(( ${w1:-0} - ${w0:-0} ))
[ -n "$w0" ] && [ -n "$w1" ] && [ "$done_before" -gt 0 ] || result INVALID 4 "why=writers_did_not_run_on_$X(writes_completed=${w0:-?}->${w1:-?})"
inflight_x() { rsx 15 "$X" "n=0; for p in $PX; do read r w < /sys/block/\$p/inflight; n=\$(( n + w )); done; echo \$n"; }
infl=$(inflight_x)
if [ "$MUTE" = 1 ]; then
    muted=1
    x_mute on || result INVALID 4 "why=${X}_did_not_mute"
    say "MUTED $X on SAN a and b: nothing toward it arrives until the cleanup's first snapshot"
fi
if [ "$FREEZE" = 1 ]; then
    thawed=0
    timeout 30 $VIRSH suspend "$X" > /dev/null 2>&1
    [ "$($VIRSH domstate "$X" 2>/dev/null | head -1)" = paused ] || result INVALID 4 "why=${X}_did_not_freeze"
    say "FROZEN $X with ${infl:-?} writes in flight at its paths (completed before: $done_before)"
    sleep "$FREEZE_S"
fi
t_pa=$(now_ms)
rsx 20 "$Y" "sg_persist --out --preempt-abort --param-rk=$KY --param-sark=$KX --prout-type=7 $YP; echo rc=\$?" > "$OUT/preempt.txt"
t_pa_done=$(now_ms)
rsx 120 "$Y" "python3 $RUN/hash.py $DEVY $OFFSET_MB $REGION_MB" > "$OUT/s0.txt"
t_s0=$(now_ms)
rsx 20 "$Y" "sg_persist --in --read-keys $YP" > "$OUT/keys_after_preempt.txt"
pa_rc=$(grep -o 'rc=[0-9]*' "$OUT/preempt.txt" | tail -1)
kx_left=$(grep -aci "${KX#0x}" "$OUT/keys_after_preempt.txt")
if [ "$FREEZE" = 1 ]; then timeout 30 $VIRSH resume "$X" > /dev/null 2>&1; thawed=1; fi
t_thaw=$(now_ms)
say "PREEMPT ${pa_rc:-none} in $(( t_pa_done - t_pa )) ms, S0 taken $(( t_s0 - t_pa_done )) ms after it ($(wc -l < "$OUT/s0.txt") blocks), kx_left=$kx_left, thawed at +$(( t_thaw - t_pa_done )) ms"
[ "$pa_rc" = rc=0 ] || result INVALID 4 "why=preempt_${pa_rc:-none}"
[ "$kx_left" = 0 ] || result INVALID 4 "why=kx_still_registered"
[ "$(wc -l < "$OUT/s0.txt")" = "$(( REGION_MB * 256 ))" ] || result INVALID 4 "why=s0_incomplete"

landed=0; first=""; polls=0
t_end=$(( $(now_ms) + WATCH_S * 1000 ))
while [ "$(now_ms)" -lt "$t_end" ]; do
    sleep "$POLL_S"
    polls=$((polls + 1))
    rsx 60 "$Y" "python3 $RUN/hash.py $DEVY $OFFSET_MB $REGION_MB" > "$OUT/poll.txt"
    tp=$(now_ms)
    [ "$(wc -l < "$OUT/poll.txt")" = "$(( REGION_MB * 256 ))" ] || { say "POLL $polls incomplete, skipped"; continue; }
    n=$(diff "$OUT/s0.txt" "$OUT/poll.txt" | grep -c '^>')
    if [ "$n" -gt 0 ]; then
        [ -n "$first" ] || { first=$(( tp - t_pa_done )); cp "$OUT/poll.txt" "$OUT/first_change.txt"; }
        landed=$n
        diff "$OUT/s0.txt" "$OUT/poll.txt" | grep '^>' | head -20 > "$OUT/changed_blocks_poll$polls.txt"
    fi
done
x_after=$(rsx 20 "$X" "cat $RUN/fio*.out 2>/dev/null | grep -aci 'reservation conflict\|Input/output error\|error=' ; dmesg | grep -ac 'reservation conflict'")
fields="landed=$landed first_change_ms=${first:--} polls=$polls inflight_at_fence=${infl:-?} completed_before=$done_before pa_ms=$(( t_pa_done - t_pa )) s0_after_ms=$(( t_s0 - t_pa_done )) x_conflict_lines=[$(echo $x_after | tr ' ' ',')]"
[ "${infl:-0}" -gt 0 ] || result VACUOUS 1 "$fields"
[ "$landed" = 0 ] && result CLOSED 0 "$fields"
result OPEN 5 "$fields"
