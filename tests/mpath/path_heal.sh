#!/bin/sh
# tests/mpath/path_heal.sh <map device> [wait_s] -- on a test node, with MXFS unmounted: bring every path of the
# multipath map back into service after a lap removed or offlined one.
#
# WHY.  A lap that has the module quarantine a path (pr_quarantine_durable removes its SCSI device) or deletes one
# itself gets it back with a rescan of the iSCSI sessions, but multipathd adds the returned device to the map with its
# checker never run ('active undef running', prio 0): lapq_prmq4 lines 5-7 and lapq_prkp2 line 2 then failed the
# next prep's two-path check on that node.  multipathd reconfigure sets the checker up again.
#
# Steps: rescan the sessions; set every offline SCSI device running; multipathd reconfigure; wait up to wait_s (20)
# for no path of the map in a checker state other than ready.  Prints HEAL_RESCAN_RC=, HEAL_SET_RUNNING lines,
# HEAL_RECONF_RC=, HEAL_PATHS_NOT_READY=<n> and the map's paths (tests/mpath/pathstate.sh).  Exit 0 when every path
# is ready, 1 otherwise.
DEV=${1:?usage: path_heal.sh <map device> [wait_s]}
WAIT_S=${2:-20}
timeout 30 iscsiadm -m session -R > /dev/null 2>&1; echo HEAL_RESCAN_RC=$?
sleep 2
for s in /sys/class/scsi_device/*/device/state; do
    [ "$(cat "$s" 2>/dev/null)" = offline ] && echo running > "$s" && echo "HEAL_SET_RUNNING $s"
done
timeout 20 multipathd reconfigure > /dev/null 2>&1; echo HEAL_RECONF_RC=$?
i=0
while :; do
    n=$(timeout 10 multipath -ll "$DEV" 2>/dev/null | grep -E '[0-9]+:[0-9]+:[0-9]+:[0-9]+ ' | grep -vc ' ready ')
    [ "$n" = 0 ] && break
    i=$((i + 1))
    [ "$i" -ge "$WAIT_S" ] && break
    sleep 1
done
echo "HEAL_PATHS_NOT_READY=$n"
sh "$(dirname "$0")/pathstate.sh" "$DEV"
[ "$n" = 0 ]
