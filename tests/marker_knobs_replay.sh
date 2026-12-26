#!/bin/bash
# tests/marker_knobs_replay.sh -- replay run.sh's prep-marker parameter compare against one node's parameters.
#
#   tests/marker_knobs_replay.sh <marker.json> <node> [--set 'name=value']... [--knob name]
#
# Takes MARKER_PARAMS_CMD, MARKER_COUNTERS and marker_params_knobs out of run.sh itself (so it tests the code a lap
# runs, not a copy) and compares the marker's recorded parameters for <node> with a live side:
#   without --set: <node>'s live parameters, read over ssh exactly as marker_live_ok reads them;
#   with --set:    the marker's own recorded list with each named parameter's value replaced -- an offline replay of a
#                  live line a lap console recorded (marker_live_ok prints the differing lines, so a console that
#                  shows only 'estale_out=...' differing is the marker's list with that one value replaced).
# It prints:
#   REPLAY live    MATCH|STALE   -- the compare marker_live_ok would make
#   REPLAY knob    MATCH|STALE   -- the same with --knob's value (default: the first knob in the filtered live list)
#                                   changed in the text, which must read STALE: the filter still sees real knobs
#   STATISTICS ...               -- what tools/marker_param_statistics.py names, and which of them the marker records
# Exit 0 when live MATCHes and the changed knob is STALE, else 1.  Reads only; writes nothing on the node.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
marker=$1 node=$2; shift 2
knob='' sets=()
while [ $# -gt 0 ]; do
    case "$1" in
        --set) sets+=("$2"); shift 2 ;;
        --knob) knob=$2; shift 2 ;;
        *) echo "usage: $0 <marker.json> <node> [--set 'name=value']... [--knob name]"; exit 2 ;;
    esac
done
eval "$(awk '/^MARKER_PARAMS_CMD=/{on=1} on{print} on && /^marker_params_knobs\(\)/{f=1} f && /^}/{exit}' "$REPO/run.sh")"
raw=$(jq -r --arg n "$node" '.params[$n] // "<none recorded>"' "$marker")
[ "$raw" = "<none recorded>" ] && { echo "REPLAY marker has no params for $node"; exit 1; }
want=$(printf '%s\n' "$raw" | marker_params_knobs)
if [ ${#sets[@]} -eq 0 ]; then
    out=$(timeout 20 "$REPO/tools/mxfs_sshpass.sh" "$node" "cat /sys/module/mxfs/srcversion; echo '--PARAMS--'; $MARKER_PARAMS_CMD" < /dev/null 2>/dev/null)
    echo "REPLAY marker=$marker node=$node marker_srcversion=$(jq -r .srcversion "$marker") live_srcversion=$(printf '%s\n' "$out" | sed -n '1p') live=ssh"
    live=$(printf '%s\n' "$out" | sed '1,/^--PARAMS--$/d')
else
    live=$raw
    for s in "${sets[@]}"; do
        live=$(printf '%s\n' "$live" | awk -v kv="$s" 'BEGIN { k = kv; sub(/=.*/, "", k) } index($0, k "=") == 1 { print kv; next } { print }')
    done
    echo "REPLAY marker=$marker node=$node live=the marker's list with: ${sets[*]}"
fi
got=$(printf '%s\n' "$live" | marker_params_knobs)
rc=0
if [ "$got" = "$want" ]; then echo "REPLAY live    MATCH ($(printf '%s\n' "$got" | grep -c .) knobs)"
else echo "REPLAY live    STALE"; diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") | grep '^[<>]' | head -12; rc=1; fi
[ -n "$knob" ] || knob=$(printf '%s\n' "$got" | sed -n '1s/=.*//p')
changed=$(printf '%s\n' "$got" | awk -F= -v k="$knob" '$1 == k { print k "=" $2 "-changed"; next } { print }')
if [ "$changed" != "$want" ]; then echo "REPLAY knob    STALE ($knob changed: $(diff <(printf '%s\n' "$want") <(printf '%s\n' "$changed") | grep '^>' | head -1))"
else echo "REPLAY knob    MATCH ($knob changed and still matched: the filter hides a real knob)"; rc=1; fi
stats=$(python3 "$REPO/tools/marker_param_statistics.py" "$REPO" | tr '\n' ' ')
inmarker=$(for s in $stats; do printf '%s\n' "$raw" | grep -q "^$s=" && printf '%s ' "$s"; done)
echo "STATISTICS named: $stats"
echo "STATISTICS recorded in the marker for $node (now filtered on both sides): ${inmarker:-none}"
exit $rc
