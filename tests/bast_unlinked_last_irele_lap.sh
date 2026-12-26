#!/bin/bash
# tests/bast_unlinked_last_irele_lap.sh <label> <defer 0|1> -- one arm of the targeted reproducer for
# D-4NETMESH-MASTER-UNANSWERED-45S-WHILE-WAITING-ON-ANOTHER-MASTER-MKDIR-EIO, hypothesis H-RECV-IPUT.
#
# H-RECV-IPUT: __mxfs_dlm_bast_notify runs on the TCP peer receive thread (v5_peer_msg_cb_tcp -> v5_bast_dispatch ->
# the inode handler, inline), takes its own reference to the in-core inode and drops it at the end.  When that drop is
# the LAST reference to an UNLINKED inode, the eviction inactivates inline on the receive thread, and the inactivation
# needs the inode's cluster lock, whose grant from a remote master can only arrive on that same receive thread: the
# thread waits for itself until the acquire ladder gives up, and nothing else reaches the node meanwhile.  lapq_bir1
# never made that shape (its 149 BAST last releases were all nlink=2).  This lap makes it on purpose:
#   1. node A creates a file F and keeps it open (its in-core inode, its cluster lock cached);
#   2. node B opens F and unlinks it, keeping its own fd (so the file stays open cluster-wide);
#   3. A fstat()s its fd, which re-reads the inode: A's in-core nlink is now 0; then A looks the name up (stat of the
#      path, expected ENOENT), so its dentry for F is revalidated and unhashed.  A hashed dentry would keep an inode
#      reference after A's close (fs/dcache.c retain_dentry drops only an unhashed one), and the handler's release
#      would then not be the last; A's 'STAT enoent|present' line is kept per file;
#   4. A arms the test-only hold dbg_bast_hold_ino=<F> / _ms / _n=1 (xfs/xfs_mxfs_bast.c), and bast_irele_defer=<arm>;
#   5. B writes through its fd (needs EX: a BAST to A), and A's handler parks right after taking its reference;
#   6. during the hold A closes its fd, so the handler holds the LAST reference to an nlink-0 inode;
#   7. the hold ends; the handler's release goes through mxfs_bast_irele as a last release, nlink=0.
# With defer=0 (the control) H predicts the release inactivates inline on A's receive thread and stalls there (B's
# write waits on A, the acquire ladder, possibly EIO) when B masters F's lock; with defer=1 (the fix) the inode is
# marked MXFS_IF_BAST_LAST_IRELE and inactivated by the inodegc worker, no stall.  Which node masters F is the lock
# routing's choice, so the lap repeats over FILES files and reports each; a file A masters cannot deadlock (its grant
# is local) and shows up as exposed-but-local.
#
# PER FILE it records: A's ino and its nlink after the reload (must be 0); B's unlink; P-BAST-HOLD / -HOLD-END
# (i_count and nlink: EXPOSED needs HOLD-END i_count=1 nlink=0 after A's close) and P-BAST-LAST-IRELE nlink=0 for the
# ino in A's kernel log; B's write time and errno; A's kernel lines naming a stuck acquire (P-LKTIMEOUT, P34-ACQ-SLOW,
# 'ladder') or an inactivation in the window; the file's lock master as A saw it at the hold (P-BAST-HOLD master=,
# mapped to a host through each node's mount line into node_ids.txt; master=<id>/<host>), and the arm's RESULT counts
# third_master= exposed files mastered by neither A nor B (the record's 4-node shape).  Then per arm:
# AFTER the hold ends (B's write does not wait for A's handler: lapq_bul2d's file 1 wrote in 761 ms inside the 3 s
# hold), A is PROBED with a mkdir + rmdir beside F, capped at 100 s: the receive thread stuck in an inline inactivation
# shows as A answering nothing (bul2dc's file 2 mkdir on A returned EIO).  A's and B's kernel logs and A's D-state
# stacks are kept per file, and on any abort.  The probe is the primary signal; B's write is kept beside it.
#   VACUOUS: no file EXPOSED (the hold never parked a last release of an nlink-0 inode).
#   defer=0: REPRODUCED when an EXPOSED file's A probe took >= 30 s or failed, or its B write did, or A logged a stuck
#     acquire for F; NOT-REPRODUCED when every EXPOSED file's probe took < 5 s and its write < HOLD_MS + 5 s, no error.
#   defer=1: PASS on the same clean condition for every EXPOSED file, and every EXPOSED file shows the fix's own
#     trace (P-BAST-INACT-DEFERRED for F on A); FAIL when any EXPOSED file is not clean; VACUOUS when all are clean
#     but some EXPOSED file has no deferral line (the inline path may not have been on offer).
#     (B's write waits out A's hold by design, so the clean bound is relative to it; it was a flat 5 s with a 3 s hold.)
#   A file whose hold never parked (held=0) got no BAST for F at B's write: B may have kept EX from its unlink, or A
#     dropped its cached lock at the re-read.  It is not exposed, and the per-file line says held=0.
#   A step marker that never arrives aborts the arm at once (RESULT: ABORT stage=...), never waits out the files.
# Bounds: each B write is capped at 90 s (the ladder's 60 attempts plus slack; a write that long already fails the
# 30 s stall bar), each ssh 20-30 s, the hold 3 s.  Runs on the pool's first two nodes (MXFS_NODE_LIST), A then B.
set -u
cd "$(dirname "$0")/.." || exit 2
# defer=default: the shipped build's own arm.  The lap writes no bast_irele_defer, requires both nodes to read 1 (the
# default since the fix was made one), and grades exactly as defer=1.
LABEL=${1:?usage: $0 <label> <defer 0|1|default>}
DEFER=${2:?usage: $0 <label> <defer 0|1|default>}
case $DEFER in 0|1|default) ;; *) echo "defer must be 0, 1 or default" >&2; exit 2 ;; esac
FILES=${FILES:-6}
HOLD_MS=${HOLD_MS:-3000}
MNT=${MXFS_MNT:-/mnt/shared}
NODES=${MXFS_NODE_LIST:?run from a lap queue with '#@pool 2'}
A=${NODES%%,*}; REST=${NODES#*,}; B=${REST%%,*}
[ -n "$B" ] && [ "$B" != "$A" ] || { echo "need two pool nodes in MXFS_NODE_LIST"; exit 2; }
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/bast_unlinked/${LABEL}_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"
# --line-buffered: the A and B programs run in the background and this script polls their output files
# for each step's marker while they wait; a block-buffered grep wrote nothing until the program exited,
# so lapq_bul1's first arms never saw A's INO line, every file waited out A's 120 s flag wait, and each
# arm ended VACUOUS after 732 s with no hold ever armed.
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>&1 | grep --line-buffered -av -E 'Warning: Permanently|Unauthorized access|authorized user|^$'; }
# A's kernel log since the file's mark, and every task in D state on A with its kernel stack (/proc/<pid>/stat and
# /proc/<pid>/stack only: never cmdline).  bul2dc lost both: its file 2 mkdir returned EIO on A right after file 1's
# hold, and the node was re-prepped before anyone read why.
DSTK="for s in /proc/[0-9]*/stat; do { read -r p c st _ < \$s; } 2>/dev/null || continue; [ \"\$st\" = D ] && { echo \"== \$p \$c\"; cat /proc/\$p/stack 2>/dev/null; }; done"
snap() {  # <suffix>
    on "$A" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_a_$i$1.txt"
    on "$B" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_b_$i$1.txt"
    on "$A" 30 "$DSTK" > "$OUT/dstacks_a_$i$1.txt"
}
# a step whose marker never came: keep the evidence, end both programs (their flag waits release at once), stop
abort_file() {
    snap .abort
    on "$A" 20 "touch $fl.reload $fl.close" > /dev/null; on "$B" 20 "touch $fl.open $fl.write $fl.close" > /dev/null
    wait
    on "$A" 20 "echo 0 > $P/dbg_bast_hold_n; rm -f $fl.*" > /dev/null; on "$B" 20 "rm -f $fl.*" > /dev/null
    echo "file $i: $1" >> "$OUT/summary.txt"
    cat "$OUT/summary.txt"
    result ABORT "srcversion=$SRCV files=$FILES stage=$1 at file $i (exposed so far $exposed)" 2
}
# The knobs this arm sets at run time go back to what the prep loaded before it exits, every way it exits: lapq_bul2's
# chk_clean (lap 11) was refused because test1 still ran bast_irele_defer=1 and dbg_bast_hold_ino/_ms from the last arm,
# which run.sh reads as a cluster prepped with other parameters ('marker stale').
ORIG_A=""; ORIG_B=""
restore_knobs() {
    [ -n "$ORIG_A" ] && on "$A" 20 "set -- $ORIG_A; echo 0 > $P/dbg_bast_hold_n; echo \$1 > $P/bast_irele_defer; echo \$2 > $P/dbg_bast_hold_ino; echo \$3 > $P/dbg_bast_hold_ms" > /dev/null
    [ -n "$ORIG_B" ] && on "$B" 20 "set -- $ORIG_B; echo \$1 > $P/bast_irele_defer" > /dev/null
}
result() { restore_knobs; echo "RESULT: $1 label=$LABEL defer=$DEFER a=$A b=$B $2 evidence=$OUT"; exit "${3:-0}"; }

# A's and B's programs: each waits for its node-local flag files, so clyde orders the steps over ssh without the
# filesystem under test carrying the coordination
PYA='import os,sys,time
d,fl=sys.argv[1],sys.argv[2]
def w(s):
    t=time.time()
    while not os.path.exists(fl+"."+s):
        if time.time()-t>120: print("TIMEOUT",s,flush=True); sys.exit(3)
        time.sleep(0.05)
os.makedirs(d,exist_ok=True); f=os.path.join(d,"f")
fd=os.open(f,os.O_CREAT|os.O_RDWR,0o644); os.write(fd,b"a"*4096); os.fsync(fd)
print("INO",os.fstat(fd).st_ino,flush=True)
w("reload"); print("NLINK",os.fstat(fd).st_nlink,flush=True)
try:
    os.stat(f); print("STAT present",flush=True)
except FileNotFoundError:
    print("STAT enoent",flush=True)
w("close"); os.close(fd); print("CLOSED",flush=True)'
PYB='import os,sys,time,errno
f,fl=sys.argv[1],sys.argv[2]
def w(s):
    t=time.time()
    while not os.path.exists(fl+"."+s):
        if time.time()-t>120: print("TIMEOUT",s,flush=True); sys.exit(3)
        time.sleep(0.05)
w("open"); fd=os.open(f,os.O_RDWR); os.unlink(f); print("UNLINKED",flush=True)
w("write"); t=time.time()
try:
    os.pwrite(fd,b"b"*4096,0); os.fsync(fd); print("WRITE ok ms=%d"%((time.time()-t)*1000),flush=True)
except OSError as e:
    print("WRITE err=%s ms=%d"%(errno.errorcode.get(e.errno,e.errno),(time.time()-t)*1000),flush=True)
w("close"); os.close(fd); print("BCLOSED",flush=True)'

pre=$(on "$A" 20 "grep -c ' $MNT mxfs ' /proc/mounts; ls $P/dbg_bast_hold_ino $P/dbg_bast_hold_n $P/bast_irele_defer 2>&1 | grep -c 'No such'; cat /sys/module/mxfs/srcversion")
set -- $pre
[ "${1:-0}" -ge 1 ] || result ABORT "stage=pre: $MNT not mounted on $A" 2
[ "${2:-1}" = 0 ] || result ABORT "stage=pre: the loaded module has no dbg_bast_hold_*/bast_irele_defer" 2
SRCV=${3:-?}
on "$B" 20 "grep -c ' $MNT mxfs ' /proc/mounts" | grep -q '^[1-9]' || result ABORT "stage=pre: $MNT not mounted on $B" 2
ORIG_A=$(on "$A" 20 "cat $P/bast_irele_defer $P/dbg_bast_hold_ino $P/dbg_bast_hold_ms | tr '\n' ' '" | grep -a -E '^[0-9]+ [0-9]+ [0-9]+ *$' | tail -1)
ORIG_B=$(on "$B" 20 "cat $P/bast_irele_defer" | grep -a -E '^[0-9]+$' | tail -1)
echo "ORIG a=[$ORIG_A] b=[$ORIG_B] (restored at exit)" > "$OUT/orig_knobs.txt"
if [ "$DEFER" = default ]; then
    on "$A" 20 "cat $P/bast_irele_defer" > "$OUT/defer_a.txt"
    on "$B" 20 "cat $P/bast_irele_defer" > "$OUT/defer_b.txt"
    grep -qx 1 "$OUT/defer_a.txt" && grep -qx 1 "$OUT/defer_b.txt" ||
        result ABORT "stage=pre: the default arm needs bast_irele_defer=1 as loaded on both nodes (a=$(cat "$OUT/defer_a.txt") b=$(cat "$OUT/defer_b.txt"))" 2
else
    on "$A" 20 "echo $DEFER > $P/bast_irele_defer; cat $P/bast_irele_defer" > "$OUT/defer_a.txt"
    on "$B" 20 "echo $DEFER > $P/bast_irele_defer; cat $P/bast_irele_defer" > "$OUT/defer_b.txt"
fi

# Each pool node's DLM node id, from its own mount line, so a file's master (P-BAST-HOLD master=) names a host: the
# record's shape needs a master that is neither A nor B, which only a 3+ node pool can route to.
: > "$OUT/node_ids.txt"
for n in ${NODES//,/ }; do
    id=$(on "$n" 20 "dmesg | grep -a -o 'TCP DLM initialized (port=[0-9]* node_id=[0-9]*' | tail -1" | sed -n 's/.*node_id=\([0-9]*\).*/\1/p' | tail -1)
    echo "$n ${id:-?}" >> "$OUT/node_ids.txt"
done
host_of() { awk -v id="$1" '$2 == id { print $1; f=1 } END { if (!f) print "?" }' "$OUT/node_ids.txt"; }
exposed=0; repro=0; clean=0; bad=0; deferred=0; third=0
for i in $(seq "$FILES"); do
    d="$MNT/bul_${LABEL}_$$_$i"; fl="/run/bul.$$.$i"; MARK="BUL-$LABEL-$$-$i"
    on "$A" 20 "echo $MARK > /dev/kmsg; rm -f $fl.*" > /dev/null
    on "$B" 20 "echo $MARK > /dev/kmsg; rm -f $fl.*" > /dev/null
    # A creates and holds F; B waits for its own flags
    ( on "$A" 200 "python3 -c '$PYA' $d $fl" > "$OUT/a_$i.txt" ) &
    pa=$!
    ino=""
    for t in $(seq 40); do ino=$(awk '/^INO /{print $2}' "$OUT/a_$i.txt" 2>/dev/null); [ -n "$ino" ] && break; sleep 0.5; done
    [ -n "$ino" ] || abort_file "A never reported its inode"
    ( on "$B" 200 "python3 -c '$PYB' $d/f $fl" > "$OUT/b_$i.txt" ) &
    pb=$!
    on "$B" 20 "touch $fl.open" > /dev/null
    for t in $(seq 40); do grep -q UNLINKED "$OUT/b_$i.txt" 2>/dev/null && break; sleep 0.5; done
    grep -q UNLINKED "$OUT/b_$i.txt" 2>/dev/null || abort_file "B never reported its unlink"
    on "$A" 20 "touch $fl.reload" > /dev/null
    for t in $(seq 40); do grep -q '^NLINK' "$OUT/a_$i.txt" 2>/dev/null && break; sleep 0.5; done
    grep -q '^NLINK' "$OUT/a_$i.txt" 2>/dev/null || abort_file "A never reported its re-read nlink"
    for t in $(seq 20); do grep -q '^STAT' "$OUT/a_$i.txt" 2>/dev/null && break; sleep 0.25; done
    nl=$(awk '/^NLINK /{print $2}' "$OUT/a_$i.txt")
    nl="$nl/$(awk '/^STAT /{print $2}' "$OUT/a_$i.txt")"
    # the hold: inode and delay first, the count last
    on "$A" 20 "echo $ino > $P/dbg_bast_hold_ino; echo $HOLD_MS > $P/dbg_bast_hold_ms; echo 1 > $P/dbg_bast_hold_n" > /dev/null
    on "$B" 20 "touch $fl.write" > /dev/null
    held=0
    for t in $(seq 40); do
        [ "$(on "$A" 20 "dmesg | sed -n '/$MARK/,\$p' | grep -c 'P-BAST-HOLD ino=$ino'")" -ge 1 ] 2>/dev/null && { held=1; break; }
        sleep 0.25
    done
    on "$A" 20 "touch $fl.close" > /dev/null
    for t in $(seq 360); do grep -q '^WRITE' "$OUT/b_$i.txt" 2>/dev/null && break; sleep 0.25; done
    on "$B" 20 "touch $fl.close" > /dev/null
    wait "$pa" "$pb"
    on "$A" 20 "echo 0 > $P/dbg_bast_hold_n; rm -f $fl.*" > /dev/null
    on "$B" 20 "rm -f $fl.*" > /dev/null
    # B's write does not wait for A's handler (bul2dc file 1: WRITE ok ms=761 inside A's 3 s hold), so the release
    # lands AFTER the write: wait for the hold to end before reading A, then PROBE A with a namespace operation that
    # needs a cluster lock (mkdir + rmdir beside F).  If the handler's last release inactivated inline and waits for a
    # grant only the receive thread it sits on can deliver, A answers nothing and the probe stalls or gets EIO -- the
    # record's own symptom (bul2dc file 2: A's mkdir returned EIO right after file 1's hold).
    for t in $(seq $((HOLD_MS / 1000 * 4 + 40))); do
        [ "$(on "$A" 20 "dmesg | sed -n '/$MARK/,\$p' | grep -c 'P-BAST-HOLD-END ino=$ino'")" -ge 1 ] 2>/dev/null && break
        [ "$held" = 1 ] || break
        sleep 0.25
    done
    pr=$(on "$A" 100 "python3 -c 'import os,time,errno
t=time.time()
try:
    os.mkdir(\"$d.probe\"); os.rmdir(\"$d.probe\"); print(\"PROBE ok ms=%d\"%((time.time()-t)*1000))
except OSError as e:
    print(\"PROBE err=%s ms=%d\"%(errno.errorcode.get(e.errno,e.errno),(time.time()-t)*1000))'" | grep -a '^PROBE' | tail -1)
    pms=$(sed -n 's/.*ms=\([0-9]*\).*/\1/p' <<<"$pr"); perr=$(grep -c 'err=' <<<"$pr")
    snap ""
    he=$(grep -a -m1 "P-BAST-HOLD-END ino=$ino" "$OUT/kmsg_a_$i.txt")
    li=$(grep -a -c "P-BAST-LAST-IRELE ino=$ino nlink=0" "$OUT/kmsg_a_$i.txt")
    stuck=$(grep -a -c -E "P-LKTIMEOUT.*ino=$ino|P34-ACQ-SLOW.*ino=$ino|ladder.*ino=$ino|P-SYNC-INACT-SLOW ino=$ino " "$OUT/kmsg_a_$i.txt")
    # F inactivating inline on the receive thread and not finished when A was read is the stall itself, whatever the
    # probe saw: lapq_bul3's c1 file 1 probed in 22 ms while that thread sat 44 s in the inline inactivation (A as F's
    # master, B's EX release unreceivable; P-SYNC-INACT-SLOW ms=44032 came after the read), and B's next create got EIO.
    hx=$(printf '%x' "$ino")
    inl=$(grep -a -c "P25-INSTR sync-inactive ino=0x$hx .*comm=mxfs-worker" "$OUT/kmsg_a_$i.txt")
    ind=$(grep -a -c "P25-INSTR sync-inactive-DONE ino=0x$hx .*comm=mxfs-worker" "$OUT/kmsg_a_$i.txt")
    [ "$inl" -gt "$ind" ] && stuck=$((stuck + 1))
    wl=$(grep -a '^WRITE' "$OUT/b_$i.txt" | tail -1)
    wms=$(sed -n 's/.*ms=\([0-9]*\).*/\1/p' <<<"$wl"); werr=$(grep -c 'err=' <<<"$wl")
    exp=0; grep -q 'i_count=1 nlink=0' <<<"$he" && [ "$li" -ge 1 ] && exp=1
    # the fix's own trace: the last release was handed to inodegc instead of inactivating on this thread
    # (xfs/xfs_icache.c, logged for the first 64 deferrals since load)
    dfr=$(grep -a -c "P-BAST-INACT-DEFERRED ino=$ino " "$OUT/kmsg_a_$i.txt")
    dst=$(grep -c '^== ' "$OUT/dstacks_a_$i.txt" 2>/dev/null)
    mid=$(grep -a -m1 "P-BAST-HOLD ino=$ino " "$OUT/kmsg_a_$i.txt" | sed -n 's/.* master=\([0-9]*\).*/\1/p')
    mh=$( [ -n "$mid" ] && host_of "$mid" || echo '?')
    echo "file $i ino=$ino a_nlink_after_reload=${nl:-?} held=$held hold_end=[${he#*P-BAST-HOLD-END }] last_irele_nlink0=$li deferred=$dfr inline_inact=$inl/$ind stuck_lines=$stuck b=[${wl:-no WRITE line}] a_probe=[${pr:-no PROBE line}] a_dstate_tasks=${dst:-?} master=${mid:-?}/$mh exposed=$exp" >> "$OUT/summary.txt"
    [ "$exp" = 1 ] || continue
    exposed=$((exposed + 1))
    [ "$mh" != '?' ] && [ "$mh" != "$A" ] && [ "$mh" != "$B" ] && third=$((third + 1))
    [ "$dfr" -ge 1 ] && deferred=$((deferred + 1))
    # the signal is A answering after the release (the probe), with B's write and A's stuck-acquire lines beside it
    if [ -z "$pr" ] || [ "$perr" -ge 1 ] || [ "${pms:-999999}" -ge 30000 ] || [ -z "$wl" ] || [ "$werr" -ge 1 ] || [ "${wms:-999999}" -ge 30000 ] || [ "$stuck" -ge 1 ]; then repro=$((repro + 1)); bad=$((bad + 1))
    # B's write waits out A's hold at most, so "clean" is relative to it (a flat 5 s left 2 s of slack)
    elif [ "${pms:-999999}" -lt 5000 ] && [ "${wms:-999999}" -lt $((HOLD_MS + 5000)) ]; then clean=$((clean + 1))
    else bad=$((bad + 1)); fi
done
cat "$OUT/summary.txt"
m="srcversion=$SRCV files=$FILES exposed=$exposed stalled_or_err=$repro clean=$clean deferred=$deferred third_master=$third"
[ "$exposed" -ge 1 ] || result VACUOUS "$m (no file reached a held last release of an nlink-0 inode)" 3
if [ "$DEFER" = 0 ]; then
    [ "$repro" -ge 1 ] && result REPRODUCED "$m"
    result NOT-REPRODUCED "$m" 1
fi
[ "$bad" = 0 ] || result FAIL "$m" 1
[ "$deferred" = "$exposed" ] || result VACUOUS "$m (an exposed file was clean without the deferral trace: the fix path is not shown)" 3
result PASS "$m"
