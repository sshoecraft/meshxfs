#!/bin/bash
# tests/unlink_visibility_affine_lap.sh <label> -- a name one node unlinked, looked up at once on the other node, for
# files the looking node allocated in its own affine AG; on a prepared 2-node rig (a '#@pool 2' lap queue's prep first).
#
# FOR D-2TCP-UNLINKED-NAME-STILL-RESOLVES-ON-THE-PEER-AFTER-ITS-UNLINK-RETURNED.  mxfs_drevalidate
# (pal/linux/xfs_super.c, the affine exit) blesses a cached positive dentry with no validation when the child is a
# regular file whose inode is in this node's own affine AG (XFS_INO_TO_AGNO == node_slot % maxagi), on the premise that
# node-affine allocation makes this node authoritative.  It does for allocation, not for the namespace: a peer unlinks
# such a name under the parent directory's lock and the exit never looks.  lapq_bul2 c2/f2: test1's stat of d/f found
# it after test2's unlink returned, inode 132 in AG 0, and no lookup of 'f' ran (no P26-LKFMT name="f"); in c1/f1 the
# files were in other AGs, the dentry took the coordinated lookup and the stat got ENOENT.
# dreval_affine_coord=1 (the fix) sends such a dentry through the coordinated validation.
#
# Per round, A (the first pool node) and B (the second), directory $D/r<r>:
#   A makes the directory and NFILES files in it, syncs, and stats each by path (its dentries are cached, positive);
#   B lists the directory and unlinks every file, syncs;
#   A stats every name again at once: each must be ENOENT.  'present' counts names that still resolved.
# A's allocator is pointed at its affine AG for the lap (dialloc_prefer_cached=0, read back, restored at exit), so the
# files land where the affine exit applies; the lap counts each file's AG against what A's counters say.
# Exposure, exact, from A's module counters across the lap: dreval_affine_blessed (the affine exit blessed a dentry
# unchecked: the control's path) and dreval_affine_diverted (the fix sent one to the coordinated validation).
# RESULT: REPRODUCED (any name present after the peer's unlink) | CLEAN (none present, with exposure: blessed > 0 on
# switch 0 or diverted > 0 on switch 1) | VACUOUS (none present and no exposure: the affine exit was never reached).
# Faults (BUG/Oops/hung task/shutdown/corruption in either node's kernel log for the lap) make it FAIL, and so does any
# post-unlink stat that failed with an error other than ENOENT (nonenoent).  With HOLD=1, a
# round whose holder did not have all NFILES files open (counted from /proc/<holder>/fd on A right after B's unlink
# returned, printed per round as held_fds_at_unlink) makes it INVALID, ahead of any other verdict.  With REREAD=1 too,
# A re-reads every held file's inode through the open file before the stat pass (as bul2's fstat did), and a round
# where that re-read did not see nlink 0 on all NFILES files makes it INVALID.
#
# Usage (inside a '#@pool 2' queue): ROUNDS=<n> NFILES=<n> tests/unlink_visibility_affine_lap.sh <label>
# Bound (derived): a round is ~3 * NFILES cross-node metadata operations (~0.05-0.4 s each on 2/net/mesh/direct by
# drc_recycle_lap's measure) + 4 ssh round trips: NFILES=32 ~10-40 s a round; ROUNDS=10 ~100-400 s + logs 30 s.
set -u
LABEL=${1:?usage: tests/unlink_visibility_affine_lap.sh <label>}
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with #@pool 2 (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "MXFS_NODE_LIST=[$NL] names one node; this lap needs two" >&2; exit 2 ;; esac
A=${NL%%,*}
B=${NL##*,}
ROUNDS=${ROUNDS:-10}; NFILES=${NFILES:-32}
# HOLD=1: a holder on A keeps every file of the round open from before B's unlink until after A's stat pass.  uva1
# (HOLD unset) came back CLEAN in its control arms at affine_blessed 64-93: with the files closed, B's EX on each file
# let A's BAST prune the unused dentry, so the post-unlink stat never met a cached name.  In lapq_bul2 c2/f2, the stale
# case, A held f open, and a busy dentry cannot be pruned: only the revalidation can catch it.
HOLD=${HOLD:-0}
REREAD=${REREAD:-0}
[ "$REREAD" = 1 ] && [ "$HOLD" != 1 ] && { echo "REREAD=1 re-reads through the holder's fds and needs HOLD=1" >&2; exit 2; }
# The holder stamps its own start and each open, so a late HELD reads as either slow opens on A (open_s_max) or a
# delayed transport (HELD's node time early, clyde's seen time late).  uva2's four arms all failed with 'HELD 32 CLOSED'
# after the 10 s poll: the holder did open every file, but HELD was not in the capture within 10 s, and the capture
# could not say why.  uva3 (17 s poll) failed the same way with START and HELD stamped in the same millisecond.  Cause:
# on()'s banner filter was a block-buffered GNU grep writing into the capture file, so START/HELD reached the file only
# at EOF, after the fail path had released the holder (r1-hold.txt last written 0.4 s after the go file, 17.7 s after
# HELD's node time: the holder stayed alive until released).  A shell where `grep` is ugrep (the Claude Code shell
# function) flushes, which is why a pipe test there passed.  The holder is released only by the go file, never by EOF.
HOLDER='import os, sys, time
d, go, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
t0 = time.time()
print("START pid=%d node_t=%.3f" % (os.getpid(), t0), flush=True)
fds = []
omax = 0.0
for i in range(1, n + 1):
    ts = time.time()
    fds.append(os.open(os.path.join(d, "f%d" % i), os.O_RDONLY))
    omax = max(omax, time.time() - ts)
print("HELD %d node_t=%.3f open_s_total=%.3f open_s_max=%.3f" % (len(fds), time.time(), time.time() - t0, omax), flush=True)
t = time.time()
while not os.path.exists(go):
    if time.time() - t > 300: print("NOGO", flush=True); break
    time.sleep(0.05)
for fd in fds: os.close(fd)
print("CLOSED", flush=True)'
for v in ROUNDS NFILES; do
    case ${!v} in ''|*[!0-9]*) echo "$v=[${!v}] is not a whole number" >&2; exit 2 ;; esac
done
MNT=/mnt/shared
D=$MNT/uva
P=/sys/module/mxfs/parameters
EVID="/mxfs/evidence/unlink_visibility_affine/$(date -u +%Y%m%dT%H%M%SZ)_$LABEL"
mkdir -p "$EVID" || exit 2
on() {  # <host> <cmd> [timeout]: bounded here and on the node
    local t=${3:-60}
    # --line-buffered: the holder's output is polled live from a file.  GNU grep (3.11, what this script runs) block-
    # buffers into a file and wrote START/HELD only at the ssh's EOF: uva2 and uva3 failed every arm on it.
    timeout "$t" "$SSHP" "$1" "timeout -k 2 $((t > 4 ? t - 2 : 2)) bash -c $(printf '%q' "$2")" </dev/null 2>&1 | grep --line-buffered -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
ctr() { on "$A" "cat $P/$1 2>/dev/null || echo absent" 20 | tail -1; }
ORIG_PREF=""
restore() { [ -n "$ORIG_PREF" ] && on "$A" "echo $ORIG_PREF > $P/dialloc_prefer_cached" 20 > /dev/null; }
# the RESULT line goes out unprefixed: tests/lap_queue.sh carries a line that STARTS with 'RESULT:' into its log
# (uva1's laps logged 'no RESULT line' while the verdict sat behind say's timestamp)
finish() { restore; echo "RESULT: $1 label=$LABEL $2 evidence=$EVID" | tee -a "$EVID/log"; exit "${3:-0}"; }

for h in "$A" "$B"; do
    [ "$(on "$h" "grep -c ' $MNT mxfs ' /proc/mounts" 20)" = 1 ] || { say "RESULT: ABORT label=$LABEL $h has no mxfs mount on $MNT"; exit 2; }
done
sw=$(ctr dreval_affine_coord); [ "$sw" = absent ] && { say "RESULT: ABORT label=$LABEL the loaded module has no dreval_affine_coord"; exit 2; }
ORIG_PREF=$(ctr dialloc_prefer_cached)
case $ORIG_PREF in absent|'') ORIG_PREF=""; say "RESULT: ABORT label=$LABEL the loaded module has no dialloc_prefer_cached"; exit 2 ;; esac
got=$(on "$A" "echo 0 > $P/dialloc_prefer_cached; cat $P/dialloc_prefer_cached" 20 | tail -1)
[ "$got" = 0 ] || finish ABORT "dialloc_prefer_cached on $A reads [$got], not 0" 2
b0=$(ctr dreval_affine_blessed); d0=$(ctr dreval_affine_diverted)
say "unlink_visibility_affine $LABEL: A=$A B=$B rounds=$ROUNDS nfiles=$NFILES dreval_affine_coord=$sw (B: $(on "$B" "cat $P/dreval_affine_coord" 20 | tail -1)) srcversion=$(on "$A" "cat /sys/module/mxfs/srcversion" 20 | tail -1) dialloc_prefer_cached $ORIG_PREF->0 on $A"
t_start=$(date +%s)
on "$A" "rm -rf $D; mkdir -p $D && sync && echo OK" 60 | grep -q OK || finish ABORT "could not make $D on $A" 2
bad_fd_rounds=0 bad_fd_list="" bad_rr_rounds=0 bad_rr_list="" hp=""
tot_present=0 tot_nonenoent=0 rounds_done=0 tot_stat_us=0 max_stat_us=0 post_blessed=0 post_diverted=0
for r in $(seq 1 "$ROUNDS"); do
    on "$A" "mkdir -p $D/r$r && cd $D/r$r && for i in \$(seq 1 $NFILES); do echo r$r-\$i > f\$i || exit 1; done; sync; for i in \$(seq 1 $NFILES); do stat -c '%n %i' f\$i || exit 1; done" 120 > "$EVID/r$r-a-made.txt" \
        || finish FAIL "round $r: $A could not make and stat its files" 1
    if [ "$HOLD" = 1 ]; then
        ( on "$A" "rm -f /run/uva_go_$r; python3 -c '$HOLDER' $D/r$r /run/uva_go_$r $NFILES" 360 > "$EVID/r$r-hold.txt" ) &
        hpid=$!
        # bound: ssh + python start ~5 s, then NFILES opens at no more than a cross-node metadata operation each
        # (0.4 s, drc_recycle_lap's worst) = 5 + NFILES * 0.4 s; polled every 0.25 s
        hwait=$((5 + NFILES * 2 / 5)); hstart=$(date +%s.%N | cut -c1-14)
        for t in $(seq $((hwait * 4))); do grep -q '^HELD' "$EVID/r$r-hold.txt" 2>/dev/null && break; sleep 0.25; done
        echo "CLYDE poll_start=$hstart held_seen=$(grep -q '^HELD' "$EVID/r$r-hold.txt" && date +%s.%N | cut -c1-14 || echo never) bound_s=$hwait" >> "$EVID/r$r-hold-seen.txt"
        grep -q "^HELD $NFILES " "$EVID/r$r-hold.txt" || { on "$A" "touch /run/uva_go_$r" 20 > /dev/null; wait "$hpid"; finish FAIL "round $r: $A's holder did not open its $NFILES files within ${hwait}s: $(tr '\n' ' ' < "$EVID/r$r-hold.txt") $(cat "$EVID/r$r-hold-seen.txt")" 1; }
        [ "$r" = 1 ] && say "round 1 holder: $(grep '^HELD' "$EVID/r$r-hold.txt") $(cat "$EVID/r$r-hold-seen.txt")"
        hp=$(grep -ao '^START pid=[0-9]*' "$EVID/r$r-hold.txt" | cut -d= -f2)
        [ -n "$hp" ] || { on "$A" "touch /run/uva_go_$r" 20 > /dev/null; wait "$hpid"; finish FAIL "round $r: $A's holder printed no pid: $(tr '\n' ' ' < "$EVID/r$r-hold.txt")" 1; }
    fi
    on "$B" "cd $D/r$r && ls > /dev/null && for i in \$(seq 1 $NFILES); do rm f\$i || exit 1; done; sync; echo BDONE" 120 | grep -q BDONE \
        || { [ "$HOLD" = 1 ] && on "$A" "touch /run/uva_go_$r" 20 > /dev/null; finish FAIL "round $r: $B could not unlink the files" 1; }
    pb0=$(ctr dreval_affine_blessed); pd0=$(ctr dreval_affine_diverted)
    # HOLD=1: the holder's open fds on this round's files, read on A from /proc/<holder>/fd as the first thing after B's
    # unlink returned (before the stat pass, in the same ssh call).  It must equal NFILES: a round where the holder did
    # not hold every file tests nothing about a busy dentry, and the arm is INVALID, never CLEAN.  readlink resolves the
    # open file's own dentry (d_path), not a lookup of the name, so it does not touch the revalidation under test.
    fdc="echo HELDFDS=NA;"
    [ "$HOLD" = 1 ] && fdc="echo HELDFDS=\$(for f in /proc/$hp/fd/*; do readlink \$f; done 2>/dev/null | grep -c '^$D/r$r/f[0-9]');"
    # REREAD=1 (needs HOLD=1): after the fd count and before the stat pass, A re-reads each held file's inode through the
    # holder's open file (stat -L of /proc/<holder>/fd/N: a getattr on the open file's own inode, as fstat, with no
    # lookup of the name), and counts the ones whose nlink is now 0.  uva4 (HOLD=1 only) came back VACUOUS in all four
    # arms: B's EX on each file left A's cached inode flagged stale, and mxfs_drevalidate's stale-flag exit (ahead of the
    # affine exit) dropped every dentry.  In lapq_bul2 c2/f2, the stale case, A fstat()ed its fd first (NLINK 0) and
    # then found the name: the re-read is what clears the flag and leaves the dentry to the affine exit.  A round where
    # NLINK0 != NFILES did not re-read an unlinked inode for every name and makes the arm INVALID.
    rrc="echo REREAD=NA NLINK0=NA;"
    [ "$HOLD" = 1 ] && [ "$REREAD" = 1 ] && rrc="k=0; z=0; for f in /proc/$hp/fd/*; do case \$(readlink \$f 2>/dev/null) in $D/r$r/f[0-9]*) k=\$((k + 1)); [ \"\$(stat -L -c %h \$f 2>/dev/null)\" = 0 ] && z=\$((z + 1)) ;; esac; done; echo REREAD=\$k NLINK0=\$z;"
    # each stat timed on A (the fix puts a coordinated validation on a path that was free): the round's sum and max in us.
    # A failed stat counts as absent only when it is ENOENT: EIO or ESTALE on a name the peer unlinked is not a clean
    # result, and counting it as absent would read a fault as CLEAN (nonenoent; any makes the arm FAIL).  The stderr
    # capture adds one subshell per stat to the timing, the same in every arm.
    res=$(on "$A" "$fdc $rrc cd $D/r$r && n=0; x=0; names=''; errs=''; sum=0; max=0; for i in \$(seq 1 $NFILES); do t0=\$(date +%s%6N); if e=\$(LC_ALL=C stat f\$i 2>&1 >/dev/null); then n=\$((n + 1)); [ \${#names} -lt 160 ] && names=\"\$names f\$i\"; else case \$e in *'No such file or directory'*) ;; *) x=\$((x + 1)); [ \${#errs} -lt 160 ] && errs=\"\$errs f\$i:\${e##*: }\" ;; esac; fi; dt=\$(( \$(date +%s%6N) - t0 )); sum=\$((sum + dt)); [ \$dt -gt \$max ] && max=\$dt; done; echo PRESENT=\$n NONENOENT=\$x stat_us_sum=\$sum stat_us_max=\$max names=[\$names] errs=[\$errs]" 120 | grep -aE 'PRESENT=|HELDFDS=|REREAD=')
    hf=$(grep -ao 'HELDFDS=[0-9NA]*' <<<"$res" | cut -d= -f2)
    rr=$(grep -ao 'REREAD=[0-9NA]*' <<<"$res" | cut -d= -f2); nz=$(grep -ao 'NLINK0=[0-9NA]*' <<<"$res" | cut -d= -f2)
    res=$(grep -a 'PRESENT=' <<<"$res")
    if [ "$HOLD" = 1 ]; then
        [ "$hf" = "$NFILES" ] || { bad_fd_rounds=$((bad_fd_rounds + 1)); bad_fd_list="$bad_fd_list r$r:${hf:-none}"; }
    fi
    if [ "$REREAD" = 1 ]; then
        [ "$nz" = "$NFILES" ] || { bad_rr_rounds=$((bad_rr_rounds + 1)); bad_rr_list="$bad_rr_list r$r:${rr:-none}/${nz:-none}"; }
    fi
    pb1=$(ctr dreval_affine_blessed); pd1=$(ctr dreval_affine_diverted)
    rpb=$(( ${pb1:-0} - ${pb0:-0} )); rpd=$(( ${pd1:-0} - ${pd0:-0} ))
    post_blessed=$((post_blessed + rpb)); post_diverted=$((post_diverted + rpd))
    if [ "$HOLD" = 1 ]; then
        on "$A" "touch /run/uva_go_$r" 20 > /dev/null; wait "$hpid"
        grep -q '^CLOSED' "$EVID/r$r-hold.txt" || say "round $r: WARNING the holder did not report CLOSED: $(tr '\n' ' ' < "$EVID/r$r-hold.txt")"
        on "$A" "rm -f /run/uva_go_$r" 20 > /dev/null
    fi
    su=$(grep -ao 'stat_us_sum=[0-9]*' <<<"$res" | cut -d= -f2); sm=$(grep -ao 'stat_us_max=[0-9]*' <<<"$res" | cut -d= -f2)
    tot_stat_us=$((tot_stat_us + ${su:-0})); [ "${sm:-0}" -gt "$max_stat_us" ] && max_stat_us=${sm:-0}
    pn=$(grep -ao 'PRESENT=[0-9]*' <<<"$res" | cut -d= -f2)
    [ -n "$pn" ] || finish FAIL "round $r: $A's stat pass returned nothing" 1
    nx=$(grep -ao 'NONENOENT=[0-9]*' <<<"$res" | cut -d= -f2)
    [ -n "$nx" ] || finish FAIL "round $r: $A's stat pass printed no NONENOENT count" 1
    tot_present=$((tot_present + pn)); tot_nonenoent=$((tot_nonenoent + nx)); rounds_done=$r
    say "round $r present_after_unlink=$pn/$NFILES held_fds_at_unlink=${hf:-none} reread=${rr:-none} nlink0=${nz:-none} post_blessed=$rpb post_diverted=$rpd ${res#*PRESENT=$pn } inos=[$(awk '{print $2}' "$EVID/r$r-a-made.txt" | head -4 | tr '\n' ' ')...]"
done
b1=$(ctr dreval_affine_blessed); d1=$(ctr dreval_affine_diverted)
blessed=$(( ${b1:-0} - ${b0:-0} )); diverted=$(( ${d1:-0} - ${d0:-0} ))
since=$((t_start - 2)); faults=0
for h in "$A" "$B"; do
    on "$h" "journalctl -k --since @$since --no-pager -o short-unix" 60 > "$EVID/kmsg-$h.txt"
    n=$(grep -a -c -E 'BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory' "$EVID/kmsg-$h.txt")
    say "KERNEL $h faults=$n"
    faults=$((faults + n))
done
nst=$((rounds_done * NFILES)); avg=0; [ "$nst" -gt 0 ] && avg=$((tot_stat_us / nst))
m="rounds=$rounds_done/$ROUNDS hold=$HOLD present_after_unlink=$tot_present of $nst post_blessed=$post_blessed post_diverted=$post_diverted affine_blessed=$blessed affine_diverted=$diverted switch=$sw stat_us_avg=$avg stat_us_max=$max_stat_us faults=$faults nonenoent=$tot_nonenoent held_fd_bad_rounds=$bad_fd_rounds reread=$REREAD reread_bad_rounds=$bad_rr_rounds"
[ "$faults" -gt 0 ] && finish FAIL "$m" 1
[ "$tot_nonenoent" -gt 0 ] && finish FAIL "$m (a post-unlink stat failed with an error other than ENOENT)" 1
# a round whose holder did not hold all NFILES files at B's unlink did not test a busy dentry: INVALID, whatever it saw
[ "$bad_fd_rounds" -gt 0 ] && finish INVALID "$m (holder fds at unlink != $NFILES:$bad_fd_list)" 4
# REREAD=1: a round whose re-read did not see nlink 0 on every held file did not stage the bul2 sequence
[ "$bad_rr_rounds" -gt 0 ] && finish INVALID "$m (re-read nlink 0 != $NFILES, reread/nlink0:$bad_rr_list)" 4
[ "$tot_present" -gt 0 ] && finish REPRODUCED "$m" 0
# exposure is the post-unlink stat pass's own: a blessing in the pass before the unlink proves nothing about it
if [ "$post_blessed" -gt 0 ] || [ "$post_diverted" -gt 0 ]; then finish CLEAN "$m" 0; fi
finish VACUOUS "$m (no post-unlink stat reached the affine exit)" 3
