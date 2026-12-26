---
name: compiled-pve-qdevice-qnetd-on-serv
description: corosync-qnetd on serv 192.168.1.5 is the QDevice for physical pve1/pve2 and nested PVE clusters; setup, healthy state, requirements, access from cly…
metadata:
  type: project
tags: [compiled, pve, qdevice, quorum, rig]
---

Assorted group of one note: the QDevice (quorum tie-breaker) arrangement for Proxmox clusters on the lab rig. Source: `reference-pve-pair-qdevice-is-qnetd-on-serv`, corrected 2026-11-05 (session after 89) when the nested pair pve9-3/pve9-4 was given its QDevice.

- serv (192.168.1.5, Debian 11) runs `corosync-qnetd` on port 5403, ffsplit, tls on. User-approved as QDevice for the physical pair pve1 (192.168.1.80) / pve2 (192.168.1.81), cluster `mxfs-cluster`, and for nested PVE clusters built as VMs on clyde. One qnetd serves many clusters provided each has a distinct cluster name. Since 2026-11-05 it also serves the nested cluster `mxfslab9b` (pve9-3 192.168.120.211 / pve9-4 192.168.120.212); `corosync-qnetd-tool -l` on serv lists the clusters.
- **Access (corrected):** clyde DOES reach serv as root by key (`ssh -o BatchMode=yes root@192.168.1.5` works; `scripts/quorum_setup.sh` depends on it for the rig's own corosync pairs). An older version of this note said clyde did not; that was wrong by 2026-11-05. pve1 also reaches serv by key. serv's root password is the user's and is not in the tree or ~/.config/mxfslab/secrets.
- Setup on a PROXMOX cluster (the hosts are already one corosync cluster, pmxcfs owns corosync.conf, so do not use `scripts/quorum_setup.sh` there; that script writes its own corosync.conf for non-PVE guests): install `corosync-qdevice` on every node, put the setup node's `/root/.ssh/id_rsa.pub` into serv's `/root/.ssh/authorized_keys` (from clyde, with a marker comment), on that node `ssh -o StrictHostKeyChecking=accept-new root@192.168.1.5 true` then `pvecm qdevice setup 192.168.1.5 --force`, then delete the marked key line from serv (the qdevice talks TLS afterwards; ssh is needed only for setup). Done that way for mxfslab9b: serv's authorized_keys compared byte-identical to its pre-setup copy afterwards.
- Failure mode found: corosync.conf pointed at 192.168.1.108, which no longer answers. `pvecm status` showed Expected votes 3 / Total votes 2, nodes `A,NV,NMW`, and corosync-qdevice logged "Can't connect to qnetd host". A two-node cluster in that state loses quorum when one node is lost.
- Healthy: Total votes 3, nodes `A,V,NMW`, Qdevice with 1 vote; `mxfs_quorumd vote` prints `QUORATE=1 QDEVICE=1 TWONODE=0 ... VOTES=3/3`.
- Nested cluster requirements: VMs reach 192.168.1.5:5403 (the 192.168.120.0/24 lab bridge reaches it through clyde); every node has `corosync-qdevice` installed (a half-configured dpkg state blocks apt: `dpkg --configure -a` first).
- MXFS 0.90.138+ refuses to mount a DRBD pair with neither a third vote nor a node fence (`P-DRBD-ARM-REFUSED ... no third vote and no node fence (agent=self, authority=none)`): a DRBD pair used for replays must carry `/etc/mxfs/drbd-fence.conf` with `agent=self` + `authority=quorum` (what pve1/pve2 run) or `agent=ssh|exec`.
- serv's apt has broken third-party sources (bullseye-backports gone, hashicorp/github/jenkins keys); Debian main still installs packages.
