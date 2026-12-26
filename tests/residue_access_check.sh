#!/bin/bash
# residue_access_check.sh — what does a holder record that a CLEAN unmount of
# every node left on the TCP authority ledger do to a later request for the
# resource it names?
#
# D-2TCP-CLEAN-UNMOUNT-LEAVES-A-SHARED-HOLDER-AND-AG-LOCK-RECORDS-ON-THE-LEDGER:
# after two nodes unmount cleanly one after the other while the second still
# holds thousands of PR grants, ~1,500 records stay on the ledger, nearly all a
# SHARED bit on one slot, on pages the first departer left PREPARED (lapq_hlk2).
# tests/pool_volume_check.sh counts them (its census) and REMOUNT=1 mounts every
# node again; nothing there asks for the resources they name.  This does, on
# the mounted pool, right after that remount:
#
#   1  census   the live ledger's holder records, read on the first node
#               (tests/residue_access_node.py census, tools/tauth_page_auth.py)
#   2  map      one walk of the volume on the first node, for the path of every
#               inode an inode record names (the map is kept on the volume, so
#               every node reads the same one)
#   3  sweep    each node in turn takes an EXCLUSIVE inode lock on every mapped
#               inode (a stat, then a utime: a setattr), each operation timed
#               alone, then creates one directory and one fsynced file per
#               allocation group the AG records name, so each AG lock is asked
#               for exclusively too
#   4  log      every node's kernel log from the mark: what the imports of those
#               records did and whether any request timed out or was refused
#
# The next line of the queue, REMOUNT=1 tests/pool_volume_check.sh again,
# unmounts cleanly and counts again: a record of the first census still there
# outlived a request for its own resource.
#
# Verdict: FAIL on an operation over 30 s (the release policy's stall bar for a
# file operation), an operation error other than ENOENT (rm was killed mid-tree,
# so a mapped file can be gone), a lock timeout or a refused lock (the
# deadlock-avoidance codes -35 and -11 are counted, not judged), a holder
# imported with an unknown owner, a hung task, a shutdown, a double grant or a
# ledger anomaly.  The import counts are reported, not judged.  ABORT when
# nothing was there to measure: census records 0, or no inode record mapped.
#
# Bound (derived, 2 nodes): followers 2 x 30 + census 60 (tauth_page_auth.py's
# own 40 s on these LUNs, 50 s cap on the node, ssh) + map 600 (one walk of
# what is left of two linux-6.8 trees, ~100,000 entries; the tree-walk lap's
# walk of 45,000 entries ran past its 90 s bound, so this is the one step
# graded as pace only, never as a stall) + 2 sweeps x 300 (each operation is
# judged on its own 30 s bar; ~1,500 inodes x 2 operations plus <= 128 AG
# creates) + logs 2 x 30 + follower stops 2 x 20 = 1420 s.
#
# DEATH=1: the last pool node is destroyed (virsh destroy) right after the map,
# while the records are still there; the survivors' recovery must complete
# within 120 s (P163-RECOVERY-COMPLETE in the followed log); only the survivors
# sweep; then they unmount and the platter is counted cold
# (census_after_death.txt), and the victim is powered up again for the next
# lap's prep.  Bound: the above less one sweep (300) plus recovery 120 +
# unmount 75 + census 50 + power-up 120 = 1485 s.
#
# Usage (a '#@pool' lap-queue line, after REMOUNT=1 tests/pool_volume_check.sh):
#        [DEATH=1] tests/residue_access_check.sh <label>
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_residue_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -ge 1 ] && [ -n "${NODES[0]}" ] || { echo "RESULT: ABORT label=$LABEL the pool handed no node ($MXFS_POOL_NODES)"; exit 2; }
A=${NODES[0]}
MARK="RESIDUE-$LABEL-$$"
KF=/root/residue.$LABEL.$$.kmsg
NODEPY=/src/mxfs/tests/residue_access_node.py
CENSUS=$MNT/residue_census.$LABEL
MAP=$MNT/residue_map.$LABEL
RETRIED='rc=-\(35\|11\)\b'
echo "RESIDUE start $(date -u +%FT%TZ) label=$LABEL pool=$MXFS_POOL_NODES out=$OUT"
failed=""

for n in "${NODES[@]}"; do
    kmsg_follow_start "$n" "$MARK" "$KF"
done

# the device and the module on the first node (every node mounts the same LUN)
measure "$A" 20 "$OUT/before_$A.txt" '^MOUNTS=[0-9]+$' "the mount table on $A" \
    "echo SRCVERSION=\$(cat /sys/module/mxfs/srcversion 2>/dev/null); awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts; echo MOUNTS=\$(awk '\$2==\"$MNT\" && \$3==\"mxfs\"' /proc/mounts | wc -l)"
m=$(grep -a '^MOUNTS=' "$OUT/before_$A.txt" | tail -1); m=${m#MOUNTS=}
[ "$m" = 1 ] || { echo "RESULT: ABORT label=$LABEL $A has $m mxfs mount(s) on $MNT: the step before this did not leave the volume mounted evidence=$OUT"; exit 2; }
DEV=$(grep -a '^DEV=' "$OUT/before_$A.txt" | head -1); DEV=${DEV#DEV=}
case "$DEV" in /dev/*) ;; *) echo "RESULT: ABORT label=$LABEL no device under $MNT on $A ('$DEV') evidence=$OUT"; exit 2 ;; esac
echo "  $A: dev=$DEV $(grep -a '^SRCVERSION=' "$OUT/before_$A.txt")"

# 1 census
measure "$A" 60 "$OUT/census.txt" '^NODE-DONE census$' "the live ledger census on $A" \
    "python3 $NODEPY census $DEV $CENSUS"
echo "  $(grep -a '^CENSUS ' "$OUT/census.txt")"
measure "$A" 30 "$OUT/census_records.txt" '^HOLDERS records=' "the census records from $A" "cat $CENSUS"
c1=$(grep -a '^CENSUS ' "$OUT/census.txt" | sed -n 's/.* type1=\([0-9]*\) .*/\1/p')
[ "${c1:-0}" -gt 0 ] || { echo "RESULT: ABORT label=$LABEL the census found no inode holder record: nothing here to ask for evidence=$OUT"; exit 2; }

# 2 map
measure "$A" 600 "$OUT/map.txt" '^NODE-DONE map$' "the inode map walk on $A" \
    "python3 $NODEPY map $MNT $CENSUS $MAP"
echo "  $(grep -a '^MAP ' "$OUT/map.txt")"
found=$(grep -a '^MAP ' "$OUT/map.txt" | sed -n 's/.* found=\([0-9]*\) .*/\1/p')
[ "${found:-0}" -gt 0 ] || { echo "RESULT: ABORT label=$LABEL no inode a record names was found on the volume: nothing to ask for evidence=$OUT"; exit 2; }

# DEATH=1: the last pool node is destroyed now, while the records are still on the platter,
# and the survivors' recovery (fence, replay, purge) has to complete before they are asked
# for anything: does a death's recovery act on records a clean departure left?
SWEEPERS=("${NODES[@]}")
if [ "${DEATH:-0}" = 1 ]; then
    [ "${#NODES[@]}" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL DEATH=1 needs two nodes evidence=$OUT"; exit 2; }
    V=${NODES[${#NODES[@]}-1]}
    SWEEPERS=("${NODES[@]:0:${#NODES[@]}-1}")
    tk=$(date +%s)
    virsh -c qemu:///system destroy "$V" > "$OUT/destroy_$V.txt" 2>&1 || { echo "RESULT: ABORT label=$LABEL virsh destroy $V failed: $(head -2 "$OUT/destroy_$V.txt" | tr '\n' ' ') evidence=$OUT"; exit 2; }
    echo "  DEATH: $V destroyed at $(date -u +%T)"
    # the survivor's followed kernel log, polled for its recovery's completion: 120 s is the
    # death window (12-35 s on this rig) plus the fence, the replay and the purge
    rec=timeout
    while [ $(( $(date +%s) - tk )) -lt 120 ]; do
        c=$(rs 15 "$A" "grep -ac 'P163-RECOVERY-COMPLETE' $KF" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && { rec=$(( $(date +%s) - tk )); break; }
        sleep 2
    done
    echo "  DEATH: recovery on $A: ${rec} s"
    [ "$rec" != timeout ] || failed="$failed $A's recovery of $V did not complete inside 120 s;"
fi

# 3 sweep, each node in turn
for n in "${SWEEPERS[@]}"; do
    measure "$n" 300 "$OUT/sweep_$n.txt" '^NODE-DONE sweep$' "the exclusive sweep on $n" \
        "python3 $NODEPY sweep $MAP $CENSUS $MNT $LABEL.$n"
    s=$(grep -a '^SWEEP ' "$OUT/sweep_$n.txt"); g=$(grep -a '^AGOPS ' "$OUT/sweep_$n.txt")
    echo "  $n: $s"
    echo "  $n: $g"
    grep -a '^SWEEP-SLOW ' "$OUT/sweep_$n.txt" | head -3 | sed "s/^/  $n: /"
    o30=$(echo "$s" | sed -n 's/.* over_30s=\([0-9]*\) .*/\1/p'); er=$(echo "$s" | sed -n 's/.* errors=\([0-9]*\) .*/\1/p')
    ao30=$(echo "$g" | sed -n 's/.* over_30s=\([0-9]*\) .*/\1/p'); aer=$(echo "$g" | sed -n 's/.* errors=\([0-9]*\) .*/\1/p')
    [ "${o30:-x}" = 0 ] || failed="$failed $n: $o30 inode operation(s) over 30 s;"
    [ "${er:-x}" = 0 ] || failed="$failed $n: $er inode operation error(s) ($(grep -a '^SWEEP-ERR ' "$OUT/sweep_$n.txt" | head -2 | tr '\n' ' ' | cut -c1-160));"
    [ "${ao30:-x}" = 0 ] || failed="$failed $n: $ao30 AG create(s) over 30 s;"
    [ "${aer:-x}" = 0 ] || failed="$failed $n: $aer AG create error(s);"
done

# 4 log
for n in "${SWEEPERS[@]}"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF"
    rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null
    f=$OUT/kmsg_$n.txt
    for p in 'P-TAUTH-IMPORT-RESIDUE' 'P-TAUTH-IMPORT-ACTIVE' 'P-TAUTH-IMPORT-TENANT ' 'P-TAUTH-IMPORT-RESOLVED-ONTICK ' \
             'P-TAUTH-IMPORT-RESOLVED-ONREQUEST ' 'P-BAST-ANSWER-UNHELD ' 'P-BAST-PARKED ' 'P-TAUTH-SETTLED-RETIRE ' \
             'P-ACQ-ATTEMPT-SLOW' 'P-TAUTH-COMMIT-STALE-IMAGE'; do
        count_file_into v "$f" "$p"; printf '  %s %s=%s\n' "$n" "${p% }" "$v"
    done
    count_file_into unk "$f" 'P-TAUTH-IMPORT-ACTIVE .*owner=4294967295 '
    count_file_into lkr "$f" 'P-LKTIMEOUT-REMOTE'
    count_file_into lkh "$f" 'P-LKTIMEOUT-HOLDER'
    count_file_into lrf "$f" 'lock request failed after'
    count_file_into ilf "$f" 'DLM inode lock failed'
    count_file_into ilr "$f" "DLM inode lock failed.*$RETRIED"
    count_file_into hung "$f" 'blocked for more than'
    count_file_into shut "$f" 'hutting down filesystem'
    count_file_into dbl "$f" 'MX-DOUBLEGRANT'
    count_file_into anom "$f" 'P-TAUTH-RELEASE-STUCK\|P-TAUTH-LOCAL-RELEASE-FAIL\|P-TAUTH-FAILSTOP\|P-TAUTH-GHOST'
    count_file_into fault "$f" 'BUG:\|Oops\|Corruption'
    echo "  $n judged: unknown_owner_imports=$unk lktimeout_remote=$lkr lktimeout_holder=$lkh lock_failed_after=$lrf inode_lock_failed=$ilf (retried $ilr) hung=$hung shutdown=$shut double_grant=$dbl anomaly=$anom fault=$fault"
    [ "$unk" = 0 ] || failed="$failed $n imported $unk holder(s) with an unknown owner;"
    [ "$lkr" = 0 ] && [ "$lkh" = 0 ] && [ "$lrf" = 0 ] || failed="$failed $n lock timeouts: remote=$lkr holder=$lkh failed_after=$lrf;"
    [ "$((ilf - ilr))" = 0 ] || failed="$failed $n $((ilf - ilr)) inode lock request(s) refused;"
    [ "$hung" = 0 ] && [ "$shut" = 0 ] && [ "$fault" = 0 ] || failed="$failed $n hung=$hung shutdown=$shut fault=$fault;"
    [ "$dbl" = 0 ] && [ "$anom" = 0 ] || failed="$failed $n double_grant=$dbl ledger_anomaly=$anom;"
    count_file_into purge "$f" 'P-DEPART-PURGE\|P-TAUTH-PURGE'
    count_file_into rcomp "$f" 'P163-RECOVERY-COMPLETE'
    echo "  $n recovery: purge_lines=$purge recovery_complete=$rcomp $(grep -a 'P-TAUTH-PURGE\|P-DEPART-PURGE' "$f" | tail -1 | cut -c1-200)"
done

# DEATH=1: the survivors unmount and the platter is counted again, then the victim powers up
if [ "${DEATH:-0}" = 1 ]; then
    for n in "${SWEEPERS[@]}"; do
        measure "$n" 75 "$OUT/umount_$n.txt" '^UMOUNT rc=' "the unmount on $n" \
            "s=\$(date +%s%N); timeout 60 umount $MNT; rc=\$?; echo UMOUNT rc=\$rc ms=\$(( (\$(date +%s%N) - s) / 1000000 )) mounted_after=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
        echo "  $n: $(grep -a '^UMOUNT rc=' "$OUT/umount_$n.txt")"
        grep -aq '^UMOUNT rc=0 .* mounted_after=0$' "$OUT/umount_$n.txt" || failed="$failed the survivor $n did not unmount cleanly;"
    done
    measure "$A" 50 "$OUT/census_after_death.txt" '^HOLDERS records=[0-9]+ ' "the cold census on $A after the death" \
        "timeout 40 python3 /src/mxfs/tools/tauth_page_auth.py $DEV --holders --limit 200"
    echo "  census after the death, the recovery, the sweep and the survivor's unmount: $(grep -a '^HOLDERS records=' "$OUT/census_after_death.txt")"
    scripts/lab_power.sh up "$V" > "$OUT/power_up_$V.txt" 2>&1; echo "  $V power up rc=$? ($(tail -1 "$OUT/power_up_$V.txt" | cut -c1-120))"
fi

if [ -n "$failed" ]; then
    echo "RESULT: FAIL label=$LABEL census_type1=$c1 mapped=$found:$failed evidence=$OUT"
    exit 1
fi
echo "RESULT: PASS label=$LABEL census_type1=$c1 mapped=$found every exclusive request on a named resource answered inside 30 s, no timeout, refusal or unknown owner evidence=$OUT"
exit 0
