#!/bin/bash
# host_load_lock: none
# tests/hll_lib_sha.sh -- print which tests/lib/host_load_lock.sh a lap queue runs against, as the queue's first
# line, so a grade can say the laps ran the library it means: 'RESULT: PASS host_load_lock.sh sha256=<16 hex>
# loader_order=<yes|no>' (yes when the library carries the loader order, hll_older_loader).
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
L=$HERE/tests/lib/host_load_lock.sh
[ -r "$L" ] || { echo "RESULT: FAIL hll_lib_sha: $L unreadable"; exit 1; }
ord=no
grep -q '^hll_older_loader()' "$L" && ord=yes
echo "RESULT: PASS host_load_lock.sh sha256=$(sha256sum "$L" | cut -c1-16) loader_order=$ord"
