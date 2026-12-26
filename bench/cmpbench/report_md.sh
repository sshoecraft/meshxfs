#!/bin/bash
# The comparison benchmark's results as one Markdown file, rebuilt from the
# raw results every time: what every row ended with, its failures and the
# performance tables (report.py).  The benchmark reports speed only; the
# integrity suite's results are integrity/report.py's.
#
#   bench/cmpbench/report_md.sh <results dir> > <results dir>/REPORT.md
#
# Only the newest invocation of each track/row/node count is reported; older
# ones (stopped, superseded) stay on disk and are listed by stamp.
set -u
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
R="${1:?usage: report_md.sh <results dir>}"
SEL=$(mktemp -d)
trap 'rm -r -- "$SEL"' EXIT

echo "# Comparison benchmark: MeshXFS $(basename "$R" | sed 's/^results-//') against GFS2, OCFS2 and XFS"
echo
echo "Generated $(date -u '+%F %H:%M') UTC from \`$R\` by \`bench/cmpbench/report_md.sh\`."
echo "Methods, workloads and the correctness gate: \`bench/README.md\`."
echo
echo "## Rows"
echo
echo "| track | row | nodes | run | verdict | failed workloads |"
echo "|---|---|---:|---|---|---|"
for d in "$R"/*/*/*n; do
    [ -d "$d" ] || continue
    newest=$(ls -d "$d"/2* 2>/dev/null | tail -1); [ -n "$newest" ] || continue
    track=$(basename "$(dirname "$(dirname "$d")")"); row=$(basename "$(dirname "$d")"); n=$(basename "$d")
    mkdir -p "$SEL/$track/$row/$n"; ln -s "$(readlink -f "$newest")" "$SEL/$track/$row/$n/$(basename "$newest")"
    v=$(tr '\n' ' ' < "$newest/verdict.txt" 2>/dev/null)
    if [ -z "$v" ]; then
        # running only if a driver is on this track, row and node count now
        if ps -o args= -C cmpbench.sh 2>/dev/null | grep -q -- " $track $row ${n%n}\( \|$\)"; then v="running"; else v="stopped, no verdict"; fi
    fi
    f=$(grep -a -E '^  [a-z0-9-]+ r[0-9]+ (FAILED|did not finish)' "$newest/driver.log" 2>/dev/null | awk '{print $1}' | sort | uniq -c | awk '{printf "%s x%s, ", $2, $1}' | sed 's/, $//')
    echo "| $track | $row | ${n%n} | $(basename "$newest") | $v | ${f:-none} |"
done
echo
echo "## Failures, first line of each"
echo
for d in "$SEL"/*/*/*/*; do
    [ -d "$d" ] || continue
    grep -a -E '^  [a-z0-9-]+ r[0-9]+ (FAILED|did not finish)' "$d/driver.log" 2>/dev/null | sort -u -k1,1 \
        | sed "s|^  |- **$(echo "$d" | awk -F/ '{print $(NF-3)"/"$(NF-2)"/"$(NF-1)}')** |" | cut -c1-400
done
echo
echo "## Performance"
echo
for t in "$SEL"/*; do
    [ -d "$t" ] || continue
    python3 "$CB/report.py" --results "$SEL" --track "$(basename "$t")" 2>&1
    echo
done
