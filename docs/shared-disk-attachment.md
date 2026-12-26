# A shared disk with no reservations: the `shared` attachment

A disk that both nodes can read and write, with no SCSI persistent reservations
and no COMPARE AND WRITE. On vSphere 7.0 and later, a multi-writer VMDK is
exactly this (`docs/attachment-methods.md`, VMware section): ESXi answers every
PERSISTENT RESERVE with INVALID COMMAND OPERATION CODE, reports COMPARE AND
WRITE as not implemented, and carries FUA. Any shared virtual disk a
hypervisor exposes without forwarding SCSI arbitration has the same shape.

A physical-mode RDM does forward reservations, but ESXi registers and
unregisters each VM's key itself and drops it when the VM is powered off, so
the reservation fence cannot prove a dead node's writes ended there; MeshXFS
refuses `fence=scsipr` behind VMware's virtual SCSI adapters
(`P305-PR-HYPERVISOR-INITIATOR`, `docs/attachment-methods.md`). An RDM mounts
as this attachment too: its reservations and COMPARE AND WRITE go unused.

MeshXFS takes three things from SCSI on every other attachment, and this one
supplies none of them:

1. **COMPARE AND WRITE** for every on-disk record the cluster updates
   atomically: the heartbeat, the slot claim, recovery milestones, the
   bootstrap owner and the ledger tickets. The TCP lock transport uses it too;
   only the lock traffic itself moves to the network.
2. **The fence**: PREEMPT AND ABORT, which makes the storage refuse a dead node
   and retire what it had accepted from it (`docs/fencing.md`).
3. **Admission**: a node that registers a key can be fenced later, and one that
   cannot register is refused (`docs/fencing.md`, "Arm, at mount").

The DRBD attachment already lives without all three
(`docs/rulings/drbd-dual-primary-attachment.md`), and this attachment reuses
its two-party machinery wherever that machinery does not depend on DRBD.

Configuration: `2/net/mesh/shared`. Two nodes, the network lock manager, a
shared disk with no SCSI arbitration.

## Selecting it

The mount option `fence=` names the method, and with it the attachment:

| `fence=` | attachment | what proves a dead node's writes have ended |
|---|---|---|
| `scsipr` (default) | whatever the device is | PREEMPT AND ABORT |
| `manual` | `shared` | an operator's confirmation, per incarnation |
| `vcenter` | `shared` | vCenter's record of a hard end of the victim's VM: powered off, or a power-off, power-on or reset event after that boot ran |
| `quorum` | `shared` | refused at mount: a node frozen under its hypervisor host writes again after its peer has taken it over, and a vote cannot certify a storage barrier (`docs/quorum-takeover.md`, `docs/rulings/quorum-on-a-shared-disk-needs-a-storage-barrier.md`) |

A DRBD device keeps its own method whatever `fence=` says, and refuses
`manual`, `vcenter` and `quorum`: its fence is the replication link's, not the
node's.

`fence=manual` and `fence=vcenter` mount only on the TCP transport (a disk
with no COMPARE AND WRITE cannot carry the disk lock manager), and only with
the whole cluster named: `peers=<this node>/<the other node>`, two IPv4
addresses, exactly one of them this host's. The list is exclusive, so no
third node is admitted by multicast; the emulated swap below is a two-party
lock.

## The compare-and-swap

The DRBD attachment emulates COMPARE AND WRITE with a one-bit lock for two
(Burns and Lamport) built on the device: each participant writes only its own
register sector, and a read issued after a completed write sees it
(`pal/linux/drbd.c`, THE LOCK). Its correctness needs three properties of the
device, and a shared disk has all three:

- a write that has completed is returned by any later read from either node
  (the device is one device, not two replicas: there is nothing to converge);
- each node writes only its own register sector, so no write is ever torn
  between the two;
- the target write of a swap completes before the release is written.

So the swap code runs unchanged on a shared disk, reached through the same
`mxfs_pal_bdev_compare_and_write*` entry points, which send a shared
attachment's swaps to the emulation even though the device is SCSI. What
differs is identity and the dead peer:

- **Participant index.** DRBD orders its two endpoints by the replication
  link's addresses. A shared disk orders the two `peers=` addresses: the
  numerically lower is participant 0. The enrollment sector records both, so
  two nodes that disagree about who is participant 0 are refused at attach,
  as on DRBD.
- **Host and boot in the register.** Each node writes its host identity
  (`/etc/machine-id`) and boot identity into every register it puts. A peer
  register naming this node's own host is refused at attach: two nodes that
  share a machine-id (a clone that kept it) could each take the other's live
  boot for an ended boot of their own.
- **A flag claims only its own sectors.** Each register names the sector
  ranges of the swaps it is raised for, and holds up only swaps on those
  sectors (`docs/attachment-methods.md`, the DRBD lock). A peer that dies
  holding its flag holds up the sectors of the swap it was in, typically its
  own heartbeat or a page of its own ledger; every other swap of the survivor,
  its own heartbeat above all, goes on. Measured before the ranges existed,
  under `fence=manual`: a peer that died holding its flag stopped every swap of
  the survivor, the survivor's heartbeat stopped landing, its authority lease
  ran out 62 s later and it withdrew, before the dead peer's death had even
  been declared and so before any operator could have been asked.
- **A peer that died holding its flag.** Its register is never cleared on age,
  and never written. A swap that has waited a second asks the mount's fence
  method whether the boot named in the peer's register has ended (below); if
  it has, those exact 512 bytes are set aside: read as idle while the sector
  still holds them. A later boot of the peer rewrites its register under a
  fresh nonce when it attaches, which ends the setting aside, so no live flag
  is ever erased. This is DRBD's set-aside for a quiescent peer.
- **A peer that holds its flag past the wait bound.** A critical section is a
  few sector writes; a peer holding a sector for the whole bound (10 s) is
  dead or frozen. So before a swap on that sector fails, `fence=vcenter`
  powers the peer's VM off and sets its register aside. `fence=manual` cannot
  act: the swap fails, as an operation needing the dead node's locks does,
  until the operator confirms; swaps on other sectors, the heartbeat among
  them, are not held up.

## The identity of a node

A fence names its victim by the identity recovery uses: the slot, the node id
and the incarnation (epoch) of the dead record (`docs/fencing.md`,
invariants). A `shared` mount registers no key, but it writes an identity
block on every heartbeat record, as a SCSI mount does, so each record names
the host and boot of the incarnation that wrote it. The block's key field
carries a value derived from the incarnation, which nothing registers. The
survivor freezes that block at the death, as it does on SCSI.

## What proves a victim's writes have ended

There is no storage-side operation on this disk, so the evidence is about the
node: **the boot that ran the victim has ended.** A boot that ended issues no
further I/O, and a later boot of the same machine starts by resetting its
disk controller, so nothing the earlier kernel submitted is still
outstanding. Three observations establish it:

- **An earlier boot of this host.** The survivor runs a later boot of the same
  machine, which ended the earlier one's kernel, but not necessarily its I/O:
  a later boot reached by a warm reboot (kexec, a kdump crash kernel) never
  reset the virtual disk controller, so the earlier boot's queued writes can
  still land after this node replays that boot's slice. Nothing a running boot
  can observe about itself tells a warm arrival from a cold one, so neither
  method takes this boot running as proof. `fence=vcenter` (strict, the
  default) asks for vCenter's record of a hard end of this VM, as for any
  victim (below). `fence=manual` asks the operator about THAT boot, as for any
  victim (below). Only an unclean earlier boot is ever judged: a clean unmount
  leaves no slot, record or swap flag behind, so the operator is asked only
  after a crash.
- **`fence=vcenter`.** vCenter records a hard end of the victim's VM: powered
  off, or a power-off, power-on or reset event after the victim's boot was
  running.
- **`fence=manual`.** An operator confirmed the request naming exactly that
  incarnation.

Each is a death certificate, not a fence: a boot that ended does not come
back, so nothing re-takes the evidence before a later recovery step. The
victim's VM may well be running again; that is a new incarnation, which
reaches the dead one's slice only through admission.

### Method: `manual`

The operator is the fence. MeshXFS refuses to guess, so a death stops
recovery until a person says the victim is gone.

- **Arm (mount).** The mount logs, at WARN, that no automatic fence exists on
  this attachment, and that a dead peer's recovery will wait for an operator.
- **Fence (death).** The survivor posts a request naming the victim: slot,
  node id, incarnation, the host and boot recorded in its identity block, and
  the peer's address, and logs it with the command to confirm it. Each
  request carries a random id drawn when it is posted. The dead node's locks
  stay frozen; once the fence series is BLOCKED, operations that need them
  fail fast.
- **This host's own earlier boot.** A node whose earlier boot crashed, judging
  that boot when it mounts again (alone, with its peer not mounted), posts the
  request itself, naming its own host and the earlier boot, and logs
  `P-FENCE-OWN-BOOT-CONFIRM-NEEDED` with the request id and the command,
  repeating while it waits. The mount does not wait silently: within its
  bound it either mounts with that boot's recovery still waiting, or is
  refused, saying what it waits for; after the confirmation the next attempt
  proceeds. (Module parameter `manual_own_boot_confirm`, default 1; 0 restores
  the old rule, this boot running certifies the earlier one, as a test control.)
- **Evidence.** `echo 'confirm <id>' > /proc/fs/mxfs/fence_confirm`. Reading
  the file lists every request, waiting or confirmed. There is one request per
  boot: the fence leg and the own-boot check asking about the same boot find
  the same request. A confirmation can only name a request the operator read:
  a later death is given a new id. It produces proof kind 28
  (`SHARED_MANUAL_V1`).

What the confirmation asserts, and what the operator must establish before
writing it: the victim's machine is powered off, or its access to the disk
is cut, and it will not resume in that boot. A hung VM that is still powered
on is not dead, and confirming it is the corruption this method exists to
prevent. A VM that has since been restarted COLD (powered off and on, or
reset by its hypervisor) has ended that boot; one that rebooted warm (kexec,
a kdump crash kernel) has not shown that its queued writes are gone. For this
host's own earlier boot that is the whole question: confirm it only when the
machine was power-cycled or reset.

### Method: `vcenter`

vCenter is the fence. A node-local helper speaks to it, the way the DRBD
witness speaks to DRBD (`/usr/sbin/mxfs_fence_vcenter.py`, from
`tools/mxfs_fence_vcenter.py`, invoked with a nonce and reporting back through
`/proc/fs/mxfs/fence_report`; it needs pyVmomi).

- **Configuration.** `/etc/mxfs/vcenter.conf`, root-owned: `server=`, `user=`,
  `password_file=` (root-owned, mode 0600) and optionally `insecure=1`. The
  account needs the privileges to read VMs and events, set a custom attribute
  (and define one, the first time), and power a VM off, on, and reset it.
- **Arm (mount).** The helper finds this node's own VM by the BIOS UUID the
  guest reads from `/sys/class/dmi/id/product_uuid`, and sets the custom
  attributes `mxfs.host` and `mxfs.boot` on it to this node's host and boot
  identity. It refuses the mount when vCenter is unreachable, when no VM or
  more than one VM has that BIOS UUID, when another VM already carries the
  same `mxfs.host` (a clone that kept the machine id), or when the VM has a
  snapshot that holds its memory: reverting to one resumes an old boot alive,
  which no tag could tell apart from the boot that tagged it. The mapping from
  a MeshXFS host to a VM is therefore written by the node itself, from inside
  the VM, and is unique.
- **The anchor.** Every tag also records the boot in `mxfs.bootlog` (the last
  eight boots, newest first) as `<boot>@<T>@<ESXi host>@<K>@<flags>`: `T` is
  vCenter's own clock (`ServiceInstance.CurrentTime()`) and `K` vCenter's newest
  event key (`eventManager.latestEvent`), both read from inside that boot, and
  only while the VM and its ESXi host read connected; otherwise both are `x`
  and the entry orders nothing. Flag `R` says the boot asked vCenter to reset
  its VM (below).
- **Fence (death).** The survivor passes the victim's host and boot (from its
  frozen identity block). The helper finds exactly one VM tagged with that
  host. The victim's boot has ended only on vCenter's record of a **hard end**
  of that VM:
  - `POWERED_OFF`: vCenter reads it powered off with the VM and its ESXi host
    connected (a disconnected host's power state is a last-known value, not an
    observation), or a power-off this attempt asked for completed;
  - `HARD_END_EVENT`: vCenter holds a `VmPoweredOffEvent`, `VmPoweredOnEvent`,
    `DrsVmPoweredOnEvent` or `VmResettingEvent` on that VM whose event key is
    above, and whose `createdTime` is after, the anchor of the victim's boot or
    of a later boot of the same VM. An event after a later boot's anchor ends
    the earlier boot too: one kernel runs in a VM, so the earlier kernel had
    stopped before the later boot ran, and the hard end killed whatever it had
    left queued.

  Otherwise, with nothing recorded:
  - **a peer's VM is power-cycled**: powered off, certified when the power-off
    task succeeds (or a connected `poweredOff` reads back), then powered on
    again after the helper has reported, so the peer comes back by itself and
    rejoins. A VM found already off is certified and left off: the helper
    restores power only where it removed it.
  - **this node's own earlier boot**, met while this node is mounting (a
    whole-cluster or lone-node restart's bootstrap), is ended by vCenter
    resetting **this** VM: the helper first rewrites this boot's log entry with
    a fresh anchor and the flag `R`, reads it back, then asks for
    `ResetVM_Task`. The next boot finds the reset's event after that anchor and
    certifies every earlier boot from it. A boot asks at most once (its own
    entry carries `R`), never while this node is mounted, and never when
    `RESET_STRIKES` (2) earlier boots asked and no event followed — then
    vCenter is not recording resets and an operator decides. A node never
    powers itself off.
- **Why a later boot is never enough.** A warm reboot (kexec, or a kdump crash
  kernel) starts a new boot with the VM still powered on and its virtual
  hardware never reset, so commands the old boot queued on the virtual disk can
  still complete after the new boot tags its VM, and vSphere records no event
  for it. Nothing vCenter reports about the later boot itself separates a warm
  reboot from a reset: `runtime.bootTime` is not shown to move only on a reset
  (a management-agent restart, a reconnect or a vMotion round trip may rewrite
  it), and comparing it with anything the guest records crosses two clocks. So
  no tag, guest clock or `bootTime` is read, and a guest-initiated reboot event
  (`VmGuestRebootEvent`) is not a hard end.
- **One clock.** The anchor and the events are both vCenter's: its clock
  (`T` against `createdTime`) and its event sequence (`K` against the event's
  key). An event counts only when both say it came after. The key carries the
  order when vCenter's clock steps; the clock rules out an event vCenter
  records late for an action before the anchor. vCenter records late, at the
  host's reconnect, what happened while a host was disconnected (an HA restart
  with vCenter down is one such case); an anchor is taken only while the host
  reads connected, so that reconnect was already processed and its events
  carry an earlier `createdTime`. If vCenter's newest key is below a key in the
  log, its event store went backwards (a restore from backup): no event is
  evidence, and only a power-off certifies.
- **This is `vcenter_fence_reset_only=1`**, the default, fixed when the module
  loads. 0 restores the older rule (any later boot's tag ends the victim's
  boot) and exists only as the same-build control.
- **Evidence.** vCenter's state and event record of that VM, read in this
  attempt. Strict produces proof kind 31 (`SHARED_VCENTER_STRICT_V1`); the
  control produces kind 29 (`SHARED_VCENTER_V1`). A mount accepts only the kind
  its own setting mints, so a node at 0, whose certificate may stand on a warm
  reboot's tag, cannot hand one to a node at 1.

Why this shape (consulted 2026-11-13, then decided here). The power-off-only
rule it replaces never ended a node's own earlier boot, and powered off every
peer VM that had booted again: after a whole-cluster outage the bootstrap
claimant powered off its healthy peer and was itself refused, and no node
mounted until a person acted. The alternatives considered:

- *Power-cycle only, no events.* Brings a peer back, but still cannot end a
  node's own earlier boot, so a lone node that crashed never remounts, and
  every bootstrap kills a healthy booting peer.
- *Defer a peer's slot to the peer's own replay.* Moves the warm-reboot
  question to the peer, where it is answered the same way, and leaves the
  claimant waiting forever on a peer that never comes back. It could front
  the power cycle as a bounded wait; it is not built.
- *Compare event times with a stamp from a guest or host clock.* Crosses clock
  domains: the defect class this replaces.

Hazards this shape keeps, and what bounds each:

- **A reset is weaker than a power-off.** A reset leaves the VM's disk open and
  aborts its outstanding commands, where a power-off closes the disk, which
  drains it. On a block-backed datastore (VMFS on FC, iSCSI or local disk, or
  vSAN) an abort that completed is final: the command does not execute later.
  The ESXi NFS client may not be able to cancel a write already on the wire, so
  the shared disk must sit on a block-backed datastore; the lab's sits on VMFS
  over an iSCSI LUN. That a reset leaves no late write is not yet measured
  (`tests/vsphere_poweroff_quiesce.sh` measures the power-off). The successor
  boot replays tens of seconds after the reset (firmware, kernel, tag, mount),
  which narrows that window but does not close it.
- **A whitelisted event recorded late.** Whether vCenter ever synthesizes a
  power-on or reset event at a host's reconnect with a reconnect-time stamp is
  not established; the connected-at-anchor rule assumes it does so before the
  host reads connected. To be tested on the lab's vCenter.
- **Event retention** (30 days by default) and **events lost while vCenter
  was down** leave no record: the power cycle or the self-reset then supplies
  one.
- **vMotion** keeps the VM's managed object, and logs migration events, none
  of which is a hard end. Re-registering a VM loses its attributes; the
  helper then finds no tagged VM and certifies nothing.
- **A boot older than the eight entries** in its VM's log has no anchor; only a
  power-off ends it, and for this node's own boot an operator.

What the evidence rests on: a powered-off VM issues no further I/O, and ESXi
does not report a VM powered off while its virtual disk still has commands
outstanding. That is the hypervisor's statement, not the storage's
(`docs/fencing.md`, open question on evidence strength), and it is measured
on this attachment the way the fence uses it
(`tests/vsphere_poweroff_quiesce.sh`): the victim writes 4 KiB direct I/O as
fast as eight threads can, the survivor reads the victim's whole region in a
loop, powers the victim off through vCenter itself, and any sequence number
that appears after the task reported success is a write that landed late.

A whole-cluster restart mounts with no person involved. Each node tags its VM
with its new boot, and its anchor, twice before it waits for the cluster: at
boot, from `mxfs-vcenter-tag.service` (the helper's `boot` mode, the same
refusals as a mount's arm), and again at mount. Under the default
(`vcenter_fence_reset_only=1`) a tag ends nothing by itself. VMs that were
powered on again (a power loss, an HA restart, an operator's power-on) carry
power-on events after their earlier boots' anchors, so the bootstrap claimant
certifies every earlier boot, its own included, from those events with
nothing powered off. A VM still off is ended by being off. Only boots that
ended with no hard end (warm reboots) cost anything: a peer's VM is
power-cycled, and the claimant's own VM is reset once, after which the next
boot certifies from the reset's event; every action leaves an event, so a
second round needs none. Under the control (0) the first node
to take the bootstrap waits out two frozen-table windows before phase 3, so by
then every VM that has booted is tagged by its new boot and its earlier boot is
ended by that tag. The VM's `runtime.bootTime` is not used by either: it
changes on a guest reboot as well as on a power-on (measured), and whether
anything else, such as a migration or a management-agent restart, changes it
while the same boot runs on was not established.

## Recovery

Both kinds plug into the recovery path exactly where kinds 25 to 27 do: the
fence leg takes the method's verdict, the proven branch certifies the
recovery descriptor with the kind, and foreign replay accepts the
certificate only for a kind on the durable allow-list. They carry their own
retirement basis, `node-stopped`, so no reader takes them for a target
operation. The certifier and both replay readers accept kinds 28, 29 and 31
only on a mount whose `fence=` names the same method
(`mxfs_disklock_cert_method_ok`): a certificate minted under `fence=manual` is
not evidence on a `fence=vcenter` or `fence=scsipr` mount, and of
`fence=vcenter`'s two, a mount takes 31 only at `vcenter_fence_reset_only=1`
and 29 only at 0.

A whole-cluster restart (`docs/whole-cluster-restart.md`) finds earlier
incarnations' records with no live owner. On SCSI it fences their keys; on
DRBD its startup fence excludes the peer. On `shared` nothing is fenced up
front: phase 3 certifies each victim from its own boot having ended, as
above. A victim not shown ended yet (no confirmation, vCenter unreachable)
leaves the term RECOVERING, and a later mount attempt resumes it. The
resumed mount takes the term back under the same identity, so the fencing
attempt the refused mount left standing is its own. It re-drives that attempt
(`P-BOOT-FENCE-RESUME-OWN`), and that is where a confirmation given in between
is found, but only when the attempt is known never to have sent a command. An
attempt that may have sent one is not re-driven: only the refused mount knew
whether it did, and that knowledge went with it.

The shared attachment's records carry DRBD's attachment marker: it holds no
key, its clean release is its retirement, and, like DRBD, its authority lease
is the death window less one heartbeat interval, because a peer replays its
slice only once its boot has ended.

A volume that `fence=scsipr` mounts used before (a device that answers PR: a
physical RDM, an iSCSI LUN) can hold their clean releases, which do not carry
that marker. A scsipr incarnation's clean release leaves its slot
RETIRE_PENDING until its key is shown no longer registered, because a
registration left behind would be write-capable again under any registrant's
later reservation. The release itself says its I/O is over, so what the shared
mount must establish is only that the registration is gone. At admission it
reads the device's registrations for that one settlement, on a PR context that
registers and reserves nothing and lives only for the read: READ KEYS, READ
RESERVATION, READ KEYS, one generation, every view complete. A key in neither
read lets it publish the slot EMPTY from the record's exact image, under the
host's departure mutex and the single-use proof token the scsipr path uses
(`mxfs_scsipr_settle_released`, `P-SHARED-RETIRE-PR-READ result=EMPTY`). A key
still registered, or a device that cannot answer READ KEYS, holds admission as
any unproven retirement does: the shared mount neither registers nor removes a
registration, so an operator clears the device's registrations, with no mount
using them, and mounts again (`result=REGISTERED` says so). On a multi-writer
VMDK no scsipr mount could ever have run, so no such record arises there and
the attachment issues no PR command at all. `shared_retire_pr_read=0` never
reads, and such a record then holds the mount to its admission bound.

## What this attachment cannot do

- More than two nodes: the swap is a two-party lock.
- The disk lock manager (`disk/caw`): there is no COMPARE AND WRITE.
- Fence by the storage: a VM that keeps running with its disk attached is
  never cut off by the disk itself. Both methods act on the node.
