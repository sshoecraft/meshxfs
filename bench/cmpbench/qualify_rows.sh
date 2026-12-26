#!/bin/bash
# qualify_rows.sh — qualify every workload of the listed rows from two full rows each.
#
# On a VM track cmpbench.sh starts every run from the row's saved guest (reset_nodes), so a
# workload in a full row starts exactly as it would in a row of its own; qualify.sh's one workload
# per row pays a whole power cycle and row setup per workload instead.  Each row here runs twice,
# into $BENCH_STATE/results-qual/<name>/A and .../B (harness/state.sh; separate trees, so B's runs are not judged against A's
# while B runs), then bands.py verdict over the pair; the workloads it passes get their bands
# recorded (bands.py qualify --wl), the ones it fails are named in the summary and recorded nowhere.
# A workload qualifies only with a run in both rows and no verdict failure of its own; a verdict
# failure of a row itself (no run, no platform lines, another platform) qualifies nothing.
#
#   bench/cmpbench/qualify_rows.sh <name>:<track>:<row>:<N>[:<workload>,...] ...
#   bench/cmpbench/qualify_rows.sh judge <name> <rowA> <rowB>   judge two finished rows again,
#                                                               recording nothing
#
# On a VM track a MeshXFS row needs CMPBENCH_MXFS_RELEASE set to the release its saved guests
# carry (bench/README.md, Tracks): node/fs.sh refuses any other at the format, every run.
# Output: results-qual/<name>/{A,B}.log and the rows, and one summary per invocation,
# results-qual/qualify_rows.<stamp>.summary, ending QUALIFY_ROWS_DONE.  A run takes hours: start it
# detached (setsid nohup ... < /dev/null &) so it outlives the shell that started it.  Each row
# waits up to CMPBENCH_LUN_WAIT (default here 900 s) for a bench already holding clyde.
set -u
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
. "$CB/../../harness/state.sh"
Q0="$BENCH_STATE/results-qual"
BAR="${QUALIFY_BAR_PCT:-5}"
export CMPBENCH_LUN_WAIT="${CMPBENCH_LUN_WAIT:-900}"

# judge <name> <rowA> <rowB>: bands.py verdict over the pair, then one line naming the workloads it
# qualifies, which it also leaves in OK (comma-separated).  A pass/fail workload has no metric that
# could fail for want of a second run, so it is checked here to have a run in both rows; a row that
# itself failed the verdict (bands.py names the row, not a workload) qualifies nothing, and so does
# a verdict that never printed one.
judge() {
    local name="$1" a="$2" b="$3" v bad all wl no=""
    OK=""
    v=$(python3 "$CB/bands.py" verdict "$BAR" "$a" "$b" 2>&1)
    echo "$v"
    if ! grep -qE '^VERDICT_(OK|FAIL)' <<<"$v"; then
        echo "$name QUALIFIED none; NOT QUALIFIED: every workload (bands.py verdict gave no verdict)"
        return
    fi
    bad=$(grep -o '^VERDICT_FAIL [^ :]*' <<<"$v" | awk '{print $2}' | sort -u)
    if grep -qxF -e "$(basename "$a")" -e "$(basename "$b")" <<<"$bad"; then
        echo "$name QUALIFIED none; NOT QUALIFIED: every workload (a row itself failed the verdict)"
        return
    fi
    all=$(ls -d "$a"/*/r1 "$b"/*/r1 2>/dev/null | xargs -rn1 dirname | xargs -rn1 basename | sort -u)
    for wl in $all; do
        if [ ! -d "$a/$wl/r1" ] || [ ! -d "$b/$wl/r1" ]; then
            no="$no $wl(one-row)"
        elif grep -qxF "$wl" <<<"$bad"; then
            no="$no $wl"
        else
            OK="$OK${OK:+,}$wl"
        fi
    done
    echo "$name QUALIFIED ${OK:-none}; NOT QUALIFIED:${no:- none}"
}

if [ "${1:-}" = judge ]; then
    [ $# = 4 ] || { echo "usage: $0 judge <name> <rowA> <rowB>" >&2; exit 2; }
    judge "$2" "${3%/}" "${4%/}"
    exit 0
fi
[ $# -ge 1 ] || { sed -n '2,/^set -u/p' "$0" | sed '$d'; exit 2; }
SUM="$Q0/qualify_rows.$(date -u +%Y%m%dT%H%M%SZ).summary"
mkdir -p "$Q0"
echo "QUALIFY_ROWS $(date -u +%FT%TZ) bar=${BAR}% specs: $*" > "$SUM"
for spec in "$@"; do
    IFS=: read -r name track row n wls <<<"$spec"
    Q="$Q0/$name"; mkdir -p "$Q"
    rows=()
    for b in A B; do
        echo "=== $(date -u +%T) $name $b: cmpbench.sh $track $row $n ${wls//,/ }" >> "$SUM"
        CMPBENCH_RESULTS="$Q/$b" "$CB/cmpbench.sh" "$track" "$row" "$n" ${wls//,/ } > "$Q/$b.log" 2>&1
        echo "$name $b rc=$? $(date -u +%T)" >> "$SUM"
        grep -E 'done:|FAILED|VOID|DNF|CMPBENCH_FAIL|DEVIATION' "$Q/$b.log" | cut -c1-220 >> "$SUM"
        r=$(ls -d "$Q/$b/$track/$row/${n}n"/*/ 2>/dev/null | tail -1)
        [ -n "$r" ] && rows+=("${r%/}")
    done
    if [ "${#rows[@]}" != 2 ]; then
        echo "QUALIFY_ROWS_FAIL $name: ${#rows[@]} of 2 rows left a result" >> "$SUM"
        continue
    fi
    judge "$name" "${rows[@]}" >> "$SUM"
    [ -n "$OK" ] && python3 "$CB/bands.py" qualify --wl "$OK" "${rows[@]}" >> "$SUM" 2>&1
done
echo "QUALIFY_ROWS_DONE $(date -u +%FT%TZ)" >> "$SUM"
