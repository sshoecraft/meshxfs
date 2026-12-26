# harness/row.sh — one row of a cross-filesystem suite: take the nodes, attach them to the track's
# LUN, start the row's filesystem stack, then for each workload form a fresh filesystem, run it,
# unmount, check, and read every node's kernel log; finally take the stack down.  Sourced by a
# suite driver (bench/cmpbench/cmpbench.sh, integrity/suite.sh) after it has set:
#
#   REPO            the top of the tree;  CB the suite's directory
#   SUITE_TAG       the prefix of a fatal error (CMPBENCH -> CMPBENCH_FAIL: ...)
#   SUITE_REL       the suite's directory relative to the top of the tree (bench/cmpbench)
#   SUITE_RESULTS   where the rows go: <SUITE_RESULTS>/<track>/<row>/<N>n/<stamp>/
#   SUITE_ALL_WL    the default workload list, in run order
#   SUITE_SHARED_WL the workloads that need two or more nodes (dropped from the 1-node xfs row)
#   SUITE_VM_ONLY_WL the workloads never run on the physical pair
#   SUITE_PHYS_ONLY_WL the workloads run on the physical pair only (optional)
#   SUITE_CETRA_WL  the workloads that apply to CetraFS
# and defined:
#   wl_cmd <wl>     the clyde-side script that runs it (empty: unknown workload)
#   wl_bound <wl>   its wall-clock bound in seconds
#   wl_reps <wl>    how many runs it gets in the row
#   SUITE_THP_FLOOR optional: the share (%) of a bench guest's RAM that has to sit on 2 MiB host pages, or the
#                   row is refused (default 99: what a speed number needs to repeat).  A pass/fail suite
#                   sets 0: the share is recorded, and decides nothing
#   suite_judge <wl> <jout>  optional: after a workload's runs, with its last passed run's
#                   directory (bench: the band check); sets failed=1 to fail the workload
#
# The row's own result tree, its gate lines and the per-run loop are the ones both suites share,
# so a run of either is formed, checked and kernel-gated identically.
HARNESS="$REPO/harness"
MNT=/mnt/cmpbench
REPS="${CMPBENCH_REPS:-1}"
# Kernel-log lines that fail a run.  Corruption is matched by the kernel's own
# reports ("Corruption detected", "Corruption of in-memory data"), not the bare
# word: MeshXFS's informational lines say "no corruption".
# OCFS2 and its o2cb stack report in their own formats, which the patterns above never matched
# (an OCFS2 run passed with nothing of its own looked at): mlog errors '(task,pid,cpu):func:line
# ERROR: ...', a remount read-only, an o2net peer idle timeout, o2hb heartbeat errors.  Kernel
# soft lockups and WARN splats fail any filesystem's run.  P-REL-LOST-GRANT is MeshXFS's own detector of a node that
# uses an inode whose lock another node may have (mxfs.rel_lost_grant_n): two writers, whatever the data checks say.
KPAT='Shutting down filesystem|withdraw|Internal error|BUG:|Oops|blocked for more than|hung_task|Corruption detected|Corruption of in-memory|corruption detected|I/O error|\):[a-z0-9_]+:[0-9]+ ERROR|ocfs2.*read.only|OCFS2.*read.only|o2net: .*has been idle|o2hb: .*(error|Error|timed out|failed)|soft lockup|WARNING: CPU|P-REL-LOST-GRANT'
# Lines KPAT matches that are information, not a failure of this node: MeshXFS's survivor logs a
# fenced peer's lease as "renews withdrawn"; P-SHUTDOWN-JOINS reports each worker join's time at a
# normal DLM shutdown, and its field names (withdrawn=, withdraw=) match KPAT's "withdraw";
# P-HBSCAN times each mount-path scan of the heartbeat records, one of them named scan=withdrawn
# (dlm/disklock.c mxfs_disklock_hbscan_end), and failed three runs of the 0.90.138 release run.
KPAT_INFO='P-LEASE-WITHDRAWN-RENEWAL|P-SHUTDOWN-JOINS|P-HBSCAN'
# Markers of open MeshXFS integrity defects whose chains can leave the checker and the gate clean
# (a free from a stale extent map, a disk-live dialloc, a foreign free; defect queue,
# 2026-11-07): counted per node from the mark and written to gate.txt as GATE_MARKERS, never a verdict.
KMARK='P3-SKIP-DBLFREE|P-DIALLOC-DISKLIVE|P55C-FREE-FOREIGN'

# rest_s <workload>: how long the nodes and the drive sit idle before a run, after its format and
# cache drop: none.  A 600 s rest before every measured run (and between fio-own-buf's phases) was
# tried because an md-shared run started ~2 min after a write-heavy one had the 870's reads step
# from 68 to ~98 us partway through.  It made the drive's state at the run depend on what the
# workload before it had written and how much of that the drive had cleaned up while idle:
# fio-shared-overlap ran 36,808 IOPS after fio-own-buf and 40,304 after itself, and 76,427 /
# 75,790 / 74,166 in three rows as the drive's read latency rose 676 / 689 / 700 us.  With no rest,
# every workload run back to back after a different one, two rows from the saved guests agreed on
# every metric within 0.0-2.3% (fio-shared-overlap 1.22%; md-shared 1.6% and 0.1%, though GFS2
# withdrew in one of its unmounts; bench/cmpbench/results-qual/norest-gfs2-2n), and a row took
# ~1.5 h less.  A home user's drive serving VMs is never rested either.  CMPBENCH_REST_S=<s> still
# inserts one, for a diagnostic.
rest_s() {
    if [ -n "${CMPBENCH_REST_S:-}" ]; then echo "$CMPBENCH_REST_S"; return; fi
    echo 0
}

die() { echo "${SUITE_TAG}_FAIL: $*" >&2; exit 2; }
THP_FLOOR="${SUITE_THP_FLOOR:-99}"

TRACK="${1:-}"; ROW="${2:-}"; N="${3:-}"
[ -n "$N" ] || { sed -n '2,25p' "$0"; exit 2; }
shift 3
WLS="${*:-$SUITE_ALL_WL}"

case "$ROW" in
    xfs) [ "$N" = 1 ] || die "xfs is the single-node reference: N must be 1"
         for w in $SUITE_SHARED_WL; do WLS=$(echo " $WLS " | sed "s/ $w / /g"); done ;;
    mxfs-caw|mxfs-tcp|gfs2|ocfs2) [ "$N" -ge 2 ] || die "$ROW needs at least 2 nodes" ;;
    # CetraFS is a VMFS replacement (owner, 2026-10-30): only the VM workloads (guests-*) and the
    # large-file host workloads apply to it, never the file-count ones (tree-*, md-*, devtree,
    # integrity, integ-churn: stock mkfs.cetra holds one inode per 4 MiB, capped at 65536 by
    # design), and only on Proxmox VE 9 hosts on a 7.x pve kernel (node/fs.sh cetra_ok refuses
    # anywhere else).  Any other workload asked of it is dropped here and named in the log.
    cetrafs)
        [ "$N" -ge 2 ] || die "$ROW needs at least 2 nodes"
        keep=""; dropped=""
        for w in $WLS; do
            case " $SUITE_CETRA_WL " in *" $w "*) keep="$keep $w" ;; *) case "$w" in guests-*) keep="$keep $w" ;; *) dropped="$dropped $w" ;; esac ;; esac
        done
        [ -n "$keep" ] || die "none of the workloads asked ($WLS) applies to CetraFS"
        [ -z "$dropped" ] || echo "CETRAFS_SCOPE dropped (not CetraFS workloads):$dropped"
        WLS="$keep" ;;
    *) die "unknown row $ROW" ;;
esac

# A VM track's nodes come from the lab's VM pool (tools/vm_pool.sh, tests/lib/vmpool.sh): N VMs
# of role bench (set up as bench nodes: root disks off the drive under test, memory bound to one
# NUMA node, harness/pin.sh, harness/vmxml/) that nobody holds, held by this row for its life.
# Every node the pool gives is made ready for the row's saved guest first (prepare_saved_guests).
# CMPBENCH_NODES (comma-separated) only narrows the candidates the pool chooses from;
# CMPBENCH_VM_WAIT=<s> waits up to <s> seconds for enough of them to come free (default 0: refuse).
# On the pair tracks CMPBENCH_NODES names the hosts, which are machines, not pool VMs.
#
# p-drbd is the physical pair (pve1 192.168.1.80, pve2 192.168.1.81, always by
# address) on its dual-primary DRBD over each node's Samsung 850 EVO.  It is
# never powered, rebooted or fenced from here; it does not mount /src, so the
# harness ships the files it needs; its corosync and its loaded mxfs module are
# the pair's own and are never restarted or reloaded (node/fs.sh, PHYS).
#
# p-qnap and p-scst are the same pair attached over iSCSI on its one NIC; its
# DRBD resource stays as it is, idle, and nothing is mounted from it.
PHYS=0
DRBD=0
SNAP=0
SCSTDEV=""
# CMPBENCH_PLATFORM (VM tracks): which VMs a row runs on and how they are set up.
#   bench (default)  the pool's bench VMs (test11..test18), started from the row's saved guest, the
#                    guest and its storage path pinned, code at the same addresses every boot: what
#                    a speed number needs to repeat (bench/README.md, "The platform under the guests")
#   rig              the pool's rig VMs, booted fresh, nothing pinned: a pass/fail integrity row
#                    at more nodes than there are bench VMs (16).  The release package is installed
#                    on every node (bench/cmpbench/vm_package.sh) and taken off again at the end
#                    from a node that had none before.  A speed number taken this way repeats on
#                    nothing, so a suite allows it only by setting SUITE_PLATFORM_RIG=1 (the
#                    integrity suite does, the benchmark does not).
PLATFORM="${CMPBENCH_PLATFORM:-bench}"
case "$PLATFORM" in
    bench) ;;
    rig) [ "${SUITE_PLATFORM_RIG:-0}" = 1 ] || die "CMPBENCH_PLATFORM=rig: this suite's numbers need the bench platform" ;;
    *) die "CMPBENCH_PLATFORM=$PLATFORM: bench or rig" ;;
esac
LOCKNET=192.168.120.
NODE_REPO=/src/mxfs
case "$TRACK" in
    v-sata|v-nvme)
        # v-nvme's drive (the 990 EVO Plus under clyde's root) does not give the same number
        # twice: the bench's own seq_write job run straight on its image, with nothing else on
        # clyde, gave 1894 / 676 / 750 / 744 / 518 MiB/s (platform_qual.sh host;
        # results-qual/host/20261030T155808Z).  v-sata's 870 EVO reproduces within 0.8%.
        [ "$TRACK" != v-nvme ] || die "v-nvme's drive does not reproduce (bench/cmpbench/platform_qual.sh host): use v-sata"
        PORTAL=192.168.121.1
        # Each guest's storage NIC gets this vCPU to itself (node/storage_vcpu.sh), so the
        # guests need one more vCPU than their workloads run on.
        STORAGE_VCPU=2
        # CMPBENCH_LANE=<letter> puts this invocation on the track's lane LUN
        # (cmpbench_luns.sh setup nvme<letter>).  Lanes no longer run side by
        # side: one bench runs at a time, with clyde to itself.
        TGT="iqn.2026-10.local.mxfs:cmpbench-${TRACK#v-}${CMPBENCH_LANE:-}"
        SCSTDEV="cmp${TRACK#v-}${CMPBENCH_LANE:-}"
        DEV="/dev/disk/by-path/ip-$PORTAL:3260-iscsi-$TGT-lun-0"
        . "$REPO/tests/lib/vmpool.sh"
        # shellcheck disable=SC2086  # --from appears only when CMPBENCH_NODES is set
        vmpool_take "$SUITE_REL $TRACK/$ROW/$N" "$N" --role "$PLATFORM" ${CMPBENCH_NODES:+--from "$CMPBENCH_NODES"} \
            --wait "${CMPBENCH_VM_WAIT:-0}" || die "the VM pool has no $N free $PLATFORM VMs for this row (tools/vm_pool.sh free --role $PLATFORM)"
        NODES=("${VMPOOL_NODES[@]}") ;;
    p-drbd)
        PHYS=1; DRBD=1; LOCKNET=192.168.1.; NODE_REPO=/root/mxfs-bench
        DEV=/dev/drbd0; TGT="drbd resource mxfs"; PORTAL=none
        case "$ROW" in mxfs-caw|cetrafs) die "DRBD does not pass COMPARE AND WRITE: p-drbd has no $ROW row" ;; esac
        [ "$N" -le 2 ] || die "the physical pair has two nodes"
        IFS=, read -r -a POOL <<<"${CMPBENCH_NODES:-192.168.1.80,192.168.1.81}"
        NODES=("${POOL[@]:0:$N}") ;;
    p-qnap|p-scst)
        PHYS=1; LOCKNET=192.168.1.; NODE_REPO=/root/mxfs-bench
        if [ "$TRACK" = p-qnap ]; then
            PORTAL=192.168.1.8; TGT="iqn.2004-04.com.qnap:ts-231p:iscsi.target-0.06b0e4"
        else
            PORTAL=192.168.0.26; TGT="iqn.2026-10.local.mxfs:cmpbench-pve"; SCSTDEV=cmppve
        fi
        DEV="/dev/disk/by-path/ip-$PORTAL:3260-iscsi-$TGT-lun-0"
        [ "$N" -le 2 ] || die "the physical pair has two nodes"
        IFS=, read -r -a POOL <<<"${CMPBENCH_NODES:-192.168.1.80,192.168.1.81}"
        NODES=("${POOL[@]:0:$N}") ;;
    *) die "track $TRACK is not wired yet" ;;
esac
if [ "$PHYS" = 1 ]; then
    for w in $SUITE_VM_ONLY_WL; do WLS=$(echo " $WLS " | sed "s/ $w / /g"); done
else
    for w in ${SUITE_PHYS_ONLY_WL:-}; do WLS=$(echo " $WLS " | sed "s/ $w / /g"); done
fi
# On the pair the row's filesystem is a Proxmox directory storage named for the device and the
# filesystem under it (<device>-<row>: qnap-gfs2, drbd-mxfs-tcp), mounted where Proxmox mounts
# its own (/mnt/pve/<name>), the same way for every filesystem; the storage list and every VM's
# disk line then say what is under it.  wl/guests.sh adds and removes the storage entry.
if [ "$PHYS" = 1 ]; then
    case "$TRACK" in p-drbd) pdev=drbd ;; p-qnap) pdev=qnap ;; p-scst) pdev=scst ;; esac
    export CB_STORE="$pdev-$ROW"
    MNT="/mnt/pve/$CB_STORE"
fi
# the suite's own refusals, now that the track is known (the bench: no host workload on the pair)
if declare -F suite_check_wls > /dev/null; then suite_check_wls; fi
NODE1=${NODES[0]}
NODE_CB=$NODE_REPO/$SUITE_REL
NODE_H=$NODE_REPO/harness
# CMPBENCH_MXFS_MODARGS: extra mxfs module arguments for a diagnostic run
# (e.g. stall_stacks=1); such a run belongs under its own CMPBENCH_RESULTS.
# CMPBENCH_MXFS_RELEASE: the MeshXFS package version the MeshXFS rows require on
# every node (node/fs.sh); a run of another build belongs under its own
# CMPBENCH_RESULTS.
FS="CMPBENCH_PHYS=$PHYS CMPBENCH_DRBD=$DRBD CMPBENCH_REPO=$NODE_REPO CMPBENCH_MXFS_MODARGS='${CMPBENCH_MXFS_MODARGS:-}' CMPBENCH_MXFS_PROBES='${CMPBENCH_MXFS_PROBES:-}' CMPBENCH_MXFS_RELEASE='${CMPBENCH_MXFS_RELEASE:-0.90.134}' bash $NODE_H/node/fs.sh"

STAMP=$(date -u +%Y%m%dT%H%M%SZ)
RUN="$SUITE_RESULTS/$TRACK/$ROW/${N}n/$STAMP"
# before anything is taken or powered: the row's runs need the tree's built module (KOMD5 below)
[ -f "$REPO/mxfs.ko" ] || die "the tree has no built module ($REPO/mxfs.ko): make modules first"
# What a single run is judged against: CMPBENCH_COMPARE's row, or for each workload the newest
# earlier row of this track/row/N on the same platform in which that workload passed (bands.py
# prev, asked when the run ends).  It was the newest row whose every run passed: one GFS2
# withdraw in md-shared's unmount then left every workload of the next row unjudged.
PREV="${CMPBENCH_COMPARE:-}"
RESTORE_EACH="${CMPBENCH_RESTORE_EACH:-1}"
mkdir -p "$RUN" || die "cannot create $RUN"
exec > >(tee -a "$RUN/driver.log") 2>&1
echo "=== cmpbench track=$TRACK row=$ROW N=$N nodes=${NODES[*]} workloads=[$WLS] reps=$REPS run=$RUN compare=${PREV:-each workload against its newest earlier passed run} restore_each=$RESTORE_EACH"

# on <timeout> <node> <cmd>: one remote command, stderr folded in, ssh noise dropped.
on() {
    local t="$1" h="$2"; shift 2
    timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
# waitpids <pid>...: wait for exactly these children.  A bare `wait` would also
# wait for the tee behind this script's own output (bash 5.1 waits for process
# substitutions too), which only ends when the script does.
waitpids() { local p; for p in "$@"; do wait "$p"; done; }

# on_all <timeout> <tag> <cmd>: the same command on every node at once; each
# node's output in $RUN/steps/<tag>.<node>; succeeds only if every node does.
on_all() {
    local t="$1" tag="$2" n rc=0 pids=(); shift 2
    mkdir -p "$RUN/steps"
    for n in "${NODES[@]}"; do
        ( on "$t" "$n" "$*" > "$RUN/steps/$tag.$n"; echo $? > "$RUN/steps/$tag.$n.rc" ) &
        pids+=($!)
    done
    waitpids "${pids[@]}"
    for n in "${NODES[@]}"; do
        [ "$(cat "$RUN/steps/$tag.$n.rc")" = 0 ] || { echo "  $tag failed on $n: $(tail -2 "$RUN/steps/$tag.$n" | tr '\n' ' ')"; rc=1; }
    done
    return $rc
}
step() { echo "--- $(date -u +%H:%M:%S) $*"; }

# clyde_quiet: a clyde bench has clyde to itself.  Succeeds iff no VM is running other than
# this row's nodes, no initiator other than theirs is logged into the bench target, and the
# rig is not halted; otherwise prints why.  Any other load shares the disk, the SCST target
# and the CPUs, so a number taken beside it is not this filesystem's.
clyde_quiet() {
    local others s n ok bad=""
    others=$(timeout 30 virsh -c qemu:///system list --name | grep -v '^$' | grep -vxF -f <(printf '%s\n' "${NODES[@]}"))
    [ -z "$others" ] || { echo "VMs running besides this row's nodes: $(echo $others)"; return 1; }
    for s in $(ls "/sys/kernel/scst_tgt/targets/iscsi/$TGT/sessions/" 2>/dev/null); do
        ok=0
        for n in "${NODES[@]}"; do case "$s" in *":$n-"*) ok=1 ;; esac; done
        [ "$ok" = 1 ] || bad="$bad $s"
    done
    [ -z "$bad" ] || { echo "other initiators on $TGT:$bad"; return 1; }
    [ ! -e "$REPO/.rig_halt" ] || { echo ".rig_halt is present"; return 1; }
}

# --- 1. take the nodes, and on clyde the whole host.
# A clyde track takes the rig lock EXCLUSIVE: a rig group's prep suspends the SCST target under
# the bench's LUN, so no rig run may start while a clyde row runs, and none may be running.
#
# A row locks what it actually shares, nothing more (CMPBENCH_LUN_WAIT=<s> waits that long for
# each resource lock instead of refusing at once):
#   clyde      /tmp/mxfs_res.clyde.lock: a track whose LUN is clyde's (v-*, p-scst) shares clyde's
#              SCST target, the drive under it and clyde's CPUs with every other such row; it also
#              takes the rig lock exclusive and, on a VM track, clyde_quiet.
#   the QNAP   /tmp/mxfs_res.qnap.lock: p-qnap's LUN is the QNAP, and so is the source share the
#              tree workloads read (the suite's SUITE_QNAP_WL), on any track.
#   the pair   its two nodes' locks (runlock_nodes, below), taken by every pair track.
# So a row on the pair over the QNAP or DRBD runs beside a clyde row: they share no disk, no
# target and no data path, only clyde as the place the drivers run (owner, 2026-11-02).
. "$REPO/tests/lib/runlock.sh"
what="$SUITE_REL $TRACK/$ROW/$N"
LOCK_WAIT="${CMPBENCH_LUN_WAIT:-0}"
uses_qnap=0
[ "$TRACK" = p-qnap ] && uses_qnap=1
for w in $WLS; do case " ${SUITE_QNAP_WL:-} " in *" $w "*) uses_qnap=1 ;; esac; done
if [ "$uses_qnap" = 1 ]; then
    runlock_take /tmp/mxfs_res.qnap.lock exclusive "$what" "$LOCK_WAIT" \
        || die "another row is using the QNAP: $(runlock_holder /tmp/mxfs_res.qnap.lock)"
fi
if [ "$PHYS" != 1 ] || [ -n "$SCSTDEV" ]; then
    runlock_take /tmp/mxfs_res.clyde.lock exclusive "$what" "$LOCK_WAIT" \
        || die "another row is using clyde's LUNs: $(runlock_holder /tmp/mxfs_res.clyde.lock)"
    runlock_take /tmp/mxfs_run.lock exclusive "$what" 0 \
        || die "a rig run is using clyde: $(runlock_holder /tmp/mxfs_run.lock)"
fi
if [ "$PHYS" != 1 ]; then
    why=$(clyde_quiet) || die "clyde is not quiet: $why"
    # A guest whose root disk sits on the drive under test writes its own journal, logs and
    # results there, and flushes it every few seconds: the bench measured that too (test11's
    # root on /mxfs cost seq_write 495 vs 512 MiB/s).  The LUN's drive carries the LUN only.
    # That is a speed number's condition, and a rig row takes none: the rig VMs' root disks
    # are on that drive (test1..test10, test19..), and a pass/fail row runs on them as they are.
    lun_disk=$(lsblk -no PKNAME,NAME "$(findmnt -no SOURCE -T "$(head -1 /sys/kernel/scst_tgt/devices/$SCSTDEV/filename)")" 2>/dev/null | awk '{print ($1 != "" ? $1 : $2)}' | head -1)
    [ "$PLATFORM" = bench ] || echo "  root disks not checked against the drive under test ($lun_disk): CMPBENCH_PLATFORM=$PLATFORM takes no speed number"
    [ "$PLATFORM" = bench ] && for n in "${NODES[@]}"; do
        root=$(timeout 30 virsh -c qemu:///system domblklist "$n" --details | awk '$2 == "disk" {print $4; exit}')
        rdisk=$(lsblk -no PKNAME,NAME "$(findmnt -no SOURCE -T "$(readlink -f "$root")")" 2>/dev/null | awk '{print ($1 != "" ? $1 : $2)}' | head -1)
        [ -n "$lun_disk" ] && [ "$rdisk" != "$lun_disk" ] || die "$n's root disk $root is on $lun_disk, the drive under test (move it, as harness/vmxml/ records for test11)"
    done
fi
# SUITE_CLYDE_ALONE=1 (the benchmark): a clyde row also takes the pair's two node locks, so it
# never measures with a pair row running beside it, nor a pair row start beside it.  One such row
# moved tree-untar-rm's untar 2.3% past its floor while 17 metrics held; until an A/B shows
# whether the pair row moved it, a measured clyde row runs with the pair idle.
if [ "${SUITE_CLYDE_ALONE:-0}" = 1 ] && [ "$PHYS" != 1 ]; then
    runlock_nodes "$what (clyde row, the pair kept idle)" 192.168.1.80 192.168.1.81 \
        || die "a pair row is running, and a benchmark row on clyde runs with the pair idle"
fi
# A VM track's nodes were taken from the pool above, their node locks and holds with them (taking
# them again here, in the same shell, would wait on its own locks).  The pair's hosts are fixed
# machines, not pool VMs, and are locked here.
if [ "$PHYS" = 1 ]; then
    runlock_nodes "cmpbench $TRACK/$ROW/$N" "${NODES[@]}" || die "a node is held by another run"
fi

NX_PREV=""
# switch_off <log>: every node's guest off at once (VM tracks).  A guest that is next started from
# its saved state, memory and disk, or booted fresh, has nothing to shut down cleanly for:
# lab_power.sh down's ACPI shutdown waited out its full 90 s on every restored bench guest before
# destroying it, at every row's end and before every reset.
# A guest destroyed while logged in leaves its session on clyde's target until SCST times the dead
# connection out, about a minute: a 1-node row started in that minute after a 2-node row found
# test12's session there and refused (clyde_quiet, "other initiators").  So each guest logs out
# first (a reachable guest does it in well under a second; one that does not answer is destroyed
# anyway and its session times out as before).
switch_off() {
    local n
    for n in "${NODES[@]}"; do
        [ "$(timeout 30 virsh -c qemu:///system domstate "$n" 2>/dev/null | head -1)" = "shut off" ] && continue
        echo "$(date -u +%T) logout $n: $(on 20 "$n" "iscsiadm -m node -u >/dev/null 2>&1; iscsiadm -m session 2>&1 | grep -c '^tcp' || true" | tail -1) sessions left" >> "$1"
        echo "$(date -u +%T) destroy $n" >> "$1"
        timeout 60 virsh -c qemu:///system destroy "$n" >> "$1" 2>&1 || return 1
    done
    [ "$PHYS" = 1 ] || echo "$(date -u +%T) target sessions after: $(ls "/sys/kernel/scst_tgt/targets/iscsi/$TGT/sessions/" 2>/dev/null | tr '\n' ' ')" >> "$1"
}
# rig_package (CMPBENCH_PLATFORM=rig): the release package on every node, installed as a user
# installs it, once the nodes are up; what each node had before goes to package_before.txt so the
# row's end takes it off again from a node that had none (a rig VM's board runs load the tree's
# module, and a packaged module beside it is what modprobe would find).  A MeshXFS row only.
rig_package() {
    local n pre
    case "$ROW" in mxfs-*) ;; *) return 0 ;; esac
    [ -n "${CMPBENCH_MXFS_DEB:-}" ] || die "CMPBENCH_PLATFORM=rig: a MeshXFS row needs CMPBENCH_MXFS_DEB, the package to install"
    step "install $(basename "$CMPBENCH_MXFS_DEB") on ${NODES[*]}"
    : > "$RUN/package_before.txt"
    for n in "${NODES[@]}"; do
        pre=$(on 30 "$n" "dpkg-query -W -f='\${Version}\n' mxfs 2>/dev/null | grep . || echo none" | tail -1)
        echo "$n ${pre:-none}" >> "$RUN/package_before.txt"
    done
    VM_PACKAGE_UP=1 "$REPO/bench/cmpbench/vm_package.sh" "$CMPBENCH_MXFS_DEB" "${CMPBENCH_MXFS_RELEASE:?}" "${NODES[@]}" > "$RUN/package.log" 2>&1 \
        || die "the package did not install on every node: $(grep -E 'FAILED' "$RUN/package.log" | head -3 | tr '\n' ' ')"
    grep -E '^vm_package: ' "$RUN/package.log" | sed 's/^/  /'
}
# rig_unpackage: the package off again from every node package_before.txt says had none.
rig_unpackage() {
    local n pre
    [ -f "$RUN/package_before.txt" ] || return 0
    while read -r n pre; do
        [ "$pre" = none ] || continue
        echo "$(date -u +%T) purge mxfs on $n: $(on 180 "$n" "umount -a -t mxfs 2>/dev/null; modprobe -r mxfs 2>/dev/null; DEBIAN_FRONTEND=noninteractive dpkg -P mxfs > /dev/null 2>&1; dpkg-query -W mxfs > /dev/null 2>&1 && echo STILL_INSTALLED || echo PURGED" | tail -1)" >> "$RUN/package.log"
    done < "$RUN/package_before.txt"
    grep -c PURGED "$RUN/package.log" | sed 's/^/  package purged from this many nodes that had none: /'
}
finish() {
    # SCST's iSCSI thread pool serves every target on clyde: give it back all CPUs
    [ "$PHYS" = 1 ] || [ "$PLATFORM" = rig ] || "$HARNESS/pin.sh" undo "$SCSTDEV" "${NODES[@]}" >> "$RUN/pin.log" 2>&1
    [ "$PLATFORM" = rig ] && rig_unpackage
    if [ "$PHYS" != 1 ] && [ "${CMPBENCH_KEEP_UP:-0}" != 1 ]; then
        step "powering the nodes down"
        switch_off "$RUN/power_down.log"
    fi
    # KVM's huge-page split back as the row found it (it was turned off before the guests booted)
    if [ -n "$NX_PREV" ]; then
        echo "$NX_PREV" | sudo -n tee /sys/module/kvm/parameters/nx_huge_pages > /dev/null
        echo "kvm.nx_huge_pages restored to $(cat /sys/module/kvm/parameters/nx_huge_pages)"
    fi
}
trap finish EXIT

# prepare_saved_guests <logdir>: every node the pool gave this row made ready to start from the
# row's saved guest (harness/vmsnap.sh prepare: the package of CMPBENCH_MXFS_DEB on a MeshXFS row,
# node/kaslr.sh off, the saved guest made again), so a row is never refused for a VM the pool
# handed it that no row had prepared.  This row holds the bench lock and the nodes, so vmsnap.sh
# is told whose they are (VMSNAP_ROW_PID) rather than taking them again: its own make refused
# against the row itself on 2026-11-06 ("a bench is running: <this row's pid>").
prepare_saved_guests() {
    local L="$1"
    VMSNAP_ROW_PID=$$ "$HARNESS/vmsnap.sh" prepare "$ROW" "${NODES[@]}" > "$L/prepare.log" 2>&1 \
        || die "prepare: $(grep -h VMSNAP_FAIL "$L/prepare.log" | tail -1)"
    grep -h -E '^VMSNAP_(READY|PREPARE|PREPARED|PACKAGE|LOCKS) ' "$L/prepare.log" | sed 's/^/  /'
}

# vm_up <logdir>: a VM track's guests, up for the row.  Run once as the row starts, and again by
# reset_nodes before a run that starts from the saved guest; its logs go to <logdir>.
vm_up() {
    local L="$1" n pct k
    # Every row starts from the guest saved for it (vmsnap.sh): its memory and disk as they were
    # right after the row's modules loaded, so every run executes the kernel's and the
    # filesystem's code from the same physical pages.  Booted fresh, xfs.ko sat at the same
    # address but on other pages each boot, and XFS md-private's create rate moved 3.2% with
    # them.  CMPBENCH_SNAPSHOT=0 boots fresh and loads the modules instead.  Either way the
    # guest is powered off first: `up` leaves a running guest as it is, and a row killed before
    # its exit trap left test11/test12 running with OCFS2 still on the LUN: the next two rows'
    # attach hung logging out under it.  `down` is a no-op for a guest already off.
    # CMPBENCH_FRESH_BOOT=0 skips the down and keeps the running guest: the control.
    step "power cycle"
    if [ "${CMPBENCH_FRESH_BOOT:-1}" != 0 ]; then
        "$REPO/scripts/lab_power.sh" down "${NODES[@]}" > "$L/power_down_pre.log" 2>&1 || die "power down before the row: $(tail -3 "$L/power_down_pre.log")"
    fi
    # Every guest page mapped 2 MiB, every boot.  KVM maps a guest page through a 2 MiB EPT
    # entry only where the host backs it with a 2 MiB page and, on this CPU (iTLB multihit,
    # kvm.nx_huge_pages=Y), only until the guest executes anything in that 2 MiB: then it is
    # split into 512 4 KiB entries.  With the split on, ~75% of each guest's memory was mapped
    # 4 KiB and where the splits fell moved with every boot; with it off md-shared created 5.5%
    # faster, but the guests start together and race for node 0's free 2 MiB blocks: one boot
    # backed test11 73% and test12 99.5% (the other boots ~86% each), and test11's 4 KiB share
    # cost that boot 2.4% of create.  So with both guests off: the split is turned off for the
    # row (the previous setting comes back when the row ends), the host's page cache is dropped
    # and node 0 compacted, and a guest that still boots with under THP_FLOOR (99%) of its RAM on
    # 2 MiB host pages refuses the row.  The integrity suite's floor is 0: a release's 8-node row
    # was refused for a guest at 97.6%, after 45 minutes of preparation, and it takes no speed number.
    if [ "${CMPBENCH_FRESH_BOOT:-1}" != 0 ] && [ "$PLATFORM" = bench ]; then
        # the setting found before the row, once: a restore later in the row finds it off already
        [ -n "$NX_PREV" ] || NX_PREV=$(cat /sys/module/kvm/parameters/nx_huge_pages)
        echo off | sudo -n tee /sys/module/kvm/parameters/nx_huge_pages > /dev/null \
            && [ "$(cat /sys/module/kvm/parameters/nx_huge_pages)" = N ] || die "cannot turn kvm.nx_huge_pages off"
        sync; echo 3 | sudo -n tee /proc/sys/vm/drop_caches > /dev/null
        # every NUMA node a guest's memory is bound to (node 0, and node 1 for the guests a 4-node
        # row places there: harness/pin.sh)
        for z in $(for n in "${NODES[@]}"; do timeout 30 virsh -c qemu:///system numatune "$n" --config 2>/dev/null | awk '$1=="numa_nodeset" {print $3}'; done | sort -u); do
            echo 1 | sudo -n tee "/sys/devices/system/node/node$z/compact" > /dev/null || die "cannot compact node $z"
        done
    fi
    if [ "$SNAP" = 1 ]; then
        "$HARNESS/vmsnap.sh" revert "$ROW" "${NODES[@]}" > "$L/vmsnap.log" 2>&1 || die "revert: $(tail -2 "$L/vmsnap.log" | tr '\n' ' ')"
        sed 's/^/  /' "$L/vmsnap.log"
    else
        "$REPO/scripts/lab_power.sh" up "${NODES[@]}" > "$L/power_up.log" 2>&1 || die "power up: $(tail -3 "$L/power_up.log")"
    fi
    [ "$PLATFORM" = bench ] && "$HARNESS/hoststate.sh" boot "${NODES[@]}" > "$L/hostmem_boot.txt"
    for n in "${NODES[@]}"; do
        [ "$PLATFORM" = bench ] || break
        pct=$(awk -v n="$n" '$1 == "HOSTMEM" && $3 == n {sub("thp_pct=", "", $6); print $6}' "$L/hostmem_boot.txt")
        awk -v p="${pct:-0}" -v floor="$THP_FLOOR" 'BEGIN {exit !(p + 0 >= floor + 0)}' \
            || die "$n booted with ${pct:-?}% of its RAM on 2 MiB host pages (under $THP_FLOOR%): $(grep -h "^HOSTMEM boot $n " "$L/hostmem_boot.txt")"
    done
    "$REPO/scripts/san_net.sh" attach "${NODES[@]}" > "$L/san_net.log" 2>&1 || die "storage network: $(tail -3 "$L/san_net.log")"
    on_all 120 src "mountpoint -q /src || { mkdir -p /src && mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }; ls $NODE_H/node/fs.sh" \
        || die "/src is not mounted on every node"
    # Every guest's code at the same addresses every boot (node/kaslr.sh): the kernel without
    # KASLR, and the iSCSI initiator and mxfs loaded by the initramfs before udev loads anything,
    # one module at a time.  XFS md-private created 33.4-40.0k files/s across boots by where its
    # code sat.  A guest set up otherwise, or whose initramfs load failed, refuses the row.
    [ "$PLATFORM" = bench ] || return 0
    step "boot layout"
    on_all 60 kaslr "bash $NODE_H/node/kaslr.sh show" || die "kaslr.sh show"
    # The initramfs loader's own log of this boot (node/modload.sh: a MODLOAD line per module,
    # MODLOAD_REREAD for reads of /proc/vmallocinfo that missed a loaded module, MODLOAD_FAIL and
    # why).  It is in /run and gone at the next power-down, and kaslr.sh show reports only
    # boot_load=ok|fail|none, so a refused boot otherwise keeps no reason.
    on_all 60 modlog "cat /run/cmpbench_modules_first.log" || true
    for n in "${NODES[@]}"; do
        k=$(grep -h '^KASLR ' "$RUN/steps/kaslr.$n" | tail -1)
        why=$(grep -h '^MODLOAD_FAIL' "$RUN/steps/modlog.$n" 2>/dev/null | tail -1)
        case " $k " in
            *" running=off aslr=0 next_boot=off modules_first=yes boot_current=yes boot_load=ok "*) ;;
            *) [ "$SNAP" = 1 ] && die "$n's saved guest was not made with the current node/kaslr.sh and node/modload.sh (harness/vmsnap.sh make $ROW $n): ${k:-no KASLR line}${why:+ -- $why}"
               die "$n's code does not sit at the same addresses every boot (harness/node/kaslr.sh off on it, then a fresh boot): ${k:-no KASLR line}${why:+ -- $why}" ;;
        esac
    done
    # The restored guest's modules on exactly the pages its record holds (vmsnap.sh check), or
    # the row measures something else.
    if [ "$SNAP" = 1 ]; then
        step "snapshot check"
        "$HARNESS/vmsnap.sh" check "$ROW" "${NODES[@]}" >> "$L/vmsnap.log" 2>&1 || die "snapshot check: $(tail -2 "$L/vmsnap.log" | tr '\n' ' ')"
        grep -h '^VMSNAP_CHECK_OK' "$L/vmsnap.log" | sed 's/^/  /'
    fi
}

if [ "$PHYS" = 1 ]; then
    # Ship the harness and the MeshXFS userspace it calls (no module: the
    # pair keeps the one it has loaded).
    step "ship harness to the pair"
    ( cd "$REPO" && tar czf "$RUN/tree.tgz" harness/node harness/wl harness/state.sh "$SUITE_REL/node" "$SUITE_REL/wl" tests/setup data/rigs.json \
        packaging/61-mxfs-stranded-path.rules tools/mkfs_mxfs tools/chk_mxfs tools/mxfs_admit_check.sh \
        tools/mxfs_rig_tag.sh tools/disklock_hb_dump.py tools/mxfs_lu_reset_witness.py tools/mxfs_fenced_path_reset.sh ) \
        || die "cannot pack the harness"
    for n in "${NODES[@]}"; do
        timeout 120 "$CB_SSH" "$n" SCP "$RUN/tree.tgz" /root/cmpbench_tree.tgz < /dev/null > /dev/null 2>&1 || die "copy harness to $n"
    done
    on_all 120 ship "rm -rf $NODE_REPO && mkdir -p $NODE_REPO && tar xzf /root/cmpbench_tree.tgz -C $NODE_REPO && ls $NODE_H/node/fs.sh" \
        || die "unpack harness"
else
    [ "$PLATFORM" = bench ] && [ "${CMPBENCH_FRESH_BOOT:-1}" != 0 ] && [ "${CMPBENCH_SNAPSHOT:-1}" != 0 ] && SNAP=1
    [ "$SNAP" = 1 ] && prepare_saved_guests "$RUN"
    vm_up "$RUN"
    [ "$PLATFORM" = rig ] && rig_package
fi

# --- 2. who the nodes are: one kernel, one lock-network address each.
# census <logdir>: each node's name, lock-network address and kernel (<logdir>/nodes.txt), and the
# cluster file every node's stack is configured from (<logdir>/cluster.txt, copied to each node:
# a physical node has no /src, and a restored guest's disk is the one it was saved with).
census() {
    local L="$1" i n line host ip krel kernels=""
    step "node census"
    : > "$L/cluster.txt"; : > "$L/nodes.txt"
    for ((i = 0; i < N; i++)); do
        n=${NODES[$i]}
        line=$(on 30 "$n" "echo CENSUS \$(hostname -s) \$(ip -4 -o addr show | grep -F ' inet $LOCKNET' | awk '{print \$4}' | cut -d/ -f1 | head -1) \$(uname -r)" | sed -n 's/^CENSUS //p' | tail -1)
        read -r host ip krel <<<"$line"
        [ -n "$ip" ] || die "$n has no lock-network (${LOCKNET}x) address: [$line]"
        echo "$((i + 1)) $host $ip" >> "$L/cluster.txt"
        echo "$n $host $ip $krel" >> "$L/nodes.txt"
        kernels="$kernels $krel"
    done
    [ "$(echo $kernels | tr ' ' '\n' | sort -u | wc -l)" = 1 ] || die "the nodes run different kernels:$kernels"
    cat "$L/nodes.txt"
    for n in "${NODES[@]}"; do
        timeout 60 "$CB_SSH" "$n" SCP "$L/cluster.txt" /root/cmpbench_cluster.txt < /dev/null > /dev/null 2>&1 || die "copy cluster file to $n"
    done
}
census "$RUN"

# --- 3. attach, form the filesystem fresh.
# attach_lun <logdir>: every node logged in to the track's iSCSI target and, on a VM track, the
# storage path pinned (<logdir>/pin.log).
attach_lun() {
    local L="$1" recvq=""
    step "attach to $TGT"
    [ "$PHYS" = 1 ] || [ "$PLATFORM" = rig ] || recvq=recvq
    on_all 120 attach "bash $NODE_H/node/attach.sh $PORTAL $TGT $recvq" || die "attach"
    # The platform layout that made the raw LUN give the same number every run
    # (platform_qual.sh lun): the storage NIC on a vCPU of its own inside each guest, then the
    # guests and the storage path's threads on the drive's NUMA node.  The pinning comes after
    # the attach because SCST starts the LUN's threads per initiator session.  VM tracks only:
    # the pair's hosts are no guests and their storage path is not clyde's (on the pair's
    # iSCSI tracks this step ran too and stopped every row at the guest-only STORAGE_VCPU).
    if [ "$PHYS" != 1 ] && [ "$PLATFORM" = bench ]; then
        step "storage vCPU + NUMA pinning"
        on_all 60 storagevcpu "bash $NODE_H/node/storage_vcpu.sh ${PORTAL%.*}. $STORAGE_VCPU" \
            || die "storage vCPU: $(cat "$RUN"/steps/storagevcpu.* | grep -h FAIL | head -2)"
        "$HARNESS/pin.sh" apply "$SCSTDEV" "${NODES[@]}" > "$L/pin.log" 2>&1 || die "pin: $(tail -2 "$L/pin.log")"
        export CB_SCSTDEV="$SCSTDEV" CB_STORAGE_VCPU="$STORAGE_VCPU"
    fi
}
if [ "$DRBD" = 1 ]; then
    # Both nodes Primary and the replication link up, before and after.
    step "check DRBD"
    on_all 30 drbd "drbdadm status mxfs" || die "drbdadm status"
    for n in "${NODES[@]}"; do
        grep -q 'role:Primary' "$RUN/steps/drbd.$n" && grep -q 'replication:Established' "$RUN/steps/drbd.$n" \
            && grep -q 'peer-disk:UpToDate' "$RUN/steps/drbd.$n" || die "DRBD on $n is not dual-primary and connected: $(tr '\n' ' ' < "$RUN/steps/drbd.$n")"
    done
else
    attach_lun "$RUN"
fi
# DRBD shows the device on both nodes: a node of the pair outside this row
# (the one-node XFS reference) must have nothing mounted from it, or this row's
# mkfs writes under a live filesystem.
if [ "$DRBD" = 1 ]; then
    for n in "${POOL[@]}"; do
        case " ${NODES[*]} " in *" $n "*) continue ;; esac
        step "unmount the pair's other node $n"
        out=$(on 120 "$n" "for m in /mnt/shared $MNT; do mountpoint -q \$m && { umount \$m || echo UMOUNT_FAIL \$m; }; done; grep -c drbd0 /proc/mounts")
        echo "$out" | grep -q UMOUNT_FAIL && die "cannot unmount on $n: $out"
        [ "$(echo "$out" | grep -E '^[0-9]+$' | tail -1)" = 0 ] || die "$n still has drbd0 mounted"
    done
fi
# stack_up: every node's filesystem stack configured and started for the row, from a clean node.
# `out` is local: the workload loop keeps each run's directory in its own `out`, and a restore
# runs this from inside that loop.
stack_up() {
    local keep="" out
    step "clean"
    [ "$SNAP" = 1 ] && keep=keepmods
    on_all 180 clean "$FS clean $MNT $keep" || die "clean"
    if [ "$PHYS" != 1 ] && [ "$SNAP" != 1 ] && [ "$PLATFORM" = bench ]; then
        step "modload $ROW"
        on_all 120 modload "$FS modload $ROW" || die "modload: $(cat "$RUN"/steps/modload.* | grep -h FAIL | head -2 | tr '\n' ' ')"
    fi
    step "config + start $ROW"
    on_all 60 config "$FS config $ROW /root/cmpbench_cluster.txt $DEV" || die "config"
    # The row's reservations start clean, cleared once from one node before any node starts its
    # stack: GFS2's dlm_controld registers each node's fence key as it starts, and a clear racing
    # that (or any clear after it) leaves GFS2 nothing to fence with (node/fs.sh pr_clear).
    if [ "$DRBD" != 1 ]; then
        out=$(on 60 "$NODE1" "$FS prclear $DEV"); echo "  $out" | tail -2
        grep -q 'PRCLEAR_OK keys=\[\]' <<<"$out" || die "reservations remain on the LUN before the row: $(tail -2 <<<"$out" | tr '\n' ' ')"
    fi
    on_all 120 start "$FS start $ROW $N" || die "start"
}
stack_up
# The tree's built module, the identity every MeshXFS mount checks and every remount passes on
# (harness/wl/remount.sh refuses an empty one).  A tree with no mxfs.ko (after a make clean) gave
# an empty identity that failed each remounting run mid-row; refuse the row instead.
KOMD5=$(md5sum "$REPO/mxfs.ko" 2>/dev/null | awk '{print $1}')
[ -n "$KOMD5" ] || die "the tree has no built module ($REPO/mxfs.ko): make modules first"

# reset_nodes <run-dir> <why>: start a VM track's nodes again from the row's saved guest, exactly
# as the row started, before the run in <run-dir>; the reset's logs stay with that run
# (<run-dir>/reset/) and its gate says why (RESET).  Every run on a VM track starts this way
# (RESTORE_EACH), as each workload was qualified (qualify.sh: one workload per row, each row from
# its restore): every run starts from the same guest, its code on the same physical pages,
# whatever ran before it in the row.  (A tree-walk find that moved 6.1% between two rows run back
# to back in one boot was later traced to the drive, not to the runs before it: wl/tree.sh soon.)
# It also keeps one filesystem's failure
# out of the rest of the row: a GFS2 withdraw in md-shared's unmount hangs the umount, a MeshXFS
# untar that outlived its bound kept the mount busy, and in both the next format found the device
# in use and the row ended there.  The physical pair is never powered from here: a run there that
# leaves a node unusable stops its row instead (return 1).
reset_nodes() {
    local d="$1" why="$2" L="$1/reset"
    if [ "$PHYS" = 1 ]; then
        echo "  $why: the pair is never powered from here, so the rest of this row is not run"
        echo "ROW_STOPPED $why" >> "$d/gate.txt"
        return 1
    fi
    mkdir -p "$L"
    step "reset the nodes: $why"
    # a guest kept running (CMPBENCH_FRESH_BOOT=0) is switched off here too: it is the one to replace
    switch_off "$L/power_down.log" || die "cannot switch the nodes off for the reset: $(tail -2 "$L/power_down.log" | tr '\n' ' ')"
    vm_up "$L"
    census "$L"
    cmp -s "$L/cluster.txt" "$RUN/cluster.txt" || die "the nodes came back with other names or lock-network addresses: $(tr '\n' ' ' < "$L/cluster.txt")"
    attach_lun "$L"
    stack_up
    echo "RESET $why" >> "$d/gate.txt"
}

# Every run gets a filesystem of its own, formatted and mounted fresh, and checked when it
# ends.  A filesystem shared by a row's runs hands each one the files, fill level and free-space
# layout the runs before it left, so a run's number depended on its place in the row.
# form_fs <dir>: mkfs on the first node, mount there, then on the rest at once.
# A format or mount that fails is the run's result (FORM_FAIL in <dir>/gate.txt, return 1): the
# row goes on from the saved guest (reset_nodes), and only the row's description dies of it.
form_fs() {
    local d="$1" n pids=()
    on 900 "$NODE1" "$FS mkfs $ROW $DEV $N" > "$d/mkfs.log"
    grep -q MKFS_OK "$d/mkfs.log" || { echo "FORM_FAIL mkfs: $(tail -3 "$d/mkfs.log" | tr '\n' ' ')" >> "$d/gate.txt"; return 1; }
    FSID=$(grep -o ' fsid=[^ ]*' "$d/mkfs.log" | head -1 | cut -d= -f2)
    WWID=$(grep -o ' wwid=[^ ]*' "$d/mkfs.log" | head -1 | cut -d= -f2)
    # what a workload needs to bring a power-cut node back into this filesystem (wl/integ.sh)
    export CB_FSID="$FSID" CB_WWID="$WWID"
    on 300 "$NODE1" "$FS mount $ROW $DEV $MNT $FSID $WWID $KOMD5" > "$d/mount.$NODE1"
    grep -q MOUNT_OK "$d/mount.$NODE1" || { echo "FORM_FAIL mount on $NODE1: $(tail -3 "$d/mount.$NODE1" | tr '\n' ' ')" >> "$d/gate.txt"; return 1; }
    for n in "${NODES[@]:1}"; do
        ( on 300 "$n" "$FS mount $ROW $DEV $MNT $FSID $WWID $KOMD5" > "$d/mount.$n" ) &
        pids+=($!)
    done
    [ "${#pids[@]}" = 0 ] || waitpids "${pids[@]}"
    for n in "${NODES[@]:1}"; do
        grep -q MOUNT_OK "$d/mount.$n" || { echo "FORM_FAIL mount on $n: $(tail -3 "$d/mount.$n" | tr '\n' ' ')" >> "$d/gate.txt"; return 1; }
    done
}
# retire_fs <dir>: unmount everywhere and check; the verdict goes into the run's gate.txt.  Each
# node's unmount output is kept with the run: the step files are rewritten by the next unmount.
retire_fs() {
    local d="$1" n urc=0
    on_all 180 umount "$FS umount $MNT" || urc=1
    for n in "${NODES[@]}"; do cp "$RUN/steps/umount.$n" "$d/umount.$n" 2>/dev/null; done
    [ "$urc" = 0 ] || { echo "UMOUNT_FAIL" >> "$d/gate.txt"; return 1; }
    on 1800 "$NODE1" "$FS check $ROW $DEV" > "$d/check.log"
    if grep -q CHECK_OK "$d/check.log"; then echo "FS_CHECK_OK" >> "$d/gate.txt"
    else echo "FS_CHECK_FAIL $(tail -3 "$d/check.log" | tr '\n' ' ')" >> "$d/gate.txt"; return 1; fi
}
# The row's description comes from a filesystem formatted only for it, before any run.
describe_row() {
    local d="$RUN/describe"
    mkdir -p "$d"
    form_fs "$d" || die "$(tail -1 "$d/gate.txt")"
    on_all 30 describe "$FS describe $ROW" || die "describe"
    cat "$d/mkfs.log" "$RUN/steps/describe.$NODE1" > "$RUN/config.txt"
    echo "MOUNT_OPTS $(grep -h MOUNT_OK "$d"/mount.* | head -1)" >> "$RUN/config.txt"
    if [ "$DRBD" = 1 ]; then
        echo "LUN $DEV $(grep -h '^DRBD' "$RUN/steps/describe.$NODE1")" >> "$RUN/config.txt"
    elif [ -n "$SCSTDEV" ]; then
        echo "LUN $TGT portal=$PORTAL size_mb/o_direct/write_through=$(sudo cat /sys/kernel/scst_tgt/devices/$SCSTDEV/{size_mb,o_direct,write_through} 2>/dev/null | tr '\n' ' ')" >> "$RUN/config.txt"
    else
        echo "LUN $TGT portal=$PORTAL $(grep -h ATTACH_OK "$RUN/steps/attach.$NODE1")" >> "$RUN/config.txt"
    fi
    if [ "$PHYS" != 1 ]; then
        # guest size is part of the platform: with 2.5 of 4 GiB ballooned, buffered reads and
        # mdtest stat swung ~10% between runs by how much of their working set stayed cached.
        # So is when the host backs the guest's RAM: without immediate allocation the first
        # workload after boot took the host's first-touch faults (24,625 during one integrity
        # copy, 28 in the next run's) and the guest counted them as its own system time.
        for n in "${NODES[@]}"; do
            echo "GUEST $n vcpus=$(timeout 30 virsh -c qemu:///system vcpucount "$n" --live --active) mem_kib=$(timeout 30 virsh -c qemu:///system dommemstat "$n" | awk '$1=="actual" {print $2}') mem_alloc=$(timeout 30 virsh -c qemu:///system dumpxml "$n" | grep -o "allocation mode='[a-z]*'" | cut -d"'" -f2)" >> "$RUN/config.txt"
        done
        echo "PLATFORM $PLATFORM" >> "$RUN/config.txt"
    fi
    if [ "$PHYS" != 1 ] && [ "$PLATFORM" = bench ]; then
        grep -h STORAGE_VCPU "$RUN"/steps/storagevcpu.* | sed 's/^/GUEST /' >> "$RUN/config.txt"
        grep -h PIN_APPLIED "$RUN/pin.log" >> "$RUN/config.txt"
        # How the host backs and maps each guest's RAM (bench/cmpbench/hoststate.sh): the share
        # on 2 MiB host pages, decided at boot by how fragmented node 0 is, and KVM's EPT
        # mappings by size.  KVM's switches that change those mappings are recorded with them:
        # with nx_huge_pages on (this CPU has iTLB multihit), every 2 MiB page a guest executes
        # from is mapped as 512 4 KiB pages.  Recorded to be read, not keyed on.
        echo "HOSTKVM nx_huge_pages=$(cat /sys/module/kvm/parameters/nx_huge_pages 2>/dev/null) nx_recovery_ratio=$(cat /sys/module/kvm/parameters/nx_huge_pages_recovery_ratio 2>/dev/null) halt_poll_ns=$(cat /sys/module/kvm/parameters/halt_poll_ns 2>/dev/null) itlb_multihit=\"$(cat /sys/devices/system/cpu/vulnerabilities/itlb_multihit 2>/dev/null)\"" >> "$RUN/config.txt"
        "$HARNESS/hoststate.sh" row "${NODES[@]}" >> "$RUN/config.txt"
        # The mapping policy is part of the platform (bands.py keys on GUEST lines): a band
        # measured with the split on, or on part-4 KiB backing, does not judge a run without.
        [ -n "$NX_PREV" ] && echo "GUEST HOSTMAP nx_huge_pages=$(cat /sys/module/kvm/parameters/nx_huge_pages) thp_floor=$THP_FLOOR%" >> "$RUN/config.txt"
    fi
    # What each node's kernel was told about the LUN's cache (a write-back cache makes the
    # filesystems send cache flushes and FUA writes), and whether anything in the guest moves
    # interrupts (irqbalance would undo the storage NIC's vCPU).  Not a platform line for
    # bands.py: recorded to be read, not keyed on.
    on_all 30 initiator "d=\$(basename \$(readlink -f $DEV)); echo \"INITIATOR \$(hostname -s) dev=\$d write_cache=\$(tr ' ' _ < /sys/block/\$d/queue/write_cache) fua=\$(cat /sys/block/\$d/queue/fua) irqbalance=\$(systemctl is-active irqbalance 2>/dev/null)\"" \
        && grep -h '^INITIATOR ' "$RUN"/steps/initiator.* >> "$RUN/config.txt"
    # Where each guest takes its lock network's interrupts: the storage NIC's are placed
    # (node/storage_vcpu.sh), these are wherever the guest kernel put them at boot.
    on_all 30 locknic "n=\$(ip -o -4 addr show | awk -v p=' inet $LOCKNET' 'index(\$0, p) {print \$2; exit}'); v=\$(basename \$(readlink -f /sys/class/net/\$n/device)); echo \"LOCKNIC \$(hostname -s) dev=\$n vio=\$v irqs=\$(for i in \$(grep -E \" \$v-(input|output)\" /proc/interrupts | cut -d: -f1); do echo -n \"\$i:\$(cat /proc/irq/\$i/effective_affinity_list) \"; done)\"" \
        && grep -h '^LOCKNIC ' "$RUN"/steps/locknic.* >> "$RUN/config.txt"
    # Where each guest's code sits (node/kaslr.sh): the kernel's base and the modules loaded
    # before the row's own, the same for every row.  A platform line: a band measured with the
    # code elsewhere does not judge a run (bands.py keys on GUEST lines).  The row's own modules
    # (ROWCODE, read, not keyed) sit in the hole mxfs left, which node/fs.sh modload checked, so
    # a band qualified on one filesystem judges every row on the same nodes.
    # A row started from a saved guest keys on it instead (GUEST SNAPSHOT): its pfn digest covers
    # every module's address and physical frames, so a band qualified on one saved guest does not
    # judge a run from another, nor from a fresh boot.
    if [ "$PHYS" != 1 ] && [ "$PLATFORM" = bench ]; then
        for n in "${NODES[@]}"; do
            k=$(grep -h '^KASLR ' "$RUN/steps/kaslr.$n" | tail -1)
            echo "GUEST CODE $n $(grep -oE '(text|running|pre_mods|boot_mods)=[^ ]*' <<<"$k" | tr '\n' ' ' | sed 's/ $//')" >> "$RUN/config.txt"
            if [ "$SNAP" = 1 ]; then
                s=$(grep -h "^VMSNAP_REVERTED $n " "$RUN/vmsnap.log" | tail -1)
                echo "GUEST SNAPSHOT $n $(grep -oE '(name|made|pfn)=[^ ]*' <<<"$s" | tr '\n' ' ' | sed 's/ $//')" >> "$RUN/config.txt"
                echo "ROWCODE $n $(grep -h "^VMSNAP $n " "$HARNESS/vmsnap/$n.$ROW.txt" | grep -oE 'mods=[^ ]*')" >> "$RUN/config.txt"
            else
                echo "ROWCODE $n $(grep -h '^MODLOAD_OK ' "$RUN/steps/modload.$n" | cut -d' ' -f2-)" >> "$RUN/config.txt"
            fi
        done
    fi
    on_all 180 umount "$FS umount $MNT" || die "unmount after describe"
}
step "describe $ROW"
describe_row

# --- 4. the workloads.  Each repetition starts from dropped caches and a
#        kernel-log mark; the gate reads every node's log from that mark.
gate() {
    local out="$1" mark="$2" n hits bad=0
    # <run>/fenced_by_design names a node the workload meant to lose the filesystem and that came
    # back by itself (wl/integ.sh): its own report of that loss is not a failure (node/kscan.sh)
    on_all 60 "kscan" "f=0; case ' $(cat "$out/fenced_by_design" 2>/dev/null | tr '\n' ' ') ' in *\" \$(hostname -s) \"*) f=1 ;; esac; bash $NODE_H/node/kscan.sh '$mark' '$KPAT' '$KPAT_INFO' \$f | sed -n 's/^KSCAN_END /KSCAN /p'; echo KMARK \$(dmesg | sed -n '/$mark/,\$p' | grep -E -c '$KMARK'); dmesg | grep -q '$mark' || echo NOMARK"
    # Every run keeps each node's kernel log from its mark, pass or fail: a passing run kept
    # nothing, so what a filesystem logged that no pattern matched could never be checked.
    # CMPBENCH_KLOG_TAIL (default 5000) is how many of those lines are kept, the last ones; 0
    # keeps every line from the mark, for a diagnostic run whose evidence can sit early in a
    # long log (a report printed seconds into a run that then logs thousands of lines).
    local keep="| tail -${CMPBENCH_KLOG_TAIL:-5000}"
    [ "${CMPBENCH_KLOG_TAIL:-5000}" = 0 ] && keep=""
    for n in "${NODES[@]}"; do
        on 60 "$n" "dmesg | sed -n '/$mark/,\$p' $keep" > "$out/kernel_log.$n.txt"
    done
    for n in "${NODES[@]}"; do
        if grep -q NOMARK "$RUN/steps/kscan.$n"; then
            echo "GATE_FAIL $n mark rotated out of the kernel log" >> "$out/gate.txt"; bad=1; continue
        fi
        hits=$(sed -n 's/^KSCAN //p' "$RUN/steps/kscan.$n" | tail -1)
        marks=$(sed -n 's/^KMARK //p' "$RUN/steps/kscan.$n" | tail -1)
        [ "${marks:-0}" = 0 ] || echo "GATE_MARKERS $n $marks line(s) match KMARK ($KMARK): evidence for the defect queue, not a verdict" >> "$out/gate.txt"
        if [ "${hits:-x}" != 0 ]; then
            on 60 "$n" "bash $NODE_H/node/kscan.sh '$mark' '$KPAT' '$KPAT_INFO' $(grep -qx "$n" "$out/fenced_by_design" 2>/dev/null && echo 1 || echo 0) | head -20" > "$out/kernel.$n.txt"
            echo "GATE_FAIL $n $hits kernel log lines match" >> "$out/gate.txt"; bad=1
            # the matching lines alone lose the cause that precedes them
            on 60 "$n" "dmesg | sed -n '/$mark/,\$p' | tail -600" > "$out/dmesg.$n.txt"
        fi
    done
    [ "$bad" = 0 ] && echo "GATE_OK" >> "$out/gate.txt"
    return $bad
}

export CB_NODE_IPS="$(awk '{print $3}' "$RUN/cluster.txt" | tr '\n' ' ')"
export CB_NODE_CB="$NODE_CB" CB_NODE_H="$NODE_H" CB_HARNESS="$HARNESS"
# the gate's patterns, for a workload that grades the log of a node it power-cycles (wl/integ.sh)
export CB_KPAT="$KPAT" CB_KPAT_INFO="$KPAT_INFO"
# What a workload needs to bring a power-cut node back as a member of this row
# (wl/integ.sh): the row's stack and mount, exactly as above.
export CB_FS="$FS" CB_ROW="$ROW" CB_N="$N" CB_DEV="$DEV" CB_FSID="$FSID" CB_WWID="$WWID" \
       CB_KOMD5="$KOMD5" CB_PORTAL="$PORTAL" CB_TGT="$TGT" CB_PHYS="$PHYS"
# The pair's fio is not clyde's version, and fio's client and servers must
# match: the client runs on the pair's first node.
[ "$PHYS" = 1 ] && export CB_FIO_CLIENT="$NODE1"
failed=0
first=1
# Why the next run has to start from the saved guest whatever RESTORE_EACH says (on the pair:
# why the row stops there): set by a run that left a node unusable.
unusable=""
for wl in $WLS; do
    cmd=$(wl_cmd "$wl"); [ -n "$cmd" ] || die "unknown workload $wl"
    reps=$(wl_reps "$wl")
    jout=""     # the last run of this workload that passed: where its row-level judgment is kept
    for ((r = 1; r <= reps; r++)); do
        out="$RUN/$wl/r$r"; mkdir -p "$out"
        # The row's first run follows the row's own start; every later run on a VM track starts
        # from the saved guest too, and on any track after a run that left a node unusable.
        if [ "$first" = 0 ] && { [ -n "$unusable" ] || { [ "$PHYS" != 1 ] && [ "$RESTORE_EACH" = 1 ]; }; }; then
            reset_nodes "$out" "${unusable:-every run starts from the saved guest}" || { failed=1; break 2; }
        fi
        first=0; unusable=""
        mark="CMPBENCH-MARK-$STAMP-$wl-r$r"
        step "$wl run $r/$reps"
        if ! form_fs "$out"; then
            echo "  $wl r$r: $(tail -1 "$out/gate.txt")"
            failed=1; unusable="the format or mount for $wl r$r failed"
            continue
        fi
        # The filesystem under test must still be mounted on every node: after
        # a mount is withdrawn and taken down, a workload would otherwise write
        # into the bare mountpoint on the node's root disk (it filled pve1's).
        # The kernel's mount table decides; mountpoint(1) has reported a
        # withdrawn mount as absent and an absent one as present.
        if ! on_all 30 "mnt" "awk -v m=$MNT '\$2==m{f=1} END{exit !f}' /proc/mounts && stat -f $MNT >/dev/null"; then
            echo "  $wl r$r: $MNT is not mounted on every node"
            echo "NOT_MOUNTED" >> "$out/gate.txt"
            failed=1; unusable="$MNT was not mounted on every node for $wl r$r"
            continue
        fi
        on_all 120 "drop" "sync; echo 3 > /proc/sys/vm/drop_caches; echo $mark > /dev/kmsg; echo ok" || die "drop caches"
        # The nodes and the drive idle before the run, after the format and the cache drop (rest_s)
        rest=$(rest_s "$wl")
        if [ "$rest" -gt 0 ]; then
            echo "REST ${rest}s from $(date -u +%T)" >> "$out/gate.txt"
            sleep "$rest"
        fi
        echo "HOST loadavg=$(cut -d' ' -f1-3 /proc/loadavg) cmpbench_drivers=$(ps -o pid= -C cmpbench.sh | wc -l) running_vms=$(sudo virsh -c qemu:///system list --name 2>/dev/null | grep -c .)" > "$out/host.txt"
        # Clyde to itself before and after the run: a run with anything else on the host is
        # void, never a result, and the row stops there.
        if [ "$PHYS" != 1 ] && ! why=$(clyde_quiet); then
            echo "VOID before the run: $why" >> "$out/gate.txt"; echo "  $wl r$r VOID: $why"; failed=1; break 2
        fi
        # The host's backing and KVM's mappings of each guest's RAM, just before and just after
        # the run (outside its timing): they move within a boot as the guest executes code in new
        # places and KVM's recovery re-merges split pages.
        [ "$PHYS" = 1 ] || [ "$PLATFORM" = rig ] || "$HARNESS/hoststate.sh" pre "${NODES[@]}" >> "$out/host.txt"
        bound=$(wl_bound "$wl")
        # CB_REST_S: the rest this run had, for a workload whose own later phase reads right after
        # its own write burst (wl/fio.sh fio-own-buf gives the drive the same rest in between)
        CB_BOUND="$bound" CB_MARK="$mark" CB_REST_S="$rest" timeout -k 60 "$bound" "$cmd" "$wl" "$out" "$MNT" "${NODES[@]}" > "$out/workload.log" 2>&1
        rc=$?
        [ "$PHYS" = 1 ] || [ "$PLATFORM" = rig ] || "$HARNESS/hoststate.sh" post "${NODES[@]}" >> "$out/host.txt"
        if [ "$PHYS" != 1 ] && ! why=$(clyde_quiet); then
            echo "VOID after the run: $why" >> "$out/gate.txt"; echo "  $wl r$r VOID: $why"; failed=1; break 2
        fi
        if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
            echo "DNF bound=${bound}s" >> "$out/gate.txt"
            echo "  $wl r$r did not finish within ${bound}s"
        fi
        # A workload whose input changed under it exits 3 (wl/devtree.sh, wl/guest_devtree.sh: a
        # tree changed in the share during the run): the run measured the share, not the
        # filesystem, so it is void, never a result, and the report shows it as one.
        [ "$rc" = 3 ] && echo "VOID the workload's input changed during the run: $(grep -h -m1 '^SOURCE_CHANGED' "$out/workload.log" "$out"/devtree.log 2>/dev/null | cut -c1-200)" >> "$out/gate.txt"
        echo "WORKLOAD_RC $rc" >> "$out/gate.txt"
        # MeshXFS's switches and counters as the workload left them, with every run, pass or fail: a
        # 16-node rename that stalled for 31 s left none, and which lock it waited for was not known.
        [ "${ROW#mxfs}" = "$ROW" ] || on_all 20 params "grep -s . /sys/module/mxfs/parameters/* | sed 's|.*/||'"
        [ "${ROW#mxfs}" = "$ROW" ] || for n in "${NODES[@]}"; do cp "$RUN/steps/params.$n" "$out/params.$n.txt" 2>/dev/null; done
        # The kernel-log verdict covers the unmount and the check too, so it is read after them:
        # read before, it passed a GFS2 run whose node withdrew a second later in the unmount
        # (`Unable to write revokes`), and the run said only UMOUNT_FAIL.
        retire_fs "$out"; crc=$?
        gate "$out" "$mark"; grc=$?
        # a filesystem left mounted, or whose unmount hung, makes the next format find the device in use
        grep -q UMOUNT_FAIL "$out/gate.txt" && unusable="the unmount after $wl r$r failed"
        if [ -n "${CMPBENCH_RELOAD_FSMOD:-}" ] && [ "$r" -lt "$reps" ]; then
            rev=$(echo "$CMPBENCH_RELOAD_FSMOD" | tr ' ' '\n' | tac | tr '\n' ' ')
            on_all 60 reload "rmmod $rev && n=\$((1 + RANDOM % 512)) && taskset -c 0 dd if=/dev/zero of=/dev/shm/cmpbench_pad bs=4k count=\$n status=none && taskset -c 0 modprobe -a $CMPBENCH_RELOAD_FSMOD && rm -f /dev/shm/cmpbench_pad && echo RELOADED pad_pages=\$n \$(awk '\$1 ~ /^($(echo $CMPBENCH_RELOAD_FSMOD | tr ' ' '|'))\$/ {printf \"%s@%s \", \$1, \$6}' /proc/modules)" \
                || die "module reload: $(cat "$RUN"/steps/reload.* | tail -2 | tr '\n' ' ')"
            grep -h RELOADED "$RUN"/steps/reload.* | sed 's/^/AFTER_RUN /' >> "$out/gate.txt"
        fi
        if [ "$rc" != 0 ] || [ "$grc" != 0 ] || [ "$crc" != 0 ]; then
            echo "  $wl r$r FAILED (workload rc=$rc, gate rc=$grc, check rc=$crc): $(tail -2 "$out/workload.log" | tr '\n' ' ')"
            failed=1
        else
            jout="$out"
        fi
        # A run that reached its bound is the result (DNF with the bound); the
        # remaining runs would wait out the same bound again and change nothing.
        if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
            [ "$r" -lt "$reps" ] && echo "  $wl: runs $((r + 1))-$reps skipped after DNF" && echo "DNF_SKIPPED_REST $((reps - r))" >> "$out/gate.txt"
            break
        fi
    done
    # The suite's judgment of the workload's row result (the bench's band check), if it has one.
    if [ -n "$jout" ] && declare -F suite_judge > /dev/null; then
        suite_judge "$wl" "$jout"
    fi
done

# --- 5. take the stack down.  Each run's filesystem was checked when the run ended; the row's
#        verdict says whether every one of them came back clean.  A row stopped partway (a
#        VOID or a lost mount) may still have its last filesystem mounted.
step "unmount + verdict"
on_all 180 umount "$FS umount $MNT" || failed=1
bad=$(grep -l -E 'FS_CHECK_FAIL|UMOUNT_FAIL' "$RUN"/*/r*/gate.txt 2>/dev/null | sed "s#^$RUN/##; s#/gate.txt##" | tr '\n' ' ')
if [ -z "$bad" ]; then echo "FS_CHECK_OK" >> "$RUN/verdict.txt"
else echo "FS_CHECK_FAIL after $bad" >> "$RUN/verdict.txt"; failed=1; fi
on_all 120 stop "$FS stop $ROW"
on_all 180 clean2 "$FS clean $MNT"
# The pair over iSCSI logs out again: it is left holding no session.
if [ "$PHYS" = 1 ] && [ "$DRBD" != 1 ]; then
    on_all 60 detach "iscsiadm -m node -u >/dev/null 2>&1; iscsiadm -m node -o delete >/dev/null 2>&1; iscsiadm -m session 2>&1 | grep -c '^tcp' || true"
fi
# The pair is left as it was found: MeshXFS mounted at /mnt/shared.  A
# MeshXFS row's checked filesystem is mounted back there; the other rows
# leave the device to the next row's mkfs (the pair's matrix ends on MeshXFS).
if [ "$DRBD" = 1 ] && [ "$ROW" = mxfs-tcp ] && grep -q FS_CHECK_OK "$RUN/verdict.txt"; then
    for n in "${NODES[@]}"; do
        on 120 "$n" "$FS restore $DEV /mnt/shared" > "$RUN/restore.$n"
        grep -q RESTORE_OK "$RUN/restore.$n" || echo "  restore on $n failed: $(tail -2 "$RUN/restore.$n" | tr '\n' ' ')"
    done
fi

[ "$failed" = 0 ] && echo "RUN_OK" >> "$RUN/verdict.txt" || echo "RUN_FAILED" >> "$RUN/verdict.txt"
step "done: $(tr '\n' ' ' < "$RUN/verdict.txt")  $RUN"
# The suite's own step once the row's verdict is written (the integrity suite's report), if it has one.
if declare -F suite_done > /dev/null; then suite_done; fi
exit $failed
