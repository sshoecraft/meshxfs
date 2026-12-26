#!/bin/bash
# tests/mpath/qfence_writer_nfs_probe.sh — does a pass log written on a lab node reach the lab host
# while its writer still holds it open?
#
# tests/mpath/path_queued_fence.sh reads tests/mpath/qfence_writer.py's pass log from the lab host
# 5 s after starting the writer on the victim.  The log is on the NFS-mounted evidence tree, and an
# NFS client keeps written pages in its own cache until the file is closed, fsynced or written back
# (vm.dirty_expire_centisecs, 30 s on the lab guests).  lapq_qfn1 voided all four of its rows on
# that gate (the host read no 'ok' line; the log held 140+ on the node).
#
# One pool VM, no MXFS: the fixed writer (each line fsynced) overwrites an 8 MiB file in the node's
# /tmp and logs to the evidence tree; beside it, the CONTROL appends the same kind of line, line-
# buffered only (the writer's old behaviour), to a second log there.  After PROBE_WAIT_S (3) the
# host counts both logs' lines, and the node counts its own view.
#   PROBE fixed_host=<n> control_host=<n> fixed_node=<n> control_node=<n>
# The fix holds when fixed_host > 0 and close to fixed_node; control_host = 0 with control_node > 0
# reproduces the cache on the same node in the same seconds.
#
# Budget: VM take <= 60 s (an idle running VM; none running: the probe stops, it boots nothing);
# setup and the 8 MiB init ~5 s; wait 3 s; stop and counts ~5 s.  ~15 s on a free running VM.
set -u
cd "$(dirname "$0")/../.." || exit 2
. tests/lib/vmpool.sh
SSH=tools/mxfs_sshpass.sh
WAIT_S=${PROBE_WAIT_S:-3}
run=$(vmpool_free | while read -r v; do [ "$(vmpool_state "$v")" = running ] && echo "$v"; done | head -1)
[ -n "$run" ] || { echo "RESULT: ABORT stage=take (no pool VM nobody holds is running; this probe boots none)"; exit 2; }
vmpool_take qfprobe 1 --from "$run" --wait 60 || { echo "RESULT: ABORT stage=take ($run taken by another run first)"; exit 2; }
n=${VMPOOL_NODES%% *}
d=/mxfs/evidence/qfprobe_$(date -u +%Y%m%dT%H%M%SZ)_$n
mkdir -p "$d" || exit 2
chmod 777 "$d"
st=/tmp/qfprobe.stop
ctl="import os,sys,time
log=open(sys.argv[1],'a',buffering=1)
g=0
while not os.path.exists(sys.argv[2]):
    g+=1; s=int(time.time()*1000); time.sleep(0.035); log.write('%d %d %d ok\n'%(s,int(time.time()*1000),g))
"
timeout 30 $SSH "$n" "rm -f $st /tmp/qfprobe.S; python3 /src/mxfs/tests/mpath/qfence_writer.py init /tmp/qfprobe.S 8 W >/dev/null && { nohup setsid python3 /src/mxfs/tests/mpath/qfence_writer.py loop /tmp/qfprobe.S V $st $d/fixed.log > $d/fixed.out 2>&1 < /dev/null & nohup setsid python3 -c \"\$(echo $(printf '%s' "$ctl" | base64 -w0) | base64 -d)\" $d/control.log $st > $d/control.out 2>&1 < /dev/null & echo STARTED; }" < /dev/null 2>/dev/null | grep -a '^STARTED' || { echo "RESULT: ABORT stage=start ($n did not start the writers)"; exit 2; }
sleep "$WAIT_S"
fh=$(grep -c ' ok$' "$d/fixed.log" 2>/dev/null); ch=$(grep -c ' ok$' "$d/control.log" 2>/dev/null)
nv=$(timeout 20 $SSH "$n" "echo NODE \$(grep -c ' ok\$' $d/fixed.log) \$(grep -c ' ok\$' $d/control.log); touch $st" < /dev/null 2>/dev/null | grep -a '^NODE ' | tail -1)
sleep 2
timeout 20 $SSH "$n" "rm -f $st /tmp/qfprobe.S" < /dev/null > /dev/null 2>&1
echo "PROBE node=$n wait_s=$WAIT_S fixed_host=${fh:-0} control_host=${ch:-0} fixed_node=$(awk '{print $2}' <<<"$nv") control_node=$(awk '{print $3}' <<<"$nv") evidence=$d"
