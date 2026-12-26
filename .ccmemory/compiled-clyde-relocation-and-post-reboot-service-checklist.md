---
name: compiled-clyde-relocation-and-post-reboot-service-checklist
description: clyde moved to Indiana (192.168.0.26); pve1/pve2 down for a while, depend on nothing there; what a host reboot leaves down; 78 GB RAM
metadata:
  type: project
tags: [compiled, clyde, lab-host, reboot, nfs, scst, pve1, pve2]
---

The lab host clyde's location/address change, the physical Proxmox pair's unavailability, and clyde's post-reboot start-up checklist. Source: `reference-clyde-moved-to-indiana-and-what-a-host-reboot-leaves-down`

## Relocation
- The user moved clyde from Texas to Indiana (told 2026-12-19). LAN address is now 192.168.0.26, formerly 192.168.1.166.
- The old 192.168.1.0/24 lab (physical Proxmox pair pve1/pve2 at .80/.81, serv at .5, QNAP at .4) did not answer from there on 2026-12-19.
- The rig's guests, SAN paths and NFS exports use clyde's own bridges (192.168.120/121/123.x) and do not depend on the LAN address. The MQTT barrier broker now listens on 192.168.120.1 for that reason.

## Do not depend on pve1/pve2
- User, 2026-12-20: "pve1/2 cant be up for a while so dont depend on them". Plan no test, benchmark, fix verification or release step on the physical pair until the user says it is back.
- Use the nested Proxmox VMs on clyde instead: pve9-1..pve9-7 (pve9-5/6/7 are the SAN suite's three, 8 GB each; pve9-1..4 have 4 GB) and pve92-1/2.

## What a clyde reboot leaves down
systemd finds an ordering cycle nfs-server <-> src.mount and deletes jobs, so units that need /src silently never start.
1. `systemctl start mxfs-crash-latch mxfs-clyde-guard` (the preflight refuses without the guard).
2. `systemctl start nfs-server`. Without it every prep fails `TOOL_MISSING tree: /src/mxfs/tools is not there`; guests that booted before it was up must be power-cycled.
3. `tools/lun_pool.sh up`, run as the normal user, NOT under sudo. Under sudo it once leaked the pool lock into iscsi-scstd ("pool lock not taken in 60 s ... (not running)"); scripts/scst_setup.sh now closes inherited descriptors.
4. `systemctl is-active mosquitto` (the multi-node suite rows need the broker).

## Memory
78 GB total (94 GB before the move). 32 rig guests are configured for 92 GB, so run one 16-node lane at a time.
