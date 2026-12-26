# A vote cannot fence a shared disk

Design consult of 2026-11-05 (gpt-6-astra) on
`D-QUORUM-FROZEN-HOST-LATE-WRITES-AFTER-TAKEOVER`: what may stand under
`fence=quorum` on the shared attachment once a node frozen by its hypervisor
host has been measured writing after its peer took it over.

## What was measured

The nested ESXi host under one guest of a vSphere pair (physical-mode RDM of
an SCST iSCSI LUN, one guest per ESXi host) was paused for 76 s. The other
guest held the vote without it, waited out the takeover bound, took it over at
+75 s and replayed its slice. On unpause, four of the paused guest's blocks
changed on disk: three commands ESXi had queued at the pause and issued on
resume, and one new write 0.83 s of guest time after resume, because the
guest's clock had not run across the pause, so its quorum lease still read
valid, and its corosync merged back without ever reporting it inquorate. The
guest's filesystem shut itself down 0.85 s after resume, when its heartbeat
found its slot taken. A vSphere suspend of the guest alone gave no late write:
the suspend drains the guest's I/O.

Platform facts measured on the same lab: a physical-mode RDM forwards
reservations per guest with one guest per ESXi host (two guests on one host
share one I_T nexus); powering a guest off removes its registration within
about 3 s and power-on does not restore it; a guest's `sg_reset` returns 0 with
nothing reaching the target; a multi-writer VMDK answers every PERSISTENT
RESERVE with INVALID OPCODE.

## The shapes put to the consult

- **A.** A minimal barrier inside `fence=quorum`: register a per-incarnation
  key at arm, hold WR_EX_AR, PREEMPT AND ABORT the victim's key at takeover,
  and accept an absent key while the reservation is in force; refuse the
  method on a disk without reservations.
- **B.** The reservation fence the iSCSI and multipath attachments already
  run (a durable key ledger, ledger-selected keys, self-succession on the
  node's own nexus, the reservation certificate kinds), with the vote standing
  in for the key-absence proof that the storage cannot give behind VMware.
- **C.** Refuse `fence=quorum` on the shared attachment; `fence=vcenter` and
  `fence=manual` remain there, and the vote remains on the DRBD pair, where
  DRBD's fence-peer handler freezes the loser's I/O.

## The ruling

Quorum authorizes recovery. Storage fencing establishes I/O exclusion.
Neither proves that the victim ended its boot, and the measured resumed guest
is a counterexample to the claim that it did.

- **A is not shippable as written.** A key found absent with the reservation
  in force is evidence against future admission through an unregistered
  nexus, not evidence that I/O the target had already accepted from the
  victim has finished. The takeover bound is not a drain bound: membership
  loss is no cutoff to acceptance, and a caller's timeout does not stop the
  target executing a command. And under WR_EX_AR the survivor's own clean
  departure, as the last registrant, removes the reservation: a victim still
  frozen with writes queued then meets no reservation at all, and the fence
  is undone.
- **C is the release choice now.** The shared attachment refuses the method
  at mount, before anything is armed or attached.
- **B is the base for any storage-barrier mode** that brings a vote back to
  this attachment, under the requirements below; the vote's deadline never
  stands in for drain evidence there.

## What a storage-barrier mode on this attachment must be

- A continuously maintained storage-access lifecycle. A key is a registered
  credential durably bound to the LUN, the host, the boot, the storage-access
  incarnation, the cluster node and incarnation, and its lifecycle state, and
  the survivor reads the victim's exact key from that record; a key is never
  reconstructed from an identity hash, and never zero.
- Succession only as REGISTER known old key to a fresh key, the old key taken
  from the authoritative record and its I/O lifetime shown ended first. Never
  REGISTER AND IGNORE EXISTING KEY: on a shared nexus that replaces another
  live guest's registration. An unexpected registration refuses the mount.
- A new key on the same nexus re-admits that nexus's old queued writes, which
  carry no key: before a nexus is re-admitted its old I/O is eliminated, or
  the new incarnation uses a nexus the old commands cannot reach.
- A fenced incarnation never registers again on an error path, and every path
  that issues a reservation command is audited: a delayed REGISTER reopens the
  gate, which a delayed WRITE cannot.
- WR_EX_AR, with the last-registration problem solved: a guard registration
  outside the guests' lifecycle, or a verified stop-and-drain of every
  excluded incarnation before the last registration leaves. Target restart and
  reservation loss need the same answer.
- A durable intent before the PREEMPT AND ABORT, the certificate after its
  completion is established, and a lost result recovered idempotently, never
  turned into success because the key is later found absent. Completion on an
  absent key fails closed without independent drain evidence.
- A certificate kind of its own (quorum-authorized reservation exclusion),
  never the claim that the loser ended its boot. It records the LUN's
  identity, the victim's host, boot, storage-access incarnation and keys, the
  issuer's key, the vote that authorized it, the fence's result, the
  reservation type and the reservation state observed. The PR generation is
  recorded for diagnosis only: it is no fencing epoch.
- The fence comes before any activity that conflicts with the missing node,
  not only before its replay.
- One guest per ESXi host is an enforced invariant over the whole fencing
  lifetime, across vMotion, HA restart, path failover and reconnect, not a
  recommendation.
- Qualified before it is offered: the host-pause reproduction with queued and
  fresh writes; target-accepted, delayed writes; lost preempt responses and a
  survivor crashing at each intent, certificate and replay boundary; a
  power-off removing a key with I/O outstanding; the last survivor unmounting
  while the victim stays paused; re-admission on the same nexus with old
  commands queued; reconnect, reset, migration, HA restart and accidental
  co-location; target restart and reservation loss.

## What the ruling names for the methods that remain

- `fence=vcenter` is a fence only if a completed power-off ends the guest's
  ability to issue I/O, commands queued below it included. Submitting a
  power-off task, a desired power state, a lost host or a key that disappeared
  is none of that. The vSphere suspend measurement covers that one operation
  and no other.
- `fence=manual` needs a defined, verifiable physical or storage action
  behind the operator's confirmation.
- The emulated compare-and-swap sets a stalled peer's lock aside on the fence
  method's answer that the peer's boot ended, so it is exactly as sound as
  that answer.
