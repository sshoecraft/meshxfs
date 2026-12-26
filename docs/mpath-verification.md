# What "verified" means for the mpath attachment

A configuration on the `mpath` attachment (`<nodes>/<class>/<method>/mpath`) is
released only when everything in this document has passed on the build being
released. Passing the ordinary suite on a multipath map with every path healthy
proves that MeshXFS works *through* dm-multipath. It does not prove multipath, whose
whole purpose is what happens when a path is lost. A site that is told `mpath`
works will pull a cable on day one; this is the list of things that must have
been done to them first.

The three must-haves order every verdict below: no corruption, no node or host
crash or hang, then pace.

## 1. The topology under test

A path is only a path if it can fail alone.

- **T1. One NIC, one network and one target portal per path.** Every node has a
  storage NIC per path, each on its own layer-2 network and subnet, each
  reaching its own portal of the target. Two portals reached over one NIC are
  one path with two names and verify nothing here.
- **T2. The storage networks are not the cluster network.** Lock traffic
  (`net/mesh`), discovery and the harness's own control channel ride a separate
  NIC, so that removing a storage path removes exactly that and a result cannot
  be confused with a cluster partition.
- **T3. The map is assembled by multipathd** from the paths the node logged in
  on, and the filesystem is mounted on the map, never on a path device.
- **T4. The settings under test are written down and are the ones a site is
  told to use.** They decide every outcome below, so they are part of the
  claim: `tools/mpath_settings.sh` is the single source for the multipath and
  iSCSI initiator settings the rig applies, and the release ships the same
  text as its recommended configuration. A site running other settings is
  outside what was verified.

**The one rule the settings must satisfy:** the longest time a node's I/O can
stall when a path is lost (path-failure detection, plus the transport's
recovery timeout, plus multipath's switch) must be well under MeshXFS's death
window, the time after which peers declare a silent node dead and fence it.
A stall longer than that turns a survivable path loss into a fenced node.
The harness measures the stall and fails a row on it; it is not assumed.

What the rig cannot provide, and what is therefore **not** claimed: two
independent *targets* or storage controllers (both portals are one target on
one host), Fibre Channel or SAS transports, and more than two paths.

## 2. The baseline

- **B1.** The full suite (`tests/suite/manifest`, every row that applies) passes
  on the map, as for any attachment.
- **B2.** The run's own log records that every node's mount sat on a multipath
  map with at least two active paths at prep and at the end of the board
  (`run.sh`), and a board that ends otherwise fails.

## 3. Path-fault rows

Every row below runs under load on **every** node: fsynced file writes whose
content is checksummed, metadata churn (create, rename, unlink), and a
cross-node workload in shared directories and shared files, so the lock manager
is busy when the fault lands. A fault is injected from outside the node, at the
link (the hypervisor's `domif-setlink` here; a switch port or cable on
hardware), so the node sees what it would see in production.

Every row requires all of these unless it says otherwise:

- no I/O error returned to any application on any node;
- no node shut down, withdrawn, fenced or declared dead; membership stays at N;
- the measured I/O stall on the faulted node is under the bound in section 1;
- afterwards, every acknowledged file reads back with its checksum from a node
  other than the one that wrote it, and a cold `chk_mxfs` is clean;
- no kernel BUG, oops, hung task or lockdep report on any node or on the host.

| row | fault | what it proves beyond the common requirements |
|---|---|---|
| **F1 failover** | one path down on one node | I/O moves to the other path |
| **F2 path recovery and failback usability** | restore it; once multipathd reports it active again, take the *other* path down | the returned path actually carries I/O, and the node's reservation key is honoured on it — a path that came back unregistered would be refused here |
| **F3 fabric loss** | one whole storage network down (that path on every node at once), restore, then the other network | the common production failure: a switch or fabric dies and every node fails over together |
| **F4 flap** | one path down and up repeatedly, faster than the path checker settles | no error, no fence and no leak from repeated failover and reinstatement |
| **F5 fence while degraded** | node A is on one path; node B is killed | A fences B, replays B's journal and loses nothing, through its one remaining path |
| **F6 fenced node's dead path returns** | node B has one path down, then is frozen and fenced by its peers; its path is restored; B is thawed | B is refused on **both** paths, including the one that was down when the fence was issued: no write of B's reaches the platter after the fence, and B stops rather than hanging |
| **F7 all paths lost** | every path down on one node for longer than the death window, then restored | containment: that node is fenced and stops; the others continue; whatever the node had queued is refused when the paths return; after a remount it rejoins |
| **F8 mount and unmount while degraded** | mount with one path down; restore; unmount, mount on both; unmount with a different path down | a node can join and leave on one path, registers the path that returns during the mount (the late-path fill) without a refused write and runs on both paths again, has both paths at its next mount, and leaves no registration behind on a path that was down at unmount |
| **F9 lock command applied, answer lost** (`disk/caw`) | on one node, the target's replies on one path are dropped while the node's commands still arrive, under lock traffic, until the path fails; the path is restored and the same is done on the other path; then, with both paths up, the node is told to treat the answers of its next 40 applied lock swaps as lost | the deliberate form of the hazard described below: a COMPARE AND WRITE that the target applied and the node never heard about is sent again. The dropped replies are the real fault and catch whatever command is in flight; measured, that is the slot read which precedes every swap, not the swap. So the row also puts the lost answer exactly where the fault would have to (a test-only module parameter): the swap is applied on the platter the peers are using, reported to the retry as a transport error, and sent again. The row counts the resends that met their own write and fails if there were none, and fails unless every injected loss ended as either "met its own write" or "a peer had written since". Both paths are muted in turn because the lock commands travel on one path at a time and the row does not assume which |
| **F10 a peer withdraws** | a node shuts its filesystem down and unmounts; then the same with every survivor on one path | the others recover a node that left without being killed, on two paths and on one, and it joins again. Each recovery must be certified: by a PREEMPT AND ABORT naming the withdrawn node's registration when its key is still on the target (what the unmount of a shut-down filesystem leaves, as measured), or, when the key is already gone and one node survives, by a witnessed reset of the logical unit, which that node may issue only as the sole registrant. The reset's own admission on a key registered once per path is measured by `tests/lu_reset_admit_gate.sh` and `tests/lu_reset_fence.sh` on the `mpath` attachment |

**F2 is path reinstatement, not automatic failback.** With the settings under
test (`failback manual`) multipath keeps I/O where it is when a path returns.
F2 proves the sequence that matters to a site: a failed path returns, becomes
usable, and carries the I/O when the path that survived fails in turn. It does
not test multipath moving I/O back to a preferred path group on its own
(`failback immediate` with path priorities, as on an ALUA array): the rig's two
paths have equal priority, so there is no preferred group to fail back to, and
that behaviour is not claimed.

**The stall is measured, not assumed.** For every fault the harness records
T0, when the link was taken down; T1, the last operation that completed before
the stall; and T2, the first that completed after it. The stall is T2 - T1, per
node and per fault, and every value is kept in the row's evidence so the
distribution across runs is regression data. The bound in section 1 is the
verdict; the expected figure from the settings is only a prediction.

**A node that has lost every path says so (F7).** Its beats do not fail, they
stand queued: with the settings of T4 multipath fails I/O only `no_path_retry`
intervals after the last path is gone, about 26 s after the loss at the 2 s
timescale (35 s at the 5 s one this was first measured with), by which time
the node's own authority lease (8 s at the 12 s window; 30 s at the 34 s window
SCSI used then) has already suspended and closed. Its peers could only learn of the loss by waiting
out the death window, and
every one of their operations that needs a lock the node held waited with
them. The node is still a corosync member, though, and that network is the one
it did not lose. So a survivor whose own beats land, after three checks of a
live peer's stamp standing still, asks that node over corosync (the
`mxfs-boot` CPG group `mxfs_quorumd` already uses) whether it has lost the
LUN. The node closes its authority on that ask only when every SCSI path to the
LUN is offline by its transport's own verdict and its beat has not landed for
6 s; it then announces the close, and a survivor that hears it for that exact
node and incarnation declares the death without the rest of the window. The
close is what the window exists to wait for, so nothing is inferred from the
clock; whatever the node had already submitted is stopped by the fence, which
still has to prove exclusion on the target, exactly as after a lease expiry.
The ask is what keeps this from unmounting the cluster when the target itself
restarts: then every path of every host is offline, nobody's beats land, and
nobody asks. The cost is a node that loses both paths for between ~15 s and
the 30 s its lease would have ridden out, while its peers keep theirs: it now
stops at the ask instead of carrying on when the paths return.

F5-F8 and F10 exist because fencing is per path. A SCSI persistent reservation is held
per initiator-target nexus, and a multipathed node has one nexus per path. Every
way a path can be absent at the moment a registration is made, preempted or
retired is a way for the fence to have a hole in it.

**How a node's registrations follow its paths.** MeshXFS registers its key on each
path separately at mount; one path that answers is enough. A path that was
absent then (down, or not yet logged in), or whose registration the
abandoned-write fence removed when the path failed, holds no registration when
it answers, and the node's reservation worker registers it (the late-path
fill, `P-PR-PATH-FILLED`). A registration made after mount is a registration
made while a peer may fence the node: a REGISTER that timed out at the
initiator can still execute after a peer's PREEMPT AND ABORT, whose abort does
not reach a nexus that held no registration, and put the fenced key back on its
nexus, where no READ KEYS can tell it from a registration that preceded the
fence. So the fill registers only under three guards:

- **The bound.** The REGISTER is issued only if its command timeout ends before
  the earliest time a peer may fence the node, read from its last landed
  heartbeat (`P-PR-PATH-FILL-DEFERRED` otherwise).
- **The hold.** The path is drained and held to the fill's own commands from
  before the REGISTER until its outcome is known, so nothing of the node is
  queued on that nexus behind a REGISTER that executes late.
- **The quarantine.** A path whose REGISTER, or the unregister that undoes it,
  has no known outcome is taken offline and its SCSI device removed
  (`P-PR-PATH-QUARANTINED`, `P-PR-PATH-QUARANTINE-REMOVED`); a device that comes
  back at that address is quarantined again, never adopted.

The registration is kept only if READ KEYS then shows the key on another nexus
as well: a fence between the two reads would have removed the others, so this
registration preceded any fence and a later fence removes it too. A late
REGISTER can therefore restore the fenced key only on a nexus the node sends
nothing through again. A kernel that cannot hold the path (before 5.11) takes
a late path offline for the rest of the mount instead (`P-PR-PATH-LATE-OFFLINE`).
A path whose registration outlived its session (an iSCSI session recovered with
the same ISID) is verified with a REGISTER whose reservation key is the node's
own, which an unregistered nexus refuses, so it creates nothing; it is counted
and used. `pr_fill_register=0` takes every late path offline for the rest of
the mount instead (the same-build control); the node then runs on the paths it
registered at mount, and loses its storage if the path it mounted on fails
before it remounts. At unmount a path that cannot be reached is retired from
one that can: PREEMPT naming the node's own key removes it from every other
nexus, and the unmount is complete only when the key table no longer shows the
key.

**The paths a collapse takes the key from.** When a path is lost, the
abandoned-write fence keeps the node's key on one nexus and removes it from
every other. The lost path is usually blocked by its transport at that moment
and still active in dm-multipath, which hears nothing from a blocked device. A
session that recovers before its replacement timeout would put the path back to
work without a registration, and multipath would send writes down it. So the
round gates each such path before it removes the key (`blk_set_pm_only`:
multipath's request is refused and goes to another path, with no error and no
wait) and takes it offline after (`P-MPF-LOST-PATH-GATED`: what was already
queued in the path is rejected and sent down another). The fill holds the
path, registers it under the guards above, counts it, and only then puts it back
in service (`P-PR-LOST-PATH-RETURNED`). The gate makes callers that wait, iscsid
among them, wait in the block layer, so every three seconds it opens for 100 ms
with the path offline and what waited is rejected (`P-PR-LOST-GATE-PAUSED`,
said once per loss). A path this node has lost carries none of its writes, so
the fill's own failed commands on it start no round. `mp_collapse_gate_lost=0` leaves the lost path as its
transport has it (the same-build control).

**A registration the target lists and does not honour yet.** READ KEYS shows
that a key is registered, not that the path that asked holds it. A target may
link a new registration to the per-session record of the session the path had
before its relogin (SCST does, until that session is torn down), and refuses the
new session meanwhile. So the fill counts a path only once the path itself
answers with the key, and parks it as a lost path until then
(`P-PR-PATH-FILL-UNPROVEN`; `pr_fill_prove=0` is the control). For the same
reason a registered path's RESERVATION CONFLICT is not a fence by itself. A
peer's PREEMPT removes the node's key from every nexus, and nothing registers
such a path again, so the refusal is a fence only if no other registered path
answers with the key after it (`P-PR-KNOWN-PATH-UNRECOGNISED` otherwise;
`mp_fence_conflict_ask=0` is the control). Counting the key in READ KEYS would
not do: a late REGISTER of the node's own is listed too.

What this does not close, stated so it is not assumed: for a path that no
collapse took the key from (it was down at mount, or logged in since), between
its being put in the map by multipathd and the worker registering it (the
worker looks twice a second), a write routed to that path is refused by the
reservation, which multipath does not treat as a path failure. Under the
settings of T4 I/O moves to a returned path only when the path in use fails, so
this needs a second path failure inside that half second; the node then stops,
without corrupting anything.

**The sole registrant, on more than one path.** A survivor that must recover a
node whose key is already absent has nothing to preempt, and proves the dead
node's accepted writes are gone with a LOGICAL UNIT RESET. It may issue one
only when it is the only registrant, because the reset ends every initiator's
in-flight work on the unit. With one registration per path, "only registrant"
is established per registration: a RESERVE matching the reservation already in
force changes nothing and is answered GOOD only by a nexus that holds the key,
so one sent down each path counts the registrations that are this node's, and
the count must equal the number the target lists. A registration on a path
that is down cannot be asked. When exactly one path answers, the node removes
its key from every other nexus (PREEMPT of its own key, as at unmount) and
proceeds as a single-path node; the paths it dropped are taken offline as late
paths when they return, with the residual above, and are in service again from
its next mount.
The reset is sent through one path's session, chosen among the paths of the
one multipath map that are logged in; it ends this node's own in-flight
commands on every path, and the node does not replay until a write issued
after the reset has landed inside its authority lease.

The node's key is not handed to multipathd (its `reservation_key` feature
registers a returning path by itself): that registration knows nothing of the
authority lease and is never checked afterwards.

**`disk/caw` adds one hazard to every row above.** A COMPARE AND WRITE that was
in flight when its path died has an unknown outcome: the target may have applied
it before the path failed. MeshXFS sends its lock commands down one path of the
map itself (a SCSI command of this kind cannot be carried through the
multipath device), so dm-multipath never resends one; the lock manager does,
down a surviving path, and a command that had already succeeded then reports
MISCOMPARE against its own write. The lock manager has to recognise its own
completed swap and neither lose the lock nor grant it twice. So on `disk/caw` the load in every row
includes a mutual-exclusion witness across nodes, and a double grant or a lost
lock is a failure of that row. Random timing reaches that window only
sometimes; F9 reaches it on purpose.

## 4. Where it must pass

- **Every node count and both lock managers the release names**: F1-F10 are
  suite rows on the `mpath` columns, so a configuration's board cannot be green
  without them.
- **Per platform.** The multipath stack is the platform's (multipath-tools,
  the initiator, the kernel's dm-multipath), and its defaults differ between
  distributions. A platform is listed for `mpath` only when the packaged build
  has passed F1, F2 and F6 on that platform's own nodes, on two paths. A
  platform where that has not run is listed for `direct` only.

## 5. What a release then claims

Exactly this, and the README says it in these terms: the node counts, lock
managers, platforms and kernels on which sections 2-4 passed; iSCSI; two paths
on separate networks to one target; the settings of T4. It names what was not
tested (a second target or controller, FC/SAS, more than two paths, other
settings) rather than leaving it to be assumed.
