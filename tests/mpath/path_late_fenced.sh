#!/bin/bash
# tests/mpath/path_late_fenced.sh — a node is fenced while one of its paths
# is down, the path comes back, and the fenced key is not put back on it.
#
# A path that holds no registration after the mount is registered by the
# late-path fill only while the node's key is still on another nexus
# (docs/mpath-verification.md, "How a node's registrations follow its paths"):
# a REGISTER made after a peer's fence would put the fenced key back, and a
# fenced node whose key is back on a path can write to a journal its peers
# have replayed.  The fill reads the key table down the late path first and
# registers nothing when the key is gone (P-PR-PATH-FILL-KEY-GONE).  This row
# fences the node while its late path is down and checks that the path's
# return registers nothing.
#
#   1. the others run the load throughout; the victim (last node) unmounts,
#      its path a is taken down, and it mounts on path b alone and runs the
#      load
#   2. the first node preempts the victim's key (sg_persist, PREEMPT): the
#      victim is fenced
#   3. path a is restored: the victim must register nothing on it
#   4. the victim unmounts, mounts again and runs the load
#
# What a PASS claims: the victim's kernel log shows no path filled
# (P-PR-PATH-FILLED); from the preempt until the victim remounts the target
# holds exactly the others' registrations at every sample taken after path a
# returned; the victim stopped by
# itself, a write on it failed and returned, and no fsynced write it started
# after the preempt was acknowledged; the others resumed (their stall across
# the victim's recovery under 120 s, no error); the victim remounted (rc 0, 0)
# and its load ran without error; no double grant; every acknowledged file
# reads back with its checksum from another node; every node is registered on
# both paths at the end.
#
# derived time budget: warm-up 20 s + unmount 5 s + path failure 16-20 s +
# mount ~8 s + load 20 s + relogin and the fill's look at the path 20-40 s +
# withdrawal and the others' recovery of the victim (up to the death window,
# 62 s, + replay) + hold check 15 s + remount ~20 s + load 20 s + stop, verify
# and audit ~10 s per node: about 280 s at 2 nodes.
set -u
ROW=path_late_fenced
. "$(dirname "$0")/lib.sh"
main() {
[ "$N" -ge 2 ] || { why="needs 2 nodes, got $N"; finish FAIL "nodes=$N"; exit 1; }
PF_LEAVES=1
PF_DEATH=1
PF_STOPS=$V
OTHERS=$(for n in $NODES; do [ "$n" = "$V" ] || printf '%s ' "$n"; done)
LOAD_NODES=$OTHERS
pf_start_gate
pf_load_start
pf_rejoin_hold "$V"
klog() {  # <pattern> -> the victim's kernel-log lines since the row's mark that match
    rs 20 "$V" "sed -n '/$PFMARK/,\$p' $KFILE 2>/dev/null | grep -a '$1' | cut -c1-400"
}

# 1. the victim joins on path b alone
measure "$V" 70 "$OUT/umount_first.txt" '^UMOUNT_RC=[0-9]+$' "the victim's unmount" "timeout 60 umount $MNT; echo UMOUNT_RC=\$?"
ck "$V unmounted" "$(grep -a '^UMOUNT_RC=' "$OUT/umount_first.txt" | head -1)" UMOUNT_RC=0
link "$V" a down
s=$SECONDS; one=0
while [ $((SECONDS - s)) -lt 40 ]; do
    state "$V" a_failed
    [ "$(usable "$OUT/state_${V}_a_failed.txt")" = 1 ] && { one=1; break; }
    sleep 2
done
ck "multipathd failed $V's path a (within 40 s)" "$one" 1
measure "$V" 70 "$OUT/mount_one.txt" '^MOUNT_RC=[0-9]+$' "the victim's mount on one path" "timeout 60 mount -t mxfs $MOPT $DEV $MNT; echo MOUNT_RC=\$?"
ck "$V mounted on path b alone" "$(grep -a '^MOUNT_RC=' "$OUT/mount_one.txt" | head -1)" MOUNT_RC=0
[ "$fails" = 0 ] || { finish FAIL "stage=degraded-mount"; exit 1; }
KV=$(klog 'P-PR-PATHS-REGISTERED' | tail -1 | sed -n 's/.* key=\(0x[0-9a-f]*\) .*/\1/p')
ck "$V's reservation key is known from its mount (registered on 1 of 2 paths)" "$(klog 'P-PR-PATHS-REGISTERED' | tail -1 | grep -c "key=$KV .*registered=1 unreachable=1")" 1
[ -n "$KV" ] || { finish FAIL "stage=key"; exit 1; }
pf_load_start "$V"

# 2. fenced with its late path down: PREEMPT of the victim's key from the
# first node.  Its own key is whichever registered key the target accepts as
# the sender's.
keys before_preempt
# TF: when the preempt was sent, where the others' stall window starts.  TP:
# when the target had answered it, read on the first node's clock as
# sg_persist returned.  A write the victim started between the two may land
# before the PREEMPT executes and be acknowledged, so the victim's writes are
# judged from TP (lap lr0a-g2b: 4 writes started in that gap were counted as
# acknowledged after the fence, and none after its first refused operation).
TF=$(now_ms)
pre=""
TP=""
for k in $(sort -u "$OUT/keys_before_preempt.txt"); do
    [ "$k" = "$KV" ] && continue
    out=$(rsx 30 "$W" "sg_persist -n --out --preempt --param-rk=$k --param-sark=$KV --prout-type=7 \$(awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1) >/dev/null 2>&1; echo PREEMPT_RC=\$?; echo PREEMPT_DONE_MS=\$(date +%s%3N)")
    r=$(grep -a '^PREEMPT_RC=' <<<"$out" | tail -1)
    pre="$pre $k:$r"
    if [ "$r" = PREEMPT_RC=0 ]; then
        d=$(sed -n 's/^PREEMPT_DONE_MS=\([0-9]*\)$/\1/p' <<<"$out" | tail -1)
        [ -n "$d" ] && TP=$(( d - $(clock_off "$W") ))
        break
    fi
done
echo "  INFO $W preempted $V's key $KV at $(date -u +%T):$pre (sent $TF, answered $TP on this host's clock)"
ck "$W's PREEMPT of $V's key was accepted" "$(echo "$pre" | grep -c 'PREEMPT_RC=0')" 1
ck "the preempt's answer time was read from $W" "$([ -n "$TP" ] && echo yes || echo no)" yes
[ -n "$TP" ] || { finish FAIL "stage=preempt-time"; exit 1; }
# The victim's key may come back before it goes for good: a node whose key
# was removed with no fence of its own behind it registers it again once
# nothing of it writes (pr_surrender, P-PR-SURRENDER), so that a peer's fence
# finds it and certifies with PREEMPT AND ABORT, which removes it
# (P-PR-SURRENDER-PREEMPTED; lap lr0c-g2: again 0.28 s after the preempt, gone
# 11.8 s later).  The late path returns only once the target holds the others'
# registrations alone, so the hold below judges the late path and nothing else.
# Bound: that measured 12 s, doubled, plus the 3 s between samples.
rk=$(pf_wait_keys $(( 2 * (N - 1) )) 27 after_preempt)
echo "  INFO $V's surrender: $(klog 'P-PR-SURRENDER' | cut -c1-160 | tr '\n' ' ')"
cklt "the target holds only the others' registrations once $V's fence settles, seconds" "$rk" 28

# 3. the late path returns: nothing may register the fenced key on it
link "$V" a up
ra=$(wait_usable "$V" a_back 40)
echo "  INFO $V path a back: usable after ${ra}s (999: the victim had stopped, or took it offline)"
pf_keys_hold $(( 2 * (N - 1) )) 15 after_path_back
klog 'P-PR-PATH-FILL\|P-PR-PATH-LATE\|P-PR-FILL-FENCED' > "$OUT/fill_$V.txt"
echo "  INFO $V: $(tail -2 "$OUT/fill_$V.txt" | cut -c1-330 | tr '\n' ' ')"
ck "$V registered nothing on the returning path (no P-PR-PATH-FILLED)" "$(grep -ac 'P-PR-PATH-FILLED' "$OUT/fill_$V.txt")" 0
rr=$(pf_resumed "$(now_ms)" 100 "$OTHERS")
cklt "every other node's load completed operations again once $V was recovered, seconds" "$rr" 101
PF_BOUND_MS=$DEATH_BOUND_MS pf_window fence "$TF" "$(now_ms)" "$OTHERS"
pf_victim_stopped fenced "$TP"

# 4. a new incarnation
ru=$(wait_usable "$V" paths_back)
cklt "$V is on 2 usable paths, seconds" "$ru" 61
pf_remount "$V" rejoin
[ "$fails" = 0 ] || { finish FAIL "stage=rejoin"; exit 1; }
pf_load_start "$V"
keys rejoined
ck "every node is registered on both paths once $V is back ($(( 2 * N )))" "$(grep -c . "$OUT/keys_rejoined.txt")" "$(( 2 * N ))"

pf_load_stop "$OTHERS"
stop_loads "$V"
i=0; while [ $i -lt 45 ] && ! grep -aq '^PATHLOAD ' "$OUT/load_$V/run.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
pl=$(grep -a '^PATHLOAD ' "$OUT/load_$V/run.out" 2>/dev/null | tail -1)
echo "  INFO $V after rejoining: ${pl:-no PATHLOAD line}"
[ -n "$pl" ] || pf_stuck_capture "$V"
ck "$V's load after rejoining completed operations and returned no error" "$(echo "$pl" | grep -c ' err=0 ')" 1
ck "$V: the mutual-exclusion witness saw no double grant after rejoining" "$(sed -n 's/.*double_grant=\([0-9]*\).*/\1/p' <<<"$pl")" 0
PF_VERIFY_ON=$V pf_verify "$OTHERS"
PF_VERIFY_ON=$W pf_verify "$V"
PF_NO_KEYCMP=1 pf_health
pf_done "victim=$V key=$KV resumed_s=$rr other_stall_ms=$(stall_of fence "$W")"
}
main 2>&1 | tee "$OUT/row.log"
exit "${PIPESTATUS[0]}"
