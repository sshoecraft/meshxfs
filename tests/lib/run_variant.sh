# run_variant.sh — what makes a run.sh run a VARIANT, and what tells one prepped cluster from
# another.  Sourced by run.sh; tests/mkfs_variant_lap.sh calls the same two functions, so the lap
# measures what run.sh records.
#
# A VARIANT is a run that changes what is measured: a module knob, a test environment, a
# calibration, a rig's own budgets, an inter-test settle, an strace, a path timescale other than
# the recommended one (MXFS_MPATH_TMO changes what a path fault costs), or a volume formatted with
# options other than the default (MXFS_MKFS_OPTS, which run.sh passes to every prep's mkfs_mxfs).
# Its results are recorded and its failures stay incidents, but it never grades a release.
#
# MXFS_MKFS_OPTS was not named, so a run formatted with a non-default geometry (-t <ledger
# records>, -d <data size>, -D ...) was recorded with no variant and graded a candidate's board as
# if the volume had the default layout; and the cluster identity (run_prep_modargs) did not carry
# it, so a later run without the options reused a cluster formatted with them
# (D-RUN-SH-RECORDS-A-NON-DEFAULT-MKFS-AS-NO-VARIANT-SO-IT-GRADES-A-CANDIDATE).
# MXFS_MKFS_VARIANT=0 leaves the options out of both, as before: the control.
#
# The path rows' own inputs were not named either: tests/mpath/lib.sh and its rows read PF_* from
# the environment (tests/mpath/lap_chain.sh --knobs, --node-knobs, --freeze-knobs, --freeze-writer,
# --thaw-after-recovery export them): test-only module parameters written on the nodes at the
# row's start and never restored (PF_KNOBS, PF_NODE_KNOBS, PF_FREEZE_KNOBS), another load, fault
# timescale, reader layout or check.  A run with any of them was recorded with no variant and
# graded the board as a default run
# (D-RUN-SH-RECORDS-PATH-ROW-TEST-KNOB-RUNS-AS-NO-VARIANT-SO-THEY-GRADE-THE-BOARD).  Every PF_* in
# the environment is a variant term now, except the two that only decide which evidence a row
# keeps (PF_KEEP_KMSG, PF_KEEP_ON_ABORT: every path row follows the kernel logs either way).
# MXFS_PF_VARIANT=0 leaves them out, as before: the control.

# run_variant: prints the variant string for the current environment ('' for a plain run),
# ';'-separated NAME=value terms, at most 300 characters.
run_variant() {
    local v="" vn
    for vn in MXFS_EXTRA_MODARGS MXFS_RETIRE_CONTRACT MXFS_TEST_ENV MXFS_RIG_BUDGETS MXFS_STRACE_RANK MXFS_MPATH_TMO; do
        [ -n "${!vn:-}" ] && v="$v${v:+;}$vn=${!vn}"
    done
    [ "${MXFS_MKFS_VARIANT:-1}" != 0 ] && [ -n "${MXFS_MKFS_OPTS:-}" ] && v="$v${v:+;}MXFS_MKFS_OPTS=$MXFS_MKFS_OPTS"
    [ "${RULE0_CALIBRATE:-0}" = 1 ] && v="$v${v:+;}RULE0_CALIBRATE=1"
    [ "${MXFS_SETTLE_MS:-0}" -gt 0 ] 2>/dev/null && v="$v${v:+;}MXFS_SETTLE_MS=$MXFS_SETTLE_MS"
    # run.sh's in_only() runs dirent_type_integrity without the row that opens its window
    [ "${MXFS_ONLY_DIRENT_PAIR:-1}" = 0 ] && v="$v${v:+;}MXFS_ONLY_DIRENT_PAIR=0"
    # the path rows' inputs, exported ones only (a row sees nothing else), in name order
    if [ "${MXFS_PF_VARIANT:-1}" != 0 ]; then
        for vn in $(compgen -e PF_ | LC_ALL=C sort); do
            case $vn in PF_KEEP_KMSG|PF_KEEP_ON_ABORT) continue ;; esac
            [ -n "${!vn:-}" ] && v="$v${v:+;}$vn=${!vn}"
        done
    fi
    printf '%s' "${v:0:300}"
}

# run_prep_modargs: the module arguments and format options a cluster was prepped with.  A knob
# applied at insmod stays in force for every later filtered run, and a volume formatted with other
# options is another volume, so a cluster prepped with either is not the same cluster as one
# prepped without it, whatever the build says.
run_prep_modargs() {
    printf '%s' "${MXFS_EXTRA_MODARGS:-}${MXFS_RETIRE_CONTRACT:+|retire_contract=$MXFS_RETIRE_CONTRACT}"
    [ "${MXFS_MKFS_VARIANT:-1}" != 0 ] && [ -n "${MXFS_MKFS_OPTS:-}" ] && printf '|mkfs=%s' "$MXFS_MKFS_OPTS"
    return 0
}
