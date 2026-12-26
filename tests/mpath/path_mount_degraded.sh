#!/bin/bash
# tests/mpath/path_mount_degraded.sh — F8 of docs/mpath-verification.md: a
# node joins the cluster with one path down, gets the other path registered
# and back in service when it returns, still has both paths at its next mount,
# and leaves with a path down.
#
# A reservation key is registered per path.  A path that holds no registration
# after the mount is registered by the late-path fill (P-PR-PATH-FILLED) under
# its guards: the REGISTER is issued only if it ends before the earliest time
# a peer may fence the node, the path is held to that REGISTER, and a path
# whose REGISTER has no known outcome is quarantined (P-PR-PATH-QUARANTINED),
# since a REGISTER that executes after a peer's fence puts the fenced key back
# on its nexus.  A path that is down at unmount cannot be unregistered then;
# this row walks both.
#
#   1. the victim (last node) unmounts with both paths up; the others keep
#      running the load throughout
#   2. its path a is taken down and, once multipathd has failed it, the victim
#      mounts: it must join on path b alone
#   3. the victim runs the load; path a is restored: the victim must register
#      it (P-PR-PATH-FILLED), quarantine nothing and take nothing offline, and
#      multipathd must put it back in service
#   4. the victim stops its load and unmounts: its key leaves both paths
#   5. the victim mounts on two paths: every node is registered on both
#   6. path b is taken down and the victim unmounts with it down; b is
#      restored, and the target must hold no registration of the victim
#   7. the victim mounts again on two paths, and the cluster is whole
#
# What a PASS claims: every mount and unmount returned 0 inside its bound; the
# returning path was registered once, nothing was quarantined or taken
# offline, and the victim ran on two usable paths again while mounted; the
# victim's load returned no error; the other nodes' load returned no error for
# the whole row; no node shut down, withdrew or was declared dead (the
# victim's own orderly departures aside); after each unmount the target holds
# exactly the other nodes' registrations, and after each two-path mount and
# after the fill every node's on both paths; every acknowledged file reads back
# with its checksum from another node.
#
# pr_fill_register=0 (the module's same-build control) takes the returning
# path offline instead; stage 3 then fails on P-PR-PATH-FILLED not seen.
#
# derived time budget: warm-up 20 s + unmount <= 10 s + path failure 20 s +
# mount <= 30 s + load 20 s + path a back and registered <= 60 s + back in
# service <= 10 s (multipathd checks every 2 s, tools/mpath_settings.sh) +
# unmount <= 10 s + mount <= 30 s + path failure 20 s + unmount <= 10 s +
# reinstatement <= 20 s + mount <= 30 s + stop, verify and audit ~10 s per
# node: about 310 s at 2 nodes.
set -u
ROW=path_mount_degraded
. "$(dirname "$0")/lib.sh"
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
main() {
[ "$N" -ge 2 ] || { why="needs 2 nodes, got $N"; finish FAIL "nodes=$N"; exit 1; }
PF_LEAVES=1
OTHERS=$(for n in $NODES; do [ "$n" = "$V" ] || printf '%s ' "$n"; done)
LOAD_NODES=$OTHERS
pf_start_gate
pf_load_start

um() {  # <tag>: the victim's unmount, bounded
    measure "$V" 70 "$OUT/umount_$1.txt" '^UMOUNT_RC=[0-9]+ ms=[0-9]+ mounted=[01]$' "the victim's unmount ($1)" \
        "s=\$(date +%s%3N); timeout 60 umount $MNT; rc=\$?; e=\$(date +%s%3N); grep -q ' $MNT mxfs ' /proc/mounts && m=1 || m=0; echo UMOUNT_RC=\$rc ms=\$((e-s)) mounted=\$m"
    echo "  INFO $1: $(grep -a '^UMOUNT_RC=' "$OUT/umount_$1.txt" | head -1)"
    ck "$1: $V unmounted (rc 0, no mount left)" "$(grep -a '^UMOUNT_RC=' "$OUT/umount_$1.txt" | head -1 | sed 's/ ms=[0-9]*//')" "UMOUNT_RC=0 mounted=0"
}
mo() {  # <tag>: the victim's mount, bounded
    measure "$V" 70 "$OUT/mount_$1.txt" '^MOUNT_RC=[0-9]+ ms=[0-9]+ mounted=[01]$' "the victim's mount ($1)" \
        "s=\$(date +%s%3N); timeout 60 mount -t mxfs $MOPT $DEV $MNT; rc=\$?; e=\$(date +%s%3N); grep -q ' $MNT mxfs ' /proc/mounts && m=1 || m=0; echo MOUNT_RC=\$rc ms=\$((e-s)) mounted=\$m"
    echo "  INFO $1: $(grep -a '^MOUNT_RC=' "$OUT/mount_$1.txt" | head -1)"
    ck "$1: $V mounted (rc 0)" "$(grep -a '^MOUNT_RC=' "$OUT/mount_$1.txt" | head -1 | sed 's/ ms=[0-9]*//')" "MOUNT_RC=0 mounted=1"
}
wait_failed() {  # <tag>: until the victim sees 1 usable path, bound 40 s
    local s=$SECONDS u
    while [ $((SECONDS - s)) -lt 40 ]; do
        state "$V" "$1"; u=$(usable "$OUT/state_${V}_$1.txt")
        [ "${u:-2}" = 1 ] && { echo $((SECONDS - s)); return 0; }
        sleep 2
    done
    echo 999
}
klog() {  # <pattern> -> the victim's kernel-log lines since the row's mark that match
    rs 20 "$V" "sed -n '/$PFMARK/,\$p' $KFILE 2>/dev/null | grep -a '$1' | cut -c1-400"
}
wait_klog() {  # <pattern> <bound_s> -> seconds until the victim logged it, or 999
    local s=$SECONDS
    while [ $((SECONDS - s)) -lt "$2" ]; do
        [ -n "$(klog "$1")" ] && { echo $((SECONDS - s)); return 0; }
        sleep 2
    done
    echo 999
}

# 1. leave on two paths
um leave_two_paths
[ "$fails" = 0 ] || { finish FAIL "stage=first-unmount"; exit 1; }
keys left1
ck "after the unmount the target holds only the other nodes' registrations ($(( 2 * (N - 1) )))" "$(grep -c . "$OUT/keys_left1.txt")" "$(( 2 * (N - 1) ))"

# 2. join on one path
link "$V" a down
fa=$(wait_failed a_failed)
cklt "multipathd failed the victim's path a, seconds" "$fa" 41
mo join_one_path
[ "$fails" = 0 ] || { link "$V" a up; finish FAIL "stage=degraded-mount"; exit 1; }
keys joined1
ck "the victim mounted on path b alone: one registration of its own ($(( 2 * N - 1 )))" "$(grep -c . "$OUT/keys_joined1.txt")" "$(( 2 * N - 1 ))"

# 3. the path that was down at mount returns, under load: the fill registers it
pf_load_start "$V"
T0=$(now_ms)
link "$V" a up
ta=$(wait_klog 'P-PR-PATH-FILLED' 61)
cklt "the victim registered the returning path (P-PR-PATH-FILLED), seconds" "$ta" 61
ra=$(wait_usable "$V" a_back)
cklt "multipathd put path a back in service after the fill, seconds" "$ra" 61
state "$V" late_filled
T1=$(now_ms)
keys joined2
ck "the returning path holds the victim's registration ($(( 2 * N )) registrations)" "$(grep -c . "$OUT/keys_joined2.txt")" "$(( 2 * N ))"
ck "the fill registered the returning path once (one P-PR-PATH-FILLED)" "$(klog 'P-PR-PATH-FILLED' | grep -c .)" 1
ck "the victim took no late path offline (no P-PR-PATH-LATE-OFFLINE)" "$(klog 'P-PR-PATH-LATE-OFFLINE' | grep -c .)" 0
ck "the victim quarantined no path (no P-PR-PATH-QUARANTINED)" "$(klog 'P-PR-PATH-QUARANTINED' | grep -c .)" 0
ck "the victim runs on two usable paths" "$(usable "$OUT/state_${V}_late_filled.txt")" 2
pf_window late "$T0" "$T1" "$V"

# 4. leave on both paths: the unmount retires the key from both
pf_load_stop "$V"
um leave_after_fill
keys left_late
ck "after the unmount the target holds only the other nodes' registrations ($(( 2 * (N - 1) )))" "$(grep -c . "$OUT/keys_left_late.txt")" "$(( 2 * (N - 1) ))"

# 5. both paths again at the next mount
mo join_two_paths
keys joined3
ck "the next mount registered the victim on both paths ($(( 2 * N )))" "$(grep -c . "$OUT/keys_joined3.txt")" "$(( 2 * N ))"

# 6. leave with b down
link "$V" b down
fb=$(wait_failed b_failed)
cklt "multipathd failed the victim's path b, seconds" "$fb" 41
um leave_one_path
link "$V" b up
rb=$(wait_usable "$V" b_back)
cklt "multipathd reinstated path b, seconds" "$rb" 61
keys left2
ck "no registration of the victim is left on either path after it unmounted with one down ($(( 2 * (N - 1) )))" "$(grep -c . "$OUT/keys_left2.txt")" "$(( 2 * (N - 1) ))"

# 7. whole again
mo rejoin_two_paths
keys rejoined
ck "every node is registered on both paths at the end ($(( 2 * N )))" "$(grep -c . "$OUT/keys_rejoined.txt")" "$(( 2 * N ))"

pf_load_stop
PF_VERIFY_ON=$V pf_verify
PF_VERIFY_ON=$W pf_verify "$V"
PF_NO_KEYCMP=1 pf_health
pf_done "victim=$V mount_one_path_ms=$(sed -n 's/.* ms=\([0-9]*\).*/\1/p' "$OUT/mount_join_one_path.txt" | head -1) late_filled_s=$ta late_stall_ms=$(stall_of late "$V") reinstate_a_s=$ra reinstate_b_s=$rb"
}
main 2>&1 | tee "$OUT/row.log"
exit "${PIPESTATUS[0]}"
