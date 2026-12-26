#!/bin/bash
# Root-filesystem cleanup of a cmpbench lab guest. Run ON the node. Arg1 "dkms" = also build mxfs for the running kernel (test11).
export DEBIAN_FRONTEND=noninteractive
KV=6.8.0-101-generic
echo "== host $(hostname)"
echo "== df before"; df -h /
RUN=$(uname -r); echo "== uname -r $RUN"
[ "$RUN" = "$KV" ] || { echo "ABORT: running kernel is $RUN not $KV"; exit 3; }
echo "== journald"
mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=100M\n' > /etc/systemd/journald.conf.d/cmpbench.conf
systemctl restart systemd-journald; journalctl --vacuum-size=100M 2>&1 | tail -2
echo "== kernel packages installed"
dpkg -l 'linux-image-*' 'linux-modules-*' 'linux-headers-*' 'linux-generic*' | grep '^ii'
PK=$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'linux-image-*' 'linux-modules-*' 'linux-modules-extra-*' 'linux-headers-*' 2>/dev/null | awk '$1 ~ /^(ii|rc|hi)/ {print $2}' | grep -E '^linux-(image|modules|modules-extra|headers)-[0-9]' | grep -v -- "6.8.0-101" | sort -u)
echo "== purge list (not 6.8.0-101):"; echo "$PK"
META=""
for m in linux-image-generic linux-headers-generic linux-generic; do
  dpkg -s $m >/dev/null 2>&1 || continue
  I=$(dpkg-query -W -f='${Version}' $m); C=$(apt-cache policy $m | awk '/Candidate/{print $2}')
  echo "meta $m installed=$I candidate=$C"
  [ "$I" != "$C" ] && META="$META $m"
done
echo "== metapackages to purge:$META"
if [ -n "$PK$META" ]; then
  echo "== simulation"; apt-get -s purge $PK $META | grep -E '^(Purg|Remv)' | tee /root/purge_sim.txt
  if grep -E '^(Purg|Remv) (mxfs|linux-[a-z-]*6\.8\.0-101)' /root/purge_sim.txt >/dev/null; then echo "ABORT: simulation removes mxfs or a 6.8.0-101 package"; rm -f /root/purge_sim.txt; exit 4; fi
  apt-get purge -y $PK $META 2>&1 | tail -15
fi
rm -f /root/purge_sim.txt
update-grub 2>&1 | tail -8
echo "== grub.cfg kernels"; grep -oE 'vmlinuz-[0-9][^ ]*' /boot/grub/grub.cfg | sort | uniq -c
echo "== remaining kernel pkgs"; dpkg -l 'linux-image-*' 'linux-modules-*' 'linux-headers-*' 'linux-generic*' | grep '^ii' | awk '{print $2,$3}'
echo "== /mnt/shared"
if mountpoint -q /mnt/shared; then echo "ACTION: is a mount point, left alone"; else echo "ACTION: not a mountpoint, clearing"; rm -rf /mnt/shared/* /mnt/shared/.[!.]*; ls -A /mnt/shared | wc -l; fi
echo "== kmsg"
ls /root/*.kmsg 2>/dev/null | wc -l; du -ch /root/*.kmsg 2>/dev/null | tail -1
rm -f /root/mxref_trace.txt /root/klog_cc.txt /root/klog_cc_win.txt /root/klog_k1.txt
rm -f /root/*.kmsg
apt-get clean
if [ "${1:-}" = dkms ]; then
  echo "== dkms"
  apt-get install -y linux-headers-6.8.0-101-generic 2>&1 | tail -5
  dkms install -m mxfs -v 0.90.134 -k 6.8.0-101-generic 2>&1 | tail -15
fi
echo "== mxfs check"
echo "pkg: $(dpkg-query -W -f='${Version}' mxfs 2>&1)"; echo "modinfo: $(modinfo -F version mxfs 2>&1)"; dkms status mxfs 2>&1
echo "== journal usage"; journalctl --disk-usage
echo "== df after"; df -h /
