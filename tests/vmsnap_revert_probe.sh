#!/bin/bash
# vmsnap_revert_probe.sh — what a bench guest's address and ssh do in the first seconds after it
# is started from a saved state (harness/vmsnap.sh revert).
#
# A restored guest believes it still holds the DHCP lease it had when it was saved, so it asks for
# none; the lab's DNS knows a guest only while it holds a lease, and tools/mxfs_lab.sh lab_addr
# then falls back to libvirt's view of the guest's NICs.  This probe records, sample by sample,
# every source lab_addr consults and whether ssh to the address it returned answered.
#
#   tests/vmsnap_revert_probe.sh <row> <node> [seconds=40] [interval_s=0.5]
#   PROBE_RENEW=<address> ...   right after the revert, ssh to <address> (the address the guest
#                               held when it was saved) and have networkd renew the lease of every
#                               link it manages, printing each link's addresses before and after
#
# Takes the bench lock, powers <node> off, reverts it to snapshot cmpbench-<row> (the virsh call
# vmsnap.sh makes), then until the time is up prints one line per sample:
#   PROBE t=<s since the revert returned> addr=<lab_addr> dns=<lab-domain name> lease=<...>
#         arp=<...> agent=<...> ssh_rc=<rc> ssh=<first output line>
# where lease/arp/agent are every ipv4 `virsh domifaddr --source <src>` lists, as nic:addr.
# Then the guest's own addresses and the host's neighbour entries for the guest's MACs, and the
# node is powered off again.
set -u
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
ROW="${1:?row}"; N="${2:?node}"; SECS="${3:-40}"; IVL="${4:-0.5}"
V="virsh -c qemu:///system"
SSH="$REPO/tools/mxfs_sshpass.sh"
. "$REPO/tests/lib/runlock.sh"
runlock_take /tmp/mxfs_res.clyde.lock exclusive "vmsnap_revert_probe $ROW $N" 0 \
    || { echo "PROBE_FAIL a bench is running: $(runlock_holder /tmp/mxfs_res.clyde.lock)"; exit 1; }
DOMAIN=$(bash "$REPO/tools/mxfs_lab.sh" get dns domain 2>/dev/null)

src_addrs() {  # <source>: every ipv4 domifaddr lists for the node, as name:addr,...
    timeout 10 $V domifaddr "$N" --source "$1" 2>/dev/null \
        | awk '$3 == "ipv4" {sub("/.*", "", $4); printf "%s%s:%s", s, $1, $4; s = ","}'
}

"$REPO/scripts/lab_power.sh" down "$N" > /dev/null 2>&1 || { echo "PROBE_FAIL power down $N"; exit 1; }
echo "PROBE_BEFORE dns=$(getent ahostsv4 "$N${DOMAIN:+.$DOMAIN}" | awk 'NR == 1 {print $1}') neigh=[$(for m in $(timeout 20 $V domiflist "$N" | awk '$5 ~ /:/ {print $5}'); do ip neigh show | grep -i "$m" | tr '\n' ' '; done)]"
out=$(timeout 300 $V snapshot-revert "$N" "cmpbench-$ROW" --running 2>&1) || { echo "PROBE_FAIL revert: $out"; exit 1; }
t0=$(date +%s.%N)
if [ -n "${PROBE_RENEW:-}" ]; then
    r=$(timeout 30 "$SSH" "$PROBE_RENEW" "ip -4 -o addr show | awk '{print \$2\":\"\$4}' | tr '\n' ' '; echo; l=\$(networkctl list --no-legend | awk '\$5 == \"configured\" {print \$2}'); networkctl renew \$l; echo RENEW_RC=\$? links=\$(echo \$l); sleep 3; ip -4 -o addr show | awk '{print \$2\":\"\$4}' | tr '\n' ' '" < /dev/null 2>&1; echo "PROBE_RC=$?")
    echo "PROBE_RENEW $(grep -vE '^Warning:|^Unauthorized|^If you|^$' <<<"$r" | tr '\n' ' ')"
fi
while :; do
    t=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN {printf "%.1f", b - a}')
    awk -v t="$t" -v s="$SECS" 'BEGIN {exit !(t > s)}' && break
    addr=$(bash "$REPO/tools/mxfs_lab.sh" addr "$N")
    dns=$(getent ahostsv4 "$N${DOMAIN:+.$DOMAIN}" | awk 'NR == 1 {print $1}')
    lease=$(src_addrs lease); arp=$(src_addrs arp); agent=$(src_addrs agent)
    r=$(timeout 12 "$SSH" "$addr" "echo SSH_UP \$(hostname -s) \$(cut -d' ' -f1 /proc/uptime)" < /dev/null 2>&1; echo "PROBE_RC=$?")
    rc=$(sed -n 's/^PROBE_RC=//p' <<<"$r" | tail -1)
    s=$(grep -vE '^Warning:|^Unauthorized|^If you|^PROBE_RC=|^$' <<<"$r" | head -1)
    echo "PROBE t=$t addr=$addr dns=${dns:--} lease=${lease:--} arp=${arp:--} agent=${agent:--} ssh_rc=$rc ssh=${s:--}"
    sleep "$IVL"
done
addr=$(bash "$REPO/tools/mxfs_lab.sh" addr "$N")
echo "PROBE_GUEST $(timeout 12 "$SSH" "$addr" "ip -4 -o addr show | awk '{print \$2\":\"\$4}' | tr '\n' ' '; echo; networkctl list --no-legend 2>/dev/null | tr '\n' ';'" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you' | tr '\n' ' ')"
echo "PROBE_NEIGH $(for m in $(timeout 20 $V domiflist "$N" | awk '$5 ~ /:/ {print $5}'); do ip neigh show | grep -i "$m" | tr '\n' ' '; done)"
"$REPO/scripts/lab_power.sh" down "$N" > /dev/null 2>&1 && echo "PROBE_DONE $N powered off"
