---
name: compiled-integrity-suite-devtree-qnap-share-timing-confound
description: A slow integrity-suite devtree run can be the QNAP share, not MeshXFS: compare its reference step (share reads only) before calling a regression
metadata:
  type: project
tags: [compiled, trap, integrity-suite, devtree, qnap, performance, measurement]
---

Assorted tail group, one input: integrity-suite `devtree` wall time is confounded by the QNAP share. Source for everything below: `trap-devtree-wall-time-follows-the-qnap-share-check-its-reference-step-first`.

**Mechanism.** The `devtree` workload (`integrity/wl/devtree.sh`) copies and re-checks real source trees (TensorRT, OrcaSlicer, ccenv) that sit on the QNAP share clyde mounts at `/mnt`. Almost every phase reads that share: the reference hashes, the rsync source side, and the `rsync -anci` comparison in each verify. Its wall time moves with the share, not only with the filesystem under test.

**What it looked like.** On 2026-12-25 the 2-node rows took 740 s (network locks) and 929 s (on-disk locks), against 362-410 s and 498-526 s on every earlier build. That reads as a 1.8x filesystem regression in the release build. The 4- and 8-node rows were slower too, by less; the 16-node rows of the day before were not.

**What it was.** The reference step runs on clyde, reads the share only, and finishes before anything touches the filesystem under test. It took 173 s and 236 s that day, against 60 s and 68 s on 2026-12-23: about 3x slower.

**Check before calling a slow devtree a regression.** In the run's directory (`~/.local/state/mxfs/integrity/results/<track>/<row>/<N>n/<stamp>/devtree/r1/`) the file times give the phases: `ref.ccenv.before` minus `mkfs.log` is the reference step. Compare that between the two runs first. Then compare the `COPY ... s=` lines in `copy.<node>`, `churn_over.<node>` and `churn_back.<node>`, keeping in mind that these also read the share.

**What stays comparable.** Of the integrity workloads only `devtree` and `integ-vmlife` (Proxmox tracks only) read the share (`SUITE_QNAP_WL="devtree integ-vmlife"`, `integrity/suite.sh:55`; `integ-vmlife` is not in the VM release rows). The `bench/cmpbench` filesystem test does not (its tree workloads unpack a tarball from clyde's own disk), so the others' times stay comparable across such a day (4-node on-disk row: every other workload was within a few seconds of the 2026-12-22 run).
