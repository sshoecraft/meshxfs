#!/bin/bash
# tests/lib/latp_summary.sh <probe-file> -- one line summarizing tests/lib/lun_latency_probe.sh's output:
#   LATP_SUMMARY b_samples=<n> await_ms_p50/p95/max=<a>/<b>/<c> await_ge_1000ms=<intervals> await_ge_5000ms=<n>
#     stuck_intervals=<n> (I/O in flight, none completed) longest_stuck_s=<s> util_ge_90=<n>
#     r_samples=<n> rd_ms_p50/p95/max=<a>/<b>/<c> rd_ge_1000ms=<n> rd_failed=<reads whose dd failed, not counted>
# usage: tests/lib/latp_summary.sh <probe-file> [interval_s, default 2]
# Runs on the lab host over a file the lap pulled back.  Prints LATP_SUMMARY missing when the file has no samples.
set -u
F=${1:?probe file}
[ -s "$F" ] || { echo "LATP_SUMMARY missing file=$F"; exit 0; }
awk -v ivl="${2:-2}" '
function pct(arr, n, q,   i, j, t, k) {
    if (n == 0) return "-"
    for (i = 2; i <= n; i++) { t = arr[i]; for (j = i - 1; j >= 1 && arr[j] > t; j--) arr[j + 1] = arr[j]; arr[j + 1] = t }
    k = int(q * (n - 1)) + 1; return arr[k]
}
function v(name,   i, kv) { for (i = 1; i <= NF; i++) if (index($i, name "=") == 1) return substr($i, length(name) + 2); return "" }
$1 == "B" { nb++; aw = v("await_ms"); inf = v("inflight") + 0; ut = v("util_pct") + 0
    if (aw == "-") { if (inf > 0) { stuck++; run++; if (run > lrun) lrun = run } }
    else { na++; a[na] = aw + 0; if (aw + 0 >= 1000) g1++; if (aw + 0 >= 5000) g5++; run = 0 }
    if (ut >= 90) u90++ }
$1 == "R" { if (v("rc") != "" && v("rc") != "0") { rfail++; next } nr++; r[nr] = v("rd_ms") + 0; if (r[nr] >= 1000) r1++ }
END {
    if (nb + nr == 0) { print "LATP_SUMMARY missing samples"; exit }
    a50 = pct(a, na, 0.5); a95 = pct(a, na, 0.95); amax = pct(a, na, 1)
    r50 = pct(r, nr, 0.5); r95 = pct(r, nr, 0.95); rmax = pct(r, nr, 1)
    printf "LATP_SUMMARY b_samples=%d await_ms_p50/p95/max=%s/%s/%s await_ge_1000ms=%d await_ge_5000ms=%d stuck_intervals=%d longest_stuck_s=%d util_ge_90=%d r_samples=%d rd_ms_p50/p95/max=%s/%s/%s rd_ge_1000ms=%d rd_failed=%d\n",
        nb, a50, a95, amax, g1 + 0, g5 + 0, stuck + 0, (lrun + 0) * ivl, u90 + 0, nr, r50, r95, rmax, r1 + 0, rfail + 0
}' "$F"
