#!/bin/bash
# tests/noino_reclaim_lap.sh <configuration>
#
# D-CAW-SOAK-INACT-CERT-EVICT-CLS2-SHUTS-DOWN-BOTH-NODES-AFTER-NOINO-RELEASE-REUSE's reproducer, and the
# acceptance lap of its fix (evict_noino_honor).  In three 2-node CAW integ-soaks a node's mount shut down
# four times on 'P-INACT-CERT-EVICT-CORRUPT cls=2', each ~5 ms after this chain on the same inode:
#   P-NOINO-UNLOCK-LEFT-GRANT   a no-inode release unlocked the grant a freed, reclaimable copy still caches
#   P-REUSE-RELOAD-UNGRANTED    an iget of the reused number reloads that copy from the platter (-EAGAIN)
#   P-INACT-CERT-EVICT-CORRUPT  inode reclaim (mxfs_dlm_evict) checks the copy's deferred inactivation
#                               certificate, the freed incarnation's, against the adopted generation
# HYPOTHESIS H-IC1: reclaim acts on a cached grant a no-inode release already unlocked as if it were still
# held, so the check reads the dead tenure's certificate against the incarnation a reuse reload adopted.
#
# The lap: a fresh prep of the pool's two nodes at <configuration>, a kernel-log follower and a mark on
# both, the module's knobs set and read back (evict_noino_honor from ARM, the counters zeroed,
# dbg_reuse_reclaim_hold_n from HOLDS), then integ-soak's own workload (integrity/node/stampio.py soak:
# temp files renamed over 64 shared names, shared names unlinked, read and listed, and a counter behind a
# POSIX lock) on both nodes at once for SECS seconds.  Then the counters, both kernel logs from the mark,
# verify-soak on every node still mounted (after dropped caches), both unmounts and a cold chk_mxfs -n.
#
# HOLDS (default 10 per node) is the reproducer's lever: the soaks' window is one iget retry, which the
# reclaim worker met about once in two hundred reuse reloads of a released copy; each of the next HOLDS
# such reloads that adopted a live dinode waits one reclaim period before its retry (P-DBG-REUSE-RECLAIM-
# HOLD), so the worker's next pass meets the window.  HOLDS=0 is the soak's own timing.
#
# The counter takes a POSIX lock, which is node-local unless cluster_plock=1 is loaded
# (D-POSIX-AND-FLOCK-LOCKS-ARE-NODE-LOCAL-TWO-NODES-HOLD-ONE-EXCLUSIVE-LOCK): run with
# MXFS_EXTRA_MODARGS=cluster_plock=1, or verify-soak's counter duplicates fill its 20 problem lines before
# a name problem can show.  The lap reads cluster_plock back and grades verify-soak only when it is 1.
#
# EXTRA_CTRS (optional): more module parameter names, comma-separated (a lap queue line's leading
# assignments are split at spaces), read with the counters after the soak and printed in NCL_COUNTERS as
# NCL_CTR <name>=<value>, for a queue that runs this workload to measure another record's switch (loaded
# through MXFS_EXTRA_MODARGS).  Read and printed only: no verdict uses them.
#
# VERIFY_SOLE=A|B (optional; unset, the lap is as before): that node is the survivor.  After the soak's
# counters the other node unmounts cleanly first, so the survivor's verify runs on a mount that is single-node
# again (D-SOLE-SURVIVOR-RECYCLES-A-POISONED-SHELL-WITHOUT-THE-PLATTER-REREAD: a recycle of a shell poisoned
# while the peer was a member).  Before the departure the survivor writes a mark and reads its
# recycle_poisoned_kept/_adopted/_refused/_current counters; after it, a readdir of the soak's directory once
# a second (at most 30) until P-SOLE-SURVIVOR follows the mark (a probe: it prints because the prep loads the
# module with dyndbg=+p, tests/setup/prep_node.sh, and without it single=0 reads as not exposed); then the
# survivor alone drops its caches, runs verify-soak and a stat of every name under the soak's directory
# (ls -lR), and reads the counters again.  NCL_SOLE prints the departure and whether the survivor went
# single-node; NCL_SOLE_RECYCLE the counters' differences over the survivor's verify (exact: the
# P-RECYCLE-POISONED lines stop at 4000 a module load, which a soak can spend) and, from its kernel log after
# the mark, the P-RECYCLE-POISONED lines by outcome and the P55C-FREE-FOREIGN, P-DIALLOC-DISKLIVE and
# P3-SKIP-DBLFREE lines; exposed=1 when it went single-node and the differences add up to more than 0.
# Measures only: no verdict below reads them, and the departed node's verify-soak is not required.
# SOLE_REREAD=0|1 (with VERIFY_SOLE): written to the survivor's recycle_poisoned_reread just before the
# departure (NCL_SOLE prints what it reads back), so two laps can share the two-node soak's setting and differ
# only in the single-node phase.
#
#   ARM=control (evict_noino_honor=0):
#     RESULT: SUPPORTED       at least one P-INACT-CERT-EVICT-CORRUPT, every class-2 P-INACT-CERT-EVICT
#                             line says noino=1 honor=0, and a P-EVICT-NOINO-RELEASED honor=0 line of the
#                             same inode precedes each corrupt line on its node
#     RESULT: FALSIFIED       a class-2 line with noino=0 (a class-2 certificate no no-inode release
#                             explains), or a corrupt line no P-EVICT-NOINO-RELEASED line precedes
#     RESULT: NOT-REPRODUCED  holds were taken and no class-2 line followed
#     RESULT: VACUOUS         no hold taken and no class-2 line (HOLDS>0), or no released inode reached
#                             reclaim at all
#   ARM=fix (evict_noino_honor=1):
#     RESULT: PASS            no P-INACT-CERT-EVICT-CORRUPT, no shutdown, BUG, Oops, hung-task or
#                             corruption line; evict_noino_honored > 0; with HOLDS>0 a hold was taken and
#                             evict_noino_cls2 > 0: an honored eviction whose certificate the check classes 2
#                             without the honor (the shape that shut the soaks down; counted exactly, where
#                             the P-INACT-CERT-EVICT orig=2 lines are capped);
#                             both soaks finished with every bad count 0 (stall included) but the names
#                             thread's ESTALE errors, and no PROBLEM error line with another errno;
#                             verify-soak torn/foreign/future/gone/error/stall 0 on both nodes
#                             (cluster_plock=1), its stale no more than the counter's duplicates plus the
#                             unrenamed temps and its missing no more than the counter's gaps (NCL_LEDGER);
#                             the cold chk_mxfs -n exited 0.  The names errors and the unrenamed temps are
#                             printed as NCL_RECORDED (another open record's, see the grading block); a
#                             counter duplicate or gap prints NCL_INTEGRITY
#     RESULT: FAIL            any of those not met (the reasons follow)
#     RESULT: VACUOUS         no released inode reached reclaim (evict_noino_released 0 on both)
#   RESULT: INVALID <why>     the lap could not measure (no pool nodes, a knob missing from the module, a
#                             node unmounted after the prep, a kernel log without both marks)
#
# Exit: 0 SUPPORTED or PASS, 1 any other verdict, 3 the prep failed, 4 INVALID, 2 usage.
#
# Bound for a lap queue line (derived, each step's own bound): run.sh's prep_cluster budget 300 s; the
# followers 2 x 20 s and the marks and knobs 2 x 20 s; soak-init 60 s; the soak SECS + 120 s; the counters
# 2 x 20 s; dropped caches 2 x 60 s; verify-soak 2 x 120 s; the end marks 2 x 20 s and the kernel-log
# pulls 2 x 60 s; two unmounts 2 x 40 s; the cold check 130 s.
# 300 + 80 + 60 + 120 + 40 + 120 + 240 + 160 + 80 + 130 = 1330 s + SECS (SECS=600: 1930 s).
# VERIFY_SOLE drops the departed node's dropped caches (60 s), verify-soak (120 s) and unmount (40 s) and adds
# the survivor's probe, mark and first counter read (20 s), the departure's unmount (40 s), the single-node
# wait (40 s), its stat pass (60 s) and second counter read (20 s): 180 s for 220 s, so the bound is unchanged.
# LATPROBE=1 adds the probe's starts 2 x 20 s, its stops 2 x 20 s, 3 s for its last samples and its pulls 2 x 30 s:
# 143 s (SECS=600: 2073 s).  DROPCACHE_EVERY adds its starts 2 x 20 s and its stops 2 x 20 s: 80 s more.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration> (its two nodes are the pool's, MXFS_POOL_NODES)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
eval "$(python3 tools/configuration.py shell "$CONFIG")" || { echo "RESULT: INVALID not a configuration: $CONFIG"; exit 2; }
[ "$CFG_NODES" = 2 ] || { echo "RESULT: INVALID $CONFIG is not a 2-node configuration"; exit 2; }
ARM=${ARM:-}
case $ARM in control) HONOR=0 ;; fix) HONOR=1 ;; *) echo "RESULT: INVALID ARM must be control or fix, not '$ARM'"; exit 2 ;; esac
HOLDS=${HOLDS:-10}; SECS=${SECS:-600}
case $HOLDS in ''|*[!0-9]*) echo "RESULT: INVALID HOLDS must be a whole number: $HOLDS"; exit 2 ;; esac
case $SECS in ''|*[!0-9]*|0) echo "RESULT: INVALID SECS must be a positive whole number of seconds: $SECS"; exit 2 ;; esac
EXTRA_CTRS=${EXTRA_CTRS:-}
case $EXTRA_CTRS in *[!a-z0-9_,]*) echo "RESULT: INVALID EXTRA_CTRS must be module parameter names joined by commas: $EXTRA_CTRS"; exit 2 ;; esac
EXTRA_CTRS=${EXTRA_CTRS//,/ }
VERIFY_SOLE=${VERIFY_SOLE:-}
case $VERIFY_SOLE in ''|A|B) ;; *) echo "RESULT: INVALID VERIFY_SOLE must be A or B (the survivor), not '$VERIFY_SOLE'"; exit 2 ;; esac
SOLE_REREAD=${SOLE_REREAD:-}
case $SOLE_REREAD in ''|0|1) ;; *) echo "RESULT: INVALID SOLE_REREAD must be 0 or 1, not '$SOLE_REREAD'"; exit 2 ;; esac
[ -z "$SOLE_REREAD" ] || [ -n "$VERIFY_SOLE" ] || { echo "RESULT: INVALID SOLE_REREAD needs VERIFY_SOLE"; exit 2; }
STALL=$(python3 -c "import json; print(json.load(open('data/release_policy.json'))['stall_limit_s'])") \
    || { echo "RESULT: INVALID no stall_limit_s in data/release_policy.json"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
ST="python3 /src/mxfs/integrity/node/stampio.py"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/noino_reclaim/${stamp}_${CONFIG//\//-}_${ARM}_h${HOLDS}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="NCL-$stamp-$$"
KL=/root/ncl_$stamp.kmsg
DIR="$MNT/ncl_$stamp"
RUN="ncl-$stamp"
echo "NCL_LAP_START config=$CONFIG arm=$ARM honor=$HONOR holds=$HOLDS secs=$SECS stall_s=$STALL A=$A B=$B modargs='${MXFS_EXTRA_MODARGS:-}' extra_ctrs='$EXTRA_CTRS'${VERIFY_SOLE:+ verify_sole=$VERIFY_SOLE}${SOLE_REREAD:+ sole_reread=$SOLE_REREAD} evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    # a non-zero exit is written into the capture (RCMD_RC=: 124 the bound, 255 ssh itself, else the command or
    # sshpass), never an NCL_ line, so no parse changes.  Under the host storm captures came back holding the ssh
    # banner alone, with nothing to say why (lapq_ctx3 laps 2-4: A's END mark, B's verify and umount)
    local rc
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
    rc=$?
    [ "$rc" = 0 ] || echo "RCMD_RC=$rc" >> "$3"
    return "$rc"
}
ncl() {  # <file>: the lap's own lines, never the ssh client's chatter
    grep -a '^NCL_' "$1" | tr '\n' ' ' | sed 's/ $//'
}
addr_of() { if [ "$1" = A ]; then echo "$AA"; else echo "$BA"; fi; }

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

KNOBS="evict_noino_honor=$HONOR evict_noino_released=0 evict_noino_honored=0 evict_noino_wire_held=0 evict_noino_cls2=0 dbg_reuse_reclaim_held=0 noino_release_marked=0 recycle_released_reset=0 skip_dblfree_count=0 dbg_reuse_reclaim_hold_n=$HOLDS"
for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 20 "$EV/follow_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo NCL_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
    grep -aq '^NCL_FOLLOW pid=[0-9]' "$EV/follow_$n.txt" || { echo "RESULT: INVALID no kernel-log follower on $n: $(tail -1 "$EV/follow_$n.txt")"; exit 4; }
    # the knobs, each written and read back; a module without them prints 'absent'
    rcmd "$addr" 20 "$EV/dev_$n.txt" "echo '$MARK' > /dev/kmsg; echo NCL_DEV=\$(findmnt -n -o SOURCE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion) cluster_plock=\$(cat /sys/module/mxfs/parameters/cluster_plock 2>/dev/null || echo absent); cd /sys/module/mxfs/parameters && for kv in $KNOBS; do k=\${kv%%=*}; v=\${kv#*=}; if [ -w \$k ]; then echo \$v > \$k; echo NCL_KNOB \$k=\$(cat \$k) want=\$v; else echo NCL_KNOB \$k=absent want=\$v; fi; done"
done
echo "NCL_DEVICES A: $(ncl "$EV/dev_A.txt" | cut -c1-200) B: $(ncl "$EV/dev_B.txt" | cut -c1-200)"
for n in A B; do
    grep -aq '^NCL_DEV=/' "$EV/dev_$n.txt" || { echo "RESULT: INVALID $n had no mount after the prep"; exit 4; }
    bad=$(grep -a '^NCL_KNOB ' "$EV/dev_$n.txt" | awk '{split($2, kv, "="); w = substr($3, 6); if (kv[2] != w) print kv[1] "=" kv[2] "(want " w ")"}' | tr '\n' ' ')
    [ -z "$bad" ] || { echo "RESULT: INVALID $n did not take the knobs: $bad"; exit 4; }
    # one NCL_KNOB line per KNOBS entry, counted from the list itself (a constant 9 went stale when
    # skip_dblfree_count joined KNOBS and voided lapq_smf1's control laps: 'printed 10 of the 9')
    nknobs=$(wc -w <<<"$KNOBS")
    [ "$(grep -a -c '^NCL_KNOB ' "$EV/dev_$n.txt")" = "$nknobs" ] || { echo "RESULT: INVALID $n printed $(grep -a -c '^NCL_KNOB ' "$EV/dev_$n.txt") of the $nknobs knob lines"; exit 4; }
done
PLOCK=$(grep -a -o 'cluster_plock=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)
SRCV=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)
SRCVB=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_B.txt" | head -1 | cut -d= -f2)
[ -n "$SRCV" ] && [ "$SRCV" = "$SRCVB" ] || { echo "RESULT: INVALID the nodes run different modules ($SRCV, $SRCVB)"; exit 4; }
DEV=$(grep -a -o '^NCL_DEV=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)

rcmd "$AA" 60 "$EV/soak_init.txt" "$ST soak-init --dir $DIR --node 1 --run $RUN"
grep -aq '^SOAK_INIT_DONE' "$EV/soak_init.txt" || { echo "RESULT: INVALID soak-init on A: $(tail -2 "$EV/soak_init.txt" | tr '\n' ' ')"; exit 4; }
# Under tests/with_host_load.sh LOAD=1 the host load starts now, when the prep (and its host preflight, which refuses a
# loaded host) is done and the soak is about to run: the wrapper waits for this file (HOSTLOAD_START_MARK) and a lap
# that never touches it gets no load.  Unset outside the wrapper: nothing happens.
[ -n "${HOSTLOAD_START_MARK:-}" ] && { : > "$HOSTLOAD_START_MARK"; echo "NCL_HOSTLOAD_MARK touched $(date -u +%FT%TZ)"; }
# LATPROBE=1: tests/lib/lun_latency_probe.sh on both nodes for the soak's window, the LUN's per-I/O latency as each
# node sees it (read-only), the instrument a native-XFS arm on the same LUN shares (tests/noino_soak_xfs_lap.sh).
# Unset: nothing starts, the lap is as before.
LATP=/root/ncl_$stamp.latp
if [ "${LATPROBE:-0}" = 1 ]; then
    for n in A B; do
        rcmd "$(addr_of $n)" 20 "$EV/latp_start_$n.txt" "rm -f $LATP $LATP.stop; nohup setsid bash /src/mxfs/tests/lib/lun_latency_probe.sh $DEV $LATP 2 $LATP.stop $((SECS + 240)) > /dev/null 2>&1 < /dev/null & sleep 1; head -1 $LATP"
        echo "NCL_LATP_START $n: $(grep -a -m1 '^LATP_' "$EV/latp_start_$n.txt" | cut -c1-200)"
    done
fi
# DROPCACHE_EVERY=<s> (a diagnostic, unset = nothing): both nodes drop their dentry and inode caches every <s> seconds
# for the soak's window, so freed inodes are reclaimed (and their cached lock grants released) while the soak runs
# (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR, H-PEERCACHE).  Stopped with the soak.
DROPC=/root/ncl_$stamp.dropc
if [ -n "${DROPCACHE_EVERY:-}" ]; then
    case $DROPCACHE_EVERY in *[!0-9]*|0) echo "RESULT: INVALID DROPCACHE_EVERY must be a positive whole number of seconds"; exit 2 ;; esac
    for n in A B; do
        rcmd "$(addr_of $n)" 20 "$EV/dropc_start_$n.txt" "rm -f $DROPC.stop; nohup setsid sh -c 'n=0; while [ ! -e $DROPC.stop ] && [ \$n -lt $(( (SECS + 240) / DROPCACHE_EVERY )) ]; do echo 2 > /proc/sys/vm/drop_caches; n=\$((n+1)); sleep $DROPCACHE_EVERY; done; echo \$n > $DROPC.count' > /dev/null 2>&1 < /dev/null & echo NCL_DROPC_STARTED"
    done
fi
echo "NCL_SOAK_START $(date -u +%FT%TZ) secs=$SECS"
pids=()
for n in A B; do
    addr=$(addr_of $n); id=1; [ "$n" = B ] && id=2
    # stderr apart: a writer that dies prints no tally, only a traceback
    ( timeout $((SECS + 120)) "$SSH" "$addr" "$ST soak --dir $DIR --node $id --run $RUN --seconds $SECS --stall-s $STALL; echo NCL_SOAK_RC=\$?" < /dev/null > "$EV/soak_$n.txt" 2> "$EV/soak_$n.err"; echo "NCL_SOAK_SSH_RC=$?" >> "$EV/soak_$n.txt" ) &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
echo "NCL_SOAK_END $(date -u +%FT%TZ)"
if [ -n "${DROPCACHE_EVERY:-}" ]; then
    for n in A B; do
        rcmd "$(addr_of $n)" 20 "$EV/dropc_stop_$n.txt" "touch $DROPC.stop; sleep $((DROPCACHE_EVERY + 1)); echo NCL_DROPC drops=\$(cat $DROPC.count 2>/dev/null)"
        echo "NCL_DROPC $n: $(grep -a -o 'NCL_DROPC drops=[0-9]*' "$EV/dropc_stop_$n.txt")"
    done
fi
if [ "${LATPROBE:-0}" = 1 ]; then
    for n in A B; do
        rcmd "$(addr_of $n)" 20 "$EV/latp_stop_$n.txt" "touch $LATP.stop"
    done
    sleep 3
    for n in A B; do
        rcmd "$(addr_of $n)" 30 "$EV/latp_$n.txt" "cat $LATP; rm -f $LATP $LATP.stop"
        echo "NCL_LATP $n: $(tests/lib/latp_summary.sh "$EV/latp_$n.txt" 2)"
    done
fi
for n in A B; do
    echo "NCL_SOAK $n: $(grep -a -E '^SOAK_DONE|^INTEG_SOAK_NAMES|^INTEG_SOAK_COUNTER|^NCL_SOAK' "$EV/soak_$n.txt" | tr '\n' ' ' | cut -c1-600)"
    grep -a '^PROBLEM' "$EV/soak_$n.txt" | head -4 | sed 's/^/    /'
    grep -a '^SLOWEST ' "$EV/soak_$n.txt" | sed "s/^/NCL_SLOWEST $n: /" | cut -c1-300
done

for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 20 "$EV/ctr_$n.txt" "cd /sys/module/mxfs/parameters && for k in evict_noino_honor evict_noino_released evict_noino_honored evict_noino_wire_held evict_noino_cls2 dbg_reuse_reclaim_held dbg_reuse_reclaim_hold_n noino_release_marked recycle_released_reset skip_dblfree_count cluster_plock $EXTRA_CTRS; do echo NCL_CTR \$k=\$(cat \$k 2>/dev/null || echo absent); done; echo 0 > dbg_reuse_reclaim_hold_n; echo NCL_MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    echo "NCL_COUNTERS $n: $(ncl "$EV/ctr_$n.txt")"
done
ctr() {  # <node> <name>: one counter's value (0 when unreadable)
    local v
    v=$(grep -a -o "^NCL_CTR $2=[0-9]*" "$EV/ctr_$1.txt" | cut -d= -f2)
    echo "${v:-0}"
}

# VERIFY_SOLE: the other node departs cleanly before the verify, so the survivor verifies alone (the header).
GONE=""
SOLE_CTRS="recycle_poisoned_kept recycle_poisoned_adopted recycle_poisoned_refused recycle_poisoned_current"
if [ -n "$VERIFY_SOLE" ]; then
    S=$VERIFY_SOLE; GONE=A; [ "$S" = A ] && GONE=B
    saddr=$(addr_of "$S"); gaddr=$(addr_of "$GONE")
    if grep -aq '^NCL_MOUNTED=1' "$EV/ctr_$S.txt" && grep -aq '^NCL_MOUNTED=1' "$EV/ctr_$GONE.txt"; then
        rcmd "$saddr" 20 "$EV/sole_pre_$S.txt" "echo '$MARK-SOLE' > /dev/kmsg; cd /sys/module/mxfs/parameters && for k in $SOLE_CTRS; do echo NCL_SOLE_PRE \$k=\$(cat \$k 2>/dev/null || echo absent); done; ${SOLE_REREAD:+echo $SOLE_REREAD > recycle_poisoned_reread;} echo NCL_SOLE_REREAD=\$(cat recycle_poisoned_reread 2>/dev/null || echo absent)"
        rcmd "$gaddr" 40 "$EV/sole_umount_$GONE.txt" "timeout 35 umount $MNT; echo NCL_UMOUNT_RC=\$?"
        rcmd "$saddr" 40 "$EV/sole_wait_$S.txt" "for i in \$(seq 1 30); do ls $DIR > /dev/null 2>&1; if awk '/$MARK-SOLE\$/{f=1} f && /P-SOLE-SURVIVOR/{s=1} END{exit !s}' $KL; then echo NCL_SOLE_SINGLE=1 after_s=\$i; exit 0; fi; sleep 1; done; echo NCL_SOLE_SINGLE=0 after_s=30"
        echo "NCL_SOLE survivor=$S departed=$GONE $(grep -a -o '^NCL_SOLE_REREAD=[^ ]*' "$EV/sole_pre_$S.txt") $(ncl "$EV/sole_umount_$GONE.txt") $(ncl "$EV/sole_wait_$S.txt")"
    else
        echo "NCL_SOLE not run: both nodes must still be mounted before the departure"
        GONE=""
    fi
fi

# Every node still mounted verifies what the soak left, after dropping its caches.
VERIFIED=""
for n in A B; do
    addr=$(addr_of $n)
    [ "$n" != "$GONE" ] || { echo "NCL_VERIFY $n: not run (departed before the verify, VERIFY_SOLE)"; continue; }
    grep -aq '^NCL_MOUNTED=1' "$EV/ctr_$n.txt" || { echo "NCL_VERIFY $n: not run (the mount is gone)"; continue; }
    rcmd "$addr" 60 "$EV/drop_$n.txt" "sync; echo 3 > /proc/sys/vm/drop_caches; echo NCL_DROP_OK"
done
for n in A B; do
    addr=$(addr_of $n)
    [ "$n" != "$GONE" ] || continue
    grep -aq '^NCL_MOUNTED=1' "$EV/ctr_$n.txt" || continue
    rcmd "$addr" 120 "$EV/verify_$n.txt" "$ST verify-soak --dir $DIR --run $RUN $EV/soak_A.txt $EV/soak_B.txt;                      echo NCL_VERIFY_RC=\$?"
    echo "NCL_VERIFY $n: $(grep -a -E '^INTEG_SOAK |^NCL_VERIFY_RC' "$EV/verify_$n.txt" | tr '\n' ' ')"
    grep -a '^PROBLEM' "$EV/verify_$n.txt" | head -4 | sed 's/^/    /'
    VERIFIED="$VERIFIED $n"
done
if [ -n "$GONE" ]; then
    rcmd "$saddr" 60 "$EV/sole_stat_$S.txt" "ls -lR $DIR > /dev/null 2> /root/ncl_sole_stat.err; echo NCL_SOLE_STAT_RC=\$? errors=\$(wc -l < /root/ncl_sole_stat.err); head -5 /root/ncl_sole_stat.err; rm -f /root/ncl_sole_stat.err"
    rcmd "$saddr" 20 "$EV/sole_post_$S.txt" "cd /sys/module/mxfs/parameters && for k in $SOLE_CTRS; do echo NCL_SOLE_POST \$k=\$(cat \$k 2>/dev/null || echo absent); done"
fi

unread=""
# The END mark: each attempt appended to end_<n>.txt with ssh's exit status (MXFS_RS_STATUS: the chokepoint adds one
# line when the invocation returned non-zero), up to three attempts 2 s apart.  One attempt with no status kept lost
# A's mark in two laps running (lapq_ctx3 laps 2 and 3: end_A.txt held the ssh banner alone, written 0.2 s after the
# step began, so the remote command never ran and nothing said why), voiding laps whose soak had measured.  The mark
# is the harness's own line, not what the lap grades; every attempt and its status stays in the evidence.
for n in A B; do
    addr=$(addr_of $n)
    : > "$EV/end_$n.txt"
    for try in 1 2 3; do
        echo "NCL_END_TRY $try $(date -u +%FT%T.%3NZ)" >> "$EV/end_$n.txt"
        MXFS_RS_STATUS=1 timeout 20 "$SSH" "$addr" "echo '$MARK-END' > /dev/kmsg; echo NCL_END_OK" < /dev/null >> "$EV/end_$n.txt" 2>&1
        echo "NCL_END_TRY_RC $try $?" >> "$EV/end_$n.txt"
        grep -aq '^NCL_END_OK' "$EV/end_$n.txt" && break
        sleep 2
    done
    [ "$try" = 1 ] || echo "NCL_END $n: the END mark took $try attempt(s): $(grep -a -E '^NCL_END_TRY_RC|^MXFS-RS-STATUS' "$EV/end_$n.txt" | tr '\n' ' ')"
done
sleep 1
for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 60 "$EV/kmsg_$n.txt" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid"
    grep -aq "$MARK-END" "$EV/kmsg_$n.txt" || unread="$unread $n"
done

# Per node: the certificate check's lines, the released inodes reclaim reached, the holds, and every line
# that means a node or the kernel failed.  An inode's incarnation is "moved" when its generation is
# neither the certificate's incarnation nor the one after it (u32): the shape the check classes 2.
kstat() {  # <node>
    awk '
    function f(name,   i, n, kv) { n = split($0, kv, " "); for (i = 1; i <= n; i++) if (index(kv[i], name "=") == 1) return substr(kv[i], length(name) + 2); return "" }
    function moved(g, c) { return g != c && g != (c + 1) % 4294967296 }
    /P-EVICT-NOINO-RELEASED ino=/ { ev++; if (moved(f("gen") + 0, f("incarn") + 0)) evm++; if (f("wire_mode") != "0") evw++; if (f("honor") == "0") seen[f("ino")] = 1 }
    /P-INACT-CERT-EVICT ino=/ { c = f("cls"); cert++; cls[c]++
        if (c == "2" && f("noino") != "1") cls2_bare++
        if (c == "2" && f("noino") == "1" && f("honor") == "0") cls2_noino++
        if (c == "1" && f("honor") == "1" && f("orig") == "2") met++ }
    /P-INACT-CERT-EVICT-CORRUPT ino=/ { corrupt++
        if (f("cls") == "2") { corrupt2++; if (seen[f("ino")]) chained++; else unchained++ } else corrupt3++ }
    /P-DBG-REUSE-RECLAIM-HOLD ino=/ { holds++ }
    /P-NOINO-UNLOCK-LEFT-GRANT ino=/ { left++ }
    /P-REUSE-RELOAD-UNGRANTED ino=/ { reload++ }
    /P237-EVICT-OBLIGATION/ { p237++ }
    /P-RELMARK-INO-UNMARKED/ { unmarked++ }
    /Shutting down filesystem|Corruption of in-memory data|xfs_do_force_shutdown|P-SESSION-POISON/ { shut++ }
    /BUG:|Oops|hung_task|blocked for more than/ { fault++ }
    END { printf "corrupt=%d corrupt2=%d corrupt3=%d chained=%d unchained=%d cert=%d cls1=%d cls2=%d cls3=%d cls2_noino=%d cls2_bare=%d met=%d evict_noino=%d evict_noino_moved=%d evict_noino_wire=%d holds=%d left_grant=%d reuse_reload=%d p237=%d relmark_unmarked=%d shutdown=%d fault=%d\n",
        corrupt, corrupt2, corrupt3, chained, unchained, cert, cls["1"], cls["2"], cls["3"], cls2_noino, cls2_bare, met, ev, evm, evw, holds, left, reload, p237, unmarked, shut, fault }
    ' "$EV/kmsg_$1.txt"
}
for n in A B; do
    eval "KS_$n=\"\$(kstat $n)\""
    eval "echo \"NCL_KMSG $n: \$KS_$n\""
done
ks() {  # <node> <field>: one count from that node's kstat line (0 when absent)
    local s v
    eval "s=\$KS_$1"
    v=$(echo " $s" | grep -o " $2=[0-9]*" | head -1 | cut -d= -f2)
    echo "${v:-0}"
}
sum() { echo $(( $(ks A "$1") + $(ks B "$1") )); }

# VERIFY_SOLE's measures: the survivor's recycle counters over its verify (exact), and its kernel log after
# the departure's mark (the P-RECYCLE-POISONED lines are capped, the free-over-live lines are not graded here).
if [ -n "$GONE" ]; then
    sdelta=""; stot=0
    for k in $SOLE_CTRS; do
        a=$(grep -a -o "^NCL_SOLE_PRE $k=[0-9]*" "$EV/sole_pre_$S.txt" | cut -d= -f2)
        b=$(grep -a -o "^NCL_SOLE_POST $k=[0-9]*" "$EV/sole_post_$S.txt" | cut -d= -f2)
        if [ -n "$a" ] && [ -n "$b" ]; then d=$((b - a)); stot=$((stot + d)); else d="?"; fi
        sdelta="$sdelta ${k#recycle_poisoned_}=$d"
    done
    SKL=$(awk -v m="$MARK-SOLE" '
        $0 ~ (m "$") { f = 1; next }
        !f { next }
        /P-RECYCLE-POISONED ino=/ { lines++; for (i = 1; i <= NF; i++) if ($i ~ /^outcome=/) o[substr($i, 9)]++ }
        /P55C-FREE-FOREIGN/ { ff++ }
        /P-DIALLOC-DISKLIVE ino=/ { dl++ }
        /P3-SKIP-DBLFREE/ { df++ }
        END { printf "lines=%d kept=%d adopted=%d refused=%d current=%d error=%d free_foreign=%d disklive=%d dblfree=%d",
              lines, o["kept"], o["adopted"], o["refused"], o["current"], o["error"], ff, dl, df }' "$EV/kmsg_$S.txt")
    single=$(grep -a -o '^NCL_SOLE_SINGLE=[01]' "$EV/sole_wait_$S.txt" | cut -d= -f2)
    exposed=0; [ "${single:-0}" = 1 ] && [ "$stot" -gt 0 ] && exposed=1
    echo "NCL_SOLE_RECYCLE survivor=$S single=${single:-0} exposed=$exposed ctr_delta:$sdelta kmsg_after_mark: $SKL $(ncl "$EV/sole_stat_$S.txt")"
fi

for n in A B; do
    addr=$(addr_of $n)
    # the departed node unmounted before the verify: that unmount is its unmount
    if [ "$n" = "$GONE" ]; then cp "$EV/sole_umount_$n.txt" "$EV/umount_$n.txt"; continue; fi
    rcmd "$addr" 40 "$EV/umount_$n.txt" "timeout 35 umount $MNT; echo NCL_UMOUNT_RC=\$?"
done
echo "NCL_UMOUNT A: $(ncl "$EV/umount_A.txt") B: $(ncl "$EV/umount_B.txt")"
# UNLOAD_CHECK=1: what the unmount and the module unload print after the follower stopped -- 'Busy inodes
# after unmount', the leaked-inode totals (P202-LEAKED-INODE-*) the unload prints, slab warnings: the
# consequence of an inode reference nobody owns, which the kept kmsg_<n>.txt (cut at the END mark) cannot
# hold.  The next prep loads the module again; without UNLOAD_CHECK the module stays loaded, as before.
if [ "${UNLOAD_CHECK:-0}" = 1 ]; then
    for n in A B; do
        addr=$(addr_of $n)
        rcmd "$addr" 45 "$EV/postumount_$n.txt" "timeout 30 rmmod mxfs; echo NCL_RMMOD_RC=\$?; dmesg | awk '/$MARK-END\$/{f=1} f'"
    done
    echo "NCL_UNLOAD A: rmmod_rc=$(grep -a -o '^NCL_RMMOD_RC=[0-9]*' "$EV/postumount_A.txt" | cut -d= -f2) lines=$(wc -l < "$EV/postumount_A.txt") B: rmmod_rc=$(grep -a -o '^NCL_RMMOD_RC=[0-9]*' "$EV/postumount_B.txt" | cut -d= -f2) lines=$(wc -l < "$EV/postumount_B.txt")"
fi
chk_rc=none
if grep -aq '^NCL_UMOUNT_RC=0' "$EV/umount_A.txt" && grep -aq '^NCL_UMOUNT_RC=0' "$EV/umount_B.txt" && [ -n "$DEV" ]; then
    rcmd "$AA" 130 "$EV/chk.txt" "timeout 120 /src/mxfs/tools/chk_mxfs -n $DEV; echo NCL_CHK_RC=\$?"
    chk_rc=$(grep -a -o '^NCL_CHK_RC=[0-9]*' "$EV/chk.txt" | cut -d= -f2)
    echo "NCL_CHK $DEV on A rc=${chk_rc:-none} $(grep -a 'ERROR\|clean' "$EV/chk.txt" | head -2 | tr '\n' ' ' | cut -c1-200)"
fi

[ -z "$unread" ] || { echo "RESULT: INVALID a kernel log without both marks:$unread (evidence=$EV)"; exit 4; }

# From both nodes' soak ledgers: the counter's values written more than once and the values 1..n never
# written (each duplicate an update lost under a lock that should have excluded the other node), and the temp
# files acknowledged but never renamed (a rename that failed leaves its temp; verify-soak counts each such
# temp as 'stale', beside the counter's duplicates).
LSTAT=$(cat "$EV/soak_A.txt" "$EV/soak_B.txt" 2>/dev/null | awk '
    /^INC [0-9]+$/ { n++; c[$2]++ }
    /^ACK [0-9]/ { ack++ }
    /^REN [0-9]/ { ren++ }
    END { d = 0; for (v in c) if (c[v] > 1) d++; g = 0; for (i = 1; i <= n; i++) if (!(i in c)) g++
          printf "incs=%d dups=%d gaps=%d ack=%d ren=%d unrenamed=%d\n", n, d, g, ack, ren, ack - ren }')
lv() { local v; v=$(echo " $LSTAT" | grep -o " $1=[0-9-]*" | cut -d= -f2); echo "${v:-0}"; }
echo "NCL_LEDGER $LSTAT"
if [ "$(lv dups)" != 0 ] || [ "$(lv gaps)" != 0 ]; then
    echo "NCL_INTEGRITY the counter lost updates: dups=$(lv dups) gaps=$(lv gaps) with cluster_plock=${PLOCK:-absent} -- with it 1, a defect to file at once"
fi
released=$(( $(ctr A evict_noino_released) + $(ctr B evict_noino_released) ))
honored=$(( $(ctr A evict_noino_honored) + $(ctr B evict_noino_honored) ))
held=$(( $(ctr A dbg_reuse_reclaim_held) + $(ctr B dbg_reuse_reclaim_held) ))
cls2h=$(( $(ctr A evict_noino_cls2) + $(ctr B evict_noino_cls2) ))
SUMMARY="arm=$ARM holds=$HOLDS srcversion=$SRCV released=$released honored=$honored cls2_honored=$cls2h held=$held wire_held=$(( $(ctr A evict_noino_wire_held) + $(ctr B evict_noino_wire_held) )) corrupt2=$(sum corrupt2) corrupt3=$(sum corrupt3) cls2=$(sum cls2) met_lines=$(sum met) chk_rc=${chk_rc:-none} cluster_plock=${PLOCK:-absent}"
# a class-3 shutdown (an inactivation left its certificate ACTIVE) is another failure than H-IC1's: named
# in every verdict, graded against H-IC1 by no arm, and filed on its own
[ "$(sum corrupt3)" = 0 ] || echo "NCL_NOTE class-3 shutdowns: $(sum corrupt3) -- not H-IC1's shape; file them on their own"

if [ "$ARM" = control ]; then
    if [ "$(sum cls2_bare)" -gt 0 ] || [ "$(sum unchained)" -gt 0 ]; then
        echo "RESULT: FALSIFIED class-2 lines with no no-inode release behind them: cls2_bare=$(sum cls2_bare) unchained=$(sum unchained) $SUMMARY evidence=$EV"; exit 1
    fi
    if [ "$(sum corrupt2)" -gt 0 ] && [ "$(sum cls2_noino)" = "$(sum cls2)" ] && [ "$(sum chained)" = "$(sum corrupt2)" ]; then
        echo "RESULT: SUPPORTED $SUMMARY evidence=$EV"; exit 0
    fi
    if [ "$released" = 0 ]; then
        echo "RESULT: VACUOUS no released inode reached reclaim $SUMMARY evidence=$EV"; exit 1
    fi
    if [ "$HOLDS" -gt 0 ] && [ "$held" = 0 ]; then
        echo "RESULT: VACUOUS no hold taken $SUMMARY evidence=$EV"; exit 1
    fi
    echo "RESULT: NOT-REPRODUCED $SUMMARY evidence=$EV"; exit 1
fi

fail=""
[ "$released" -gt 0 ] || { echo "RESULT: VACUOUS no released inode reached reclaim $SUMMARY evidence=$EV"; exit 1; }
[ "$(sum corrupt)" = 0 ] || fail="$fail corrupt=$(sum corrupt);"
[ "$(sum shutdown)" = 0 ] || fail="$fail shutdown_lines=$(sum shutdown);"
[ "$(sum fault)" = 0 ] || fail="$fail fault_lines=$(sum fault);"
[ "$honored" -gt 0 ] || fail="$fail honored=0;"
if [ "$HOLDS" -gt 0 ]; then
    [ "$held" -gt 0 ] || fail="$fail no hold taken;"
    [ "$cls2h" -gt 0 ] || fail="$fail no honored eviction met the class-2 shape (evict_noino_cls2=0);"
fi
# Another open record shows in these tallies, so its counts are recorded here and not graded against H-IC1
# (amended 2026-11-07, before any fix lap ran).  The names thread's 'error' count holds the ESTALE escapes on
# rename and unlink of D-2NODE-SHARED-DIR-RENAME-UNLINK-CONTENTION-RETURNS-EIO-CAW-ESTALE-TCP; a PROBLEM error
# line (the tally keeps its first 20 problems) naming any other errno still fails.  Each rename that failed
# leaves its temp, which verify-soak counts as 'stale', so its 'stale' is graded net of the ledgers' unrenamed
# temps and the counter's duplicates, and its 'missing' net of the counter's gaps (NCL_LEDGER); duplicates or
# gaps themselves are the POSIX record's and print as NCL_INTEGRITY.  Every other class of verify-soak and of
# the soak's two tallies still fails.
for n in A B; do
    grep -aq '^SOAK_DONE' "$EV/soak_$n.txt" || { fail="$fail soak on $n did not finish;"; continue; }
    line=$(grep -a "^INTEG_SOAK_NAMES " "$EV/soak_$n.txt" | tail -1)
    if [ -z "$line" ] || grep -qE ' (missing|torn|stale|foreign|future|gone|stall)=[1-9]' <<<"$line"; then
        fail="$fail soak-names on $n: ${line:-no tally};"
    fi
    other=$(grep -a '^PROBLEM error ' "$EV/soak_$n.txt" | grep -av 'Errno 116\]' | head -1)
    [ -z "$other" ] || fail="$fail soak on $n failed an operation with an error other than ESTALE: $other;"
    line=$(grep -a "^INTEG_SOAK_COUNTER " "$EV/soak_$n.txt" | tail -1)
    if [ -z "$line" ] || grep -qE ' (missing|torn|stale|foreign|future|gone|error|stall)=[1-9]' <<<"$line"; then
        fail="$fail soak-counter on $n: ${line:-no tally};"
    fi
    echo "NCL_RECORDED $n soak_names_errors=$(grep -a "^INTEG_SOAK_NAMES " "$EV/soak_$n.txt" | tail -1 | grep -o ' error=[0-9]*' | cut -d= -f2) estale_problem_lines=$(grep -a -c '^PROBLEM error .*Errno 116\]' "$EV/soak_$n.txt") (D-2NODE-SHARED-DIR-RENAME-UNLINK-CONTENTION-RETURNS-EIO-CAW-ESTALE-TCP, not graded here)"
done
if [ "${PLOCK:-}" = 1 ]; then
    for n in A B; do
        [ "$n" != "$GONE" ] || continue    # departed before the verify (VERIFY_SOLE)
        case " $VERIFIED " in *" $n "*) ;; *) fail="$fail verify-soak not run on $n;"; continue ;; esac
        line=$(grep -a '^INTEG_SOAK ' "$EV/verify_$n.txt" | tail -1)
        if [ -z "$line" ] || grep -qE ' (torn|foreign|future|gone|error|stall)=[1-9]' <<<"$line"; then
            fail="$fail verify-soak on $n: ${line:-no tally};"
        fi
        vs=$(echo " $line" | grep -o ' stale=[0-9]*' | cut -d= -f2); vm=$(echo " $line" | grep -o ' missing=[0-9]*' | cut -d= -f2)
        xs=$(( ${vs:-0} - $(lv dups) - $(lv unrenamed) )); xm=$(( ${vm:-0} - $(lv gaps) ))
        [ "$xs" -le 0 ] || fail="$fail verify-soak on $n: stale=${vs:-?} is $xs beyond the counter's $(lv dups) duplicates and the $(lv unrenamed) unrenamed temps;"
        [ "$xm" -le 0 ] || fail="$fail verify-soak on $n: missing=${vm:-?} is $xm beyond the counter's $(lv gaps) gaps;"
        echo "NCL_RECORDED verify-soak $n stale=${vs:-?} (dups $(lv dups) + unrenamed temps $(lv unrenamed), the ESTALE record's) missing=${vm:-?} (gaps $(lv gaps))"
    done
else
    echo "NCL_NOTE verify-soak not graded: cluster_plock=${PLOCK:-absent}, so its counter's duplicates are the POSIX record's"
fi
[ "${chk_rc:-none}" = 0 ] || fail="$fail cold chk_mxfs rc=${chk_rc:-none};"
if [ -n "$fail" ]; then
    echo "RESULT: FAIL$fail $SUMMARY evidence=$EV"; exit 1
fi
echo "RESULT: PASS $SUMMARY evidence=$EV"
exit 0
