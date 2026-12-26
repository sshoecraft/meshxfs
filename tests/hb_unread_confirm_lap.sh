#!/bin/bash
# hb_unread_confirm_lap.sh -- one lap of D-HB-MONITOR-DECLARES-A-LIVE-PEER-DEAD-ON-ITS-OWN-TIMED-OUT-READS.
#
# The defect: the disklock heartbeat monitor counts a pass whose read of a peer's record failed
# (abandoned at the hb_io bound, or the I/O worker busy) as a pass that saw the peer's stamp
# unchanged, and once the count is due a confirm read that also fails falls through to the death
# declaration.  So a node whose own reads time out declares a live peer dead without having read its
# record once in the window, and fences it (lapq_hsa1 lap 12: test12, beating every 4.7 s, declared
# dead by three peers and shut down).  The fix: dl_hb_confirm_required=1 (the default) holds a
# count-only declaration whose confirm read failed to the next pass; 0 is the control.
#
# A lap, on a pair (A the first of MXFS_NODE_LIST, B the last): form it fresh
# (MXFS_FORCE_PREP=1 run.sh <configuration> prep_cluster), check both are mounted, write a marker
# into each node's kernel log, set A's dl_hb_confirm_required to the arm (HBU_CONFIRM, default 1)
# and read it back, then hold A's dbg_hb_monitor_unread=1 for HBU_HOLD_S seconds (default 40): A's
# monitor table read and death-confirm read fail as timed out with no command issued, while A's
# own beat and every other read go on.  An idle pair's pass is a beat plus the 2 s sleep, so the
# stale count (6 checks, 12 s window) comes due on B's slot about 15 s in.  Then the knob is cleared
# and A's dl_hb_confirm_required put back to 1, B writes, syncs and reads back a file, and both
# nodes' kernel logs from their markers are kept.  A pair has one peer, so any death A declares in
# the window is a declaration of B, which is alive throughout.
#
#   EXPOSED        A's injected reads (dbg_hb_monitor_unread_n) number at least 7 (six counted
#                  passes and one confirm) AND the count came due on B's slot: the fix arm shows it
#                  as P-HB-CONFIRM-UNREAD, the control as the declaration itself
#   REPRODUCED     control (HBU_CONFIRM=0): A declared B dead ('is no longer responding')
#   NOT-REPRODUCED control: exposed reads, no declaration, no P-HB-CONFIRM-UNREAD (the count never
#                  came due, which refutes the record's reading of the code)
#   PASS           fix: A held the declaration (P-HB-CONFIRM-UNREAD), declared nothing, and B is
#                  still mounted, wrote and read its file, and logged no self-fence or shutdown
#   FAIL           fix: A declared B dead, or B was fenced or shut down, or B's write failed
#   VACUOUS        the injection did not run (fewer than 7 injected reads), or the fix arm never
#                  logged P-HB-CONFIRM-UNREAD
#   ABORT          the pair could not be formed, a node was not mounted, or a knob did not read back
#
# Bound: prep_cluster (run.sh's own 300 s; 28-42 s measured for a 2-node prep) + the knob reads and
# markers (~10 s) + the hold (HBU_HOLD_S, 40 s) + 10 s for a pass after the clear + B's write and
# the log fetch (~20 s): a caller bounds the lap at 380 s.
#
# Usage: tests/hb_unread_confirm_lap.sh <label> <configuration>
#        (MXFS_NODE_LIST=A,B and MXFS_GROUP exported; HBU_CONFIRM=0|1, HBU_HOLD_S)
# Leaves the pair mounted on the fix arm; on the control B is fenced and the next prep re-forms it.
# Exit: 0 PASS or REPRODUCED, 1 FAIL or NOT-REPRODUCED, 2 ABORT or VACUOUS.
set -u
LABEL=${1:?label}
CONFIG=${2:?configuration}
cd "$(dirname "$0")/.." || exit 2
NODES=${MXFS_NODE_LIST:?MXFS_NODE_LIST}
A=${NODES%%,*}; B=${NODES##*,}
ARM=${HBU_CONFIRM:-1}
HOLD_S=${HBU_HOLD_S:-40}
case "$ARM" in 0|1) ;; *) echo "LAP hbu ABORT: HBU_CONFIRM must be 0 or 1 ($ARM)"; exit 2 ;; esac
[ "$A" != "$B" ] || { echo "LAP hbu ABORT: MXFS_NODE_LIST names one node ($NODES)"; exit 2; }
EV=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_hbunread_$LABEL
mkdir -p "$EV" || exit 2
P=/sys/module/mxfs/parameters
on() { timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" < /dev/null 2>/dev/null; }
echo "LAP hbu start $(date -u +%FT%TZ) label=$LABEL at=$CONFIG A=$A B=$B arm=dl_hb_confirm_required=$ARM hold_s=$HOLD_S evidence=$EV"

prep=$(MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" ${MXFS_GROUP:+--group "$MXFS_GROUP"} prep_cluster < /dev/null 2>&1)
rc=$?
echo "$prep" > "$EV/prep.log"
[ "$rc" = 0 ] || { echo "LAP hbu ABORT: prep_cluster rc=$rc: $(echo "$prep" | tail -2 | tr '\n' ' ' | cut -c1-240)"; exit 2; }

for n in "$A" "$B"; do
    v=$(on 20 "$n" "echo HBU_STATE m=\$(grep -c ' mxfs ' /proc/mounts) unread=\$(cat $P/dbg_hb_monitor_unread) held=\$(cat $P/dl_hb_confirm_held_n) srcversion=\$(cat /sys/module/mxfs/srcversion); echo 'MXFS-HBU-MARK $LABEL start' > /dev/kmsg" | grep -a '^HBU_STATE ' | tail -1)
    echo "  STATE $n $v"
    case "$v" in *' m=1 unread=0 held='[0-9]*' srcversion='?*) ;; *) echo "LAP hbu ABORT: $n is not one mounted node of a build carrying the knobs ($v)"; exit 2 ;; esac
done

v=$(on 20 "$A" "echo $ARM > $P/dl_hb_confirm_required && echo HBU_ARM \$(cat $P/dl_hb_confirm_required) n0=\$(cat $P/dbg_hb_monitor_unread_n) held0=\$(cat $P/dl_hb_confirm_held_n)" | grep -a '^HBU_ARM ' | tail -1)
echo "  ARM $A $v"
case "$v" in "HBU_ARM $ARM n0="[0-9]*' held0='[0-9]*) ;; *) echo "LAP hbu ABORT: $A did not read back dl_hb_confirm_required=$ARM ($v)"; exit 2 ;; esac
n0=$(echo "$v" | sed 's/.*n0=\([0-9]*\).*/\1/'); held0=$(echo "$v" | sed 's/.*held0=\([0-9]*\).*/\1/')

t0=$(date +%s)
v=$(on 20 "$A" "echo 1 > $P/dbg_hb_monitor_unread && echo HBU_INJECT \$(cat $P/dbg_hb_monitor_unread)" | grep -a '^HBU_INJECT ' | tail -1)
echo "  INJECT on $A at $(date -u +%T): $v"
[ "$v" = "HBU_INJECT 1" ] || { on 20 "$A" "echo 0 > $P/dbg_hb_monitor_unread; echo 1 > $P/dl_hb_confirm_required"; echo "LAP hbu ABORT: $A did not arm dbg_hb_monitor_unread ($v)"; exit 2; }
sleep "$HOLD_S"
# clearing is retried: a knob left armed blinds A's monitor for good
for i in 1 2 3; do
    v=$(on 20 "$A" "echo 0 > $P/dbg_hb_monitor_unread; echo 1 > $P/dl_hb_confirm_required; echo HBU_CLEAR u=\$(cat $P/dbg_hb_monitor_unread) c=\$(cat $P/dl_hb_confirm_required) n=\$(cat $P/dbg_hb_monitor_unread_n) held=\$(cat $P/dl_hb_confirm_held_n)" | grep -a '^HBU_CLEAR ' | tail -1)
    case "$v" in 'HBU_CLEAR u=0 c=1 '*) break ;; esac
    sleep 2
done
echo "  CLEAR on $A after $(( $(date +%s) - t0 )) s: $v"
case "$v" in 'HBU_CLEAR u=0 c=1 '*) ;; *) echo "LAP hbu ABORT: could not clear dbg_hb_monitor_unread on $A ($v); clear it by hand before any other lap uses $A"; exit 2 ;; esac
n1=$(echo "$v" | sed 's/.*n=\([0-9]*\).*/\1/'); held1=$(echo "$v" | sed 's/.*held=\([0-9]*\).*/\1/')
injected=$(( n1 - n0 )); heldn=$(( held1 - held0 ))
sleep 10

bw=$(on 30 "$B" "f=/mnt/shared/.hbu_$LABEL; echo $LABEL > \$f && sync && r=\$(cat \$f) && rm -f \$f && echo HBU_BWRITE ok=\$([ \"\$r\" = $LABEL ] && echo 1 || echo 0) m=\$(grep -c ' mxfs ' /proc/mounts) || echo HBU_BWRITE ok=0 m=\$(grep -c ' mxfs ' /proc/mounts)" | grep -a '^HBU_BWRITE ' | tail -1)
echo "  B $B $bw"
for n in "$A" "$B"; do
    on 30 "$n" "dmesg | awk '/MXFS-HBU-MARK $LABEL start/ {f=1} f'" > "$EV/${n}_kmsg.txt"
done
akm=$EV/${A}_kmsg.txt; bkm=$EV/${B}_kmsg.txt
[ -s "$akm" ] && [ -s "$bkm" ] || { echo "LAP hbu ABORT: a kernel log from its marker came back empty (A $(wc -l < "$akm") lines, B $(wc -l < "$bkm") lines)"; exit 2; }
decl=$(grep -a -c 'is no longer responding' "$akm")
cu=$(grep -a -c 'P-HB-CONFIRM-UNREAD' "$akm")
bfence=$(grep -a -c -E 'P131-SELF-FENCE|SLOT_TAKEOVER|Fenced by the cluster|Shutting down filesystem|P290-AUTH-CLOSED' "$bkm")
echo "  MEASURED injected=$injected confirm_held=$heldn a_declarations=$decl a_confirm_unread_lines=$cu b_fence_or_shutdown_lines=$bfence"
grep -a -m3 'is no longer responding' "$akm" | cut -c1-240 | sed 's/^/  A: /'
grep -a -m2 'P-HB-CONFIRM-UNREAD' "$akm" | cut -c1-240 | sed 's/^/  A: /'
grep -a -m3 -E 'P131-SELF-FENCE|SLOT_TAKEOVER|Fenced by the cluster|P290-AUTH-CLOSED' "$bkm" | cut -c1-240 | sed 's/^/  B: /'

[ "$injected" -ge 7 ] || { echo "LAP hbu VACUOUS: only $injected monitor reads were injected on $A (7 needed) evidence=$EV"; exit 2; }
if [ "$ARM" = 0 ]; then
    if [ "$decl" -gt 0 ]; then
        echo "EXPOSED: the count came due on B's slot (A declared it)"
        echo "LAP hbu REPRODUCED: with dl_hb_confirm_required=0, $A declared live $B dead on its own failed reads ($decl declaration line(s), $bfence fence/shutdown line(s) on B) evidence=$EV"
        exit 0
    fi
    echo "LAP hbu NOT-REPRODUCED: $injected injected reads and no declaration by $A (confirm_unread lines $cu) evidence=$EV"
    exit 1
fi
case "$bw" in 'HBU_BWRITE ok=1 m=1') bok=1 ;; *) bok=0 ;; esac
if [ "$decl" -gt 0 ] || [ "$bfence" -gt 0 ] || [ "$bok" = 0 ]; then
    echo "LAP hbu FAIL: with dl_hb_confirm_required=1, declarations=$decl B fence/shutdown lines=$bfence B write [$bw] evidence=$EV"
    exit 1
fi
[ "$cu" -gt 0 ] && [ "$heldn" -gt 0 ] || { echo "LAP hbu VACUOUS: the count never came due on B's slot (no P-HB-CONFIRM-UNREAD, confirm_held=$heldn) evidence=$EV"; exit 2; }
echo "EXPOSED: the count came due on B's slot ($heldn held confirm(s))"
echo "LAP hbu PASS: with dl_hb_confirm_required=1, $A held $heldn declaration(s) on failed confirm reads and declared nothing; $B stayed mounted and wrote [$bw] evidence=$EV"
exit 0
