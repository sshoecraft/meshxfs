#!/bin/bash
# drc_guest_root_forensics.sh — read-only recovery of dir_reuse_coherency's own
# failure snapshots from the lab guests' root disks.
#
# WHY.  The guests' root disks persist across runs (test1's /root holds files
# from March), and the dir_reuse_coherency.sh that ran on 2026-09-04 wrote its
# failure evidence there, not into run.sh's artifact: on a failed round the
# failing rank kept /root/drc_failverify_r<round>_rank<R>.dmesg (its kernel ring
# at the failure), appended /root/drc_failrounds.txt, and on a readdir shortfall
# /root/drc_fail_r*.dmesg and /root/drc_blkdump_r*_rank*/.  run.sh never pulled
# those, and the guests' journals have rotated past September, so the guest's
# own /root is the only place they can still be.
#
# WHAT IT DOES.  Takes the named VMs from the pool (tests/lib/vmpool.sh), starts
# the ones that are off, and for each lists every /root/drc_* entry with its
# mtime and copies every one whose mtime falls inside [SINCE, UNTIL) into
# OUT/<vm>/.  It reads only: nothing on a guest is written, moved or deleted, no
# module is loaded, nothing is mounted.  On exit the take is released and
# tools/vm_pool.sh release shuts off the VMs nobody else holds.
#
# Usage: tests/drc_guest_root_forensics.sh <out_dir> <since> <until> <vm>...
#   e.g. tests/drc_guest_root_forensics.sh /mxfs/evidence/drc0904_guest \
#          "2026-09-04 12:00" "2026-09-04 13:00" test8 test9 test10
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
OUT=${1:?out dir}; SINCE=${2:?since}; UNTIL=${3:?until}; shift 3
[ "$#" -gt 0 ] || { echo "usage: $0 <out_dir> <since> <until> <vm>..." >&2; exit 2; }
VMPOOL_VIRSH="sudo virsh -c qemu:///system"
. "$REPO/tests/lib/vmpool.sh"
mkdir -p "$OUT" || exit 2
from=$(IFS=,; echo "$*")
# A boot is ~60 s and a listing a few seconds; the wait covers another run's
# small take ending, not a queue.
if ! vmpool_take "drc_guest_root_forensics" "$#" --from "$from" --wait 900; then
    echo "drc_guest_root_forensics: could not take $from" >&2; exit 3
fi
( setsid tools/vm_pool.sh release --after $$ --grace 60 "${VMPOOL_NODES[@]}" </dev/null >/dev/null 2>&1 & )
timeout 300 scripts/lab_power.sh up "${VMPOOL_NODES[@]}" || { echo "drc_guest_root_forensics: power up failed rc=$?" >&2; exit 4; }
rc=0
for vm in "${VMPOOL_NODES[@]}"; do
    d="$OUT/$vm"; mkdir -p "$d"
    timeout 60 tools/mxfs_sshpass.sh "$vm" \
        "ls -la --time-style=full-iso -d /root/drc_* 2>/dev/null | sort -k6,7" \
        > "$d/root_drc_listing.txt" 2>"$d/listing.err"
    echo "$vm listing rc=$? entries=$(grep -c . "$d/root_drc_listing.txt")"
    timeout 60 tools/mxfs_sshpass.sh "$vm" \
        "find /root -maxdepth 2 -path '/root/drc_*' -newermt '$SINCE' ! -newermt '$UNTIL' -printf '%TY-%Tm-%Td %TT %s %p\n' 2>/dev/null | sort" \
        > "$d/in_window.txt" 2>"$d/window.err"
    echo "$vm in_window rc=$? files=$(grep -c . "$d/in_window.txt")"
    while read -r _day _time _size path; do
        [ -n "$path" ] || continue
        case "$path" in */) continue ;; esac
        dest="$d/$(echo "${path#/root/}" | tr / _)"
        timeout 120 tools/mxfs_sshpass.sh "$vm" "test -f '$path' && cat '$path'" > "$dest" 2>/dev/null
        r=$?; echo "$vm copy $path size=$_size got=$(stat -c %s "$dest") rc=$r"
        [ "$r" = 0 ] || rc=5
    done < "$d/in_window.txt"
    # drc_failrounds.txt is appended by every failing round of every run: keep
    # it whole whatever its mtime, so a 09-04 line under later appends is seen.
    timeout 60 tools/mxfs_sshpass.sh "$vm" "cat /root/drc_failrounds.txt 2>/dev/null" > "$d/drc_failrounds.txt" 2>/dev/null
    echo "$vm drc_failrounds lines=$(grep -c . "$d/drc_failrounds.txt")"
done
exit "$rc"
