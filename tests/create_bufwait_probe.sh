#!/bin/bash
#
# create_bufwait_probe.sh -- which metadata buffers one node's file creates wait on, and from
# where.  Run on a node, against a mounted MeshXFS, with nothing else writing it.
#
# tests/create_cost_probe.sh found a create on 2/net/mesh/direct with its peer mounted spending
# about half its samples in xfs_buf_iowait (1.45 block reads a create, against 0.03 with the peer
# unmounted), and its sampler keeps only the innermost frame, which does not say which buffer.
# This probe makes the same creates (open(O_CREAT|O_EXCL) + close, no write, no fsync) and arms the
# module's own tracepoint mxfs:xfs_buf_iowait for the creating thread alone, with the tracer's
# stacktrace option: every synchronous buffer wait the creates make is recorded with the buffer's ops (its
# type: AGI, AGF, inode btree, directory data, inode cluster ...), its read/write flags and the
# kernel call chain that waited.  The thread's stack is also sampled every 10 ms, whole.
#
# Usage: create_bufwait_probe.sh <dir on the mount> <count>
# Prints:
#   COST n= wall_ms_per= create_ms_p50= p90=
#   BUFWAIT_TOTAL events= per_create= reads= writes= lost=<trace overrun count>
#   BUFWAIT_KIND <count> <READ|WRITE|OTHER> <bufops>                    (every kind)
#   BUFWAIT_CHAIN <count> <rw> <bufops> <frames, innermost first, ' < '> (top 25)
#   SAMPLE_TOTAL samples= empty=<on CPU, no stack>
#   SAMPLE_CHAIN <count> <frames>                                       (top 25, 10 frames)
#   SAMPLE_FUNC <count> <xfs_/mxfs_/dlm_ function seen in a sample>    (top 40, once a sample)
# A tracefs without the event prints PROBE_ERR and exits 1; nothing is left armed on any exit.
set -u
dir=${1:?dir}; n=${2:?count}
T=/sys/kernel/tracing; [ -d "$T/events" ] || T=/sys/kernel/debug/tracing
E=$T/events/mxfs/xfs_buf_iowait
[ -d "$E" ] || { echo "PROBE_ERR no $E (module not loaded, or its tracepoints not built)"; exit 1; }
mkdir -p "$dir" && python3 -c 'import os,sys; fd=os.open(sys.argv[1], os.O_RDONLY); os.fsync(fd)' "$dir" || exit 1
s=$(mktemp -d)
# The stack is recorded by the tracer's stacktrace option, which writes one after every event
# that passed the event's filter (a stacktrace trigger without a condition of its own fires
# before the filter is applied, for every task's waits).
disarm() {
    echo 0 > "$T/tracing_on" 2>/dev/null
    echo 0 > "$E/enable" 2>/dev/null
    echo 0 > "$T/options/stacktrace" 2>/dev/null
    echo 0 > "$E/filter" 2>/dev/null
}
trap 'disarm; rm -rf "$s"' EXIT
disarm
echo nop > "$T/current_tracer"
echo > "$T/trace"
echo 32768 > "$T/buffer_size_kb"
python3 - "$dir" "$n" > "$s/lat" <<'PY' &
import os, sys, time
d, n = sys.argv[1], int(sys.argv[2])
time.sleep(0.3)   # the tracepoint's filter and the sampler are set on this pid first
for i in range(n):
    a = time.monotonic()
    fd = os.open(os.path.join(d, "b%06d" % i), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    b = time.monotonic()
    os.close(fd)
    print("%.3f %.3f" % ((b - a) * 1000, (time.monotonic() - a) * 1000), flush=True)
PY
pid=$!
echo "common_pid == $pid" > "$E/filter" || { echo "PROBE_ERR filter not taken"; exit 1; }
echo 1 > "$T/options/stacktrace" || { echo "PROBE_ERR stacktrace option not taken"; exit 1; }
echo 1 > "$E/enable"
echo 1 > "$T/tracing_on"
t0=$(date +%s%N)
while kill -0 "$pid" 2>/dev/null; do
    cat "/proc/$pid/stack" 2>/dev/null | tr '\n' '|' >> "$s/stacks"; echo >> "$s/stacks"
    sleep 0.01
done
wait "$pid"
t1=$(date +%s%N)
echo 0 > "$T/tracing_on"
cp "$T/trace" "$s/trace"
lost=$(awk '/entries-in-buffer\/entries-written/ {print $0}' "$s/trace" | head -1)
disarm
awk -v n="$n" -v ms=$(( (t1 - t0) / 1000000 )) '{ c[NR] = $1 } END {
    m = asort(c)
    printf "COST n=%d wall_ms_per=%.2f create_ms_p50=%.2f p90=%.2f\n", m, ms / n, c[int(m / 2) + 1], c[int(m * 9 / 10) + 1] }' "$s/lat"
python3 - "$s/trace" "$s/stacks" "$n" "$lost" <<'PY'
import re, sys
from collections import Counter
trace, stacks, n, lost = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
INFRA = re.compile(r'^(trace_|event_|__trace|__traceiter|stack_trace|ftrace|perf_|__ftrace|'
                   r'trace_event|event_trigger|__event_trigger|xfs_buf_iowait$)')
def fn(f):
    f = f.strip()
    f = re.sub(r'^\[<[^>]*>\] ', '', f)
    f = re.sub(r'\+0x[0-9a-f]+/0x[0-9a-f]+', '', f)
    f = re.sub(r' \[[a-z0-9_]+\]$', '', f)
    return f
events = []
cur = None
for line in open(trace, errors='replace'):
    if line.startswith('#'):
        continue
    if ': xfs_buf_iowait: ' in line:
        fl = re.search(r' flags (\S+)', line)
        ops = re.search(r' bufops (\S+)', line)
        flags = fl.group(1) if fl else ''
        rw = 'READ' if 'READ' in flags.split('|') else ('WRITE' if 'WRITE' in flags.split('|') else 'OTHER')
        o = ops.group(1) if ops else '?'
        o = re.sub(r'\+0x[0-9a-f]+/0x[0-9a-f]+', '', o)
        o = re.sub(r' ?\[[a-z0-9_]+\]$', '', o)
        cur = [rw, o, []]
        events.append(cur)
        continue
    if line.startswith(' => ') and cur is not None:
        cur[2].append(fn(line[4:]))
        continue
    if '<stack trace>' in line:
        continue
reads = sum(1 for e in events if e[0] == 'READ')
writes = sum(1 for e in events if e[0] == 'WRITE')
print("BUFWAIT_TOTAL events=%d per_create=%.3f reads=%d writes=%d lost=%s" %
      (len(events), len(events) / n if n else 0, reads, writes, lost.replace(' ', '_') or '-'))
kind = Counter((e[0], e[1]) for e in events)
for (rw, o), c in kind.most_common():
    print("BUFWAIT_KIND %d %s %s" % (c, rw, o))
chains = Counter()
for rw, o, fr in events:
    k = 0
    while k < len(fr) and INFRA.match(fr[k]):
        k += 1
    chains[(rw, o, ' < '.join(fr[k:k + 12]))] += 1
for (rw, o, ch), c in chains.most_common(25):
    print("BUFWAIT_CHAIN %d %s %s %s" % (c, rw, o, ch))
samples, empty = 0, 0
sc, sf = Counter(), Counter()
for line in open(stacks, errors='replace'):
    line = line.rstrip('\n')
    samples += 1
    fr = [fn(x) for x in line.split('|') if x.strip()]
    if not fr:
        empty += 1
        continue
    sc[' < '.join(fr[:10])] += 1
    for f in set(fr):
        if re.match(r'^(xfs_|mxfs_|dlm_|_xfs_|pending_wait)', f):
            sf[f] += 1
print("SAMPLE_TOTAL samples=%d empty=%d" % (samples, empty))
for ch, c in sc.most_common(25):
    print("SAMPLE_CHAIN %d %s" % (c, ch))
for f, c in sf.most_common(40):
    print("SAMPLE_FUNC %d %s" % (c, f))
PY
