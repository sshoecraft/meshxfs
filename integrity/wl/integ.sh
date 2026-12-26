#!/bin/bash
# Data-integrity workloads of the comparison benchmark (bench/README.md,
# "Data integrity").  Runs on clyde; node/stampio.py does the I/O on the nodes.
#
#   wl/integ.sh <workload> <outdir> <mnt> <node>...
#
# One rule for every check: what was written is recorded OFF the filesystem
# under test.  Every block a node writes carries a stamp (run, node, file,
# block, generation, CRC); a node reports a write only after fsync() returned,
# and that report streams over ssh into a ledger file here on clyde.  The
# verifier reads every block back with O_DIRECT and judges it against the
# ledgers, never against the filesystem's own view.  A verify counts:
#   ok        the block holds an acknowledged generation, intact
#   missing   zeros where an acknowledged write was
#   torn      a block that is not one complete write (CRC)
#   stale     an older generation than the last one acknowledged
#   foreign   another file's or another offset's data
#   future    a generation that was never written
#   gone      a file with acknowledged writes that no longer exists
#   inflight  a torn block of an overwrite cut short by a power cut, never
#             acknowledged: allowed, as POSIX leaves it undefined
# Any count but ok, unwritten and inflight fails the run.
#
#   integ-ledger     every node rewrites its own 16 files x 64 blocks for 20
#                    generations at once; then EVERY node verifies EVERY
#                    node's files (cross-node reads after dropped caches)
#   integ-overlap    every node writes random 4 KiB blocks of ONE shared file
#                    for 60 s, fsync after each batch; then every node checks
#                    every block is one complete write of the right offset
#   integ-raw        read-after-write: node k writes and fsyncs a block, tells
#                    node k+1 over the lock network, which reads it at once
#                    (O_DIRECT) and must see that generation or later; 60 s
#   integ-churn      every node creates, writes, fsyncs, deletes and reads
#                    files in one shared directory for 120 s; every block ever
#                    read must be its own file's data; then a full check: no
#                    acknowledged file lost, no deleted file back, nothing foreign
#   integ-samefile   one file, two nodes: every node rewrites its own file
#                    through one open fd (reading it back after each fsync)
#                    while it unlinks, truncates or renames the next node's
#                    file (its own on one node), 60 s per mode: replace (the
#                    name taken from the open file by unlink or rename-over, a
#                    stamped replacement put under it; the orphan must keep its
#                    writer's data, a replacement must only hold its own),
#                    truncate, rename (into a subdirectory and back); then
#                    every node checks every name the ledgers leave, exactly
#   integ-append     four processes on every node, for 60 s, each in turn at
#                    random: append one numbered line to one of six files all
#                    nodes share, add one to a shared counter under a POSIX
#                    lock, make, move and remove files in two shared
#                    directories.  Every line whose write returned must be
#                    there once and in its writer's order, every increment and
#                    every name, on every node; no system call may take longer
#                    than the stall limit.  With one process a node this finds
#                    nothing: it takes a second one to work on a file its node
#                    has just been given
#   integ-reflink    every node writes a 1 MiB source; every node clones every
#                    node's source 8 times at once (FICLONE), each clone read
#                    back equal to its source, then a quarter of it rewritten;
#                    then every owner rewrites a quarter of its source while
#                    deleting half its clones; every node checks the sources
#                    hold their rewrites, the clones their own blocks and the
#                    source's original data, the deleted clones gone.  A
#                    filesystem without FICLONE: INTEG_UNSUPPORTED, a failure
#   integ-soak       INTEG_SOAK_S (1800) of contention on every node at once:
#                    temp files renamed over 64 shared names, shared names
#                    unlinked, read and listed; and a counter file behind a
#                    POSIX lock, read, incremented, fsynced.  Every value must
#                    be written exactly once (a duplicate is a lost update),
#                    every shared name must hold a file renamed there, and no
#                    operation may take longer than the stall limit
#   integ-stall      (VMs only) every node runs the ledger writer; 15 s in, the
#                    last node's storage traffic is dropped for 90 s (tc netem
#                    inside that guest, on its route to the portal): past every
#                    filesystem's heartbeat or lease, short of the iSCSI
#                    replacement timeout.  The stalled node rides through or
#                    loses the filesystem and is power-cycled back in; every
#                    acknowledged write verifies everywhere; no survivor's write
#                    may take longer than the stall limit
#   integ-powercut   (VMs only) every node runs the ledger writer; the last
#                    node is powered off (virsh destroy) 8-30 s in; the
#                    survivors verify everything, the victim's acknowledged
#                    writes included; the victim boots, rejoins and verifies
#                    everything too.  CMPBENCH_POWERCUTS cycles per run (5).
#   integ-partition  (VMs only) every node runs the ledger writer; 15 s in the
#                    last node's lock network to the others is cut (iptables,
#                    the LUN stays reachable).  Whichever side keeps the
#                    filesystem then overwrites the other side's files; after
#                    20 s more, nothing the cut-off side wrote may have landed
#                    over that (stale), and no write it was told was durable
#                    may be missing.  Every node is restored and verifies.
#
# Bounds are provisional until a measured XFS/MeshXFS run sets them.

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@"); N=${#NODES[@]}; NODE1=${NODES[0]}
: "${CB_SSH:?}" "${CB_NODE_CB:?}" "${CB_NODE_H:?}"
CB="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
REPO="$(cd "$CB/.." && pwd)"
BOUND=${CB_BOUND:-900}
read -r -a IPS <<<"${CB_NODE_IPS:-}"
ST="python3 $CB_NODE_CB/node/stampio.py"
RUNID="$(basename "$(dirname "$(dirname "$OUT")")")-$WL-$(basename "$OUT")"
base="$MNT/integ/$WL.$(basename "$OUT")"
LD=/root/cmpbench_integ          # ledger copies on each node's own disk
VIRSH="virsh -c qemu:///system"
# The power-cut and partition moments come from a seeded RANDOM, and stampio.py seeds its own
# choices and payloads, so a run that fails is made again exactly by running it again.
RANDOM=${CMPBENCH_INTEG_SEED:-1}
echo "INTEG_SEED ${CMPBENCH_INTEG_SEED:-1}"

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
fail() { echo "CMPBENCH_INTEG_FAIL: $*"; exit 1; }
trap 'exit 143' TERM
bad=0; dnf=0

# Every node verifies with every ledger, from its own disk.
ship() {  # <node> <file>...
    local n=$1 f; shift
    on 30 "$n" "rm -rf $LD && mkdir -p $LD" > /dev/null || return 1
    for f in "$@"; do timeout 60 "$CB_SSH" "$n" SCP "$f" "$LD/$(basename "$f")" < /dev/null > /dev/null 2>&1 || return 1; done
}
drop() { local n; for n in "$@"; do on 120 "$n" "sync; echo 3 > /proc/sys/vm/drop_caches" > /dev/null; done; }
verify() {  # <tag> <node> <bound> <stampio verify command...>: one INTEG line
    local tag=$1 n=$2 t=$3 rc line; shift 3
    on "$t" "$n" "$*" > "$OUT/verify.$tag.$n"; rc=$?
    line=$(grep -a '^INTEG_' "$OUT/verify.$tag.$n" | head -1)
    if [ "$rc" = 124 ]; then echo "DNF $tag on $n within ${t}s"; dnf=1
    elif [ "$rc" = 0 ] && [ -n "$line" ]; then echo "INTEG $tag reader=$n ok=1 $line $(date -u +%T)"
    else echo "INTEG $tag reader=$n ok=0 rc=$rc ${line:-no result} $(date -u +%T)"; grep -a '^PROBLEM' "$OUT/verify.$tag.$n" | head -5 | sed 's/^/    /'; bad=1; fi
}
writers() {  # <tag> <seconds> <extra stampio args> [last node's bound]: the ledger writer on every node at once, in the background
    local tag=$1 s=$2 extra=$3 vb=${4:-} i t
    WPIDS=()
    for ((i = 0; i < N; i++)); do
        # A node powered off mid-run never closes its ssh session: the client sits on it
        # until its bound (285 s, which was most of every power-cut cycle).  Everything
        # the victim acknowledged before the cut has already streamed in by then.
        t=$((s + 240)); [ -n "$vb" ] && [ "$i" = $((N - 1)) ] && t=$vb
        ( on "$t" "${NODES[$i]}" "$ST ledger --dir $DIR --node $((i + 1)) --run $RUNID --files 8 --blocks 64 --seconds $s $extra" > "$OUT/$tag.${NODES[$i]}" ) &
        WPIDS+=($!)
    done
}
mark() { [ -n "${CB_MARK:-}" ] && on 20 "$1" "echo $CB_MARK > /dev/kmsg" > /dev/null; }

# was_fenced <saved kernel log>: MeshXFS says in it that this node lost the filesystem.  A fenced
# node mounts again by itself (mxfs-rejoin), so a probe after that cannot tell it from one that
# never lost it: its log can.
was_fenced() { case "${CB_ROW:-}" in mxfs-*) grep -qE 'P131-SELF-FENCE|P277-FENCED-SELF-WITHDRAW|P-TCP-MINORITY-WITHDRAW|Fenced by the cluster' "$1" ;; *) return 1 ;; esac; }
# grade_lost_log <node> <saved kernel log>: the log of a node about to be power-cycled, which the
# row's gate never sees (it reads the new boot): anything in it but the loss itself fails the run.
grade_lost_log() {
    local hits
    case "${CB_ROW:-}" in mxfs-*) ;; *) return 0 ;; esac
    hits=$(bash "$REPO/harness/node/kscan.sh" "${CB_MARK:-CMPBENCH-MARK}" "${CB_KPAT:?}" "${CB_KPAT_INFO:?}" 1 "$2")
    [ "$hits" = "KSCAN_END 0" ] && { echo "LOST_LOG $1 ok=1"; return 0; }
    echo "LOST_LOG $1 ok=0 ${hits##*KSCAN_END } kernel log line(s) besides the loss itself:"; head -5 <<<"$hits" | cut -c1-220 | sed 's/^/    /'
    bad=1
}

# A node of the row, powered off from outside, back as a member: boot, its
# storage network, /src, the LUN, the row's stack, the mount.
rejoin() {  # <node>
    local n=$1 out
    timeout 300 "$REPO/scripts/lab_power.sh" up "$n" > "$OUT/rejoin.$n" 2>&1 || { echo "rejoin $n: did not boot: $(tail -2 "$OUT/rejoin.$n" | tr '\n' ' ')"; return 1; }
    timeout 120 "$REPO/scripts/san_net.sh" attach "$n" >> "$OUT/rejoin.$n" 2>&1 || { echo "rejoin $n: storage network"; return 1; }
    mark "$n"
    out=$(on 120 "$n" "mountpoint -q /src || { mkdir -p /src && mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }; bash $CB_NODE_H/node/attach.sh $CB_PORTAL $CB_TGT ${CB_STORAGE_VCPU:+recvq}")
    echo "$out" >> "$OUT/rejoin.$n"
    grep -q ATTACH_OK <<<"$out" || { echo "rejoin $n: attach: $(tail -1 <<<"$out")"; return 1; }
    # the platform layout the row runs on (cmpbench.sh): a reboot cleared the guest's half,
    # and the node's new QEMU and iSCSI session threads start unpinned
    if [ -n "${CB_STORAGE_VCPU:-}" ]; then
        out=$(on 60 "$n" "bash $CB_NODE_H/node/storage_vcpu.sh ${CB_PORTAL%.*}. $CB_STORAGE_VCPU"); echo "$out" >> "$OUT/rejoin.$n"
        grep -q '^STORAGE_VCPU ' <<<"$out" || { echo "rejoin $n: storage vCPU: $(tail -1 <<<"$out")"; return 1; }
        "$REPO/harness/pin.sh" apply "$CB_SCSTDEV" "${NODES[@]}" >> "$OUT/rejoin.$n" 2>&1 || { echo "rejoin $n: pin"; return 1; }
    fi
    out=$(on 120 "$n" "$CB_FS start $CB_ROW $CB_N"); echo "$out" >> "$OUT/rejoin.$n"
    grep -q START_OK <<<"$out" || { echo "rejoin $n: start: $(tail -1 <<<"$out")"; return 1; }
    # The host identity the module reads at its first mount (dlm/hostid.c: /etc/machine-id, else
    # /etc/iscsi/initiatorname.iscsi), as the rebooted guest holds it just before that mount, and
    # the module that will read it: a rejoin refused for its PR key (P-PRKEY-NO-IDENTITY,
    # D-POWERCUT-REJOIN-MOUNT-REFUSED-HOST-IDENTITY-INVALID-AFTER-REBOOT) left neither on record.
    on 30 "$n" "for f in /etc/machine-id /etc/iscsi/initiatorname.iscsi; do echo \"== \$f\"; stat -c '%s bytes, modified %y' \$f 2>&1; cat \$f 2>&1; done; echo '== mxfs module'; cat /sys/module/mxfs/version /sys/module/mxfs/srcversion 2>&1" > "$OUT/rejoin.$n.identity"
    out=$(on 300 "$n" "$CB_FS mount $CB_ROW $CB_DEV $MNT $CB_FSID $CB_WWID $CB_KOMD5"); echo "$out" >> "$OUT/rejoin.$n"
    # The joiner's kernel log since its boot, kept whatever the mount did: why a rejoin was
    # refused is written only there, and the row powers its nodes down when it ends, which
    # took the only copy of 2026-11-02's 'permission denied' refusals.
    on 60 "$n" "dmesg" > "$OUT/rejoin.$n.kmsg"
    # and its initramfs loader's log of this boot (harness/node/modload.sh), one block per rejoin:
    # the loader's only record is in /run, which the next power cut takes, and a boot where it
    # stopped early loads mxfs later from the root filesystem without a word
    # (D-BENCH-INITRAMFS-LOADER-STOPS-BEFORE-MXFS-AND-KEEPS-NO-REASON)
    { echo "=== rejoin $(date -u +%T)"; on 30 "$n" "cat /run/cmpbench_modules_first.log"; } >> "$OUT/rejoin.$n.modlog" 2>&1
    grep -q MOUNT_OK <<<"$out" || { echo "rejoin $n: mount: $(tail -1 <<<"$out") (its kernel log: rejoin.$n.kmsg)"; return 1; }
    echo "rejoin $n: mounted $(date -u +%T)"
}

on 60 "$NODE1" "mkdir -p $base && sync" > /dev/null || fail "cannot create $base"
DIR=$base
case "$WL" in
integ-ledger)
    pids=()
    for ((i = 0; i < N; i++)); do
        ( on $((BOUND / 2)) "${NODES[$i]}" "$ST ledger --dir $DIR --node $((i + 1)) --run $RUNID --files 16 --blocks 64 --gens 20" > "$OUT/ledger.${NODES[$i]}" ) &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    for n in "${NODES[@]}"; do grep -q '^LEDGER_DONE' "$OUT/ledger.$n" || { echo "writer on $n did not finish: $(tail -2 "$OUT/ledger.$n" | tr '\n' ' ')"; bad=1; }; done
    drop "${NODES[@]}"
    for n in "${NODES[@]}"; do
        ship "$n" "$OUT"/ledger.* || fail "cannot copy the ledgers to $n"
        verify ledger "$n" $((BOUND / 3)) "$ST verify --dir $DIR --run $RUNID --blocks 64 $LD/ledger.*"
    done ;;
integ-overlap)
    pids=()
    for ((i = 0; i < N; i++)); do
        ( on 300 "${NODES[$i]}" "$ST overlap --file $DIR/shared.dat --node $((i + 1)) --run $RUNID --blocks 256 --seconds 60" > "$OUT/overlap.${NODES[$i]}" ) &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    for n in "${NODES[@]}"; do grep -q '^OVERLAP_DONE' "$OUT/overlap.$n" || { echo "overlap writer on $n did not finish: $(tail -2 "$OUT/overlap.$n" | tr '\n' ' ')"; bad=1; }; done
    drop "${NODES[@]}"
    for n in "${NODES[@]}"; do
        ship "$n" "$OUT"/overlap.* || fail "cannot copy the ledgers to $n"
        verify overlap "$n" 120 "$ST verify-overlap --file $DIR/shared.dat --run $RUNID --blocks 256 $LD/overlap.*"
    done ;;
integ-raw)
    [ "${#IPS[@]}" -ge "$N" ] || fail "no lock-network addresses (CB_NODE_IPS)"
    rp=(); wp=()
    for ((i = 0; i < N; i++)); do       # node i reads node i-1's file
        prev=${NODES[$(( (i + N - 1) % N ))]}
        ( on 300 "${NODES[$i]}" "$ST raw-read --file $DIR/raw.$prev.dat --run $RUNID --port 9750 --seconds 60" > "$OUT/raw_read.${NODES[$i]}" ) &
        rp+=($!)
    done
    sleep 3
    for ((i = 0; i < N; i++)); do
        ( on 300 "${NODES[$i]}" "$ST raw-write --file $DIR/raw.${NODES[$i]}.dat --node $((i + 1)) --run $RUNID --peer ${IPS[$(( (i + 1) % N ))]}:9750 --seconds 60" > "$OUT/raw_write.${NODES[$i]}" ) &
        wp+=($!)
    done
    for p in "${wp[@]}" "${rp[@]}"; do wait "$p"; done
    for ((i = 0; i < N; i++)); do
        n=${NODES[$i]}; w=$(grep -a '^INTEG_RAW_WRITE' "$OUT/raw_write.$n"); r=$(grep -a '^INTEG_RAW_READ' "$OUT/raw_read.${NODES[$(( (i + 1) % N ))]}")
        if [ -n "$w" ] && [[ "$r" == *" stale=0 bad=0" ]]; then echo "INTEG raw writer=$n ok=1 $w $r"
        else echo "INTEG raw writer=$n ok=0 [${w:-no writer result}] [${r:-no reader result}]"; grep -a '^PROBLEM\|Error\|rror:' "$OUT/raw_read.${NODES[$(( (i + 1) % N ))]}" "$OUT/raw_write.$n" | head -4 | sed 's/^/    /'; bad=1; fi
    done ;;
integ-churn)
    pids=()
    for ((i = 0; i < N; i++)); do
        ( on 400 "${NODES[$i]}" "$ST churn --dir $DIR/c --node $((i + 1)) --run $RUNID --seconds 120" > "$OUT/churn.${NODES[$i]}" ) &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    for n in "${NODES[@]}"; do
        if ! grep -q '^CHURN_DONE' "$OUT/churn.$n"; then echo "churn on $n did not finish: $(tail -2 "$OUT/churn.$n" | tr '\n' ' ')"; bad=1
        elif ! grep -q '^INTEG_CHURN_LIVE .* torn=0 .*foreign=0 .*error=0' "$OUT/churn.$n"; then echo "INTEG churn-live node=$n ok=0 $(grep -a '^INTEG_CHURN_LIVE' "$OUT/churn.$n")"; grep -a '^PROBLEM' "$OUT/churn.$n" | head -5 | sed 's/^/    /'; bad=1
        else echo "INTEG churn-live node=$n ok=1 $(grep -a '^INTEG_CHURN_LIVE' "$OUT/churn.$n")"; fi
    done
    drop "${NODES[@]}"
    for n in "${NODES[@]}"; do
        ship "$n" "$OUT"/churn.* || fail "cannot copy the ledgers to $n"
        verify churn "$n" 180 "$ST verify-churn --dir $DIR/c --run $RUNID $LD/churn.*"
    done ;;
integ-samefile)
    # Any one operation slower than the release's stall limit fails the run (a stall is a
    # stability defect, not a pace one).
    STALL_S=$(python3 -c "import json; print(json.load(open('$REPO/data/release_policy.json'))['stall_limit_s'])") \
        || fail "no stall_limit_s in data/release_policy.json"
    echo "SAMEFILE stall limit ${STALL_S}s"
    SLOW=/run/integ_samefile_slow.txt   # what a slow operation and the filesystem's threads wait in
    for m in replace truncate rename; do
        DIR=$base/$m; R=$RUNID-$m
        on 60 "$NODE1" "mkdir -p $DIR && sync" > /dev/null || fail "cannot create $DIR"
        pids=()
        for ((i = 0; i < N; i++)); do
            ( on 150 "${NODES[$i]}" "$ST samefile --mode $m --dir $DIR --node $((i + 1)) --target $(( (i + 1) % N + 1 )) --run $R --blocks 64 --seconds 60 --stall-s $STALL_S --stacks $SLOW" > "$OUT/samefile.$m.${NODES[$i]}" ) &
            pids+=($!)
        done
        for p in "${pids[@]}"; do wait "$p"; done
        pids=()
        for n in "${NODES[@]}"; do on 30 "$n" "cat $SLOW; rm -f $SLOW" > "$OUT/slow_ops.$m.$n.txt" & pids+=($!); done
        for p in "${pids[@]}"; do wait "$p"; done
        echo "SAMEFILE_SLOW_OPS $m $(cat "$OUT/slow_ops.$m".*.txt | grep -c '^SLOW_OP ') sample(s) of an operation past 5 s"
        for n in "${NODES[@]}"; do
            f="$OUT/samefile.$m.$n"
            grep -q '^SAMEFILE_DONE' "$f" || { echo "samefile $m on $n did not finish: $(tail -2 "$f" | tr '\n' ' ')"; bad=1; continue; }
            # The live checks: one INTEG line per tally, so integ_summary.py counts each.
            for who in WRITER MUTATOR; do
                line=$(grep -a "^INTEG_SAMEFILE_$who " "$f")
                if [ -n "$line" ] && ! grep -qE ' (missing|torn|stale|foreign|future|gone|error|stall)=[1-9]' <<<"$line"; then
                    echo "INTEG samefile-$m-${who,,} node=$n ok=1 $line"
                else
                    echo "INTEG samefile-$m-${who,,} node=$n ok=0 ${line:-no result}"; bad=1
                fi
            done
            grep -a '^PROBLEM' "$f" | head -5 | sed 's/^/    /'
        done
        drop "${NODES[@]}"
        # every node reads at once: one after another they took ~8 s each, 16 nodes' three modes
        # alone longer than the workload's bound (2026-12-22)
        vpids=()
        for n in "${NODES[@]}"; do
            ( ship "$n" "$OUT"/samefile.$m.* || { echo "cannot copy the ledgers to $n"; exit 3; }
              dnf=0 bad=0; verify "samefile-$m" "$n" 120 "$ST verify-samefile --dir $DIR --run $R --blocks 64 $LD/samefile.$m.*"
              exit $((dnf * 2 + bad)) ) > "$OUT/verdict.samefile-$m.$n" &
            vpids+=($!)
        done
        for i in "${!vpids[@]}"; do
            wait "${vpids[$i]}"; vrc=$?
            cat "$OUT/verdict.samefile-$m.${NODES[$i]}"
            case $vrc in 0) ;; 2) dnf=1 ;; *) bad=1 ;; esac
        done
    done ;;
integ-append)
    STALL_S=$(python3 -c "import json; print(json.load(open('$REPO/data/release_policy.json'))['stall_limit_s'])") \
        || fail "no stall_limit_s in data/release_policy.json"
    AL="python3 $CB_NODE_CB/node/shared_append_load.py"
    AF=6
    on 60 "$NODE1" "$AL init $DIR $AF && sync" > "$OUT/append.init" || fail "cannot make the shared files: $(tail -1 "$OUT/append.init")"
    pids=()
    for ((i = 0; i < N; i++)); do
        ( on 180 "${NODES[$i]}" "$AL run $DIR $((i + 1)) 60 4 $AF $STALL_S" > "$OUT/append.${NODES[$i]}" ) &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    for n in "${NODES[@]}"; do
        line=$(grep -a '^INTEG_APPEND_LIVE ' "$OUT/append.$n")
        if [ -n "$line" ] && ! grep -qE ' (error|stall)=[1-9]' <<<"$line"; then echo "INTEG append-live node=$n ok=1 $line"
        else echo "INTEG append-live node=$n ok=0 ${line:-no result: $(tail -1 "$OUT/append.$n")}"; grep -a '^STALL' "$OUT/append.$n" | head -5 | sed 's/^/    /'; bad=1; fi
    done
    drop "${NODES[@]}"
    vpids=()
    for n in "${NODES[@]}"; do
        ( ship "$n" "${NODES[@]/#/$OUT/append.}" || { echo "cannot copy the ledgers to $n"; exit 3; }
          dnf=0 bad=0; verify append "$n" 120 "$AL verify $DIR $AF $N $LD/append.*"
          exit $((dnf * 2 + bad)) ) > "$OUT/verdict.append.$n" &
        vpids+=($!)
    done
    for i in "${!vpids[@]}"; do
        wait "${vpids[$i]}"; vrc=$?
        cat "$OUT/verdict.append.${NODES[$i]}"
        case $vrc in 0) ;; 2) dnf=1 ;; *) bad=1 ;; esac
    done ;;
integ-reflink)
    STALL_S=$(python3 -c "import json; print(json.load(open('$REPO/data/release_policy.json'))['stall_limit_s'])") \
        || fail "no stall_limit_s in data/release_policy.json"
    RA="--dir $DIR --nodes $N --run $RUNID --blocks 256 --copies 8 --stall-s $STALL_S"
    # phase <name> <bound>: the phase on every node at once; its INTEG line, or a failure
    phase() {
        local ph=$1 t=$2 i n rc pids=()
        for ((i = 0; i < N; i++)); do
            ( on "$t" "${NODES[$i]}" "$ST $ph --node $((i + 1)) $RA"; echo "RC $?" ) > "$OUT/reflink.$ph.${NODES[$i]}" &
            pids+=($!)
        done
        for p in "${pids[@]}"; do wait "$p"; done
        for n in "${NODES[@]}"; do
            rc=$(sed -n 's/^RC //p' "$OUT/reflink.$ph.$n" | tail -1)
            if grep -q '^REFLINK_UNSUPPORTED' "$OUT/reflink.$ph.$n"; then
                # the filesystem has no FICLONE: recorded as such, never a pass
                echo "INTEG_UNSUPPORTED: reflink on $n: $(grep '^REFLINK_UNSUPPORTED' "$OUT/reflink.$ph.$n")"
                exit 1
            fi
            line=$(grep -a '^INTEG_REFLINK' "$OUT/reflink.$ph.$n")
            if [ "$rc" = 0 ] && [ -n "$line" ]; then echo "INTEG reflink-$ph node=$n ok=1 $line"
            else echo "INTEG reflink-$ph node=$n ok=0 rc=$rc ${line:-no result}"; grep -a '^PROBLEM' "$OUT/reflink.$ph.$n" | head -5 | sed 's/^/    /'; bad=1; fi
        done
    }
    phase reflink-src 30
    phase reflink-clone 120
    phase reflink-cow 60
    drop "${NODES[@]}"
    for n in "${NODES[@]}"; do
        ship "$n" "$OUT"/reflink.* || fail "cannot copy the ledgers to $n"
        verify reflink "$n" 60 "$ST verify-reflink --dir $DIR --run $RUNID --blocks 256 $LD/reflink.*"
    done ;;
integ-soak)
    STALL_S=$(python3 -c "import json; print(json.load(open('$REPO/data/release_policy.json'))['stall_limit_s'])") \
        || fail "no stall_limit_s in data/release_policy.json"
    SOAK_S=${INTEG_SOAK_S:-1800}
    echo "SOAK ${SOAK_S}s on ${N} node(s), stall limit ${STALL_S}s"
    on 60 "$NODE1" "$ST soak-init --dir $DIR --node 1 --run $RUNID" | grep -q SOAK_INIT_DONE || fail "soak-init on $NODE1"
    # The whole kernel log, streamed off each node as it is written: the ring holds the last few
    # minutes of a soak, so a stall in its first half left no kernel line behind it.  And the kernel
    # stacks of a slow operation and of the filesystem's threads while it is slow (stampio watch_ops).
    pids=(); kpids=(); SLOW=/run/integ_soak_slow.txt
    for n in "${NODES[@]}"; do on $((SOAK_S + 180)) "$n" "echo \$\$ > /run/integ_soak_kmsg.pid; exec timeout $((SOAK_S + 150)) dmesg -w" > "$OUT/kmsg.$n.txt" & kpids+=($!); done
    for ((i = 0; i < N; i++)); do
        ( on $((SOAK_S + 120)) "${NODES[$i]}" "$ST soak --dir $DIR --node $((i + 1)) --run $RUNID --seconds $SOAK_S --stall-s $STALL_S --stacks $SLOW --stacks-s ${INTEG_SOAK_STACKS_S:-5}" > "$OUT/soak.${NODES[$i]}" ) &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    for n in "${NODES[@]}"; do
        on 20 "$n" "kill \$(cat /run/integ_soak_kmsg.pid)" > /dev/null
        on 60 "$n" "cat $SLOW" > "$OUT/slow_ops.$n.txt"
        echo "SOAK_SLOW_OPS $n $(grep -c '^SLOW_OP ' "$OUT/slow_ops.$n.txt") sample(s) of an operation past ${INTEG_SOAK_STACKS_S:-5}s"
    done
    for p in "${kpids[@]}"; do wait "$p"; done
    for n in "${NODES[@]}"; do
        f="$OUT/soak.$n"
        grep -q '^SOAK_DONE' "$f" || { echo "soak on $n did not finish: $(tail -2 "$f" | tr '\n' ' ')"; bad=1; continue; }
        for who in NAMES COUNTER; do
            line=$(grep -a "^INTEG_SOAK_$who " "$f")
            if [ -n "$line" ] && ! grep -qE ' (missing|torn|stale|foreign|future|gone|error|stall)=[1-9]' <<<"$line"; then
                echo "INTEG soak-${who,,} node=$n ok=1 $line"
            else
                echo "INTEG soak-${who,,} node=$n ok=0 ${line:-no result}"; bad=1
            fi
        done
        grep -a '^SOAK_DONE' "$f"
        grep -a '^PROBLEM' "$f" | head -5 | sed 's/^/    /'
    done
    drop "${NODES[@]}"
    for n in "${NODES[@]}"; do
        ship "$n" "$OUT"/soak.* || fail "cannot copy the ledgers to $n"
        verify soak "$n" 120 "$ST verify-soak --dir $DIR --run $RUNID $LD/soak.*"
    done ;;
integ-stall)
    [ "${CB_PHYS:-0}" = 1 ] && fail "storage stalls run on VMs only, never on the physical pair"
    [ -n "${CB_PORTAL:-}" ] && [ "$CB_PORTAL" != none ] || fail "no iSCSI portal (CB_PORTAL) to stall"
    STALL_S=$(python3 -c "import json; print(json.load(open('$REPO/data/release_policy.json'))['stall_limit_s'])") \
        || fail "no stall_limit_s in data/release_policy.json"
    # The stall outlasts every filesystem's own failure detection (o2hb declares a node dead at
    # ~62 s, 31 x 2 s; MeshXFS's lease is 60 s) and stays under the iSCSI replacement timeout
    # (120 s, the initiator default), so a filesystem that is not fenced rides through it.
    CUT_S=90; AT=15
    V=${NODES[$((N - 1))]}; SURV=("${NODES[@]:0:$((N - 1))}")
    dev=$(on 20 "$V" "ip -o route get $CB_PORTAL" | grep -o 'dev [^ ]*' | awk '{print $2}' | head -1)
    [ -n "$dev" ] || fail "no route to the portal $CB_PORTAL on $V"
    writers stall $((AT + CUT_S + 45)) "--stall-s $STALL_S"
    sleep "$AT"
    # One job inside the guest adds the loss and removes it CUT_S later, so the stall ends on
    # time even if nothing here can reach the guest meanwhile.  Per-guest only: nothing on clyde's
    # target or devices is touched.
    on 20 "$V" "tc qdisc del dev $dev root 2>/dev/null; nohup sh -c 'tc qdisc add dev $dev root netem loss 100% && echo STALL_ON \$(date -u +%T) && sleep $CUT_S; tc qdisc del dev $dev root; echo STALL_OFF \$(date -u +%T)' > /root/cmpbench_stall.log 2>&1 & sleep 1; cat /root/cmpbench_stall.log" > "$OUT/stall.cut.$V"
    grep -q STALL_ON "$OUT/stall.cut.$V" && echo "STALL $V storage ($dev to $CB_PORTAL) dropped for ${CUT_S}s at +${AT}s $(date -u +%T)" \
        || { echo "could not stall $V's storage: $(tr '\n' ' ' < "$OUT/stall.cut.$V")"; bad=1; }
    for p in "${WPIDS[@]}"; do wait "$p"; done
    on 30 "$V" "cat /root/cmpbench_stall.log; tc qdisc show dev $dev" >> "$OUT/stall.cut.$V"
    grep -q STALL_OFF "$OUT/stall.cut.$V" && echo "STALL lifted on $V: $(grep STALL_OFF "$OUT/stall.cut.$V")" \
        || echo "STALL lift not confirmed on $V (no answer): it is power-cycled below if it lost the filesystem"
    # Every survivor kept writing its own files: each finished, none took longer than the stall limit.
    for n in "${SURV[@]}"; do
        grep -q '^LEDGER_DONE' "$OUT/stall.$n" || { echo "survivor $n's writer did not finish: $(tail -2 "$OUT/stall.$n" | tr '\n' ' ')"; bad=1; }
        s=$(grep -c '^STALL ' "$OUT/stall.$n")
        if [ "$s" != 0 ]; then echo "INTEG stall-survivor node=$n ok=0 INTEG_STALL_SURVIVOR stall=$s longest=$(awk '$1=="STALL" {print $4}' "$OUT/stall.$n" | sort -n | tail -1)s"; bad=1
        else echo "INTEG stall-survivor node=$n ok=1 INTEG_STALL_SURVIVOR stall=0 acks=$(grep -c '^ACK' "$OUT/stall.$n")"; fi
    done
    echo "  victim $V: acks=$(grep -c '^ACK' "$OUT/stall.$V") longest write $(awk '$1=="STALL" {print $4}' "$OUT/stall.$V" | sort -n | tail -1)s $(grep -c '^LEDGER_DONE' "$OUT/stall.$V") done"
    # Who still has a working filesystem (the partition's probe, same bound)
    alive=(); lost=()
    for n in "${NODES[@]}"; do
        p0=$(date +%s)
        pout=$(on 180 "$n" "touch $DIR/.probe.$n && sync -f $DIR && echo PROBE_OK"); prc=$?
        echo "PROBE $n rc=$prc waited=$(( $(date +%s) - p0 ))s $(grep -o PROBE_OK <<<"$pout" || echo "[$(tail -1 <<<"$pout" | cut -c1-120)]")"
        if grep -q PROBE_OK <<<"$pout"; then alive+=("$n"); else lost+=("$n"); fi
    done
    for n in "${NODES[@]}"; do on 60 "$n" "dmesg | sed -n '/${CB_MARK:-CMPBENCH-MARK}/,\$p'" > "$OUT/dmesg_stall.$n.txt"; done
    how='rode through'
    if [[ " ${lost[*]} " == *" $V "* ]]; then how='lost the filesystem'
    elif was_fenced "$OUT/dmesg_stall.$V.txt"; then how='lost the filesystem and mounted it again by itself'; echo "$V" > "$OUT/fenced_by_design"; fi
    echo "AFTER_STALL alive=[${alive[*]}] lost=[${lost[*]}] ($V $how)"
    for n in "${SURV[@]}"; do was_fenced "$OUT/dmesg_stall.$n.txt" && { echo "survivor $n was fenced over another node's storage stall"; bad=1; }; done
    for L in "${lost[@]}"; do grade_lost_log "$L" "$OUT/dmesg_stall.$L.txt"; done
    for s in "${lost[@]}"; do [ "$s" = "$V" ] || { echo "survivor $s lost the filesystem over another node's storage stall"; bad=1; }; done
    drop "${alive[@]}"
    for n in "${alive[@]}"; do
        ship "$n" "$OUT"/stall.* || fail "cannot copy the ledgers to $n"
        verify stall "$n" 300 "$ST verify --dir $DIR --run $RUNID --blocks 64 $LD/stall.*"
    done
    for L in "${lost[@]}"; do
        $VIRSH destroy "$L" > /dev/null 2>&1
        rejoin "$L" || { bad=1; continue; }
        ship "$L" "$OUT"/stall.* || fail "cannot copy the ledgers to $L"
        verify stall-rejoined "$L" 300 "$ST verify --dir $DIR --run $RUNID --blocks 64 $LD/stall.*"
    done ;;
integ-powercut)
    [ "${CB_PHYS:-0}" = 1 ] && fail "power cuts run on VMs only, never on the physical pair"
    V=${NODES[$((N - 1))]}; SURV=("${NODES[@]:0:$((N - 1))}")
    for ((c = 1; c <= ${CMPBENCH_POWERCUTS:-5}; c++)); do
        DIR=$base/cut$c; RUNID="$(basename "$(dirname "$(dirname "$OUT")")")-$WL-$(basename "$OUT")-cut$c"
        on 60 "$NODE1" "mkdir -p $DIR && sync" > /dev/null || fail "cannot create $DIR (cycle $c)"
        at=$(( 8 + RANDOM % 23 ))   # RANDOM is seeded at the top: the same cut moments every run
        writers "cut$c" 45 "" $((at + 5))
        sleep "$at"
        $VIRSH destroy "$V" > /dev/null 2>&1; echo "CUT cycle=$c victim=$V at=${at}s rc=$? $(date -u +%T)"
        for p in "${WPIDS[@]}"; do wait "$p"; done
        echo "  cycle $c acks: $(for n in "${NODES[@]}"; do printf '%s=%s ' "$n" "$(grep -c '^ACK' "$OUT/cut$c.$n")"; done)"
        for n in "${SURV[@]}"; do grep -q '^LEDGER_DONE' "$OUT/cut$c.$n" || { echo "survivor $n's writer did not finish: $(tail -2 "$OUT/cut$c.$n" | tr '\n' ' ')"; bad=1; }; done
        case "${CB_ROW:-}" in gfs2|ocfs2) for n in "${SURV[@]}"; do on 60 "$n" "$CB_FS fencestate $CB_ROW" > "$OUT/fencestate_cut$c.$n.txt"; done ;; esac
        drop "${SURV[@]}"
        for n in "${SURV[@]}"; do
            ship "$n" "$OUT"/cut$c.* || fail "cannot copy the ledgers to $n"
            verify "cut$c-survivor" "$n" 300 "$ST verify --dir $DIR --run $RUNID --blocks 64 $LD/cut$c.*"
        done
        rejoin "$V" || { bad=1; break; }
        ship "$V" "$OUT"/cut$c.* || fail "cannot copy the ledgers to $V"
        verify "cut$c-victim" "$V" 300 "$ST verify --dir $DIR --run $RUNID --blocks 64 $LD/cut$c.*"
    done ;;
integ-partition)
    [ "${CB_PHYS:-0}" = 1 ] && fail "partitions run on VMs only, never on the physical pair"
    [ "$N" -ge 2 ] && [ "${#IPS[@]}" -ge "$N" ] || fail "needs 2+ nodes with lock-network addresses"
    V=${NODES[$((N - 1))]}; VIP=${IPS[$((N - 1))]}
    rules=""; for ((i = 0; i < N - 1; i++)); do rules="$rules iptables -I INPUT -s ${IPS[$i]} -j DROP; iptables -I OUTPUT -d ${IPS[$i]} -j DROP;"; done
    # The two rules per peer stop everything from the peers and everything V sends to a peer's
    # address, but not what V sends to a multicast group: MeshXFS's lease, discovery and lock
    # hints (and any cluster stack that multicasts) reached the others through the whole cut,
    # so the cut was one-way for them (2026-11-02 mxfs-caw run).  V's outbound multicast is
    # dropped too; the link-local control block (IGMP, all-hosts) stays open so V's group
    # memberships are still reported and come back with the heal.
    rules="$rules iptables -I OUTPUT -d 224.0.0.0/4 -j DROP; iptables -I OUTPUT -d 224.0.0.0/24 -j ACCEPT;"
    unrules=${rules//-I /-D }
    # the one file every node probes after the cut (below), made before it, so its lock sits
    # with this node when the cut comes
    on 30 "$NODE1" "mkdir -p $DIR && touch $DIR/.probe && sync -f $DIR && echo PROBE_FILE_OK" | grep -q PROBE_FILE_OK \
        || { echo "could not make the probe file $DIR/.probe on $NODE1"; bad=1; }
    writers part 60 ""
    sleep 15
    on 20 "$V" "$rules echo CUT_OK" | grep -q CUT_OK && echo "PARTITION $V cut off from the others' lock network at +15s" || { echo "could not cut $V's lock network"; bad=1; }
    # the filter V actually ran the partition under, for the record
    on 20 "$V" "iptables -S" > "$OUT/partition.rules.$V"
    for p in "${WPIDS[@]}"; do wait "$p"; done
    # Who still has a working filesystem: a fenced or withdrawn node cannot
    # update a file, a self-fenced one does not answer.
    # Every node probes the one file made before the cut.  Its lock sits with
    # the first node, so the others' probes need it across the cut and cannot
    # return before the lock manager has decided the partition (fenced a side,
    # or under mxfs-caw handed the lock over on the LUN).  The first round's
    # waits are the stall a survivor's applications see, and are recorded; who
    # kept the filesystem is read from a second round, run once the whole first
    # round has returned.  One round graded each node at the moment its own
    # probe ran: on 2026-11-05 under mxfs-tcp test11's probe passed 33 s before
    # test11 was fenced, while test12's probe still waited on test11's lock,
    # and the row was graded 'no side was fenced' though one side had been
    # (D-INTEG-PARTITION-PROBE-GRADES-A-NODE-ALIVE-BEFORE-THE-FENCE-DECISION).
    # The bound covers the slowest documented eviction (OCFS2: o2net idle
    # 30 s, heartbeat dead threshold ~60 s).
    probe() {  # <round> <node>: one PROBE line; true when the node's filesystem took the update
        local r=$1 n=$2 p0 pout prc
        p0=$(date +%s)
        pout=$(on 180 "$n" "touch $DIR/.probe && sync -f $DIR && echo PROBE_OK"); prc=$?
        echo "PROBE round=$r $n rc=$prc waited=$(( $(date +%s) - p0 ))s $(grep -o PROBE_OK <<<"$pout" || echo "[$(tail -1 <<<"$pout" | cut -c1-120)]")"
        grep -q PROBE_OK <<<"$pout"
    }
    for n in "${NODES[@]}"; do probe 1 "$n"; done
    alive=(); lost=()
    for n in "${NODES[@]}"; do
        if probe 2 "$n"; then alive+=("$n"); else lost+=("$n"); fi
    done
    # every node's log of the partition itself: a lost node is power-cycled
    # below, and its log of the decision goes with that boot
    for n in "${NODES[@]}"; do on 60 "$n" "dmesg | sed -n '/${CB_MARK:-CMPBENCH-MARK}/,\$p'" > "$OUT/dmesg_partition.$n.txt"; done
    # A side that was fenced and has mounted again by itself answers the second round too: it is the
    # side that lost, and is graded and brought back as one.
    kept=()
    for n in "${alive[@]}"; do
        if was_fenced "$OUT/dmesg_partition.$n.txt"; then echo "$n was fenced and mounted the filesystem again by itself"; lost+=("$n"); else kept+=("$n"); fi
    done
    alive=("${kept[@]}")
    echo "AFTER_PARTITION alive=[${alive[*]}] lost=[${lost[*]}]"
    for L in "${lost[@]}"; do grade_lost_log "$L" "$OUT/dmesg_partition.$L.txt"; done
    # a cluster stack's own account of the cut: whom it fenced, with which key, and what the
    # device's registrations say now (harness/node/fs.sh fencestate)
    case "${CB_ROW:-}" in gfs2|ocfs2) for n in "${NODES[@]}"; do on 60 "$n" "$CB_FS fencestate $CB_ROW" > "$OUT/fencestate_partition.$n.txt"; done ;; esac
    [ "${#alive[@]}" -ge 1 ] || { echo "no node kept the filesystem"; bad=1; }
    if [ "${#alive[@]}" = "$N" ]; then
        # Whether every node may carry on depends on where the lock manager keeps its locks.
        # MeshXFS's CAW lock manager keeps every lock in a slot on the LUN, and a contender's
        # demand is a revoke bit in that slot, so a cut lock network costs it latency, not
        # exclusion; its network lease is a last-resort detector (a death only after 600 s
        # without a renewal, dlm/lease.h), and its deaths are declared from the disk heartbeat.
        # Every other row's lock manager works over the network that was cut, where two sides
        # writing on is the split this test exists to catch.  Either way what they wrote is
        # verified below; until 2026-11-05 nothing was (D-CMPBENCH-CAW-LOCK-NETWORK-PARTITION-
        # NEITHER-SIDE-FENCED-DATA-UNVERIFIED).
        if [ "${CB_ROW:-}" = mxfs-caw ]; then
            echo "every node kept writing through the partition: expected for mxfs-caw (its locks are on the LUN); verified below"
        else
            echo "every node kept writing through the partition: no side was fenced"; bad=1
        fi
        # Still cut: each node overwrites the next node's files with new generations, as a
        # keeper does.  A node acting on state cached before the cut (a grant whose revoke it
        # never heard, an extent map, cached data) shows as stale or foreign blocks in the
        # verify; an overwrite that cannot get its locks across the cut does not finish.
        cpids=()
        for ((i = 0; i < N; i++)); do
            S=${NODES[$i]}; li=$(( (i + 1) % N )); L=${NODES[$li]}
            ( on 300 "$S" "$ST ledger --dir $DIR --node $((i + 1)) --owner $((li + 1)) --gen-base 1000000 --run $RUNID --files 8 --blocks 64 --gens 2" > "$OUT/part.cross.$L" ) &
            cpids+=($!)
        done
        for p in "${cpids[@]}"; do wait "$p"; done
        for ((i = 0; i < N; i++)); do
            L=${NODES[$(( (i + 1) % N ))]}
            grep -q '^LEDGER_DONE' "$OUT/part.cross.$L" || { echo "${NODES[$i]}'s overwrite of $L's files did not finish through the partition: $(tail -2 "$OUT/part.cross.$L" | tr '\n' ' ')"; bad=1; }
        done
        sleep 20
        drop "${NODES[@]}"
        for n in "${NODES[@]}"; do
            ship "$n" "$OUT"/part.* || fail "cannot copy the ledgers to $n"
            verify partition-all "$n" 300 "$ST verify --dir $DIR --run $RUNID --blocks 64 $LD/part.*"
        done
    fi
    if [ "${#alive[@]}" -ge 1 ] && [ "${#lost[@]}" -ge 1 ]; then
        S=${alive[0]}; si=0; for ((i = 0; i < N; i++)); do [ "${NODES[$i]}" = "$S" ] && si=$i; done
        # The keeper overwrites the lost side's files; anything the lost side
        # still lands afterwards shows as stale against these generations.
        for L in "${lost[@]}"; do
            li=0; for ((i = 0; i < N; i++)); do [ "${NODES[$i]}" = "$L" ] && li=$i; done
            on 300 "$S" "$ST ledger --dir $DIR --node $((si + 1)) --owner $((li + 1)) --gen-base 1000000 --run $RUNID --files 8 --blocks 64 --gens 2" > "$OUT/part.takeover.$L"
            grep -q '^LEDGER_DONE' "$OUT/part.takeover.$L" || { echo "takeover of $L's files on $S did not finish: $(tail -2 "$OUT/part.takeover.$L" | tr '\n' ' ')"; bad=1; }
        done
        sleep 20
        drop "${alive[@]}"
        for n in "${alive[@]}"; do
            ship "$n" "$OUT"/part.* || fail "cannot copy the ledgers to $n"
            verify partition-keeper "$n" 300 "$ST verify --dir $DIR --run $RUNID --blocks 64 $LD/part.*"
        done
    fi
    on 20 "$V" "$unrules echo HEAL_OK" > /dev/null
    # Every node that lost the filesystem is power-cycled back in.
    for L in "${lost[@]}"; do
        $VIRSH destroy "$L" > /dev/null 2>&1
        rejoin "$L" || { bad=1; continue; }
        ship "$L" "$OUT"/part.* || fail "cannot copy the ledgers to $L"
        verify partition-rejoined "$L" 300 "$ST verify --dir $DIR --run $RUNID --blocks 64 $LD/part.*"
    done ;;
*) fail "unknown workload $WL" ;;
esac
[ "$dnf" = 1 ] && exit 124
exit $bad
