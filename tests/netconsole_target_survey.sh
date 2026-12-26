#!/bin/bash
# tests/netconsole_target_survey.sh <node>[,<node>...] -- where does each test node's netconsole target come from?
#
# WHY.  D-RIG-TEST19-24-HAVE-NO-NETCONSOLE-TARGET: tests/netconsole_reach_check.sh printed 'target=' (empty) on
# test19-24, and test11-18 / test25-32 were never checked.  The libvirt definitions carry no kernel command line
# (test3 and test19 are identical after names, UUIDs and MACs), so the target is configured inside each guest image:
# the kernel command line in its boot loader, a modprobe option, a modules-load entry, configfs set up by a unit,
# or something else.  This reads every one of those, read-only, on each named node, so the mechanism is read and
# not guessed.
#
# The nodes are taken from the pool for this script's lifetime (tests/lib/runlock.sh vmhold_take), started with
# tools/vm_pool.sh up, and released when it exits (tools/vm_pool.sh release --after).  It refuses a node another
# run holds.  Nothing is written on a node.
#
# Bound, derived: holds ~5 s + tools/vm_pool.sh up (scripts/lab_power.sh BOOT_S 240) + one ssh per node in parallel
# (25 s) = ~270 s; a queue line or caller bounds it at 300 s.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
NODES=$(tr ',' ' ' <<<"${1:?usage: $0 <node>[,<node>...]}")
. tests/lib/runlock.sh
vmhold_take "netconsole_target_survey" $NODES || { echo "RESULT: ABORT could not hold [$NODES] (another run holds one)"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ $NODES </dev/null >/dev/null 2>&1 & )
timeout 260 tools/vm_pool.sh up $NODES > /tmp/ncsurvey_up.$$ 2>&1 || { cat /tmp/ncsurvey_up.$$; echo "RESULT: ABORT vm_pool up failed"; exit 2; }
SSH=tools/mxfs_sshpass.sh
OUT=$(mktemp -d)
for h in $NODES; do
    ( timeout 25 "$SSH" "$h" '
        echo "OS=$(. /etc/os-release; echo $ID-$VERSION_ID) KERNEL=$(uname -r)"
        echo "CMDLINE=$(tr " " "\n" < /proc/cmdline | grep -i netcon | tr "\n" " ")"
        echo "GRUB_DEFAULT_LINE=$(grep -h "^GRUB_CMDLINE" /etc/default/grub /etc/default/grub.d/*.cfg 2>/dev/null | grep -i netcon | tr "\n" " ")"
        echo "GRUBCFG_HITS=$(grep -l netconsole /boot/grub*/grub.cfg /boot/loader/entries/*.conf /etc/kernel/cmdline 2>/dev/null | tr "\n" " ")"
        echo "MODPROBE=$(grep -rh netconsole /etc/modprobe.d /lib/modprobe.d /usr/lib/modprobe.d 2>/dev/null | tr "\n" " ")"
        echo "MODULES_LOAD=$(grep -rlh netconsole /etc/modules-load.d /etc/modules /usr/lib/modules-load.d 2>/dev/null | tr "\n" " ")"
        echo "CONFIGFS=$(ls /sys/kernel/config/netconsole 2>/dev/null | tr "\n" " ") ENABLED=$(cat /sys/kernel/config/netconsole/*/enabled 2>/dev/null | tr "\n" " ") REMOTE=$(cat /sys/kernel/config/netconsole/*/remote_ip 2>/dev/null | tr "\n" " ")"
        echo "UNITS=$(grep -rl netconsole /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system 2>/dev/null | tr "\n" " ")"
        echo "RCLOCAL=$(grep -l netconsole /etc/rc.local /etc/rc.d/rc.local 2>/dev/null | tr "\n" " ")"
        echo "LSMOD=$(lsmod | grep -c "^netconsole")"
        echo "DMESG=$(dmesg | grep -i "netconsole" | tail -3 | tr "\n" "|")"
        echo "PRINTK=$(cut -f1 /proc/sys/kernel/printk)"
      ' </dev/null 2>/dev/null > "$OUT/$h.txt"; echo "SSH_RC=$?" >> "$OUT/$h.txt" ) &
done
wait
for h in $NODES; do
    echo "== $h"
    sed 's/^/  /' "$OUT/$h.txt"
done
echo "RESULT: DONE nodes=[$NODES] out=$OUT"
