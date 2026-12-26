#!/bin/bash
# tools/vm_lost_capture.sh <domain> <evidence-dir>
#
# Keep what a libvirt guest that stopped answering still holds, from the host side, before anything
# resets it: a guest whose kernel panicked or hung (or that lost its network) says nothing over ssh,
# and on the physical DRBD pair such a loss left no record at all
# (D-PHYSICAL-PAIR-HOST-LOST-SECONDS-INTO-A-CLEAN-MXFS-UNMOUNT).  Read-only towards the guest: it is
# not paused, reset or destroyed here.
#
# Writes into <evidence-dir>/lost_<domain>_<utc>/:
#   domstate.txt     virsh domstate --reason, dominfo
#   cpus.txt         QEMU 'info cpus' (each vCPU's thread and whether it is halted)
#   registers.txt    QEMU 'info registers -a' (every vCPU's RIP/RSP/CR3: a kernel hung in a loop or
#                    parked in a panic shows where; symbolize against the guest kernel's System.map)
#   screen.ppm       virsh screenshot (the guest's console: a panic or oops printed to it is here)
#   memory.elf       virsh dump --memory-only --format=elf, when MEMDUMP=1 (the default): the guest's
#                    whole memory, its kernel log buffer included, for crash(8) or a dmesg extractor;
#                    as large as the guest's RAM
# and prints one VM_LOST_CAPTURE line naming what it got.
# Bounds: each virsh call 30 s; the memory dump MEMDUMP_S (default 300 s: 8 GiB at the host disk's
# ~400 MB/s is ~20 s, the bound is a hang).
set -u
DOM=${1:-}
EVD=${2:-}
[ -n "$DOM" ] && [ -n "$EVD" ] || { echo "VM_LOST_CAPTURE_FAIL usage: $0 <domain> <evidence-dir>"; exit 2; }
V="virsh -c qemu:///system"
out="$EVD/lost_${DOM}_$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$out" || { echo "VM_LOST_CAPTURE_FAIL cannot make $out"; exit 2; }
got=""
{ timeout 30 $V domstate --reason "$DOM"; timeout 30 $V dominfo "$DOM"; } > "$out/domstate.txt" 2>&1 && got="$got domstate"
timeout 30 $V qemu-monitor-command --hmp "$DOM" 'info cpus' > "$out/cpus.txt" 2>&1 && got="$got cpus"
timeout 30 $V qemu-monitor-command --hmp "$DOM" 'info registers -a' > "$out/registers.txt" 2>&1 && got="$got registers"
timeout 30 $V screenshot "$DOM" "$out/screen.ppm" > "$out/screenshot.out" 2>&1 && got="$got screen"
if [ "${MEMDUMP:-1}" = 1 ]; then
    timeout "${MEMDUMP_S:-300}" $V dump --memory-only --format=elf "$DOM" "$out/memory.elf" > "$out/dump.out" 2>&1 && got="$got memory"
fi
echo "VM_LOST_CAPTURE domain=$DOM state=$(head -1 "$out/domstate.txt" 2>/dev/null | tr ' ' '_') got=[${got# }] dir=$out $(date -u +%FT%TZ)"
