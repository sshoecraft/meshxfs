#!/bin/bash
# caw_self_stale_waiter_lap.sh — D-CAW-SELF-STALE-EDEADLK-EXIT-LEAVES-A-PHANTOM-WAITER-BIT-NOBODY-DROPS
#
# caw_wait_for_grant's self-hold exit (P-SELF-STALE-EDEADLK) returns -EDEADLK.  With caw_edeadlk_drop_waiter=0 (as
# before) the wait's own waiter registration stays on the slot (P-SELF-STALE-EDEADLK-NODROP); when the node does not
# acquire the resource again, a waiter bit with no request behind it outlives the node's clean unmount.  With 1 the
# exit drops the registration first (P-SELF-STALE-EDEADLK-DROP).
#
# Directed, at the DLM level, on the reserved pseudo-inode key of debugfs caw_upgrade_probe (both nodes suppress its
# BAST, so nothing but these commands holds, releases or re-acquires it).  Two pool nodes, H and R, a fresh
# 2/disk/caw/direct pair; SHAPE picks which wait reaches the exit:
#   SHAPE=lock     H locks EX.  R arms caw_inject_self_stale_ino=<key> (TEST ONLY: the next wait on the key with its
#                  waiter bit registered ends through the exit) and locks EX: it registers as a waiter, the wait's
#                  first poll takes the exit, the lock returns -35.  R holds nothing and asks for nothing more.
#   SHAPE=convert  H and R lock PR.  R converts to EX: it registers as an upgrading waiter and the wait's first poll
#                  takes the exit by itself (R's own PR bit conflicts with EX; lapq_cgo1 measured this, rc -35 in
#                  1 ms).  R then unlocks its PR and asks for nothing more.
# Then, both shapes:
#   a. the slot is read off the platter (tools/caw_slotdump): R's waiter bits right after the exit.
#   b. R unmounts; its departure window is kept.
#   c. the slot is read off the platter again: R's waiter bits past the departure.
#   d. H unlocks, the slot is read a third time (a release can hand the lock to a registered waiter), and H locks EX
#      and is given the stall bar.
# Verdict lines:
#   EXPOSED = R's probe returned -35 through the exit (P-SELF-STALE-EDEADLK for the key; SHAPE=lock also needs the
#     injector's line) and the exit saw the registration on its image (one of the -DROP / -NODROP lines).  Not
#     exposed = VACUOUS (exit 3).
#   DROP=0 (control) DEMONSTRATED = exposed, -NODROP and no -DROP, R's waiter bit on the platter after the exit, the
#     unmount rc 0 with no P-DEPART-UNCLEAN line, and a waiter or holder bit of R's still on the platter after it.
#     H's EX is recorded.  The record's falsifier is this arm failing: no bit of R's past the unmount, or the departure
#     unclean.
#   DROP=1 (fix) PASS = exposed, -DROP with drop_rc=0 and no -NODROP, no waiter bit of R's on the platter after the
#     exit, the unmount rc 0 with no P-DEPART-UNCLEAN line, no bit of R's on the platter after it or after H's
#     unlock, H's EX granted inside the stall bar, no kernel fault.
#   HUNG-UNMOUNT (exit 4, either arm) = R's unmount (step b) did not return inside its 90 s.  The lap grades nothing:
#     it keeps R's kernel window from the unmount's mark, the kernel stack of the umount and of every task inside the
#     summary section or a CAW lock wait, the blocked tasks (sysrq-w), the key's slot off the platter and both nodes'
#     cover history (hung_*.txt in the evidence directory), then lets H unlock and records whether the unmount returns
#     inside 6 s of that (released_by_h_unlock) and what its window then says it waited on (sbsync_ms, r_ex_waited_ms).
#     Why this outcome exists: lapq_cse1 laps 8, 9, 10 and 12 ended ABORT here with no kernel line of the wait.  Read
#     with it: the probe's default key is the SB summary lock's key (xfs/xfs_mxfs_debug.c mxfs_caw_upgrade_probe_write
#     and xfs/xfs_mxfs_sb.c mxfs_sb_summary_key compute the same number), which every unmount's final sync and every
#     periodic log cover take at EX, and a node that has run one probe command no longer dispatches that key's BAST.
# Usage: DROP=0|1 SHAPE=lock|convert tests/caw_self_stale_waiter_lap.sh <label>
# Bound (derived): lapq_cgo1's two laps of tests/caw_giveup_handoff_lap.sh (power-up, prep_cluster, two PR locks, a
#   convert that took this exit, a report, one slot row, a 5 s EX hold) took 101 and 117 s; twice the larger, 234 s,
#   plus what this lap adds and that lap did not measure, each at its own inner bound: the unmount 90, two more slot
#   rows 2 x 60, H's EX wait at the stall bar 30 = 474 s; line bound 480 s.
#   The hung path against the same 480 s, from this lap's own walls: the laps that hung in lapq_cse1 took 203-207 s to
#   their ABORT net of lock waits (laps 8, 9, 10, 12: 208-5, 204-0, 223-16, 220-15), 110 s of it at the unmount; twice
#   the larger, 414 s, plus the report before the unmount (one invocation, 3 s) and the hung path's 14 invocations at
#   3 s (twice a 1.5 s round trip; tests/lib/caw_probe_lap.sh BOUNDS), sysrq's 1 s and the 6 s release wait = 466 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
DROP=${DROP:-}
case "$DROP" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args DROP must be 0 or 1"; exit 2 ;; esac
SHAPE=${SHAPE:-lock}
case "$SHAPE" in lock|convert) ;; *) echo "RESULT: ABORT label=$LABEL stage=args SHAPE must be lock or convert"; exit 2 ;; esac
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
H=${MXFS_NODE_LIST%%,*}; R=${MXFS_NODE_LIST#*,}; R=${R%%,*}
[ -n "$H" ] && [ -n "$R" ] && [ "$H" != "$R" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes need two pool nodes"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cawselfstalewaiter_${SHAPE}_d${DROP}_$LABEL
mkdir -p "$OUT"
STALL=$(python3 -c "import json;print(json.load(open('$HERE/data/release_policy.json'))['stall_limit_s'])")
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
. "$HERE/tests/lib/caw_probe_lap.sh"
P=$CPL_P
s0=$(date +%s)

# hung_unmount: R's unmount did not return inside its bound.  Keep what the node can still say (the kernel window from
# the unmount's mark, the unmount's and every summary-section or CAW-wait task's kernel stack, the blocked tasks), read
# the key's slot off the platter and both nodes' cover history, then let H unlock and watch whether the unmount
# returns: that one observation separates an unmount waiting for H's hold from one that is wedged.  The lap ends here
# with a RESULT line of its own (exit 4).  No capture is an ABORT: one that fails must not cost the ones after it.
hung_unmount() {
    local hw=$OUT/hung t_hang um_pid mounted s_final s_cover s_lock s_wait rowh rowa h_hh r_wh r_hh h_cov h_covfail h_selfstale
    local pre="" uline2="" late="" hu2 t_unl term_first=0 rel=0 rel_s sbsync lk_rc exwin_ms uncl cln
    t_hang=$(( $(date +%s) - t_um ))
    echo "--- R's unmount has not returned ${t_hang}s after it was started (bound ${CPL_UMOUNT_S}s); capturing before anything else touches the pair"
    window_grab_into "${hw}_r_window.txt" "$R" "$CPL_UMARK"
    stacks_into "${hw}_r_stacks.txt" "$R"
    sysrq_w_into "${hw}_r_sysrq_w.txt" "$R"
    um_pid=$(grep -ao '^== umount pid=[0-9]*' "${hw}_r_stacks.txt" | head -1 | sed 's/.*=//')
    mounted=$(sed -n 's/^MOUNTED=//p' "${hw}_r_stacks.txt" | head -1)
    s_final=$(grep -ac 'mxfs_sb_summary_final_sync' "${hw}_r_stacks.txt"); s_cover=$(grep -ac 'mxfs_sb_runtime_cover' "${hw}_r_stacks.txt")
    s_lock=$(grep -ac 'mxfs_sb_summary_lock' "${hw}_r_stacks.txt"); s_wait=$(grep -ac 'caw_wait_for_grant' "${hw}_r_stacks.txt")
    echo "--- R: umount pid=${um_pid:-none} still_mounted=${mounted:-unread} 'Unmounting' lines=$(grep -ac 'Unmounting Filesystem' "${hw}_r_window.txt"); stack lines naming final_sync=$s_final runtime_cover=$s_cover summary_lock=$s_lock caw_wait_for_grant=$s_wait (a static function the compiler inlined has no line: read ${hw}_r_stacks.txt)"
    grep -a -A14 '^== ' "${hw}_r_stacks.txt" | head -60 | cut -c1-160 | sed "s/^/  $R: /"
    slot_row_try_into rowh hung "$INO"
    h_hh=$(holder_bit "$rowh" "$HSLOT"); r_hh=$(holder_bit "$rowh" "$RSLOT"); r_wh=$(has_bit "$rowh" wait "$RSLOT")
    echo "--- slot while the unmount hangs: ${rowh:-<none: no live slot>}"
    covers_into "${hw}_h_covers.txt" "$H"
    covers_into "${hw}_r_covers.txt" "$R"
    grab_into "${hw}_h_kmsg.txt" "$H" 40 "journalctl -k --since @$T0H --no-pager -o cat; echo KMSG_END"
    h_cov=$(grep -ac 'P-SB-RUNTIME-COVER slot=' "${hw}_h_covers.txt"); h_covfail=$(grep -ac 'P-SB-RUNTIME-COVER-LOCK-FAIL' "${hw}_h_covers.txt")
    h_selfstale=$(grep -ac "P-SELF-STALE-EDEADLK ino=$INO " "${hw}_h_covers.txt")
    echo "--- H this boot: runtime covers written=$h_cov, covers that could not lock=$h_covfail, self-hold exits on the key=$h_selfstale; BASTs for the key H did not dispatch since the pair came up=$(grep -ac "P275-SAMENODE-BAST-HELD ino=$INO " "${hw}_h_kmsg.txt")"

    # the unmount may have returned while the captures ran; one that neither returned nor runs was never started
    depart_result_into pre "$R" 0
    if [ -z "$pre" ] && [ -z "$um_pid" ] && grep -qa '^STACKS_END$' "${hw}_r_stacks.txt"; then
        abort umount-lost "R's unmount returned no result and no umount runs on $R"
    fi
    # H lets go
    [ $(( $(date +%s) - t_um )) -ge $(( CPL_UMOUNT_S + CPL_HUNG_PATH_S )) ] && term_first=1
    hu2=$(probe "$H" 3)
    t_unl=$(date +%s)
    depart_result_into uline2 "$R" "$CPL_RELEASE_WAIT_S"
    rel_s=$(( $(date +%s) - t_unl ))
    [ -z "$pre" ] && [ -n "$uline2" ] && rel=1
    if [ -z "$uline2" ]; then
        stacks_into "${hw}_r_stacks_after.txt" "$R"
        depart_result_into late "$R" 0
    fi
    window_grab_into "${hw}_r_window_after.txt" "$R" "$CPL_UMARK"
    grab_into "${hw}_h_kmsg_after.txt" "$H" 40 "journalctl -k --since @$T0H --no-pager -o cat; echo KMSG_END"
    slot_row_try_into rowa hung_after_h_unlock "$INO"
    sbsync=$(grep -ao 'P-UMOUNT-PHASES .* sbsync=[0-9]*' "${hw}_r_window_after.txt" | tail -1 | sed 's/.*sbsync=//')
    lk_rc=$(grep -ao 'P-SB-SUMMARY-LOCK slot=[0-9]* rc=-\?[0-9]*' "${hw}_r_window_after.txt" | tail -1 | sed 's/.*rc=//')
    exwin_ms=$(grep -ao "P291-EXWIN ino=$INO path=[a-z]* mode=5 slot=$RSLOT waited_ms=[0-9]*" "${hw}_r_window_after.txt" | tail -1 | sed 's/.*waited_ms=//')
    uncl=$(grep -ac 'P-DEPART-UNCLEAN' "${hw}_r_window_after.txt"); cln=$(grep -ac 'departed clean' "${hw}_r_window_after.txt")
    if [ -n "$uline2" ]; then
        echo "--- H unlock shell status=$hu2; R's unmount returned [$uline2] within ${rel_s}s of it (returned before it: ${pre:-no}); slot after: ${rowa:-<none: no live slot>}"
    else
        echo "--- H unlock shell status=$hu2; R's unmount had not returned ${rel_s}s after it (bound ${CPL_RELEASE_WAIT_S}s; one later read: [${late:-still none}]); slot after: ${rowa:-<none: no live slot>}"
    fi
    grep -aE "P-SB-SUMMARY-|P291-EXWIN ino=$INO |P6H-ADOPT ino=$INO |P138-ACQ type=1 ino=$INO |P-UMOUNT-PHASES|P-DEPART-UNCLEAN|departed clean" "${hw}_r_window_after.txt" | sed 's/ -- .*//' | cut -c1-240 | sed "s/^/  $R: /"
    grep -aE "P6H-HANDOFF ino=$INO |P-CAW-UPGPROBE cmd=3 ino=$INO |P-SB-RUNTIME-COVER" "${hw}_h_kmsg_after.txt" | sed 's/ -- .*//' | cut -c1-240 | sed "s/^/  $H: /"
    echo "RESULT: HUNG-UNMOUNT label=$LABEL arm=$([ "$DROP" = 1 ] && echo fix || echo control) shape=$SHAPE exposed=$exposed exit_rc=${exit_rc:-?} drop=$drops drop_ok=$drops_ok nodrop=$nodrops r_wait_after_exit=$r_w1 r_waitex_after_exit=$r_wx1 r_unlock=$ru r_unlock_rc=${ru_rc:-none} r_state=[${r_state:-unread}] umount_bound_s=$CPL_UMOUNT_S hung_at_s=$t_hang umount_pid=${um_pid:-none} still_mounted=${mounted:-unread} stack_final_sync=$s_final stack_runtime_cover=$s_cover stack_summary_lock=$s_lock stack_caw_wait=$s_wait h_holder_at_hang=$h_hh r_holder_at_hang=$r_hh r_wait_at_hang=$r_wh h_covers=$h_cov h_cover_lock_fails=$h_covfail h_self_stale_exits=$h_selfstale returned_before_h_unlock=$([ -n "$pre" ] && echo 1 || echo 0) term_sent_before_h_unlock=$term_first h_unlock=$hu2 released_by_h_unlock=$rel after_h_unlock_s=$rel_s umount_result=[${uline2:-${late:-none}}] sbsync_ms=${sbsync:-none} summary_lock_rc=${lk_rc:-none} r_ex_waited_ms=${exwin_ms:-none} unclean_lines=$uncl clean_lines=$cln wall=$(( $(date +%s) - s0 ))s evidence=$OUT"
    exit 4
}

echo "=== caw_self_stale_waiter_lap label=$LABEL DROP=$DROP shape=$SHAPE key_offset=${CPL_KEY_OFFSET:-65} config=$MXFS_CONFIG H=$H R=$R module=$(modinfo -F srcversion ./mxfs.ko 2>/dev/null) $(date -u +%FT%TZ) ==="

pair_up
need_params "$R" caw_edeadlk_drop_waiter caw_inject_self_stale_ino caw_edeadlk_waiter_drops caw_edeadlk_exits
echo "--- pair up: dev=$DEV H slot=$HSLOT R slot=$RSLOT (+$(( $(date +%s) - s0 ))s)"
on "$R" "echo $DROP > $P/caw_edeadlk_drop_waiter" > /dev/null

# the wait that takes the exit
if [ "$SHAPE" = lock ]; then
    h1=$(probe "$H" 4)
    [ "$h1" = 0 ] || abort locks "H's EX lock failed (shell status $h1)"
    key_ino_into INO "$H"
    on "$R" "echo $INO > $P/caw_inject_self_stale_ino" > /dev/null
    probe "$R" 4 > /dev/null
    RCMD=4
else
    h1=$(probe "$H" 1); r1=$(probe "$R" 1)
    [ "$h1" = 0 ] && [ "$r1" = 0 ] || abort locks "PR locks failed (H $h1, R $r1)"
    key_ino_into INO "$H"
    probe "$R" 2 > /dev/null
    RCMD=2
fi
on "$R" "echo 0 > $P/caw_inject_self_stale_ino" > /dev/null
kmsg_into "$OUT/r_kmsg_a.txt" "$R" "$T0R"
grep -aE 'P-SELF-STALE-EDEADLK|P-CAW-UPGPROBE|P6H-' "$OUT/r_kmsg_a.txt" | sed 's/ -- .*//' | cut -c1-240 | sed "s/^/  $R: /"
exit_rc=$(probe_rc "$OUT/r_kmsg_a.txt" "$RCMD" "$INO")
count_file_into forced "$OUT/r_kmsg_a.txt" "P-SELF-STALE-EDEADLK-INJECT ino=$INO "
count_file_into exits "$OUT/r_kmsg_a.txt" "P-SELF-STALE-EDEADLK ino=$INO "
count_file_into drops "$OUT/r_kmsg_a.txt" "P-SELF-STALE-EDEADLK-DROP type=[0-9]* ino=$INO "
count_file_into drops_ok "$OUT/r_kmsg_a.txt" "P-SELF-STALE-EDEADLK-DROP type=[0-9]* ino=$INO .* drop_rc=0 "
count_file_into nodrops "$OUT/r_kmsg_a.txt" "P-SELF-STALE-EDEADLK-NODROP type=[0-9]* ino=$INO "
cnt_drops=$(on "$R" "cat $P/caw_edeadlk_waiter_drops"); cnt_exits=$(on "$R" "cat $P/caw_edeadlk_exits")
echo "--- key ino=$INO: R's probe cmd=$RCMD rc=${exit_rc:-?} exits=$exits forced=$forced drop=$drops (rc 0: $drops_ok) nodrop=$nodrops counters drops=${cnt_drops:-?} exits=${cnt_exits:-?}"

exposed=0
[ "${exit_rc:-x}" = -35 ] && [ "$exits" -ge 1 ] && [ $(( drops + nodrops )) -ge 1 ] && { [ "$SHAPE" = convert ] || [ "$forced" -ge 1 ]; } && exposed=1

# a. the platter right after the exit
slot_row_into row1 after_exit "$INO"
r_w1=$(has_bit "$row1" wait "$RSLOT"); r_wx1=$(has_bit "$row1" wait_ex "$RSLOT")
echo "--- slot after the exit: ${row1:-<none: no live slot>}"

# R asks for nothing more: the convert shape gives its PR back, the lock shape holds nothing
ru=none
[ "$SHAPE" = convert ] && ru=$(probe "$R" 3)
# R's own account before it leaves: the probe's report, and the rc the kernel logged for that unlock
probe_report_into r_state ru_rc "$R" "$INO"
echo "--- before the unmount: R unlock shell status=$ru kernel rc=${ru_rc:-none} R probe state=[${r_state:-unread}]"

# b. R unmounts: started on the node and watched from here, so that one which does not return leaves its evidence
t_um=$(date +%s)
depart_bg "$R" r $(( CPL_UMOUNT_S + CPL_HUNG_PATH_S ))
depart_result_into uline "$R" "$CPL_UMOUNT_S"
[ -n "$uline" ] || hung_unmount
urc=${uline#UMOUNT_RC=}; urc=${urc%% *}
depart_window_into unclean clean "$R" r
echo "--- R unlock=$ru unmount rc=$urc unclean_lines=$unclean departed_clean_lines=$clean unmount_ms=${uline#* MS=}"

# c. the platter past the departure
slot_row_into row2 after_umount "$INO"
r_w2=$(has_bit "$row2" wait "$RSLOT"); r_wx2=$(has_bit "$row2" wait_ex "$RSLOT"); r_h2=$(holder_bit "$row2" "$RSLOT")
echo "--- slot after the unmount: ${row2:-<none: no live slot>}"

# d. H lets go, the platter once more, then H's EX against the stall bar
hu=$(probe "$H" 3)
slot_row_into row3 after_h_unlock "$INO"
r_w3=$(has_bit "$row3" wait "$RSLOT"); r_h3=$(holder_bit "$row3" "$RSLOT")
echo "--- H unlock shell status=$hu; slot after it: ${row3:-<none: no live slot>}"
peer_ex_into hex hex_ok hex_ms "$STALL"
echo "--- H's EX within ${STALL}s: $hex"
[ "$hex_ok" = 1 ] && probe "$H" 3 > /dev/null
kmsg_into "$OUT/r_kmsg.txt" "$R" "$T0R"
kmsg_into "$OUT/h_kmsg.txt" "$H" "$T0H"
# each node's summary-section history this boot (the probe's key is the summary lock's key): printed, never graded
covers_into "$OUT/h_covers.txt" "$H"
covers_into "$OUT/r_covers.txt" "$R"
echo "--- summary section on the key: H runtime covers written=$(grep -ac 'P-SB-RUNTIME-COVER slot=' "$OUT/h_covers.txt") could not lock=$(grep -ac 'P-SB-RUNTIME-COVER-LOCK-FAIL' "$OUT/h_covers.txt"); R written=$(grep -ac 'P-SB-RUNTIME-COVER slot=' "$OUT/r_covers.txt") could not lock=$(grep -ac 'P-SB-RUNTIME-COVER-LOCK-FAIL' "$OUT/r_covers.txt"); R's unmount waited for EX on the key: $(grep -ao "P291-EXWIN ino=$INO path=[a-z]* mode=5 slot=$RSLOT waited_ms=[0-9]*" "$OUT/win_umount_r.txt" | tail -1 | sed 's/.*path=//')"
count_file_into handoffs "$OUT/h_kmsg.txt" "P6H-HANDOFF ino=$INO "
bad=$(cat "$OUT/r_kmsg.txt" "$OUT/h_kmsg.txt" | grep -acE "$CPL_FAULTRX")
[ "$hex_ok" = 1 ] || pair_destroy

past=0; { [ "$r_w2" = 1 ] || [ "$r_wx2" = 1 ] || [ "$r_h2" = 1 ]; } && past=1
summary="arm=$([ "$DROP" = 1 ] && echo fix || echo control) shape=$SHAPE exposed=$exposed exit_rc=${exit_rc:-?} exits=$exits forced=$forced drop=$drops drop_ok=$drops_ok nodrop=$nodrops r_wait_after_exit=$r_w1 r_waitex_after_exit=$r_wx1 r_unlock=$ru umount_rc=$urc unclean_lines=$unclean clean_lines=$clean r_wait_after_umount=$r_w2 r_waitex_after_umount=$r_wx2 r_holder_after_umount=$r_h2 h_unlock=$hu handoffs_to_key=$handoffs r_wait_after_h_unlock=$r_w3 r_holder_after_h_unlock=$r_h3 h_ex_ok=$hex_ok h_ex_ms=${hex_ms:-none} stall_s=$STALL faults=$bad wall=$(( $(date +%s) - s0 ))s evidence=$OUT"
if [ "$exposed" != 1 ]; then
    # the wait did not leave through the self-hold exit with its registration on the image
    echo "RESULT: VACUOUS label=$LABEL $summary"
    exit 3
fi
if [ "$DROP" = 0 ]; then
    # DEMONSTRATED: the registration left in place, on the platter after the exit and past a clean unmount
    if [ "$nodrops" -ge 1 ] && [ "$drops" = 0 ] && [ "$r_w1" = 1 ] && [ "$urc" = 0 ] && [ "$unclean" = 0 ] && [ "$past" = 1 ]; then
        echo "RESULT: PASS label=$LABEL control=DEMONSTRATED $summary"
        exit 0
    fi
    echo "RESULT: FAIL label=$LABEL control=NOT-DEMONSTRATED $summary"
    exit 1
fi
if [ "$drops_ok" -ge 1 ] && [ "$nodrops" = 0 ] && [ "$r_w1" = 0 ] && [ "$r_wx1" = 0 ] && [ "$urc" = 0 ] && [ "$unclean" = 0 ] && [ "$past" = 0 ] && [ "$r_w3" = 0 ] && [ "$r_h3" = 0 ] && [ "$hu" = 0 ] && [ "$hex_ok" = 1 ] && [ "$bad" = 0 ]; then
    echo "RESULT: PASS label=$LABEL $summary"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL $summary"
exit 1
