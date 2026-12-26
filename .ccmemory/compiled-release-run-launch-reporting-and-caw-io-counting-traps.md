---
name: compiled-release-run-launch-reporting-and-caw-io-counting-traps
description: No commit state in status reports; power VMs down before release_run.sh; setsid rig drivers; diskstats misses CAW passthrough I/O
metadata:
  type: feedback
tags: [compiled, release, rig, harness, caw, reporting]
---

Assorted group with no single topic: how to report during release work, two ways a release/rig run is lost, and one measurement blind spot in CAW lock I/O (with a dev-module loading trap).

## Status reports: leave commit state out
`feedback-do-not-report-commit-status-in-progress-updates`

Owner, 2026-12-21, after status updates ending "Nothing is committed": "why would we commit? [...] are you on about? only commit, push, release when everything is done".

- Commit, push and release are one step at the end of the release, after every gate has passed (CLAUDE.md: commit and push only during a release, just before it is published).
- Progress and status reports leave commit state out entirely. Saying "nothing is committed" implies a commit was due or being considered, which it never is mid-work.

## `integrity/release_run.sh` refuses to start while unexpected VMs run
`trap-release-run-refuses-while-platform-or-pool-vms-run` (2026-12-21, 0.90.138 CAW probe-bound verification)

It exits at once (`RELEASE_INTEGRITY ... STOPPED: VMs still running: <names>`, RUN_RC=1) when any VM it does not expect is running. Happened two ways back to back, each costing a ~25-60 min wait that measured nothing:

- `scripts/release.sh` leaves the platform-test VMs running (debian13-1, debian12-1, alma9-1, ...).
- VMs brought up by hand through `tools/vm_pool.sh up` for a reproducer (test11, test12) stay up.

The waiter then reports "completed", and the newest results directory is the PREVIOUS run's, easy to misread as the new result. Check the log for `STOPPED` and the run stamp before reading any verdict.

Chain the power-down between build and run, as the working launch did:

`scripts/release.sh; timeout 300 scripts/lab_power.sh down debian13-1 debian12-1 alma9-1 pve9-1 pve92-1 ubuntu2404-1 ubuntu2604-1 debian12-2; integrity/release_run.sh ...`

Also `scripts/lab_power.sh down <vm>...` any VM started by hand (`vm_pool.sh` has no `down`; it prints usage).

## A rig driver in the session's background dies at ccloop handoff
`trap-rig-driver-started-in-session-background-dies-at-handoff`

`integrity/release_run.sh` or `harness/row.sh` started as the session's own `run_in_background` Bash is a child of that session. When ccloop ends the session at a context handoff, the driver, its row and the row's ssh sessions die with it; the nodes' workload processes get SIGHUP and stop. Nothing is written: no verdict, no cleanup. The VMs stay up, the storage path still pinned, and the row directory just ends mid-workload.

Seen 2026-12-20: the 0.90.138 mxfs-tcp 4-node row stopped in integ-soak at 7:31 PM when the previous session ended. The next session found the four nodes idle (load 0, no python), their kernel logs stopping at that moment, `driver.log` still on "integ-soak run 1/1" past its 2,040 s bound, and the rig lock's holder pid gone.

- Launch a long rig driver detached: `setsid nohup bash -c '...; echo RC=$?' > log 2>&1 < /dev/null &`.
- Track it with a separate `run_in_background` waiter (an `until grep -q RC log` with a derived timeout), so the stop gate still counts it while the session lives.
- At session start, check that a row's driver is alive (the pid in `/tmp/mxfs_run.lock`, `/proc/<pid>/comm`) before waiting on it.
- When it is dead, clean up: `harness/pin.sh undo <scstdev> <vms>`, then `scripts/lab_power.sh down <vms>`.

## CAW lock I/O is SCSI passthrough, invisible to diskstats
`trap-caw-lock-io-is-scsi-passthrough-invisible-to-diskstats` (2026-12-21, CAW tombstone-saturation investigation, 0.90.138)

`/sys/block/<disk>/stat` (reads/writes completed) reports almost nothing for the CAW lock manager: 2 reads per create on a table where each create really issued 175 SCSI commands. CAW slot reads (READ(16)+FUA) and COMPARE AND WRITEs are issued as SCSI passthrough (`scsi_execute_cmd`, `pal/linux/kern.c`), and the block layer does not account passthrough requests in diskstats.

- Use `/sys/block/<disk>/device/iorequest_cnt` (hex; `$(( $(cat ...) ))` converts). It counts every command dispatched to the LLD, passthrough included. `tests/caw_saturated_create_cost.sh` does this.
- A conclusion drawn from the blind counter in that session ("a lone mount never reads the slot table: 7 reads per 100 creates") had to be withdrawn. Re-check any earlier claim that rested on diskstats for lock traffic.

Related: loading a dev `mxfs.ko` by hand with `insmod` skips `/etc/modprobe.d/mxfs.conf` (`target_cache_protected=1`, `force_transport=0` on the lab VMs); the clustered mount is then refused with EACCES (`P-DOMAIN-REFUSED ... fua_disable=1 with target_cache_protected=0`). Pass the options:

`insmod x.ko $(modprobe -c | awk '/^options mxfs /{for(i=3;i<=NF;i++) printf "%s ", $i}')`
