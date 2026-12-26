#!/bin/bash
# mkfs_variant_lap.sh — does run.sh record a run on a volume formatted with non-default options as a
# variant, and tell a cluster formatted with them from one formatted without them?
# (D-RUN-SH-RECORDS-A-NON-DEFAULT-MKFS-AS-NO-VARIANT-SO-IT-GRADES-A-CANDIDATE)
#
# Host only: no node, LUN or lock is touched.  run.sh is measured through MXFS_PRINT_VARIANT=1,
# which prints the variant run.sh passes with every result it records (--variant "$VARIANT") and
# the cluster identity it writes into the cluster marker at a prep and compares with it before a
# filtered run (run_prep_modargs), then exits before its locks.  The static checks confirm that
# those two values are the ones the recorder and both marker sites use.
#
# ARM=fix (default) expects MXFS_MKFS_OPTS in both.  ARM=ctl runs run.sh with MXFS_MKFS_VARIANT=0,
# which leaves the options out of both as run.sh did before the fix, and expects the record's
# failure: a run formatted with options recorded with no variant, under the same cluster identity
# as a default format.  Either arm also checks that the other variant terms are unchanged.
#
# Output: one 'PASS|FAIL <check>' line per check, 'EXPOSED: ...' with the formatted run's measured
# values, and 'RESULT: PASS|FAIL label=<l> arm=<a> fails=<n>'.  rc 0 when every check met the
# arm's expectation, 1 otherwise, 2 on a usage error.  Each run.sh call is bounded at 30 s: the
# print path parses the configuration and exits (well under 5 s on the build host).
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
ARM=${ARM:-fix}
LABEL=${LABEL:-mkfsvar}
CONFIG=${CONFIG:-2/net/mesh/direct}
case $ARM in
    fix) ARMENV=() ;;
    ctl) ARMENV=(MXFS_MKFS_VARIANT=0) ;;
    *) echo "ARM must be fix or ctl"; exit 2 ;;
esac
fails=0
ck() {  # <check name> <1 when met>
    if [ "$2" = 1 ]; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi
}
# probe <NAME=value ...>: run.sh's own variant and cluster identity under exactly the given
# environment (every variant input cleared first, so the caller's shell cannot leak one in).
probe() {
    env -u MXFS_EXTRA_MODARGS -u MXFS_RETIRE_CONTRACT -u MXFS_TEST_ENV -u MXFS_RIG_BUDGETS \
        -u MXFS_STRACE_RANK -u MXFS_MPATH_TMO -u MXFS_MKFS_OPTS -u MXFS_MKFS_VARIANT \
        -u RULE0_CALIBRATE -u MXFS_SETTLE_MS -u MXFS_GROUP -u MXFS_DEV \
        MXFS_PRINT_VARIANT=1 "${ARMENV[@]}" "$@" timeout 30 ./run.sh "$CONFIG"
}
field() { sed -n "s/^$1=//p" <<<"$2" | head -1; }

echo "=== mkfs_variant_lap label=$LABEL arm=$ARM config=$CONFIG run.sh md5=$(md5sum run.sh | cut -c1-12) lib md5=$(md5sum tests/lib/run_variant.sh | cut -c1-12) $(date -u +%FT%TZ) ==="

# Static: the values printed are the ones run.sh records and compares.
ck "run.sh sources tests/lib/run_variant.sh" \
    "$(grep -c '^\. "\$REPO/tests/lib/run_variant.sh"$' run.sh | awk '{print ($1 == 1)}')"
ck "run.sh takes VARIANT from run_variant, once" \
    "$(grep -c '^VARIANT=\$(run_variant)$' run.sh | awk '{print ($1 == 1)}')"
ck "run.sh keeps no inline variant loop or prep_modargs of its own" \
    "$(grep -c 'for vn in MXFS_EXTRA_MODARGS\|^prep_modargs()' run.sh | awk '{print ($1 == 0)}')"
ck "the marker write uses run_prep_modargs" \
    "$(grep -c -- '--arg ma "\$(run_prep_modargs)")' run.sh | awk '{print ($1 == 1)}')"
ck "the marker compare uses run_prep_modargs" \
    "$(grep -c '\[ "\$MK_MODARGS" = "\$(run_prep_modargs)" \]' run.sh | awk '{print ($1 == 1)}')"
ck "no marker site reads the modargs any other way" \
    "$(grep -c -- '--arg ma \|"\$MK_MODARGS" = ' run.sh | awk '{print ($1 == 2)}')"
ck "the recorder passes \$VARIANT" \
    "$(grep -c -- '--variant "\$VARIANT"' run.sh | awk '{print ($1 >= 1)}')"

# Functional: run.sh itself, four environments.
A=$(probe MXFS_MKFS_OPTS='-t 65536'); rca=$?
B=$(probe); rcb=$?
C=$(probe MXFS_EXTRA_MODARGS='dl_example=1' MXFS_MKFS_OPTS='-d 50G'); rcc=$?
D=$(probe MXFS_EXTRA_MODARGS='dl_example=1'); rcd=$?
ck "run.sh print path exited 0 in all four (rc $rca $rcb $rcc $rcd)" \
    "$([ "$rca$rcb$rcc$rcd" = 0000 ] && echo 1 || echo 0)"
VA=$(field VARIANT "$A"); PA=$(field PREP_MODARGS "$A")
VB=$(field VARIANT "$B"); PB=$(field PREP_MODARGS "$B")
VC=$(field VARIANT "$C"); PC=$(field PREP_MODARGS "$C")
VD=$(field VARIANT "$D"); PD=$(field PREP_MODARGS "$D")
echo "EXPOSED: run.sh with MXFS_MKFS_OPTS='-t 65536' records variant='$VA' identity='$PA'; with nothing set variant='$VB' identity='$PB'"
echo "MEASURED knob+format variant='$VC' identity='$PC'; knob alone variant='$VD' identity='$PD'"

# Unchanged in both arms: a default format is no variant, and the other terms are as before.
ck "a default format records no variant and no format identity" \
    "$([ -z "$VB" ] && [ -z "$PB" ] && echo 1 || echo 0)"
ck "a knob alone records as before (variant MXFS_EXTRA_MODARGS=dl_example=1, identity dl_example=1)" \
    "$([ "$VD" = 'MXFS_EXTRA_MODARGS=dl_example=1' ] && [ "$PD" = 'dl_example=1' ] && echo 1 || echo 0)"

if [ "$ARM" = fix ]; then
    ck "a formatted run records its options as a variant" \
        "$([ "$VA" = 'MXFS_MKFS_OPTS=-t 65536' ] && echo 1 || echo 0)"
    ck "a formatted cluster's identity names its options" \
        "$([ "$PA" = '|mkfs=-t 65536' ] && echo 1 || echo 0)"
    ck "knob and format both in the variant" \
        "$([ "$VC" = 'MXFS_EXTRA_MODARGS=dl_example=1;MXFS_MKFS_OPTS=-d 50G' ] && echo 1 || echo 0)"
    ck "a formatted cluster is not taken for a default-format one (identity differs)" \
        "$([ "$PC" = 'dl_example=1|mkfs=-d 50G' ] && [ "$PC" != "$PD" ] && echo 1 || echo 0)"
else
    ck "control reproduced: a formatted run records no variant" \
        "$([ -z "$VA" ] && echo 1 || echo 0)"
    ck "control reproduced: a formatted cluster has the default identity" \
        "$([ -z "$PA" ] && [ "$PC" = "$PD" ] && echo 1 || echo 0)"
fi

res=PASS; [ "$fails" -eq 0 ] || res=FAIL
echo "RESULT: $res label=$LABEL arm=$ARM fails=$fails"
[ "$fails" -eq 0 ]
