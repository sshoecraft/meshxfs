#!/bin/bash
# md-samename, an integrity workload (integrity/README.md): every node creates, stats and unlinks
# the same 1,000 names in one shared directory for 60 s, all at once, then every node must list
# the same directory.  Runs on clyde; samename.py runs on every node.
#
#   wl/samename.sh md-samename <outdir> <mnt> <node>...
#
# Needs CB_SSH and CB_NODE_CB from the driver.  Pass/fail: every node completes creates, stats
# and unlinks, none sees an error other than a lost race, and the listings agree.

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@"); N=${#NODES[@]}; NODE1=${NODES[0]}
: "${CB_SSH:?}" "${CB_NODE_CB:?}"
SAMENAME_S=60
SAMENAME_NAMES=1000

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
fail() { echo "CMPBENCH_MD_FAIL: $*"; exit 1; }

[ "$WL" = md-samename ] || fail "unknown workload $WL"
# A fresh directory of its own; what it leaves goes with the filesystem at the next mkfs.
base="$MNT/cmpbench/$WL.$(basename "$(dirname "$OUT")").$(basename "$OUT")"
on 120 "$NODE1" "mkdir -p $base && sync" >/dev/null || fail "cannot create $base"

start=$(( $(date +%s) + 10 )); pids=()
for ((i = 0; i < N; i++)); do
    n=${NODES[$i]}
    ( on $((SAMENAME_S + 120)) "$n" "timeout -k 10 $((SAMENAME_S + 90)) python3 $CB_NODE_CB/wl/samename.py --dir $base --rank $i --seconds $SAMENAME_S --start-at $start --names $SAMENAME_NAMES" > "$OUT/samename.$n.json" ) &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
# Every node completes creates, stats and unlinks, and none sees an error other than a lost race.
# A node held off for the whole run by the other's lock fails it.
bad=0
for n in "${NODES[@]}"; do
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(1 if d.get("other_errors") or d.get("error") or min(d.get("ok", {}).values() or [0]) == 0 else 0)' "$OUT/samename.$n.json" \
        || { echo "samename failed on $n: $(head -c 400 "$OUT/samename.$n.json")"; bad=1; }
done
# Every node must now see the same directory: the same names, no more, no fewer.
sync_cmd="sync; echo 3 > /proc/sys/vm/drop_caches; ls -1 $base | sort | md5sum | cut -c1-32; ls -1 $base | wc -l"
for n in "${NODES[@]}"; do on 120 "$n" "$sync_cmd" | tr '\n' ' ' > "$OUT/listing.$n"; echo >> "$OUT/listing.$n"; done
if [ "$(cat "$OUT"/listing.* | sort -u | wc -l)" != 1 ]; then
    echo "LISTINGS DIFFER:"; grep -H . "$OUT"/listing.*; bad=1
else
    echo "LISTINGS_AGREE $(head -1 "$OUT/listing.$NODE1")"
fi
exit $bad
