#!/bin/bash
# tests/mpath/path_flap.sh — F4 of docs/mpath-verification.md: a path that will
# not stay up or down.  The victim's path on network a is taken down and
# brought back FLAPS times, each state held FLAP_S seconds: shorter than the
# time multipathd takes to settle a path either way, so failovers and
# reinstatements start before the previous one has finished.
#
# Host-coordinated, on a mounted cluster under tests/mpath/pathload.py on every
# node.
#
# What a PASS claims: across the whole flapping window no operation errored
# on any node, every node's longest stall is under the bound of
# tools/mpath_settings.sh, and every node kept completing operations; when the
# flapping stops the victim is back on 2 usable paths within 60 s; no double
# grant; no node left, shut down or was fenced; the target's reservation keys
# unchanged; every acknowledged file read back intact from another node.
#
# derived time budget: warm-up 20 s + FLAPS x 2 x FLAP_S (10 x 2 x 4 = 80 s)
# + settle (bound 60 s) + 30 s of load on the settled paths + stop, verify and
# audit ~6 s per node.  Typical at 2 nodes ~170 s.
#
# PF_FLAP_CUTS="3.0 3.3 3.6 3.9": the cuts take these lengths in turn, and each
# starts only once the victim is back on 2 usable paths (bound 20 s; a victim
# that does not come back ends the flapping).  The initiator declares the
# connection dead 2-4 s after a cut, so such a cut ends within a second of that,
# on either side, and the session logs in again at once, with the
# abandoned-write fence's round just done and the path still active in
# multipath: the window of D-MPATH-LINK-BLIP-COLLAPSE-LEAVES-KEYLESS-PATH-IN-SERVICE.
# Cuts that do not wait for the path mostly hit a session still logged out
# (iscsid backs off: lapq_mbl4 noticed every fourth).
set -u
ROW=path_flap
. "$(dirname "$0")/lib.sh"
FLAPS=${PF_FLAPS:-10}
FLAP_S=${PF_FLAP_S:-4}
main() {
[ "$N" -ge 2 ] || { why="needs 2 nodes, got $N"; finish FAIL "nodes=$N"; exit 1; }
pf_start_gate
pf_load_start

T0=$(now_ms)
echo "  INFO F4: $V path a flapping $FLAPS times, ${FLAP_S}s down / ${FLAP_S}s up, from $(date -u +%T)"
for i in $(seq 1 "$FLAPS"); do
    if [ -n "${PF_FLAP_CUTS:-}" ]; then
        read -ra cuts <<<"$PF_FLAP_CUTS"
        c=${cuts[$(( (i - 1) % ${#cuts[@]} ))]}
        link "$V" a down; sleep "$c"; link "$V" a up
        sleep 2     # past the 2 s in which a declared error can still follow
        b=$(wait_usable "$V" "F4_cut$i" 20)
        echo "  INFO F4 cut $i: ${c}s, back on 2 usable paths after $((b + 2)) s"
        [ "$b" -lt 900 ] || { echo "  INFO F4: the victim did not come back; no more cuts"; break; }
        continue
    fi
    link "$V" a down; sleep "$FLAP_S"
    link "$V" a up;   sleep "$FLAP_S"
done
T1=$(now_ms)
pf_window F4 "$T0" "$T1"
r=$(wait_usable "$V" F4_settled)
cklt "F4: once the flapping stops $V is back on 2 usable paths, seconds" "$r" 61
T2=$(now_ms)
sleep 30
pf_window F4_after "$T2" "$(now_ms)"

pf_load_stop
pf_verify
pf_health
pf_done "victim=$V flaps=$FLAPS flap_s=$FLAP_S stall_ms=$(stall_of F4 "$V") settle_s=$r"
}
main 2>&1 | tee "$OUT/row.log"
exit "${PIPESTATUS[0]}"
