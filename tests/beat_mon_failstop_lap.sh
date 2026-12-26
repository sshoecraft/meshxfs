#!/bin/bash
# beat_mon_failstop_lap.sh <arm 0|1> <label> — the beat split's monitor fail-stop:
# does a heartbeat monitor that stops making progress stop the lease, and does a
# short stop leave the node alone?
#
# D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN.  With
# dl_hb_beat_thread=1 the beat renews on its own thread and holds the monitor to a
# progress stamp: a monitor stalled past its step bound (6-8 s at the 8 s lease) on
# a non-lock wait must make the beat withhold (P-HB-MON-STUCK), so the node's lease
# runs out one lease after the monitor's last progress and the node fail-stops
# before its peers fence it; one that comes back in time must let the beat resume
# (P-HB-MON-RESUMED).  dl_inject_hb_pause_ms cannot test this under the split (it
# pauses the beat thread), so the lap uses the monitor-only injector
# dl_inject_hb_mon_pause_ms (P-DL-INJECT-MON-PAUSE phase=start|end; the start line
# carries beat_split=0|1, the in-window arm witness, and bound_ms, lease_ms,
# window_ms; the end line last_ok_rel_ms and deadline_rel_ms, from the pause's start).
#
# On a prepared 4-node pool cluster whose prep loaded the arm
# (MXFS_EXTRA_MODARGS="dl_hb_beat_thread=<arm>" on the prep line; checked on every node):
#   0  followers (dmesg --follow --time-format iso, so lines carry wall time) and a
#      write load on all four (one file per node, a line "<node> <i> <epoch_ms>"
#      appended and fsynced every 200 ms, the epoch taken BEFORE the write)
#   1  SHORT: the victim V (the fourth node) pauses its monitor SHORT_MS (4000), under
#      the bound: nothing may change (the false-trip check)
#   2  MID: V pauses MID_MS (9000), past the bound but resuming before the death
#      window: the beat must withhold and then resume, nobody fences
#   3  LONG: V pauses LONG_MS (30000), past the death window: the beat withholds, V's
#      lease runs out and its authority closes, the peers declare V dead and fence it
#      only after V's own write deadline, and recover its slice
#   4  the load stops; every node's file is read back on another node and must hold
#      every line its writer fsynced (V's too, through the peers' replay); V's file
#      may hold no line whose epoch is after V's write deadline; all unmount; chk
# Each step checks its pauses against the line's own bound_ms and window_ms; a pause
# that does not straddle what it must is VACUOUS for that step, never graded.
# GRADED (both arms): kernel faults (BUG:/Oops/general protection/blocked for more
#   than) FAIL; a read-back short of the writer's fsynced count FAIL (lost data); a
#   line in V's file written after V's deadline FAIL (INTEGRITY); chk not clean FAIL;
#   a node that does not unmount FAIL.
# GRADED, arm 1:
#   SHORT  any P-HB-MON-STUCK, P290-AUTH-SUSPENDED, closure on V, or a peer declaring
#          V dead: FAIL (a false trip)
#   MID    no P-HB-MON-STUCK, or no P-HB-MON-RESUMED after the pause's end, or a
#          closure on V, or a peer declaring V dead: FAIL
#   LONG   no P-HB-MON-STUCK; the end line's last_ok_rel_ms > bound_ms + 2000 (a beat
#          landed after the bound plus one I/O bound: renewal past the bound) or
#          deadline_rel_ms > lease_ms (the lease outlived the monitor's last progress
#          by more than one lease); no closure on V; no peer declaring V dead; a peer
#          declaring V dead before V's write deadline (wall clock, NTP-synced guests,
#          250 ms slack): each FAIL
# Arm 0 (the one thread, the control): a P-HB-MON-STUCK anywhere makes the lap
#   INVALID (exit 2); the same lines are counted and reported (the old shape).
# Exit: 0 PASS, 1 FAIL, 2 ABORT or INVALID, 3 VACUOUS (a step did not happen).
#
# Bound (derived): arm checks 4 x 20 + followers 4 x 35 + load start 4 x 30 + settle 5
# + SHORT (arm 20, start 15, pause+end 4+15, observe 20) + MID (arm 20, start 15,
# pause+end 9+15, resume 20, observe 20) + LONG (arm 20, start 15, pause+end 30+15,
# a peer's death declaration 60, recovery 90) + load stop and read-back 2 x 4 x 30 +
# four unmounts 4 x 70 + chk 70 + windows 4 x 30 = 1488, rounded to 1490 s.
set -u
ARM=${1:?arm 0|1}
LABEL=${2:?label}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT arm must be 0 or 1"; exit 2 ;; esac
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool 4'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
SHORT_MS=${SHORT_MS:-4000}; MID_MS=${MID_MS:-9000}; LONG_MS=${LONG_MS:-30000}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_bmf_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -ge 4 ] || { echo "RESULT: ABORT label=$LABEL needs four pool nodes ($MXFS_POOL_NODES)"; exit 2; }
N1=${NODES[0]}; N2=${NODES[1]}; N3=${NODES[2]}; V=${NODES[3]}
ALL=("$N1" "$N2" "$N3" "$V"); PEERS=("$N1" "$N2" "$N3")
MARK="BMF-$LABEL-$$"
KF=/root/bmf.$LABEL.$$.kmsg
P=/sys/module/mxfs/parameters
LD=bmf_$LABEL
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
SV=$(modinfo -F srcversion "${MXFS_KO:-./mxfs.ko}")
echo "BMF start $(date -u +%FT%TZ) label=$LABEL arm=$ARM nodes=${ALL[*]} victim=$V short=$SHORT_MS mid=$MID_MS long=$LONG_MS sv=$SV out=$OUT"

timed() { # <node> <bound> <file> <what> <cmd>
    measure "$1" "$2" "$3" '^RC=[0-9]+ MS=[0-9]+$' "$4" \
        "s=\$(date +%s%N); $5; rc=\$?; echo RC=\$rc MS=\$(( (\$(date +%s%N) - s) / 1000000 ))"
}
rcms() { grep -a '^RC=' "$1" | tail -1; }
since_mark_sum() { # <pattern> <node...>: matches from this lap's mark on, summed
    local pat=$1 n c s=0; shift
    for n in "$@"; do
        c=$(rs 15 "$n" "sed -n '/$MARK/,\$p' $KF | grep -ac '$pat'" | tr -dc '0-9')
        s=$(( s + ${c:-0} ))
    done
    echo "$s"
}
wait_count() { # <bound> <want> <pattern> <node...>: seconds until <want> matches, or none
    local b=$1 want=$2 pat=$3 t0; shift 3; t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt "$b" ]; do
        [ "$(since_mark_sum "$pat" "$@")" -ge "$want" ] && { echo $(( $(date +%s) - t0 )); return 0; }
        sleep 2
    done
    echo none
}
# the kernel-log follower, as kmsg_follow_start (tests/lib/rig.sh) but with wall-clock
# times on every line, so a peer's line can be ordered against the victim's deadline
iso_follow_start() { # <node>
    local h=$1 f="$OUT/kmsg_follow_$1.txt" i=0 n
    measure "$h" 20 "$f" '^FOLLOW_STARTED pid=[0-9]+$' "the kernel-log follower on $h" \
        "rm -f $KF $KF.pid; nohup dmesg --follow --time-format iso < /dev/null > $KF 2>/dev/null & echo \$! > $KF.pid; sleep 1; echo $MARK > /dev/kmsg; echo FOLLOW_STARTED pid=\$(cat $KF.pid)"
    while [ "$i" -lt 10 ]; do
        n=$(rs 15 "$h" "grep -acF -- '$MARK' $KF" | tr -dc '0-9')
        [ "${n:-0}" -ge 1 ] 2>/dev/null && return 0
        sleep 1; i=$((i + 1))
    done
    echo "RESULT: ABORT label=$LABEL stage=follow ($h: the follower does not carry the mark) evidence=$OUT"; exit 2
}
iso_ms() { # <kernel-log line>: its wall time in epoch ms, or empty
    local t=${1%% *}
    t=${t/,/.}
    date -u -d "$t" +%s%3N 2>/dev/null
}
field() { # <line> <name>: the value of name= on the line
    sed -n "s/.* $2=\(-\{0,1\}[0-9]*\).*/\1/p" <<<"$1"
}
load_start() { # <node>
    # The braces keep the '&' on the load alone.  Written as 'mkdir && rm &&
    # setsid ... &', the shell backgrounds the whole && list as one subshell whose
    # stdout is still the ssh channel and which waits on the endless loop, so ssh
    # never sees EOF: lapq_bmf1 printed LOAD_STARTED and then timed out (rc=124)
    # at this capture in every lap.
    measure "$1" 30 "$OUT/load_start_$1.txt" '^LOAD_STARTED ' "the write load on $1" \
        "mkdir -p $MNT/$LD && rm -f /root/$LD.stop /root/$LD.acked && { setsid nohup sh -c 'i=0; while [ ! -e /root/$LD.stop ]; do i=\$((i+1)); e=\$(date +%s%3N); echo \"$1 \$i \$e\" >> $MNT/$LD/$1 && sync -f $MNT/$LD/$1 && echo \$i > /root/$LD.acked; sleep 0.2; done' > /dev/null 2>&1 < /dev/null & echo LOAD_STARTED pid=\$!; }"
}
load_stop_into() { # <var> <node>
    measure "$2" 30 "$OUT/load_stop_$2.txt" '^ACKED=[0-9]+$' "the write load's stop on $2" \
        "touch /root/$LD.stop; sleep 1; echo ACKED=\$(cat /root/$LD.acked 2>/dev/null || echo 0)"
    printf -v "$1" '%s' "$(sed -n 's/^ACKED=//p' "$OUT/load_stop_$2.txt" | tail -1)"
}
pause_v() { # <step> <ms>: arm V's monitor pause; wait for its start and end lines (the k-th of each)
    local k=$1 ms=$2 st en
    measure "$V" 20 "$OUT/arm_pause_$k.txt" '^ARMED ' "the monitor pause on $V (step $k)" \
        "echo $ms > $P/dl_inject_hb_mon_pause_ms && echo ARMED pause=\$(cat $P/dl_inject_hb_mon_pause_ms)"
    grep -aq "^ARMED pause=$ms\$" "$OUT/arm_pause_$k.txt" || { echo "RESULT: ABORT label=$LABEL stage=arm-pause-$k evidence=$OUT"; exit 2; }
    st=$(wait_count 15 "$k" 'P-DL-INJECT-MON-PAUSE node .* phase=start' "$V")
    [ "$st" = none ] && { echo "RESULT: ABORT label=$LABEL stage=pause-$k-start (no P-DL-INJECT-MON-PAUSE start line on $V in 15 s: the monitor never reached its pass) evidence=$OUT"; exit 2; }
    en=$(wait_count $(( ms / 1000 + 15 )) "$k" 'P-DL-INJECT-MON-PAUSE node .* phase=end' "$V")
    echo "  step $k pause ${ms} ms on $V: start after ${st}s, end after ${en}s"
    [ "$en" = none ] && { echo "RESULT: ABORT label=$LABEL stage=pause-$k-end evidence=$OUT"; exit 2; }
}
vac=""; failed=""

# 0  arm check, the device, followers, load
for n in "${ALL[@]}"; do
    measure "$n" 20 "$OUT/arm_$n.txt" '^ARM ' "the module on $n" \
        "echo ARM sv=\$(cat /sys/module/mxfs/srcversion) beat_thread=\$(cat $P/dl_hb_beat_thread) monpause=\$(cat $P/dl_inject_hb_mon_pause_ms 2>/dev/null || echo absent) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    a=$(grep -a '^ARM ' "$OUT/arm_$n.txt" | tail -1); echo "  $n $a"
    [[ "$a" == *"sv=$SV beat_thread=$ARM monpause=0 mounted=1"* ]] || { echo "RESULT: ABORT label=$LABEL stage=arm ($n: build, arm, injector or mount not as the lap needs) evidence=$OUT"; exit 2; }
done
measure "$N1" 20 "$OUT/dev.txt" '^DEV=/dev/' "the device on $N1" \
    "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts"
DEV=$(grep -a '^DEV=' "$OUT/dev.txt" | head -1); DEV=${DEV#DEV=}
for n in "${ALL[@]}"; do iso_follow_start "$n"; done
for n in "${ALL[@]}"; do load_start "$n"; done
sleep 5

# 1  SHORT: under the bound
pause_v 1 "$SHORT_MS"
sleep 20
# 2  MID: past the bound, back before the death window
pause_v 2 "$MID_MS"
r=$(wait_count 20 1 'mxfs: P-HB-MON-RESUMED node' "$V")
echo "  step 2 P-HB-MON-RESUMED on $V: ${r}"
sleep 20
# 3  LONG: past the death window
pause_v 3 "$LONG_MS"
d=$(wait_count 60 1 'no longer responding\|P236-FENCE-INTENT ' "${PEERS[@]}")
rc3=$(wait_count 90 1 'mxfs: P163-RECOVERY-COMPLETE ' "${PEERS[@]}")
echo "  step 3 on the peers: a death or fence line after ${d}s, P163-RECOVERY-COMPLETE after ${rc3}s more"

# 4  stop the load, read every file back on another node, unmount, chk
for n in "${ALL[@]}"; do load_stop_into "ack_$n" "$n"; done
declare -A READER=([$N1]=$N2 [$N2]=$N1 [$N3]=$N1 [$V]=$N2)
for n in "${ALL[@]}"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF"
done
K="$OUT/kmsg_$V.txt"
# the three steps' lines on V, by order
mapfile -t STARTS < <(grep -a 'P-DL-INJECT-MON-PAUSE node .* phase=start' "$K")
mapfile -t ENDS < <(grep -a 'P-DL-INJECT-MON-PAUSE node .* phase=end' "$K")
[ "${#STARTS[@]}" = 3 ] && [ "${#ENDS[@]}" = 3 ] || { echo "RESULT: ABORT label=$LABEL stage=pause-lines (V shows ${#STARTS[@]} start and ${#ENDS[@]} end lines, not 3 and 3) evidence=$OUT"; exit 2; }
VID=$(sed -n 's/.*P-DL-INJECT-MON-PAUSE node \([0-9]*\) slot.*/\1/p' <<<"${STARTS[0]}")
VSLOT=$(sed -n 's/.*P-DL-INJECT-MON-PAUSE node [0-9]* slot \([0-9]*\) .*/\1/p' <<<"${STARTS[0]}")
for i in 0 1 2; do
    w=$(field "${STARTS[$i]}" beat_split)
    [ "$w" = "$ARM" ] || { echo "RESULT: INVALID label=$LABEL arm=$ARM: step $((i+1))'s start line says beat_split=$w evidence=$OUT"; exit 2; }
done
DL_MS=""   # V's write deadline in the LONG step, wall clock
st3=$(iso_ms "${STARTS[2]}"); drel3=$(field "${ENDS[2]}" deadline_rel_ms)
[ -n "$st3" ] && [ -n "$drel3" ] && DL_MS=$(( st3 + drel3 ))
echo "  victim node=$VID slot=$VSLOT; LONG step deadline (wall) ${DL_MS:-unknown}"

for w in "${ALL[@]}"; do
    r=${READER[$w]}; a=ack_$w
    measure "$r" 30 "$OUT/readback_$w.txt" '^LINES=[0-9]+ LAST=' "the read-back of $w's file on $r" \
        "f=$MNT/$LD/$w; echo LINES=\$(grep -c '^$w ' \$f 2>/dev/null) LAST=\$(tail -1 \$f 2>/dev/null | awk '{print \$2}') AFTER_DL=\$(awk -v t='${DL_MS:-0}' '\$1==\"$w\" && t>0 && \$3>t+250' \$f 2>/dev/null | wc -l) FIRST_AFTER=[\$(awk -v t='${DL_MS:-0}' '\$1==\"$w\" && t>0 && \$3>t+250' \$f 2>/dev/null | head -1)]"
    rb=$(grep -a '^LINES=' "$OUT/readback_$w.txt" | tail -1)
    lines=$(sed -n 's/^LINES=\([0-9]*\) .*/\1/p' <<<"$rb")
    echo "  read-back of $w on $r: $rb (writer acked ${!a})"
    [ "${lines:-0}" -ge "${!a:-0}" ] || failed="$failed $w's file holds ${lines:-0} lines on $r, its writer fsynced ${!a};"
    if [ "$w" = "$V" ]; then
        after=$(sed -n 's/.* AFTER_DL=\([0-9]*\) .*/\1/p' <<<"$rb")
        [ -z "$DL_MS" ] && vac="$vac v-deadline-unknown;"
        [ "${after:-0}" = 0 ] || failed="$failed INTEGRITY: $after line(s) in $V's file written after its write deadline ($rb);"
    fi
done
for n in "${PEERS[@]}" "$V"; do
    timed "$n" 70 "$OUT/umount_end_$n.txt" "the final unmount on $n" "grep -q ' $MNT mxfs ' /proc/mounts && timeout 60 umount $MNT; ! grep -q ' $MNT mxfs ' /proc/mounts"
    grep -aq '^RC=0 ' "$OUT/umount_end_$n.txt" || failed="$failed $n did not unmount: $(rcms "$OUT/umount_end_$n.txt");"
done
measure "$N1" 70 "$OUT/chk.txt" '^CHK_RC=[0-9]+$' "chk_mxfs on $N1" "timeout 60 /src/mxfs/tools/chk_mxfs -v $DEV 2>&1; echo CHK_RC=\$?"
echo "  chk: $(grep -a '^CHK_RC=\|^chk_mxfs: ' "$OUT/chk.txt" | tr '\n' ' ')"
grep -aq '^chk_mxfs: filesystem clean$' "$OUT/chk.txt" && grep -aq '^CHK_RC=0$' "$OUT/chk.txt" || failed="$failed chk_mxfs not clean;"
for n in "${ALL[@]}"; do
    rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid /root/$LD.stop /root/$LD.acked; echo 0 > $P/dl_inject_hb_mon_pause_ms" > /dev/null
done

# grading, from the windows
fault_total=0
for n in "${ALL[@]}"; do
    count_file_into f "$OUT/kmsg_$n.txt" 'BUG:\|Oops\|general protection\|blocked for more than'
    fault_total=$((fault_total + f))
done
[ "$fault_total" = 0 ] || failed="$failed kernel faults=$fault_total;"
# V's lines per step: a line belongs to the step whose start line it follows
stepcount() { # <step 1..3> <pattern>: V's matches inside that step
    awk -v k="$1" -v pat="$2" '/P-DL-INJECT-MON-PAUSE node .* phase=start/ {s++} s==k && $0 ~ pat {c++} END {print c+0}' "$K"
}
# the peers' death or fence lines naming V, with their wall time
PEERDEATH="node $VID (slot $VSLOT \|node in slot $VSLOT is no longer\|P236-FENCE-INTENT slot=$VSLOT victim=$VID "
peer_first_ms() { # <from-ms> <to-ms>: the first peer death/fence line for V in [from, to), epoch ms, or empty
    local n l t best=""
    for n in "${PEERS[@]}"; do
        while IFS= read -r l; do
            t=$(iso_ms "$l"); [ -n "$t" ] || continue
            [ "$t" -ge "$1" ] && [ "$t" -lt "$2" ] || continue
            { [ -z "$best" ] || [ "$t" -lt "$best" ]; } && best=$t
        done < <(grep -a "no longer responding\|P236-FENCE-INTENT " "$OUT/kmsg_$n.txt" | grep -a -- "$PEERDEATH")
    done
    echo "$best"
}
st1=$(iso_ms "${STARTS[0]}"); st2=$(iso_ms "${STARTS[1]}")
FAR=$(( $(date +%s) * 1000 + 3600000 ))
# Every event is matched on its own tag ('mxfs: <TAG> node'), never as a bare
# substring: P-HB-MONSLOW's prose names '(P-HB-MON-STUCK)' and a 4 s SHORT pause
# makes it print, so a bare match would grade arm 1's SHORT step a false trip and
# arm 0 INVALID (the same trap misgraded lapq_bwc4 in tests/bwc_ab_grade.py).
CLOSE_RE='mxfs: (P290-AUTH-CLOSED|P236-SELF-FENCE|P131-SELF-FENCE) node'
stuck_any=$(grep -ac 'mxfs: P-HB-MON-STUCK node' "$K")
for k in 1 2 3; do
    s=${STARTS[$((k-1))]}; e=${ENDS[$((k-1))]}
    bound=$(field "$s" bound_ms); lease=$(field "$s" lease_ms); win=$(field "$s" window_ms); ms=$(field "$s" ms)
    stk=$(stepcount $k 'mxfs: P-HB-MON-STUCK node'); res=$(stepcount $k 'mxfs: P-HB-MON-RESUMED node')
    sus=$(stepcount $k 'mxfs: P290-AUTH-SUSPENDED node'); ares=$(stepcount $k 'mxfs: P290-AUTH-RESUMED node'); clo=$(stepcount $k "$CLOSE_RE")
    case $k in 1) from=$st1; to=$st2 ;; 2) from=$st2; to=$st3 ;; 3) from=$st3; to=$FAR ;; esac
    pd=$(peer_first_ms "${from:-0}" "${to:-0}")
    lok=$(field "$e" last_ok_rel_ms); drel=$(field "$e" deadline_rel_ms)
    echo "  step $k on $V: pause=$ms bound_ms=$bound lease_ms=$lease window_ms=$win mon_stuck=$stk mon_resumed=$res auth_suspended=$sus auth_resumed=$ares closures=$clo last_ok_rel_ms=$lok deadline_rel_ms=$drel peer_death_ms=${pd:-none}${DL_MS:+ v_deadline_ms=$DL_MS}"
    case $k in
    1) [ "$ms" -le $(( bound - 1500 )) ] || { vac="$vac short-pause-not-under-bound($ms vs $bound);"; continue; } ;;
    2) [ "$ms" -ge $(( bound + 1000 )) ] && [ $(( ms + 2500 )) -le "$win" ] || { vac="$vac mid-pause-not-between-bound-and-window($ms vs $bound,$win);"; continue; } ;;
    3) [ "$ms" -ge $(( win + 4000 )) ] || { vac="$vac long-pause-not-past-window($ms vs $win);"; continue; } ;;
    esac
    [ "$ARM" = 1 ] || continue
    case $k in
    1) [ "$stk" = 0 ] && [ "$sus" = 0 ] && [ "$clo" = 0 ] && [ -z "$pd" ] || failed="$failed SHORT false trip (mon_stuck=$stk suspended=$sus closures=$clo peer_death=${pd:-none});" ;;
    2) [ "$stk" -ge 1 ] || failed="$failed MID no P-HB-MON-STUCK (the beat did not withhold);"
       [ "$res" -ge 1 ] || failed="$failed MID no P-HB-MON-RESUMED (the beat did not resume);"
       [ "$clo" = 0 ] || failed="$failed MID closure on $V x$clo;"
       [ -z "$pd" ] || failed="$failed MID a peer declared $V dead;" ;;
    3) [ "$stk" -ge 1 ] || failed="$failed LONG no P-HB-MON-STUCK;"
       [ -n "$lok" ] && [ "$lok" -le $(( bound + 2000 )) ] || failed="$failed LONG a beat landed at last_ok_rel_ms=$lok, past bound_ms+2000;"
       [ -n "$drel" ] && [ "$drel" -le "$lease" ] || failed="$failed LONG deadline_rel_ms=$drel past lease_ms=$lease;"
       [ "$clo" -ge 1 ] || failed="$failed LONG $V's authority never closed;"
       if [ -z "$pd" ]; then failed="$failed LONG no peer declared $V dead;"
       elif [ -n "$DL_MS" ] && [ "$pd" -lt $(( DL_MS - 250 )) ]; then failed="$failed LONG a peer declared $V dead at $pd, before its write deadline $DL_MS;"
       fi ;;
    esac
done
if [ "$ARM" = 0 ] && [ "$stuck_any" != 0 ]; then
    echo "RESULT: INVALID label=$LABEL arm=0: $stuck_any P-HB-MON-STUCK line(s) on the one thread evidence=$OUT"; exit 2
fi
if [ -n "$failed" ]; then echo "RESULT: FAIL label=$LABEL arm=$ARM:$failed vacuous=[${vac# }] wall=$(el)s evidence=$OUT"; exit 1; fi
if [ -n "$vac" ]; then echo "RESULT: VACUOUS label=$LABEL arm=$ARM steps not graded:$vac wall=$(el)s evidence=$OUT"; exit 3; fi
echo "RESULT: PASS label=$LABEL arm=$ARM wall=$(el)s evidence=$OUT"
