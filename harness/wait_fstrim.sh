#!/bin/bash
# wait_fstrim.sh — hold a bench row until clyde's weekly fstrim has run, when it is due soon.
#
#   bench/cmpbench/wait_fstrim.sh <minutes>
#
# fstrim.timer (weekly, AccuracySec 1h, RandomizedDelaySec 100min) trims every mounted
# filesystem, /mxfs on the 870 EVO among them.  TRIMs reaching the drive under the bench LUN in
# the middle of a row change the drive's state under a measurement, and clyde_quiet does not see
# them.  If the timer's next elapse is more than <minutes> away this returns at once; otherwise
# it waits until the timer has triggered and fstrim.service is no longer active, bounded by the
# elapse plus the timer's 1 h accuracy plus 30 min for fstrim itself.  It always exits 0 (a
# queue line "run" stops the queue on failure, and a late fstrim is no reason to stop testing);
# what it did is printed.  Used from queue.sh files: "run wait_fstrim.sh 75" before a row.
set -u
WIN_S=$(( ${1:?usage: wait_fstrim.sh <minutes>} * 60 ))
ts() { date -d "$1" +%s 2>/dev/null || echo 0; }
next=$(ts "$(systemctl show fstrim.timer -p NextElapseUSecRealtime --value)")
last=$(systemctl show fstrim.timer -p LastTriggerUSec --value)
now=$(date +%s)
if [ "$next" = 0 ] || [ $(( next - now )) -gt "$WIN_S" ]; then
    echo "WAIT_FSTRIM none due within $(( WIN_S / 60 )) min (next $(date -d "@$next" +%FT%T%z 2>/dev/null || echo unknown))"
    exit 0
fi
bound=$(( next + 3600 + 1800 ))
echo "WAIT_FSTRIM due $(date -d "@$next" +%FT%T%z); holding until it has run (bound $(date -d "@$bound" +%FT%T%z))"
while [ "$(date +%s)" -lt "$bound" ]; do
    if [ "$(systemctl show fstrim.timer -p LastTriggerUSec --value)" != "$last" ] \
        && [ "$(systemctl is-active fstrim.service)" != active ] \
        && [ "$(systemctl is-active fstrim.service)" != activating ]; then
        echo "WAIT_FSTRIM done $(date +%FT%T%z): $(systemctl show fstrim.service -p Result --value), $(journalctl -u fstrim.service -n 3 --no-pager -o cat 2>/dev/null | tr '\n' ' ' | cut -c1-300)"
        exit 0
    fi
    sleep 30
done
echo "WAIT_FSTRIM bound reached $(date +%FT%T%z) without fstrim finishing; going on"
exit 0
