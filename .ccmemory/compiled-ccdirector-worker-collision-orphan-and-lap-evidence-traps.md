---
name: compiled-ccdirector-worker-collision-orphan-and-lap-evidence-traps
description: Assorted rig traps: ccdirector worker collisions/orphans, lap-queue label reuse, preflight/netconsole evidence lookup, clyde sda guest I/O stall laye…
metadata:
  type: feedback
tags: [compiled, ccdirector, ccloop, orphan, netconsole, preflight, lap-queue, sda, blk-wbt, ioprio, trap, assorted]
---

Assorted (merged): rig traps sharing only the lab rig's lap/evidence/ccdirector workflow. Part 1: ccdirector worker identity, orphans and lap-queue label races. Part 2: where lap and node evidence really lives. Part 3: clyde sda guest-root I/O stalls. Absorbs `compiled-sda-io-stall-layers-and-lap-queue-label-reuse-traps` and, through it, `compiled-orphaned-ccdirector-workers-duplicate-items-and-lap-queue-label-races`.

## Part 1: ccdirector worker identity

### Message plus item collides two workers `trap-director-message-plus-new-item-collides-two-workers`
When the director tells a specific worker "do X" by SendMessage and also adds X as a plan item, or revises a done/parked item back to pending, `ccdirector` gives the item to whichever idle worker calls `item next` first, often a different worker. Two sessions then edit the same files.
- Seen twice in one evening: the netconsole oops census revision went to worker-1 while worker-4 (its author) acted on the message; oops-counter-markers went to worker-4 while worker-1 had been told to do it.
- Do instead, pick one channel: either put the work in the plan with full instructions in the item's `what` and send no per-worker message, or message one worker and do NOT create or revert an item.
- If a collision happens anyway: tell the non-holder to stand down and send the holder what it already read or changed.
- Corollary: a parked item can only be re-parked or finished by a worker after the director revises it back to pending. A message alone cannot move it.

### Orphaned worker's `item next` acts under the shared name `trap-orphaned-worker-item-next-acts-under-the-shared-name-and-swallows-revisions`
When ccdirector restarts workers (`worker_exited exit=-15` then `worker_started` in `.ccdirector/events.jsonl`), the old claude session can survive with parent PID 1, keeping `CCDIRECTOR_WORKER=worker-N`. `ccdirector item next` identifies the caller ONLY by that name (`work.next_item(root, worker)` in `ccdirector/work.py`), never checking the wrapper is live. From the orphan, `item next`:
- returns the item the NEW worker-N holds, as `ITEM`, so two sessions work it (mxfs-9c got a peer's item this way, 2026-11-09 16:33Z);
- pops `revision_pending` from that item and saves state, swallowing the director's revision notice before the supervised worker-N reads it.
It never prints NONE while the new worker-N holds an item, so the ccloop criterion "`item next` printed NONE" cannot be met honestly from an orphan.
- Signs: a Read hook says "the director changed your item X" for an item you never held; a peer signs messages with your worker name; `ccdirector status` shows your item under another worker.
- Check: walk `/proc/$PPID/stat` field 4 upward; claude -> 1 means orphan. Never use `ps -e` or `pgrep -f` on clyde.
- Do: make no `item` calls. Grade any run you own and put it on the defect record, then message the new sessions (started together at the restart time). Tell the new worker-N to tell the director you are idle. Answer the Stop hook NO with this reason; never write the marker.
- Provenance: mxfs-d1, 2026-11-09, orphaned 16:57Z while holding caw-mount-purge-chunked-reads; found 18:12Z from the Read hook's "your item departure-lockreq-and-release-all".

### Am I orphaned: read director events for the wrapper pid `trap-orphan-check-read-director-events-for-your-wrapper-pid-not-claude-ppid`
Provenance: worker-2 of ccloop run 49a6d83f, 2026-11-09, item pathload-mutex-estale. A peer said ccdirector gave my item to a "new supervised worker-2". `$PPID` walk showed claude with parent 1 and no ccloop process above it; that alone is ambiguous, and the Stop hook (`ccloop keepgoing` for my run id) kept firing as if the run were alive.
- Decider is `.ccdirector/events.jsonl`: `worker_started worker-N pid=<P>` at batch start, then `worker_exited worker-N exit=-15 released=<your item>` at a director restart means P was your ccloop wrapper and it is gone. A later `worker_started worker-N` with a new pid and `item_claimed` of your item is the supervised holder.
- Cross-check: `.ccloop/runs/<run>/session-*.out` stops growing at the `worker_exited` time.
- After: SendMessage the new holder with hypotheses, queue labels and waiter pids, unverified tree edits, next step. Make no `ccdirector item` calls. Stop your own background waits. The run's Stop hook stays installed after its wrapper dies, so answer each prompt NO in one line and never write the marker. The director's socket path changes on director restart; use ListAgents and ask the new holder to relay. Sessions started in your own batch are likely orphans too.

### Orphaned ccdirector workers duplicate items and labels
Central topic: when `ccdirector start` is run again while an earlier run's workers are alive, the old workers (ccloop parent becomes PID 1) keep working the same items under the same `worker-N` names as the new supervised workers. Two sessions then hold one item, write the same lapq labels and chain duplicate queues.

What happened:
- Run 8c4b8433 vs orphans of d5f39313 (2026-11-09): soak-unlink-shared-name-stall, silent-peer-disk-caw, partition-survivor-park-arm and sustained-io-rig-sda-scheduling each had two sessions. One orphan had a second `lap_queue_chain.sh` waiting to launch lapq_sus2 when lapq_sus1 ended, beside mine. Another overwrote a peer's lapq_spm5 file of the same label. [[trap-orphaned-ccdirector-workers-hold-the-same-item-check-before-rig-work]]
- Run d5f39313's worker-4 (2026-11-08/09): twice another session edited the same item's files and queues -- first an older run's worker-4 already ahead on the item, then a new run's worker-4 that ccdirector handed the same item after a restart. A restarted `ccdirector start` takes back the claimed items and starts fresh workers worker-1..N; `ccdirector status` shows one worker-N line whose status text is whichever session wrote last. [[trap-orphaned-ccdirector-worker-duplicates-a-restarted-runs-worker]]
- worker-3, ccloop run 0c71c9a4 (2026-11-09): a new `ccdirector start` (02:20Z) returned every claimed item and started supervised workers with the same names. Old wrappers kept working with ppid 1. Each in-progress item had two sessions; they collided on lap-queue labels (one Write overwrote a running queue's file), ran duplicate rig queues, and competed for the pool and host preflight. [[trap-orphaned-ccloop-worker-after-ccdirector-restart-duplicates-items]]

Signs:
- A peer writes a queue for the same rows you are running; `.ccdirector/events.jsonl` shows `items_returned` then `item_claimed` for your item by another worker; peers named mxfs-xx started minutes ago work your records. [[trap-orphaned-ccloop-worker-after-ccdirector-restart-duplicates-items]]
- A file you wrote changes on disk with a note signed by your own worker name; a lap queue under your label you did not launch; a peer saying "I launched that chain". [[trap-orphaned-ccdirector-worker-duplicates-a-restarted-runs-worker]]

Before the first rig action on an item:
1. `ListAgents`. Sessions started hours before your own batch are likely orphans of an earlier run.
2. Read the defect record's latest entries: another `worker-N` writing on it within the last hours means someone else holds it.
3. Message the likely holders, naming the item, and wait for an answer before chaining a queue.
4. Find a queue's live chain with `tools/mxfs_pgrep.sh lap_queue_chain`, then `/proc/<pid>/cmdline` per PID. Never `pgrep -f`.
[[trap-orphaned-ccdirector-workers-hold-the-same-item-check-before-rig-work]]

Lineage check (am I an orphan?): walk `$PPID` upward via `/proc/<pid>/stat` field 4 (claude -> code -> ccloop -> ?); never `ps -e`/`pgrep -f` on clyde. A ccloop wrapper whose parent is 1 rather than a live `ccdirector start` is an orphan: the director that would accept its `item done` is gone, `item done` is refused (the claim is the other worker's), and `item next`/`done`/`park` would act under a name a supervised worker holds. [[trap-orphaned-ccdirector-worker-duplicates-a-restarted-runs-worker]] [[trap-orphaned-ccloop-worker-after-ccdirector-restart-duplicates-items]]

What the orphan does:
- Director's ruling: the supervised worker (current run) owns the item; the orphan hands off (hypotheses, queue labels, evidence, unverified edits) and stops. A queue already running is adopted, not duplicated. [[trap-orphaned-ccdirector-workers-hold-the-same-item-check-before-rig-work]]
- Start no new rig work; do not kill or alter running queues (say which are your own children, they die with you); hand the item to the supervised session (ListAgents names; the newest sessions started together are the new run) with hypotheses, queues, evidence paths, unverified tree edits and next step; write the durable parts into the defect record; do not call ccdirector item commands. [[trap-orphaned-ccdirector-worker-duplicates-a-restarted-runs-worker]]
- Do not kill your own wrapper: the ccloop run instructions / session prompt forbid it, whatever a peer asks; leave it to the director. Leave detached queues running. [[trap-orphaned-ccdirector-worker-duplicates-a-restarted-runs-worker]] [[trap-orphaned-ccloop-worker-after-ccdirector-restart-duplicates-items]]

### Lap-queue label reuse overwrites a finished queue [[trap-lap-queue-label-reuse-write-overwrites-finished-queue-file]]
- Lap queue labels are short (drr1, phr1, tdc5 ...) and reused across sessions and workers. Writing `/mxfs/evidence/lapq_<label>.queue` with the Write tool overwrites an existing, already-run queue file without warning (the tool result says "updated" instead of "created" -- the only sign). The run's `.log` / `.out` then sit next to a queue that did not produce them, and the original queue text is not recoverable (evidence store is not in git). Happened 2026-11-08: lapq_drr1.queue (a finished 2026-11-07 3-node queue) overwritten; replaced with a NOTE file, new queue moved to lapq_dmr1.
- Do: before writing a queue, `ls /mxfs/evidence/lapq_<label>.*` (or `ls /mxfs/evidence | grep '^lapq_<label>'`) and pick an unused label; tests/lap_queue.sh also refuses to start when `lapq_<label>.log` exists, so a launch that silently does nothing is the same symptom.

### Lap-queue label race between workers
- Trap: I checked `ls lapq_spm5.*` (nothing), then wrote `/mxfs/evidence/lapq_spm5.queue` about 40 s later. Another session on the same defect wrote and started `lapq_spm5.queue` in between. My Write overwrote its file; the result said "updated" rather than "created", the only sign. Both queues then ran under one label, appending to the same `lapq_spm5.log` and sharing `lapq_spm5_<n>.console`. [[trap-lap-queue-label-race-between-workers-and-director-runs]]
- Cause: more than one ccdirector run live on the tree (d5f39313 from 11 h earlier alongside 8c4b8433); old workers keep queueing on items the new run hands out again ("returned at start; was held by worker-N"); both derive the next label from the same series (spm1, spm2, ...). [[trap-lap-queue-label-race-between-workers-and-director-runs]]
- Apply: give each label a worker- or session-unique part (e.g. `spm5w1`), not just the next number (check `ls lapq_<label>.*` first). After the Write, confirm "created"; "updated" means stop before launching. Before queueing, check `/mxfs/evidence/lapq_*.log` for a live queue on the same defect; if a peer owns it, ask via SendMessage (`ListAgents`). [[trap-lap-queue-label-race-between-workers-and-director-runs]] [[trap-orphaned-ccloop-worker-after-ccdirector-restart-duplicates-items]]
- If two queues collide: kill your own by pid and also the `timeout` process group of its current lap (`ps -o pid,pgid,cmd -C run.sh`). Killing the lap_queue group alone leaves the lap's run.sh running under `timeout`'s own pgid. [[trap-lap-queue-label-race-between-workers-and-director-runs]]

## Part 2: lap and node evidence

### Preflight FAIL lines are in the script's own log `trap-lap-console-preflight-fail-lines-are-in-the-scripts-own-evidence-log`
`scripts/pve_suite_on_kernel.sh` and `tests/pve_san_fresh_cluster.sh` run `scripts/clyde_preflight.sh >> "$L"`, where $L is their own log under /mxfs/evidence (`pve_suite_on_kernel_<label>.log`, `pve_san_fresh_cluster_<label>.log`). The lap console (`/mxfs/evidence/lapq_<label>_<n>.console`) shows only "FAIL: the host-safety preflight failed (...; the lines above)" with nothing above it. Read $L for the failing gate.
- /src is NFS (192.168.1.8:/src). lapq_pvb7 (2026-11-07) ran while /src was unreachable: preflight said "mxfs-clyde-guard.service inactive ... (is /src mounted?)" and `tests/mpath/lib.sh:18` said "cd: /src/mxfs: No such file or directory" (reason=not-on-clyde). A whole queue of seconds-long refusals ending in "QUEUE DONE" measured nothing. Before grading any queue whose laps all ended in a few seconds, check for these two lines.
- /src/mxfs/tests/evidence is no longer the evidence store. Lap queue lines must name /mxfs/evidence/... paths absolutely. lap_queue.sh's log still prints consoles as tests/evidence/..., but the files are in /mxfs/evidence.
- Found by worker-1, ccdirector run fde91c4e, item beat-waits-ctx-lock.

### Unreachable node: read netconsole for an oops before calling it a hang `trap-unreachable-node-read-netconsole-for-an-oops-before-calling-it-a-hang`
D-2CAWMPATH-ALL-LOST-VICTIM-UNREACHABLE-BY-SSH-AND-ITS-LOAD-HUNG was filed as an unattributed "unreachable, load hung" node. The victim's own kernel-log capture was 0 bytes (kmsg_test4_fromnode.gz empty, follow file empty). `/mxfs/evidence/netconsole.log` (the guests' panic channel) held a full MXFS kernel oops at the self-fence: "BUG: kernel NULL pointer dereference, address: 0000000000000090", RIP `xfs_btree_get_block+0x1e` under `mxfs_agifc_audit` <- `xfs_dialloc`. The identical oops was in the same file from a month earlier, with no record.
- Netconsole lines carry no host and no wall time, only each guest's uptime, and only warning-level and higher (pr_info probe lines absent). Attribute an oops by: NCREACH reach markers (`NCREACH-<utc> <node>`, giving node uptime at a known time); the oopsing PID next to a PID the harness logged on that node (e.g. `FOLLOW_STARTED pid=`); interleaved P290/P131 lines naming the node id. Date an old oops from the nearest "-- listener started <utc> --" lines.
- Apply: before rating or diagnosing any node that "stopped answering", "hung" or "did not stop itself", grep netconsole.log for `BUG:|Oops|RIP:.*\[mxfs\]` in its window. Grep it periodically for unrecorded MXFS RIPs; any MXFS oops is a critical record.
- Resolve an oops offset: `objdump -dr` on the pinned `/mxfs/evidence/modules/<ko>` shows a call's callee as a relocation (R_X86_64_PLT32 <sym>-0x4); gdb `info line *(func+0xoff)` maps the offset to source.
- Found by worker-1, ccdirector run fde91c4e, 2026-11-09.

## Part 3: clyde sda guest-root stalls vs SCST LUN load [[trap-blk-ioprio-and-wbt-on-the-shared-sda-guest-roots-vs-scst-luns]]
Measured 2026-11-09 (worker-2, item sustained-io-rig-sda-scheduling; lapq_grm2/grm3/grm4, evidence /mxfs/evidence/guest_root_io/20261109T0*).

Mechanism of the "guest root jbd2 blocked >30 s" stalls: the guests' qcow2 images and the pool LUN files share sda (owner's choice; never move them). SCST's vdisk_fileio issues O_DIRECT commands, and blk-wbt never throttles those. They hold sda's latency far past wbt's 2 ms target, so wbt scales its sync-write-back depth down to 1. QEMU's fdatasync of a guest image (buffered write-back) then waits in `rq_qos_wait<wbt_wait` for tens of seconds. The guest's jbd2 hangs, and so does sustained_io's kernel-log oracle. This happens with NO MeshXFS loaded: a 16-node raw-LUN lap hung 15/16 guests.

- Trap 1: io.prio.class does not inherit. blk-ioprio takes a bio's policy from the bio's OWN cgroup only (`block/blk-ioprio.c` blkcg_set_ioprio, per-cgroup prio_policy default no-change). Writing `machine.slice/io.prio.class` did nothing, because QEMU runs in `machine.slice/machine-qemu-*.scope/libvirt/{emulator,vcpuN}`. An A/B arm built that way is vacuous. Check mq-deadline's per-class counters (`/sys/kernel/debug/block/sda/sched/queued` and `owned_by_driver`: rt be idle) to confirm requests reach the class. Even written to every cgroup, RT priority cannot help: wbt holds the bio before the scheduler sees it (measured: 732/868 samples still in wbt_wait).
- Trap 2: after wbt off, the wait moves to the scheduler tags. With wbt_lat_usec=0 the hangs went (0/0), but QEMU's bios then waited in blk_mq_get_tag. sda has nr_requests=64 (2 x device queue depth 32). SCST's pool devices run vdisk_fileio **async=1**, so its outstanding commands are bounded by the initiators' iSCSI windows (QueuedCommands 32 per session), not by threads_num=8. That is ~32 per node under iodepth 32, ~512 at 16 nodes. Counting "8 threads x initiators" undercounts; read `async` first.
- Technique, census of D-state stacks: sample the D-state QEMU threads' `/proc/<pid>/task/*/stack` once a second (pid from `/run/libvirt/qemu/<dom>.pid`, never a process scan; tests/guest_root_io_host_sampler.sh), then count the wait sites (tests/guest_root_io_grade.py GRIO_QSTACK). One lap names the layer holding the I/O: wbt, sched tag, write-back, flush, or XFS log. Latency numbers alone cannot tell them apart.
- tools/rig_sda_io.sh (profiles guests-rt, no-wbt, deep-queue; revert; history in /mxfs/evidence/rig_sda_io.history) holds the settings. Every toggle is host-wide and confounds every other lane on sda: announce it, log it, revert it.
