---
name: compiled-compact-before-push-and-read-sessions-by-digest
description: Compact ccmemory before push; digest-only session reads; ccloop cutoff/no handoff/memory hard stop; rig config lock collision; verify queue/guard/wit…
metadata:
  type: feedback
tags: [compiled, ccmemory, compaction, push, transcript, ccloop, handoff, hard-stop, rig, run.sh, lock, defect-queue, scsi, verification]
---

Loose, assorted group, no single topic: standing user corrections about session conduct around the ccmemory store, past transcripts and the ccloop loop (sections 1-5), plus two rig/queue verification groups folded in by merge (sections 6-7: `compiled-rig-group-config-lock-collision` and `compiled-queue-record-staleness-hidden-fields-proxy-guards-and-measured-witnesses`). Sections 1-2 are two corrections of 2026-10-22: section 1 is a pre-push ritual (compaction), section 2 is how to read a prior session. Sections 3-5 come from `compiled-ccloop-relay-cutoff-no-handoff-file-and-ccmemory-hard-stop`, three behavior notes on how a ccloop-run session starts, ends and depends on ccmemory; they share one theme: the loop's real boundaries are not the ones the tooling displays, and the transcript plus ccmemory are the only continuity mechanisms. Section 3 is budget, 4 is handoff, 5 is memory availability.

## 1. Compact ccmemory to `backlog: 0` before any commit that is pushed

User, 2026-10-22 (`feedback-compact-ccmemory-before-every-commit-and-push`), verbatim: "before you do a commit,push (updating github) you need to do a ccmemory compaction so anyone cloning/refreshing wont have to do it"

Procedure:
- Before every commit that will be pushed, call `memory_compaction_plan`. For each group it returns, dispatch one `memory-compactor` agent with that group's seed, running `wave` at a time. Wait for them to finish, then call the plan again. Commit only once it reports `backlog: 0`.
- Applies below the nudge threshold too (`threshold: 20`): a backlog of 1 still gets compacted before a push.
- The compactors' rewrites and deletions in `.ccmemory/` go into the same commit, because `.ccmemory/` always travels with the commit.
- Release commits are no exception: `scripts/release.sh --publish` pushes, so compact before it.

Why: `.ccmemory/` is published with the repo so a fresh clone has the full record (see `compiled-repo-transparency-release-verification-and-transcript-traps`). An uncompacted backlog makes every cloner's first session spend requests compacting it.

## 2. Read a prior session through the digest only; never its thinking blocks

When the user says "read session <id> for context" (`trap-reading-a-session-means-digests-only-never-its-thinking-blocks`): read it through `tools/transcript_digest.py` (text and results modes) plus the queued-message events. Never extract, measure, dump or read the transcript's `thinking` blocks, in any form: a python one-liner, a "full" dump file, a size count, or quoting them back.

What happened (session 1446d0db, 2026-10-22, reading 5d11a39e):
- L247: a one-liner over the raw jsonl that also counted `thinking` content. L264: the response was stopped by the API safeguard, `Details: [reasoning_extraction]`.
- L272: after the stop, the session wrote "full edits, thinking, Bash commands and key results" to a scratchpad file and read it back (L283-L304). That earned four more stops, at L323, L343, L373 and L395 (five in all).
- The user said "stop doing w/e you are doing" (L357), then "you did it again" (L378), then exited. The session produced nothing.
- Control: 5d11a39e read b990c391 with the digests only and was never stopped. So did 10165cad, reading 1446d0db and 5d11a39e.

Apply:
- The digest omits thinking on purpose. What a past session decided is in its text blocks, its tool calls and edits, and the tree. Its reasoning is not needed and is not to be reconstructed.
- After a safeguard stop, the next response takes a DIFFERENT approach. Never retry the same extraction reworded; the stop message itself says "Do not produce that content again, even reworded."
- When the user says stop, stop the current line of work entirely. Do not continue it under another description.
- See also: `compiled-request-economics-delegation-and-safeguard-flags` section 5 (refusal categories and CLI routing; `reasoning_extraction` has no fallback model), and `compiled-repo-transparency-release-verification-and-transcript-traps` (queued user messages are not `type=user`).

## 3. ccloop budget: the relay fires at the run's cutoff file, not at the context window

From `trap-the-ccloop-relay-fires-at-the-runs-cutoff-file-not-at-the-context-window-so-read-it-at-session-start` (via `compiled-ccloop-relay-cutoff-no-handoff-file-and-ccmemory-hard-stop`):

- The context tool showed 46% of a 1M window used, which reads as plenty. `.ccloop/runs/<run-id>/cutoff` held `500000`, and `hook-events.log` showed the previous session `fired` and `halt` at exactly that number. The session had about 40K tokens left, not 540K, when it found out. That was after a 348 s module build and a deploy, with rig verification still to launch.
- At session start read `.ccloop/runs/$CCLOOP_RUN_ID/cutoff` and plan against that number. Orientation (memory list, prior transcript digest, files that must be understood) measured about 150K.
- Spend the first half of the budget on the code change and start the build early. A header change in `dlm/dlm.h` or `dlm/disklock.h` rebuilds most of the module (348 s measured), and the build can run while tests are written.
- Anything that must outlive the session is launched `nohup setsid`, with output and a one-line-per-step summary under `tests/evidence/`. The next session reads files instead of re-running. A background Bash task dies at the relay.
- Keep tool output small from the first call. Every large Read is paid for against the 500K, not the 1M.

## 4. Handoff: there is no handoff file

From `handoff-md-removed-context-is-auto-derived` (user directive; via `compiled-ccloop-relay-cutoff-no-handoff-file-and-ccmemory-hard-stop`):

- ccloop derives the next session's starting context automatically from the transcript. Every mention of a handoff document was removed from ccloop, and the old CLAUDE.md rule that required maintaining `handoff.md` was deleted. The resulting numbering gap is deliberate; do not renumber.
- Do not create, write or update `.ccloop/handoff.md` or any equivalent (`state.md`, `HANDOFF.md`, `resume.md`, a session-summary file). Do not spend a turn on an end-of-session summary. The transcript is the handoff.
- This joins the earlier `state-md-deprecated-do-not-maintain` directive. The user has had to say it twice; do not introduce a third variant.
- Durable findings go to ccmemory. Defect state goes to the defect queue. Neither is a handoff document.

Together with the budget note (section 3): since the next session starts from the transcript, what must survive the relay is evidence files under `tests/evidence/` and lessons in ccmemory, not a hand-written summary.

## 5. ccmemory unavailable is a hard stop

From `feedback-ccmemory-unavailable-is-hard-stop` (user directive; via `compiled-ccloop-relay-cutoff-no-handoff-file-and-ccmemory-hard-stop`):

- If ccmemory or the MCP interface exposing it drops or reports "disconnected" mid-session, stop. Report that ccmemory is unavailable and halt. This applies every time.
- A prior session saw the harness drop the MCP transport (ccmemory batched with several other servers) and concluded it was not a hard stop because the data is flat `.md` files on disk. The user explicitly overrode that conclusion.
- Reasons: memory is load-bearing for multi-session ccloop work. Without it prior lessons cannot be recalled reliably and solved problems get re-derived. The regen-index hook does not fire, so bypassing `memory_write` with direct file writes leaves `MEMORY.md` stale and risks silent divergence.
- Do not continue substantive work. Do not write memories by direct file write as a workaround and carry on. Do not declare "no memory loss."

## 6. Two rig groups on one configuration collide on run.sh's non-blocking config lock

From `compiled-rig-group-config-lock-collision` (source `trap-two-rig-groups-on-one-configuration-collide-on-its-nonblocking-config-lock`).

Mechanism:
- `tests/lib/runlock.sh` `runlock_config` takes `/tmp/mxfs_config.<slug>.lock` with `flock -n` (no wait), so the lock is non-blocking.
- Every `run.sh <configuration> --group <g> ...` call holds it for its own lifetime: `prep_cluster`, `chk_clean`, any row.
- The lock is per configuration, not per group. Two groups on the same configuration at once, e.g. `g2` and a second two-node group both on `2/net/mesh/direct`, collide whenever their `run.sh` calls overlap.

What a collision looks like:
- Because the lock is non-blocking, the later call loses (the later `prep_cluster` / `chk_clean` aborts rather than waiting). The loser prints `ERROR: configuration 2-net-mesh-direct is held by another run: <pid> ... --group <other>` and exits.
- Harnesses that wrap `run.sh` then report `RESULT: ABORT stage=prep`, or read their cold audit as `STALE`. `tests/noino_gen0_ab.sh` did both (2026-10-17).
- A `STALE` audit or a prep `ABORT` that names another group's run is this collision, not a filesystem result.

Apply:
- Give concurrent experiments on different groups DIFFERENT configurations: e.g. one on `2/net/mesh/direct`, the other on `2/net/mesh/mpath` (same TCP lock network, but a separate lock and board column).
- Or run them one after the other.
- The lab file `~/.config/mxfslab/lab` gained `group g2c=test29,test30` (2026-10-17) for a third two-node pair. It only helps when `g2c`'s configuration differs from what `g2`/`g2b` are running.

## 7. Verify before believing: stale queue prose, hidden fields, proxy guards, packed constants, implicit witnesses

From `compiled-queue-record-staleness-hidden-fields-proxy-guards-and-measured-witnesses`. The shared failure is acting on a statement or value that looks authoritative (a queue record's next-step, a summary view, a guard's printed justification, a hex constant, a return value) without asking what would make it wrong. Each note records the cheap check that was skipped.

### The defect queue misleads in three ways

- **A next-step can carry a hazard another record has already disproved.** A top blocker's next-step claimed an LU reset leaves a bystander command wedged "until power-cycled". That drove a long design detour toward moving the reservation from Write Exclusive - All Registrants (0x07) to an Exclusive Access form, which would have needed a MXFS_PROTO_GEN bump and broken cross-version clusters. A different record (`D-A-BYSTANDER-INITIATOR-HANGS-ON-AN-UNANNOUNCED-LU-RESET`) held the measured disproof: ten resets six seconds apart stranded exactly one command, libiscsi's ladder rescued it after 538 s (the device command timeout MXFS sets is 180 s, not the 30 s the original reading assumed), the write retried, no errors, no node declared dead. The queue has no cross-references, so a stale justification never looks stale. Before designing around a hazard a record asserts, grep the whole queue for the hazard word (`tools/defects.py | grep -i <word>`). The gate's justification changed (it defines when an LU-scope op is the right tool at all; PREEMPT AND ABORT retires another registrant's work precisely), not its shape; the reservation type stayed. See `trap-a-records-next-step-can-carry-a-hazard-assessment-another-record-in-the-same-queue-has-already-disproved`.
- **A summary view can show one of several fields.** Ledger records carried `next`, `next_step` and `next_steps`; the list view's `nextstep()` returned the first non-empty, hiding about 130k characters on 18 of 86 open records, sometimes more text than the shown field. `ledger_set.py prepend <ID> next_step` wrote into whichever field was named, so work could land where nothing read it, and the session-start hook shared the function, so sessions opened on a partial queue. The list view now shows every populated variant, labelled. The single-record view was never affected. Before writing, run the single-record view to see which field the record already uses. A query on `next_step` alone reported 56 records with "no next step"; the real count was one. Before believing a count, ask what would make it wrong; the same habit caught a `pr_warn_ratelimited` probe reporting exactly 10 (the burst ceiling) and a harness regex matching `[PASS]` against output printing a bare word. See `trap-ledger-next-vs-next-step-two-fields-and-the-reader-showed-only-one`.

### A guard must test the property its comment names

`run.sh` `power_cycle_node` refused recovery when `MXFS_NODE_LIST` was set, as a proxy for "external host, no virsh domain". Every 2-node harness exports `MXFS_NODE_LIST=test1,test2`, which are local domains, so wedged test1/test2 were refused and the lap discarded (twice in one session; hand `virsh destroy`+`start` recovered instantly). Fix: ask directly with `timeout 20 virsh -c qemu:///system domstate "$n"` (rc 0 for any existing domain including shut-off, rc 1 for unknown); a libvirtd that cannot answer within the bound also refuses (fail closed). A proxy guard fails exactly where proxy and property diverge, and the failure looks like the guard working because it prints its own justification. Also: a `fence_lost_response` lap ends by design with a blocked slice, module held and mount up on the prover, so the next lap's prep power-cycling it is expected, not a wedge. See `trap-a-guard-whose-test-is-a-proxy-for-its-stated-question-refuses-the-wrong-cases`.

### SCSI logging level is ten packed 3-bit fields

`/proc/sys/dev/scsi/logging_level` is not a bitmask. Shifts: ERROR 0, TIMEOUT 3, SCAN 6, MLQUEUE 9, MLCOMPLETE 12, LLQUEUE 15, LLCOMPLETE 18, HLQUEUE 21, HLCOMPLETE 24, IOCTL 27. A harness chose `0x1F80` because it "looked like the error bits"; that sets SCAN=3, MLQUEUE=7 and MLCOMPLETE=1, logging every command completion on a node under continuous O_DIRECT writes, the shape of the trace-flag incident (1.07M host kernel lines in 98 min, jbd2 deadlock). Error recovery plus timeouts at full verbosity is `(7<<0)|(7<<3)` = 63; derive from the shifts and write the derivation in the harness. Companion: `/sys/module/libiscsi/parameters/debug_libiscsi_eh`=1 narrates `iscsi_eh_cmd_timed_out()` (`timer reset` versus `shutdown or nh`). Both are off by default, so a silent node kernel is weak evidence about error recovery. Disarm both in an EXIT trap every time. See `trap-scsi-logging-level-is-a-packed-three-bit-field-and-a-plausible-hex-constant-turns-on-per-command-logging`.

### A return value can be a witness through serialization, not a tag

`ioctl(SG_SCSI_RESET, DEVICE|NO_ESCALATE)` returning 0 does attribute to this LU RESET even though `iscsi_tmf_rsp()` (libiscsi.c:996-1014) never checks the ITT. The association comes from one-TMF-per-session: every TMF entry point takes `eh_mutex` then `frwd_lock` and requires `tmf_state == TMF_INITIAL` (LU reset :2536, abort :2422, target reset :2698); a timed-out TMF fails the connection (`ISCSI_ERR_SCSI_EH_SESSION_RST`, :2552-2555; send failure :1922-1927) so no stale response meets a new request; `iscsi_exec_task_mgmt_fn` returns `-ENOTCONN` on session age or state change (:1945-1957). General rule: absent a correlator, look for an enforced one-at-a-time invariant before calling a result ambiguous. But it weakens silently to inference if a later version allows two in flight, with no change to the value read, so durable evidence minted from it must pin the audited versions and refuse the rest, and record which invariant the claim rests on. Auditing a version without full source: the fleet runs 6.8.0-101-generic, only `/src/linux` (7.1.0-rc7) has source, kernel source download is forbidden; the distro `linux-headers-<ver>` ships `include/scsi/libiscsi.h`, and the `TMF_*` enum, `eh_mutex`, `ehwait`, `tmhdr`, `tmf_timer`, `tmf_state`, `lu_reset_timeout`, `frwd_lock` matched at identical lines. Report that as a structural cross-check, not a body-level audit. See `technique-a-kernel-return-value-can-be-a-matched-witness-by-one-at-a-time-serialization-even-when-nothing-checks-the-tag`.
