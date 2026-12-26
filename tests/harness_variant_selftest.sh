#!/bin/bash
# tests/harness_variant_selftest.sh — the injected-condition wrappers make run.sh record their arms as variants.
#
# WHY.  tests/with_host_load.sh, tests/with_host_read_load.sh and tests/dir_reuse_path_flap.sh run board rows under an
# injected condition (a host reader saturating the pool drive, storage-network path flaps).  None of them set
# MXFS_TEST_ENV, which tests/lib/run_variant.sh reads, so their arms landed on the release board as plain default runs
# and the gate graded them as such (D-HARNESS-HOST-LOAD-AND-PATH-FLAP-ARMS-BOARD-AS-PLAIN-DEFAULT-RUNS).  Each wrapper
# now appends an MXFS_INJECT_* assignment to MXFS_TEST_ENV in its injecting arms; the gate already ignores any run with
# a variant (tools/criteria.py ledger_runs keeps only runs without one).
#
# HOW, with no rig and no load.  The row each wrapper runs is './run.sh ...' with MXFS_PRINT_VARIANT=1, which prints the
# variant that invocation would record and exits before any lock, node or LUN is touched (run.sh).  fio and iostat are
# replaced on PATH by stubs that do nothing, so the host drive is never loaded (other lanes may be measuring on it).
# The path flapper is run with MXFS_VARIANT_SELFTEST=1, which makes it call run.sh that way and exit before any link
# or pool step.  with_host_load.sh still reads tools/lun_pool.sh status (read-only) to name a free image.
#
# Checks, each one 'ok' or 'FAIL' line, then 'RESULT: PASS|FAIL':
#   with_host_load LOAD=1          VARIANT carries MXFS_TEST_ENV=...MXFS_INJECT_HOST_LOAD=...
#   with_host_load LOAD=0          VARIANT carries no MXFS_INJECT term (the quiet arm is a plain run)
#   with_host_read_load            VARIANT carries MXFS_INJECT_HOST_LOAD=..._<secs>s
#   dir_reuse_path_flap            VARIANT carries MXFS_INJECT_PATH_FLAP=...
#   dir_reuse_path_flap NOFLAP=1   VARIANT carries no MXFS_INJECT term
#   a caller's own MXFS_TEST_ENV   kept, with the wrapper's term after it
#   the term                       is a NAME=value word env(1) accepts, as run.sh hands MXFS_TEST_ENV to every row
# Bound: ~10 s (with_host_load's 5 s settle and with_host_read_load's 3 s); run it with timeout 60.
set -u
cd "$(dirname "$0")/.." || exit 2
STUB=$(mktemp -d /tmp/harness_variant_stub.XXXXXX) || exit 2
printf '#!/bin/sh\nexit 0\n' > "$STUB/fio"
printf '#!/bin/sh\nexit 0\n' > "$STUB/iostat"
chmod +x "$STUB/fio" "$STUB/iostat"
export PATH="$STUB:$PATH"
unset MXFS_TEST_ENV MXFS_EXTRA_MODARGS MXFS_RETIRE_CONTRACT MXFS_RIG_BUDGETS MXFS_STRACE_RANK MXFS_MPATH_TMO MXFS_MKFS_OPTS
fails=0
ROW=(env MXFS_PRINT_VARIANT=1 ./run.sh 2/net/mesh/direct --pool dir_reuse_coherency)
variant_of() { sed -n 's/^VARIANT=//p' | tail -1; }
want() {  # <name> <variant> <grep -E pattern> <1: must match | 0: must not>
    if printf '%s' "$2" | grep -qE "$3"; then got=1; else got=0; fi
    if [ "$got" = "$4" ]; then echo "ok   $1: VARIANT=[$2]"; else echo "FAIL $1: VARIANT=[$2] (pattern '$3' match=$got, wanted $4)"; fails=$((fails + 1)); fi
}
v=$(LOAD=1 tests/with_host_load.sh variant_selftest "${ROW[@]}" 2>&1 | variant_of)
want "with_host_load LOAD=1" "$v" 'MXFS_TEST_ENV=.*MXFS_INJECT_HOST_LOAD=[^ ;]+' 1
v=$(LOAD=0 tests/with_host_load.sh variant_selftest "${ROW[@]}" 2>&1 | variant_of)
want "with_host_load LOAD=0" "$v" 'MXFS_INJECT' 0
v=$(tests/with_host_read_load.sh variant_selftest 30 "${ROW[@]}" 2>&1 | variant_of)
want "with_host_read_load" "$v" 'MXFS_TEST_ENV=.*MXFS_INJECT_HOST_LOAD=[^ ;]+_30s' 1
v=$(MXFS_VARIANT_SELFTEST=1 tests/dir_reuse_path_flap.sh variant_selftest 8/disk/caw/mpath 2>&1 | variant_of)
want "dir_reuse_path_flap" "$v" 'MXFS_TEST_ENV=.*MXFS_INJECT_PATH_FLAP=[^ ;]+' 1
v=$(NOFLAP=1 MXFS_VARIANT_SELFTEST=1 tests/dir_reuse_path_flap.sh variant_selftest 8/disk/caw/mpath 2>&1 | variant_of)
want "dir_reuse_path_flap NOFLAP=1" "$v" 'MXFS_INJECT' 0
v=$(MXFS_TEST_ENV=MXFS_CALLER_TERM=1 LOAD=1 tests/with_host_load.sh variant_selftest "${ROW[@]}" 2>&1 | variant_of)
want "caller's MXFS_TEST_ENV kept" "$v" 'MXFS_TEST_ENV=MXFS_CALLER_TERM=1 MXFS_INJECT_HOST_LOAD=' 1
# the term as run.sh uses it: 'env ${MXFS_TEST_ENV:-} <row>' must accept every word
v=$(LOAD=1 tests/with_host_load.sh variant_selftest bash -c 'env ${MXFS_TEST_ENV:-} printenv MXFS_INJECT_HOST_LOAD' 2>&1 | grep -v '^HOSTLOAD\|^LOAD-SAW' | tail -1)
want "the term passes env(1)" "$v" '^read_1M_qd16_odirect$' 1
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) fails=$fails"
[ "$fails" = 0 ]
