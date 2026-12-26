# tests/lib/caw_probe_lap.sh — shared steps of the directed CAW laps that drive the debugfs caw_upgrade_probe
# (dlm/v5_mount.c mxfs_v5_dlm_caw_upgrade_probe: raw CAW operations on a reserved pseudo-inode key whose BAST both
# nodes suppress; 1 lock PR, 2 convert to EX, 3 unlock, 4 lock EX, 5 report) on a fresh pool pair.
#
# Source it after LABEL, OUT, HERE, H and R are set and tests/lib/rig.sh and tests/lib/lap_wait_bound.sh are sourced.
# Used by tests/caw_answer_lost_untracked_lap.sh and tests/caw_self_stale_waiter_lap.sh.  Nothing here grades: every
# function acquires one thing and leaves the verdict to the lap.
MNT=${MNT:-/mnt/shared}
CPL_DUMP=/src/$(basename "$HERE")/tools/caw_slotdump
CPL_P=/sys/module/mxfs/parameters
CPL_FAULTRX='BUG:|WARNING:|Oops|general protection|Kernel panic|blocked for more than|hutting down filesystem'

on() { timeout "${3:-30}" "$SSH" "$1" "$2" </dev/null 2>/dev/null | filt; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }

# CPL_KEY_OFFSET: which geometry-reserved key every probe command names.  Empty (the default) = the probe's own default,
# offset 65, which is ALSO the superblock summary lock's key (xfs/xfs_mxfs_sb.c): every unmount's final sync and the
# periodic log covers take it EX, and a probe command drops that key's BAST for the rest of the mount, so on it an
# unmount re-acquires and releases the resource in either arm (the confound in lapq_cuh1 part B and lapq_cse1).
# 66 is a key nothing in the tree takes.  Needs a module whose debugfs write takes "<cmd> +<N>"
# (xfs/xfs_mxfs_debug.c mxfs_caw_upgrade_probe_write); an older module answers -EINVAL and the lap aborts at its first
# probe.
CPL_KEY_OFFSET=${CPL_KEY_OFFSET:-}
case "$CPL_KEY_OFFSET" in ''|6[4-9]|[7-9][0-9]|[1-9][0-9][0-9]) ;; *) echo "RESULT: ABORT label=${LABEL:-?} stage=args CPL_KEY_OFFSET must be empty or 64..999 ('$CPL_KEY_OFFSET')"; exit 2 ;; esac
CPL_KEYARG=${CPL_KEY_OFFSET:+ +$CPL_KEY_OFFSET}
# probe <node> <cmd> [bound]: one probe command; prints the shell status of the write (0, or 1 on any error: the
# command's own rc is in the kernel line probe_rc reads)
probe() { on "$1" "f=\$(ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe | head -1); echo '$2$CPL_KEYARG' > \$f 2>/dev/null; echo \$?" "${3:-30}" | tail -1; }
# probe_bg <node> <cmd> <file on node>: the command in the background on the node; <file> gets RC=<shell status>
# MS=<wall ms> when it returns
probe_bg() {
    on "$1" "f=\$(ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe | head -1); rm -f $3; nohup sh -c \"s=\\\$(date +%s%N); echo '$2$CPL_KEYARG' > \$f; echo RC=\\\$? MS=\\\$(( (\\\$(date +%s%N) - s) / 1000000 )) > $3\" >/dev/null 2>&1 & echo started" > /dev/null
}
# kmsg_into <file> <node> <since epoch on node>: the node's kernel log since then, across the boundary
kmsg_into() {
    rsx 40 "$2" "journalctl -k --since @$3 --no-pager -o cat; echo KMSG_END" > "$1"
    capture_require "$1" '^KMSG_END$' "the kernel log of $2"
}
# kmsg_has <node> <since epoch on node> <fixed text>: true once the node's kernel log since then carries the text
# (a poll's test, never a verdict: the verdict reads the capture kmsg_into takes afterwards)
kmsg_has() { [ "$(on "$1" "journalctl -k --since @$2 --no-pager -o cat | grep -qF -- '$3' && echo Y")" = Y ]; }
# probe_rc <kmsg file> <cmd> <ino>: the rc the kernel logged for the LAST such probe command, or empty
probe_rc() { grep -ao "P-CAW-UPGPROBE cmd=$2 ino=$3 rc=-\?[0-9]*" "$1" | tail -1 | sed 's/.*rc=//'; }

# pair_up: power up H and R, a fresh prep of the configuration, the device and each node's heartbeat slot (the bit
# number its holder and waiter bits carry in a lock slot) -- sets DEV, HSLOT, RSLOT, T0H, T0R
pair_up() {
    local h
    lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$H" "$R" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $H $R"
    ensure_src_or_abort "$H" "$R"
    MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
    DEV=$(on "$H" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" 15 | tr -d '\r\n')
    [ -n "$DEV" ] || abort device "no mxfs mount on $H after the prep"
    for h in "$H" "$R"; do
        [ "$(on "$h" "ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe >/dev/null 2>&1 && echo Y")" = Y ] || abort module "$h has no caw_upgrade_probe"
    done
    HSLOT=$(on "$H" "journalctl -k -b --no-pager -o cat | grep -o 'P-HB-AT-CLAIM slot=[0-9]*' | tail -1 | sed 's/.*=//'")
    RSLOT=$(on "$R" "journalctl -k -b --no-pager -o cat | grep -o 'P-HB-AT-CLAIM slot=[0-9]*' | tail -1 | sed 's/.*=//'")
    case "$HSLOT$RSLOT" in ''|*[!0-9]*) abort slots "no heartbeat slot read for $H ('$HSLOT') or $R ('$RSLOT')" ;; esac
    [ "$HSLOT" != "$RSLOT" ] || abort slots "$H and $R both report heartbeat slot $HSLOT"
    T0H=$(on "$H" "date +%s"); T0R=$(on "$R" "date +%s")
    require_epoch "$T0H" "$H's clock"; require_epoch "$T0R" "$R's clock"
}
# need_params <node> <param>...: every named module parameter is writable on the node, or ABORT (an older module)
need_params() {
    local n=$1 k; shift
    for k in "$@"; do
        [ "$(on "$n" "[ -e $CPL_P/$k ] && echo Y")" = Y ] || abort module "$n's module has no $CPL_P/$k"
    done
}
# key_ino_into <var> <node>: the shared reserved key's inode number, from the node's probe report
key_ino_into() {
    local kii
    probe "$2" 5 > /dev/null
    kii=$(on "$2" "journalctl -k -b --no-pager -o cat | grep -o 'P-CAW-UPGPROBE-STATE ino=[0-9]*' | tail -1 | sed 's/.*ino=//'")
    case "$kii" in ''|*[!0-9]*) abort key "no key inode in $2's probe report ('$kii')" ;; esac
    printf -v "$1" '%s' "$kii"
}
# slot_row_into <var> <tag> <ino>: the key's lock slot read off the platter on H (READ(16)+FUA of the table, not any
# node's memory); empty when no live slot holds the inode.  The whole capture is kept in $OUT/slot_<tag>.txt.
slot_row_into() {
    rsx 60 "$H" "$CPL_DUMP $DEV --type inode --max 200000; echo DUMP_RC=\$?" > "$OUT/slot_$2.txt"
    capture_require "$OUT/slot_$2.txt" '^DUMP_RC=0$' "the slot table read ($2) on $H"
    printf -v "$1" '%s' "$(grep -a "^slot=[0-9]* LIVE .* ino=$3 " "$OUT/slot_$2.txt" | head -1)"
}
# has_bit <row> <field> <bit>: 1 when the row's <field> bit list (ex pw pr cw cr wait wait_ex yield open) names <bit>
has_bit() {
    local l
    l=$(sed -n "s/.* $2=0x[0-9a-f]*\[\([0-9,]*\)\].*/\1/p" <<<"$1")
    case ",$l," in *,"$3",*) echo 1 ;; *) echo 0 ;; esac
}
# holder_bit <row> <bit>: 1 when any holder field of the row names <bit>
holder_bit() {
    local f
    for f in ex pw pr cw cr; do [ "$(has_bit "$1" $f "$2")" = 1 ] && { echo 1; return; }; done
    echo 0
}
# depart_into <rc var> <unclean var> <clean var> <node> <tag>: an ordinary unmount of the node (90 s inside, as
# tests/mkfs_log_claim_lap.sh bounds it) with its kernel window: the unmount's rc, the P-DEPART-UNCLEAN lines and
# the 'departed clean' lines
depart_into() {
    local mk="CPL-umount-$5-$LABEL-$$" u
    on "$4" "echo '$mk' > /dev/kmsg" 15 > /dev/null
    value_now_into u "$4" 110 "$OUT/umount_$5.txt" '^UMOUNT_RC=[0-9]+$' "the unmount ($5) on $4" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    window_into "$OUT/win_umount_$5.txt" "$4" 40 "$mk"
    printf -v "$1" '%s' "${u#UMOUNT_RC=}"
    printf -v "$2" '%s' "$(grep -ac 'P-DEPART-UNCLEAN' "$OUT/win_umount_$5.txt")"
    printf -v "$3" '%s' "$(grep -ac 'departed clean' "$OUT/win_umount_$5.txt")"
}
# pair_destroy: both guests powered off hard.  For a lap that ends with a probe command still waiting inside the
# kernel on a lock nothing will release (the control arms' measured outcome): no unmount can be asked of that node,
# and the next lap's power-up and forced prep start from a boot instead of from that state.
pair_destroy() {
    local n
    for n in "$H" "$R"; do timeout 20 virsh -c qemu:///system destroy "$n" > "$OUT/destroy_$n.txt" 2>&1 & done
    wait
    echo "--- $H and $R destroyed: H's EX was not granted inside its bound (still waiting in the kernel, or returned late or with an error)"
}
# peer_ex_into <result var> <granted var> <ms var> <bound s>: H locks EX on the key in the background and is given
# <bound> s; result is the node's 'RC=<n> MS=<ms>' line or 'waiting'.  Granted (1) = the write returned 0 AND its own
# wall, measured on the node, is inside the bound: each poll below costs an ssh round trip on top of its second, so
# the loop by itself can outlast the bound and a grant that arrived late must not read as one inside it.
peer_ex_into() {
    local pei_line="" pei_i pei_ms
    probe_bg "$H" 4 /tmp/cpl.hex
    for pei_i in $(seq 1 "$4"); do
        pei_line=$(on "$H" "cat /tmp/cpl.hex 2>/dev/null")
        [ -n "$pei_line" ] && break
        sleep 1
    done
    pei_ms=$(sed -n 's/.*MS=\([0-9]*\).*/\1/p' <<<"$pei_line")
    printf -v "$1" '%s' "${pei_line:-waiting}"
    printf -v "$3" '%s' "$pei_ms"
    if [ "${pei_line%% *}" = RC=0 ] && [ -n "$pei_ms" ] && [ "$pei_ms" -le $(( $4 * 1000 )) ]; then
        printf -v "$2" 1
    else
        printf -v "$2" 0
    fi
}

# ---- an unmount that does not return leaves its evidence -----------------------------------------------------------
# For tests/caw_self_stale_waiter_lap.sh: lapq_cse1 laps 8, 9, 10 and 12 ended ABORT at depart_into's unmount with no
# kernel line of the wait kept.  depart_into above is unchanged for its other caller; these are separate steps a lap
# composes: depart_bg starts the unmount on the node, depart_result_into watches for its result, and when none comes
# inside the bound the lap takes the captures below before anything else touches the pair.
#
# BOUNDS.  One ssh invocation is planned at a 1.5 s round trip.  Measured, the mean is 0.44 s: lapq_cse1 lap 11 took
# 12 s from 'pair up (+79s)' to 'wall=91s' over 27 invocations, three of them slot-table reads and one the unmount.  A
# new capture's bound is twice (the planned round trip + the command's own work on the node); a capture that reuses an
# existing read keeps that read's bound (40 s for a kernel window or journal, 60 s for the slot table).
CPL_UMOUNT_S=90         # the unmount's bound, depart_into's
CPL_STACKS_S=5          # 2 x (1.5 + 1): a few /proc/<pid>/stack files and one pass over /proc/*/stack, under 1 s
CPL_SYSRQ_S=7           # 2 x (1.5 + 2): the command sleeps 1 s after sysrq-w, then reads the ring from its own mark
CPL_COVERS_S=7          # 2 x (1.5 + 2): one grep over the boot's kernel journal (key_ino_into reads the same journal)
CPL_RELEASE_WAIT_S=6    # two polls of 3 s (a round trip rounded up to 2 s, plus the loop's 1 s sleep).  A wait that
                        # ends when the peer unlocks needs under 0.1 s on the node (lapq_cse1 lap 11: the handoff
                        # adopted in the same millisecond, put_super's remainder 826 - 784 = 42 ms), so the first
                        # poll that starts after the unlock sees the result; the second covers one already in flight
CPL_HUNG_PATH_S=34      # what the lap does between declaring the unmount hung and the end of the release wait: 9
                        # invocations at 3 s (twice the planned round trip), sysrq's 1 s sleep, the 6 s release wait.
                        # The node-side kill of the unmount is set this far past its bound, so its signal cannot
                        # reach the unmount before the peer's unlock has been observed

# grab_into <file> <node> <bound s> <cmd>: a capture for the record of a lap that is already past its verdict.  Never
# an ABORT: a failed invocation leaves rsx's status record in the file and the lap goes on, because the captures still
# obtainable must not be lost to the one that was not.  A caller that reads a field from it checks the end marker.
grab_into() { rsx "$3" "$2" "$4" > "$1"; }
# window_grab_into <file> <node> <mark>: the kernel ring from the mark on, as window_into reads it, without the ABORT
window_grab_into() { grab_into "$1" "$2" 40 "dmesg | sed -n \"/$3/,\\\$p\"; echo WINDOW_END"; }
# stacks_into <file> <node>: the kernel stack and state of every umount on the node ('== umount pid='), then of every
# task whose stack names the summary section or a CAW lock wait ('== waiter pid=': a log worker inside a cover holds
# the section's mutex, and the unmount then sleeps behind it with neither name on its own stack), then whether the
# filesystem is still mounted (MOUNTED=<n>).  pidof and /proc/<pid>/stack on a guest; ends STACKS_END.
stacks_into() {
    grab_into "$1" "$2" "$CPL_STACKS_S" 'for p in $(pidof umount); do echo "== umount pid=$p comm=$(cat /proc/$p/comm) state=$(sed -n "s/^State:[[:space:]]*//p" /proc/$p/status)"; cat /proc/$p/stack; done; for f in $(grep -l -E "mxfs_sb_summary|mxfs_sb_runtime_cover|caw_wait_for_grant|mxfs_dlm_caw_lock|mxfs_v5_dlm_inode_lock" /proc/[0-9]*/stack 2>/dev/null); do p=${f#/proc/}; p=${p%/stack}; echo "== waiter pid=$p comm=$(cat /proc/$p/comm) state=$(sed -n "s/^State:[[:space:]]*//p" /proc/$p/status)"; cat $f; done; echo "MOUNTED=$(grep -c " '"$MNT"' mxfs " /proc/mounts)"; echo STACKS_END'
}
# sysrq_w_into <file> <node>: the blocked tasks as the kernel prints them (sysrq-w on a test guest), read from a mark
# written just before; ends SYSRQ_END
sysrq_w_into() {
    local swi_mark="CPL-sysrqw-$LABEL-$$"
    grab_into "$1" "$2" "$CPL_SYSRQ_S" "echo '$swi_mark' > /dev/kmsg; echo w > /proc/sysrq-trigger; sleep 1; dmesg | sed -n \"/$swi_mark/,\\\$p\"; echo SYSRQ_END"
}
# covers_into <file> <node>: this boot's mount, summary-section, self-hold exit and probe lines with their monotonic
# times: when the node's log worker covered (P-SB-RUNTIME-COVER), when a cover could not lock (-LOCK-FAIL), against
# when the probe commands ran; ends COVERS_END
covers_into() {
    grab_into "$1" "$2" "$CPL_COVERS_S" "journalctl -k -b --no-pager -o short-monotonic | grep -aE 'Mounting V|Ending clean mount|Unmounting|P-SB-RUNTIME-COVER|P-SB-SUMMARY-|P-SB-COVER-|P-SELF-STALE-EDEADLK|P-CAW-UPGPROBE|P960-AUTH' | cut -c1-260; echo COVERS_END"
}
# slot_row_try_into <var> <tag> <ino>: slot_row_into without the ABORT: UNREAD when the table read did not complete
slot_row_try_into() {
    grab_into "$OUT/slot_$2.txt" "$H" 60 "$CPL_DUMP $DEV --type inode --max 200000; echo DUMP_RC=\$?"
    if grep -qa '^DUMP_RC=0$' "$OUT/slot_$2.txt"; then
        printf -v "$1" '%s' "$(grep -a "^slot=[0-9]* LIVE .* ino=$3 " "$OUT/slot_$2.txt" | head -1)"
    else
        printf -v "$1" '%s' UNREAD
    fi
}
# probe_report_into <state var> <unlock rc var> <node> <ino>: one invocation: the probe's report command (5), then the
# node's last report for the key ('tenure_mask=0x.. held=.. slot=.. rc=..') and the rc the kernel logged for its last
# unlock (cmd 3) of the key, both from the kernel ring (the journal can trail a line written this instant).  Either
# is empty when the ring has no such line.
probe_report_into() {
    local pri_out
    pri_out=$(on "$3" "f=\$(ls /sys/kernel/debug/mxfs/*/caw_upgrade_probe | head -1); echo '5$CPL_KEYARG' > \$f 2>/dev/null; dmesg | grep -a 'P-CAW-UPGPROBE' | tail -12")
    printf -v "$1" '%s' "$(grep -ao "P-CAW-UPGPROBE-STATE ino=$4 tenure_mask=0x[0-9a-f]* held=-\?[0-9]* slot=[0-9]* rc=-\?[0-9]*" <<<"$pri_out" | tail -1 | sed "s/.* ino=$4 //")"
    printf -v "$2" '%s' "$(grep -ao "P-CAW-UPGPROBE cmd=3 ino=$4 rc=-\?[0-9]*" <<<"$pri_out" | tail -1 | sed 's/.*rc=//')"
}
# depart_bg <node> <tag> <kill s>: the kernel mark (left in CPL_UMARK) and an ordinary unmount started on the node,
# detached from this ssh; /tmp/cpl.umount on the node gets 'UMOUNT_RC=<rc> MS=<wall ms>' when it returns.  <kill s>
# is the node-side `timeout` of the unmount: the lap's own bound is the one depart_result_into is given, and the kill
# sits past what the lap does after that bound, because a fatal signal pending on an unmount that later resumes can
# change how it ends.  An unmount that could not be started is an ABORT: without it "no result" would read as "hung".
depart_bg() {
    local db_s
    CPL_UMARK="CPL-umount-$2-$LABEL-$$"
    on "$1" "echo '$CPL_UMARK' > /dev/kmsg" 15 > /dev/null
    db_s=$(on "$1" "rm -f /tmp/cpl.umount; nohup sh -c \"s=\\\$(date +%s%N); timeout $3 umount $MNT; echo UMOUNT_RC=\\\$? MS=\\\$(( (\\\$(date +%s%N) - s) / 1000000 )) > /tmp/cpl.umount\" >/dev/null 2>&1 & echo started" 15 | tail -1)
    [ "$db_s" = started ] || abort umount-start "the unmount ($2) could not be started on $1 ('$db_s')"
}
# depart_result_into <var> <node> <bound s>: the unmount's result line, polled for until it is there or <bound> s have
# passed (0: one read); empty when the unmount has not returned
depart_result_into() {
    local dri_t0 dri_line=""
    dri_t0=$(date +%s)
    while :; do
        dri_line=$(on "$2" "cat /tmp/cpl.umount 2>/dev/null" 15 | grep -a '^UMOUNT_RC=[0-9]* MS=[0-9]*$' | tail -1)
        [ -n "$dri_line" ] && break
        [ $(( $(date +%s) - dri_t0 )) -ge "$3" ] && break
        sleep 1
    done
    printf -v "$1" '%s' "$dri_line"
}
# depart_window_into <unclean var> <clean var> <node> <tag>: the returned unmount's kernel window from depart_bg's
# mark, as depart_into keeps it: the P-DEPART-UNCLEAN lines and the 'departed clean' lines
depart_window_into() {
    window_into "$OUT/win_umount_$4.txt" "$3" 40 "$CPL_UMARK"
    printf -v "$1" '%s' "$(grep -ac 'P-DEPART-UNCLEAN' "$OUT/win_umount_$4.txt")"
    printf -v "$2" '%s' "$(grep -ac 'departed clean' "$OUT/win_umount_$4.txt")"
}
