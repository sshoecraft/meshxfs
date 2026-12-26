#!/bin/bash
# tests/soak_stall_summary.sh <lap-queue-log> -- per soak lap of a tests/noino_reclaim_lap.sh queue: each node's
# integ-soak names/counter stall and error counts, every STALL line (integrity/node/stampio.py prints one per stall,
# with UTC and CLOCK_MONOTONIC times), and the P-ACQ-RELMARK-WAIT outcome census on each node with its
# retire=/d1=/d2=/acq= fields (D-2TCP-SOAK-UNLINK-OF-A-SHARED-NAME-STALLED-31S-NO-PEER-DEATH, H-SUS2).
# Reads files only.  awk throughout: this host's grep is ugrep, whose -q exit status ended watcher loops early.
set -u
LOG=${1:?usage: $0 <lap-queue-log>}
# a run directory's text may have been gzipped losslessly (tests/lib/queue_compress.sh at QUEUE DONE,
# tools/compress_evidence.py): read the file, or its .gz
rd() { if [ -f "$1" ]; then cat -- "$1"; elif [ -f "$1.gz" ]; then zcat -- "$1.gz"; fi; }
for d in $(awk -F'evidence=' '/RESULT/ && /noino_reclaim/ {split($2, a, " "); print a[1]}' "$LOG"); do
    dd=$(ls -d "$d"* 2>/dev/null | head -1)
    [ -n "$dd" ] || { echo "$d: no evidence directory"; continue; }
    echo "== $(basename "$dd")"
    for n in A B; do
        rd "$dd/soak_$n.txt" | awk -v n="$n" '/^INTEG_SOAK_(NAMES|COUNTER)/ {
                s = ""; for (i = 1; i <= NF; i++) if ($i ~ /^(error|stall)=/) s = s " " $i
                printf "  %s %s%s\n", n, $1, s }' 2>/dev/null
        rd "$dd/soak_$n.txt" | awk -v n="$n" '/^STALL / {print "  " n " " $0}' 2>/dev/null
        rd "$dd/kmsg_$n.txt" | awk -v n="$n" '/P-ACQ-RELMARK-WAIT/ {
                o = ""; r = ""; d1 = ""; d2 = ""; a = ""
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^outcome=/) o = $i; else if ($i ~ /^retire=/) r = $i
                    else if ($i ~ /^d1=/) { d1 = $i; sub(/:.*/, ":*", d1) }
                    else if ($i ~ /^d2=/) { d2 = $i; sub(/:.*/, ":*", d2) }
                    else if ($i ~ /^acq=/) a = $i }
                c[o " " r " " d1 " " d2 " " a]++ }
             END { for (k in c) printf "  %s relmark %5d %s\n", n, c[k], k }' 2>/dev/null
    done
done
