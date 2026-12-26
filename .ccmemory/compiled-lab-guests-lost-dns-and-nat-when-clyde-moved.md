---
name: compiled-lab-guests-lost-dns-and-nat-when-clyde-moved
description: Lab guests on 192.168.120.0/24 reach no mirror after clyde's move: dnsmasq forwards to 192.168.1.1, no NAT; runtime iptables fix, lost at reboot
metadata:
  type: project
tags: [compiled, lab, clyde, dns, nat, packages, osimager]
---

Assorted group (one note the clusterer could not fit to a topic): lab network and Proxmox lab state after clyde moved. Source: `lab-guests-lost-dns-and-nat-when-clyde-moved`.

After clyde moved to the 192.168.0.0/24 network, guests on 192.168.120.0/24 could not resolve or reach anything outside:

- `/etc/dnsmasq.conf` / `/etc/dnsmasq.d/lab.conf` still say `server=192.168.1.1` (the old router, unreachable).
- The old router carried a route for 192.168.120.0/24; the new one does not, and the host had no masquerade rule for it.

Symptoms, none of which names DNS: `scripts/vm_package_build.sh rpm` failed with "build packages did not install" after 30 min of build checks (the .deb step only warned, "Temporary failure resolving"); an osimager Ubuntu install inside nested Proxmox sat at "Waiting for SSH" until its 2160 s bound, twice.

Check first: `host -W 3 mirrors.almalinux.org 192.168.120.1` on clyde, and `curl -sI http://archive.ubuntu.com/` on a guest.

Runtime fix used (no service restart, safe beside running boards; gone after a host reboot):

    iptables -t nat -A POSTROUTING -s 192.168.120.0/24 -o enp6s0 -j MASQUERADE
    iptables -t nat -A OUTPUT -d 192.168.1.1 -p udp --dport 53 -j DNAT --to-destination 192.168.0.1   # and tcp

The permanent fix is the owner's: `server=192.168.0.1` in dnsmasq and a persistent masquerade rule (or a route on the new router).

Related: the runtime export /srv/pve-iso (bind of /data/media/cdimages/os) for the Proxmox hosts' `iso` storage is also lost at a reboot. `FORMAT=1` of the Proxmox SAN volume destroys a source guest 9000 kept on it; it belongs on pve9-5's local-lvm.
