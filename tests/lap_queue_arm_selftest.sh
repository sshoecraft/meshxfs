#!/bin/bash
# tests/lap_queue_arm_selftest.sh — prove a lap queue's ARM (tests/lap_queue.sh '#@arm begin <name>' / '#@arm end')
# holds the host-load lock (tests/lib/host_load_lock.sh, ARMS) from the arm's first lap to its last, off the rig.
# Every case runs the real tests/lap_queue.sh and the real lock library on a private lock (HOSTLOAD_LOCK_BASE, a
# mktemp path, one per case: never the live /run/lock one) with its log, consoles and wait files in the same mktemp
# directory (LAPQ_EVIDENCE_DIR); the laps are scripts that sleep and stamp their start and end.  No node, no VM, no load.
#
# WHY.  Taken per lap, the lock kept a loader from STARTING beside another lane's lap, but a queue arm that keeps its
# cluster mounted across laps sat mounted and idle while its next lap waited behind the loader, and the write storm
# reset the guests' iSCSI sessions under it (lapq_cq1 lap 6 voided an arm of lapq_rcl3 and of lapq_dpf1, 2026-11-23:
# D-HOST-LOAD-LOCK-LEAVES-MULTI-LAP-ARMS-MOUNTED-UNDER-ANOTHER-LANES-STORM).
#
# Exits 0 only if every one of these is observed (each prints PASS or FAIL with its numbers):
#   control_no_arm       the rcl3 arm's five laps queued WITHOUT '#@arm' lines, and a loader (lapq_cq1 lap 6's line)
#                        asking during the first lap: the loader is granted between two of the laps (the defect, in
#                        miniature: it ran while that "arm" was still mid-way)
#   mid_arm_exclusive    the same laps as an arm, carrying lapq_rcl3.queue's real bounds (3420 with a 2400 s
#                        configuration-lock wait, 480, 60, 740, 60): the queue sums them to bounds=4760s hold=8740s;
#                        the same loader line, carrying lapq_cq1 lap 6's real bound (2073, so hold 2373 s), asking
#                        during the arm's first lap with the wait cap tests/lap_queue.sh derives for it then, is granted
#                        after the arm's LAST lap ends and not before, is not aborted (its cap covers the arm's hold),
#                        names the arm in its console's 'waits' line; every lap of the arm ran under the arm's hold
#                        (HOSTLOAD_LOCK_HELD=shared); the arm's wait is charged once (lap 1's wait file, waited=0 after);
#                        the shared lap queued after the arm waits for the loader (loaders keep their order)
#   arm_under_exclusive  an arm asking while an exclusive holder runs starts only after the holder lets go; its console
#                        names the holder; its wait is in its first lap's wait file within 2 s of the delay
#   no_overtake_in_turn  arm 1 waits for an exclusive holder and is granted in the turn its end opens; a loader asking
#                        after arm 1 waits for arm 1's last lap; a second arm asking INSIDE that turn, while the loader
#                        waits, starts only after the loader has run (a turn admits a shared lap ahead of a waiting
#                        loader; it must not admit an arm); and in the control round first (HOSTLOAD_ARM_ORDER=0, arms
#                        ordered as any shared lap) arm 2 does start ahead of the loader, so the case can fail
#   killed_lap_releases  an arm whose middle lap is ended at its bound (rc=124) runs its last lap and lets go: a loader
#                        waiting behind it is granted after the last lap
#   queue_term_releases  the queue running an arm is sent TERM mid-lap: it exits, the hold stays while that lap runs on
#                        (never unlocked), then goes; a loader waiting is granted after that lap ends; the arm's next
#                        lap never runs; the queue log says the arm was left to its holder
#   queue_kill_releases  the same with SIGKILL (no trap runs): the holder process lets go once the lap ends, and its
#                        record is gone
#   parse_refusals       nested arms, an end with no begin, a begin with no end, an empty arm and a loader inside an arm
#                        are each refused (exit 2) before any lap runs
#   and no lock record is left behind by any case.
# HOSTLOAD_LOCK_LIB: the library under test (default the tree's; a staged copy can be proved before it replaces the
# live file, which every running queue's laps execute).
# BUDGET: the laps' sleeps sum per case to 17 s, 17 s, 4 s, 2 x 15 s, 7 s, 6 s, 6 s (with tests/lap_queue.sh's ~1.1 s
# host census before each lap: 24, 24, 7, 2 x 22, 11, 8, 8 s): ~126 s; measured 112 s before the control round.  Each
# queue and taker runs under `timeout` derived from its own case (its sleeps + censuses + 15-30 s), so a deadlock fails
# a check instead of hanging the test.
set -u
cd "$(dirname "$0")/.." || exit 2
. tests/lib/lap_wait_bound.sh
TMP=$(mktemp -d "${TMPDIR:-/tmp}/lq_arm_selftest.XXXXXX") || exit 2
export LAPQ_EVIDENCE_DIR=$TMP/ev
mkdir -p "$LAPQ_EVIDENCE_DIR"
unset HOSTLOAD_LOCK HOSTLOAD_LOCK_HELD HOSTLOAD_LOCK_MAX_WAIT_S HOSTLOAD_LOCK_HOLD_S HOSTLOAD_LOCK_SELF MXFS_LAP_WAIT_FILE \
      MXFS_LAPQ_LABEL MXFS_LAPQ_LAP MXFS_CONFIG_LOCK_WAIT_S HOSTLOAD_TURN_DIV HOSTLOAD_LOADER_ORDER HOSTLOAD_LOCK_ARM \
      LAPQ_WAIT_BOUND MXFS_POOL_NODES MXFS_NODE_LIST
L=${HOSTLOAD_LOCK_LIB:-tests/lib/host_load_lock.sh}
export HOSTLOAD_LOCK_LIB=$L
EVT=$TMP/events
: > "$EVT"
export ARMST_EVT=$EVT
fails=0

ok()  { echo "PASS $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
ev()  { awk -v n="$1" -v k="$2" '$1 == n && $2 == k {print $3; exit}' "$EVT"; }   # <name> <start|end>
evf() { awk -v n="$1" -v k="$2" '$1 == n && $2 == k {print $4; exit}' "$EVT"; }   # <name> start: its held= field
ge()  { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a != "" && b != "" && a + 0 >= b + 0 - 0.05)}'; }  # a >= b (50 ms slack)
lt()  { awk -v a="$1" -v b="$2" 'BEGIN {exit !(a != "" && b != "" && a + 0 < b + 0)}'; }
qlog() { cat "$LAPQ_EVIDENCE_DIR/lapq_$1.log" 2>/dev/null; }
con() { cat "$LAPQ_EVIDENCE_DIR/lapq_$1_$2.console" 2>/dev/null; }
case_lock() { export HOSTLOAD_LOCK_BASE=$TMP/lock_$1; }   # a fresh lock per case: no turn or record carries over
# runq <label> <queue file> <timeout s>: a queue in the background; its rc in $TMP/<label>.rc
runq() { ( timeout "$3" tests/lap_queue.sh "$1" "$2" > "$TMP/$1.out" 2>&1; echo $? > "$TMP/$1.rc" ) & }
# taker <name> <mode> <sleep s> <timeout s> [env...]: the lock taken by hand, as with_host_load.sh takes it
taker() {
    local name=$1 mode=$2 s=$3 to=$4
    shift 4
    ( env HOSTLOAD_LOCK_HOLD_S=$(( ${s%.*} + 2 )) "$@" timeout "$to" "$L" with "$mode" "$name" \
          bash -c "echo \"$name start \$(date +%s.%N)\" >> $EVT; sleep $s; echo \"$name end \$(date +%s.%N)\" >> $EVT" \
          > "$TMP/$name.out" 2>&1; echo $? > "$TMP/$name.rc" ) &
}
records() { ls "$HOSTLOAD_LOCK_BASE.d/holders" "$HOSTLOAD_LOCK_BASE.d/waiting" 2>/dev/null | grep -c '^[0-9]'; }

# the laps: a lap that sleeps, and a loader marked as tests/with_host_load.sh is (it takes the lock exclusive itself)
LAP=$TMP/armlap.sh LDR=$TMP/armloader.sh
cat > "$LAP" <<'EOF'
#!/bin/bash
# <name> <sleep s>: a lap; its start (with the hold it runs under) and end in the event file
echo "$1 start $(date +%s.%N) held=${HOSTLOAD_LOCK_HELD:-none}" >> "$ARMST_EVT"
sleep "$2"
echo "$1 end $(date +%s.%N)" >> "$ARMST_EVT"
echo "RESULT: PASS armlap $1"
EOF
cat > "$LDR" <<'EOF'
#!/bin/bash
# host_load_lock: self
if [ "${HOSTLOAD_LOCK_SELF:-}" != "$0" ]; then
    exec "$HOSTLOAD_LOCK_LIB" with exclusive "armloader $1${MXFS_LAPQ_LABEL:+ lapq_$MXFS_LAPQ_LABEL lap ${MXFS_LAPQ_LAP:-?}}" "$0" "$@"
fi
echo "$1 start $(date +%s.%N) held=${HOSTLOAD_LOCK_HELD:-none}" >> "$ARMST_EVT"
sleep "$2"
echo "$1 end $(date +%s.%N)" >> "$ARMST_EVT"
echo "RESULT: PASS armloader $1"
EOF
chmod +x "$LAP" "$LDR"

# lapq_rcl3.queue's arm (lines 37-41: tree walk, hold, switches, volume check, disarm), its bounds and lock wait as
# written there; only the commands are the sleeping lap.  Summed bounds 4760 s; hold = each lap's ceiling (bound +
# configuration-lock wait + 240 + 60) + 16 s (census, start): 6136 + 796 + 376 + 1056 + 376 = 8740 s.
rcl3_laps() {  # <prefix>
    printf '3420 RM_BOUND_S=1200 MXFS_CONFIG_LOCK_WAIT_S=2400 %s %s_tw 4 < /dev/null\n' "$LAP" "$1"
    printf '480 %s %s_hold 1 < /dev/null\n' "$LAP" "$1"
    printf '60 %s %s_arm 1 < /dev/null\n' "$LAP" "$1"
    printf '740 REMOUNT=1 %s %s_vc 2 < /dev/null\n' "$LAP" "$1"
    printf '60 %s %s_disarm 1 < /dev/null\n' "$LAP" "$1"
}
# lapq_cq1 lap 6's loader line: bound 2073, no configuration-lock wait on the line, so its hold is 2073 + 300 = 2373 s
# (lapq_cq1.log: 'bound=2073s ceiling=8020s ... wait_cap=5647s')
cq1_loader() { printf '2073 LOAD=1 HOSTLOAD_SHAPE=32:1024:1024:write:450 %s %s 2 < /dev/null\n' "$LDR" "$1"; }

# --- control_no_arm and mid_arm_exclusive -------------------------------------------------------------------------------
rcl_case() {  # <C|A> <arm 0|1>
    local p=$1 arm=$2 q=$TMP/q_$1 ql=$TMP/ql_$1
    case_lock "$p"
    { [ "$arm" = 1 ] && echo '#@arm begin f1'; rcl3_laps "$p"; [ "$arm" = 1 ] && echo '#@arm end'
      printf '480 %s %s_post 1 < /dev/null\n' "$LAP" "$p"; } > "$q"
    cq1_loader "${p}_L" > "$ql"
    runq "arm$p" "$q" 60
    sleep 2.5
    echo "${p}_L asked $(date +%s.%N)" >> "$EVT"
    runq "ldr$p" "$ql" 60
    wait
}
rcl_case C 0
rcl_case A 1
# control: the loader got in between two laps of what would be an arm
if [ "$(cat "$TMP/ldrC.rc")" = 0 ] && ge "$(ev C_L start)" "$(ev C_tw end)" && lt "$(ev C_L start)" "$(ev C_disarm end)"; then
    ok "control_no_arm: without '#@arm' the loader asking at $(ev C_L asked) (during C_tw, $(ev C_tw start)-$(ev C_tw end)) ran at $(ev C_L start), before the 'arm''s last lap ended ($(ev C_disarm end)): the defect, in miniature"
else bad "control_no_arm (the control did not reproduce): ldr rc=$(cat "$TMP/ldrC.rc") C_L $(ev C_L start)-$(ev C_L end) C_tw end $(ev C_tw end) C_disarm end $(ev C_disarm end) | $(qlog ldrC | tr '\n' '|' | cut -c1-400)"; fi
# the arm
aw=$(qlog armA | grep -a 'QUEUE arm=f1 laps=1-5 asking' | head -1)
lw=$(qlog ldrA | grep -a 'QUEUE lap=1 starting' | sed -n 's/.* wait_cap=\([0-9]*\)s.*/\1/p')
agrant=$(qlog armA | grep -ac 'QUEUE arm=f1 granted after')
arel=$(qlog armA | grep -ac 'QUEUE arm=f1 released (its last lap) after lap 5')
# lap 1's wait file: exactly the arm's wait, one begin (mode arm) and its end
w1=$(awk '$1 == "begin" && $5 == "host_load_lock_arm" { b++ } $1 == "end" { e++ } END { print b + 0 "/" e + 0 }' "$LAPQ_EVIDENCE_DIR/lapq_armA_1.waits" 2>/dev/null)
w2=$(qlog armA | grep -a 'QUEUE lap=[2-5] rc=' | grep -vc ' waited=0s ')
heldall=1
for x in A_tw A_hold A_arm A_vc A_disarm; do [ "$(evf "$x" start)" = held=shared ] || heldall=0; done
lnames=$(con ldrA 1 | grep -a 'HOSTLOAD-LOCK exclusive for .* waits' | grep -o 'arm=f1:laps1-5:bounds4760s:hold8740s' | head -1)
if [ "$(cat "$TMP/armA.rc")" = 0 ] && [ "$(cat "$TMP/ldrA.rc")" = 0 ] &&
   case $aw in *'summed bounds=4760s hold=8740s'*) true ;; *) false ;; esac &&
   lt "$(ev A_L asked)" "$(ev A_tw end)" && ge "$(ev A_L start)" "$(ev A_disarm end)" &&
   [ "${lw:-0}" -ge 8700 ] && [ "$agrant" = 1 ] && [ "$arel" = 1 ] && [ "$heldall" = 1 ] && [ -n "$lnames" ] &&
   [ "$w1" = 1/1 ] && [ "$w2" = 0 ] && ge "$(ev A_post start)" "$(ev A_L end)" && [ "$(evf A_post start)" = held=shared ]; then
    ok "mid_arm_exclusive: the arm (lapq_rcl3's bounds: '$(echo "$aw" | grep -o 'summed bounds=[^ ]* hold=[^ ]*')') held from before A_tw ($(ev A_tw start)) to after A_disarm ($(ev A_disarm end)); the loader (lapq_cq1 lap 6's bound, wait_cap=${lw}s from tests/lap_queue.sh) asked at $(ev A_L asked), mid-arm, named '$lnames' in its waits line, and ran at $(ev A_L start), after the arm's last lap, rc 0; every arm lap ran held=shared; arm wait charged once (lap 1's wait file, laps 2-5 waited=0s); the shared lap after the arm waited for the loader ($(ev A_post start) >= $(ev A_L end))"
else bad "mid_arm_exclusive: rc arm=$(cat "$TMP/armA.rc") ldr=$(cat "$TMP/ldrA.rc") asking=[$aw] wait_cap=[$lw] granted=$agrant released=$arel heldall=$heldall names=[$lnames] w1=$w1 w2=$w2 | A_L asked $(ev A_L asked) start $(ev A_L start) end $(ev A_L end) | A_tw $(ev A_tw start)-$(ev A_tw end) A_disarm end $(ev A_disarm end) A_post $(ev A_post start) $(evf A_post start) | $(qlog armA | tr '\n' '|' | cut -c1-900) | ldr: $(con ldrA 1 | tr '\n' '|' | cut -c1-600)"; fi
[ "$(records)" = 0 ] || bad "mid_arm_exclusive: $(records) lock record(s) left: $(ls "$HOSTLOAD_LOCK_BASE.d/holders" "$HOSTLOAD_LOCK_BASE.d/waiting")"

# --- arm_under_exclusive: XB exclusive 4 s; an arm of two 1 s laps asking at +0.5 -----------------------------------------
case_lock B
printf '#@arm begin b1\n60 %s B_1 1 < /dev/null\n60 %s B_2 1 < /dev/null\n#@arm end\n' "$LAP" "$LAP" > "$TMP/q_B"
taker XB exclusive 4 20 HOSTLOAD_LOCK_HOLD_S=6
sleep 0.5
tb=$(date +%s.%N)
runq armB "$TMP/q_B" 30
wait
bwait=$(lap_wait_total "$LAPQ_EVIDENCE_DIR/lapq_armB_1.waits")
bdelay=$(awk -v a="$tb" -v b="$(ev B_1 start)" 'BEGIN { printf "%.1f\n", b - a }')
if [ "$(cat "$TMP/XB.rc")" = 0 ] && [ "$(cat "$TMP/armB.rc")" = 0 ] && ge "$(ev B_1 start)" "$(ev XB end)" &&
   con armB 1 | grep -aq 'HOSTLOAD-LOCK arm for .* waits .*who=XB' &&
   awk -v d="$bdelay" -v w="$bwait" 'BEGIN { x = d - w; exit !(x >= -2 && x <= 2 + 2.5 && d >= 2) }' &&
   qlog armB | grep -aq 'QUEUE lap=2 rc=0 .* waited=0s '; then
    ok "arm_under_exclusive: the arm asking at $tb under XB's exclusive hold (end $(ev XB end)) started its first lap at $(ev B_1 start); its console named XB; its wait (${bwait} s in lap 1's wait file, the arm's whole delay ${bdelay} s less the census before the ask) charged once"
else bad "arm_under_exclusive: rc XB=$(cat "$TMP/XB.rc") arm=$(cat "$TMP/armB.rc") B_1 $(ev B_1 start) XB end $(ev XB end) delay=$bdelay waited=$bwait | $(qlog armB | tr '\n' '|' | cut -c1-600) | $(con armB 1 | tr '\n' '|' | cut -c1-500)"; fi
[ "$(records)" = 0 ] || bad "arm_under_exclusive: $(records) lock record(s) left"

# --- no_overtake_in_turn: X0 exclusive 6 s (a 2 s turn after it); arm 1 (three 2 s laps) asking at ~+1.3 waits for X0
#     and is granted in the turn; loader L4 (2 s) asking at +2.5, after arm 1; arm 2 (two 1 s laps) asking at ~+6.6,
#     inside the turn, while L4 waits -----------------------------------------------------------------------------------
#     The same case with HOSTLOAD_ARM_ORDER=0 first, the control (arms ordered as any shared lap): arm 2 is admitted in
#     the turn ahead of the waiting loader, so the case can tell the order from its absence.
turn_case() {  # <suffix> <arm order>
    local s=$1
    export HOSTLOAD_ARM_ORDER=$2
    case_lock "T$s"
    printf '#@arm begin t1\n60 %s T1%s_a 2 < /dev/null\n60 %s T1%s_b 2 < /dev/null\n60 %s T1%s_c 2 < /dev/null\n#@arm end\n' "$LAP" "$s" "$LAP" "$s" "$LAP" "$s" > "$TMP/q_T1$s"
    printf '#@arm begin t2\n60 %s T2%s_a 1 < /dev/null\n60 %s T2%s_b 1 < /dev/null\n#@arm end\n' "$LAP" "$s" "$LAP" "$s" > "$TMP/q_T2$s"
    # the holders' gate decisions (tests/lib/host_load_lock.sh hll_dbg), to show arm 2 took the gate inside the turn
    export HLL_DEBUG=$TMP/dbg_T$s
    taker "X0$s" exclusive 6 40 HOSTLOAD_LOCK_HOLD_S=8
    sleep 0.2
    runq "armT1$s" "$TMP/q_T1$s" 45
    sleep 2.3
    taker "L4$s" exclusive 2 45 HOSTLOAD_LOCK_HOLD_S=4
    sleep 3.0
    runq "armT2$s" "$TMP/q_T2$s" 45
    wait
    unset HOSTLOAD_ARM_ORDER HLL_DEBUG
}
t2ask_of() { awk '$1 == "begin" && $5 == "host_load_lock_arm" { print $3; exit }' "$LAPQ_EVIDENCE_DIR/lapq_armT2$1_1.waits" 2>/dev/null; }
turn_case c 0
turn_case f 1
t2askc=$(t2ask_of c) t2ask=$(t2ask_of f)
tturnc=$(awk -v e="$(ev X0c end)" 'BEGIN { printf "%.3f\n", e + 2.0 }')
tturn=$(awk -v e="$(ev X0f end)" 'BEGIN { printf "%.3f\n", e + 2.0 }')
# control: arm 2, asking in the turn while L4 waits, starts before L4
ctl_over=0
ge "$t2askc" "$(ev X0c end)" && lt "$t2askc" "$tturnc" && lt "$t2askc" "$(ev L4c start)" && lt "$(ev T2c_a start)" "$(ev L4c start)" && ctl_over=1
# with the order, arm 2 held the gate inside the turn and gave it back to the older loader (not merely kept off the
# gate by a loader holding it, which would pass this case without the order)
t2pid=$(awk '$1 == "begin" && $5 == "host_load_lock_arm" { print $2; exit }' "$LAPQ_EVIDENCE_DIR/lapq_armT2f_1.waits" 2>/dev/null)
t2yield=$(awk -v p="parent=$t2pid" -v a="$(ev X0f end)" -v b="$tturn" '$2 == p && /arm yields to an older loader/ && $1 >= a && $1 < b { n++ } END { print n + 0 }' "$TMP/dbg_Tf" 2>/dev/null)
if [ "$ctl_over" = 1 ] && [ "${t2yield:-0}" -ge 1 ] &&
   [ "$(cat "$TMP/X0f.rc")" = 0 ] && [ "$(cat "$TMP/L4f.rc")" = 0 ] && [ "$(cat "$TMP/armT1f.rc")" = 0 ] && [ "$(cat "$TMP/armT2f.rc")" = 0 ] &&
   grep -q 'turn opened: 2 s' "$TMP/X0f.out" &&
   ge "$(ev T1f_a start)" "$(ev X0f end)" && ge "$(ev L4f start)" "$(ev T1f_c end)" &&
   ge "$t2ask" "$(ev X0f end)" && lt "$t2ask" "$tturn" && lt "$t2ask" "$(ev L4f start)" &&
   ge "$(ev T2f_a start)" "$(ev L4f end)"; then
    ok "no_overtake_in_turn: control (HOSTLOAD_ARM_ORDER=0): arm 2 asking in the turn at $t2askc started at $(ev T2c_a start), ahead of the waiting loader ($(ev L4c start)); with the order: X0's end ($(ev X0f end)) opened a 2 s turn; arm 1 started in it ($(ev T1f_a start)); L4, asking after arm 1, ran after arm 1's last lap ($(ev L4f start) >= $(ev T1f_c end)); arm 2 asked at $t2ask, inside the turn (before $tturn) and while L4 waited, held the gate in the turn and gave it to the older loader ($t2yield time(s)), and started only after L4 ran ($(ev T2f_a start) >= $(ev L4f end))"
else bad "no_overtake_in_turn: arm 2 yielded by order in the turn $t2yield time(s) (must be >= 1) | control overtook=$ctl_over (must be 1: else the control did not reproduce; T2c asked=$t2askc start $(ev T2c_a start), L4c $(ev L4c start), X0c end $(ev X0c end)) | rc X0=$(cat "$TMP/X0f.rc") L4=$(cat "$TMP/L4f.rc") T1=$(cat "$TMP/armT1f.rc") T2=$(cat "$TMP/armT2f.rc") | X0 end $(ev X0f end) turn<$tturn | T1 $(ev T1f_a start)..$(ev T1f_c end) | L4 $(ev L4f start)-$(ev L4f end) | T2 asked=$t2ask start $(ev T2f_a start) | X0: $(tr '\n' '|' < "$TMP/X0f.out" | cut -c1-300) | L4: $(tr '\n' '|' < "$TMP/L4f.out" | cut -c1-500) | T2: $(con armT2f 1 | tr '\n' '|' | cut -c1-600)"; fi
[ "$(records)" = 0 ] || bad "no_overtake_in_turn: $(records) lock record(s) left"

# --- killed_lap_releases: an arm a (1 s), m (bound 2 s, sleeps 30: ended at its bound), z (1 s); loader L5 at +1.5 -------
case_lock K
printf '#@arm begin k1\n60 %s K_a 1 < /dev/null\n2 %s K_m 30 < /dev/null\n60 %s K_z 1 < /dev/null\n#@arm end\n' "$LAP" "$LAP" "$LAP" > "$TMP/q_K"
runq armK "$TMP/q_K" 30
sleep 1.5
taker L5 exclusive 1 30 HOSTLOAD_LOCK_HOLD_S=3
wait
if [ "$(cat "$TMP/armK.rc")" = 0 ] && [ "$(cat "$TMP/L5.rc")" = 0 ] && qlog armK | grep -aq 'QUEUE lap=2 rc=124 ' &&
   [ -z "$(ev K_m end)" ] && ge "$(ev K_z start)" "$(ev K_m start)" && ge "$(ev L5 start)" "$(ev K_z end)" &&
   qlog armK | grep -aq 'QUEUE arm=k1 released (its last lap) after lap 3'; then
    ok "killed_lap_releases: the middle lap was ended at its bound (rc=124), the last lap ran ($(ev K_z start)-$(ev K_z end)), the arm let go after it and the waiting loader L5 ran at $(ev L5 start)"
else bad "killed_lap_releases: rc arm=$(cat "$TMP/armK.rc") L5=$(cat "$TMP/L5.rc") K_m end=[$(ev K_m end)] K_z $(ev K_z start)-$(ev K_z end) L5 $(ev L5 start) | $(qlog armK | tr '\n' '|' | cut -c1-700) | L5: $(tr '\n' '|' < "$TMP/L5.out" | cut -c1-300)"; fi
[ "$(records)" = 0 ] || bad "killed_lap_releases: $(records) lock record(s) left"

# --- queue_term_releases / queue_kill_releases: an arm a (5 s), b (1 s); loader at +2; the queue signalled at +3 -------
kill_case() {  # <suffix> <signal>
    local s=$1 sig=$2 qp
    case_lock "Q$s"
    printf '#@arm begin q%s\n60 %s Q%s_a 5 < /dev/null\n60 %s Q%s_b 1 < /dev/null\n#@arm end\n' "$s" "$LAP" "$s" "$LAP" "$s" > "$TMP/q_Q$s"
    tests/lap_queue.sh "armQ$s" "$TMP/q_Q$s" > "$TMP/armQ$s.out" 2>&1 &
    qp=$!
    sleep 2
    taker "L$s" exclusive 1 30 HOSTLOAD_LOCK_HOLD_S=3
    sleep 1
    kill "-$sig" "$qp"
    wait
    sleep 0.5   # the holder's own exit after the lap (its 0.2 s poll)
}
kill_case t TERM
if [ "$(cat "$TMP/Lt.rc")" = 0 ] && [ -n "$(ev Qt_a end)" ] && ge "$(ev Lt start)" "$(ev Qt_a end)" && [ -z "$(ev Qt_b start)" ] &&
   qlog armQt | grep -aq 'QUEUE arm=qt left to its holder .* on the queue exiting: lap 1 still runs'; then
    ok "queue_term_releases: TERM to the queue mid-lap: it exited leaving the hold to its holder while lap 1 ran on (end $(ev Qt_a end)); the loader ran after it ($(ev Lt start)); the arm's second lap never ran"
else bad "queue_term_releases: L rc=$(cat "$TMP/Lt.rc") Qt_a $(ev Qt_a start)-$(ev Qt_a end) Lt $(ev Lt start) Qt_b=[$(ev Qt_b start)] | $(qlog armQt | tr '\n' '|' | cut -c1-600) | L: $(tr '\n' '|' < "$TMP/Lt.out" | cut -c1-300)"; fi
[ "$(records)" = 0 ] || bad "queue_term_releases: $(records) lock record(s) left: $(cat "$HOSTLOAD_LOCK_BASE.d/holders"/* 2>/dev/null)"
kill_case k KILL
if [ "$(cat "$TMP/Lk.rc")" = 0 ] && [ -n "$(ev Qk_a end)" ] && ge "$(ev Lk start)" "$(ev Qk_a end)" && [ -z "$(ev Qk_b start)" ] &&
   [ "$(records)" = 0 ]; then
    ok "queue_kill_releases: SIGKILL to the queue mid-lap: the holder kept the hold while lap 1 ran on (end $(ev Qk_a end)), then let go; the loader ran after it ($(ev Lk start)); no record left"
else bad "queue_kill_releases: L rc=$(cat "$TMP/Lk.rc") Qk_a $(ev Qk_a start)-$(ev Qk_a end) Lk $(ev Lk start) Qk_b=[$(ev Qk_b start)] records=$(records) | $(qlog armQk | tr '\n' '|' | cut -c1-600) | L: $(tr '\n' '|' < "$TMP/Lk.out" | cut -c1-300)"; fi

# --- parse_refusals -----------------------------------------------------------------------------------------------------
case_lock P
pr=""
pq() {  # <printf format> <args...>: the queue file; prints tests/lap_queue.sh's exit status
    local f=$1
    shift
    # shellcheck disable=SC2059
    printf "$f" "$@" > "$TMP/q_P"
    timeout 10 tests/lap_queue.sh armP "$TMP/q_P" > "$TMP/armP.out" 2>&1
    echo $?
}
r1=$(pq '#@arm begin a\n60 %s P1 1\n#@arm begin b\n60 %s P2 1\n#@arm end\n#@arm end\n' "$LAP" "$LAP")
r2=$(pq '60 %s P3 1\n#@arm end\n' "$LAP")
r3=$(pq '#@arm begin a\n60 %s P4 1\n' "$LAP")
r4=$(pq '#@arm begin a\n#@arm end\n60 %s P5 1\n' "$LAP")
r5=$(pq '#@arm begin a\n60 %s P6 1\n60 %s P7 1 x\n#@arm end\n' "$LAP" "$LDR")
for x in P1 P2 P3 P4 P5 P6 P7; do [ -z "$(ev $x start)" ] || pr="$pr $x"; done
if [ "$r1$r2$r3$r4$r5" = 22222 ] && [ -z "$pr" ]; then
    ok "parse_refusals: nested arms, an end with no begin, a begin with no end, an empty arm and a loader inside an arm each refused (exit 2), no lap run"
else bad "parse_refusals: exits nested=$r1 end-only=$r2 no-end=$r3 empty=$r4 loader-inside=$r5 laps run:[$pr] | last: $(tr '\n' ' ' < "$TMP/armP.out")"; fi

if [ "$fails" = 0 ]; then
    echo "RESULT: PASS lap_queue arm selftest lib=$L"
    rm -rf -- "$TMP"
    exit 0
fi
echo "RESULT: FAIL lap_queue arm selftest: $fails check(s) failed; evidence kept in $TMP"
exit 1
