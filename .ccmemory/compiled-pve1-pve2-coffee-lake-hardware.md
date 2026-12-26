---
name: compiled-pve1-pve2-coffee-lake-hardware
description: pve1/pve2 (192.168.1.80/.81) are Coffee Lake, not old Z400s, since 2026-10-30; OCFS2/GFS2 self-fencing approved on the pair; PVE 9 and network layout.
metadata:
  type: project
tags: [compiled, pve, hardware, fencing, drbd]
---

Single-note group (assorted): the physical pve1/pve2 pair's hardware and what changed. Source: `fact-pve1-pve2-are-coffee-lake-systems-not-z400s`.

Owner, 2026-10-30: "both hosts have been upgrade from the old z400s to coffe lake platform systems so go ahead" -- said when approving OCFS2 (stock o2cb fencing, which once rebooted both hosts) and GFS2 with real fencing on the pair's DRBD track. `fact-pve1-pve2-are-coffee-lake-systems-not-z400s`

Notes that describe pve1/pve2 as 11-year-old HP Z400s (compiled-rig-harness-chain-and-evidence-traps, "pve1/pve2 are old hardware") predate this. The owner's standing rule that sessions never reset, reboot or power-cycle the pair themselves is a separate thing and is not lifted by this; what changed is that a filesystem's own fencing rebooting a host is an accepted benchmark result on the new hardware, approved for the comparison benchmark's OCFS2 and GFS2 DRBD rows. `fact-pve1-pve2-are-coffee-lake-systems-not-z400s`

Both run Proxmox VE 9 on 7.0.14-24-pve. DRBD replication (resource "mxfs", 192.168.1.80/.81:7788) and the QNAP iSCSI LUN (portal 192.168.1.8) share vmbr0, one 1 Gb NIC per host. `fact-pve1-pve2-are-coffee-lake-systems-not-z400s`
