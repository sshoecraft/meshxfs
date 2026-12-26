#!/bin/bash
# tests/mpath/suspended_shutdown.sh — a filesystem that shuts down while its
# node's lease is suspended ends the operations waiting on that lease.
#
# A node that loses every path suspends its lease and, past the peers' dead
# window, keeps it suspended until a beat of its own record lands
# (dl_auth_deep_suspend).  Operations wait at the gate meanwhile.  A shutdown
# stops the beat, so only a close can end them.  The fences that close the
# authority themselves did; the PR self-check's fence and a shutdown that is no
# fence did not, and an operation at the gate waited until it was killed, with
# the mount busy behind it (2/net/mesh/mpath path_all_lost, 2026-12-19: rmdir in
# mxfs_authority_wait from the suspension on, umount rc 32).  Which fence finds
# the victim first once its paths return is a race between its beat and its
# 30 s self-check, so this row shuts the filesystem down itself, in the
# suspension.
#
#   1. the victim (last node) runs suspended_shutdown.py: stat in a loop
#   2. both its paths go down; its lease suspends and goes deep (~12 s)
#   3. 1 s later the filesystem is shut down; the loop's operation must end
#   4. the paths return; the victim unmounts and mounts again
#
# PASS: the waiting operation ended within 5 s of the shutdown with an error,
# and the victim unmounted (rc 0) and mounted again (rc 0).
# Control: PF_KNOBS="dl_withdraw_close_auth=0" (lap_chain.sh row --knobs).
#
# derived time budget: gate 15 s + deep suspension 12-14 s + end wait 20 s +
# paths back ~20 s + fence of the victim already past + remount ~20 s: ~90 s.
set -u
ROW=suspended_shutdown
. "$(dirname "$0")/lib.sh"
main() {
[ "$N" -ge 2 ] || { why="needs 2 nodes, got $N"; finish FAIL "nodes=$N"; exit 1; }
PF_DEATH=1
PF_STOPS=$V
pf_start_gate
pf_rejoin_hold "$V"
rsx 80 "$V" "exec timeout 70 python3 /src/mxfs/tests/mpath/suspended_shutdown.py $MNT 40 20" > "$OUT/suspsd.txt" &
hp=$!
sleep 5     # rsx hands its lines over only at its end: the READY line is read below
link "$V" a down
link "$V" b down
echo "  INFO both paths of $V DOWN at $(date -u +%T)"
wait $hp
link "$V" a up
link "$V" b up
capture_require "$OUT/suspsd.txt" '^SUSPSD deep=[01] ' "the suspended shutdown on $V"
ck "the operation loop ran on $V" "$(grep -ac '^READY' "$OUT/suspsd.txt")" 1
l=$(grep -a '^SUSPSD ' "$OUT/suspsd.txt")
echo "  INFO $l"
f() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<<"$l"; }
ck "$V's lease went into a deep suspension with an operation waiting" "$(f deep)/$([ "$(f ended)" = early ] && echo early || echo waiting)" 1/waiting
ck "the shutdown was accepted" "$(f shutdown_rc)" 0
ck "the waiting operation ended" "$(f ended)" yes
cklt "it ended within 5 s of the shutdown, ms" "$(f end_ms)" 5000
ru=$(wait_usable "$V" paths_back)
cklt "multipathd reinstated both of $V's paths, seconds" "$ru" 61
tf=$(pf_wait_keys $(( 2 * (N - 1) )) 60 fenced)
cklt "the others fenced $V" "$tf" 61
pf_remount "$V" rejoin
PF_NO_KEYCMP=1 pf_health
pf_done "victim=$V end_ms=$(f end_ms) reinstate_s=$ru"
}
main 2>&1 | tee "$OUT/row.log"
exit "${PIPESTATUS[0]}"
