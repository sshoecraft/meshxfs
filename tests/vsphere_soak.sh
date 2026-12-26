#!/bin/bash
# vsphere_soak.sh <label> [<seconds>] — the false-death soak of the vSphere shared attachment, as the
# lapq_vsw2/lapq_vsw3 READ defines it: both guests mounted with fence=vcenter, tests/vsphere_shared_fence.sh
# `work` (both nodes write, fsync and cross-read) in a loop for <seconds> (1800 default), nobody killed, and
# each guest's whole kernel log over the loop kept and graded.
#
# WHY A FOLLOWER.  The READ's soak clauses are absences (no suspension, no death, no self-fence), and an
# absence proves nothing on a log that does not cover the loop.  The kernel ring can wrap in 30 minutes with
# every beat printed, so each guest runs `dmesg -w --time-format=iso` from before the loop to after it, and
# the grade first checks that each kept log spans the loop's own start and end stamps.
#
# Arms come from MXFS_EXTRA_MODARGS as in tests/vsphere_shared_fence.sh (e.g. "dead_timeout_ms=12000
# hb_slow_log_ms=0"; hb_slow_log_ms=0 prints every beat as P-HB-SLOW, logging only, which is what the
# landed-beat count and the live-gap clause read).  Needs NODE_REPO and SHARED_WWID exported, the guests up.
#
# Output: OUT=/mxfs/evidence/vsphere/soak-<label>/ and a last line
#   RESULT soak <label> verdict=CLEAN|FAIL|VOID ... (each clause's measured value)
#
# Bounds: up 360 (the harness's own: format + two mounts); each work round is the harness's (gssh 300 per
# node, both in parallel, then two 300 s verifies), so a round that overruns ends the loop and the soak is
# VOID; down 120; chk 300; follower start/stop 30 each.
set -u
cd "$(dirname "$0")/.." || exit 2
LABEL=${1:?usage: vsphere_soak.sh <label> [seconds]}
SECS=${2:-1800}
VM1=${VM1:-vstest1}; VM2=${VM2:-vstest2}
OUT=/mxfs/evidence/vsphere/soak-$LABEL
mkdir -p "$OUT" || exit 2
H=tests/vsphere_shared_fence.sh
SSH=tools/mxfs_sshpass.sh
log() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/driver.txt"; }
gs() { local b=$1 vm=$2; shift 2; timeout "$b" "$SSH" "$vm.vm.localdomain" "$@" 2>/dev/null; }

log "soak $LABEL secs=$SECS modargs=[${MXFS_EXTRA_MODARGS:-}] vms=$VM1,$VM2"
OUT=$OUT/up timeout 360 "$H" up vcenter > "$OUT/up.txt" 2>&1; rc=$?
grep -a '^UP \|PARAMS\|FAIL' "$OUT/up.txt" | tee -a "$OUT/driver.txt"
if [ $rc -ne 0 ] || ! grep -aq '^UP ' "$OUT/up.txt"; then
    log "RESULT soak $LABEL verdict=VOID why=up_rc_$rc"; exit 1
fi

for vm in $VM1 $VM2; do
    gs 30 "$vm" "[ -s /root/soak_kmsg.pid ] && kill \$(cat /root/soak_kmsg.pid) 2>/dev/null; nohup setsid dmesg -w --time-format=iso > /root/soak_kmsg.txt 2>&1 < /dev/null & echo \$! > /root/soak_kmsg.pid; sleep 1; kill -0 \$(cat /root/soak_kmsg.pid) && echo FOLLOWER_OK" | grep -q FOLLOWER_OK \
        || { log "RESULT soak $LABEL verdict=VOID why=follower_$vm"; exit 1; }
done
sleep 2
T0=$(gs 20 "$VM1" "date -u +%FT%T"); s0=$(date +%s); n=0; overrun=0
log "LOOP START guest=$T0"
while [ $(( $(date +%s) - s0 )) -lt "$SECS" ]; do
    n=$((n+1))
    OUT=$OUT/work timeout 960 "$H" work > "$OUT/work_round.txt" 2>&1; wrc=$?
    if [ $wrc -ne 0 ] || grep -aq 'FAIL' "$OUT/work_round.txt"; then
        cp "$OUT/work_round.txt" "$OUT/work_round_${n}_fail.txt"
        [ $wrc -eq 124 ] && overrun=1
        log "work round $n rc=$wrc $(grep -a 'FAIL' "$OUT/work_round.txt" | head -2 | tr '\n' ' ')"
        break
    fi
done
T1=$(gs 20 "$VM1" "date -u +%FT%T")
log "LOOP END guest=$T1 rounds=$n wall=$(( $(date +%s) - s0 ))s last_rc=${wrc:-none}"
sleep 3
for vm in $VM1 $VM2; do
    gs 30 "$vm" "kill \$(cat /root/soak_kmsg.pid) 2>/dev/null; rm -f /root/soak_kmsg.pid; true" >/dev/null
    gs 60 "$vm" "cat /root/soak_kmsg.txt" > "$OUT/kmsg_$vm.txt"
    gs 20 "$vm" "grep ' /mnt/shared ' /proc/mounts" > "$OUT/mounts_$vm.txt"
done
# the lab's datastores and the tree are NFS (clyde re-exports 192.168.1.8's /data): an NFS stall on clyde
# freezes a guest's OS disk (All Paths Down), which is no measurement of the filesystem
# (D-RIG-TREE-AND-VSPHERE-DATASTORES-HANG-ON-NFS-SERVER-192-168-1-8-OUTAGE)
NFSSTALL=$(timeout 30 journalctl -k --since "${T0/T/ } UTC" --until "${T1/T/ } UTC" --no-pager 2>/dev/null | grep -c 'nfs: server .* not responding')
log "clyde NFS 'not responding' lines in the loop: $NFSSTALL"
OUT=$OUT/down timeout 120 "$H" down > "$OUT/down.txt" 2>&1
OUT=$OUT/chk timeout 300 "$H" chk > "$OUT/chk.txt" 2>&1; crc=$?
grep -a 'RESULT\|FAIL\|clean\|error' "$OUT/chk.txt" | tail -3 | tee -a "$OUT/driver.txt"

python3 -I - "$OUT" "$T0" "$T1" "$SECS" "$n" "${wrc:-0}" "$overrun" "$crc" "$VM1" "$VM2" "$NFSSTALL" <<'EOF' | tee -a "$OUT/driver.txt"
import re, sys, datetime as dt
out, t0, t1, secs, rounds, wrc, overrun, crc, vm1, vm2, nfsstall = sys.argv[1:12]
P = lambda s: dt.datetime.strptime(s[:19], '%Y-%m-%dT%H:%M:%S')
T0, T1 = P(t0), P(t1)
verdict, notes = 'CLEAN', []
if int(overrun) or int(wrc) or (T1 - T0).total_seconds() < int(secs):
    verdict = 'VOID'; notes.append('loop_short_or_round_failed(wrc=%s,span=%ds)' % (wrc, (T1 - T0).total_seconds()))
fields = []
for vm in (vm1, vm2):
    L = [l for l in open('%s/kmsg_%s.txt' % (out, vm), errors='replace') if re.match(r'\d{4}-\d\d-\d\dT', l)]
    ts = lambda l: P(l)
    first = ts(L[0]) if L else None; last = ts(L[-1]) if L else None
    span_ok = bool(L) and first <= T0 and last >= T1
    inloop = [l for l in L if T0 <= ts(l) <= T1]
    unmount = sum(1 for l in inloop if re.search(r'mxfs.*(unmount|Unmounting)', l, re.I))
    susp = sum(1 for l in inloop if re.search(r'P290-AUTH-(SUSPENDED|CLOSED)', l))
    death = sum(1 for l in inloop if re.search(r'declaring dead|P309-DEATH|P-TCPDEATH|P-HB-GHOST-DEAD|declared dead', l))
    selff = sum(1 for l in inloop if re.search(r'P131|SELF-FENCE|self-fence', l))
    beats = [ts(l) for l in inloop if 'P-HB-SLOW' in l]
    wms = [int(m.group(1)) for l in inloop for m in [re.search(r'P-HB-SLOW .*write_ms=(\d+)', l)] if m]
    igap = [int(m.group(1)) for l in inloop for m in [re.search(r'P-HB-ISSUE-GAP .*gap_ms=(\d+)', l)] if m]
    live = max(((b - a).total_seconds() * 1000 for a, b in zip(beats, beats[1:])), default=-1)
    mounted_opt = open('%s/mounts_%s.txt' % (out, vm), errors='replace').read()
    opt_ok = 'fence=vcenter' in mounted_opt
    need = int(secs) / 2 / 2
    ok = span_ok and unmount == 0 and opt_ok and len(beats) >= need
    if not ok and verdict == 'CLEAN':
        verdict = 'VOID'
    if ok and (susp or death or selff or live >= 6000):
        verdict = 'FAIL'
    fields.append('%s:[span=%s first=%s last=%s unmount=%d opt=%s beats=%d need>=%d live_gap_max_ms=%d '
                  'issue_gap_max_ms=%s write_ms_max=%s suspended=%d death=%d selffence=%d]' % (
                  vm, int(span_ok), first.isoformat() if first else '-', last.isoformat() if last else '-',
                  unmount, int(opt_ok), len(beats), need, live, max(igap, default=0), max(wms, default=0),
                  susp, death, selff))
if int(crc) != 0 and verdict == 'CLEAN':
    verdict = 'FAIL'; notes.append('chk_rc=%s' % crc)
if int(nfsstall or 0) > 0:
    verdict = 'VOID'; notes.append('clyde_nfs_not_responding=%s' % nfsstall)
print('RESULT soak %s verdict=%s rounds=%s loop=%s..%s chk_rc=%s %s %s' % (
    out.rsplit('soak-', 1)[1], verdict, rounds, t0, t1, crc, ' '.join(fields), ' '.join(notes)))
EOF
