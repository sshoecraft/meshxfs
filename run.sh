#!/bin/bash
# run.sh — configuration runner.  Prep the cluster for one configuration, run
# EVERY applicable test under it, aggregate per-node results, and record them
# through tools/criteria.py (the only writer) keyed by the configuration.  Also
# writes .last_run.json (this run's summary).
#
# Usage:  ./run.sh <configuration> [test ...]
#   <configuration>  <nodes>/<class>/<method>/<attach>, e.g. 8/net/mesh/direct
#                    or 2/disk/caw/direct; 1/xfs is the native-XFS baseline.
#                    What each field means: docs/attachment-methods.md; the
#                    only parser: tools/configuration.py.
#   [test]           optional explicit test names to run (default: all applicable)
#
# Applicability of a matrix test at a configuration:
#   - its applies_to pattern (any | net/mesh | disk/caw ...) covers it, AND
#   - min_nodes <= N <= (max_nodes==0 ? infinity : max_nodes), AND
#   - a script exists for it (else PENDING, not recorded).
#
# Coordination:
#   - coord=none            -> run on test1 only (single mount; records result).
#   - coord=barrier/ordered/fault -> launch on ALL N nodes in parallel with a
#     per-test MQTT coord namespace; aggregate (PASS iff every node PASSes).
#
# Layering (docs/test_suite_design.md): this is the HARNESS.  It owns node set,
# transport prep (config layer via tests/setup/*), MQTT broker/identity, and
# aggregation.  Test scripts stay agnostic — they see only a mount point + the
# opaque coord_* calls.

set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$REPO"
# THE HOST-LOAD LOCK (tests/lib/host_load_lock.sh).  A run started outside tests/lap_queue.sh (a board sweep, a row by
# hand) holds the host-wide load lock SHARED for its whole run, as every queued lap does, so an injected sda load
# (tests/with_host_load.sh LOAD=1 and the other loaders) waits for it and it waits for the load: a load beside a row
# voids the row (D-HOST-LOAD-LAP-RUNS-BESIDE-OTHER-LANES-LAPS-WITH-NO-EXCLUSION).  Under a queued lap or a loader the
# lock is already held (HOSTLOAD_LOCK_HELD is set) and nothing more is taken.  HOSTLOAD_LOCK=0: the control.
if [ -z "${HOSTLOAD_LOCK_HELD:-}" ] && [ "$#" -gt 0 ]; then
    exec "$REPO/tests/lib/host_load_lock.sh" with shared "run.sh $*" "$REPO/run.sh" "$@"
fi
# This checkout as the nodes see it: they mount this host's ~/src as /src.  A
# checkout beside the main tree formats with its own mkfs_mxfs and loads its
# own module (prep, below), so its audits must read the volume with its own
# chk_mxfs too.  The node-side test scripts default to /src/mxfs's checker, and
# a sibling whose format the main tree's binary did not know yet was graded
# CORRUPT on a healthy volume (routing version 2 A/B, 2026-10-19: 'authority
# ledger: no valid region header' from a checker built before the format).
NODE_REPO="/src/$(basename "$REPO")"
# The module this run deploys and grades: MXFS_KO, else the tree's own build.  With
# four workers on one tree, any worker's build replaced the tree's mxfs.ko under every
# other worker's running queue, and a lap deployed a build its queue never graded
# (lapq_ssv2 lap 8 loaded the 17:12:25Z rebuild of lapq_sgd3's build step, 2026-11-08).
# A queue now pins the copy its build step saved (tests/lap_queue.sh), at a path the
# nodes read alike (/mxfs/evidence/modules/...), and the nodes load that copy.  Unset,
# the nodes load their checkout's own mxfs.ko, as always: NODE_KO stays empty so a
# checkout the nodes see at another path still resolves to its own build there.
NODE_KO="${MXFS_KO:-}"
MXFS_KO="${MXFS_KO:-$REPO/mxfs.ko}"
if [ -n "$NODE_KO" ] && [ ! -f "$MXFS_KO" ]; then
    echo "ERROR: MXFS_KO=$MXFS_KO is not a file"; exit 1
fi
[ -n "$NODE_KO" ] && echo "--- module: MXFS_KO=$MXFS_KO (srcversion $(modinfo -F srcversion "$MXFS_KO" 2>/dev/null)) ---"
# The tools that format and check the volume: MXFS_TOOLS_DIR, else the checkout's tools/.
# A run of an old release's module (scripts/release_module_build.sh: its .ko and its
# package's own mkfs_mxfs/chk_mxfs, under /mxfs/evidence/releases/<v>/) must format with
# that release's mkfs, or the old module is graded on a format it never knew, and audit
# with its chk, or a healthy old volume reads CORRUPT to a newer checker.  The directory
# must be on a path the nodes read alike, as MXFS_KO's is.
NODE_TOOLS="${MXFS_TOOLS_DIR:-$NODE_REPO/tools}"
if [ -n "${MXFS_TOOLS_DIR:-}" ]; then
    for b in mkfs_mxfs chk_mxfs; do
        [ -x "$MXFS_TOOLS_DIR/$b" ] || { echo "ERROR: MXFS_TOOLS_DIR=$MXFS_TOOLS_DIR has no executable $b"; exit 1; }
    done
    echo "--- tools: MXFS_TOOLS_DIR=$MXFS_TOOLS_DIR (mkfs_mxfs sha256 $(sha256sum "$MXFS_TOOLS_DIR/mkfs_mxfs" | cut -c1-16)) ---"
fi

CONFIG_ARG="${1:?usage: run.sh <configuration> [--pool | --group <name>] [test ...]   e.g. run.sh 8/net/mesh/direct --pool}"
shift || true
# --pool: the run's nodes come from the VM pool (tests/lib/vmpool.sh) instead of
# a group named here or test1..testN.  A run started by a lap queue that took
# its VMs for the queue's life (tests/lap_queue.sh '#@pool') is handed them in
# MXFS_POOL_NODES, with MXFS_POOL_HOLDER naming the queue, and uses them as
# given; --pool on its own takes N VMs of role MXFS_POOL_ROLE (default rig) for
# this run's life, waiting at most MXFS_POOL_WAIT_S (default 0) for VMs other
# runs hold.  Either way the node set becomes the run's group (below).
POOL=0
# --group <name>: run on a rig group (a `group` line in the lab file) instead
# of test1..testN: the group's nodes, a LUN borrowed from the pool for them
# (tools/lun_pool.sh), and locks that let other groups run at the same time
# (tests/lib/runlock.sh).  Without it the run owns the whole rig, as before.
# MXFS_GROUP carries the group into the harnesses a group run starts, and into
# the run.sh they re-enter to re-prep: a child that saw only the node list
# would prep the rig LUN onto the group's nodes.
GROUP="${MXFS_GROUP:-}"
ONLY=()                                       # explicit test subset (optional)
while [ "$#" -gt 0 ]; do
    case "$1" in
        --group) GROUP="${2:?--group needs a group name}"; shift 2 ;;
        --group=*) GROUP="${1#--group=}"; shift ;;
        --pool) POOL=1; shift ;;
        *) ONLY+=("$1"); shift ;;
    esac
done

# Every field of the configuration comes from tools/configuration.py:
#   CFG_KEY/CFG_SLUG      the normalised key and its file-name form
#   CFG_NODES             participating node count (nodes test1..testN)
#   CFG_TRANSPORT         what the module and node prep consume: tcp | caw | xfs
#   CFG_ATTACH            direct | mpath | pass: how the LUN reaches each node
#   CFG_DEV_DEFAULT       the rig's guest device for that attachment
#   CFG_BASELINE          1 for the native-XFS baseline (1/xfs), else 0
# A retired condition code is refused with its replacement named, and so is the
# old two-argument spelling (a node count, then a condition code).
if [[ "$CONFIG_ARG" =~ ^[0-9]+$ ]] && [ "${#ONLY[@]}" -ge 1 ]; then
    echo "run.sh takes the configuration as one key, e.g. ./run.sh $CONFIG_ARG/net/mesh/direct"
    k=$(python3 "$REPO/tools/configuration.py" parse "$CONFIG_ARG/${ONLY[0]}") && echo "  did you mean ./run.sh $k ?"
    exit 2
fi
CFG_OUT=$(python3 "$REPO/tools/configuration.py" shell "$CONFIG_ARG") || exit 2
eval "$CFG_OUT"
CONFIG="$CFG_KEY"
# On DRBD the module stays loaded across a prep (prep_node.sh MXFS_KEEP_LOADED):
# it was loaded before the link came up, and loading it again holds a CPU for
# ~1 s, past DRBD's 0.5 s ping timeout, so the peer is fenced mid-prep.
KEEP_LOADED=0; [ "$CFG_ATTACH" = drbd ] && KEEP_LOADED=1
N="$CFG_NODES"
BASE_TRANSPORT="$CFG_TRANSPORT"
# The pool's nodes as the run's group.  A run that names its own nodes cannot
# know which ones another session's runs hold, so two drivers with lists of
# their own either collide on a VM or wait on each other's while the rest stand
# idle; the pool knows both, from the locks every run holds.  The set is named
# for what it is: a lab group of exactly these nodes keeps its own name, so its
# marker and LUN stay where its runs left them, and any other set is
# pool-<node>-<node>...; the marker, summary, run id and LUN of a group run are
# keyed by that name.  POOL_HELD_BY is the pid holding the nodes' locks: this
# run, or the queue (or enclosing run) that handed them over.
POOL_HELD_BY=""
POOL_NODES=()
if [ -n "${MXFS_POOL_NODES:-}" ]; then
    mapfile -t POOL_NODES < <(tr ',' '\n' <<<"$MXFS_POOL_NODES" | sed '/^$/d')
    case ${MXFS_POOL_HOLDER:-} in
        ''|*[!0-9]*) echo "ERROR: MXFS_POOL_NODES=[$MXFS_POOL_NODES] names no holder (MXFS_POOL_HOLDER)"; exit 2 ;;
    esac
    [ -d "/proc/$MXFS_POOL_HOLDER" ] || {
        echo "ERROR: the pool holder pid $MXFS_POOL_HOLDER of [$MXFS_POOL_NODES] has exited, and its locks with it"
        exit 3
    }
    POOL_HELD_BY=$MXFS_POOL_HOLDER
elif [ "$POOL" = 1 ]; then
    [ -z "$GROUP" ] || { echo "ERROR: --pool and --group $GROUP: the pool chooses the nodes, so a group is not named"; exit 2; }
    # 1/xfs on the pool: one pool node and a pool LUN of 512-byte blocks, bound as a direct
    # attachment's is, and native XFS made on that LUN (prep_cluster_xfs) -- the same lent-LUN
    # shape its old fixed /dev/sda had, through the pool manager like every other run.
    . "$REPO/tests/lib/vmpool.sh"
    # in this shell, never a subshell: the locks it takes live as long as this run
    vmpool_take "run.sh $CONFIG pid=$$" "$N" --role "${MXFS_POOL_ROLE:-rig}" --wait "${MXFS_POOL_WAIT_S:-0}" || exit 3
    POOL_NODES=("${VMPOOL_NODES[@]}")
    POOL_HELD_BY=$$
    MXFS_POOL_HOLDER=$$
fi
if [ -n "$POOL_HELD_BY" ]; then
    [ "${#POOL_NODES[@]}" -eq "$N" ] || {
        echo "ERROR: the pool holds [${POOL_NODES[*]}], ${#POOL_NODES[@]} node(s); $CONFIG needs exactly $N"
        exit 2
    }
    pool_set=$(printf '%s\n' "${POOL_NODES[@]}" | sort | tr '\n' ' ')
    GROUP=""
    for g in $("$REPO/tools/mxfs_lab.sh" groups 2>/dev/null); do
        gn=$("$REPO/tools/mxfs_lab.sh" group "$g" 2>/dev/null) || continue
        if [ "$(printf '%s\n' $gn | sort | tr '\n' ' ')" = "$pool_set" ]; then
            GROUP=$g
            read -r -a POOL_NODES <<<"$gn"      # the group's own order: its marker's node list
            break
        fi
    done
    [ -n "$GROUP" ] || GROUP="pool-$(IFS=-; echo "${POOL_NODES[*]}")"
    # A set no lab group names is named for its nodes, and that name goes into
    # RUN_ID and the evidence file names built from it (hostdisk_<config>_<what>_
    # <stamp>_<group>.txt).  A 32-node set's is ~220 characters, which puts those
    # names past the 255-byte file name limit; past 64 characters a set is named
    # by its size and a checksum of its sorted node list instead, still one name
    # per set, so its marker and LUN are found again by the next run on it.
    if [ "${GROUP#pool-}" != "$GROUP" ] && [ "${#GROUP}" -gt 64 ]; then
        GROUP="pool${#POOL_NODES[@]}-$(printf '%s' "$pool_set" | cksum | cut -d' ' -f1)"
    fi
    MXFS_POOL_NODES=$(IFS=,; echo "${POOL_NODES[*]}")
    export MXFS_POOL_NODES MXFS_POOL_HOLDER
    echo "--- pool: [${POOL_NODES[*]}] held by pid $POOL_HELD_BY, run as group $GROUP ---"
fi
if [ -n "$GROUP" ]; then
    # 1/xfs runs on pool nodes (above) and on no named rig group
    [ "$CFG_BASELINE" = 0 ] || [ -n "$POOL_HELD_BY" ] || { echo "ERROR: 1/xfs is not run on a named rig group; run it with --pool"; exit 2; }
    # A group borrows a LUN from the pool (tools/lun_pool.sh), which logs
    # nodes in through one portal (direct) or both (mpath), or passes it into
    # each node's VM through a target of its own that this host logs in to
    # (pass: tools/lun_pool.sh alloc --paths pass).
    # drbd is the group's two nodes with a pool LUN each, replicated by DRBD,
    # and is built by scripts/drbd_rig.sh before this run: the run is handed
    # /dev/drbd0 in MXFS_DEV and borrows nothing.
    # the baseline has no attachment of its own: on the pool it borrows a LUN as direct does
    case "${CFG_RIG_MODE:-$([ "$CFG_BASELINE" = 1 ] && echo direct)}" in
        direct|mpath|pass) ;;
        drbd) [ "${MXFS_DEV:-}" = "$CFG_DEV_DEFAULT" ] || { echo "ERROR: $CONFIG runs on the DRBD device scripts/drbd_rig.sh builds; start it from there (MXFS_DEV=$CFG_DEV_DEFAULT)"; exit 2; } ;;
        *) echo "ERROR: --group runs the direct, mpath, pass and drbd attachments only (direct4k is direct on a 4K-native LUN); $CONFIG is $CFG_ATTACH"; exit 2 ;;
    esac
    if [ -n "$POOL_HELD_BY" ]; then
        GROUP_NODES="${POOL_NODES[*]}"
    else
        GROUP_NODES=$("$REPO/tools/mxfs_lab.sh" group "$GROUP") || exit 2
    fi
    [ "$(wc -w <<<"$GROUP_NODES")" -eq "$N" ] || {
        echo "ERROR: group $GROUP is [$GROUP_NODES], $(wc -w <<<"$GROUP_NODES") node(s); $CONFIG needs exactly $N"
        exit 2
    }
    # Exported: host-coordinated harnesses (tests/death/crash_audit.sh) name
    # their nodes from MXFS_NODE_LIST, and default to test1..testN without it.
    export MXFS_NODE_LIST="$(tr ' ' ',' <<<"$GROUP_NODES")" MXFS_GROUP="$GROUP"
fi
# Does a criterion's applies_to pattern cover this configuration?  Asked once
# per pattern: `rows` repeats the same few patterns for every row.
declare -A APPLIES_CACHE
config_applies() {  # <applies_to pattern> -> 0 iff it covers $CONFIG
    if [ -z "${APPLIES_CACHE[$1]+x}" ]; then
        if python3 "$REPO/tools/configuration.py" matches "$1" "$CONFIG"; then
            APPLIES_CACHE[$1]=0
        else
            APPLIES_CACHE[$1]=1
        fi
    fi
    return "${APPLIES_CACHE[$1]}"
}
# xfs = native-XFS single-node timing baseline (no mxfs.ko, no DLM, no cluster
# — XFS isn't clustered). Only meaningful at N=1; used to derive the native-XFS
# budgets for the mxfs configurations (see tests/suite/manifest header).
# configuration.py already refuses any baseline but 1/xfs.
# Tests that are pure FS-content/perf correctness (agnostic to mxfs internals),
# PLUS the device/mount-lifecycle tooling tests that have a direct native-XFS
# tool equivalent (mkfs.xfs, xfs_repair, xfs_growfs, plain mount/umount) --
# each of those scripts branches internally on MXFS_EXPECT_FSTYPE=xfs.
# Everything else (module-specific: dkms_install; tests that already embed
# their OWN internal xfs-vs-mxfs A/B and therefore need mxfs.ko to run at all:
# single_node_paired, fio_vs_xfs_baseline; every multi-node/coordinated test)
# has no meaningful xfs-mode invocation -- those get an explicit SKIP below
# rather than being silently left PENDING forever.
XFS_APPLICABLE=(precond_readiness posix_single fsx fio_verify integrity_filetypes fio_perf fault_enospc soak
                mkfs_timing chk_clean online_resize cluster_ops_timing fault_io_error dir_reuse_coherency
                cache_coherency strong_consistency posix_multi mmap_coherency zero_silent_loss
                dlm_fairness scaling_curve dlm_scaling rsync_paired crash_consistency
                node_responsive kernel_health sustained_load sustained_io)
# node_responsive, kernel_health, sustained_load and sustained_io read nothing of the module: the
# node's own liveness, its kernel log, and a workload's progress (sustained_io's fault pattern also
# names MXFS's heartbeat/fence lines, which native XFS never prints, beside the generic BUG/Oops/hung
# task/I-O error/shutdown ones it still checks).  guard_census audits MXFS's own source and applies
# to the MXFS configurations only (data/criteria.json applies_to net|disk).
xfs_applicable() { local t; for t in "${XFS_APPLICABLE[@]}"; do [ "$t" = "$1" ] && return 0; done; return 1; }
# Explicit SKIP (not silent PENDING) under the 1/xfs baseline: no native-XFS equivalent.
XFS_NO_EQUIVALENT=(dkms_install single_node_paired fio_vs_xfs_baseline fio_perf_vs_xfs alloc_witness)
xfs_no_equivalent() { local t; for t in "${XFS_NO_EQUIVALENT[@]}"; do [ "$t" = "$1" ] && return 0; done; return 1; }

# Helper binaries the suite runs on the nodes are built here, on the build host,
# from their vendored sources, and reach the nodes over the shared /src; the
# nodes may have no compiler.  They are build outputs, not committed files.
FSX_BIN="$REPO/tests/suite/tools/fsx"
if [ ! -x "$FSX_BIN" ] || [ "$REPO/tests/suite/tools/fsx.c" -nt "$FSX_BIN" ]; then
    gcc -O2 -I "$REPO/tests/suite/tools" -o "$FSX_BIN.new" "$REPO/tests/suite/tools/fsx.c" &&
        mv -f "$FSX_BIN.new" "$FSX_BIN" ||
        { echo "ERROR: could not build $FSX_BIN from fsx.c"; exit 1; }
fi

SSH="$REPO/tools/mxfs_sshpass.sh"
# Node SSH password: resolved from the lab secrets store (~/.config/mxfslab/secrets
# via tools/mxfs_secrets.sh), which materializes the sshpass passfile. Falls back to
# a pre-existing /tmp/.mxfs_pass if the store is absent. MXFS_PASS still overrides.
PASS="${MXFS_PASS:-$("$REPO/tools/mxfs_secrets.sh" passfile 2>/dev/null || echo /tmp/.mxfs_pass)}"
MNT="${MXFS_MOUNT:-/mnt/shared}"
# The attachment's default shared-LUN device (MXFS_DEV always overrides),
# from data/configurations.json:
#   direct -> the stable by-path node for the single-portal login to clyde's
#             SCST target (data/rigs.json "scst-fio"); identical on every node
#             regardless of sdX ordering.  Never /dev/sda: the nodes also see
#             the LIO bench target on test32, and which of the two enumerates
#             as sda is not fixed — the 2-node TCP suite ran on the bench
#             target for a day that way, and a PREEMPT AND ABORT that
#             deadlocked LIO read as an MXFS recovery failure.
#   mpath  -> the multipathd-assembled map (2 paths).
#   pass   -> the XML-wired guest disk (virsh target dev=sda).
#   1/xfs  -> whatever LUN the live rig presents at sda (baseline only).
# The direct and mpath attachments (direct4k among them), and every --group
# run, have no fixed LUN: the run borrows one of the attachment's block size
# from the pool (tools/lun_pool.sh) once it holds its nodes, and DEV is that
# LUN's path.  MXFS_DEV still overrides, for a device the operator chose (a
# bench target, say), and then nothing is borrowed.
DEV_DEFAULT="$CFG_DEV_DEFAULT"
DEV="${MXFS_DEV:-$DEV_DEFAULT}"
USE_POOL=0
#: The baseline borrows from the pool only on pool nodes (GROUP is set for it nowhere else); run off
#: the pool it keeps its fixed /dev/sda.
if [ -z "${MXFS_DEV:-}" ] && { [ -n "$GROUP" ] || { [ "$CFG_BASELINE" = 0 ] && { [ "$CFG_RIG_MODE" = direct ] || [ "$CFG_RIG_MODE" = mpath ] || [ "$CFG_RIG_MODE" = pass ]; }; }; }; then
    USE_POOL=1
    DEV=""
fi
# The rig's own iSCSI target, so prep can tell a platform pair on a LUN of its
# own from a leftover node on this one.  A pool run's is its LUN's target.
RIG_TGT="${MXFS_RIG_TGT:-iqn.2026-05.local.mxfs:shared}"
# Cells are keyed by configuration with no rig dimension, so running the same
# configuration against a DIFFERENT rig overwrites the board in place.  Point
# MXFS_CRIT at a separate file to keep a second rig's results off the primary
# board (e.g. MXFS_CRIT=$REPO/data/criteria.pve.json for the Proxmox nodes).
#: THE HARNESS DOES NOT WRITE THE BOARD.  Every read and every write goes through
#: tools/criteria.py, which is the only thing that knows this file's shape — the cell schema, the
#: bounded flake history, the budget enforcement and the PENDING lifecycle.  A harness that
#: hand-rolled its own jq against the same file is how the two drifted apart before.
#: MXFS_CRIT still selects an alternate board file; criteria.py honours it.
CRIT="${MXFS_CRIT:-$REPO/data/criteria.json}"
CRITPY="$REPO/tools/criteria.py"
# A group run keeps its own summary and cluster marker: each group is a
# separate cluster on a separate LUN, and one file would describe whichever
# group wrote last.  MXFS_MARKER tells the tools a run calls which one is
# theirs (tools/mxfs_rig_tag.sh, tests/lib/rig.sh).
LAST="$REPO/.last_run${GROUP:+.$GROUP}.json"
# ---------------------------------------------------------------------------
# Cluster-state marker (2026-07-14): records what (nodes, dlm, build) the
# cluster is CURRENTLY formed for. A filtered invocation (specific test names)
# skips prep entirely if the marker matches, and hard-errors if it doesn't —
# a mismatch means "you're asking for a different condition than what's
# actually live," and silently re-forming would both mask that mistake and
# burn a full teardown/reform+converge cycle (seen firsthand: repeated
# same-condition single-test reruns each paying a fresh ~100s+ convergence
# wait for a cluster that was already correctly formed). An unfiltered
# invocation (no test names = "fully validate this condition") always preps
# and refreshes the marker regardless of its prior content.
MARKER="$REPO/.cluster_marker${GROUP:+.$GROUP}.json"
export MXFS_MARKER="$MARKER"
# srcversion identifies the BUILD, not just the configuration — a rebuilt mxfs.ko
# needs reform even at the same node count/transport (mirrors prep_cluster's
# own existing build-mismatch check). xfs mode has no module, so it gets a
# fixed sentinel instead.
# MXFS_WANT_SRCVER names the build when the nodes do not run this host's .ko:
# hosts on another kernel load their own DKMS build (prep_cluster's own
# foreign-kernel rule, below), and a cluster set up by its installed package
# (scripts/prun.sh) is never prepped here at all.
if [ "$CFG_BASELINE" = 1 ]; then
    WANT_SRCVER="xfs-no-module"
elif [ -n "${MXFS_WANT_SRCVER:-}" ]; then
    WANT_SRCVER="$MXFS_WANT_SRCVER"
else
    WANT_SRCVER=$(modinfo "$MXFS_KO" 2>/dev/null | awk '/^srcversion:/{print $2}')
fi
marker_read() {  # sets MK_NODES / MK_CONFIG / MK_SRCVER / MK_NODELIST / MK_MODARGS (empty if no marker file)
    MK_NODES=""; MK_CONFIG=""; MK_SRCVER=""; MK_NODELIST=""; MK_MODARGS=""
    [ -s "$MARKER" ] || return 0
    MK_NODES=$(jq -r '.nodes // empty' "$MARKER" 2>/dev/null)
    MK_CONFIG=$(jq -r '.configuration // empty' "$MARKER" 2>/dev/null)
    MK_SRCVER=$(jq -r '.srcversion // empty' "$MARKER" 2>/dev/null)
    MK_NODELIST=$(jq -r '.node_list // empty' "$MARKER" 2>/dev/null)
    MK_MODARGS=$(jq -r '.modargs // empty' "$MARKER" 2>/dev/null)
}
# What makes this run a VARIANT, and the module arguments and format options the
# cluster is prepped with: one definition of each (run_variant, run_prep_modargs
# in tests/lib/run_variant.sh), so a volume formatted with MXFS_MKFS_OPTS is
# recorded as a variant and is not taken for a default-format cluster.
# A VARIANT is a run that changes what is measured: a module knob, a test
# environment, a calibration, a rig's own budgets, an inter-test settle, an
# strace, a path timescale other than the recommended one (MXFS_MPATH_TMO
# changes what a path fault costs), or a non-default format.  Its results are
# recorded and its failures stay incidents, but it never grades a release.
. "$REPO/tests/lib/run_variant.sh"
VARIANT=$(run_variant)
# MXFS_PRINT_VARIANT=1 prints what this invocation records as its variant and
# as its cluster identity, then exits before any lock, node or LUN is touched
# (tests/mkfs_variant_lap.sh measures run.sh through it).
if [ "${MXFS_PRINT_VARIANT:-0}" = 1 ]; then
    printf 'VARIANT=%s\nPREP_MODARGS=%s\n' "$VARIANT" "$(run_prep_modargs)"
    exit 0
fi
marker_write() {  # nodes configuration srcver — node_list records WHICH hosts were prepped
    local nl; nl=$(IFS=,; echo "${NODES[*]}")
    # `dev` records WHICH PHYSICAL RIG this cluster was prepped against.  The
    # rig identity is a property of the prepped cluster, not of whoever invokes
    # a test afterwards -- and a filtered run reuses the cluster without ever
    # touching the device, so nothing else forces MXFS_DEV to be present.  A
    # test that must know the rig (the fio yardstick selection: each rig has
    # its own native-XFS baseline and raw ceiling, and comparing one rig's
    # measurement against another's is meaningless by that test's own header)
    # previously read MXFS_DEV from its environment and silently fell back to
    # the untagged legacy yardstick when it was absent.  Persist it here so the
    # answer survives the invocation.
    # `rig` records the physical rig by IDENTITY rather than by the device's
    # spelling.  `dev` alone was not enough: the same LUN reached as
    # /dev/sda and as its by-path name gave different answers, because the
    # only thing anyone could do with a device string was look for a vendor
    # inside it -- so a cluster prepped with the short name left the fio
    # yardstick unselectable and its measurement unscored.  Resolve it once,
    # here, while a prepped node is available to be asked, and let every
    # consumer read the answer instead of re-deriving it.
    local rig; rig=$(MXFS_RIG_TAG_FRESH=1 MXFS_RIG_NODE="${NODES[0]}" MXFS_DEV="${DEV:-}" "$REPO/tools/mxfs_rig_tag.sh" "${DEV:-}" 2>/dev/null || true)
    # `wwid`/`fsid`/`gen` record WHICH LUN and WHICH FORMAT this cluster was
    # formed on, read from the first node by identity (tests/setup/dev_identity.sh)
    # rather than from the device's spelling: a harness that resolves its device
    # later (tests/lib/rig.sh mxfs_dev_resolve) can then tell "the LUN the
    # cluster was prepped on, this format generation" from "a device with the
    # same name".  `gen` counts preps of this marker file; a format is a new
    # generation whatever the path.
    # `params` records the module parameters each node runs after this prep
    # (marker_params), so a later filtered row that finds one changed -- a row
    # wrote a knob and left it, or reloaded the module with other arguments --
    # refuses instead of reusing a cluster other than the one prepped.
    local params='{}' cn plist
    if [ "${MXFS_MARKER_PARAMS:-1}" != 0 ]; then
        for cn in "${NODES[@]}"; do
            plist=$(ssh_node "$cn" "$MARKER_PARAMS_CMD" 2>/dev/null | marker_params_knobs)
            params=$(jq -c --arg n "$cn" --arg v "$plist" '. + {($n): $v}' <<<"$params")
        done
    fi
    local ident wwid fsid gen
    ident=$(ssh_node "${NODES[0]}" "echo $(base64 -w0 < "$REPO/tests/setup/dev_identity.sh") | base64 -d | sh -s '${DEV:-}'" 2>/dev/null | grep -a '^IDENT ' | tail -1)
    wwid=$(printf '%s\n' "$ident" | sed -n 's/.* wwid=\([^ ]*\).*/\1/p')
    fsid=$(printf '%s\n' "$ident" | sed -n 's/.* fsid=\([^ ]*\).*/\1/p')
    gen=$(( $(jq -r '.gen // 0' "$MARKER" 2>/dev/null || echo 0) + 1 ))
    # `params` reaches jq on stdin, not as an argument: every node's list is ~18 KB, so at 8
    # nodes the object is ~145 KB, past the kernel's 128 KiB limit on one argument
    # (MAX_ARG_STRLEN). exec of jq failed (E2BIG), the redirect had already emptied the marker,
    # and every row after an 8-node prep refused 'cluster is prepped for <none>'
    # (D-RUN-SH-MARKER-PARAMS-PASSED-AS-ONE-ARGUMENT-EMPTY-THE-MARKER-AT-8-NODES).
    # MXFS_MARKER_STDIN=0 passes them as --argjson, as before: the control.
    local jargs=(--argjson n "$1" --arg d "$2" --arg s "$3" --arg nl "$nl"
                 --arg dev "${DEV:-}" --arg rig "$rig" --arg t "$(date -u +%FT%TZ)"
                 --arg wwid "${wwid:-}" --arg fsid "${fsid:-}" --argjson gen "$gen"
                 --arg ma "$(run_prep_modargs)")
    local shape='{nodes:$n, configuration:$d, srcversion:$s, node_list:$nl, dev:$dev, rig:$rig, wwid:$wwid, fsid:$fsid, gen:$gen, iso:$t, modargs:$ma, params:$params}'
    echo "--- marker params: ${#params} bytes for ${#NODES[@]} node(s) ---"
    if [ "${MXFS_MARKER_STDIN:-1}" = 0 ]; then
        jq -n "${jargs[@]}" --argjson params "$params" "$shape" > "$MARKER" 2>/dev/null
    else
        printf '%s' "$params" | jq "${jargs[@]}" ". as \$params | $shape" > "$MARKER" 2>/dev/null
    fi
}
# The parameters a row can change on a node: every one its owner can read and
# write, as sorted name=value lines with a value's newlines folded.  Read-only
# parameters are the module's own counters and move by themselves; write-only
# ones are triggers with nothing to read.
MARKER_PARAMS_CMD='cd /sys/module/mxfs/parameters 2>/dev/null && find . -maxdepth 1 -type f -perm -0600 -printf "%f\n" | LC_ALL=C sort | while read -r p; do printf "%s=%s\n" "$p" "$(tr "\n" " " < "$p" 2>/dev/null)"; done'
# Writable counters are not knobs: a parameter whose variable the module itself
# increments (var++, var += n, atomic_inc/add(&var)) or moves by compare-and-swap
# (atomic_cmpxchg(&var, ..): a least/greatest-seen statistic) moves with the
# workload -- most are writable only so a harness can reset them -- so a row that
# ran anything at all would read as a changed cluster.  Measured 2026-11-09
# (lapq_drm1 line 4): inactive_stack_min, kept by atomic_cmpxchg
# (xfs/xfs_inode.c mxfs_inactive_stack_note), fell from 2147483647 to 14336 in
# the first dir_reuse_coherency run after a prep, and every later run on that
# prep was refused as 'marker stale'.  Named from this tree's source, which built
# the module: each module_param / module_param_named / module_param_cb gives a
# parameter's variable, kept when nothing increments it.
MARKER_COUNTERS=" $(cd "$REPO" 2>/dev/null && awk '
    FNR == NR { inc[$1] = 1; next }
    ($2 in inc) { print $1 }' \
    <( { grep -rhoE '\b[A-Za-z_][A-Za-z0-9_]*\s*(\+\+|\+=)|\+\+\s*[A-Za-z_][A-Za-z0-9_]*|atomic(64|_long)?_(inc|add|add_return|inc_return)\s*\(\s*([^,)]*,\s*)?&\s*[A-Za-z_][A-Za-z0-9_]*|atomic(64|_long)?_(try_)?cmpxchg\s*\(\s*&\s*[A-Za-z_][A-Za-z0-9_]*' \
          --include='*.c' --include='*.h' xfs pal dlm mxfs_clayer 2>/dev/null
        # WRITE_ONCE(var, var + n) is an increment too: ag_bounded_n
        # (xfs/xfs_mxfs_ag_lock.c) moved 0 -> 1 on test14 during lapq_e32a lap 4
        # and every later row on that prep (laps 5-7) was refused 'marker stale'
        grep -rhoE 'WRITE_ONCE\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*,\s*\1\s*\+' \
          --include='*.c' --include='*.h' xfs pal dlm mxfs_clayer 2>/dev/null | sed 's/^WRITE_ONCE//'; } \
        | grep -oE '[A-Za-z_][A-Za-z0-9_]*' | sort -u) \
    <(find xfs pal dlm mxfs_clayer -name '*.c' -exec cat {} + 2>/dev/null | tr '\n' ' ' \
        | grep -oE 'module_param_named\(\s*[a-z0-9_]+\s*,\s*[A-Za-z0-9_]+|module_param_cb\(\s*[a-z0-9_]+\s*,\s*&[A-Za-z0-9_]+\s*,\s*&[A-Za-z0-9_]+|module_param\(\s*[A-Za-z0-9_]+' \
        | sed -E 's/module_param_named\(\s*([a-z0-9_]+)\s*,\s*([A-Za-z0-9_]+)/\1 \2/;
                  s/module_param_cb\(\s*([a-z0-9_]+)\s*,\s*&[A-Za-z0-9_]+\s*,\s*&([A-Za-z0-9_]+)/\1 \2/;
                  s/module_param\(\s*([A-Za-z0-9_]+)/\1 \1/') | sort -u | tr '\n' ' ')"
# and one declared on the module's counter ops (module_param_cb ...
# &mxfs_dbg_atomic_param_ops / &mxfs_pal_atomic_param_ops), whatever bumps it
# (some through a helper taking its address); a dbg_* one is an armed count, a knob
MARKER_COUNTERS="$MARKER_COUNTERS$(cd "$REPO" 2>/dev/null && find xfs pal dlm mxfs_clayer -name '*.c' -exec cat {} + 2>/dev/null \
    | tr '\n' ' ' | grep -oE 'module_param_cb\(\s*[a-z0-9_]+\s*,\s*&mxfs_(dbg|pal)_atomic_param_ops' \
    | sed -E 's/module_param_cb\(\s*([a-z0-9_]+).*/\1/' | grep -v '^dbg_' | sort -u | tr '\n' ' ')"
# and one whose module_param_cb ops' .set never reads the value written (a write
# zeroes a formatted counter set, or triggers a dump), so no row can leave a
# setting in it: estale_out read 'open=0/0 reval_marks=0' at prep and
# 'open=1/0 reval_marks=3' after a row met an -ESTALE, and lapq_drc32i laps 6-18
# were all refused 'marker stale'.  The rule is tools/marker_param_statistics.py's;
# MXFS_MARKER_STATS=0 leaves it out (the control).
[ "${MXFS_MARKER_STATS:-1}" = 0 ] \
    || MARKER_COUNTERS="$MARKER_COUNTERS$(python3 "$REPO/tools/marker_param_statistics.py" "$REPO" 2>/dev/null | tr '\n' ' ')"
marker_params_knobs() {  # stdin: name=value lines and ssh noise -> the knobs' lines only
    local line
    while IFS= read -r line; do
        [[ "$line" =~ ^([a-z0-9_]+)= ]] || continue
        [[ "$MARKER_COUNTERS" == *" ${BASH_REMATCH[1]} "* ]] && continue
        line="${line%"${line##*[! ]}"}"   # the folded newline's trailing space
        # watch_ino arms only above 1 (xfs/libxfs/xfs_da_btree.c, pal/linux/xfs_buf.c
        # 'mxfs_watch_ino > 1'); every row's finish() leaves the sentinel 1
        # (tests/suite/lib.sh), a fresh load 0: both are off
        [ "$line" = "watch_ino=1" ] && line="watch_ino=0"
        printf '%s\n' "$line"
    done
}
# A marker match is a claim about LIVE cluster state, so verify it live: the
# marker file survives reboots, other campaigns' module reloads, and rig
# switches (MXFS_NODE_LIST), all of which invalidate the prep silently.
# (2026-07-25: a physrig-session marker matched a VM-fleet invocation and 5
# tests were recorded PASS against a stale build — hence this check.)
marker_live_ok() {
    [ "$CFG_BASELINE" = 1 ] && return 0
    local cn live out want got
    for cn in "${NODES[@]}"; do
        # A row killed at its budget never reaches finish(), which is what puts
        # watch_ino back to the sentinel 1 (tests/suite/lib.sh); the round's
        # armed directory number stays, and every later run on the prep was
        # refused as stale (lapq_drm1 line 13: test2 'watch_ino=132' after its
        # dir_reuse_coherency rank ended rc=124).  watch_ino arms the storm-dir
        # probes (and their platter reads) on one inode for one row; no row
        # wants another row's arm, so put the sentinel back here, as finish()
        # would have.
        out=$(ssh_node "$cn" "[ -w /sys/module/mxfs/parameters/watch_ino ] && echo 1 > /sys/module/mxfs/parameters/watch_ino 2>/dev/null; cat /sys/module/mxfs/srcversion 2>/dev/null; mountpoint -q /mnt/shared && echo MOUNTED; echo '--PARAMS--'; $MARKER_PARAMS_CMD")
        live=$(printf '%s\n' "$out" | sed '/^--PARAMS--$/,$d' | tr '\n' ' ')
        live=$(echo $live)   # squeeze/trim whitespace (ssh banner filtering can pad)
        case "$live" in
            "$WANT_SRCVER MOUNTED"*) ;;
            *) echo "    marker stale: $cn live='$live' want='$WANT_SRCVER MOUNTED'"; return 1 ;;
        esac
        # MXFS_MARKER_PARAMS=0 matches on srcversion and mount alone (control)
        [ "${MXFS_MARKER_PARAMS:-1}" = 0 ] && continue
        # the recorded side through the same filter: a marker written before a
        # statistic was recognised as one still lists it (lapq_drm1 line 7:
        # 'prepped: inactive_stack_min=2147483647' against a live side that no
        # longer carries it)
        want=$(jq -r --arg n "$cn" '.params[$n] // "<none recorded>"' "$MARKER" 2>/dev/null)
        [ "$want" = "<none recorded>" ] || want=$(printf '%s\n' "$want" | marker_params_knobs)
        got=$(printf '%s\n' "$out" | sed '1,/^--PARAMS--$/d' | marker_params_knobs)
        if [ "$got" != "$want" ]; then
            echo "    marker stale: $cn runs module parameters other than those prepped:"
            diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") | grep '^[<>]' | head -12 | sed 's/^</      prepped:/; s/^>/      live:   /'
            return 1
        fi
    done
    return 0
}
marker_matches() {
    [ "$MK_NODES" = "$N" ] && [ "$MK_CONFIG" = "$CONFIG" ] && [ "$MK_SRCVER" = "$WANT_SRCVER" ] \
        && [ "$MK_NODELIST" = "$(IFS=,; echo "${NODES[*]}")" ] \
        && [ "$MK_MODARGS" = "$(run_prep_modargs)" ] && marker_live_ok
}
BROKER="${MXFS_COORD_BROKER:-192.168.120.1}"
# Per-test wall budget for coordinated launches (a timeout IS a FAIL).
# coord_barrier waits up to COORD_TIMEOUT (120s); give the launch headroom.
COORD_TIMEOUT="${COORD_TIMEOUT:-120}"
TEST_TIMEOUT="${TEST_TIMEOUT:-300}"

# Node set: defaults to the project's own test1..testN fleet, but can be
# pointed at arbitrary hosts (e.g. a Proxmox pair, or any other cluster not
# using the test1..testN naming/DNS convention) via MXFS_NODE_LIST -- a
# space- or comma-separated list of hostnames/IPs, exactly $N entries.
if [ -n "${MXFS_NODE_LIST:-}" ]; then
    mapfile -t NODES < <(echo "$MXFS_NODE_LIST" | tr ',' ' ' | tr -s ' ' '\n' | sed '/^$/d')
    [ "${#NODES[@]}" -eq "$N" ] || {
        echo "ERROR: MXFS_NODE_LIST has ${#NODES[@]} entries, N=$N requires exactly $N"
        exit 2
    }
else
    mapfile -t NODES < <(seq 1 "$N" | sed 's/^/test/')
fi
NODE1="${NODES[0]}"
# The stamp alone is one second wide, and group runs start side by side: the
# group keeps two runs' coordination topics and evidence directories apart.
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)${GROUP:+-$GROUP}"
# The kernel-log line that marks the current row's start (mark_row_start).
ROW_MARK=""

[ -s "$CRIT" ] || { echo "ERROR: $CRIT missing — the board is data/criteria.json, managed by tools/criteria.py"; exit 1; }
[ -x "$CRITPY" ] || { echo "ERROR: $CRITPY missing or not executable — nothing can record a result"; exit 1; }
command -v jq >/dev/null || { echo "ERROR: jq required"; exit 1; }

# sess3 (ccloop 46efd8b6): EXCLUSIVE run lock.  Stale ccloop sessions survive
# the relay and keep launching run.sh from their afterlife — a rival instance
# power-cycles "extra" nodes / re-preps the shared LUN MID-RUN and fabricates
# failures (membership splits, mass reboots, EIO-dead mounts).  Two run.sh
# instances must NEVER overlap: fail fast and name the holder so the operator
# kills it (see memory infra-ccloop-leaves-stale-sessions-alive-KILL-AT-START).
RUNLOCK=/tmp/mxfs_run.lock
# sess41: run.sh leaks ~5GB of /tmp/run_* artifacts per criterion invocation;
# two days of boards filled the 1.8T root fs to 100% (ENOSPC mid-board,
# session 23).  Prune anything older than 6h before taking the lock.
[ -x "$(dirname "$0")/tests/host_tmp_clean.sh" ] && \
    "$(dirname "$0")/tests/host_tmp_clean.sh" 6 >/dev/null 2>&1 || true
# coord=host re-entrancy (sess413): a host-orchestrated criterion (run_host ->
# tests/death/*.sh -> tck -> prep) legitimately invokes run.sh from INSIDE the
# run that holds the lock.  The lock-taking run exports MXFS_RUNLOCK_OWNER=$$;
# a child invocation that finds that exact pid still alive as run.sh skips the
# lock — its ancestor holds it for the same logical run.  A stale/dead owner
# pid falls through to the normal lock path.
. "$REPO/tests/lib/runlock.sh"
. "$REPO/tests/lib/fuser_guard.sh"
. "$REPO/tests/lib/guest_start.sh"
# A batch lap's bound counts everything this run does before its prep, and three
# laps spent ~95 s there with nothing logged about where
# (D-BATCH-LAP-BOUND-SPENDS-95S-BEFORE-PREP-UNLOGGED-IN-POOL-LOCK-OR-PREFLIGHT):
# each step up to the prep prints the time since this run started.
prep_wall() { echo "--- pre-prep: $1 at +${SECONDS} s ($(date -u +%T)) ---"; }
# Most of it was waiting on locks other lanes held (the pool, a power-up), which
# is not the lap's own work: each such wait is written to MXFS_LAP_WAIT_FILE,
# when the batch lap bounding this run set it, and tools/batch_lap.py extends the
# lap's bound by the time spent in them ('begin <pid> <epoch> <cap s> <what>',
# 'end <pid> <epoch>'; an unended wait counts at most its cap).
lap_wait() {  # begin <cap s> <what> | end
    [ -n "${MXFS_LAP_WAIT_FILE:-}" ] || return 0
    if [ "$1" = begin ]; then echo "begin $$ $(date +%s.%N) $2 $3" >> "$MXFS_LAP_WAIT_FILE"
    else echo "end $$ $(date +%s.%N)" >> "$MXFS_LAP_WAIT_FILE"; fi
}
if [ -n "${MXFS_RUNLOCK_OWNER:-}" ] && [ "$MXFS_RUNLOCK_OWNER" != "$$" ] \
   && [ "$(cat "/proc/$MXFS_RUNLOCK_OWNER/comm" 2>/dev/null)" = "run.sh" ]; then
    echo "--- run lock: re-entrant invocation under run.sh pid $MXFS_RUNLOCK_OWNER (host criterion) ---"
elif [ -n "$GROUP" ]; then
    # A group run shares the rig with other group runs and owns its nodes and
    # its configuration outright.  No orphan reaping here: a refusal names the
    # holder, and a leftover of a dead group run is the operator's to kill.
    what="run.sh $CONFIG --group $GROUP run_id=$RUN_ID"
    runlock_take "$RUNLOCK" shared "$what" || {
        echo "ERROR: a whole-rig run holds $RUNLOCK — refusing to run beside it: $(runlock_holder "$RUNLOCK")"
        exit 3
    }
    if [ -n "$POOL_HELD_BY" ]; then
        # The pool take holds each node's lock already (this run's own, or the
        # queue's that handed the nodes over): taking it again here would wait
        # on itself.  Each lock must be held, and by that holder.
        for v in "${NODES[@]}"; do
            h=$(head -1 "/tmp/mxfs_node.$v.lock" 2>/dev/null | cut -d' ' -f1)
            if [ "$h" != "$POOL_HELD_BY" ] || flock -n -x "/tmp/mxfs_node.$v.lock" true 2>/dev/null; then
                echo "ERROR: $v's node lock is not held by the pool holder pid $POOL_HELD_BY (it records [${h:-nothing}])"
                exit 3
            fi
        done
    else
        runlock_nodes "$what" "${NODES[@]}" || exit 3
    fi
    runlock_config_run "$CFG_SLUG" "$what" "${ONLY[@]}" || exit 3
    echo "--- run lock: group $GROUP [${NODES[*]}] shares the rig; holds its nodes$([ "${RUNLOCK_CONFIG_HELD:-1}" = 1 ] && echo " and $CONFIG") ---"
    prep_wall "run lock taken"
    export MXFS_RUNLOCK_OWNER=$$
    # The VM pool (tools/vm_pool.sh): the group's VMs are started if they are
    # off, and once this run ends they are shut off unless a run or a driver's
    # hold takes them again within the grace.  An idle guest left up starves
    # the host, and a starved host fails rows for reasons that are not the
    # filesystem's.
    "$REPO/tools/vm_pool.sh" up "${NODES[@]}" \
        || { echo "ERROR: could not start [${NODES[*]}] (tools/vm_pool.sh up)"; exit 3; }
    prep_wall "VMs up"
    # Started from a subshell that exits at once, so the helper is never a
    # child of this shell: it waits for this run to exit, and this run's bare
    # `wait`s (one per parallel step) waited for it in turn, so every run.sh
    # hung at its first one.
    # Under a lap queue (tests/lap_queue.sh, which names itself in
    # MXFS_VMHOLD_PID) the release waits for the queue instead: a lap after
    # this run's prep keeps driving these nodes, and one that holds no VM of
    # its own had them shut off mid-lap once the grace ran out after this run
    # exited (D-LAP-QUEUE-LAP-NODES-SHUT-OFF-MID-LAP-BY-ITS-PREPS-DEFERRED-VM-RELEASE).
    rel_pid=$$ rel_by="this run"
    case ${MXFS_VMHOLD_PID:-} in
        ''|*[!0-9]*) ;;
        *) if [ "$(cat "/proc/$MXFS_VMHOLD_PID/comm" 2>/dev/null)" = lap_queue.sh ]; then
               rel_pid=$MXFS_VMHOLD_PID rel_by="the lap queue"
           fi ;;
    esac
    echo "--- VM release: [${NODES[*]}] after pid $rel_pid ($rel_by) exits, then tools/vm_pool.sh's grace ---"
    ( setsid "$REPO/tools/vm_pool.sh" release --after "$rel_pid" "${NODES[@]}" </dev/null >/dev/null 2>&1 & )
else
exec 9>"$RUNLOCK"
if ! flock -n 9; then
    # Holder triage.  A LIVE competing run.sh => hard fail, never stomp a run
    # in flight.  But children of a KILLED run.sh inherit fd 9 and keep the
    # flock alive from PPID 1 (sshpass/timeout pinned on a dead node) — with
    # no run.sh among the living, reap the orphans and take the lock.
    # (PID 2596127's whole rung burned refusing an orphan-held lock, and the
    # old `fuser | tail -2` truncation hid the true holders behind run.sh's
    # own fuser-pipeline children.)
    # A comparison-benchmark row holds the lock shared for its whole run
    # (bench/cmpbench/cmpbench.sh): it is a live holder, never an orphan.
    live=""
    for p in $(pgrep -x run.sh) $(pgrep -x cmpbench.sh); do
        [ "$p" = "$$" ] && continue
        c=$(ps -o comm= -p "$p" 2>/dev/null); [ -z "$c" ] && continue
        live="$live $p"
    done
    if [ -z "$live" ]; then
        holders=$( exec 9>&-; fuser "$RUNLOCK" 2>/dev/null )
        orphans=""
        for p in $holders; do [ "$p" != "$$" ] && orphans="$orphans $p"; done
        if [ -n "$orphans" ]; then
            echo "WARN: $RUNLOCK held only by orphans of a dead run.sh — reaping:$orphans"
            ps -o pid,ppid,etime,args -p $orphans 2>/dev/null | sed 's/^/    /'
            kill -TERM $orphans 2>/dev/null; sleep 2; kill -KILL $orphans 2>/dev/null; sleep 1
        fi
    fi
    if ! flock -n 9; then
        echo "ERROR: another run.sh holds $RUNLOCK — refusing to stomp its cluster:"
        ( exec 9>&-; fuser -v "$RUNLOCK" 2>&1 ) | sed 's/^/    /'
        echo "  (kill the holder — likely a stale ccloop session's leftover — then retry)"
        exit 3
    fi
fi
echo "$$ $(date -u +%FT%TZ) run.sh $CONFIG ${ONLY[*]:-}" >&9
export MXFS_RUNLOCK_OWNER=$$
prep_wall "run lock taken"
fi

# Borrow this run's LUN, now that the run holds its nodes.  The allocation
# lasts while this run.sh lives and stays bound after it (tools/lun_pool.sh),
# so the next run on the same nodes finds its cluster where it left it.  A
# run.sh started inside this one is handed the LUN its ancestor holds.
#
# The LUN size and the log slice count go together: mkfs puts the whole log in
# one AG and caps the AG count at what fits, so a 32-slice log on 20 GiB gives
# 9 AGs while 16 slices give 19 (measured 2026-10-01, with 80 GiB -> 39 and
# 144 GiB -> 71 AGs at 32 slices).  Each node wants a home AG of its own, and
# twice that for headroom, so: 2N slices on 20 GiB up to 8 nodes, 32 slices on
# 80 GiB up to 16, on 144 GiB beyond.  2N slices also leave a spare slot per
# node, which a test that re-admits a node after a quarantine needs.
if [ "$USE_POOL" = 1 ]; then
    if [ "$N" -le 8 ]; then POOL_SIZE=20G; POOL_SLICES=$(( 2 * N ))
    elif [ "$N" -le 16 ]; then POOL_SIZE=80G; POOL_SLICES=32
    else POOL_SIZE=144G; POOL_SLICES=32; fi
    [ "$POOL_SLICES" -ge 2 ] || POOL_SLICES=2
    : "${MXFS_LOG_SLICES:=$POOL_SLICES}"
    export MXFS_LOG_SLICES
    if [ "$MXFS_RUNLOCK_OWNER" != "$$" ]; then
        POOL_LINE=$("$REPO/tools/lun_pool.sh" lookup --owner "$MXFS_RUNLOCK_OWNER") \
            || { echo "ERROR: run.sh $MXFS_RUNLOCK_OWNER holds no pool LUN for this nested run to use"; exit 1; }
    else
        POOL_PATHS=1; [ "$CFG_RIG_MODE" = mpath ] && POOL_PATHS=2; [ "$CFG_RIG_MODE" = pass ] && POOL_PATHS=pass
        # The large LUNs (80G, 144G) exist once each at one block size, and /mxfs
        # has no room for a second set (lun12 80G and lun15 144G were 512-byte; a
        # 4096-byte 16- or 32-node run found none and could not start): above 8
        # nodes the run lets the pool re-register a FREE large LUN of the other
        # block size at the one it asks for (tools/lun_pool.sh alloc --reblock).
        # The 8-and-under lanes have 20G LUNs at both sizes and never re-block.
        # MXFS_POOL_REBLOCK=0: never, as before (the control); =1: at any node
        # count.  MXFS_POOL_SIZE overrides the size asked for (with
        # LUN_POOL_ONLY=<id>, read by tools/lun_pool.sh, it puts a small run on one
        # named large LUN: the re-block's own proof).
        POOL_SIZE=${MXFS_POOL_SIZE:-$POOL_SIZE}
        POOL_REBLOCK=()
        case "${MXFS_POOL_REBLOCK:-auto}" in
            0) ;;
            1) POOL_REBLOCK=(--reblock) ;;
            *) [ "$N" -gt 8 ] && POOL_REBLOCK=(--reblock) ;;
        esac
        POOL_LINE=$("$REPO/tools/lun_pool.sh" alloc --owner $$ --size "$POOL_SIZE" --paths "$POOL_PATHS" \
                    --block-size "$CFG_BLOCK_SIZE" "${POOL_REBLOCK[@]}" \
                    --what "run.sh $CONFIG${GROUP:+ --group $GROUP} run_id=$RUN_ID" "${NODES[@]}") \
            || { echo "ERROR: no pool LUN of $CFG_BLOCK_SIZE-byte blocks for [${NODES[*]}] (tools/lun_pool.sh status)"; exit 1; }
    fi
    prep_wall "pool LUN held"
    pool_field() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<<"$POOL_LINE"; }
    DEV=$(pool_field dev)
    RIG_TGT=$(pool_field target)
    # Every harness that checks a device's identity (tests/lib/rig.sh) checks
    # it against these: the WWID the nodes read through the LUN at bind time,
    # and the host image behind it, accepted only once its fsid matches.
    MXFS_LUN_WWID=$(pool_field wwid)
    MXFS_HOST_IMAGE_PATH=$(pool_field img)
    MXFS_POOL_LUN=$(pool_field id)
    [ -n "$DEV" ] && [ -n "$MXFS_LUN_WWID" ] || { echo "ERROR: unusable pool allocation: $POOL_LINE"; exit 1; }
    export MXFS_LUN_WWID MXFS_HOST_IMAGE_PATH MXFS_POOL_LUN
    echo "--- pool: lun$MXFS_POOL_LUN ($POOL_SIZE class, $CFG_BLOCK_SIZE-byte blocks, $MXFS_LOG_SLICES log slices) for [${NODES[*]}] dev=$DEV wwid=$MXFS_LUN_WWID ---"
fi

# The REMOTE command's exit status must survive.  As a bare pipeline this
# returned grep's status instead (no pipefail here), so any check whose remote
# command is silent by design -- `mount | grep -q ...` at the two readiness
# gates below -- resolved on whether ssh printed a login banner rather than on
# what the remote actually did: test1's /etc/issue.net carries blank lines that
# outlive the filter (grep -v emits them => always 0, gate inert), Proxmox has
# no banner (nothing survives => always 1, gate always fails).  PIPESTATUS[0]
# keeps the filter streaming (line 828 pipes a multi-MB base64 tar through
# here, so buffering the output in a variable is not an option).
ssh_node() {
    local rc
    "$SSH" "$1" "$PASS" "$2" 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'
    rc=${PIPESTATUS[0]}
    return "$rc"
}

# mpath_paths <node> [<device>]: how many paths multipathd reports active and
# ready under <device> on that node; without <device>, under whatever the
# node's mxfs mount at $MNT sits on.  0 when the device is not a multipath map
# or the node did not answer: a board on the mpath attachment that ran on one
# path, or on a plain disk, measured the direct attachment under another name.
mpath_paths() {
    local q
    if [ -n "${2:-}" ]; then q="d=$2"
    else q="d=\$(awk '\$2==\"$MNT\" && \$3==\"mxfs\"{print \$1}' /proc/mounts | head -1)"; fi
    ssh_node "$1" "$q; echo PATHS=\$(multipath -ll \"\$d\" 2>/dev/null | grep -cE 'active ready running')" 2>/dev/null \
        | sed -n 's/^PATHS=\([0-9][0-9]*\).*/\1/p' | tail -1
}

# sess11 (ccloop c7ee71c6): foreign-kernel fleets (physrig: 6.17.2-1-pve vs
# clyde's 6.8 repo build) — the artifact under test is the NODE-INSTALLED
# module, so the marker identity must be its srcversion, not the repo .ko's
# (same doctrine as prep_cluster's build-ref resolution at ~line 540; without
# this the marker written after a physrig prep never matches marker_live_ok
# and every row invocation demands a re-prep).
# sess567: A NON-EMPTY ANSWER FROM ssh IS NOT A VALID ANSWER.
#
# A node that is still coming up answers EVERY ssh command with pam's banner,
# "System is booting up. Unprivileged users are not permitted to log in yet...".
# That string is non-empty, so a bare -n test accepts it — and here it is
# accepted as the cluster's IDENTITY and written into the marker.  Measured:
# prep then reports success and prints the correct build on its own line, while
# the marker holds the banner, after which every row refuses with
#   ERROR: cluster is prepped for 2/net/mesh/direct (srcver="Systemisbootingup...")
# and prints no verdict at all — which reads like a broken harness rather than
# a stale marker.  Both fields are shape-checked before they are believed: a
# srcversion is hex, and a kernel release is not a sentence.
srcver_valid() {  # a srcversion is hex and long enough to be one
    case "${1:-}" in ''|*[!0-9A-Fa-f]*) return 1 ;; esac
    [ "${#1}" -ge 8 ]
}
krel_valid() {    # a kernel release starts with a digit and carries a dot
    case "${1:-}" in ''|[!0-9]*) return 1 ;; *.*) return 0 ;; *) return 1 ;; esac
}
if [ "$CFG_BASELINE" != 1 ]; then
    _repo_vermagic=$(modinfo "$MXFS_KO" 2>/dev/null | awk '/^vermagic:/{print $2}')
    _node_krel=$(ssh_node "$NODE1" "uname -r" 2>/dev/null | tr -d '\r\n ')
    if ! krel_valid "$_node_krel" && [ -n "$_node_krel" ]; then
        echo "--- WARNING: $NODE1 answered 'uname -r' with something that is not a kernel release" \
             "(${_node_krel:0:60}) — it is probably still booting; NOT deriving cluster identity from it ---"
        _node_krel=""
    fi
    if krel_valid "$_node_krel" && [ -n "$_repo_vermagic" ] && [ "$_repo_vermagic" != "$_node_krel" ]; then
        _node_srcv=$(ssh_node "$NODE1" "modinfo -F srcversion mxfs 2>/dev/null" 2>/dev/null | tr -d '\r\n ')
        if ! srcver_valid "$_node_srcv" && [ -n "$_node_srcv" ]; then
            echo "--- WARNING: $NODE1 answered with a non-srcversion (${_node_srcv:0:60}) — ignoring ---"
            _node_srcv=""
        fi
        if srcver_valid "$_node_srcv"; then
            WANT_SRCVER="$_node_srcv"
            echo "--- foreign-kernel fleet: build ref = node-installed mxfs $WANT_SRCVER (repo ko is $_repo_vermagic, nodes run $_node_krel) ---"
        fi
    fi
fi

# The nodes run the tree's own tools over /src: mkfs_mxfs and chk_mxfs in
# prep and in the tests, fsx in the suite.  Linked against a newer glibc than
# the node has, they do not start ("version `GLIBC_2.38' not found": clyde's
# build on AlmaLinux 9), and the run used to discover it only at mkfs, after
# the LUN was bound and the module loaded.  Whether they start on the first
# node is asked directly, before any prep: a node with a newer glibc runs a
# clyde build fine (the PVE pair does), so comparing distributions would
# refuse a working fleet.  tools/.built_for, written by
# scripts/platform_build.sh, says what the tree was last built on.
if [ "$CFG_BASELINE" != 1 ]; then
    _node_repo="/src/$(basename "$REPO")"
    # A rig node has no fstab entry for clyde's /src: one restarted by a
    # lap (virsh destroy/start) came back without the tree, and this probe
    # read that as tools built for the wrong platform.  Mount it first, as
    # scripts/vm_cycle.sh and scripts/mpath_up.sh do.
    _tools_probe=$(ssh_node "$NODE1" "case $_node_repo in /src/*) mountpoint -q /src || { mkdir -p /src; timeout 60 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; } ;; esac
        [ -d $_node_repo/tools ] || echo \"TOOL_MISSING tree: $_node_repo/tools is not there; /src is [\$(findmnt -n -o SOURCE,FSTYPE /src 2>&1)]\"
        for b in $NODE_TOOLS/mkfs_mxfs $NODE_TOOLS/chk_mxfs $_node_repo/tests/suite/tools/fsx; do
            [ -x \$b ] || { echo \"TOOL_MISSING \$b\"; continue; }
            e=\$(\$b -h 2>&1 >/dev/null | grep -m1 -E 'GLIBC_|error while loading shared libraries|cannot execute')
            [ -z \"\$e\" ] || echo \"TOOL_NOSTART \$b: \$e\"
        done; echo TOOLS_PROBED" 2>/dev/null)
    if ! grep -q '^TOOLS_PROBED' <<<"$_tools_probe"; then
        echo "ERROR: could not ask $NODE1 whether the tree's tools start on it (no answer over ssh)"
        exit 1
    fi
    if grep -qE '^TOOL_(MISSING|NOSTART)' <<<"$_tools_probe"; then
        echo "ERROR: the tree's node-side tools do not run on $NODE1:"
        grep -E '^TOOL_(MISSING|NOSTART)' <<<"$_tools_probe" | sed 's/^/    /'
        echo "    tree built for: $(cat "$REPO/tools/.built_for" 2>/dev/null || echo 'unknown (no tools/.built_for)')"
        echo "    rebuild the module and tools on this platform's first node: scripts/platform_build.sh $NODE1"
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# WHAT THIS RUN IS, as the board records it with every result
# (docs/release-process.md).
#
# A result that names no build cannot be graded against any release, so a run
# that cannot say which module it measures does not start.  The prep checks
# every node's loaded /sys/module/mxfs/srcversion against WANT_SRCVER, and a
# filtered run re-checks it live (marker_live_ok), so the build each result
# carries is the one the nodes ran.
if [ "$CFG_BASELINE" != 1 ] && ! srcver_valid "${WANT_SRCVER:-}"; then
    echo "ERROR: no module build to record results against (WANT_SRCVER='${WANT_SRCVER:-}')."
    echo "  Build the module (make modules) or name the nodes' build with MXFS_WANT_SRCVER."
    exit 1
fi
# The build this run deployed, fixed here at its start, for the rows' own build checks: a row
# that re-read the tree's mxfs.ko instead met another worker's rebuild between the prep and
# the row, and crash_audit's death oracle refused a lane whose members ran exactly what this
# run's prep gave them (D-CRASH-AUDIT-ORACLE-REFUSES-A-LANE-PREPPED-ON-ANOTHER-BUILD-THAN-THE-TREE).
export MXFS_DEPLOYED_SRCVER="${WANT_SRCVER:-}"
PREV_ROW=""
RECORD_EVIDENCE=""
RECORD_SEED=""

# ---------------------------------------------------------------------------
# Record one test's aggregated result into the board under "<N>/<dlm>".
# elapsed/budget are seconds (integers; "" if not timed, e.g. SKIP markers).
# A timeout IS a test failure, even with zero correctness
# errors. If the functional result was PASS but elapsed exceeded budget, this
# overrides status to FAIL here — the harness-level time gate, independent of
# whatever set_script_timeout/hard-kill already did.
#
# RULE0_CALIBRATE=1 (env, set by the caller): this is a MEASUREMENT run to
# establish a budget that doesn't exist yet -- there is nothing to enforce, so
# skip the override entirely (see the matching tt inflation in run_coord/
# run_none) and tag the record so it reads as unenforced calibration data, not
# a real pass.
# ---------------------------------------------------------------------------
record() {  # name status measured reason [elapsed] [budget] [outcome]
    local name="$1" status="$2" measured="$3" reason="$4" elapsed="${5:-}" budget="${6:-}" outcome="${7:-}"
    #: The budget passed in here is the SCALED one for this node count, which criteria.py cannot
    #: derive on its own, so the scaled comparison stays here.  criteria.py checks the criterion's
    #: own budget as well; with every budget_scale currently `flat` the two numbers are the same,
    #: and it can only ever be the stricter of the two, never the more permissive.
    if [ "${RULE0_CALIBRATE:-0}" != 1 ] && [ "$status" = PASS ] \
       && [ -n "$elapsed" ] && [ -n "$budget" ] \
       && [ "$elapsed" -gt "$budget" ] 2>/dev/null; then
        status=FAIL
        reason="budget exceeded: elapsed=${elapsed}s > budget=${budget}s (functional checks passed)${reason:+; }$reason"
    fi
    # the dispatch loop's re-form after a failed row reads these (see REFORMAT_TESTS)
    LAST_RECORD_NAME="$name"; LAST_RECORD_STATUS="$status"
    # sess23 (ccloop c7ee71c6) — KEEP A FLAKE HISTORY.
    #
    # A cell used to hold ONLY its latest result, so an intermittent criterion
    # went green the moment a run got lucky and the previous failure vanished.
    # Measured this session: `dirent_durability` FAILED once with
    # durable_loss=3 and then PASSed 18 consecutive times — and the board
    # showed nothing but the last PASS. For the critical defects that reproduce
    # ~1 run in 10, that makes a green cell meaningless and an A/B arm
    # worthless.
    #
    # So each write PUSHES the outgoing verdict onto a bounded per-cell history
    # (last 10, newest first). tools/criteria.py annotates any green cell whose history
    # contains a recent FAIL, so "PASS, but 1 of the last 12 runs FAILED" is
    # visible instead of hidden. This is recorded for EVERY criterion, not just
    # the known-flaky ones — the point is to discover which ones are flaky.
    #
    # sess43: the history entry MUST carry `reason` too.  The node-side
    # finish() names every failing check in reason= (FAILED[] descriptions),
    # and the aggregator records it on the live cell — but the history push
    # dropped it, so the moment the next run overwrote the cell the evidence
    # was gone.  That single omission is why D-DIR-REUSE-COHERENCY sat
    # "UNROOTED: which check failed is not yet captured" and why the Aug-1
    # 23:32 cache_coherency/zsl failures could not be attributed from the
    # record: the answer had been written down and then discarded.
    # A lap that could not measure ends `RESULT: ABORT` (tests/lib/rig.sh).  The
    # board has no ABORT, so criteria.py refused the write, the row's marker
    # outlived it, and finalize recorded "run died while this test was
    # executing" — the abort's own reason (which capture, which stage) gone.
    # ABORTED is the board's result-unknown state; the reason says the lap,
    # not the run, ended it.
    if [ "$status" = ABORT ]; then
        status=ABORTED
        reason="the test ABORTed: it could not measure, a harness gap and not a verdict on the filesystem${reason:+; }$reason"
    fi
    local args=(update "$name" --at "$CONFIG" -s "$status" -m "$measured" --run-id "$RUN_ID")
    [ -n "$reason" ]  && args+=(--reason "$reason")
    [ -n "$elapsed" ] && args+=(-e "$elapsed")
    [ -n "$budget" ]  && args+=(--applied-budget "$budget")
    # a row that takes a random seed reports it as seed=<n>, so the run can be repeated
    [ -z "$RECORD_SEED" ] && RECORD_SEED=$(sed -n 's/.*\bseed=\([0-9][0-9]*\).*/\1/p' <<<"$measured" | head -1)
    [ -n "$outcome" ] && args+=(--outcome "$outcome")
    [ "${RULE0_CALIBRATE:-0}" = 1 ] && args+=(--calibrate)
    [ -n "${WANT_SRCVER:-}" ] && args+=(--build "$WANT_SRCVER")
    [ -n "$VARIANT" ] && args+=(--variant "$VARIANT")
    [ -n "$RECORD_EVIDENCE" ] && args+=(--evidence "$RECORD_EVIDENCE")
    [ -n "$RECORD_SEED" ] && args+=(--seed "$RECORD_SEED")
    RECORD_EVIDENCE=""; RECORD_SEED=""
    # A result that cannot be recorded is lost, and a lost FAIL reads as nothing
    # having happened: the run stops here, loudly, and its exit trap turns the
    # rows it did not reach into NOT RUN.
    "$CRITPY" "${args[@]}" >/dev/null || {
        echo "=== run.sh ABORTED: tools/criteria.py could not record $name at $CONFIG (its error is above) ===" >&2
        exit 5
    }
}

# PRE-ASSERT, split by what it finds.  A node whose mount is gone measured
# nothing: the row is INCOMPLETE, an incident until a reviewed disposition says
# why.  A node whose mount is there but cannot be read within 10 s, or that does
# not answer at all, is the filesystem failing: a stability FAIL, named against
# the row that ran before it.  (Until 2026-10-21 both were recorded as one
# "pre-assert" FAIL that the board excluded as rig noise.)
PA_GONE=""; PA_STUCK=""
preassert_probe() {  # <node>... -> sets PA_GONE and PA_STUCK
    local fstype=mxfs; [ "$CFG_BASELINE" = 1 ] && fstype=xfs
    local d n pids=() p
    PA_GONE=""; PA_STUCK=""
    d=$(mktemp -d)
    for n in "$@"; do
        ( timeout 15 "$SSH" "$n" "$PASS" \
            "if ! mountpoint -q '$MNT' || ! mount | grep -q ' on $MNT type $fstype '; then echo PA_NOTMOUNTED; elif timeout 10 ls '$MNT'/. >/dev/null 2>&1; then echo PA_OK; else echo PA_UNREADABLE; fi" \
            > "$d/$n" 2>/dev/null ) &
        pids+=($!)
    done
    # each probe by its pid: a bare `wait` would also wait on the run's other
    # background helpers, which do not end with the probe.
    for p in "${pids[@]}"; do wait "$p"; done
    for n in "$@"; do
        case "$(grep -ao 'PA_[A-Z]*' "$d/$n" 2>/dev/null | tail -1)" in
            PA_OK) ;;
            PA_NOTMOUNTED) PA_GONE="$PA_GONE $n" ;;
            *) PA_STUCK="$PA_STUCK $n" ;;
        esac
    done
    rm -rf "$d"
}
preassert_record() {  # <name> <budget> -> 1 (and records) when the probe found a problem
    local fstype=mxfs; [ "$CFG_BASELINE" = 1 ] && fstype=xfs
    if [ -n "$PA_STUCK" ]; then
        record "$1" FAIL "pre-assert" \
            "PRE-ASSERT: $fstype is mounted but could not be read within 10 s, or the node did not answer, on$PA_STUCK${PA_GONE:+ (not mounted on$PA_GONE)}, after ${PREV_ROW:-cluster prep}: a stability failure" \
            0 "$2" FAIL
        echo "  FAIL  $1  (pre-assert: $fstype unreadable or node silent on$PA_STUCK)"
        return 1
    fi
    if [ -n "$PA_GONE" ]; then
        record "$1" FAIL "pre-assert" \
            "PRE-ASSERT: $fstype not mounted on$PA_GONE after ${PREV_ROW:-cluster prep}: the cluster was not formed for this row, so it measured nothing; an incident until a reviewed disposition says why" \
            0 "$2" INCOMPLETE
        echo "  FAIL  $1  (pre-assert: $fstype not mounted on$PA_GONE)"
        return 1
    fi
    return 0
}


# ---------------------------------------------------------------------------
# sess23 (ccloop c7ee71c6) — RECONVERGENCE GATE BETWEEN CRITERIA.
#
# `crash_consistency` deliberately `virsh destroy`s a node.  It used to RETURN
# as soon as its own checks passed, while the killed node was still rejoining.
# Two separate falsehoods followed:
#   1. its own verdict read FAIL nodes_pass=9/16 with checks=354 passed=354
#      failed=0 — i.e. every check it ran passed, but peers that had not
#      rejoined yet were scored as failing nodes; and
#   2. every criterion ordered after it inherited the same half-formed cluster
#      (kernel_health FAIL 15/16 with hits=0 kinds=[] — it detected nothing,
#      one node just never reported).
# Three untrustworthy cells per sweep, none of them a real fault.
#
# Per a design consult: the destructive criterion OWNS its postcondition —
# it may not be recorded PASS until the cluster has reconverged — and the
# driver ALSO gates the next criterion, as defence against any test leaving
# the cluster unhealthy.  Waiting cannot mask a genuine failure to rejoin,
# because failing to reconverge inside the deadline IS the red assertion: we
# overwrite the destructive test's own result with FAIL, and mark everything
# after it BLOCKED rather than running it against a broken cluster.
DESTRUCTIVE_TESTS=" crash_consistency fence_during_write fault_netpartition "
# Rows that format the shared device: mkfs_timing unmounts the volume and makes a new one, and leaves it so.  Every
# row after it then met no cluster and failed its pre-assert ('mxfs not mounted': lapq_lad1 line 11 at
# 1/net/mesh/mpath, lapq_ladp1 line 5 at 1/net/mesh/pass, 2026-11-09).  The cluster is formed again after such a row,
# outside its budget, as the run's own prep formed it.  single_node_paired formats the shared device too (mkfs.xfs then
# mkfs_mxfs, tests/tooling/single_node_paired.sh) and leaves it on a volume of its own making, not the prep's, so it is
# re-formed after as well.  dkms_install (a DKMS build/install/remove; it neither unmounts nor formats) and
# online_resize (a scratch device of its own; the shared volume stays mounted) do not touch the volume when they pass;
# when they FAIL and leave it unmounted, the failed-row re-form in the dispatch loop forms it again.
REFORMAT_TESTS=" mkfs_timing single_node_paired "

# sess376 (D-FENCE-RECONVERGE-POSTCONDITION-280S-376): a single boolean at the
# deadline says nothing about WHY.  These two globals carry the member-count
# TRAJECTORY over the whole window and the final per-node view, so a repeat of
# the 2026-08-15 incident names which nodes were missing and whether the count
# was climbing, stuck, or oscillating.  Set on every call; only read on failure.
RECONV_TRAJ=""
RECONV_LAST=""
RECONV_WALL=""
wait_converged() {   # <deadline_seconds> -> 0 converged, 1 did not
    local dl=$(( SECONDS + ${1:-120} )) stable=0 cgd n all
    local t0=$SECONDS nalive
    RECONV_TRAJ=""; RECONV_LAST=""; RECONV_WALL=0
    [ "$N" -gt 1 ] || return 0
    while [ "$SECONDS" -lt "$dl" ]; do
        cgd=$(mktemp -d)
        for n in "${NODES[@]}"; do
            # LIVENESS first, beacon second.  The membership beacon is a dmesg
            # line and dmesg is a RING: on a node that has been up a while it
            # scrolls out, and then "no beacon" is indistinguishable from "not
            # converged".  That is exactly the trap this project has been
            # burned by before (never judge a condition by a bare dmesg grep) —
            # it made a perfectly healthy 16/16-mounted, writable cluster read
            # as RECONVERGENCE FAILED because ONE node's beacon had aged out.
            # So: a node counts as converged when it is mounted AND its
            # filesystem answers, and — only if a beacon is still in the ring —
            # that beacon agrees the cluster is N.  A beacon that DISAGREES is
            # still a hard fail (real split-brain), which is the case that
            # matters; an absent beacon is simply no evidence either way.
            ( ssh_node "$n" "mountpoint -q '$MNT' && ls '$MNT' >/dev/null 2>&1 && { ac=\$(dmesg | awk '/DLM initialized/{m=\"\"} /MXFS-MEMBERSHIP/{m=\$0} END{print m}' | grep -oE 'active_count=[0-9]+' | cut -d= -f2); echo \"ALIVE:\${ac:-none}\"; }" 2>/dev/null | tr -d '\r\n ' > "$cgd/$n" ) &
        done
        wait
        all=1
        local over=0
        for n in "${NODES[@]}"; do
            case "$(cat "$cgd/$n" 2>/dev/null)" in
                "ALIVE:$N"|"ALIVE:none") ;;      # healthy, or no beacon left in the ring
                ALIVE:*)
                    # sess43: a beacon ABOVE N is the normal aftermath of any
                    # fault-injecting test.  A node that dies and rejoins takes
                    # a NEW node_id, and the lease keeps the dead identity for
                    # MXFS_LEASE_TIMEOUT_DEFAULT_MS = 600000 ms (TEN MINUTES,
                    # lease.h:58) — far longer than this gate's window.  The
                    # old code read that as disagreement and BLOCKED every
                    # remaining criterion in the chunk on a fully healthy
                    # cluster (measured at 32/disk/caw/mpath after crash_consistency:
                    # beacon 33, disk table exactly 32 correct members, beacon
                    # back to 32 on schedule).  Defer the verdict to the
                    # authoritative on-disk heartbeat table below; a count
                    # BELOW N is still an immediate fail.
                    local ac; ac=$(cat "$cgd/$n" 2>/dev/null | cut -d: -f2)
                    if [ "${ac:-0}" -gt "$N" ] 2>/dev/null; then over=1; else all=0; fi ;;
                *) all=0 ;;                      # unmounted/unresponsive
            esac
        done
        # sess376: sample the trajectory BEFORE the scratch dir goes away.
        nalive=0; RECONV_LAST=""
        for n in "${NODES[@]}"; do
            local v; v=$(cat "$cgd/$n" 2>/dev/null)
            case "$v" in ALIVE:*) nalive=$((nalive+1)) ;; esac
            case "$v" in
                "ALIVE:$N"|"ALIVE:none") ;;
                *) RECONV_LAST="$RECONV_LAST $n=${v:-nores}" ;;
            esac
        done
        RECONV_TRAJ="$RECONV_TRAJ $(( SECONDS - t0 ))s:${nalive}/${N}"
        rm -rf "$cgd"
        # Only when some beacon over-counts: ask the disk.  Exactly N live
        # heartbeat writers = healthy (the excess is a lease-aging identity);
        # more than N = genuine split-brain and still a hard fail.
        if [ "$all" = 1 ] && [ "$over" = 1 ]; then
            local hbl; hbl=$(bash "$REPO/tests/hb_live_count.sh" "${NODES[0]}" "$DEV" 4 2>/dev/null)
            if [ "$hbl" = "$N" ]; then
                echo "    (beacon over-counts — disk heartbeat table shows exactly $N live members; lease is aging a dead identity, not split-brain)"
            else
                all=0
            fi
        fi
        if [ "$all" = 1 ]; then
            stable=$((stable+1))
            RECONV_WALL=$(( SECONDS - t0 ))
            [ "$stable" -ge 3 ] && return 0
        else
            stable=0
        fi
        sleep 2
    done
    RECONV_WALL=$(( SECONDS - t0 ))
    return 1
}

# Parse one RESULT line's "key=value | key=value" field.
field() { awk -F' \\| ' -v key="$1" \
    '{for(i=1;i<=NF;i++){n=index($i,"=");if(n&&substr($i,1,n-1)==key)print substr($i,n+1)}}'; }

# ---------------------------------------------------------------------------
# Cluster prep for this condition (config layer).
# ---------------------------------------------------------------------------
# Teardown snippet run ON a node: unmount + unload mxfs, print MXFS_CLEAN on
# success or MXFS_STILL_LOADED if the module survives every attempt.  fuser -km
# kills leftover test processes holding the mount (a plain umount then works);
# without the kill a busy mount silently survives and the node keeps running
# the OLD filesystem while the LUN is re-mkfs'd under it (sess5/sess6 2-caw
# formation failure: stale mount passed the readiness check, announced under
# the old FS uuid, and the new cluster never saw it).
#
# `mountpoint -q` is NOT the gate.  It stats the path, so a mount whose root
# inode answers ESTALE — exactly what an AG-quarantined mount leaves behind —
# reports "not a mountpoint" and every unmount below used to be skipped.  The
# module then stayed loaded, the node was declared "unusable after power cycle",
# and two consecutive preps failed on a node whose mount a plain umount would
# have taken (2026-09-09, test2).  Read the mount from /proc/mounts instead,
# which is the kernel's own list and does not touch the filesystem.
TEARDOWN='
    mxfs_mounted() { grep -q " MNTPT " /proc/mounts; }
    for t in 1 2 3 4 5; do
        mxfs_mounted || break
        fuser -km MNTPT 2>/dev/null; sleep 1
        umount MNTPT 2>/dev/null && break
        timeout 20 umount -f MNTPT 2>/dev/null && break
        sleep 1
    done
    mxfs_mounted && umount -l MNTPT 2>/dev/null
    sleep 1
    for t in 1 2 3 4 5; do
        lsmod | grep -q "^mxfs " || break
        rmmod mxfs 2>/dev/null && break
        sleep 2
    done
    dmesg | tail -n 400 | grep -a -E "P-THREAD-(REAP|LIVE-SUM when=exit-end)" | sed -e "s/^\[[^]]*\] *//" -e "s/ — .*//" -e "s/^/UNLOAD_THREADS /" | tail -n 12
    if lsmod | grep -q "^mxfs "; then echo MXFS_STILL_LOADED; else echo MXFS_CLEAN; fi'

# Power-cycle a wedged node (virsh destroy+start) and wait for ssh + the shared
# device to come back.  Recovery of TEST VMs only (never the host).
power_cycle_node() {  # <node>  -> 0 once node is reachable and DEV present
    local n="$1" dl
    # This recovery is libvirt-only: it assumes the node IS a VM in the local
    # test fleet whose domain name equals the node name.  Under MXFS_NODE_LIST
    # the nodes are external (IPs / real hosts) and no such domain exists, so
    # virsh silently no-ops and we would report a "power-cycle" that never
    # happened -- then march on and mount whatever wedged state was already
    # there (seen 2026-07-20 against Proxmox: pve2 had a withdrawn, shut-down
    # FS that never released; prep "recovered" it and the cluster split 2-vs-1).
    # Refuse loudly instead: an external node needs a real operator decision.
    #
    # 0.89.12: ASK THE QUESTION THE COMMENT ABOVE ASKS.  The test used to be
    # "is MXFS_NODE_LIST set", which is the wrong proxy — every 2-node harness
    # in tests/ sets MXFS_NODE_LIST=test1,test2, and those ARE local libvirt
    # domains in this fleet.  So a wedged test1 or test2 was refused recovery
    # with a message saying virsh has no domain for it while `virsh list --all`
    # listed it, and the whole lap was thrown away; that happened twice in one
    # session.  A node IS recoverable here exactly when a libvirt domain of
    # that name exists, which is what `virsh domstate` answers (it succeeds for
    # a shut-off domain and fails for an unknown one).  A real host such as a
    # Proxmox node still gets the loud refusal, because no domain answers for
    # it — and so does a libvirtd that cannot answer inside the bound, because
    # "cannot establish" must fail closed, not fall through to a power cycle.
    if [ -n "${MXFS_NODE_LIST:-}" ] &&
       ! timeout 20 virsh -c qemu:///system domstate "$n" >/dev/null 2>&1; then
        echo "    CANNOT auto-recover $n: no libvirt domain of that name answers"
        echo "    (it is an external host, or libvirtd could not answer in 20s),"
        echo "    so power-cycling is not this harness's call.  Clear it by hand,"
        echo "    then re-run:"
        echo "      umount -f $MNT (or -l); rmmod mxfs   # check 'dmesg | grep P-WITHDRAW'"
        echo "    A shut-down/withdrawn FS holds the module and will NOT release."
        return 1
    fi
    echo "    power-cycling $n (virsh destroy+start)"
    # BOUND EVERY virsh CALL (sess384).  libvirtd deadlocks per-domain when it
    # cannot reap a qemu whose threads are stuck in uninterruptible kernel
    # sleep: `virsh domstate <healthy>` answers instantly while `virsh
    # domstate <stuck>` and `virsh list --all` never return.  Measured on
    # clyde 2026-08-20 (test4, 5 threads wedged in ext4_buffered_write_iter
    # writing the guest SERIAL LOG).  Unbounded, this hangs prep_cluster
    # forever in an unattended loop -- the exact RULE: NEVER RUN A COMMAND THAT CAN TRIGGER A PERMISSION PROMPT / RULE: NEVER WEDGE THE LAB HOST failure shape.
    # A power cycle that cannot be issued must be REPORTED, not waited on.
    timeout 60 virsh -c qemu:///system destroy "$n" >/dev/null 2>&1 \
        || echo "    WARN: virsh destroy $n did not complete in 60s (libvirtd may be stuck on this domain)"
    sleep 2
    guest_start_held "$n" \
        || echo "    WARN: virsh start $n did not complete in 60s"
    dl=$(( SECONDS + 180 ))
    while [ "$SECONDS" -lt "$dl" ]; do
        # A ROOT LOGIN SUCCEEDING IS NOT THE SAME QUESTION AS "THE NODE IS UP".
        # pam_nologin permits root while /run/nologin still exists, so this
        # probe used to pass part-way through the boot -- and every command
        # issued after it came back with pam's banner CONCATENATED onto the real
        # output, which the srcversion shape check then correctly rejected.  The
        # visible result was a power cycle followed immediately by
        # "PREP FAIL: bad nodes: <n>(no usable srcversion -- still booting?)",
        # throwing the whole lap away; measured three times in one session.
        # Ask the question the wait is actually asking.
        if timeout 8 "$SSH" "$n" "$PASS" "test -e /run/nologin || echo SSH_UP" 2>/dev/null | grep -q SSH_UP; then
            # sess1 (ccloop 26c41354): a rebooted VM loses /src (NFS is
            # deliberately NOT an fstab automount) and its boot self-heal often
            # re-logs only ONE iSCSI portal, so /dev/mapper/mpatha never
            # assembles.  Without this, prep dies later with "prep_fs.sh /
            # prep_node.sh: No such file" or this DEV wait times out.  Restore
            # /src + the ATTACHMENT's device path before waiting for $DEV:
            # mpath needs both portals + multipath assembly; direct needs a
            # clean single-portal login (logout+delete stale records first —
            # leftover mpath-era .2 records would otherwise create a second
            # path and multipathd would swallow the raw sdX); pass and the
            # xfs baseline are XML-wired and appear at boot on their own.
            # Keyed on the attachment, not the DLM: both DLMs reach the direct
            # LUN the same way.
            local restore_iscsi=''
            # A pool run's node logs back into its LUN's target and nothing
            # else: a discovery and bare login would record every pool target.
            # The portals are the lab file's: the one a single-path node uses,
            # or the multipath ones, each on a storage network of its own.
            local rp rportals
            rportals=$("$REPO/tools/mxfs_lab.sh" get storage portal 2>/dev/null); rportals=${rportals%%:*}
            [ "$CFG_ATTACH" = mpath ] && rportals=$("$REPO/tools/mxfs_lab.sh" get storage mpath 2>/dev/null | tr ',' ' ')
            # a pass node has no session of its own: its disk is in its VM's definition
            if [ "$USE_POOL" = 1 ] && [ "$CFG_ATTACH" != pass ]; then
                for rp in $rportals; do restore_iscsi="$restore_iscsi
                    iscsiadm -m node -T $RIG_TGT -p $rp:3260 >/dev/null 2>&1 || iscsiadm -m node -o new -T $RIG_TGT -p $rp:3260 >/dev/null 2>&1
                    iscsiadm -m node -T $RIG_TGT -p $rp:3260 --login >/dev/null 2>&1"; done
                restore_iscsi="$restore_iscsi
                    iscsiadm -m session --rescan >/dev/null 2>&1
                    multipath >/dev/null 2>&1"
            fi
            [ "$USE_POOL" = 0 ] && case "$CFG_ATTACH" in
                mpath)  restore_iscsi='
                    iscsiadm -m discovery -t st -p 192.168.120.1:3260 >/dev/null 2>&1
                    iscsiadm -m discovery -t st -p 192.168.120.2:3260 >/dev/null 2>&1
                    iscsiadm -m node --login >/dev/null 2>&1
                    iscsiadm -m session --rescan >/dev/null 2>&1
                    multipath >/dev/null 2>&1' ;;
                direct) restore_iscsi='
                    iscsiadm -m node -u >/dev/null 2>&1
                    iscsiadm -m node -o delete >/dev/null 2>&1
                    iscsiadm -m discovery -t st -p 192.168.120.1:3260 >/dev/null 2>&1
                    iscsiadm -m node --login >/dev/null 2>&1
                    iscsiadm -m session --rescan >/dev/null 2>&1' ;;
            esac
            timeout 70 "$SSH" "$n" "$PASS" "
                mountpoint -q /src || { mkdir -p /src; mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp 2>/dev/null; }
                $restore_iscsi" >/dev/null 2>&1
            local dl2=$(( SECONDS + 90 ))
            local retry_mp=''
            [ "$CFG_ATTACH" = mpath ] && retry_mp='multipath >/dev/null 2>&1'
            while [ "$SECONDS" -lt "$dl2" ]; do
                timeout 8 "$SSH" "$n" "$PASS" "[ -e '$DEV' ] && mountpoint -q /src && echo DEV_UP" 2>/dev/null | grep -q DEV_UP && return 0
                timeout 20 "$SSH" "$n" "$PASS" "mountpoint -q /src || { mkdir -p /src; timeout 12 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp 2>/dev/null; }; $retry_mp" >/dev/null 2>&1
                sleep 3
            done
            echo "    WARN: $n booted but $DEV never appeared"
            return 1
        fi
        sleep 3
    done
    echo "    WARN: $n did not answer ssh within 180s of power cycle"
    return 1
}

# Each prep step's start, and its end with its seconds, on the prep's own output, so a prep its
# caller's bound killed still names the step it was in and what the others took: a capture-gate
# lap's prep_cluster was killed at 88 s with its log ending at the LUN identity line and nothing
# to say where the time went (D-CAPTURE-GATE-PAIR-REBUILD-TOOK-207S-AND-THE-LAP-OVERRAN-ITS-360S-BOUND).
# `prep_step "" ""` ends the last step.
prep_step() {  # <step> <what>
    local now=$SECONDS
    [ -n "${PREP_STEP_NAME:-}" ] && echo "PREP STEP $PREP_STEP_NAME end $(( now - PREP_STEP_T0 ))s"
    PREP_STEP_NAME=$1
    PREP_STEP_T0=$now
    [ -n "$1" ] && echo "PREP STEP $1 start +$(( now - PREP_T0 ))s: $2"
    return 0
}

prep_cluster() {
    echo "--- prep: $N node(s) [${NODES[*]}] configuration=$CONFIG (transport=$BASE_TRANSPORT) ---"
    PREP_T0=$SECONDS
    PREP_STEP_NAME=""
    prep_step 0 "leftover mxfs on test VMs outside the set"

    # 0. Tear down leftover mxfs on running test VMs OUTSIDE this run's set.
    #    A downward ladder transition (4/disk/caw/mpath -> 2/disk/caw/mpath) otherwise leaves
    #    test(N+1..) mounted + heartbeating on the LUN we are about to
    #    re-mkfs: they join the new cluster's discovery (active_count
    #    inflates past N so the converge gate can never pass) and later
    #    P131-self-fence when they notice the re-mkfs (sess5 evidence).
    #    This is entirely about this project's own libvirt test1..testN
    #    fleet (virsh list/destroy/start against qemu:///system) -- with an
    #    external node list (MXFS_NODE_LIST) there is no local fleet to
    #    check, and running this against unrelated hosts by IP would be
    #    meaningless at best (virsh's list never matches an IP) so just
    #    skip it rather than pay the virsh round-trip for nothing.
    if [ -z "${MXFS_NODE_LIST:-}" ]; then
    local v extras=() epids=() dirty=""
    # A platform verification pair (tools/mxfs_lab.sh) can be test VMs too —
    # Ubuntu's is test3/test4 — and it verifies on a LUN of its own
    # (borrowed from tools/lun_pool.sh).  Tearing it down here does not
    # protect this LUN, it kills that pair's round: a 2/disk/caw/direct prep unmounted
    # test4 in the middle of a platform mount and power-cycled test3
    # (/mxfs/evidence/unmount_agrelease/20260926T112315_uaw_caw_s6c/prep.log).
    # So a pair node is left alone unless it holds MXFS on this rig's target
    # or on a device it cannot name by iSCSI path; any other extra is torn
    # down as before.
    local pairnodes lunprobe
    pairnodes=" $("$REPO/tools/mxfs_lab.sh" lun-nodes 2>/dev/null | tr '\n' ' ') "
    lunprobe='for s in $(awk '"'"'$3 == "mxfs" {print $1}'"'"' /proc/mounts); do d=$(readlink -f "$s"); w=unknown; for p in /dev/disk/by-path/*-iscsi-*; do [ "$(readlink -f "$p")" = "$d" ] || continue; case "$p" in *-iscsi-'"$RIG_TGT"'-lun-*) w=rig ;; *) w=elsewhere ;; esac; done; echo "MXFS_ON $w"; done; echo PROBE_DONE'
    for v in $(timeout 60 virsh -c qemu:///system list --name 2>/dev/null | grep -E '^test[0-9]+$'); do
        case " ${NODES[*]} " in *" $v "*) continue ;; esac
        case "$pairnodes" in
            *" $v "*)
                local po
                po=$(timeout 30 "$SSH" "$v" "$PASS" "$lunprobe" 2>/dev/null)
                if grep -q PROBE_DONE <<<"$po" && ! grep -q 'MXFS_ON \(rig\|unknown\)' <<<"$po"; then
                    echo "--- prep: $v is a platform pair node, not on this rig's LUN — left alone ---"
                    continue
                fi ;;
        esac
        extras+=("$v")
    done
    if [ "${#extras[@]}" -gt 0 ]; then
        for v in "${extras[@]}"; do
            ( timeout 100 "$SSH" "$v" "$PASS" "${TEARDOWN//MNTPT/$MNT}" > "/tmp/.mxfs_td.$v" 2>/dev/null ) &
            epids+=($!)
        done
        for v in "${epids[@]}"; do wait "$v"; done
        for v in "${extras[@]}"; do
            grep -q MXFS_CLEAN "/tmp/.mxfs_td.$v" 2>/dev/null || dirty="$dirty $v"
            rm -f "/tmp/.mxfs_td.$v"
        done
        if [ -n "$dirty" ]; then
            # A leftover node that won't release mxfs keeps heartbeating onto
            # the LUN and corrupts the new cluster — power it off/on.  No need
            # to wait for extras to boot; they only must stop writing.
            echo "--- prep: leftover node(s) still hold mxfs:$dirty — power-cycling ---"
            epids=()
            for v in $dirty; do
                timeout 60 virsh -c qemu:///system destroy "$v" >/dev/null 2>&1 &
                epids+=($!)
            done
            for v in "${epids[@]}"; do wait "$v"; done
            sleep 1
            guest_start_held $dirty
        fi
    fi
    fi

    # 1. Clean slate on the participating nodes so the LUN is free to
    #    reformat — and VERIFY it took.  A silently-failed teardown here left
    #    test2 running the previous run's mount in sess5 (the readiness check
    #    below can't tell a stale same-build mount from a fresh one).
    prep_step 1 "teardown on the set"
    local n pids=() td; td=$(mktemp -d)
    for n in "${NODES[@]}"; do
        ( timeout 150 "$SSH" "$n" "$PASS" "for try in 1 2 3 4 5 6; do mountpoint -q /src && break; mkdir -p /src; timeout 12 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp 2>/dev/null; sleep 4; done
                         mountpoint -q /src && echo SRC_OK || echo SRC_MISSING
                         ${TEARDOWN//MNTPT/$MNT}
                         mkdir -p /etc/systemd/journald.conf.d
                         printf '[Journal]\nRuntimeMaxUse=400M\nRateLimitBurst=0\nRateLimitIntervalSec=0\n' > /etc/systemd/journald.conf.d/mxfs-test.conf
                         systemctl restart systemd-journald 2>/dev/null
                         sysctl -w kernel.printk='1 4 1 1' >/dev/null 2>&1
                         true" > "$td/$n" 2>&1 ) &
        pids+=($!)
    done
    for pid in "${pids[@]}"; do wait "$pid"; done
    # What each unload left behind, as the module's exit counted it: a thread
    # no join had freed is stopped there and named (P-THREAD-REAP).  This is
    # the record of it: the console log level set below keeps the line from
    # the panic channel, and a node's journal does not keep a lap.
    for n in "${NODES[@]}"; do
        grep -a -h '^UNLOAD_THREADS ' "$td/$n" 2>/dev/null | sed "s/^/--- prep: $n /"
    done
    local esc=()
    for n in "${NODES[@]}"; do
        grep -q MXFS_CLEAN "$td/$n" 2>/dev/null && grep -q SRC_OK "$td/$n" 2>/dev/null && continue
        echo "--- prep: $n did not release mxfs / lost /src (or unreachable) — escalating ---"
        esc+=("$n")
    done
    if [ "${#esc[@]}" -gt 0 ]; then
        # Power-cycle ALL wedged nodes in parallel — the old per-node serial
        # loop took ~40s/node (a fully-dirty 32-node cluster = 20+ min of
        # power-cycling alone, blowing every prep budget before tests began).
        pids=()
        for n in "${esc[@]}"; do
            ( power_cycle_node "$n" > "$td/pc.$n" 2>&1 ) &
            pids+=($!)
        done
        local pcfail="" i=0
        for n in "${esc[@]}"; do
            wait "${pids[$i]}" || pcfail="$pcfail $n"
            i=$((i+1))
            cat "$td/pc.$n" 2>/dev/null
        done
        if [ -n "$pcfail" ]; then
            echo "PREP FAIL: unusable after power cycle:$pcfail"
            rm -rf "$td"; return 1
        fi
    fi
    rm -rf "$td"

    # 1b. sess9 (ccloop 72513a13): ensure /src on EVERY node before any
    # /src-sourced script runs.  A node that (re)booted outside prep's own
    # power_cycle path (crash tests, manual virsh, guest panic) arrives with
    # /src unmounted (NFS is deliberately NOT an fstab automount — see
    # ccmemory feedback-src-nfs-not-fstab-automount) and prep then dies at
    # step 3/4 with "prep_node.sh: No such file" — hit twice today
    # (test17/23, then test10/12/25/31 at the 32/net/mesh/direct rung).
    prep_step 1b "/src on every node"
    local sp_tmpd sp_bad="" sp_n
    local -a sp_pids=()
    sp_tmpd=$(mktemp -d)
    for sp_n in "${NODES[@]}"; do
        ( timeout 40 "$SSH" "$sp_n" "$PASS" "mountpoint -q /src || { mkdir -p /src; mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp 2>/dev/null; }; mountpoint -q /src && echo SRC_OK" 2>/dev/null \
              | grep -q SRC_OK || echo bad > "$sp_tmpd/$sp_n" ) &
        sp_pids+=($!)
    done
    for sp_n in "${sp_pids[@]}"; do wait "$sp_n"; done
    for sp_n in "${NODES[@]}"; do [ -f "$sp_tmpd/$sp_n" ] && sp_bad="$sp_bad $sp_n"; done
    rm -rf "$sp_tmpd"
    if [ -n "$sp_bad" ]; then
        echo "PREP FAIL: /src unmountable on:$sp_bad"
        return 1
    fi

    # 2. Format the shared LUN once (node1).
    prep_step 2 "mkfs on $NODE1"
    local out
    # the nodes see this host's ~/src as /src, so a checkout beside the main
    # tree formats with its own mkfs_mxfs and loads its own module:
    # prep_fs.sh and prep_node.sh both take MXFS_REPO.  Formatting always
    # came from /src/mxfs, so a sibling's prep wrote the main tree's on-disk
    # format under the sibling's module, and an A/B of a format change
    # measured one format in both arms.  NODE_REPO is set at the top.
    # sess376: let a caller ask for SPARE log slices.  The slice count is the
    # disklock slot limit, so a 32-node rig on the default 32 slices has ZERO
    # spare slots — and a terminal refusal quarantine permanently occupies one,
    # after which no node can mount at all (claim_slot -ENOSPC).  Tests that
    # need a node to rejoin after a quarantine prep with MXFS_LOG_SLICES > N.
    # On DRBD the format proves no other writer the way every offline tool does (tools/mxfs_offline.h
    # mxfs_off_drbd_prove): the peer Secondary on the Connected link.  A Primary peer could start a mount
    # mid-format, and DRBD has no reservation to stop it, so mkfs refuses 'PEER CAN WRITE'.  The peers step
    # down for the format and back up after it, as scripts/drbd_rig.sh's own format does (step_mxfs); this
    # prep had not, so every prep_cluster on the DRBD device was refused (lapq_dsil11, 2026-12-03).  The
    # bound is the rig's own for these commands (30 s each); the peers come back up even when mkfs fails.
    local drbd_res=${MXFS_DRBD_RES:-mxfs} drbd_peer drbd_out fs_out
    if [ "$CFG_ATTACH" = drbd ]; then
        for drbd_peer in "${NODES[@]:1}"; do
            drbd_out=$(timeout 30 "$SSH" "$drbd_peer" "$PASS" "drbdadm secondary $drbd_res 2>&1 | tail -1; drbdadm role $drbd_res" 2>&1 \
                       | grep -vE '^Warning:|^Unauthorized|^If you')
            grep -q '^Secondary/Primary' <<<"$drbd_out" \
                || { echo "PREP FAIL (drbd): $drbd_peer did not step down to Secondary for the format: $drbd_out"; return 1; }
        done
    fi
    fs_out=$(ssh_node "$NODE1" "MXFS_DEV='$DEV' MXFS_REPO='$NODE_REPO' MXFS_TOOLS_DIR='$NODE_TOOLS' MXFS_LOG_SLICES='${MXFS_LOG_SLICES:-32}' MXFS_MKFS_OPTS='${MXFS_MKFS_OPTS:-}' bash $NODE_REPO/tests/setup/prep_fs.sh")
    if [ "$CFG_ATTACH" = drbd ]; then
        for drbd_peer in "${NODES[@]:1}"; do
            drbd_out=$(timeout 30 "$SSH" "$drbd_peer" "$PASS" "drbdadm primary $drbd_res 2>&1 | tail -1; drbdadm role $drbd_res" 2>&1 \
                       | grep -vE '^Warning:|^Unauthorized|^If you')
            grep -q '^Primary/Primary' <<<"$drbd_out" \
                || { echo "PREP FAIL (drbd): $drbd_peer did not come back Primary after the format: $drbd_out"; return 1; }
        done
    fi
    out=$fs_out
    echo "$out" | grep -q FS_PREP_OK || { echo "PREP FAIL (mkfs): $out"; return 1; }

    # sess10 (ccloop c7ee71c6): ship the build host's ko md5 so prep_node.sh
    # can defeat NFS stale-page module images (mixed old/new ko pages after an
    # in-place relink under clock skew — proven frankenstein module on test25).
    local KO_MD5; KO_MD5=$(md5sum "$MXFS_KO" 2>/dev/null | awk '{print $1}')

    # ONE READ OF MXFS_KO.  The tree's mxfs.ko is replaced by any worker's build at any moment, and this prep reads it
    # three times: run.sh's start (WANT_SRCVER, which the cluster marker records), this push, and the readiness check.
    # lapq_palv1 lap 2 (2026-11-10): WANT_SRCVER was read at 06:28:19 (3C8439CA...), a build landed during the 279 s
    # mkfs step, the push and the readiness check both saw CE50C68D..., the nodes ran CE50, and the marker said 3C84,
    # so the next row refused 'cluster is prepped for 2/disk/caw/mpath (srcver=3C84...), you requested ... (srcver=CE50...)'
    # against a cluster that was in fact on the build it asked for.  So the push snapshots MXFS_KO once, pushes and
    # checks those bytes, and that snapshot's srcversion is what the readiness check expects and the marker records
    # (PREP_KO_SRCVER, which replaces WANT_SRCVER once the push has landed).
    PREP_KO_SRCVER=""
    local KO_PUSHED=0
    if [ "${MXFS_PREP_PUSH_KO:-1}" = 1 ] && [ -n "$KO_MD5" ]; then
        local pn pfail="" ptmp ppids=() kosnap; ptmp=$(mktemp -d); kosnap="$ptmp/mxfs.ko"
        cp -- "$MXFS_KO" "$kosnap" 2>/dev/null || { rm -rf -- "$ptmp"; echo "PREP FAIL (module push): cannot snapshot $MXFS_KO"; return 1; }
        KO_MD5=$(md5sum "$kosnap" 2>/dev/null | awk '{print $1}')
        local snap_srcv; snap_srcv=$(modinfo -F srcversion "$kosnap" 2>/dev/null)

    # The module is deployed to each node BY CONTENT: this host copies the bytes of MXFS_KO into the node-local path
    # prep_node.sh loads (/root/mxfs.ko.prep) and checks each node's md5 of it against KO_MD5.  A node used to copy
    # the file itself through its NFS view of the tree, and a stale NFS page cache handed it an old build six times
    # running ('mxfs.ko md5 ... != expected ... (stale NFS pages)', NODE_PREP_FAIL, lapq_rcb5 lap 8, 2026-11-09:
    # D-NODE-PREP-READ-A-STALE-NFS-COPY-OF-MXFS-KO-AND-ABORTED-THE-LAP).  A node whose copy does not match after three
    # tries fails the prep naming it.  MXFS_PREP_PUSH_KO=0: the node copies through NFS, as before (the control).
        for pn in "${NODES[@]}"; do
            ( got=""
              for t in 1 2 3; do
                  timeout 120 "$SSH" "$pn" "$PASS" SCP "$kosnap" /root/mxfs.ko.prep > /dev/null 2>&1
                  got=$(ssh_node "$pn" "md5sum /root/mxfs.ko.prep 2>/dev/null" | awk '/^[0-9a-f]{32} /{print $1}' | tail -1)
                  [ "$got" = "$KO_MD5" ] && break
              done
              echo "$got" > "$ptmp/$pn" ) &
            ppids+=($!)
        done
        for pn in "${ppids[@]}"; do wait "$pn"; done
        for pn in "${NODES[@]}"; do
            got=$(cat "$ptmp/$pn" 2>/dev/null)
            [ "$got" = "$KO_MD5" ] || pfail="$pfail $pn(md5=${got:-none})"
        done
        rm -rf -- "$ptmp"
        [ -z "$pfail" ] || { echo "PREP FAIL (module push): the module's bytes did not land intact on:$pfail (expected md5 $KO_MD5 of $MXFS_KO)"; return 1; }
        KO_PUSHED=1
        PREP_KO_SRCVER="$snap_srcv"
        if srcver_valid "$PREP_KO_SRCVER" && [ "$PREP_KO_SRCVER" != "$WANT_SRCVER" ]; then
            echo "PREP module: MXFS_KO changed since this run started (srcversion ${WANT_SRCVER:-<none>} then, $PREP_KO_SRCVER pushed); the marker records the pushed build"
            WANT_SRCVER="$PREP_KO_SRCVER"
        fi
        echo "PREP module pushed by content to ${#NODES[@]} node(s): /root/mxfs.ko.prep md5=$KO_MD5 srcversion=${PREP_KO_SRCVER:-<none>}"
    fi

    # 0.89.16: THE DEPLOYMENT'S TARGET-RETIREMENT CONTRACT IS WITHDRAWN.  A
    # fence kind that certifies from a registration's absence proves only that
    # the dead incarnation cannot be ADMITTED to write again; whether the
    # target has finished with what it already accepted from that nexus is a
    # property of the target that no command reports afterwards.  A deployment
    # used to be able to assert that ordering for its exact target, firmware
    # and LUN, and a matching assertion certified.  It no longer does: an
    # assertion is not a witness, and the module now refuses every clause.  No
    # rig declares one (data/rigs.json keeps the withdrawn string and the
    # measurements behind it as history), so this normally ships nothing.  A
    # harness may still set MXFS_RETIRE_CONTRACT to exercise the refusal that
    # NAMES a configured contract, and an explicitly empty value is respected
    # verbatim for the refusal that names none.
    local RETIRE_CONTRACT=""
    if [ "${MXFS_RETIRE_CONTRACT+set}" = set ]; then
        RETIRE_CONTRACT="$MXFS_RETIRE_CONTRACT"
    else
        local rig_tag; rig_tag=$("$REPO/tools/mxfs_rig_tag.sh" 2>/dev/null || true)
        if [ -n "$rig_tag" ]; then
            RETIRE_CONTRACT=$(python3 -c 'import json,sys
d=json.load(open(sys.argv[1])); print((d.get(sys.argv[2]) or {}).get("task_retirement_contract") or "")' "$REPO/data/rigs.json" "$rig_tag" 2>/dev/null || true)
        fi
    fi
    if [ -n "$RETIRE_CONTRACT" ]; then
        echo "PREP retire-contract: $RETIRE_CONTRACT"
    else
        echo "PREP retire-contract: NONE — a deployment clause is no longer accepted as a retirement basis, so a fence from a registration's absence cannot be certified and a victim's slice will not be replayed"
    fi

    # 2b. The LUN's identity, read from the node that just formatted it.  A
    #     path is a locator: the SAME spelling names a different LUN on a node
    #     that logs into more than one target, in whatever order its sessions
    #     came up.  Measured 2026-09-28 (4/net/mesh/direct prep): test3 also belonged to a
    #     platform verification set, its platform LUN came up as /dev/sda ahead
    #     of the rig LUN, prep_node.sh mounted it there, and the "cluster" was
    #     three members plus a mount of one that never saw a peer — reported
    #     only as "did NOT converge to 4 members".  Every joiner now binds its
    #     device to this format's fsid (and the LUN's wwid) instead.
    prep_step 2b "LUN identity on $NODE1"
    local LUN_IDENT LUN_WWID LUN_FSID
    LUN_IDENT=$(ssh_node "$NODE1" "echo $(base64 -w0 < "$REPO/tests/setup/dev_identity.sh") | base64 -d | sh -s '$DEV'" 2>/dev/null | grep -a '^IDENT ' | tail -1)
    LUN_WWID=$(printf '%s\n' "$LUN_IDENT" | sed -n 's/.* wwid=\([^ ]*\).*/\1/p')
    LUN_FSID=$(printf '%s\n' "$LUN_IDENT" | sed -n 's/.* fsid=\([^ ]*\).*/\1/p')
    case "$LUN_WWID" in none|'') LUN_WWID="" ;; esac
    case "$LUN_FSID" in none|unreadable|'') LUN_FSID="" ;; esac
    [ -n "$LUN_FSID" ] || { echo "PREP FAIL (identity): the freshly formatted LUN on $NODE1 reports no MXFS fsid ($LUN_IDENT)"; return 1; }
    echo "PREP LUN identity: wwid=${LUN_WWID:-none} fsid=$LUN_FSID (every node binds its device to it)"

    # 3. Form the cluster on node1 (load module w/ transport + mount).
    prep_step 3 "form on $NODE1 (module load and mount)"
    # MXFS_PREP_KEEP_FOLLOWERS=1 keeps the lap kernel-log followers prep_node.sh otherwise removes
    # from each node's /root (the control); each node's MXFS_PREP_FOLLOWERS line is printed below.
    out=$(ssh_node "$NODE1" "MXFS_DEV='$DEV' MXFS_FSID='$LUN_FSID' MXFS_LUN_WWID='$LUN_WWID' MXFS_KO_MD5='$KO_MD5' MXFS_KO_PUSHED='$KO_PUSHED' MXFS_KO='$NODE_KO' MXFS_REPO='$NODE_REPO' MXFS_KEEP_LOADED='$KEEP_LOADED' MXFS_EXTRA_MODARGS='${MXFS_EXTRA_MODARGS:-}' MXFS_RETIRE_CONTRACT='$RETIRE_CONTRACT' MXFS_PREP_KEEP_FOLLOWERS='${MXFS_PREP_KEEP_FOLLOWERS:-0}' bash /src/mxfs/tests/setup/prep_node.sh $BASE_TRANSPORT")
    echo "$out" | grep -a '^MXFS_PREP_FOLLOWERS ' | sed "s/^/PREP $NODE1 /"
    echo "$out" | grep -q NODE_PREP_OK || { echo "PREP FAIL (form $NODE1): $out"; return 1; }

    # 4. Join the remaining nodes in parallel.
    prep_step 4 "join ${NODES[*]:1}"
    pids=()
    local tmpd; tmpd=$(mktemp -d)
    for n in "${NODES[@]:1}"; do
        ( ssh_node "$n" "MXFS_DEV='$DEV' MXFS_FSID='$LUN_FSID' MXFS_LUN_WWID='$LUN_WWID' MXFS_KO_MD5='$KO_MD5' MXFS_KO_PUSHED='$KO_PUSHED' MXFS_KO='$NODE_KO' MXFS_REPO='$NODE_REPO' MXFS_KEEP_LOADED='$KEEP_LOADED' MXFS_EXTRA_MODARGS='${MXFS_EXTRA_MODARGS:-}' MXFS_RETIRE_CONTRACT='$RETIRE_CONTRACT' MXFS_PREP_KEEP_FOLLOWERS='${MXFS_PREP_KEEP_FOLLOWERS:-0}' bash /src/mxfs/tests/setup/prep_node.sh $BASE_TRANSPORT" > "$tmpd/$n" 2>&1 ) &
        pids+=($!)
    done
    for pid in "${pids[@]}"; do wait "$pid"; done
    for n in "${NODES[@]:1}"; do grep -a '^MXFS_PREP_FOLLOWERS ' "$tmpd/$n" 2>/dev/null | sed "s/^/PREP $n /"; done

    # 5. Verify readiness: every node has mxfs mounted at $MNT AND is running
    #    the EXACT build we just deployed.  A stale/wedged leftover mount from a
    #    prior run can satisfy the mount check while running an OLD module (a
    #    failed prep_node rmmod leaves the old mount up) — that silently runs the
    #    test on mismatched builds and yields an INVALID result.  Assert the
    #    loaded srcversion matches the build under test on every node.
    #
    #    The reference build depends on where the nodes get their module (see
    #    tests/setup/prep_node.sh step 1a).  Same-kernel fleet (the test VMs):
    #    it is the NFS-shared repo .ko, so compare against that.  Different
    #    kernel (Proxmox VE 9 on 6.17.2-1-pve vs this host's 6.8.0-101-generic):
    #    the nodes load their own DKMS build and the dev host's .ko is simply
    #    not the artifact under test -- comparing against it would fail every
    #    run by construction.  The invariant that actually matters is unchanged
    #    and still asserted: every node runs the SAME build, and that build is
    #    the one currently INSTALLED on the node (which is what catches the
    #    stale-leftover-mount-on-an-old-module case this check exists for).
    prep_step 5 "readiness on every node"
    local want_srcv ko_vermagic node_krel
    # the build the push landed (PREP_KO_SRCVER, from its one snapshot of MXFS_KO), else MXFS_KO as it is now
    want_srcv=${PREP_KO_SRCVER:-$(modinfo "$MXFS_KO" 2>/dev/null | awk '/^srcversion:/{print $2}')}
    ko_vermagic=$(modinfo "$MXFS_KO" 2>/dev/null | awk '/^vermagic:/{print $2}')
    node_krel=$(ssh_node "$NODE1" "uname -r" 2>/dev/null | tr -d '\r\n ')
    krel_valid "$node_krel" || node_krel=""
    if [ -n "$node_krel" ] && [ "$ko_vermagic" != "$node_krel" ]; then
        want_srcv=$(ssh_node "$NODE1" "modinfo -F srcversion mxfs 2>/dev/null" 2>/dev/null | tr -d '\r\n ')
        echo "--- build ref: node-installed module ${want_srcv:-<none>}" \
             "(repo .ko is vermagic $ko_vermagic, nodes run $node_krel) ---"
        # Same shape check as the marker-identity site: a still-booting node
        # answers with pam's nologin banner, which is non-empty and would be
        # adopted as the build every other node is compared against.
        srcver_valid "$want_srcv" || { echo "PREP FAIL: $NODE1 gave no usable srcversion (got '${want_srcv:0:60}') — is it still booting?"; rm -rf "$tmpd"; return 1; }
    fi
    local bad="" attach_note=""
    for n in "${NODES[@]}"; do
        ssh_node "$n" "mount | grep -q ' on $MNT type mxfs'" >/dev/null 2>&1 || { bad="$bad $n(unmounted)"; continue; }
        if [ -n "$want_srcv" ]; then
            local got_srcv
            got_srcv=$(ssh_node "$n" "cat /sys/module/mxfs/srcversion 2>/dev/null" 2>/dev/null | tr -d '\r\n ')
            # Same shape check the reference build above already gets: a node
            # that is still booting answers with pam's nologin banner, which
            # arrives CONCATENATED with the real srcversion.  Compared raw it
            # fails as a build mismatch whose message quotes two identical
            # srcversions, which sends the reader hunting a stale module that
            # was never there.
            if ! srcver_valid "$got_srcv"; then
                bad="$bad $n(no usable srcversion — still booting?)"
            else
                [ "$got_srcv" = "$want_srcv" ] || bad="$bad $n(build=$got_srcv!=$want_srcv)"
            fi
        fi
        if [ "$CFG_ATTACH" = mpath ]; then
            local np
            np=$(mpath_paths "$n")
            [ "${np:-0}" -ge 2 ] || bad="$bad $n(mounted on ${np:-0} active path(s); the mpath attachment is 2 or more)"
            [ -z "$attach_note" ] || [ "${np:-0}" -lt "${attach_note##*=}" ] && attach_note="min paths=${np:-0}"
        fi
    done
    if [ -n "$bad" ]; then
        echo "PREP FAIL: bad nodes:$bad"
        for n in $bad; do n="${n%%(*}"; [ -f "$tmpd/$n" ] && { echo "  --- $n ---"; sed 's/^/    /' "$tmpd/$n"; }; done
        rm -rf "$tmpd"; return 1
    fi
    rm -rf "$tmpd"
    echo "--- prep OK: mxfs mounted on all $N node(s), build $want_srcv ---"
    [ -z "$attach_note" ] || echo "--- attach: every node's mount is a dm-multipath map, $attach_note active ---"

    # sess45 (ccloop 4cb2d0a2): CLUSTER-CONVERGENCE GATE.  A barrier-coordinated
    # workload must not start before the mxfs cluster has converged to N members:
    # during the 1->N formation ramp, nodes hold DIVERGENT active-node views, so
    # master = nodes[hash%count] differs across nodes -> two nodes grant EX for
    # the same dir -> divergent RMW -> durable mass dirent loss (8/net/mesh/direct dir_reuse
    # MASS split-brain, sess39/sess45).  A real clustered FS forms membership
    # before serving I/O; this gate establishes that precondition.  Wait until
    # EVERY node's LATEST "MXFS-MEMBERSHIP active_count" beacon == N and stays
    # there for a short stability window.  Multi-node only; best-effort with a
    # bounded timeout so a genuine membership bug cannot hang the harness.
    prep_step 6 "membership convergence"
    if [ "$N" -gt 1 ]; then
        local cg_t0=$SECONDS
        local cg_deadline=$(( SECONDS + 90 + 5 * N ))
        local cg_stable=0 cg_ok=0
        while [ "$SECONDS" -lt "$cg_deadline" ]; do
            # sess5 (ccloop a864): PARALLEL per-node reads.  The old serial loop
            # did 32 back-to-back SSH round-trips per snapshot (~20-25s) at N=32,
            # so few snapshots fit the 250s window and any settle-flap reset the
            # 3-consecutive-stable counter — the gate FAILED on an already-
            # converged 32-node cluster (all nodes active_count=32 in the dump).
            # Parallel reads make each snapshot ~1-2s (same correctness: still
            # requires EVERY node == N for 3 consecutive reads).
            local allN=1 n
            local cgd; cgd=$(mktemp -d)
            for n in "${NODES[@]}"; do
                # Anchor to the CURRENT module incarnation.  dmesg is a log, not
                # live state, and the ring survives rmmod/insmod: on a rig whose
                # nodes are not power-cycled between runs (any external node
                # list -- Proxmox, bare metal), the newest MXFS-MEMBERSHIP line
                # can belong to a PREVIOUS incarnation that really did converge.
                # Reading it unanchored would false-PASS this gate on a cluster
                # that never formed -- exactly the split-brain the gate exists to
                # prevent.  Every transport logs "... DLM initialized ..." at
                # init (dlm/v5_mount.c:1078 TCP, :1255 CAW), so reset at each one
                # and keep only beacons emitted after the last: no beacon yet for
                # this incarnation reads as empty (not converged), never as a
                # stale success.  If a build ever stops printing that marker the
                # awk degrades to "last beacon in the ring" = the old behaviour.
                ( ssh_node "$n" "dmesg | awk '/DLM initialized/{m=\"\"} /MXFS-MEMBERSHIP/{m=\$0} END{print m}' | grep -oE 'active_count=[0-9]+' | cut -d= -f2" 2>/dev/null | tr -d '\r\n ' > "$cgd/$n" ) &
            done
            wait
            for n in "${NODES[@]}"; do
                [ "$(cat "$cgd/$n" 2>/dev/null)" = "$N" ] || { allN=0; break; }
            done
            rm -rf "$cgd"
            if [ "$allN" = 1 ]; then
                cg_stable=$(( cg_stable + 1 ))
                if [ "$cg_stable" -ge 3 ]; then cg_ok=1; break; fi
            else
                cg_stable=0
            fi
            sleep 2
        done
        if [ "$cg_ok" = 1 ]; then
            echo "--- converged: all $N nodes report active_count=$N (stable, $(( SECONDS - cg_t0 ))s) ---"
            prep_step "" ""
        else
            # HARD gate (sess6): proceeding unconverged runs the whole suite
            # on a split-brain cluster — 17 garbage FAILs and possible on-disk
            # damage.  Fail loudly with each node's view for diagnosis.
            echo "PREP FAIL: cluster did NOT converge to $N members within $(( 90 + 5 * N ))s:"
            for n in "${NODES[@]}"; do
                echo "    $n: $(ssh_node "$n" "dmesg | awk '/DLM initialized/{m=\"\"} /MXFS-MEMBERSHIP/{m=\$0} END{print (m==\"\") ? \"(no beacon this incarnation)\" : m}'" 2>/dev/null | tr -d '\r')"
            done
            return 1
        fi
    fi
    prep_step "" ""
}

# ---------------------------------------------------------------------------
# Prep the native-XFS single-node timing baseline (1/xfs only): no
# mxfs.ko, no DLM, no cluster membership — just mkfs.xfs + a plain mount on
# NODE1, so the FS-agnostic single-node battery (posix_single/fsx/fio_verify/
# integrity_filetypes/fio_perf/fault_enospc/precond_readiness) can be timed
# against real native XFS to derive time budgets for the mxfs configurations.
# ---------------------------------------------------------------------------
prep_cluster_xfs() {
    echo "--- prep: 1 node [xfs baseline: $NODE1] ---"
    local out
    out=$(ssh_node "$NODE1" "
        mountpoint -q '$MNT' && { fuser -km '$MNT' 2>/dev/null; umount '$MNT' 2>/dev/null; }
        lsmod | grep -q '^mxfs ' && { umount '$MNT' 2>/dev/null; rmmod mxfs 2>/dev/null; }
        mountpoint -q /src || { mkdir -p /src; mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp 2>/dev/null; }
        # '$DEV' defaults to /dev/sda, a lent LUN on the qemu rig and the boot
        # disk on a vSphere guest: nothing below touches a device in use.
        bash /src/mxfs/tests/setup/refuse_inuse_dev.sh '$DEV' || exit 0
        # Clear stale SCSI PR left by the prior CAW cluster run (see
        # tests/setup/prep_fs.sh 3b) — otherwise mkfs.xfs fails 'Device or
        # resource busy' against a still-reserved LUN.
        command -v sg_persist >/dev/null 2>&1 && {
            sg_persist --out --register-ignore --param-sark=0x5eed '$DEV' >/dev/null 2>&1
            sg_persist --out --clear --param-rk=0x5eed '$DEV' >/dev/null 2>&1
        }
        mkfs.xfs -f '$DEV' >/tmp/xfs_mkfs.log 2>&1 && echo MKFS_OK
        mount '$DEV' '$MNT' && echo MOUNT_OK
    ")
    echo "$out" | grep -q MKFS_OK  || { echo "PREP FAIL (mkfs.xfs): $out"; return 1; }
    echo "$out" | grep -q MOUNT_OK || { echo "PREP FAIL (mount xfs): $out"; return 1; }
    ssh_node "$NODE1" "mount | grep -q ' on $MNT type xfs'" >/dev/null 2>&1 \
        || { echo "PREP FAIL: $NODE1 not mounted xfs at $MNT"; return 1; }
    echo "--- prep OK: native xfs mounted on $NODE1 ---"
}

# ---------------------------------------------------------------------------
# Run a single-mount (coord=none) test on node1.
# ---------------------------------------------------------------------------
run_none() {  # name cat budget
    local name="$1" cat="$2" real_budget="${3:-300}"
    local script="/src/mxfs/tests/$cat/$name.sh"
    local fstype=mxfs; [ "$CFG_BASELINE" = 1 ] && fstype=xfs
    # RULE0_CALIBRATE=1: this is a first-time measurement run with no real
    # budget yet -- inflate the KILL-timeout only, so a genuinely slow (but
    # not hung) test can finish and produce a number instead of getting
    # killed before we ever learn what it should be. real_budget (the
    # manifest's actual target) stays UNINFLATED for record()/display --
    # showing the calibration-inflated ceiling as if it were the intended
    # budget is misleading (looks like a broken/absurd number, e.g. 5600s
    # for a test that should budget at 280s).
    local kill_budget="$real_budget"
    [ "${RULE0_CALIBRATE:-0}" = 1 ] && kill_budget=$(( kill_budget * 20 ))
    # line starts empty: an attempt the kill ends breaks out before assigning it,
    # and under set -u the spool fallback's test of an unset line killed the
    # whole sweep (2/net/mesh/direct run 20261025T190402Z-g2, posix_single:
    # 'line: unbound variable', 33 rows finalized unrun) instead of recording
    # the row's timeout.  MXFS_RUN_NONE_LINE_UNSET=1 (test only) declares it with
    # no value as before: the control of tests/run_none_timeout_lap.sh.
    local out raw line rc t0 t1 elapsed attempt
    [ "${MXFS_RUN_NONE_LINE_UNSET:-0}" = 1 ] || line=""
    # The same pre-assert the cluster rows make, on the one node this row runs
    # on, before t0 so it never counts against the row's budget.
    preassert_probe "$NODE1"
    preassert_record "$name" "$real_budget" || return
    mark_row_start "$NODE1"
    t0=$(date +%s)
    # 2026-07-20 (proven by instrument): "out=$(timeout ... | grep ...); rc=$?" captured
    # grep's exit status, not timeout's -- a killed ssh (rc=124) with empty
    # output makes grep itself exit 1, so the timeout branch below never
    # fired and every kill_budget-expiry got mislabeled "no-result". Capture
    # rc straight off timeout/ssh (no pipe in between) and filter afterward.
    #
    # Empty output with a NON-124 rc is an ssh/connection-layer hiccup, not a
    # functional test failure: lib.sh's finish() unconditionally emits a
    # RESULT: line for any test that actually started running, pass or fail.
    # Proven transient 2026-07-20: 2/net/mesh/direct precond_readiness "no-result" once,
    # immediately after the fresh xfs-baseline-detour prep's reformat/remount
    # churn on the same node, then instant PASS on a manual same-state retry
    # seconds later. Bounded retry (kill_budget still applies PER attempt, so
    # a genuinely wedged node still hits the timeout branch and FAILs; a
    # merely-flaky-connection node gets a few quick, cheap re-attempts).
    # Terminal-record guarantee (sess384): tell the node when this
    # harness will kill it, so its watchdog can name the step it was in rather
    # than leaving a bare "script wall-clock timeout".  See run_coord.
    local reserve_ms=4000
    [ $(( kill_budget * 1000 / 3 )) -lt "$reserve_ms" ] && reserve_ms=$(( kill_budget * 1000 / 3 ))
    [ "$reserve_ms" -lt 1500 ] && reserve_ms=1500
    local spool="/run/mxfs-suite/$RUN_ID.$name.result"
    for attempt in 1 2 3; do
        local dl_ms=$(( $(date +%s%3N) + kill_budget * 1000 ))
        raw=$(timeout --kill-after=3 "$kill_budget" "$SSH" "$NODE1" "$PASS" \
            "MXFS_NODES=$N MXFS_RANK=1 MXFS_CONFIG=$CONFIG MXFS_CONFIG_SLUG=$CFG_SLUG MXFS_DEV='$DEV' MXFS_EXPECT_FSTYPE=$fstype MXFS_FS_LABEL=$CFG_SLUG \
             MXFS_MARKER='$MARKER' CHK_MXFS='$NODE_TOOLS/chk_mxfs' ${MXFS_TEST_ENV:-} \
             MXFS_DEADLINE_MS=$dl_ms MXFS_RESERVE_MS=$reserve_ms MXFS_SPOOL='$spool' bash $script '$MNT'" \
            2>&1)
        rc=$?
        out=$(echo "$raw" | grep -vE '^Warning:|^Unauthorized|^If you')
        [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ] && break
        # source precedence, not line order: a watchdog fallback must never
        # bury the test's own, more specific verdict.
        line=$(echo "$out" | grep -E '^RESULT:' | grep -m1 'src=test')
        [ -n "$line" ] || line=$(echo "$out" | grep -E '^RESULT:' | grep -m1 'src=watchdog')
        [ -n "$line" ] || line=$(echo "$out" | grep -E '^RESULT:' | tail -1)
        [ -n "$line" ] && break
        [ "$attempt" -lt 3 ] && sleep 2
    done
    # stdout may have been lost to ssh buffering when the kill landed; the node
    # spools every record it emits, so try that before calling it a timeout.
    if [ -z "$line" ]; then
        line=$(timeout 20 "$SSH" "$NODE1" "$PASS" "cat '$spool' 2>/dev/null" 2>/dev/null \
               | grep -E '^RESULT:' | tail -1)
    fi
    t1=$(date +%s); elapsed=$(( t1 - t0 ))
    # A row that did not pass keeps its node's kernel log and the files it left
    # there, as a cluster row does: the fsx row runs here, and a failing fsx
    # check's log (/root/fsx.<seed>.<ops>.log) reached no evidence before
    # (D-FSX-FAILING-CHECK-LOG-IS-DELETED-SO-NO-FAILING-RUN-KEEPS-ITS-EVIDENCE).
    # MXFS_PULL_RUN_NONE=0 pulls nothing here, as before: the control of that fix.
    local status reason tmpd
    status=$(awk '{print $2}' <<<"$line")
    if { [ -z "$line" ] || [ "$status" != PASS ] || [ -n "${MXFS_KEEP_ARTIFACTS:-}" ]; } \
            && [ "${MXFS_PULL_RUN_NONE:-1}" != 0 ]; then
        tmpd=$(mktemp -d)
        pull_row_artifacts "$name" "$tmpd" "$NODE1"
        rm -rf "$tmpd"
    fi
    if [ -z "$line" ] && { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; }; then
        record "$name" FAIL "elapsed>${kill_budget}s" "script wall-clock timeout (kill_budget=${kill_budget}s, rc=$rc, no record on stdout or in the node spool)" "$elapsed" "$real_budget"
        echo "  FAIL  $name (timeout >${kill_budget}s)"; return
    fi
    if [ -z "$line" ]; then record "$name" FAIL "no-result" "no RESULT line from $NODE1 after $attempt attempts" "$elapsed" "$real_budget"; echo "  FAIL  $name (no result)"; return; fi
    reason=$(echo "$line"|field reason)
    # tests/lib/rig.sh ends an unmeasurable lap with `RESULT: ABORT label= stage=
    # evidence=` and says what failed on the `ABORT:` line before it.
    if [ "$status" = ABORT ] && [ -z "$reason" ]; then
        reason="$(echo "$out" | grep -a '^ABORT:' | tail -1 | cut -c1-400) [${line#RESULT: ABORT }]"
    fi
    record "$name" "$status" "$(echo "$line"|field measured)" "$reason" "$elapsed" "$real_budget"
    printf "  %-5s %s  (%ss/%ss)\n" "$status" "$name" "$elapsed" "$real_budget"
}

# ---------------------------------------------------------------------------
# Run a HOST-orchestrated criterion (coord=host): the script executes on clyde
# itself, not in a guest — for tests that need virsh/host powers the in-guest
# run_coord harness cannot have (node kill + survivor foreign-replay: the
# sess404 gate finding was that the board carried NO node-death row at all).
# The script must print a `RESULT: <STATUS> ... | measured=... | reason=...`
# line (same contract run_none parses).  A host row that tears the cluster
# down (node_death_replay unmounts the fleet) must be LAST in the matrix —
# ordering is the order tools/criteria.py rows emits.
# ---------------------------------------------------------------------------
run_host() {  # name cat budget
    local name="$1" cat="$2" real_budget="${3:-300}"
    local script="$REPO/tests/$cat/$name.sh"
    local kill_budget="$real_budget"
    [ "${RULE0_CALIBRATE:-0}" = 1 ] && kill_budget=$(( kill_budget * 20 ))
    local out line rc t0 t1 elapsed
    # PRE-ASSERT (2026-09-29): a host row needs the cluster formed as much as
    # a coordinated one, and until now it was the only kind of row launched
    # without checking.  Measured twice at 4/net/mesh/direct (runs 20260928T221236Z and
    # 20260929T004057Z): chk_clean was killed at its budget with every node
    # unmounted, crash_audit's death oracle then aborted at its own member
    # mount check before any kill, and the row recorded that as a failed
    # oracle — which the board counted as a genuine crash-recovery fault for
    # eleven runs, on a row that had measured nothing.  This is the mount and
    # readdir probe run_coord makes (preassert_probe): a node not mounted makes
    # the row INCOMPLETE, a node mounted but unreadable or silent makes it a
    # stability FAIL.  Runs before t0 so it never counts against the row's
    # budget.
    preassert_probe "${NODES[@]}"
    preassert_record "$name" "$real_budget" || return
    local fstype=mxfs; [ "$CFG_BASELINE" = 1 ] && fstype=xfs
    # The death oracle identifies the shared LUN by its WWID before it kills
    # anything.  A pool run exports the allocation's; a run on a device the
    # operator named (MXFS_DEV: a vSphere RDM, say) had only data/rigs.json to
    # fall back on, which declares no LUN for such a rig, so crash_audit
    # ABORTed in its first second on both RDM boards.  Read it from node 1 the
    # way prep does (tests/setup/dev_identity.sh); the oracle still checks
    # every node's device against it.
    local host_wwid="${MXFS_LUN_WWID:-}"
    if [ -z "$host_wwid" ] && [ -n "${MXFS_DEV:-}" ]; then
        host_wwid=$(ssh_node "$NODE1" "echo $(base64 -w0 < "$REPO/tests/setup/dev_identity.sh") | base64 -d | sh -s '$DEV'" 2>/dev/null \
                    | grep -a '^IDENT ' | tail -1 | sed -n 's/.* wwid=\([^ ]*\).*/\1/p')
        case "$host_wwid" in none) host_wwid="" ;; esac
    fi
    t0=$(date +%s)
    # MXFS_TEST_ENV reaches a host row as it reaches a node row's command: the
    # run records it as its variant, so a host row it never reached was
    # recorded as varied without having varied.
    out=$(MXFS_NODES=$N MXFS_CONFIG=$CONFIG MXFS_CONFIG_SLUG=$CFG_SLUG MXFS_DEV="$DEV" MXFS_MNT="$MNT" \
          MXFS_RUN_ID=$RUN_ID MXFS_LUN_WWID="$host_wwid" \
          timeout --kill-after=5 "$kill_budget" env ${MXFS_TEST_ENV:-} bash "$script" 2>&1); rc=$?
    t1=$(date +%s); elapsed=$(( t1 - t0 ))
    line=$(echo "$out" | grep -E '^RESULT:' | tail -1)
    if [ -z "$line" ] && { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; }; then
        record "$name" FAIL "elapsed>${kill_budget}s" "host-side wall-clock timeout (kill_budget=${kill_budget}s, rc=$rc)" "$elapsed" "$real_budget"
        echo "  FAIL  $name (timeout >${kill_budget}s)"; return
    fi
    if [ -z "$line" ]; then
        record "$name" FAIL "no-result" "no RESULT line from the host script (rc=$rc); tail: $(echo "$out" | tail -3 | tr '\n' ';' | cut -c1-300)" "$elapsed" "$real_budget"
        echo "  FAIL  $name (no result)"; return
    fi
    local status reason; status=$(awk '{print $2}' <<<"$line")
    reason=$(echo "$line"|field reason)
    # tests/lib/rig.sh ends an unmeasurable lap with `RESULT: ABORT label= stage=
    # evidence=` and says what failed on the `ABORT:` line before it.
    if [ "$status" = ABORT ] && [ -z "$reason" ]; then
        reason="$(echo "$out" | grep -a '^ABORT:' | tail -1 | cut -c1-400) [${line#RESULT: ABORT }]"
    fi
    record "$name" "$status" "$(echo "$line"|field measured)" "$reason" "$elapsed" "$real_budget"
    printf "  %-5s %s  (%ss/%ss)\n" "$status" "$name" "$elapsed" "$real_budget"
}

# ---------------------------------------------------------------------------
# Run a coordinated test on ALL N nodes; aggregate (all must PASS).
# ---------------------------------------------------------------------------
run_coord() {  # name cat budget scale
    local name="$1" cat="$2" def_budget="${3:-300}" scale="${4:-flat}"
    local script="/src/mxfs/tests/$cat/$name.sh"
    local prefix="mxfs/coord/$RUN_ID/$name"
    # Clear any stale retained state for this namespace.
    timeout 5 mosquitto_sub -h "$BROKER" -t "$prefix/#" --remove-retained -W 2 >/dev/null 2>&1

    # Workload-derived per-test budget (budgets are workload-derived, not
    # a blanket round number). def_budget comes from the manifest's BUDGET_S
    # column (tests/suite/manifest header documents the flat/linear SCALE
    # semantics + per-test evidence for which shape applies). dir_reuse_coherency
    # keeps its own bespoke per-transport override below regardless of scale,
    # since its coefficient differs by DLM transport (not expressible in one
    # manifest column).
    local tt="$def_budget"
    [ "$scale" = linear ] && [ "$N" -gt 1 ] && tt=$(( def_budget * N ))
    # A rig whose hardware the manifest's numbers were not derived on names
    # its own: MXFS_RIG_BUDGETS is a file of "<row> <seconds> <derivation>"
    # lines, each derived the manifest's way (native XFS on that hardware, x2)
    # and saying so.  The rig's own measurement replaces a number measured on
    # other hardware; it never widens one measured on this.
    if [ -n "${MXFS_RIG_BUDGETS:-}" ]; then
        local rb; rb=$(awk -v n="$name" '$1 == n && $2 ~ /^[0-9]+$/ {print $2}' "$MXFS_RIG_BUDGETS" 2>/dev/null | tail -1)
        [ -n "$rb" ] && tt="$rb"
    fi
    local ct="$COORD_TIMEOUT"
    case "$name" in
        dir_reuse_coherency)
            # 2026-07-18 (ccloop 72513a13 sess2) BUDGET BAR RESET — user
            # directive: no test may take an hour; 32 users reading/writing
            # must see seconds-to-minutes.  The old bespoke 140*N caw /
            # 100*N tcp override (60*N -> 90*N -> 140*N history) widened the
            # budget every time the measured wall grew — the exact
            # anti-pattern a derived budget forbids.  A clean EX handoff measures
            # ~13ms (P138 stage split); a round-robin dir workload at 32
            # nodes should therefore pace rounds in ~1s, not 10-40s.  The
            # manifest's flat 120s budget is now authoritative at EVERY N;
            # the per-op durable-publish pace tax it exposes is the product
            # bug being fixed (dirop_durable_caw batching), not budget
            # material.
            #
            # COORD_TIMEOUT ordering (2026-07-25, ccloop c7ee71c6 sess6):
            # hang-threshold (N*10, floor 20 — the script's
            # DRC_HANG_THRESHOLD_S) < ct < tt (kill box).  The old floor-150
            # exceeded tt=120, so a genuine barrier stall was KILLED at 120s
            # before the 150s barrier timeout could write its
            # BARRIER_TIMEOUT record — three straight wedged runs produced
            # zero terminal records (NO_TERMINAL_RECORD) and burned a
            # session chasing a "silent" wedge that the barrier layer had
            # detected but was never allowed to report.  ct sits 20s above
            # the hang threshold (rank1's run_bounded reports first) and
            # 15s under the kill box (peers' BARRIER_TIMEOUT records land).
            # N>=12 makes hang-threshold itself exceed the flat 120s budget
            # — that infeasibility is owned by the round-pace defect (per-op
            # durable-publish tax), not by this formula.
            ct=$(( N * 12 ))
            [ "$ct" -lt $(( N * 10 + 20 )) ] && ct=$(( N * 10 + 20 ))
            [ "$ct" -gt $(( tt - 15 )) ] && ct=$(( tt - 15 ))
            [ "$ct" -lt 30 ] && ct=30
            ;;
    esac
    # RULE0_CALIBRATE=1: measurement run, no real budget to enforce yet --
    # inflate the KILL-timeout only (applied AFTER any per-test override
    # above, so it multiplies whatever tt ended up being) so a slow-but-not-
    # hung first measurement survives to produce a number. real_budget (the
    # manifest/formula target computed above) stays UNINFLATED for
    # record()/display -- showing the calibration-inflated kill-ceiling as
    # if it were the intended budget is misleading (e.g. dir_reuse_coherency
    # at 2/disk/caw/mpath: real target is 140*2=280s, but the kill-ceiling is 5600s --
    # displaying "256s/5600s" reads as an absurd/broken budget when the real
    # comparison is 256s/280s).
    local real_budget="$tt"
    [ "${RULE0_CALIBRATE:-0}" = 1 ] && tt=$(( tt * 20 ))

    local fstype=mxfs; [ "$CFG_BASELINE" = 1 ] && fstype=xfs
    local tmpd; tmpd=$(mktemp -d) pids=() i=0
    local t0 t1 elapsed

    # PRE-ASSERT (2026-07-16): every participating node must still have the
    # cluster FS mounted before a coordinated test launches.  A prior test
    # that breaks formation state (the caw dlm_lock_correctness unmount bug:
    # node1 silently lost its mount, every later same-formation coord test
    # ran rank1 against the bare mountpoint directory — invisible to peers,
    # "sticky" until reform) otherwise turns into hours of un-attributable
    # coherency FAILs.  Runs before t0 so it never counts against the test's
    # Derived time budget.
    # ccloop c7ee71c6 sess12: mountpoint+fstype alone passes a SHUTDOWN
    # ZOMBIE (fs_shut=1 but still in the mount table — test14 after the
    # 32/disk/caw/mpath spurious shutdown).  A zombie at a coord barrier then stalls
    # every healthy node to the row budget (the all-32 NO_TERMINAL_RECORD
    # cache_coherency rerun).  Require a live readdir of the mount root:
    # a shutdown FS fences it (P-SHUTDOWN-FENCE → EIO) while a healthy
    # node's converge is bounded (P95B/C ≈2s worst case).
    # ccloop c7ee71c6 sess24 — NODE-FAULT PRE-ASSERT.
    #
    # The mount/readdir check below is necessary but NOT sufficient: a node that
    # is permanently DEADLOCKED passes it.  D-BAST-WRITEBACK-ABBA-DEADLOCK was
    # captured live on test27 with mxfs mounted, `ls` answering, mkdir/write/
    # fsync/unlink all working, no BUG/WARNING and no filesystem shutdown -- yet
    # `sync` could never complete (mxfs_dlm_bast_process held the inode lock
    # waiting on a folio lock; writeback held that folio lock waiting on the
    # inode lock).  loadavg 20.4, 21 tasks in D state, unchanged PIDs over many
    # minutes.
    #
    # Barrier criteria need EVERY rank, so one such node makes the board read
    # `FAIL nodes_pass=0/N states:NO_TERMINAL_RECORD=N`.  That happened to SEVEN
    # criteria at once (cache_coherency, strong_consistency, posix_multi,
    # mmap_coherency, zero_silent_loss, dlm_fairness, dlm_membership) while 31 of
    # 32 nodes were healthy -- a board indistinguishable from total filesystem
    # collapse, produced by one wedged node.  dir_reuse_coherency passed
    # throughout, which is what proved the filesystem itself was fine.
    #
    # So the pre-assert now also requires, per node, a `sync` that COMPLETES in
    # bounded time -- the exact operation the deadlock makes impossible, and one a
    # healthy node finishes in milliseconds.  A node failing it is reported as a
    # NODE FAULT, never as a correctness failure of the filesystem.
    #
    # THE PREDICATE IS THE SYNC, NOT THE D-STATE SCAN.  The first cut of this gate
    # also convicted any D-state mxfs/writeback task, and immediately produced a
    # FALSE BLOCK: test26 was blocked for `mxfs-worker[mxfs_pal_cond_timedwait]`,
    # which is simply a worker sitting in the normal, bounded CAW acquire poll.
    # Blocking a healthy cluster is as damaging as the red it was meant to
    # prevent, so D-state details are now collected ONLY as attribution for a node
    # that has already failed the sync bound.
    #
    # Deliberately NOT keyed on loadavg either: high load has many innocent causes
    # and would fail healthy nodes under legitimate work.
    local pa_faults=""
    local pa_d="/tmp/.mxfs_paf.$$"; mkdir -p "$pa_d"
    preassert_probe "${NODES[@]}"
    # SYNC-LIVENESS PASS (separate from the mount pre-assert on purpose).
    #
    # It cannot be folded into the probe above: a wedged `sync` sits in
    # UNINTERRUPTIBLE sleep, so `timeout 12 sync` never returns, the outer ssh is
    # killed, and the node then lands in the mount/readdir bucket with the
    # misleading reason "mxfs not mounted/readable" -- which is exactly what the
    # first attempt at this gate reported for test27.  Run it as its own pass and
    # treat "no verdict came back" as the wedge, because for this probe silence IS
    # the positive result.
    #
    # Each node writes SYNCOK only if sync completed.  Anything else -- partial
    # output, killed ssh, nothing at all -- means it did not.
    #
    # A sync still running at 11 s has its own stack read there, inside the
    # 12 s bound, with every D-state task's (SYNCSTACK lines): the read after
    # the bound came too late on 2/net/mesh/direct4k, where test2's sync had
    # finished one second after the check gave up and the read found nothing
    # blocked (D-2NETMESH-4K-PRE-ROW-SYNC-OVER-12S-NO-DSTATE-DIAG-SB-SUMMARY-LOCK-WAIT).
    local pa_sp=() pa_sn
    for pa_sn in "${NODES[@]}"; do
        ( timeout 20 "$SSH" "$pa_sn" "$PASS" \
            "sync & s=\$!; i=0
             while kill -0 \$s 2>/dev/null && [ \$i -lt 110 ]; do sleep 0.1; i=\$((i+1)); done
             if kill -0 \$s 2>/dev/null; then
                 echo SYNCSTACK sync[\$s][\$(cat /proc/\$s/wchan 2>/dev/null)] \$(sed -n 's/^\\[<0>\\] //p' /proc/\$s/stack 2>/dev/null | head -14 | tr '\n' '<')
                 for dp in \$(ps -eo stat,pid --no-headers 2>/dev/null | awk '\$1 ~ /^D/ {print \$2}'); do
                     [ \"\$dp\" = \"\$s\" ] && continue
                     echo SYNCSTACK \$(cat /proc/\$dp/comm 2>/dev/null)[\$dp][\$(cat /proc/\$dp/wchan 2>/dev/null)] \$(sed -n 's/^\\[<0>\\] //p' /proc/\$dp/stack 2>/dev/null | head -14 | tr '\n' '<')
                 done
                 i=0; while kill -0 \$s 2>/dev/null && [ \$i -lt 10 ]; do sleep 0.1; i=\$((i+1)); done
             fi
             kill -0 \$s 2>/dev/null || { wait \$s && echo SYNCOK; }" > "$pa_d/$pa_sn" 2>/dev/null ) &
        pa_sp+=($!)
    done
    for pa_sn in "${NODES[@]}"; do wait; done 2>/dev/null
    for pa_sn in "${NODES[@]}"; do
        grep -q SYNCOK "$pa_d/$pa_sn" 2>/dev/null && continue
        # Attribution for the wedge, best-effort and non-blocking: read the
        # D-state MXFS/writeback tasks. Collected only for a node ALREADY
        # convicted by the sync bound -- a D-state mxfs worker on its own is
        # normal (mxfs_pal_cond_timedwait is just the bounded CAW acquire poll),
        # and convicting on it FALSE-BLOCKED healthy test26 on the first attempt.
        local pa_diag
        pa_diag=$(timeout 20 "$SSH" "$pa_sn" "$PASS" \
            "for dp in \$(ps -eo stat,pid --no-headers 2>/dev/null | awk '\$1 ~ /^D/ {print \$2}'); do
                 dc=\$(cat /proc/\$dp/comm 2>/dev/null)
                 case \"\$dc\" in
                     *mxfs*|flush-*|sync|*xfsaild*|jbd2*|kworker*)
                         st=\$(sed -n 's/^\\[<0>\\] //p' /proc/\$dp/stack 2>/dev/null | head -4 | tr '\n' '<')
                         sub=other
                         case \"\$st\" in
                             *ext4*|*jbd2*) sub=EXT4-ROOTDISK ;;
                             *mxfs*|*xfs_*) sub=MXFS ;;
                         esac
                         echo \$dc{\$sub}[\$(cat /proc/\$dp/wchan 2>/dev/null)]\$st ;;
                 esac
             done" 2>/dev/null | sort -u | tr '\n' ',' | sed 's/,$//')
        pa_faults="$pa_faults ${pa_sn}:sync-wedged[${pa_diag:-no-diag}]"
    done
    rm -rf "$pa_d"
    if [ -n "$pa_faults" ]; then
        # The wedge's own tags decide what it says about MXFS: a task wedged in
        # MXFS is a stability FAIL; a wedge only in the node's own root disk is
        # the rig; anything else is not known yet.
        local pa_outcome=INCOMPLETE
        case "$pa_faults" in
            *"{MXFS}"*) pa_outcome=FAIL ;;
            *"{other}"*|*no-diag*) pa_outcome=INCOMPLETE ;;
            *"{EXT4-ROOTDISK}"*) pa_outcome=INFRA ;;
        esac
        record "$name" BLOCKED "node-fault" \
            "NODE FAULT (not a filesystem verdict):$pa_faults — a node cannot complete sync and/or has a task wedged in D state. READ THE {sub} TAG BEFORE BLAMING MXFS: {EXT4-ROOTDISK} means the wedge is in the NODE OWN root filesystem (ext4/jbd2 on dm-0), i.e. host storage, and MXFS is not in the path at all — sess376 saw exactly that and it is the documented host-rig degradation class (see D-DIR-REUSE-COHERENCY-32-FLAKY). {MXFS} is the one that implicates the filesystem; cf. D-BAST-WRITEBACK-ABBA-DEADLOCK. Every barrier criterion would report NO_TERMINAL_RECORD on ALL nodes because one rank can never reach a barrier; BLOCKED so that is not recorded as a correctness failure. Recover the node (virsh destroy+start) and re-run." \
            0 "$real_budget" "$pa_outcome"
        echo "  BLOCK $name  (node fault:$pa_faults)"
        rm -rf "$tmpd"
        return 1
    fi
    if ! preassert_record "$name" "$real_budget"; then
        rm -rf "$tmpd"
        return 1
    fi
    i=0

    mark_row_start "${NODES[@]}"
    t0=$(date +%s)
    # TERMINAL-RECORD GUARANTEE (sess384, D-CRASH-CONSISTENCY-NO-TERMINAL-
    # RECORD-CAPTURE-374).  Each node is told the exact wall-clock instant this
    # harness will SIGKILL its ssh, minus a reporting reserve, so its barriers
    # and its watchdog can emit a terminal record BEFORE the kill instead of
    # dying mute.  Nothing here widens a budget: the kill box is still $tt.
    #
    # The reserve must cover NTP offset + barrier poll granularity + scheduling
    # delay + the write/flush of one line.  4s flat, but never more than a third
    # of a short criterion's budget (a 10s row must not hand 40% of itself away).
    local reserve_ms=4000
    [ $(( tt * 1000 / 3 )) -lt "$reserve_ms" ] && reserve_ms=$(( tt * 1000 / 3 ))
    [ "$reserve_ms" -lt 1500 ] && reserve_ms=1500
    local spool="/run/mxfs-suite/$RUN_ID.$name.result"
    for n in "${NODES[@]}"; do
        i=$((i+1))
        # Reusable diagnostic hook: MXFS_STRACE_RANK=<i> [MXFS_STRACE_OUT=<path>]
        # wraps just that rank's worker in strace (-e trace=%file) to catch
        # the exact pathname syscall/errno a specific test rank hits. Inert
        # unless MXFS_STRACE_RANK is set — safe to leave in dispatch.
        local runcmd="bash $script '$MNT'"
        if [ -n "${MXFS_STRACE_RANK:-}" ] && [ "$i" = "${MXFS_STRACE_RANK}" ]; then
            runcmd="strace -ff -ttt -T -s 256 -e trace=%file -o ${MXFS_STRACE_OUT:-/tmp/drc_strace} -- $runcmd"
        fi
        # The deadline is computed per node, immediately before that node's own
        # `timeout` starts, so ssh connect latency is charged against the budget
        # exactly as the kill box charges it.
        local dl_ms=$(( $(date +%s%3N) + tt * 1000 ))
        # The exit status of `timeout` is what tells the aggregator WHY a node
        # produced no record (124/137 killed at the budget vs 255 transport vs a
        # plain non-zero exit).  The old form piped straight into grep, so the
        # pipeline status was grep's and that evidence was thrown away.
        ( nrc=0
          timeout --kill-after=3 "$tt" "$SSH" "$n" "$PASS" \
            "MXFS_NODES=$N MXFS_RANK=$i MXFS_CONFIG=$CONFIG MXFS_CONFIG_SLUG=$CFG_SLUG MXFS_DEV='$DEV' \
             MXFS_EXPECT_FSTYPE=$fstype MXFS_FS_LABEL=$CFG_SLUG MXFS_MARKER='$MARKER' \
             MXFS_COORD_BROKER=$BROKER MXFS_COORD_PREFIX=$prefix COORD_TIMEOUT=$ct \
             MXFS_DEADLINE_MS=$dl_ms MXFS_RESERVE_MS=$reserve_ms MXFS_SPOOL='$spool' \
             CHK_MXFS='$NODE_TOOLS/chk_mxfs' \
             ${MXFS_TEST_ENV:-} \
             MXFS_BOARD_RUN=$([ -z "$VARIANT" ] && echo 1 || echo 0) \
             $runcmd" > "$tmpd/$n.raw" 2>&1 || nrc=$?
          printf '%s\n' "$nrc" > "$tmpd/$n.rc"
          grep -vE '^Warning:|^Unauthorized|^If you' "$tmpd/$n.raw" > "$tmpd/$n" ) &
        pids+=($!)
    done
    local rc=0
    for pid in "${pids[@]}"; do wait "$pid" || rc=1; done
    t1=$(date +%s); elapsed=$(( t1 - t0 ))

    # Aggregate: PASS iff every node printed RESULT: PASS.  Beyond the raw
    # pass count, tally which TERMINAL STATE each non-passing node hit — a
    # single hung syscall cascading into peers reporting ABORTED_BY_PEER (or
    # BARRIER_TIMEOUT, if a peer's own hang-detection didn't catch it first)
    # must not read the same as N independent correctness failures (GPT
    # consult 2026-07-11; see ccmemory
    # docs/rulings/dir-reuse-32-architectural-review.md).
    local npass=0 fail_reason="" saw_noresult=0 n line status rank1_measured="" faildist="" stall_max=0
    # sess23: also keep the FIRST FAILING node's measured= values.  The cell
    # used to show rank 1's numbers regardless of verdict, so a FAIL displayed a
    # PASSING node's counts (state.md: "nodes_pass=31/32 states:FAIL=1 next to
    # measured= values taken from a passing node").  Live cost: a real
    # dir_reuse_coherency failure reported checks=51 passed=50 failed=1 with NO
    # indication of WHICH check failed, even though the node-side finish() had
    # named it in its reason — the aggregate simply threw the failing node's
    # numbers away.
    local fail_measured=""
    # Initialize with =() — `local -A x` alone leaves the array UNSET, and
    # under set -u `${#x[@]}` on an unset array is a fatal "unbound variable"
    # (the bash 4.4 set -u exemption covers ${x[@]}, not ${#x[@]}).  Measured
    # sess386: a failing node whose reason carried no step= breadcrumb killed
    # the whole sweep at the aggregation step and the row's result was lost.
    local -A state_count=()
    local -A step_count=()
    # sess567 (D-0939 item 4): records that LOST source precedence.  See the
    # note at the selection below — precedence decides the status, it must not
    # delete the evidence.
    local -A superseded=()
    local sup_reason=""

    # DELIVERY PATH 2 of 3 (sess384): fetch the node-local terminal spool for any
    # node whose stdout carries no record.  ssh block-buffering has been measured
    # to LOSE unflushed stdout when the kill lands (both prior all-32 events
    # recorded tail:<empty> on every node), so a record the node genuinely wrote
    # can still be sitting on that node.  Runs before the aggregation decides
    # anything, and only when something is actually missing.
    local sn need_spool=0
    for sn in "${NODES[@]}"; do
        grep -qE '^RESULT:' "$tmpd/$sn" 2>/dev/null || need_spool=1
    done
    if [ "$need_spool" = 1 ]; then
        for sn in "${NODES[@]}"; do
            grep -qE '^RESULT:' "$tmpd/$sn" 2>/dev/null && continue
            ( timeout 20 "$SSH" "$sn" "$PASS" "cat '$spool' 2>/dev/null" 2>/dev/null \
                | grep -E '^RESULT:' | tail -1 >> "$tmpd/$sn" ) &
        done
        wait
    fi

    for n in "${NODES[@]}"; do
        # SOURCE PRECEDENCE, not line order (sess384).  A watchdog fallback and a
        # real test verdict can both be present; `tail -1` would let a late
        # BUDGET_EXHAUSTED bury an earlier, far more specific SYSCALL_HANG.
        # Order: the test's own record, then this node's watchdog, then any
        # untagged legacy record (tests that print RESULT directly).
        line=$(grep -E '^RESULT:' "$tmpd/$n" 2>/dev/null | grep -m1 'src=test')
        [ -n "$line" ] || line=$(grep -E '^RESULT:' "$tmpd/$n" 2>/dev/null | grep -m1 'src=watchdog')
        [ -n "$line" ] || line=$(grep -E '^RESULT:' "$tmpd/$n" 2>/dev/null | tail -1)
        if [ -z "$line" ]; then
            # DELIVERY PATH 3 of 3: synthesize from `timeout`'s exit status.  This
            # is the only path that cannot fail, because it runs outside the ssh
            # session — no node-side mechanism can guarantee delivery ahead of an
            # external SIGKILL.  It replaces the undifferentiated
            # NO_TERMINAL_RECORD that said nothing about which of these happened.
            local nrc; nrc=$(cat "$tmpd/$n.rc" 2>/dev/null)
            case "$nrc" in
                124|137) status=BUDGET_EXHAUSTED ;;
                255)     status=TRANSPORT_ERROR ;;
                '')      status=NO_TERMINAL_RECORD ;;
                *)       status=MISSING_TERMINAL_RECORD ;;
            esac
            saw_noresult=1
            fail_reason="$fail_reason $n:$status:rc=${nrc:-?}(tail:$(tail -1 "$tmpd/$n" 2>/dev/null))"
        else
            status=$(awk '{print $2}' <<<"$line")
            if [ "$status" = PASS ]; then
                npass=$((npass+1))
            else
                fail_reason="$fail_reason $n:$status:$(echo "$line"|field reason)"
                # The node now REPORTS its own budget exhaustion / hang instead of
                # dying mute, so the leftover-kill sweep below can no longer key
                # off "no record at all" — without this the still-running workload
                # would hammer the FS through every later criterion, which is the
                # exact cascade the sweep was written to stop.
                case "$status" in
                    # DROPCACHES_HUNG: dir_reuse_coherency's drop_caches overran and may still run
                    BUDGET_EXHAUSTED|SYSCALL_HANG|BARRIER_TIMEOUT|DROPCACHES_HUNG) saw_noresult=1 ;;
                esac
                # sess567 (D-0939 item 4): PRECEDENCE MUST NOT MEAN DELETION.
                #
                # The selection above is right about which record names the
                # STATUS.  It was also, silently, deciding which record the
                # board gets to SEE at all, and the two are not the same job.
                #
                # Measured case: on 2026-09-05 dir_reuse_coherency, test2
                # emitted BOTH
                #   RESULT: BUDGET_EXHAUSTED | src=watchdog | ... report_s=115
                #           elapsed_s=116 | reason=step=drc r2 r2 content sample
                #   RESULT: BARRIER_TIMEOUT  | src=test     | reason=round=2
                #           barrier=drc_r2_vr
                # and only the second reached the board.  The run was pacing
                # ~58 s per round against a 100 s budget for 8 rounds, so the
                # reporting budget expired DURING round 2 and both nodes then
                # recorded a barrier timeout without either actually waiting on
                # an absent peer.  The barrier timeouts were the CONSEQUENCE;
                # the pace failure was the event.  Four sessions read that
                # reason string and formed hypotheses about which node arrived
                # late at a rendezvous, because the one datum that named the
                # real event had been dropped from it.
                #
                # Carry it instead.  This goes into `measured`, not into
                # fail_reason: fail_reason is capped at 400 chars and at 32
                # nodes that cap is what truncated the breadcrumb in the first
                # place — the same reason the sess384 step census lives here.
                # Nothing about the chosen status changes, so a watchdog
                # BUDGET_EXHAUSTED still cannot bury a specific SYSCALL_HANG.
                local other ost
                while IFS= read -r other; do
                    [ "$other" = "$line" ] && continue
                    ost=$(awk '{print $2}' <<<"$other")
                    [ -z "$ost" ] && continue
                    [ "$ost" = "$status" ] && continue
                    superseded["$ost"]=$(( ${superseded["$ost"]:-0} + 1 ))
                    [ -n "$sup_reason" ] || \
                        sup_reason="$n:$ost:$(echo "$other" | field reason)"
                done < <(grep -E '^RESULT:' "$tmpd/$n" 2>/dev/null)
            fi
            # rank 1 is NODES[0]; its own measured= payload (e.g. fio_perf's
            # AGGREGATE seqW/seqR/randW/randR figures) is real per-test detail
            # that the generic nodes_pass=N/N summary below would otherwise
            # discard entirely.
            [ "$n" = "${NODES[0]}" ] && rank1_measured=$(echo "$line" | field measured)
            # The worst operation stall any node reported: the board holds it to
            # the release policy's stall limit (tools/criteria.py), so it must
            # survive the aggregation whichever node measured it.
            local nstall
            nstall=$(echo "$line" | field measured | sed -n 's/.*max_stall_ms=\([0-9]*\).*/\1/p')
            [ -n "$nstall" ] && [ "$nstall" -gt "$stall_max" ] && stall_max=$nstall
            if [ "$status" != PASS ] && [ -z "$fail_measured" ]; then
                fail_measured="$n:$(echo "$line" | field measured)"
            fi
            # sess43: the per-node FAILED-CHECK COUNT distribution.  Showing
            # only first_fail + rank1 hid whether a failure was uniform
            # ("every node failed the same 1 check" = a shared/coordinated
            # object) or concentrated ("one node failed 16" = that node's
            # own artifacts).  Those two shapes need opposite
            # investigations, and the Aug-1 23:32 cache_coherency incident
            # could not be told apart afterwards because only test1's
            # numbers survived.  Recorded as a compact histogram.
            if [ "$status" != PASS ]; then
                local nf
                nf=$(echo "$line" | field measured | sed -n 's/.*failed=\([0-9]*\).*/\1/p')
                [ -n "$nf" ] && faildist="$faildist $nf"
                # sess384 STEP CENSUS.  fail_reason is capped at 400 chars, which
                # at 32 nodes keeps about six of them -- so the per-node step
                # breadcrumb, the whole point of the terminal-record guarantee,
                # was being truncated away exactly when it matters most.  Tally
                # it instead: "steps[pm barrier clean=31,injected-stall=1]" is
                # the shape a human needs -- 31 nodes parked at one barrier and
                # ONE somewhere else names the node to investigate.
                local stp
                stp=$(echo "$line" | field reason | sed -n 's/^step=\(.*\) report_s=.*/\1/p')
                [ -n "$stp" ] && step_count["$stp"]=$(( ${step_count["$stp"]:-0} + 1 ))
            fi
        fi
        state_count["$status"]=$(( ${state_count["$status"]:-0} + 1 ))
    done
    # Budget cascade guard (sess8 a9a03929, run104): a timed-out node-side test
    # SURVIVES the local `timeout` (killing the ssh client does not kill the
    # remote bash), and keeps hammering the FS through every subsequent test —
    # run104: dir_reuse still at r18@1018s poisoned fence/fault/soak/tds into
    # 0/8 cascade FAILs.  The timeout stays a FAIL for THIS test (budget); this
    # just kills the leftovers so the NEXT test's result is valid.
    if [ "$saw_noresult" -eq 1 ]; then
        local kn ccsel
        # The census reads only the markers this row wrote.  The ring keeps
        # every earlier row's of this boot, and its newest one credited a row
        # whose ranks wrote none with a phase they never reached
        # (D-RUN-SH-TIMEOUT-CENSUS-READS-AN-EARLIER-ROWS-PHASE-MARKER-FROM-THE-BOOTS-RING),
        # so it starts at the row's own kernel-log mark (mark_row_start); a
        # node whose ring no longer holds that mark is read as nomark.
        # MXFS_CENSUS_SINCE_ROW=0 reads the whole ring, as before: the control
        # of that fix.
        if [ "${MXFS_CENSUS_SINCE_ROW:-1}" = 0 ]; then
            ccsel="dmesg | grep -o 'mxfs-CCph rank=[0-9]* PHASE=[a-z0-9-]*' | tail -1"
        elif [ -z "$ROW_MARK" ]; then
            ccsel="echo 'mxfs-CCph rank=- PHASE=nomark'"
        else
            ccsel="dmesg | awk -v m='$ROW_MARK' 'index(\$0, m) { seen = 1; last = \"\"; next } seen && match(\$0, /mxfs-CCph rank=[0-9]* PHASE=[a-z0-9-]*/) { last = substr(\$0, RSTART, RLENGTH) } END { if (!seen) print \"mxfs-CCph rank=- PHASE=nomark\"; else if (last != \"\") print last }'"
        fi
        for kn in "${NODES[@]}"; do
            # pkill the script, then fuser -k -m the mount: the script's
            # CHILDREN (a mid-flight rm -rf) survive the pkill and keep
            # hammering the FS (run108: test7's leftover rm died on an AG
            # acquire rc=-110 -> error-path shutdown -> poisoned fence/
            # fault/tds).  Between suite tests nothing legitimate holds
            # files under $MNT, so the -m kill is safe.
            #
            # sess45 (D-CRASH-CONSISTENCY-32-NOTERMINAL-354): ALSO capture the
            # node's LAST kmsg phase marker at kill time.  A NO_TERMINAL node's
            # captured stdout tail is unreliable (ssh block-buffering loses
            # unflushed output when the kill lands — both recorded all-32
            # NOTERMINAL events show tail:<empty> on every node), but the
            # suite's `mxfs-CCph rank=N PHASE=x` /dev/kmsg markers are flushed
            # instantly.  The last marker names the phase each node was IN
            # when the budget fired — the difference between "stuck at launch",
            # "slow in datawrite" and "slow in cold verify", which need three
            # different investigations.
            # sess445: `pkill -f '$script'` matched the remote shell's OWN
            # command line (it carries the script path) and killed it before
            # dmesg ran — every .ccph came back empty and /tmp/ccph_last was
            # never created (proven on test1 after the 0.51.0 board).  The
            # bracketed first character makes the pattern not match itself.
            # The kill runs only while $MNT is in /proc/mounts: on a node whose
            # volume is already gone (unmounted by the row, or shut down and
            # torn down) fuser -m names every user of the root filesystem and
            # SIGKILLs sshd with them
            # (D-RUN-SH-TIMEOUT-KILL-FUSER-ON-AN-UNMOUNTED-MNT-KILLS-ROOT-FS-USERS).
            # /proc/mounts and not mountpoint -q, as the teardown above reads it:
            # a stat of a quarantined mount's root answers ESTALE.  The text is
            # tests/lib/fuser_guard.sh fuser_inmounts_cmd's, so
            # tests/fuser_guard_lap.sh HELPER=inmounts exercises what is sent here.
            # MXFS_TIMEOUT_KILL_MOUNT_GUARD=0 kills unguarded, as before: the control.
            tkill=$(fuser_inmounts_cmd "$MNT")
            ( ssh_node "$kn" "pkill -f -- '[${script:0:1}]${script:1}' 2>/dev/null; $ccsel > /tmp/ccph_last 2>/dev/null; sleep 1; $tkill cat /tmp/ccph_last 2>/dev/null; true" 2>/dev/null | tail -1 > "$tmpd/$kn.ccph" ) &
        done
        wait
        echo "    (killed leftover $name processes on all nodes after timeout)"
        # Compact last-phase census across nodes -> appended to the reason so
        # the criteria history self-diagnoses the stuck phase distribution.
        local pc_phase pc_summary=""
        local -A pc_count=()
        for kn in "${NODES[@]}"; do
            pc_phase=$(sed -n 's/.*PHASE=//p' "$tmpd/$kn.ccph" 2>/dev/null | head -1)
            [ -z "$pc_phase" ] && pc_phase="none"
            pc_count["$pc_phase"]=$(( ${pc_count["$pc_phase"]:-0} + 1 ))
        done
        for pc_phase in "${!pc_count[@]}"; do
            pc_summary="$pc_summary${pc_summary:+,}${pc_phase}=${pc_count[$pc_phase]}"
        done
        [ -n "$pc_summary" ] && fail_reason="$fail_reason last_phase_census[$pc_summary]"
    fi
    # Clean up retained state.  sess24: also sweep this test's own subtree with a
    # real idle window -- the old `-W 2` frequently returned before the broker had
    # delivered everything, which is how 120k messages accumulated.
    timeout 20 mosquitto_sub -h "$BROKER" -t "$prefix/#" --remove-retained -W 6 >/dev/null 2>&1

    local agg measured statebrk="" st
    for st in "${!state_count[@]}"; do
        [ "$st" = PASS ] && continue
        statebrk="$statebrk${statebrk:+,}${st}=${state_count[$st]}"
    done
    measured="nodes_pass=$npass/$N"
    [ -n "$statebrk" ] && measured="$measured states:$statebrk"
    # sess43: stamp the HOST load with every result.  These 32 guests share
    # one hypervisor, and pace-sensitive criteria are modulated by it:
    # dir_reuse_coherency measured 8-10 rounds/100s at host load 11-17 and
    # 5-7 rounds on the SAME build hours later at load 28-30 (guest load
    # stayed <1 but steal climbed) — enough to cross its 8-round floor by
    # itself.  Without this stamp a pace result cannot be compared against
    # another, and A/B arms run under drifting load are worthless.
    local hload
    hload=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null)
    [ -n "$hload" ] && measured="$measured hostload=$hload"
    measured="$measured$(host_sample_measured)"
    HOST_SAMPLE_OUT=""; HOST_SAMPLE_STOP=""; HOST_SAMPLE_PID=""
    # Prefer the FAILING node's numbers when the aggregate is a failure — those
    # are the ones a human needs; rank 1's are only meaningful on a clean run.
    if [ "$npass" -ne "$N" ] && [ -n "$fail_measured" ]; then
        measured="$measured first_fail[$fail_measured]"
        [ -n "$rank1_measured" ] && measured="$measured rank1[$rank1_measured]"
        # failed-check histogram across the failing nodes: "1x31,16x1" reads
        # as "31 nodes failed 1 check, one node failed 16".
        if [ -n "$faildist" ]; then
            local hist
            hist=$(printf '%s\n' $faildist | sort -n | uniq -c \
                   | awk '{printf "%s%sx%s", (NR>1?",":""), $2, $1}')
            [ -n "$hist" ] && measured="$measured faildist[$hist]"
        fi
        # sess384: where each non-passing node WAS, as a census (see above).
        if [ "${#step_count[@]}" -gt 0 ]; then
            local sk stephist=""
            for sk in "${!step_count[@]}"; do
                stephist="$stephist${stephist:+,}${sk}=${step_count[$sk]}"
            done
            measured="$measured steps[$stephist]"
        fi
        # sess567 (D-0939 item 4): the records that LOST source precedence.  A
        # pace failure reported to the board as a rendezvous fault is
        # unreadable without them, which is exactly how this one stayed
        # misdiagnosed across four sessions.
        if [ "${#superseded[@]}" -gt 0 ]; then
            local uk suphist=""
            for uk in "${!superseded[@]}"; do
                suphist="$suphist${suphist:+,}${uk}=${superseded[$uk]}"
            done
            measured="$measured alsorecorded[$suphist]"
            [ -n "$sup_reason" ] && \
                measured="$measured alsoreason[${sup_reason:0:200}]"
        fi
    elif [ -n "$rank1_measured" ]; then
        measured="$measured $rank1_measured"
    fi
    [ "$stall_max" -gt 0 ] && measured="$measured max_stall_ms=$stall_max"
    if [ "$npass" -eq "$N" ]; then
        agg=PASS
    elif [ "${state_count[INFRA]:-0}" -gt 0 ] \
            && [ $(( npass + ${state_count[INFRA]:-0} )) -eq "$N" ]; then
        # every node that did not pass proved the rig could not run the test
        # (tests/suite/lib.sh finish_state INFRA): not a verdict on MXFS
        agg=INFRA
        fail_reason="${fail_reason## }"
    else
        agg=FAIL
        fail_reason="${fail_reason## }"
    fi
    printf "  %-5s %s  (%s) [%ss/%ss]\n" "$agg" "$name" "$measured" "$elapsed" "$real_budget"
    # sess392: MXFS_KEEP_ARTIFACTS=1 keeps the per-node raw output (and the
    # kernlog pull) for PASSING rows too — the per-node walls of a passing
    # rsync_paired are the 2x shared-vs-exclusive pace evidence at 25 AGs.
    # Recorded after the artifact pull, so the result names the evidence
    # directory it can be checked against.
    if [ "$agg" != PASS ] || [ -n "${MXFS_KEEP_ARTIFACTS:-}" ]; then
        pull_row_artifacts "$name" "$tmpd" "${NODES[@]}"
    fi
    record "$name" "$agg" "$measured" "${fail_reason:0:400}" "$elapsed" "$real_budget"
    rm -rf "$tmpd"
}

# mark_row_start <node>...: each node stamps the row's start on its own clock
# (/root/.mxfs_row_mark), so the artifact pull takes the files the row wrote
# and none an earlier row or boot left behind; and in its kernel log with a
# line no other row writes (ROW_MARK), so the timeout census reads the phase
# markers the row wrote and none an earlier row of this boot left.
mark_row_start() {
    local cn
    ROW_MARK="mxfs-rowmark ${RUN_ID}-$(date +%s%N)"
    for cn in "$@"; do
        ssh_node "$cn" "touch /root/.mxfs_row_mark; echo '$ROW_MARK' > /dev/kmsg" > /dev/null 2>&1 &
    done
    wait
}

# pull_row_artifacts <name> <scratch dir> <node>...: every node's kernel log and
# the files the row left on the node, into /mxfs/evidence/run_<name>_<run id>/;
# sets RECORD_EVIDENCE to that directory.
pull_row_artifacts() {
    local name=$1 tmpd=$2 cn art af sel
    shift 2
    # sess10(a9a03929): capture every node's CURRENT-BOOT kernel log at
    # the failure — VM destroy at the next cycle loses the runtime
    # journal, which is how r8's forensics were nearly lost (recovered
    # only via the test's own /root snapshots).
    # sess3 (ccloop 46efd8b6): dmesg FIRST, journalctl only as fallback.
    # journald rotates in ~85s under probe volume AND rate-limits kmsg
    # ingestion, so `journalctl -k` LOST the 'XFS ... Shutting down
    # filesystem' alert 2.5 min after it fired — two sessions hunted a
    # "silent" shutdown that was only silent in the artifacts.  The 16M
    # dmesg ring retains everything.
    for cn in "$@"; do
        ssh_node "$cn" "dmesg -T 2>/dev/null || journalctl -k -b 0 --no-pager" \
            > "$tmpd/kernlog_$cn" 2>/dev/null &
    done
    wait
    # sess13: pull the drc raw-block bins + dmesg snapshots (written to
    # /root/drc_blkdump_* at RDMISS) into the artifact BEFORE the next VM
    # recycle wipes them — the iter4 round-3 forensics were lost exactly
    # this way (journald also rotates in ~85s under probe volume, so the
    # kernlog pull above misses early rounds).  base64 shields the tar
    # stream from ssh_node's line filter.  A failing fsx check keeps its
    # log as /root/fsx.<seed>.<ops>.log and fsx's own .fsxlog/.fsxops/.fsxgood
    # in /root/fsx.<seed>.<ops>.d/ (tests/suite/fsx.sh), and only this pull
    # brings them into the run's evidence.  guard_census leaves the census that
    # names each unclassified guard in /root/guard_census.txt for the same reason
    # (D-GUARD-CENSUS-ROW-KEEPS-NO-RECORD-OF-WHICH-GUARDS-IT-FOUND).
    # Only what the row wrote: the node's /root keeps every earlier row's and
    # boot's files, and a pull by name alone copied a dmesg_at_fail.txt of
    # August into an October run's evidence, its old-build corruption line
    # read as that run's
    # (D-DIRENT-DURABILITY-CAPTURE-COPIES-STALE-DMESG-AT-FAIL-FROM-EARLIER-BOOTS).
    # The row's start mark is the node's own (mark_row_start), so no clock is
    # compared across hosts.  MXFS_PULL_SINCE_ROW=0 pulls every such file,
    # whatever its age, as before: the control of that fix.  Its selection
    # is the old one exactly: ls exits 2 when only one of the two globs
    # matches, and the old pull ignored that status and took what matched,
    # so the control's assignment must not fail the && chain either.
    if [ "${MXFS_PULL_SINCE_ROW:-1}" = 0 ]; then
        sel="{ f=\$(ls -d drc_* fsx.*.log 2>/dev/null); true; }"
    else
        sel="[ -e .mxfs_row_mark ] && f=\$(find . -maxdepth 3 \\( -path './drc_*' -o -name 'fsx.*.log' -o -path './fsx.*.d/*' -o -name 'guard_census.txt' \\) -type f -newer .mxfs_row_mark 2>/dev/null | sed 's,^\\./,,')"
    fi
    for cn in "$@"; do
        ssh_node "$cn" "cd /root 2>/dev/null && $sel && [ -n \"\$f\" ] && tar -cf - \$f 2>/dev/null | base64" \
            | base64 -d 2>/dev/null | tar -xf - -C "$tmpd" --transform "s,^,${cn}_," 2>/dev/null &
    done
    wait
    # sess465: the artifact lives in the TREE (the source-tree rule), not /tmp, and the
    # printed path is the one that survives.  Before this the log said
    # 'logs: $tmpd' and then deleted $tmpd, keeping only an uncompressed
    # copy in /tmp (378 MB for one 8-node failure; gone on a host
    # reboot).  Kernel logs are gzipped in parallel — a 32-node pull is
    # ~600 MB raw, ~35 MB compressed; everything else is copied as is.
    art="/mxfs/evidence/run_${name}_${RUN_ID}"
    mkdir -p "$art"
    for cn in "$@"; do
        [ -s "$tmpd/kernlog_$cn" ] && gzip -1 -c "$tmpd/kernlog_$cn" > "$art/kernlog_$cn.gz" &
    done
    wait
    for af in "$tmpd"/*; do
        case "$(basename "$af")" in kernlog_*) ;; *) cp -r "$af" "$art/" 2>/dev/null ;; esac
    done
    echo "    logs: $art"
    RECORD_EVIDENCE="${art#"$REPO"/}"
}

# Emit one TSV line per matrix test: cat \t transport \t name \t coord \t min \t max \t budget \t scale
mapfile -t ROWS < <("$CRITPY" rows)
# A host-coordinated row (coord=host, crash_audit) tears the cluster down by
# contract and leaves its re-forming to the next run's prep (run_host's header),
# so it runs after every other row, in the board's order among themselves.  A
# row added to the board after it ran on the cluster it had left down and
# measured nothing: sustained_io, INCOMPLETE, run 20261030T045150Z-g2c
# (D-RUNSH-ROWS-AFTER-CRASH-AUDIT-RUN-ON-THE-CLUSTER-IT-LEFT-DOWN).
mapfile -t ROWS < <(printf '%s\n' "${ROWS[@]}" | awk -F'\t' 'NF && $4 != "host"'; printf '%s\n' "${ROWS[@]}" | awk -F'\t' 'NF && $4 == "host"')

ran=0; skipped=0; pending=0
in_only() {
    [ "${#ONLY[@]}" -eq 0 ] && return 0
    local x; for x in "${ONLY[@]}"; do [ "$x" = "$1" ] && return 0; done
    # chk_clean's release verdict needs the coverage witness that alloc_witness
    # seals under the SAME run id (/mxfs/evidence/alloc_witness/<run>/witness.txt).
    # A chk_clean run without it grades its CLEAN audit INDETERMINATE and FAILs
    # ("no sealed witness for run ..."; measured 2026-09-29 on a 4/net/mesh/direct lap of
    # chk_clean alone), and the flake window then counts a clean platter as a
    # fault of the filesystem.  So asking for chk_clean asks for alloc_witness
    # too; the matrix order runs it first.
    if [ "$1" = alloc_witness ]; then
        for x in "${ONLY[@]}"; do [ "$x" = chk_clean ] && return 0; done
    fi
    # dirent_type_integrity grades the kernel-log window dirent_durability
    # opens (MXFS_DIRENT_WINDOW, tests/suite/dirent_type_integrity.sh): asked
    # for alone it found no marker and FAILed 0/4, a verdict about nothing
    # (D-WINDOW-LAPS-RAN-DIRENT-TYPE-INTEGRITY-WITHOUT-DIRENT-DURABILITY).  So
    # asking for it asks for dirent_durability too; the matrix order runs it first.
    # MXFS_ONLY_DIRENT_PAIR=0 leaves dirent_durability out, as before: the
    # control (a variant, tests/lib/run_variant.sh; tests/dirent_window_pair_lap.sh).
    # dirent_publish_integrity grades the same window (tests/suite/
    # dirent_publish_integrity.sh:52-66) and failed the same way, 0/2 'could not
    # locate this run's dirent window', run after three other rows with no
    # dirent_durability on that module load
    # (D-DIRENT-PUBLISH-ROW-FINDS-NO-WINDOW-MARKER-AFTER-OTHER-ROWS); asking for
    # it asks for dirent_durability too, which the manifest runs first (P6 < P8).
    if [ "$1" = dirent_durability ] && [ "${MXFS_ONLY_DIRENT_PAIR:-1}" != 0 ]; then
        for x in "${ONLY[@]}"; do
            [ "$x" = dirent_type_integrity ] && return 0
            [ "$x" = dirent_publish_integrity ] && return 0
        done
    fi
    return 1
}

# applicable: is this matrix row going to be run under (CONFIG, ONLY)?
applicable() {  # cat tr name coord minn maxn
    local cat="$1" tr="$2" name="$3" minn="$5" maxn="$6"
    # prep_cluster is handled specially before this loop (marker check /
    # forced prep), never dispatched as a normal test -- exclude it here so
    # reset_pending's PENDING-marker lifecycle doesn't touch it.
    [ "$name" = "prep_cluster" ] && return 1
    in_only "$name" || return 1
    config_applies "$tr" || return 1
    [ "$N" -ge "$minn" ] || return 1
    [ "$maxn" -eq 0 ] || [ "$N" -le "$maxn" ] || return 1
    [ -f "$REPO/tests/$cat/$name.sh" ] || return 1
    [ "$CFG_BASELINE" = 1 ] && ! xfs_applicable "$name" && return 1
    return 0
}

# BEFORE anything runs (and before cluster prep), mark the ENTIRE set of tests
# this invocation will run as PENDING with a "running <run_id>" marker — the
# full suite for a full run, or just the named subset for a partial run.
# tools/criteria.py then shows ⏳ PENDING for every to-be-run test from the moment the
# run starts until each one finishes, instead of leaving last run's PASS/FAIL
# on screen.
#
# PENDING is a LIVE-RUN state only.  A cell must never stay PENDING once no
# run.sh is executing: a run that started a test and died before recording
# (wedge, timeout kill, operator kill) FAILED that test.  Three pieces enforce
# this lifecycle:
#   1. reset_pending writes {status:PENDING, reason:"running <run_id>"} markers
#      (not cell deletion — a deleted cell rendered PENDING forever).
#   2. finalize_pending (EXIT trap) converts any of THIS run's still-PENDING
#      markers to FAIL when run.sh exits for any trap-able reason (normal end,
#      `timeout` TERM, ^C).  On a completed run every test already recorded
#      over its marker, so it is a no-op.
#   3. fail_stale_pending heals markers left by a kill -9 (trap never ran): the
#      flock above serializes runs, so at startup EVERY pre-existing
#      running-marker belongs to a dead run — convert them all to FAIL.
#      A group run heals its own configuration's column only: other groups'
#      runs are live beside it, and it holds its configuration's lock, so the
#      markers in that column are the only ones it knows to be dead.
fail_stale_pending() {
    # a run that did not take its configuration's lock (prep_cluster alone, tests/lib/runlock.sh
    # runlock_config_run) cannot know the column's markers are dead: another run may hold them live
    if [ -n "$GROUP" ] && [ "${RUNLOCK_CONFIG_HELD:-1}" = 0 ]; then
        echo "--- stale-marker heal skipped: this run does not hold $CONFIG's lock (prep_cluster alone) ---"
        return 0
    fi
    if [ -n "$GROUP" ]; then
        "$CRITPY" finalize --at "$CONFIG"
    else
        "$CRITPY" finalize
    fi
}
reset_pending() {
    local cond="$CONFIG" names=() tmp row cat tr name coord minn maxn budget scale
    for row in "${ROWS[@]}"; do
        IFS=$'\t' read -r cat tr name coord minn maxn budget scale <<<"$row"
        applicable "$cat" "$tr" "$name" "$coord" "$minn" "$maxn" && names+=("$name")
    done
    [ "${#names[@]}" -gt 0 ] || return 0
    # criteria.py pushes the outgoing verdict onto the bounded flake history before writing the
    # marker.  That push is the whole reason this is not a cell deletion: this is where the
    # previous REAL verdict would otherwise be lost, and without it the history only ever recorded
    # "PENDING" so the FLAKY annotation could never fire.
    local marks=(--at "$cond" --run-id "$RUN_ID")
    [ -n "${WANT_SRCVER:-}" ] && marks+=(--build "$WANT_SRCVER")
    [ -n "$VARIANT" ] && marks+=(--variant "$VARIANT")
    "$CRITPY" pending "${names[@]}" "${marks[@]}"
}
# sess23 (ccloop c7ee71c6) — DO NOT SCORE UNRUN WORK AS A PRODUCT FAILURE.
#
# The old lifecycle converted EVERY still-PENDING marker of a dying run to
# FAIL "aborted".  That conflates two completely different facts:
#   * a test that was EXECUTING when the run died — genuinely suspicious, it
#     may have wedged the node, so it must not read as green; and
#   * a test the run never reached at all — which says nothing whatever about
#     the filesystem.
# A truncated sweep therefore painted the board red and was indistinguishable
# at a glance from a broken filesystem (live example: a 16/disk/caw/mpath board showed 5
# reds, of which THREE were "aborted" tests that never executed and two had
# `checks=354 passed=354 failed=0` / `hits=0 kinds=[]`, i.e. zero failing
# checks).  That destroys the board's only job — being believable.
#
# So the marker now distinguishes the two, and mark_executing() stamps the one
# test actually in flight:
#   reason "running <id>"   -> never reached      -> NOT_RUN
#   reason "executing <id>" -> in flight when we died -> ABORTED
# Neither is PASS, so neither can make the board green (tools/criteria.py only greens a
# cell on a real PASS, and reports NOT_RUN/ABORTED in their own columns).
mark_executing() {  # <test-name>
    "$CRITPY" executing "$1" --at "$CONFIG" --run-id "$RUN_ID"
}
finalize_pending() {
    "$CRITPY" finalize --run-id "$RUN_ID"
}
# ---------------------------------------------------------------------------
# HOST-SAFETY GATE.  Nothing below this line may run on a host that is already
# damaged, already flooding its own kernel log, or out of filesystem headroom.
#
# clyde was wedged unrecoverably twice inside 24h (2026-08-20, 2026-08-21),
# each time needing a manual reset, and each time the host had already said so
# in a way nothing was checking.  A failed gate costs one run; a wedged host
# costs the campaign and a physical reset.  See scripts/clyde_preflight.sh.
#
# MXFS_PREFLIGHT_SKIP=1 bypasses it, loudly, for the rare case where the gate
# itself is what is broken.
#
# It runs with the LUN pool held quiet.  A run beside this one that is logging
# its nodes in to a LUN writes the target's session lines into the host log at
# that moment, two paths' worth per node on a multipath attachment, and the
# gate's log-rate sample cannot tell them from a flood: measured 2026-10-04,
# six runs started together, 58 lines/s against the 40 allowed, every line a
# session or a LUN thread starting, and two of the six runs refused.
#
# The gate also waits out any lane's power-up (shared on
# /tmp/mxfs_host_powerup.lock, which scripts/lab_power.sh holds exclusive for
# a whole 'up').  Waited for inside the pool lock, a power-up held the pool
# for every lane: lap pw8c4 took the pool at 10:40:47 on 2026-10-24, its gate
# waited 58 s on lane g4c's power-up, and another lane's alloc gave up after
# 60 s (D-LUN-POOL-LOCK-WAIT-OVER-60S-REFUSES-A-PREP-WHILE-ANOTHER-LANE-HOLDS-IT).
# So the power-up is waited for first, and the shared hold is kept across the
# pooled gate: the gate's own shared wait is then immediate, and no power-up
# can start while the pool is held quiet.  Every taker orders the two locks
# power-up first, pool second (lab_power.sh never takes the pool).
# PREFLIGHT_POWERUP_FIRST=0 waits inside the pool lock, as before: the control.
# ---------------------------------------------------------------------------
PREFLIGHT=("$REPO/scripts/clyde_preflight.sh")
[ "$USE_POOL" = 1 ] && PREFLIGHT=("$REPO/tools/lun_pool.sh" quiet "${PREFLIGHT[@]}")
prep_wall "preflight starts"
PUFD=""
if [ "$USE_POOL" = 1 ] && [ "${PREFLIGHT_POWERUP_FIRST:-1}" != 0 ] && [ "${LAB_POWER_LOCK:-1}" != 0 ]; then
    exec {PUFD}>>/tmp/mxfs_host_powerup.lock
    # the gate's own bound for a power-up (scripts/clyde_preflight.sh, BOOT_S)
    lap_wait begin 240 "power-up"
    flock -s -w 240 "$PUFD" || echo "--- pre-prep: a power-up still held the host lock after 240 s ---"
    lap_wait end
    prep_wall "power-up lock held shared"
fi
# The gate runs without the descriptor, so nothing it leaves running can keep
# the hold after this shell drops it.
# preflight_gate (tests/lib/preflight_gate.sh): the gate, unchanged; with MXFS_PREFLIGHT_BUSY_WAIT=1 (a lap queue's
# laps) a refusal that is ONLY a busy host (the D-state count, the log rate) is tried again until it passes or the
# power-up bound (scripts/lab_power.sh BOOT_S) runs out, recorded as a lap wait; every other refusal ends here at once
. "$REPO/tests/lib/preflight_gate.sh"
if [ -n "$PUFD" ]; then preflight_gate "${PREFLIGHT[@]}" {PUFD}>&-; else preflight_gate "${PREFLIGHT[@]}"; fi
prc=$?
[ -n "$PUFD" ] && exec {PUFD}>&-
if [ "$prc" != 0 ]; then
    prep_wall "preflight refused"
    echo "=== run.sh ABORTED: host-safety preflight failed at ${CONFIG} ===" >&2
    echo "    Do not widen or skip this to make a run start.  Fix the host." >&2
    exit 3
fi
prep_wall "preflight passed"

# ---------------------------------------------------------------------------
# Cluster prep decision (2026-07-14): see the MARKER comment near the top of
# this file for the rationale.
# ---------------------------------------------------------------------------
marker_read
pc_budget=$(printf '%s\n' "${ROWS[@]}" | awk -F'\t' '$3=="prep_cluster"{print $7; exit}')

# The host lock: rows that grade THROUGHPUT against a yardstick measured on an
# idle host get the host to themselves.  Side-by-side runs share one NVMe and
# one CPU pool, and measured 2026-10-01 they distort each other: two 8-node
# boards' fio_perf in the same 25 s read randW 12,608 and 158,139 IOPS against
# one 45,322 IOPS yardstick, and with only the fio rows serialized, 2/net and
# 4/net still read seqW 61% and 45% at hostload 22-24 while the other boards
# prepped and ran correctness rows.  So every row and every prep holds
# PERF_LOCK shared, and a throughput row holds it exclusive.  Writer priority
# comes from a turnstile: a throughput row closes it before waiting, so no new
# shared holder starts while it waits for the rows in flight to finish.
# A run.sh started inside a run takes nothing: its ancestor already holds the
# lock, and a shared request under the ancestor's exclusive hold would wait on
# itself.
# Bounds, derived: a throughput row waits for the rows in flight, the longest
# of which is prep (manifest 300 s) or dir_reuse_coherency (140 s per node on
# CAW, its own formula below) at the largest rig group; a shared request waits
# behind every other group's throughput row: their drain plus their budget.
# sustained_io holds every node's queue full for two minutes and FAILs on any task
# blocked over 30 s in the guest's log, so a second lane's load on the host's disks
# fails it through the guests' own root filesystems: three lanes' sustained_io and
# preps side by side on 2026-11-08 (lapq_brr2/brr8/brr4, hostload 25-75) left
# 'jbd2/dm-0-8 blocked for more than 30 seconds' on the guests' root disks and
# FAILed it at 2/disk/caw/mpath and 8/disk/caw/direct, while the host's own
# preflight counted 62-86 tasks in uninterruptible sleep.  It gets the host to
# itself like the throughput rows.
PERF_ROWS=" fio_perf scaling_curve dlm_scaling rsync_paired sustained_io "
PERF_LOCK=/tmp/mxfs_perf.lock
PERF_TURNSTILE=/tmp/mxfs_perf.turnstile
perf_budget_max=$(awk -v rows="$PERF_ROWS" '$1 !~ /^#/ && index(rows, " " $2 " ") && $5 > m { m = $5 } END { print m + 0 }' "$REPO/tests/suite/manifest")
row_budget_max=$(awk '$1 !~ /^#/ && NF >= 5 && $5 > m { m = $5 } END { print m + 0 }' "$REPO/tests/suite/manifest")
perf_groups=0; perf_gmax=$N
for g in $("$REPO/tools/mxfs_lab.sh" groups 2>/dev/null); do
    perf_groups=$((perf_groups + 1))
    gn=$("$REPO/tools/mxfs_lab.sh" group "$g" 2>/dev/null | wc -w)
    [ "$gn" -gt "$perf_gmax" ] && perf_gmax=$gn
done
[ "$perf_groups" -ge 2 ] || perf_groups=2
PERF_DRAIN_S=$(( 140 * perf_gmax > row_budget_max ? 140 * perf_gmax : row_budget_max ))
PERF_WAIT_S=$(( (perf_groups - 1) * (PERF_DRAIN_S + perf_budget_max) ))
HOST_FD=""; HOST_TFD=""
host_lock_skip() { [ "${MXFS_RUNLOCK_OWNER:-$$}" != "$$" ]; }
host_share() {  # hold the host lock shared; 1 if it was not obtained in its bound
    local tfd
    host_lock_skip && return 0
    exec {tfd}>>"$PERF_TURNSTILE"
    lap_wait begin $(( 2 * PERF_WAIT_S )) "host lock (another lane's throughput row)"
    if ! flock -w "$PERF_WAIT_S" "$tfd"; then lap_wait end; exec {tfd}>&-; return 1; fi
    exec {HOST_FD}>>"$PERF_LOCK"
    # no exclusive holder can be inside: it holds the turnstile until it is done
    if ! flock -w "$PERF_WAIT_S" -s "$HOST_FD"; then lap_wait end; exec {HOST_FD}>&- {tfd}>&-; HOST_FD=""; return 1; fi
    lap_wait end
    exec {tfd}>&-
    return 0
}
host_exclusive() {  # hold the turnstile and the host lock exclusive
    host_lock_skip && return 0
    exec {HOST_TFD}>>"$PERF_TURNSTILE"
    lap_wait begin $(( PERF_WAIT_S + PERF_DRAIN_S )) "host lock (other lanes' rows in flight)"
    if ! flock -w "$PERF_WAIT_S" "$HOST_TFD"; then lap_wait end; exec {HOST_TFD}>&-; HOST_TFD=""; return 1; fi
    exec {HOST_FD}>>"$PERF_LOCK"
    if ! flock -w "$PERF_DRAIN_S" -x "$HOST_FD"; then
        lap_wait end
        echo "    host lock holders still in flight after ${PERF_DRAIN_S}s: $(fuser "$PERF_LOCK" 2>/dev/null)"
        exec {HOST_FD}>&- {HOST_TFD}>&-; HOST_FD=""; HOST_TFD=""; return 1
    fi
    lap_wait end
    return 0
}
# The lock keeps every other row off the host while a throughput row runs, but
# not the host's own writeback of what those rows wrote just before: the
# guests' LUNs are files on this host's NVMe, the kernel holds their writes
# dirty for up to dirty_expire_centisecs (30 s here) and then flushes them, and
# a fio that starts in that flush shares the device with it.  So a throughput
# row also waits for the host's Dirty+Writeback to fall under 256 MiB, polled
# from /proc/meminfo (never a host-wide sync, which could not be killed if it
# hung), bounded by that 30 s expiry plus 15 s to flush, and says what it saw.
HOST_QUIET_KB=262144
HOST_QUIET_S=45
host_dirty_kb() { awk '/^(Dirty|Writeback):/ {s += $2} END {print s + 0}' /proc/meminfo; }
# The device under the pool LUNs (a DRAM-less TLC SSD, Samsung 990 EVO Plus,
# on a full filesystem) has a write cache of its own that no page count shows,
# and another group's writes just before a row could leave it exhausted.  So
# the row also waits for the device's own write rate (/proc/diskstats) to stay
# under HOST_IDLE_MIBS for HOST_IDLE_S seconds in a row, bounded by
# HOST_IDLE_MAX_S, and says what it saw.  This rules the device out; it did
# not explain the slow 4/disk/caw/mpath runs: one read seqW 243 MiB/s after
# 20 s of the device under 2 MiB/s (D-4NODE-MPATH-SEQ-WRITE-COLLAPSE).
HOST_IDLE_MIBS=${HOST_IDLE_MIBS:-32}
HOST_IDLE_S=${HOST_IDLE_S:-20}
HOST_IDLE_MAX_S=${HOST_IDLE_MAX_S:-120}
pool_disk() {  # the block device (diskstats name) under the pool LUNs
    local p src
    p=$("$REPO/tools/mxfs_lab.sh" get paths pool 2>/dev/null) || return 1
    src=$(findmnt -n -o SOURCE -T "$p" 2>/dev/null) || return 1
    basename "$src"
}
disk_wsect() { awk -v d="$1" '$3 == d {print $10; exit}' /proc/diskstats; }
host_quiesce() {  # wait for the host's writeback and its pool device to go quiet; prints what it saw
    local t0=$SECONDS d0 d dev w0 w1 rate quiet=0 peak=0
    d0=$(host_dirty_kb); d=$d0
    while [ "$d" -ge "$HOST_QUIET_KB" ] && [ $((SECONDS - t0)) -lt "$HOST_QUIET_S" ]; do
        sleep 1; d=$(host_dirty_kb)
    done
    echo "    host writeback before this row: $((d0 / 1024)) MiB -> $((d / 1024)) MiB in $((SECONDS - t0))s (quiet under $((HOST_QUIET_KB / 1024)) MiB$([ "$d" -ge "$HOST_QUIET_KB" ] && echo ', NOT reached'))"
    dev=$(pool_disk) && w0=$(disk_wsect "$dev") && [ -n "$w0" ] || { echo "    pool device write rate: not read (no pool device in /proc/diskstats)"; return 0; }
    t0=$SECONDS
    while [ "$quiet" -lt "$HOST_IDLE_S" ] && [ $((SECONDS - t0)) -lt "$HOST_IDLE_MAX_S" ]; do
        sleep 1; w1=$(disk_wsect "$dev")
        rate=$(( (w1 - w0) * 512 / 1048576 )); w0=$w1
        [ "$rate" -gt "$peak" ] && peak=$rate
        if [ "$rate" -lt "$HOST_IDLE_MIBS" ]; then quiet=$((quiet + 1)); else quiet=0; fi
    done
    echo "    pool device $dev before this row: ${quiet}s under ${HOST_IDLE_MIBS} MiB/s after $((SECONDS - t0))s (peak ${peak} MiB/s$([ "$quiet" -lt "$HOST_IDLE_S" ] && echo ", NOT idle for ${HOST_IDLE_S}s"))"
}
# A throughput row also samples the pool device once a second for as long as it
# runs (tests/mpath/path_io_sampler.sh), and its result carries the device's
# time per write and peak rate (host_disk[...]), the raw capture kept in
# /mxfs/evidence.  The quiet check above shows the device idle when the row
# STARTS; a slow run with nothing beside it said nothing about the device
# during the row, while this host also carries other work: one
# 8/disk/caw/mpath fio_perf read seqW 665 MiB/s (62%) among nine runs at
# 162-365%, and nothing had sampled the host (D-MPATH-SEQ-WRITE-LOW-RUN-
# RECURS-WITH-DISK-NOT-FULL).
HOST_SAMPLE_OUT=""; HOST_SAMPLE_STOP=""; HOST_SAMPLE_PID=""
host_sample_start() {  # <row> <budget s>
    local dev
    dev=$(pool_disk) || { echo "    pool device not found: this row's host disk is not sampled"; return 0; }
    HOST_SAMPLE_OUT="/mxfs/evidence/hostdisk_${CONFIG//\//-}_$1_$(date -u +%Y%m%dT%H%M%SZ)${GROUP:+_$GROUP}.txt"
    HOST_SAMPLE_STOP="$HOST_SAMPLE_OUT.stop"
    # The row's result is recorded long after its own elapsed time: a 4-node
    # fio_perf of 36 s recorded 222 s after this call (launch and barrier
    # first), and a lifetime of budget + 60 s ended the sample before fio
    # wrote anything.  The stop file ends it when the row records; the
    # lifetime only bounds a sampler whose row never records: three budgets
    # for the row and its coordination, plus 300 s of launch.
    local life=$(( $2 * 3 + 300 ))
    "$REPO/tests/mpath/path_io_sampler.sh" "$life" "$HOST_SAMPLE_OUT" "$HOST_SAMPLE_STOP" "^${dev}\$" > /dev/null 2>&1 &
    HOST_SAMPLE_PID=$!
    # Out of this shell's job table: run_coord waits for its node launches
    # with a bare `wait`, which waits for EVERY background job, and with the
    # sampler in the table each throughput row stood still for the sampler's
    # whole lifetime before fio started (and the sample ended before the
    # writes began).
    disown "$HOST_SAMPLE_PID"
    # The guests' writes land in this host's page cache first (the device
    # peaked at 93 MiB/s while a 4-node fio wrote 1433 MiB/s through the LUN),
    # so what a guest write waits on is the host's dirty-page room, which
    # shrinks with the host's free memory (other work on this host, guests
    # overcommitted).  One MEM line a second beside the device lines:
    #   MEM <epoch ms> <Dirty kB> <Writeback kB> <MemAvailable kB>
    ( end=$(( SECONDS + life ))
      while [ ! -e "$HOST_SAMPLE_STOP" ] && [ "$SECONDS" -lt "$end" ]; do
          awk -v t="$(date +%s%3N)" '/^Dirty:/ {d = $2} /^Writeback:/ {w = $2} /^MemAvailable:/ {a = $2}
               END {print "MEM", t, d, w, a}' /proc/meminfo >> "$HOST_SAMPLE_OUT.mem"
          sleep 1
      done ) > /dev/null 2>&1 &
    disown "$!"
}
host_sample_measured() {  # prints " host_disk[...]" for the row just run, and stops the sampler
    [ -n "$HOST_SAMPLE_OUT" ] || return 0
    local s
    : > "$HOST_SAMPLE_STOP"
    # the sampler polls its stop file once a second
    timeout 5 tail --pid="$HOST_SAMPLE_PID" -f /dev/null 2>/dev/null
    s=$(python3 "$REPO/tools/path_io_latency.py" "$HOST_SAMPLE_OUT" 2>/dev/null \
        | awk 'NR == 2 {printf " host_disk[%s wms_p95=%s wms_max=%s MiBs_max=%s]", $2, $7, $8, $5}')
    printf '%s' "${s:- host_disk[not read: $(basename "$HOST_SAMPLE_OUT")]}"
    awk '$1 == "MEM" {n++; if ($3 > d) d = $3; if ($4 > w) w = $4; if (!a || $5 < a) a = $5}
         END {if (n) printf " host_mem[dirty_max=%dMiB writeback_max=%dMiB avail_min=%dMiB]", d / 1024, w / 1024, a / 1024
              else printf " host_mem[not read]"}' "$HOST_SAMPLE_OUT.mem" 2>/dev/null
}
host_release() {
    [ -n "$HOST_FD" ] && exec {HOST_FD}>&-
    [ -n "$HOST_TFD" ] && exec {HOST_TFD}>&-
    HOST_FD=""; HOST_TFD=""
}
[ -n "$pc_budget" ] || pc_budget=300

# The prep's clock starts once the host lock is held.  The wait for another
# lane's throughput row is not the prep's work: graded against the prep's own
# budget, it recorded an 8-node prep whose steps took 98 s as FAIL at 340 s
# (D-PREP-CLUSTER-ELAPSED-COUNTS-THE-HOST-LOCK-WAIT-BEFORE-THE-PREP).  The wait
# is recorded beside the prep's time (host_lock_waited=).
# MXFS_PREP_T0_INCLUDES_HOST_LOCK=1 times the prep from before the wait, as
# before: the control.
prep_t0() {  # <seconds before host_share> -> sets t0 and pc_hw
    local tw=$1
    t0=$(date +%s); pc_hw=$(( t0 - tw ))
    [ "${MXFS_PREP_T0_INCLUDES_HOST_LOCK:-0}" = 1 ] && t0=$tw
    echo "--- prep_cluster: host lock held after ${pc_hw}s; the prep's clock starts at +$(( t0 - tw ))s ---"
}

# `./run.sh N dlm prep_cluster` — explicit forced prep: always (re)forms
# regardless of marker state, records it, updates the marker, exits without
# running any other tests.
if [ "${#ONLY[@]}" -eq 1 ] && [ "${ONLY[0]}" = "prep_cluster" ]; then
    tw=$(date +%s)
    host_share || { echo "ERROR: the host lock ($PERF_LOCK) was not obtained in ${PERF_WAIT_S}s"; exit 1; }
    prep_t0 "$tw"
    if [ "$CFG_BASELINE" = 1 ]; then prep_cluster_xfs; else prep_cluster; fi; rc=$?
    host_release
    t1=$(date +%s); elapsed=$(( t1 - t0 ))
    if [ "$rc" -eq 0 ]; then
        marker_write "$N" "$CONFIG" "$WANT_SRCVER"
        record "prep_cluster" PASS "elapsed=${elapsed}s host_lock_waited=${pc_hw}s (fresh prep)" "" "$elapsed" "$pc_budget"
        echo "=== prep_cluster OK @ ${CONFIG} (${elapsed}s) — marker updated ==="
    else
        record "prep_cluster" FAIL "elapsed=${elapsed}s host_lock_waited=${pc_hw}s" "prep failed" "$elapsed" "$pc_budget"
        echo "ABORT: cluster prep failed"
    fi
    exit "$rc"
fi

if [ "${#ONLY[@]}" -gt 0 ]; then
    # Filtered run (specific test names): reuse the cluster ONLY if it's
    # already correctly formed for this exact (nodes, dlm, build) -- never
    # silently re-form on a mismatch. A mismatch usually means you meant a
    # different condition than what's actually live; silently reforming both
    # masks that and burns a full teardown/reform+converge cycle (the
    # convergence gate alone is 90+5*N) for no reason.
    if marker_matches; then
        echo "--- cluster already prepped for ${CONFIG} (srcver=$WANT_SRCVER) — skipping prep ---"
        record "prep_cluster" PASS "skipped (marker matched ${CONFIG})" "" 0 "$pc_budget"
    else
        echo "ERROR: cluster is prepped for ${MK_CONFIG:-<none>} (srcver=${MK_SRCVER:-<none>}), you requested ${CONFIG} (srcver=$WANT_SRCVER)."
        echo "  Run './run.sh $CONFIG' (no test filter) or './run.sh $CONFIG prep_cluster' first."
        exit 1
    fi
else
    # Unfiltered (no test names given): always fully (re)validate this
    # condition -- the deliberate "make it so" invocation.
    tw=$(date +%s)
    host_share || { echo "ERROR: the host lock ($PERF_LOCK) was not obtained in ${PERF_WAIT_S}s"; exit 1; }
    prep_t0 "$tw"
    if [ "$CFG_BASELINE" = 1 ]; then prep_cluster_xfs; else prep_cluster; fi
    pc_rc=$?
    host_release
    (exit $pc_rc)
    rc=$?
    t1=$(date +%s); elapsed=$(( t1 - t0 ))
    if [ "$rc" -ne 0 ]; then
        record "prep_cluster" FAIL "elapsed=${elapsed}s host_lock_waited=${pc_hw}s" "prep failed" "$elapsed" "$pc_budget"
        echo "ABORT: cluster prep failed"; exit 1
    fi
    marker_write "$N" "$CONFIG" "$WANT_SRCVER"
    record "prep_cluster" PASS "elapsed=${elapsed}s host_lock_waited=${pc_hw}s (fresh prep)" "" "$elapsed" "$pc_budget"
fi

# ---------------------------------------------------------------------------
# COORD BROKER HYGIENE (ccloop c7ee71c6 sess24)
#
# WHY THIS EXISTS -- it caused a whole-suite FALSE RED cascade.
#
# Every barrier-coordinated criterion publishes RETAINED MQTT messages under
# mxfs/coord/<RUN_ID>/<test>/... .  The per-test cleanup below only ever removed
# the CURRENT run's own prefix, so every prior RUN_ID's retained state stayed on
# the broker forever.  Measured this session: 120,447 retained messages under
# mxfs/coord.  coord_barrier subscribes with a wildcard, so once the backlog is
# that large every barrier crawls, no node reaches finish(), and the board fills
# with `FAIL nodes_pass=0/N states:NO_TERMINAL_RECORD=N` at exactly the budget.
#
# That is indistinguishable, on the board, from a filesystem that has stopped
# working: cache_coherency, strong_consistency, posix_multi, mmap_coherency,
# zero_silent_loss, dlm_fairness and dlm_membership all went red together on a
# cluster that was provably healthy (32/32 mounted, ls answering, no BUG/WARN,
# and the node scripts ran correctly by hand).
#
# So two things, both required:
#   1. GC THE WHOLE NAMESPACE, not just our own prefix.  The flock above
#      serialises runs, so no concurrent run's live state can be destroyed.
#   2. ASSERT the backlog is gone afterwards.  Infrastructure degradation must
#      never be able to present as a filesystem defect -- if the broker cannot
#      be brought to a clean state, the run ABORTS here rather than manufacturing
#      reds. Same principle as the destructive-test reconvergence gate.
coord_broker_hygiene() {
    local left
    if ! command -v mosquitto_sub >/dev/null 2>&1; then
        echo "ERROR: mosquitto_sub missing — barrier criteria cannot be coordinated"
        exit 1
    fi
    # Liveness first: a broker we cannot reach at all is an infrastructure fault,
    # not a filesystem verdict.
    if ! timeout 10 mosquitto_pub -h "$BROKER" -t "mxfs/coord/.hygiene/$RUN_ID"             -m 1 -q 1 >/dev/null 2>&1; then
        echo "ERROR: coord broker $BROKER unreachable (mqtt 1883) — every barrier"
        echo "       criterion would report NO_TERMINAL_RECORD. Fix the broker, do"
        echo "       NOT read those as filesystem failures."
        exit 1
    fi
    # A group run may not sweep the whole namespace: other groups' runs are
    # live beside it and their barriers are retained messages too.  It sweeps
    # every run that is NOT live instead.  A live group run holds its
    # configuration's lock, and the holder line carries its run id
    # (tests/lib/runlock.sh), so "live" is read from the locks rather than
    # guessed from the topics.
    if [ -n "$GROUP" ]; then
        local f fd live=" $RUN_ID " ids dead topics=() id
        for f in /tmp/mxfs_config.*.lock; do
            [ -e "$f" ] || continue
            exec {fd}>>"$f" || continue
            if ! flock -n -x "$fd"; then
                for id in $(grep -o 'run_id=[^ ]*' "$f" | cut -d= -f2); do live="$live$id "; done
            fi
            exec {fd}>&-
        done
        for round in 1 2 3; do
            ids=$(timeout 12 mosquitto_sub -h "$BROKER" -t 'mxfs/coord/#' -v -W 4 2>/dev/null \
                  | awk '{print $1}' | cut -d/ -f3 | sort -u)
            dead=""; topics=()
            for id in $ids; do
                [ "$id" = .hygiene ] && continue
                case "$live" in *" $id "*) continue ;; esac
                dead="$dead $id"; topics+=(-t "mxfs/coord/$id/#")
            done
            [ "${#topics[@]}" -eq 0 ] && break
            echo "--- coord broker: sweeping retained messages of $(wc -w <<<"$dead") run(s) no longer live (round $round) ---"
            timeout 12 mosquitto_sub -h "$BROKER" "${topics[@]}" --remove-retained -W 5 >/dev/null 2>&1
        done
        if [ "${#topics[@]}" -gt 0 ]; then
            left=$(timeout 12 mosquitto_sub -h "$BROKER" "${topics[@]}" -v -W 4 2>/dev/null | grep -c . || true)
            if [ "${left:-0}" -gt 200 ]; then
                echo "ERROR: coord broker still holds $left retained messages of runs that are not live."
                echo "       Aborting rather than recording infrastructure failure as filesystem defects."
                exit 1
            fi
        fi
        return 0
    fi
    # Sweep every run's leftovers.  NOTE: mosquitto_sub -W is an ABSOLUTE exit
    # timer, not an idle window -- a single `-W 300` sweep would add 300s to every
    # run even on a clean broker (it did; that is why this loops instead).  Probe
    # cheaply, and only keep sweeping while there is actually something to remove.
    local round
    for round in 1 2 3 4 5 6 7 8 9 10; do
        left=$(timeout 12 mosquitto_sub -h "$BROKER" -t 'mxfs/coord/#' -v -W 4 \
               2>/dev/null | grep -c . || true)
        left=${left:-0}
        [ "$left" -le 200 ] && break
        echo "--- coord broker: sweeping $left retained mxfs/coord message(s) (round $round) ---"
        # sess401 (measured 2026-08-23): retained records grow ~64 per 2-row
        # barrier lap (32, 128, 192, 256 ...), so every 3rd-4th lap crossed
        # the 200 threshold and paid the FULL -W 60 here -- the broker hands
        # every retained message over within ~1 s of subscribe (the 4 s probe
        # above sees all 516), and the other 59 s were the absolute timer.
        # Neither -C (the -v probe count is lines, not messages) nor
        # --retained-only (the clears are not echoed back as non-retained
        # messages) makes mosquitto_sub exit early -- both measured at the
        # full 60 s on 70 planted records.  So: a short absolute window per
        # round; the loop's re-probe + up to 10 rounds handle any residue.
        timeout 12 mosquitto_sub -h "$BROKER" -t 'mxfs/coord/#' \
            --remove-retained -W 5 >/dev/null 2>&1
    done
    if [ "$left" -gt 200 ]; then
        echo "ERROR: coord broker still holds $left retained mxfs/coord messages"
        echo "       after a full sweep. Barriers will crawl and every barrier"
        echo "       criterion will read NO_TERMINAL_RECORD. Aborting rather than"
        echo "       recording infrastructure failure as filesystem defects."
        echo "       Manual: mosquitto_sub -h $BROKER -t 'mxfs/coord/#' --remove-retained -W 300"
        exit 1
    fi
    [ "$left" = 0 ] || echo "--- coord broker: $left retained message(s) left after sweep (under threshold) ---"
}
coord_broker_hygiene

fail_stale_pending
reset_pending
trap finalize_pending EXIT
trap 'exit 143' TERM INT

echo "=== run @ ${CONFIG} (run_id=$RUN_ID) ==="

# THE HOST-LOAD START MARK.  Under 'LOAD=1 tests/with_host_load.sh <label> ./run.sh <config> --pool <rows...>' the
# wrapper exports HOSTLOAD_START_MARK and starts its sda load only when that file appears, so the preflight above
# (which refuses a saturated host) and the prep or marker check run unloaded.  Both have passed by here and no row has
# started, so this run touches the marker now, once (tests/lib/host_load_lock.sh hll_start_mark, the same function
# tests/host_load_lock_selftest.sh T10 drives), and prints 'HOSTLOAD mark touched <utc>' into this log.  The load then
# covers EVERY row this run.sh call runs, start to end, including each row's own unmounts and remounts and any
# reconvergence wait between rows; it stops when the wrapped command ends.  A forced prep alone ('./run.sh <config>
# prep_cluster') exits above and never touches it.  With HOSTLOAD_START_MARK unset (no wrapper) nothing happens.
. "$REPO/tests/lib/host_load_lock.sh"
hll_start_mark "run.sh $CONFIG run_id=$RUN_ID"

for row in "${ROWS[@]}"; do
    IFS=$'\t' read -r cat tr name coord minn maxn budget scale <<<"$row"
    # prep_cluster is handled specially above, before this loop -- never
    # dispatch it as a normal test even if it appears in an explicit ONLY list.
    [ "$name" = "prep_cluster" ] && continue
    in_only "$name" || continue
    # transport applicability
    config_applies "$tr" || continue
    # node-count applicability
    [ "$N" -ge "$minn" ] || { continue; }
    [ "$maxn" -eq 0 ] || [ "$N" -le "$maxn" ] || { continue; }
    # xfs baseline: only tests with a real native-XFS equivalent actually run.
    # The handful with NO equivalent get an explicit SKIP (not silent PENDING)
    # so tools/criteria.py shows a deliberate, documented state instead of an eternal
    # "not run yet". Everything else under xfs (multi-node/coordinated tests)
    # is simply not applicable and stays PENDING like any other unrun test.
    if [ "$CFG_BASELINE" = 1 ]; then
        if xfs_no_equivalent "$name"; then
            record "$name" SKIP "n/a" "no native-XFS equivalent under the xfs baseline condition"
            printf "  SKIP  %s (no native-XFS equivalent)\n" "$name"
            continue
        fi
        xfs_applicable "$name" || continue
    fi
    script="$REPO/tests/$cat/$name.sh"
    if [ ! -f "$script" ]; then
        printf "  PEND  %s (no script in tests/%s)\n" "$name" "$cat"; pending=$((pending+1)); continue
    fi
    # sess23: a criterion after a destructive one must not run on a cluster
    # that has not reconverged — see the wait_converged comment above.
    if [ "${BLOCK_REST:-0}" = 1 ]; then
        record "$name" BLOCKED "" "not run: the cluster did not reconverge after a destructive criterion"
        printf "  BLOCK %s (cluster unhealthy — see the destructive test above)\n" "$name"
        continue
    fi
    case "$PERF_ROWS" in
        *" $name "*) hl=host_exclusive; hlw="the host to itself" ;;
        *)           hl=host_share;     hlw="the shared host lock" ;;
    esac
    pw0=$SECONDS
    if ! $hl; then
        record "$name" FAIL "host_lock_wait" \
               "not run: $hlw ($PERF_LOCK) was not obtained within its bound; a throughput row graded beside other work measures the host, not the filesystem"
        printf "  FAIL  %s (%s not obtained)\n" "$name" "$hlw"
        continue
    fi
    [ $(( SECONDS - pw0 )) -gt 0 ] && echo "    (waited $(( SECONDS - pw0 ))s for $hlw)"
    [ "$hl" = host_exclusive ] && { host_quiesce; host_sample_start "$name" "$budget"; }
    mark_executing "$name"
    case "$coord" in
        none) run_none "$name" "$cat" "$budget" ;;
        host) run_host "$name" "$cat" "$budget" ;;
        *)    run_coord "$name" "$cat" "$budget" "$scale" ;;
    esac
    case "$DESTRUCTIVE_TESTS" in
        *" $name "*)
            if wait_converged $(( 120 + 5 * N )); then
                echo "    (reconverged: all $N nodes report active_count=$N in ${RECONV_WALL}s; trajectory:${RECONV_TRAJ})"
            else
                echo "    RECONVERGENCE FAILED after $name — cluster did not return to $N members"
                # 2s per sample over a 280s window is ~140 samples; the
                # recorded field keeps the last 25, the console prints all.
                rc_tail=$(printf '%s' "${RECONV_TRAJ# }" | tr ' ' '\n' | tail -25 | tr '\n' ' ')
                echo "    trajectory (alive/N per sample):${RECONV_TRAJ}"
                echo "    final dissenting nodes:${RECONV_LAST:- <none — every node answered ALIVE:$N>}"
                record "$name" FAIL "recovery_postcondition=FAILED traj=[${rc_tail% }] dissent=[${RECONV_LAST# }]" \
                       "the cluster did not reconverge to $N members within $(( 120 + 5 * N ))s after this destructive test; every later criterion is BLOCKED rather than measured on a half-formed cluster"
                BLOCK_REST=1
            fi ;;
    esac
    case "$REFORMAT_TESTS" in
        *" $name "*)
            echo "    (re-forming the cluster: $name formats the device)"
            if [ "$CFG_BASELINE" = 1 ]; then prep_cluster_xfs; else prep_cluster; fi
            if [ $? -ne 0 ]; then
                echo "    RE-PREP FAILED after $name — every later criterion is BLOCKED rather than measured on no cluster"
                BLOCK_REST=1
            fi ;;
        *)
            # A row that FAILED and left the volume unmounted (lapq_lad1 line 15 at
            # 1/disk/caw/direct4k: online_resize, dkms_install and single_node_paired
            # failed, and every row after them met no cluster and measured nothing).
            # Its own FAIL is recorded already; the cluster is formed again so the rows
            # after it measure.  A row that PASSED and still left the volume unmounted
            # is not re-formed after: the next row's pre-assert names it, as before,
            # since that is a finding about the row.
            if [ "${BLOCK_REST:-0}" != 1 ] && [ "${LAST_RECORD_NAME:-}" = "$name" ] \
               && [ "${LAST_RECORD_STATUS:-}" = FAIL ]; then
                preassert_probe "${NODES[@]}"
                if [ -n "$PA_GONE" ] && [ -z "$PA_STUCK" ]; then
                    echo "    (re-forming the cluster: $name FAILED and left the volume unmounted on$PA_GONE)"
                    if [ "$CFG_BASELINE" = 1 ]; then prep_cluster_xfs; else prep_cluster; fi
                    if [ $? -ne 0 ]; then
                        echo "    RE-PREP FAILED after $name — every later criterion is BLOCKED rather than measured on no cluster"
                        BLOCK_REST=1
                    fi
                fi
            fi ;;
    esac
    host_release
    PREV_ROW="$name"
    ran=$((ran+1))
    # sess2(ccloop 26c41354): optional inter-test SETTLE — instrumented diagnostic for
    # the 16-node cumulative-degradation cascade (individual tests PASS, but the
    # 3rd+ test in a back-to-back suite FAILs as prior tests' destage/drain
    # backlog competes for the single shared LUN).  Sync all nodes + a short
    # drain wait so each test's dirty metadata lands and idle cached locks
    # expire before the next test.  Gated by MXFS_SETTLE_MS (default 0 = current
    # back-to-back behavior; the criteria harness stays unchanged unless set).
    if [ "${MXFS_SETTLE_MS:-0}" -gt 0 ]; then
        for n in "${NODES[@]}"; do ( timeout 25 "$SSH" "$n" "$PASS" "sync" >/dev/null 2>&1 ) & done
        wait
        sleep "$(awk "BEGIN{print ${MXFS_SETTLE_MS}/1000}")"
    fi
done

# Summary -> .last_run.json
jq -n --argjson n "$N" --arg cfg "$CONFIG" --arg id "$RUN_ID" \
   --argjson ran "$ran" --argjson pend "$pending" --arg t "$(date -u +%FT%TZ)" \
   '{run_id:$id, nodes:$n, configuration:$cfg, ran:$ran, pending:$pend, iso:$t}' > "$LAST"

echo "=== done: ran=$ran pending=$pending @ ${CONFIG} — see tools/criteria.py $CONFIG ==="

# A whole board on the mpath attachment ends by asking every node again: the
# prep's census says the board started on two paths, and a path lost on the way
# (a node the death rows restarted that came back on one portal) would leave
# rows graded on a single path under a multipath name.  The map is asked by
# name, since the last row leaves nodes unmounted.  Three tries 5 s apart: a
# restarted node's path checker takes one polling interval to call a path ready.
if [ "$CFG_ATTACH" = mpath ] && [ "${#ONLY[@]}" -eq 0 ] && [ -n "$DEV" ]; then
    end_bad="" end_min=""
    for n in "${NODES[@]}"; do
        np=0
        for try in 1 2 3; do
            np=$(mpath_paths "$n" "$DEV"); [ "${np:-0}" -ge 2 ] && break
            sleep 5
        done
        [ "${np:-0}" -ge 2 ] || end_bad="$end_bad $n(${np:-0})"
        [ -z "$end_min" ] || [ "${np:-0}" -lt "$end_min" ] && end_min=${np:-0}
    done
    if [ -n "$end_bad" ]; then
        echo "=== ATTACH FAIL @ ${CONFIG}: fewer than 2 active paths under $DEV at the end of the run on:$end_bad ==="
        exit 4
    fi
    echo "=== attach: all $N node(s) end the run with $DEV on dm-multipath, min paths=$end_min active ==="
fi
