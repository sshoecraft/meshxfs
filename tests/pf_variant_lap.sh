#!/bin/bash
# pf_variant_lap.sh — does run.sh record a run made with a path row's own inputs (PF_KNOBS and the
# rest of tests/mpath's PF_* environment) as a variant?
# (D-RUN-SH-RECORDS-PATH-ROW-TEST-KNOB-RUNS-AS-NO-VARIANT-SO-THEY-GRADE-THE-BOARD)
#
# Host only: no node, LUN or lock is touched.  run.sh is measured through MXFS_PRINT_VARIANT=1,
# which prints the variant run.sh passes with every result it records (--variant "$VARIANT") and
# the cluster identity (run_prep_modargs), then exits before its locks.  The static checks confirm
# that the printed value is the one the recorder uses, and that tests/mpath/lap_chain.sh hands
# its options to the run.sh it starts through the environment run_variant reads.
#
# ARM=fix (default) expects every PF_* input but the two evidence-keeping ones (PF_KEEP_KMSG,
# PF_KEEP_ON_ABORT) in the variant, in name order.  ARM=ctl runs run.sh with MXFS_PF_VARIANT=0,
# which leaves them out as run.sh did before the fix, and expects the record's failure: a run made
# with PF_KNOBS recorded with no variant.  Both arms check that a plain run and the other variant
# terms are unchanged, and that PF_* never enters the cluster identity.
#
# Output: one 'PASS|FAIL <check>' line per check, 'EXPOSED: ...' with the knob run's measured
# variant, and 'RESULT: PASS|FAIL label=<l> arm=<a> fails=<n>'.  rc 0 when every check met the
# arm's expectation, 1 otherwise, 2 on a usage error.  Each run.sh call is bounded at 30 s: the
# print path parses the configuration and exits (well under 5 s on the build host).
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
ARM=${ARM:-fix}
LABEL=${LABEL:-pfvar}
CONFIG=${CONFIG:-2/net/mesh/mpath}
case $ARM in
    fix) ARMENV=() ;;
    ctl) ARMENV=(MXFS_PF_VARIANT=0) ;;
    *) echo "ARM must be fix or ctl"; exit 2 ;;
esac
fails=0
ck() {  # <check name> <1 when met>
    if [ "$2" = 1 ]; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
# probe <NAME=value ...>: run.sh's own variant and cluster identity under exactly the given
# environment (every variant input, every PF_* included, cleared first, so the caller's shell
# cannot leak one in).
probe() {
    local clear=() vn
    for vn in $(compgen -e PF_); do clear+=(-u "$vn"); done
    env "${clear[@]}" -u MXFS_EXTRA_MODARGS -u MXFS_RETIRE_CONTRACT -u MXFS_TEST_ENV -u MXFS_RIG_BUDGETS \
        -u MXFS_STRACE_RANK -u MXFS_MPATH_TMO -u MXFS_MKFS_OPTS -u MXFS_MKFS_VARIANT \
        -u RULE0_CALIBRATE -u MXFS_SETTLE_MS -u MXFS_ONLY_DIRENT_PAIR -u MXFS_PF_VARIANT \
        -u MXFS_GROUP -u MXFS_DEV \
        MXFS_PRINT_VARIANT=1 "${ARMENV[@]}" "$@" timeout 30 ./run.sh "$CONFIG"
}
field() { sed -n "s/^$1=//p" <<<"$2" | head -1; }

echo "=== pf_variant_lap label=$LABEL arm=$ARM config=$CONFIG run.sh md5=$(md5sum run.sh | cut -c1-12) lib md5=$(md5sum tests/lib/run_variant.sh | cut -c1-12) $(date -u +%FT%TZ) ==="

# Static: the value printed is the one run.sh records, and lap_chain's options reach it.
ck "run.sh sources tests/lib/run_variant.sh" \
    "$(grep -c '^\. "\$REPO/tests/lib/run_variant.sh"$' run.sh | awk '{print ($1 == 1)}')"
ck "run.sh takes VARIANT from run_variant, once" \
    "$(grep -c '^VARIANT=\$(run_variant)$' run.sh | awk '{print ($1 == 1)}')"
ck "the recorder passes \$VARIANT" \
    "$(grep -c -- '--variant "\$VARIANT"' run.sh | awk '{print ($1 >= 1)}')"
ck "lap_chain exports PF_KNOBS for the run.sh it starts" \
    "$(grep -c 'export PF_KNOBS=' tests/mpath/lap_chain.sh | awk '{print ($1 >= 1)}')"
ck "lap_chain exports PF_NODE_KNOBS, PF_FREEZE_KNOBS, PF_FREEZE_WRITER, PF_THAW_AFTER_RECOVERY" \
    "$(grep -c -E 'export PF_(NODE_KNOBS|FREEZE_KNOBS|FREEZE_WRITER|THAW_AFTER_RECOVERY)=' tests/mpath/lap_chain.sh | awk '{print ($1 == 4)}')"

# Functional: run.sh itself, six environments.
A=$(probe PF_KNOBS='fua_read_bound_ms=1000'); rca=$?
B=$(probe); rcb=$?
C=$(probe PF_KEEP_KMSG=1 PF_KEEP_ON_ABORT=0); rcc=$?
D=$(probe PF_KEEP_KMSG=1 PF_NODE_KNOBS='test29:dl_example=1' PF_FREEZE_KNOBS='dl_example=2' PF_FREEZE_WRITER=4 \
    PF_FREEZE_WRITER_FSYNC=1 PF_THAW_AFTER_RECOVERY=60); rcd=$?
E=$(probe MXFS_EXTRA_MODARGS='dl_example=1' PF_KNOBS='dl_dg_destroy_releases=0'); rce=$?
F=$(probe MXFS_EXTRA_MODARGS='dl_example=1'); rcf=$?
ck "run.sh print path exited 0 in all six (rc $rca $rcb $rcc $rcd $rce $rcf)" \
    "$([ "$rca$rcb$rcc$rcd$rce$rcf" = 000000 ] && echo 1 || echo 0)"
VA=$(field VARIANT "$A"); PA=$(field PREP_MODARGS "$A")
VB=$(field VARIANT "$B"); PB=$(field PREP_MODARGS "$B")
VC=$(field VARIANT "$C"); PC=$(field PREP_MODARGS "$C")
VD=$(field VARIANT "$D"); PD=$(field PREP_MODARGS "$D")
VE=$(field VARIANT "$E"); PE=$(field PREP_MODARGS "$E")
VF=$(field VARIANT "$F"); PF=$(field PREP_MODARGS "$F")
echo "EXPOSED: run.sh with PF_KNOBS='fua_read_bound_ms=1000' records variant='$VA' identity='$PA'; with nothing set variant='$VB' identity='$PB'"
echo "MEASURED keep-only variant='$VC'; node-knob+freeze-knob+freeze-writer+fsync+thaw variant='$VD'; modargs+knob variant='$VE' identity='$PE'; modargs alone variant='$VF' identity='$PF'"

# Unchanged in both arms.
ck "a plain run records no variant and no identity" \
    "$([ -z "$VB" ] && [ -z "$PB" ] && echo 1 || echo 0)"
ck "the evidence-keeping inputs alone record no variant" \
    "$([ -z "$VC" ] && echo 1 || echo 0)"
ck "modargs alone record as before (variant MXFS_EXTRA_MODARGS=dl_example=1, identity dl_example=1)" \
    "$([ "$VF" = 'MXFS_EXTRA_MODARGS=dl_example=1' ] && [ "$PF" = 'dl_example=1' ] && echo 1 || echo 0)"
ck "PF_* never enters the cluster identity" \
    "$([ -z "$PA" ] && [ -z "$PC" ] && [ -z "$PD" ] && [ "$PE" = "$PF" ] && echo 1 || echo 0)"

if [ "$ARM" = fix ]; then
    ck "a PF_KNOBS run records its knobs as a variant" \
        "$([ "$VA" = 'PF_KNOBS=fua_read_bound_ms=1000' ] && echo 1 || echo 0)"
    ck "the other path-row inputs are variant terms in name order, the keep input left out" \
        "$([ "$VD" = 'PF_FREEZE_KNOBS=dl_example=2;PF_FREEZE_WRITER=4;PF_FREEZE_WRITER_FSYNC=1;PF_NODE_KNOBS=test29:dl_example=1;PF_THAW_AFTER_RECOVERY=60' ] && echo 1 || echo 0)"
    ck "modargs and a PF knob both in the variant" \
        "$([ "$VE" = 'MXFS_EXTRA_MODARGS=dl_example=1;PF_KNOBS=dl_dg_destroy_releases=0' ] && echo 1 || echo 0)"
else
    ck "control reproduced: a PF_KNOBS run records no variant" \
        "$([ -z "$VA" ] && echo 1 || echo 0)"
    ck "control reproduced: the other path-row inputs record no variant" \
        "$([ -z "$VD" ] && echo 1 || echo 0)"
    ck "control reproduced: modargs and a PF knob record the modargs alone" \
        "$([ "$VE" = 'MXFS_EXTRA_MODARGS=dl_example=1' ] && echo 1 || echo 0)"
fi

res=PASS; [ "$fails" -eq 0 ] || res=FAIL
echo "RESULT: $res label=$LABEL arm=$ARM fails=$fails"
[ "$fails" -eq 0 ]
