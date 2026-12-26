#!/bin/bash
# fio workloads of the comparison benchmark (bench/README.md, "Workloads").
#
# Runs on clyde.  fio runs as a server on every node (`fio --server`), and one
# client invocation here starts the same job on all of them at once and
# collects every node's result in one JSON document.  So all nodes start
# together, and per-node and aggregate figures come from fio itself.
#
#   wl/fio.sh <workload> <outdir> <mnt> <node>...
#
# workload: fio-own | fio-own-buf | fio-shared-overlap | fio-shared-stripe
#
# Every job file and the exact command line are written into <outdir>
# beside the result, so a row can be rerun by hand.

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@")
N=${#NODES[@]}

OWN_SIZE="${CMPBENCH_FIO_OWN_SIZE:-2g}"
SHARED_SIZE="${CMPBENCH_FIO_SHARED_SIZE:-16g}"
RAMP=10
RUNTIME=60
PREP_S=240              # the unmeasured prepare writes stop here even if not done
PORT=8765

mkdir -p "$OUT" || exit 2

common() {
    cat <<EOF
[global]
ioengine=libaio
iodepth=32
numjobs=1
group_reporting=1
time_based=1
ramp_time=$RAMP
runtime=$RUNTIME
percentile_list=50:99:99.9
EOF
}

# One job file per node and phase.  The prepare phase writes each file in full
# (not measured) so every measured phase runs on allocated, written blocks.
own_jobs() {
    local direct="$1" i f
    for ((i = 0; i < N; i++)); do
        f="$OUT/job.${NODES[$i]}.prepare.fio"
        { echo "[prepare]"; echo "filename=$MNT/cmpbench/own.${NODES[$i]}";
          echo "size=$OWN_SIZE"; echo "rw=write"; echo "bs=1m"; echo "direct=1";
          echo "ioengine=libaio"; echo "iodepth=32"; echo "runtime=$PREP_S"; } > "$f"
        if [ "$direct" = 1 ]; then
            for ph in seq_write:write:1m seq_read:read:1m rand_write:randwrite:4k rand_read:randread:4k; do
                IFS=: read -r name rw bs <<<"$ph"
                { common; echo "[$name]"; echo "filename=$MNT/cmpbench/own.${NODES[$i]}";
                  echo "size=$OWN_SIZE"; echo "rw=$rw"; echo "bs=$bs"; echo "direct=1"; } \
                    > "$OUT/job.${NODES[$i]}.$name.fio"
            done
        else
            for ph in rand_write_buf:randwrite rand_read_buf:randread; do
                IFS=: read -r name rw <<<"$ph"
                { common; echo "[$name]"; echo "filename=$MNT/cmpbench/own.${NODES[$i]}";
                  echo "size=$OWN_SIZE"; echo "rw=$rw"; echo "bs=4k"; echo "direct=0";
                  echo "end_fsync=1";
                  # Diagnostic only (CMPBENCH_BUF_READ_JOBS, default 1 = the qualified job): that
                  # many readers in parallel, to test whether reads in flight together stop the
                  # 870's per-read latency (75-90 us from run to run) from setting the rate.  A
                  # run with it set belongs under its own CMPBENCH_RESULTS.
                  [ "$name" = rand_read_buf ] && [ "${CMPBENCH_BUF_READ_JOBS:-1}" != 1 ] \
                      && echo "numjobs=$CMPBENCH_BUF_READ_JOBS"; } > "$OUT/job.${NODES[$i]}.$name.fio"
            done
        fi
    done
}

shared_jobs() {
    local mode="$1" i off sz f
    local total=$(( $(numfmt --from=iec "${SHARED_SIZE^^}") ))
    local slice=$(( total / N / 4096 * 4096 ))
    # The shared file is written in full once, from the first node only.
    { echo "[prepare]"; echo "filename=$MNT/cmpbench/shared"; echo "size=$SHARED_SIZE";
      echo "rw=write"; echo "bs=1m"; echo "direct=1"; echo "ioengine=libaio";
      echo "iodepth=32"; echo "runtime=$PREP_S"; } > "$OUT/job.${NODES[0]}.prepare.fio"
    for ((i = 0; i < N; i++)); do
        f="$OUT/job.${NODES[$i]}.measure.fio"
        if [ "$mode" = overlap ]; then
            # Per-second IOPS and completion latency, epoch-stamped, so a run lines up with the
            # drive's own counters (hostdisk.py) second by second.
            off=0; sz=$total
            { common; echo "[shared_overlap]"; echo "filename=$MNT/cmpbench/shared";
              echo "offset=$off"; echo "size=$sz"; echo "rw=randrw"; echo "rwmixread=50";
              echo "bs=4k"; echo "direct=1";
              echo "write_iops_log=$OUT/overlap_iops.${NODES[$i]}"; echo "write_lat_log=$OUT/overlap_lat.${NODES[$i]}";
              echo "log_avg_msec=1000"; echo "log_unix_epoch=1"; } > "$f"
        else
            # Striped: node i owns slice i, so its data can be verified.  Every
            # write stamps its block, and verify_backlog=1 reads each block back
            # right after its write completes, so each node's I/O is a steady
            # half-write, half-read mix.  With verify_backlog=1024 every node
            # alternated 1024 writes and 1024 reads, the drive saw the two nodes'
            # batches line up differently in each run, and the sum moved
            # 39,348-40,982 IOPS over eight runs (verify reads 780-848 us, writes
            # flat at 750 us); with 1, four runs gave 42,507-42,584.  Time based
            # with the same ramp and runtime as every other fio phase, over the
            # node's whole slice (no wrap within the run): run once to the end of
            # 256 MiB, the job lasted ~3.2 s, mostly start-up and the nodes' start
            # skew (two runs 4.6% apart).  direct=1 is set here because common()
            # does not set it: without it GFS2 took the inode glock exclusive for
            # every buffered write and the nodes traded it ~4,800 times a run.
            # The per-second IOPS log carries epoch stamps so it lines up with the
            # drive's own counters (hostdisk.py, dipcorr.py): the 870 EVO slows
            # for about a second every ~3.3 GB written (completions 43k/s -> 31k/s,
            # 32 in flight, no flush), worth at most 0.5% of a 60 s run.
            off=$(( i * slice )); sz=$slice
            { common;
              echo "[shared_stripe]"; echo "filename=$MNT/cmpbench/shared";
              echo "offset=$off"; echo "size=$sz"; echo "rw=randwrite"; echo "bs=4k"; echo "direct=1";
              echo "write_iops_log=$OUT/stripe_iops.${NODES[$i]}"; echo "log_avg_msec=1000"; echo "log_unix_epoch=1";
              echo "verify=crc32c"; echo "verify_fatal=1"; echo "do_verify=1";
              echo "verify_backlog=1"; } > "$f"
        fi
    done
}

# Start a fio server on every node; stop it again on exit.
servers() {
    local n
    for n in "${NODES[@]}"; do
        "$CB_SSH" "$n" "fio --server=,$PORT --daemonize=/run/cmpbench_fio.pid" || return 1
    done
}
stop_servers() {
    local n
    for n in "${NODES[@]}"; do
        "$CB_SSH" "$n" "[ -f /run/cmpbench_fio.pid ] && kill \$(cat /run/cmpbench_fio.pid); rm -f /run/cmpbench_fio.pid" >/dev/null 2>&1
    done
}

# run_phase <phase> <node>...: one client invocation across the given nodes.
# With CB_FIO_CLIENT set (the physical pair, whose fio is not clyde's
# version), the job files are copied to that node and the client runs there;
# its JSON comes back over ssh.
run_phase() {
    local ph="$1"; shift
    local args=() n
    if [ -n "${CB_FIO_CLIENT:-}" ]; then
        for n in "$@"; do
            timeout 60 "$CB_SSH" "$CB_FIO_CLIENT" SCP "$OUT/job.$n.$ph.fio" "/root/cmpbench_job.$n.$ph.fio" < /dev/null > /dev/null 2>&1 \
                || { echo "CMPBENCH_FIO_FAIL: copy job to $CB_FIO_CLIENT"; return 1; }
            args+=("--client=$n,$PORT" "/root/cmpbench_job.$n.$ph.fio")
        done
        echo "[on $CB_FIO_CLIENT] fio --output-format=json ${args[*]}" >> "$OUT/commands.txt"
        timeout $((PREP_S + RUNTIME + RAMP + 120)) "$CB_SSH" "$CB_FIO_CLIENT" "fio --output-format=json ${args[*]}" < /dev/null > "$OUT/$ph.json" 2>&1
        return
    fi
    for n in "$@"; do args+=("--client=$n,$PORT" "$OUT/job.$n.$ph.fio"); done
    echo "fio --output-format=json --output=$OUT/$ph.json ${args[*]}" >> "$OUT/commands.txt"
    fio --output-format=json --output="$OUT/$ph.json" "${args[@]}"
}

: "${CB_SSH:?CB_SSH (the node ssh command) must be set by the driver}"
trap stop_servers EXIT
trap 'exit 143' TERM    # so the driver's bound still runs stop_servers
"$CB_SSH" "${NODES[0]}" "mkdir -p $MNT/cmpbench" || exit 2
servers || { echo "CMPBENCH_FIO_FAIL: fio server start"; exit 2; }

rc=0
case "$WL" in
    fio-own)
        own_jobs 1
        run_phase prepare "${NODES[@]}" || rc=1
        for ph in seq_write seq_read rand_write rand_read; do
            run_phase "$ph" "${NODES[@]}" || rc=1
        done ;;
    fio-own-buf)
        own_jobs 0
        run_phase prepare "${NODES[@]}" || rc=1
        run_phase rand_write_buf "${NODES[@]}" || rc=1
        # The read phase starts cold (fio drops the file's cached pages first) and buffered reads
        # under libaio run one at a time, inside io_submit, so its rate is one over a read's
        # latency all the way to the drive.  It follows the write phase at once: a rest between
        # them (the run's CB_REST_S, none unless cmpbench.sh is given one for a diagnostic) once
        # tried to let the 870 settle, but with no rest anywhere two rows agreed to 1.11% (writes)
        # and 2.15% (reads) from the saved guests (cmpbench.sh rest_s).
        if [ "${CB_REST_S:-0}" -gt 0 ]; then
            echo "REST ${CB_REST_S}s before rand_read_buf from $(date -u +%T)"
            sleep "$CB_REST_S"
        fi
        run_phase rand_read_buf "${NODES[@]}" || rc=1 ;;
    fio-shared-overlap)
        shared_jobs overlap
        run_phase prepare "${NODES[0]}" || rc=1
        run_phase measure "${NODES[@]}" || rc=1 ;;
    fio-shared-stripe)
        shared_jobs stripe
        run_phase prepare "${NODES[0]}" || rc=1
        run_phase measure "${NODES[@]}" || rc=1 ;;
    *) echo "CMPBENCH_FIO_FAIL: unknown workload $WL"; exit 2 ;;
esac
exit $rc
