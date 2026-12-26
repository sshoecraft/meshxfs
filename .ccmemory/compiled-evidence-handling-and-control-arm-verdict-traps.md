---
name: compiled-evidence-handling-and-control-arm-verdict-traps
description: No content grep of /mxfs/evidence in a lap; control arm exit 0 can mean fault present; reflink LUN copy loses writes and fails reads
metadata:
  type: feedback
tags: [compiled, trap, rig, evidence, test-control, scst, reflink]
---

Three rig/test traps where gathering, keeping or grading evidence corrupts or inverts the result.

## Searching the evidence tree during a timing lap
From `trap-a-plain-grep-over-the-evidence-logs-loads-the-laps-disk-and-the-guard-lets-it-through`.

What happened: looking for the test runs on one kernel, a session ran `ls -t /mxfs/evidence/*.log /mxfs/evidence/*.out | xargs grep -lE <kernel>` while a 16-node timing comparison ran. That reads every queue log and the 176 MB `netconsole.log` from sda, the disk that carries the pool LUNs. It passed its 40 s timeout, was moved to the background and kept reading until stopped.

`scripts/deny_evidence_tree_scan.py` had refused a `grep -r` with the same target minutes before. It looks at recursion only, so a glob over the top level passes.

Do:
- Never search `/mxfs/evidence` by content while a lap runs, recursive or not. Search by NAME: `ls -t /mxfs/evidence/<dir> | grep <word>` or `find /mxfs/evidence -maxdepth 1 -name ...`.
- To find a test's evidence, read the header of its script in `tests/`: it names the directory it writes to (`tests/platform_kernel_round.sh` says `/mxfs/evidence/packaged_round/`). Then read two or three small files there.
- `CHANGELOG.md` and `data/defects.json` live on /src (NFS) and usually cite the evidence path: grep those first.
- If it did happen: write down the UTC window of the read and compare it with the start and end of the operations the lap is judged on (`STALL ... start_utc= end_utc=`) before grading.

Related: [[compiled-evidence-tree-recursive-read-confounds-laps]].

## A control arm with inverted checks exits 0 when the fault appears
From `trap-a-control-arm-with-inverted-checks-exits-0-when-the-fault-appears`.

What happened (0.90.138): a new lock-release rule was switched on by default and `tests/tauth/late_release_test.sh` run again. Its `off` arms printed `rc=0 RESULT PASS`, read as "the new rule covers the fault even with every old correction off". The opposite was true: the control's check is `the fault appears`, so exit 0 means the fault was still there. Fourteen of them pointed at a real hole (a value echoed without looking whether the lock was held again); the 14 shown faults were nearly read as covered.

Do:
- Before grading a control arm, read how the test exits: `# Exit:` in the script's header and the check behind the word CONTROL. In `late_release_test` and its siblings exit 0 is required of BOTH arms.
- When a new mechanism replaces older ones, run it in the shipped combination (all on) AND alone (older parts as in the control). Alone, the control's check must fail; that is the proof that the mechanism does the work and not the parts around it.
- A new default switch silently changes what every existing control arm measures: pin it to its old value in those arms first, then add arms for the new one.

Also learned there: equal durable grant ids do not prove the same tenure. A lock that is affirmed again keeps its id, so a late release that names the id can end a later tenure (lap `exclusive-again`). Related: `trap-a-lost-grant-control-on-net-mesh-shows-nothing-unless-the-holder-is-its-own-lock-master`, `technique-cold-agent-review-and-lap-probes-that-hide-the-wait`.

## A reflink copy of a served LUN image
From `trap-a-reflink-copy-of-a-served-lun-image-makes-scst-reads-fail-as-hardware-errors`.

/mxfs is XFS with reflink, so `cp --reflink=auto` (and coreutils 9's plain `cp`) of a 64 GB LUN image takes no time and no space. It looks like the ideal way to keep a damaged volume. But the served image then shares every extent with the copy, and each write a node makes is redirected to a new place (3 extents became 49,626 in one 16-node run). Two faults follow:

1. Failed reads: `Sense Key: Hardware Error ... Add. Sense: Internal target failure`, `P378-TRANS-READ-FAIL err=-121`, nodes shut down. The host's kernel log and SMART show nothing. (SCST's async handler submits no-wait direct I/O; that the errno is -EAGAIN is inferred, not traced.) A plain image of 40+ extents gives one now and then too.
2. Lost acknowledged writes, silently. Only writes that begin or end inside a 4 KiB block, as journal records do: XFS sends an unaligned write into a shared block through the page cache. A journal then has a hole, `xlog_find_zeroed` moves the head back to it with no message, and a survivor's replay ends short, fails its write verifiers and quarantines the volume. It looks exactly like an MXFS recovery defect. Measured with no MXFS by `tests/scst_shared_image_write_loss.sh`: 2 of 4 laps lost sectors on a shared image, 0 of 4 on a plain one.

Do:
- Never leave a reflink copy of an image that will be written again. Analyse the volume first; if it must be kept, `cp --reflink=never` or `mv` the image away and let `harness/luns.sh setup` make a new one.
- To undo: tear the LUN down, `mv` the copy back over the image, set it up again. `filefrag -v <img> | grep -c shared` must be 0. `harness/luns.sh setup` refuses a shared image.
- "Hardware Error" at a node, or a journal that ends early, with a clean host disk: look at `filefrag <img>` first.
- When testing whether a target keeps writes, write what the filesystem writes: 512-byte-granular records, several in flight. The first version of the test used whole 4 KiB blocks, lost nothing, and nearly cleared the target.
