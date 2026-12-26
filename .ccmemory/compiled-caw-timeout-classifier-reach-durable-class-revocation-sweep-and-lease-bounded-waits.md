---
name: compiled-caw-timeout-classifier-reach-durable-class-revocation-sweep-and-lease-bounded-waits
description: Assorted: CAW 3x480s classifier, lease waits, revocation sweep, bash-c briefs, DLM kmsg lock table, publish drain, dead dentry.c, gate/vacuity traps
metadata:
  type: feedback
tags: [compiled, caw, dlm, tcp, timeouts, authority-lease, fence-kind, trap, technique, delegation, bash-c, vacuity, jdt, kmsg, lock-table, mxfs, publish-drain, d_revalidate, harness, gates]
---

Assorted group (no single topic), merged from two compiled articles: the CAW timeout, revocation and delegation lessons already here, plus `compiled-read-dlm-lock-table-from-master-kmsg` (a DLM diagnosis technique, two MXFS code-location traps, gate/probe/harness-assertion traps). Common thread: a bound, gate, instrument or verdict that looks like the single point of control is not, and the check has to sit where the decision is actually made.

## Timeouts: measure the real number of attempts, and do not invent one

- `trap-the-caw-timeout-classifier-runs-only-after-three-480s-attempts` (0.89.92). On CAW, `MXFS_CAW_WAIT_HARDCAP_MS` (480 s) bounds ONE attempt; `mxfs_dlm_ilock_begin` makes three. The defect record claimed the classifier (P-LKWAIT-LIVE) is reached at PAUSE_MS > 480 s. Measured wrong: at a 540 s holder pause attempt 1 timed out at 480061 ms and attempt 2 was granted at 547 s, classifier never reached (caw0912_s2). Only at 1560 s did all three attempts time out and park the wait with P-LKWAIT-LIVE (caw0912_s3). A lap meant to exercise the post-budget classifier on CAW needs a pause past 3 x hardcap = 1440 s; TCP's equivalent is 3 x 60 x 1 s = 180 s. A lap that passes at 540 s measured the retry, not the classifier.

- `technique-a-wait-whose-only-exits-are-the-event-and-the-lease-closing-itself-needs-no-timeout-constant` (0.89.32, `mxfs_v5_dlm_lu_reset_barrier()` in `dlm/v5_mount.c`). The post-LU-reset barrier waits for a heartbeat issued after the reset (`last_ok_ms > reset_issued_ms`) and has exactly two exits: the beat landed, or `mxfs_disklock_authority_ok()` returned false because the lease closed itself at point of use. No timeout parameter, and none may be added: shorter than the lease refuses a node still holding authority; longer asserts liveness past the point peers may reassign the resource. The single-outstanding synchronous CAW heartbeat also means a fresh beat cannot land until the stranded one resolves, so observing it proves convergence with no drain or generation filter. Rule: when the awaited event renews a lease checked at use rather than by timer, the lease is the timeout. Measured in `tests/lu_reset_barrier.sh` s103b: held at 2523 ms healthy, held after 12598 ms with beat paused under the lease, refused after 28228 ms paused past it.

## Revocation: sweep the field, not the classifier

- `trap-revoking-a-durable-class-misses-the-reader-that-reads-the-field-directly-instead-of-asking-the-classifier` (s85). `mxfs_fence_durable_kind_supported` is the single classifier (0.89.17), but revoking fence kind 17 missed a reader in `dlm/v5_mount.c` (reached from `xfs/xfs_log.c`) that compared `desc.fence_kind == MXFS_FENCE_KIND_SINGLE_NODE_EXCLUSIVE` directly. It feeds `l_mxfs_untagged_authorized`, replay's widest permission, so an older build's durable kind-17 certificate would still unlock untagged replay. The direct comparison is camouflaged: grepping the enum name hits ~20 comments, the name table and help text, while compliant readers contain the classifier name. Sweep with `grep -rn "fence_kind ==\|cert_kind ==\|->fence_kind" --include=*.c .`; every hit is a decision made without the classifier. Same for any durable enum with a central interpreter (`stage`, `retire_basis`, `domain_kind`). A revocation is atomic across readers or it is not one, so the sweep completes before the change lands; the matrix arm that forges the class passes whether or not this reader was fixed because it exercises the claim gate, not the untagged-replay gate.

## Delegation and verdict traps (folded from `compiled-delegated-brief-and-vacuity-verdict-traps`)

Two feedback lessons about what a turn should have known before accepting a delegated or graded result.

### Every delegated brief carries the no-`bash -c` line, read-only scouts included
Source: `feedback-every-delegated-brief-carries-the-no-bash-c-line-even-for-read-only-scouts`

- Failure: a scout briefed only "read-only, no git, no pgrep" built its survey as `timeout 60 bash -c '...for n in ...; do ... done'` piped to a scratchpad file. Claude Code raised "This shell -c script runs rm and could not be checked" and stalled the unattended run. The owner answered "dont do this again".
- The rule already existed (compiled-ccloop-keepgoing-stop-hook-vs-agent-waits, permission prompts section), but the brief left it out, and a subagent sees only its brief.
- Apply:
  - Every Agent brief that may run shell, read-only scouts, miners and log-sweepers included, carries verbatim: "Do not write shell functions or `bash -c` / `sh -c` programs; run each command as its own plain Bash call, or write a script under the session scratchpad and run that by path."
  - Ask for per-file loops as separate plain commands or a scratchpad script, never an inline multi-line loop.

### A vacuity rule keyed on one node's probe lines hides a stall reached through the peer
Source: `trap-a-vacuity-rule-keyed-on-one-nodes-probe-lines-hides-a-stall-reached-through-the-peer`

- Failure: `join_during_takeover.sh` ARM=stall graded lap jsp191 (lane g2_a19 step 14) `RESULT: VACUOUS stage=no-transition` because B logged no P960-AUTH-TRANSITION line of its own.
- The same lap printed `max_stall_ms=90007` for B's mount: A's join prepare met the held pass on the SB summary lock's page, A's watchdog failed it twice (P960-AUTH-TRANSITION-STALLED, P-JOIN-PREPARE-RETRY), and B sat in its settle gate (P-SETTLE-GATE-REFUSED at 60 s, then P1-AGWAIT) for 86.5 s.
- The vacuity rule overrode three FAILs and the 86.5 s mount went unrecorded for a session; recorded later as D-JOINER-MOUNT-RETRIES-AG0-WITHOUT-BOUND-WHILE-THE-INCUMBENT-CANNOT-JOIN.
- Apply:
  - Before accepting a VACUOUS or UNMEASURED verdict, read the lap's own timed operations (`max_stall_ms=`, `ms=` lines) and both nodes' logs for the hazard reached by another route; a VACUOUS lap with a timed operation over stall_limit_s is a finding, not nothing.
  - When a vacuity rule names one node's probe lines, check whether the hazard can reach the measured operation through the other node (here the incumbent's stalled prepare held the joiner at its settle gate).
  - When a record's next step says "still does not reach the case", re-read the lap output lines above its RESULT line first.

## Reading a TCP DLM master's lock table from its followed kmsg

Source: `compiled-read-dlm-lock-table-from-master-kmsg` Part 1, from `technique-read-a-masters-lock-table-from-its-followed-debug-lines`. Central topic: diagnosing what a stuck DLM wait waits on when no lock-table dump exists.

### Why this technique
- MXFS has no debugfs dump of the DLM lock table, and a lap's nodes are often powered off before anyone thinks to look.
- The table is still recoverable from the MASTER's own followed /dev/kmsg, because on rig nodes the `mxfs_pal_log` DEBUG lines are printed. They all share the one dynamic-debug format "%s%pV" in `pal/linux/kern.c` `mxfs_pal_vlog`, so they are on or off together; DLM_TRACE lines in a log prove they were on.

### What to grep, on the node that MASTERS the stuck resource
Find the master from its own `P-RBLK-DENY-LOCAL` / "we=" lines, or whichever node's log has `P-LKTIMEOUT-HOLDER` for that ino.
- `P-LKTIMEOUT-HOLDER type= ino= holder=<node> hmode= hstate= held_ms= queued_ms= (we= req=)`: every entry on the resource when a LOCAL wait times out. hstate: 1 WAITING, 2 GRANTED, 3 CONVERTING, 4 BLOCKED (`include/mxfs/mxfs_dlm.h:251-255`).
- `P6-FAIRQ site=local|remote ... behind waiter=<owner> wmode=`: a request held by the arrival FIFO barrier (`find_conflicting_waiter`), naming the older waiter.
- `P958-ACQ-RETX ... entry and queue position kept`: a remote re-send of a queued wait answered QUEUED without being decided again.

### Pitfalls
- Node ids change per mount within one boot: map id -> host from that boot's `MXFS-MEMBERSHIP local=<id>` / `P290-AUTH-ADMITTED node <id>` lines on each node.
- Each node's kmsg usec is its own boot clock; never compare across nodes.

### Worked case (2026-10-24, D-8NETMESH-RECOVERY-BLOCKED-LEAVES-QUEUED-SURVIVOR-ACQUIRES-PARKED-FOREVER)
Survivors parked "forever" looked like waiting on a dead node's grant. The master's `P-LKTIMEOUT-HOLDER` showed the dead node held a COMPATIBLE PR, and the survivors' PR waits were held only by the master's own older EX wait, which was later denied and freed; `P958-ACQ-RETX` showed the re-sends were then kept, never re-decided. Without these lines the wrong fix (deny on blocked holder) would have been written.

### How to apply
Before concluding what a stuck wait waits on, find the master and read these three lines around the stall; keep the kmsg followed into a file for the whole lap (the ring rotates).

## MXFS code-location traps (from `compiled-mxfs-publish-drain-and-dead-dentry-traps`, carried by `compiled-read-dlm-lock-table-from-master-kmsg`)

Two unrelated traps: reusing or editing the wrong code path (a primitive from the wrong arm; a file that is not built).

### Publish drain: never demote a non-routed child after a failed claim
Source: `trap-publish-drain-demote-without-grant-wedges-on-claim-write-guard`
- In `xfs/xfs_mxfs_publish.c` the routed arm (CAW inode-cluster) demotes each popped child in the drain worker (`bast_process`: writeback, durable dinode, local NL). Legal there only because a routed inode's grant is on the cluster resource.
- A NON-routed child (every TCP inode, CAW directories) may not have its live core written home without its own grant: `pal/linux/xfs_buf.c` `pub_claim_write_guard` masks the slot (`P-PUB-CLAIM-WRITE-MASKED`) while the child is on `m_mxfs_pubclaim_list`, because a peer may still hold the number's previous life.
- How it bit (0.90.131, D-SURVIVOR-DEFERRED-PUBLISH-EX-CLAIM-FAILS...): a fallback that demoted a non-routed child after its claim failed looped forever on the masked flush: 2000 `P-PUB-CLAIM-WRITE-MASKED` lines from `mxfsaild` in under a second, the drain worker and the peer's `ls` stuck, 10 D-state tasks on the creator (`tests/evidence/pcf1.console`, sibling build A84ED974BF5C12C8C151F20).
- Ending the pubclaim tracking first would unmask the write but put a core home with no grant, which the guard forbids.
- Rule: after a failed non-routed claim the only legal moves are to keep the claim in flight and ask again (`pub_claim_retry`) or keep the child unpublished; never write it home. Before reusing a primitive from the routed arm on the non-routed arm, check the `i_dlm_routed_iclus` gates in `xfs_buf.c`.

### `xfs/xfs_mxfs_dentry.c` is not compiled; live d_revalidate is in pal/linux/xfs_super.c
Source: `trap-xfs-mxfs-dentry-c-is-dead-code-live-drevalidate-in-pal-xfs-super`
- `xfs/xfs_mxfs_dentry.c` defines a `mxfs_drevalidate` and `mxfs_dentry_operations`, but no Kbuild/Makefile line builds it.
- The dentry operations the module installs (`set_default_d_op` / `sb->s_d_op`) are the static `mxfs_dentry_operations` in `pal/linux/xfs_super.c` (~line 4700); its `mxfs_drevalidate` (~4150-4690) is the live one.
- The live function already drops a dentry whose inode carries `i_dlm_stale`, `XFS_ISTALE_CAW` or `MXFS_IF_INCARN_STALE` ahead of every fast path, then has the epoch and affine fast paths and the GENMISS / RESURRECT / TYPEMISS platter checks (all gated on the child's cached grant being NL).
- How it bit: a fix written into the dentry.c copy built into a module whose srcversion was identical to the build without it, and `tools/sibling_sync.sh <dir> <marker>` reported `marker=MISSING`. The hypothesis it was meant to test (d_revalidate approving a poisoned dentry) was also false, since the live function already handles that case.
- Before changing VFS-facing behaviour, confirm the file is in the build (`grep -rn <file-stem> Kbuild Makefile*`) and pass a marker string to `sibling_sync.sh` so a missing change shows as `marker=MISSING`.

## Gates, probes and harness assertions that report something other than what the code did (absorbed from `compiled-gate-verdict-propagation-and-harness-measurement-vacuity-traps`, carried by `compiled-read-dlm-lock-table-from-master-kmsg`)

Seven traps: the gate, instrument or assertion names or reads one thing while the mechanism did another, and nothing warns. Code compiles, logs look healthy, a lap prints clean or FAIL. Grouped by where the lie enters.

### 1. A gate's answer is collapsed or destroyed
Sources: `trap-truth-testing-a-gate-that-returns-a-verdict-rewrites-every-verdict-into-one-errno`, `trap-a-revisit-gate-keyed-on-volatile-state-that-the-same-function-overwrites-fires-exactly-once`
- **Truth-testing a verdict gate.** `mxfs_inode_incarn_estale()` answered only 0/-ESTALE until 0.74.0, then also -EIO (RECOVERY_BLOCKED covers the inode, quarantined victim domain). Twelve gates in `pal/linux/xfs_file.c` still did `if (gate(ip)) return -ESTALE;`, rewriting every -EIO into "Stale file handle". Lap s7a_realignB_l1 showed 13/40 and 17/40 reads ESTALE in 3-5 ms with zero poison probes; the ten P-RBLK-COVERS-DEAD-MASTER refusals named exactly the first ten ESTALE'd files. The iomap and fsync gates, written later, already propagated. Fixed in 0.90.14, verified by s8a_realignB_l1 (every read 0 or EIO).
  - A helper returning an errno is propagated (`rc = gate(ip); if (rc) return rc;`). Truth-test only where the caller cannot return an errno (fault handler), and say so at the site.
  - When a gate gains a verdict, grep every caller for `if (gate(` and fix them in the same change. Reading the gate shows what it returns; reading its callers shows what the user sees.
  - A fail-fast lap must assert the errno class (0 or EIO), not just "returned quickly".
- **Revisit gate keyed on volatile state the same function overwrites.** The fencing revisit gate read the in-core `CERT_UNRECORDED` reason, then the acquire path fell through to record generic `NO_CERTIFICATE` over it. `NO_CERTIFICATE` is implied by `CERT_UNRECORDED`, not an alternative; writing the implication over the cause destroyed the state. `tests/fence_cert_publish.sh <label> spent` (2/tcp): 6 `P238-FENCE-HOLDER-STATE` visits, 1 `P238-FENCE-RESUME`, 0 `RESUME-BOOTLIVE`, and the returning peer got MOUNT_RC=32. The second arm of the gate (`MAY_HAVE_RUN`) was never armed because the sole-survivor exclusive-write gate submits no command needing a durable pre-submission boundary, so the gate rested wholly on the in-core half.
  - A periodic revisit that "looks and does nothing": count visits and actions separately (6 visits / 1 action differs from 0 visits). Find every writer of the state the gate reads (grep the setter, not the enum). Ask whether the two values are alternatives or one implies the other.
  - Fix (0.89.14): a standing `CERT_UNRECORDED` for the same victim is kept when a generic `NO_CERTIFICATE` is recorded, refreshing only liveness fields. Stronger shape not yet done: carry "proved but unpublished" on the on-disk descriptor. A gate keyed on the in-memory accelerator alone is not crash-closed.

### 2. The instrument cannot distinguish "clean" from "never reached"
Source: `trap-a-silent-instrument-and-a-clean-system-are-the-same-observation`
- A probe that logs only on the failing path makes "no failure" and "never reached" identical. `v5_tcp_release_gate()` printed `P-TCP-RELEASE-POISONED` only on refusal, so D-0945 was reasoned about for a session without an on-demand reproduction. Fix: fire on both arms of the knob (`P945-INO-FREE-RELEASE ino=N poisoned=1 gated=0|1`); it fired on 2 of 6 laps, so 4 would have been miscounted as correct. A lap that never took the route reports "not exercised".
- The choke-point census `P945-RELEASE-WHILE-POISONED` (0.75.115) returned zero over ten death laps. A dead probe (wrong `cb_data`, unregistered callback, branch not taken in this config) also returns zero. `tests/d0945_chokepoint_positive_control.sh` uses an existing 0644 knob (`poison_gate_ino_free=1` must be silent, `=0` must fire) so both arms have a defined right answer in one run.
- Before a zero count becomes evidence, prove the instrument can produce a non-zero one, in the same run. A negative can be false in the kernel, not only in a subagent's report.
- Related: `agmeta_shutdown_retire.sh` scored the injected death by grepping log-error text, so a shutdown via a different route scored "no shutdown" and buried D-0946 for a session; assert the unexpected route explicitly. Files `tests/evidence/<lap>/*.txt` are dmesg tails carrying earlier laps and boots (16 ATOMIC-SKIPs counted against a driver score of 0); they are not windowed to the lap.

### 3. The assertion names one of several identities
Source: `trap-a-refusal-with-three-log-names-fails-a-lap-when-the-assertion-cites-only-one`
- The recovery-blocked refusal in `dlm/dlm.c` prints as `P240-RBLK-EIO-ABORT` (acquire path), `P-RBLK-COVERS-DEAD-MASTER` (entry gate, resource mastered by the blocked node) or `P-RBLK-COVERS-DEAD-HOLDER` (entry gate, merely held). Which fires depends on which node masters the inode and changes lap to lap. Lap s75b: two probes returned real EIO, the assertion `P240-RBLK-EIO-ABORT >= 1` read 0 and FAILed. Sum every name the mechanism can print and report the breakdown (`acquire-abort=0 entry-gate-dead-master=2 entry-gate-dead-holder=0`). An assertion citing one identity fails exactly when the mechanism took its other branch.

### 4. The harness arranges the wrong site (D-0958, fallible-acquire laps)
Sources: `trap-a-direct-write-with-a-cached-pr-sends-its-timestamp-ex-first-and-a-shell-park-cannot-open-o-direct`, `trap-a-cached-pr-is-not-a-fast-path-when-the-inode-is-marked-stale-so-a-writes-first-request-moves`
- **A shell cannot hold an O_DIRECT fd.** The black-hole arm (s596d, 0.84.13) parked `sh -c` with `exec 9< FILE` then a python doing `os.open(O_WRONLY|O_DIRECT)` after the fault was armed; the blocked stack was `xfs_file_open -> mxfs_dlm_open_protect` and the verdict `P912-OPEN-UNRECEIPTED` scored open, not the write. Park `tests/dio_unaligned_pwrite.py` (open O_DIRECT, opened marker, wait for go marker, one pwrite) exec'd in place of the shell so the recorded pid survives.
- **A direct write's first request is its timestamp update.** With a cached PR the shared IOLOCK ride fast-paths, then `xfs_file_write_checks -> kiocb_modified -> xfs_vn_update_time` takes `ILOCK_EXCL` (a cluster EX) in a clean `tr_fsyncts` reservation, before `iomap_dio_rw`. That EX is what a discarded request meets; until 0.84.14 it was non-fallible (waits forever, DEGRADED). Fix registers the inode around `kiocb_modified` and cancels the clean reservation on refusal (`P958-WRITE-REFUSED stage=timestamp`). The retry's own ride is reachable only when no timestamp update was needed (coarse mgtime tick unchanged), which cannot be arranged on demand; its conversion rests on the reference-iomap proof. Any "which acquire meets the fault" reasoning for a write must include the timestamp transaction. The live-holder control needs a clean PR on the holder beside the writer's cached PR (`live_holder_wait.sh HOLDER=pr`: re-dirty+sync, W reads, H reads, then arm the pause).
- **A cached PR is not a fast path when the inode is stale.** The cached-mode fast path in `mxfs_dlm_ilock_begin` serves PR from a cached PR only when `!ip->i_dlm_stale`, and `i_dlm_stale` is set by ~20 coherency signals; the reload clears it once per staleness event. s596g (0.84.14, held_fd_dio_unaligned) landed `P958-WRITE-REFUSED stage=first mode=shared` instead of the timestamp site. A cached EX serves anything. A lap reaching a LATER acquire cannot rely on a preceding read to make earlier rides fast; it must accept either stage and print which. Under the fallible model the FAILs were harness expectations, not MXFS defects.
- s596h `got=2 want=1` pause count: with HOLDER=pr the holder's EX-to-PR demote from W's re-cache read was still draining in the bast worker when the pause was armed; W's EX 0.5 s later paused a second drain. Arm-after-drain needs the demote completed, not the read returned.

### 5. Severity and reach are separate reads (D-queue scoping)
Source: `trap-a-hang-site-can-be-gated-out-of-a-release-by-its-transport-and-only-every-call-sites-gate-says-so`
- `mxfs_iclus_lock` (`xfs/xfs_mxfs_dlm.c`) is an untimed `TASK_UNINTERRUPTIBLE` `wait_event` naming neither `xfs_is_shutdown` nor the authority: reading the wait grades the hazard, and proves nothing about which release it blocks. It is reachable only on CAW: `mxfs_iclus_routed()` requires `mxfs_v5_dlm_transport_caw()` and `icluster_dlm` is a load-time 0444 int, default 0. On TCP it never executes.
- Reach is graded by reading every call site's gate. Of five: two via `mxfs_dlm_iclus_covered()` (a twin returning `mxfs_iclus_routed(ip)`), one with an explicit `mxfs_icluster_dlm && transport_caw` test, one with no local transport gate, protected only by sitting inside `if (pub_routed)` 96 lines up (needed all four references to `pub_routed` enumerated). One ungated caller would reopen the question.
- Scoping is not a disposition: the site stays an open unkillable-hang hazard for any CAW release. Its fix needs a terminal term in the condition and a waker on the closure path; the only all-cluster sweep runs from `put_super` and `kfree`s without waking waiters.
- A brace-depth scan for `for(;;)`/`while(1)` around a sleep gave 16 "unbounded-shaped" loops in `dlm/`; all 16 terminate. A shape scan locates candidates; only reading each dispositions it.

### Checklist distilled
1. Propagate gate verdicts; grep callers when a gate gains an answer.
2. Never overwrite a specific cause with its implication.
3. Prove an instrument can fire (positive control, both knob arms) before reading its zero.
4. Assert on the sum of every printed identity of a mechanism and print the breakdown.
5. Verify the harness reaches the intended acquire site (fd type, timestamp EX, stale flag, drain ordering) from the blocked stack, not from the arming order.
6. Grade reach per call site, and keep scoped-out hazards in the queue.

## Common failure mode

The number or gate that was assumed (480 s, a chosen timeout constant, the classifier, one node's probe lines, a brief's omitted line, a gate's errno, a probe's silence, one log name, the transport gate on a hang site, a file that is not built, a primitive from the routed arm, the dead node as the holder) was not the one in control. Count the attempts, find what actually bounds the wait, grep the raw field, read both nodes, read the callers of a gate, prove the instrument can fire, confirm the file is in the build, read the master's lock table.
