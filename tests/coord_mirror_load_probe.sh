#!/bin/bash
# tests/coord_mirror_load_probe.sh — how many broker connections the coordination
# primitive opens, with the node's one subscription (COORD_PERSIST=1) and without
# it (COORD_PERSIST=0, the control), and whether every rank still rendezvouses.
#
# WHY.  D-32CAWMPATH-DRC-ROUND11-GO-SEEN-BY-4-OF-32-BARRIER-TIMEOUT-AT-THE-TIME-BOX-
# EDGE: the broker host (192.168.1.149) tracks every connection for 120 s after
# it closes and has room for 7,680, and a 32-node dir_reuse_coherency opened 7,673
# in 120 s (5,167 with the abort watch held).  This drives RANKS local processes,
# each its own rank, through ROUNDS rounds of the dir_reuse_coherency shape (a
# barrier, rank 1 puts a go value, everyone gets it, a second barrier), once per
# arm, then counts the connections the broker logged from this host in each arm's
# window.  No filesystem, no cluster, no lab VM: the broker only, on a prefix of
# its own (mxfsprobe/..., outside mxfs/coord, so no run's hygiene touches it),
# removed at the end.  Measured 2026-11-09, 8 ranks x 10 rounds: 2.23 connections
# a rank-round with the subscription, 7.12 without.
#
# Usage: tests/coord_mirror_load_probe.sh [ranks] [rounds]   (defaults 8, 10)
# Env:   COORD_SH (default tests/suite/coord.sh under this tree), MXFS_COORD_BROKER
# Prints per arm: ok=<ranks that finished>/<ranks> wall=<s> connects=<n>
# per_rank_round=<n>, and RESULT: PASS when both arms rendezvoused every rank.
# Exit 0 PASS, 1 FAIL, 2 could not run.
set -u
cd "$(dirname "$0")/.." || exit 2
RANKS=${1:-8}; ROUNDS=${2:-10}
B=${MXFS_COORD_BROKER:-192.168.1.149}
CSH=${COORD_SH:-$(pwd)/tests/suite/coord.sh}
[ -f "$CSH" ] || { echo "no coord.sh at $CSH"; exit 2; }
P="mxfsprobe/cmlp-$$-$(date +%s)"
SSHB="$(pwd)/tools/mxfs_sshpass.sh"
[ -x "$SSHB" ] || SSHB=/src/mxfs/tools/mxfs_sshpass.sh
me=$(ip route get "$B" 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") print $(i+1)}' | head -1)
[ -n "$me" ] || { echo "cannot tell this host's address toward $B"; exit 2; }
echo "=== coord_mirror_load_probe ranks=$RANKS rounds=$ROUNDS broker=$B from=$me coord=$CSH prefix=$P ==="
fails=0
for arm in 1 0; do
    d=$(mktemp -d)
    t0=$(date +%s)
    for r in $(seq 1 "$RANKS"); do
        ( export COORD_PERSIST=$arm MXFS_NODES=$RANKS MXFS_RANK=$r \
                 MXFS_COORD_BROKER=$B MXFS_COORD_PREFIX="$P/a$arm" COORD_TIMEOUT=60
          # shellcheck source=/dev/null
          . "$CSH"
          i=1
          while [ "$i" -le "$ROUNDS" ]; do
              coord_barrier_or_abort "r${i}_mk" > /dev/null || { echo "FAIL rank=$r round=$i at=mk"; exit 1; }
              [ "$r" = 1 ] && coord_put "go_$i" 1
              v=$(coord_get "go_$i" 30) || { echo "FAIL rank=$r round=$i at=get"; exit 1; }
              [ "$v" = 1 ] || { echo "FAIL rank=$r round=$i got=[$v]"; exit 1; }
              coord_barrier_or_abort "r${i}_wr" > /dev/null || { echo "FAIL rank=$r round=$i at=wr"; exit 1; }
              i=$((i + 1))
          done
          echo OK ) > "$d/r$r" 2>&1 &
    done
    wait
    t1=$(date +%s)
    ok=$(grep -l '^OK$' "$d"/r* 2>/dev/null | wc -l)
    sleep 2   # the broker's log line for the last disconnect
    c=$(timeout 60 "$SSHB" "$B" "awk -F: -v a=$t0 -v b=$((t1 + 1)) '\$1+0>=a && \$1+0<=b && /New client connected from $me:/ {n++} END {print n+0}' /var/log/mosquitto/mosquitto.log" 2>/dev/null | grep -E '^[0-9]+$' | tail -1)
    echo "arm COORD_PERSIST=$arm: ok=$ok/$RANKS wall=$((t1 - t0))s connects=${c:-?} per_rank_round=$( [ -n "${c:-}" ] && awk -v c="$c" -v n=$((RANKS * ROUNDS)) 'BEGIN{printf "%.2f", c / n}' )"
    grep -h FAIL "$d"/r* 2>/dev/null | head -5
    [ "$ok" = "$RANKS" ] || fails=$((fails + 1))
    rm -rf "$d"
done
timeout 15 mosquitto_sub -h "$B" -t "$P/#" --remove-retained -W 3 > /dev/null 2>&1
echo "=== RESULT: $( [ "$fails" = 0 ] && echo PASS || echo "FAIL ($fails arm(s) did not rendezvous every rank)" ) ==="
[ "$fails" = 0 ]
