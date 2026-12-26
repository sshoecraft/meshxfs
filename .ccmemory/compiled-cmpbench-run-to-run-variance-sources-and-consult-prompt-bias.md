---
name: compiled-cmpbench-run-to-run-variance-sources-and-consult-prompt-bias
description: cmpbench variance on clyde: 870 EVO idle rest, fio verify_backlog, fallocated LUN extents, guest KASLR, host THP/EPT splits; biased consult prompts
metadata:
  type: feedback
tags: [compiled, cmpbench, clyde, reproducibility, benchmark, 870-evo, ssd, fio, kaslr, thp, kvm, scst, consult, astra]
---

# cmpbench run-to-run variance on clyde: what moved the numbers, plus the consult-prompt correction from the same work

`bench/cmpbench` rows on clyde (consumer Samsung 870 EVO behind the v-sata LUN, bench guests test11/test12) disagreed with themselves for five separate reasons, found 2026-10-31 to 2026-11-01, from the drive up to the guest's code pages: sections 1-5. Section 6 is the owner's correction on how a consult prompt is written, which came out of this same reproducibility work.

## 1. Drive state on the 870 EVO: a timed idle rest does not equalize it

Source: `trap-bench-870-run-started-soon-after-the-last-switches-its-reads-slow-mid-run-rest-first` (sda, /mxfs, LUN cmpsata). Two findings; the second overturned the first's fix.

- **2026-10-31, a run begun ~2 min after a write-heavy run had its reads step mid-run.** md-shared on 2-node GFS2: the drive's own read latency (hostdisk.py, block layer on clyde) stepped ~68 -> ~100 us 53 s into create and stayed there; unlink 13-18% slower (GFS2 amplifies: slower reads, fewer unlinks per hold of the directory lock, more lock moves). That session's fix: a 600 s idle before every measured run (`rest_s`) and between fio-own-buf's write and read phases.
- **2026-11-01, the 600 s rest was itself a variance source, and the owner refused it (it was ~1.5 h of every 2-node row).** With it, fio-shared-overlap (drive 99% busy, 4 KiB randrw over a just-written 16 GiB file) ran 36,808 IOPS after fio-own-buf and 40,304 after itself, and 76,427 / 75,790 / 74,166 in three rows as the drive's read latency under load rose 676 / 689 / 700 us: how much of the previous run's writes the drive cleaned up while idle set its state.
- With NO rest, every script once in each of two rows from the saved guests, each row after a different predecessor (results-qual/norest-gfs2-2n), all scripts agreed 0-2.3%: fio-own 0.00-0.60%, fio-own-buf 1.11/2.15%, overlap 1.22%, stripe 0.53%, md-private 0.51-0.68%, md-shared 1.6/0.1%, tree-untar-rm 0.80/0.24%, tree-walk 2.31/1.84%, integrity 1.28/0.79%; all pass/fail scripts passed both rows. `rest_s` is now none (`CMPBENCH_REST_S` only for a diagnostic).
- Also measured: a 16 GiB sequential burst straight onto the image left QD1 reads of the image at idle latency (112 vs 114 us) from the first second (tests/drive_recovery_probe.sh): sequential writes leave no recovery debt. Random-write bursts were not probed.
- Apply: do not reintroduce a timed idle rest on this drive to "settle" it. Consumer-SSD state depends on write history; a fixed idle after unequal write loads does not equalize it, while back-to-back runs (as a host serving VMs runs) reproduced. A quiet-drive check does not prove readiness (Astra, 2026-11-01). Pin any latency probe to one CPU (`DRIVESETTLE_CPU`): unpinned, a QD1 probe read ~114.5 or ~121 us of the same idle drive by where the scheduler put it.

### The drive's periodic dip under sustained random writes

From `trap-fio-verify-backlog-batches-make-multi-node-sums-depend-on-batch-alignment` (870 EVO behind v-sata, measured 2026-10-31): under sustained 4 KiB random writes the drive slows for ~1 s every ~3.3 GB written (~810k writes): completions drop 43k/s -> 31k/s with its NCQ queue full (32 in flight), disk busy throughout, no cache flush. The period scales with write rate (19 s at 42.5k writes/s, 20-21 s at 40k), so it is data-volume triggered inside the drive, not a timer. Worth <= 0.5% of a 60 s run.

- Tools: `bench/cmpbench/hostdisk.py <disk> 0.25 <secs> <out>` samples /proc/diskstats (flushes included); `bench/cmpbench/dipcorr.py <run-dir> <hostdisk-file>` lines it up with fio's per-second IOPS logs (`write_iops_log` + `log_avg_msec=1000` + `log_unix_epoch=1`).
- /mxfs is the whole of /dev/sda (no partition): resolve a disk with `lsblk -no PKNAME,NAME` and take NAME when PKNAME is empty.

## 2. fio `verify_backlog=N`: batch phase between nodes moves the multi-node sum

`trap-fio-verify-backlog-batches-make-multi-node-sums-depend-on-batch-alignment`: cmpbench fio-shared-stripe (2-node GFS2, v-sata, 4 KiB randwrite + crc32c verify, iodepth 32 per node) ran 39,348-40,982 IOPS (~4% swing) over eight runs (pairs 0.6-3.2% apart) with `verify_backlog=1024`.

- Why: with verify_backlog=N fio issues N writes, then N verify reads, then N writes... Each node alternates pure-write and pure-read batches (~50 ms each at 20k IOPS). Two nodes with near-identical periods hold whatever relative phase they start with, so the shared drive saw a different read/write mix in each run. Signature: write clat flat at ~750 us in every run, verify-read clat 780 us in fast runs vs 823-848 us in slow ones.
- Fix: `verify_backlog=1`: each block is read back right after its write completes, so every node's mix is a steady half/half. Four runs: 42,507-42,584 IOPS (0.18% total range), read clat 757-782 us. Semantics kept (every block still verified as written, more immediately).
- Apply: any multi-node (or multi-job) fio test that verifies while it writes: keep the per-node I/O mix steady (verify_backlog=1, or a randrw mix) instead of batched; batches that interact through one shared device make the sum depend on their alignment. Check by comparing read vs write latency across runs: if one side's latency moves while the other's is flat, look for an alternating pattern.

## 3. LUN images made with fallocate keep unwritten extents

`trap-fallocated-lun-backing-image-keeps-unwritten-extents`: cmpbench_luns.sh created the bench LUN images (SCST fileio) with `fallocate -l 64G`; its header claimed that meant "no row pays for first allocation". On XFS (and ext4) fallocate leaves every extent UNWRITTEN, and the first write into an extent makes the host filesystem convert it at I/O completion, a transaction of its own.

- After days of benches, /mxfs/cmpbench/cmpbench_sata.img still had 538 unwritten extents (2.9 GiB, scattered over its upper 40 GiB). Check, unprivileged: `filefrag -v <img> | grep -c unwritten`.
- GFS2 puts every directory created directly under the root in a RANDOM resource group (gfs2_orlov_skip, `get_random_u32() % sd_rgrps`), so whether a run's writes landed in converted or unwritten regions was luck. XFS places data deterministically, which is why XFS rows never showed this.
- Writing the image end to end did NOT by itself fix integrity's variance; the guest memory NUMA placement was the main cause. It still removes a real dependence on bench history.
- Fix: `cmpbench_luns.sh fill <track>` writes an existing image (dd oflag=direct, conv=notrunc); it holds the bench lock, refuses while any initiator is logged in, and verifies 0 unwritten extents afterwards. `setup` now writes a new image instead of fallocating it. 64 GiB on the 870 EVO took 139 s.

## 4. Host THP percent is not the guest's EPT page size (kvm.nx_huge_pages splits)

`trap-host-thp-percent-is-not-guest-ept-2m-on-clyde-nx-huge-pages-splits`, measured 2026-10-31 on clyde (Xeon E5-2680 v4, Broadwell, `itlb_multihit: KVM: Mitigation: Split huge pages`, `kvm.nx_huge_pages=Y`, recovery ratio 60, period 0 -> 60 s), bench guests test11/test12 (4 GiB, `allocation mode='immediate'`, numatune strict node 0, host THP `madvise`), 2-node GFS2 md-shared, 4 fresh boots per arm, 600 s rest (since removed, section 1), one run per boot.

- Host side, each guest's cgroup `memory.stat`: anon_thp / anon = 86% in most boots (bench/cmpbench/hoststate.sh `HOSTMEM`).
- KVM's own view, `/sys/kernel/debug/kvm/<qemupid>-<fd>/pages_4k|pages_2m|nx_lpage_splits` (bench/cmpbench/kvmstat.py): ~190,000 4 KiB EPT mappings against ~130 2 MiB ones per guest, ~75% of the touched memory mapped 4K.
- Two causes. (1) NX splits: KVM maps a 2 MiB page as 512 4K ones once the guest executes anything in it (kernel text, modules, page-cache pages of every binary); 165-185 splits per guest, the recovery thread re-merges 1/60 a minute, so where they fall moves with every boot and process. (2) The guests start together and race for node 0's free 2 MiB blocks at prealloc; the guest then uses the 4K-fallback part first (one create phase added ~290 MB of 4K mappings and 3 2M ones).
- A/B, create / unlink ops/s, spread over 4 boots:
  - split on: 1,621-1,631 (0.56%) / 2,335-2,398 (2.7%).
  - split off: 1,693-1,734 (2.4%) / 2,422-2,446 (1.0%); the slow boot had test11 73% and test12 99.5% on 2 MiB host pages.
  - split off + `echo 3 > drop_caches` + `echo 1 > /sys/devices/system/node/node0/compact` before power-up: both guests 99.5% every boot, <400 4K mappings, 1,731-1,759 (1.56%) / 2,431-2,481 (2.03%): 7.4% faster. Host cores ~2,390 MHz busy in every arm, guest read latency 161-168 us, drive 72-73 us: neither moved.
- Apply: never infer a guest's TLB reach from AnonHugePages or anon_thp; read KVM's pages_* per VM. bench/cmpbench/cmpbench.sh now turns the split off for a VM row (restores the previous value in its exit trap), drops/compacts before the guests boot and refuses a guest under 99% 2 MiB backing. `nx_huge_pages` flips at runtime (`echo off|Y`), zapping every VM's EPT; set it with no VM running, restore the saved value (not `auto`), never write `never` (irreversible until kvm reloads). Turning it off exposes the host to a guest-triggered iTLB-multihit machine check; acceptable only for trusted lab guests, only while the bench runs.

## 5. Guest code placement: KASLR, module load order, physical page colour

`trap-guest-kaslr-makes-cpu-bound-in-guest-bench-results-depend-on-the-boot`, measured 2026-10-31/11-01 on clyde (Xeon E5-2680 v4 Broadwell, no turbo: cores at 2,400 MHz busy), bench guest test11 (3 vCPU, 4 GiB, Ubuntu 24.04 kernel 6.8.0-101, xfs.ko a module), v-sata LUN, XFS 1-node md-private (mdtest 1 rank, 1,000,000 creates in one dir, CPU-bound: rank's vCPU host core 94-100% busy, sibling idle). Evidence: bench/cmpbench results-dev/mdpriv-xboot*, mdpriv-imc, mdpriv-vcpu, mdpriv-layout-*, mdpriv-snap*.

- What bit: the old XFS md-private band (create 1.5%) came from two runs inside ONE boot (`CMPBENCH_REPS=2` in one row). Two fresh boots (qualify.sh) gave 36,331 vs 39,006/s (7.1%). A run's CPU-bound kernel path costs a different number of cycles per op in each boot, and two runs in the same boot cannot see it.
- KASLR on (Ubuntu default), 4 boots x 2 runs: 40.0/38.4, 39.1/39.0, 38.9/39.6, 33.4/33.4k creates/s. The slow boot was slow in both runs (0.07% apart) and its stat phase was NOT slower, so not memory. Same instructions per create in every boot; IPC moved with L2 code misses and undelivered frontend uops (vcpustat.py, perf :G on the vCPU threads).
- nokaslr, 10 boots: 34.2-37.2k. xfs.ko still landed a few pages apart: udev loads modules in parallel, and a module's init sections are freed asynchronously (workqueue after an RCU grace period), so the next module lands below or above that hole. Fixed by node/kaslr.sh + node/modload.sh (initramfs loads iSCSI chain + mxfs before udev, one at a time, waiting for each init free; rows load into the hole mxfs leaves). DRAM channel shares (imcstat.py) were the same in every boot: not the residual.
- Same virtual addresses, 4 fresh boots: still create 3.0%, stat 3.2%, unlink 4.7%. The code sat on different PHYSICAL pages each boot (L2 physically indexed, colour = PFN mod 8; node/vmpfn.py reads a module's frames via /proc/kcore page-table walk). Five reloads of xfs.ko in one boot (random tmpfs pad first): create 3.2%. Loading from the initramfs, MPOL_BIND to a memory-only NUMA node, booting with maxcpus=1: all still gave other frames each boot (the stock 6.8 kernel has no way to place module text on chosen pages).
- Fix that worked: every row reverts the guest to a snapshot saved right after its row's modules loaded (bench/cmpbench/vmsnap.sh: libvirt internal memory+disk snapshot of the qcow2 guest; revert 4 s; guest clock set from host by ssh `date -s`; check every module's frame digest against the record). Three restored rows: create 0.68%, unlink 0.70% (same-boot floor 1.07% / 0.86%), stat 2.07% (unchanged: its timed sync took 7.7-10.9 ms in every run, the difference is in the stat loop, which is memory-latency bound, ~16 LLC misses per stat).
- Apply:
  - Qualify any CPU-bound in-guest workload across rows/boots, never two runs in one boot.
  - A CPU-bound in-guest result moving between boots: suspect code placement, first virtual (KASLR, module load order), then physical (vmpfn.py). Fresh boots cannot fix physical placement on a stock kernel; restore a saved state.
  - A saved guest must be quiet: no iSCSI session (stale against the target), no NFS mount, systemd timers and cron stopped in the saved state (after the clock step every timer that fell due fires at once; in fresh boots they fired mid-run). mdtest times phases with gettimeofday, so the clock must be set before runs and never stepped during them.
  - Host-side tools that see guest execution without touching the guest: vcpustat.py (per-vCPU-thread perf :G), imcstat.py (uncore IMC per channel, and the uncore clock: idle 1.2 GHz, hardware-scaled to 2.7). vCPU tids from /proc/<qemu>/task/*/comm "CPU n/KVM" (comm is safe to read on clyde).

## 6. A consult prompt carries the owner's constraints and the facts, never a menu of options (owner correction, 2026-11-01)

`feedback-a-consult-prompt-states-the-owners-constraints-and-facts-never-a-menu-of-options`. During the bench reproducibility work on the consumer Samsung 870 EVO the owner asked for an Astra consult on how to drop the 600 s idle rest (section 1). The prompt asked four questions, one of them "Alternative: take the drive out of the measurement path ... LUN image on tmpfs or brd ramdisk ... 94 GB host RAM ... a separate track already measures real hardware". Astra ranked the RAM disk first and the session started building it. Minutes earlier the owner had established that the bench must look like a home Proxmox user's consumer SSD (not even enterprise drives).

- Owner, verbatim: "how could Astra come up with a whole ramdisk thing if you didn't [...] bias it?" ... "are you really trying to say to me that we're going to do benchmarks that represent a majority of Proxmox users on a [...] RAM disk? Think about it." ... "look at how you asked Astra this because, man, you had to have biased Astra."
- Re-asked with the goal, the owner's constraints stated as non-negotiable (consumer 870, no RAM disk, no enterprise drive, no long idle, today) and measured facts only, no options: Astra explained the mechanism (SLC/TLC placement plus GC, history dependent), said no fast reset is demonstrated, and proposed one bounded experiment with a falsification plan.
- Apply:
  - A consult prompt carries the goal, the owner's constraints written out as constraints, and the measurements. It does not list candidate solutions: the consultant ranks whatever menu it is handed, and an option that breaks an owner constraint comes back recommended.
  - Before sending, check every sentence against the owner's latest statements in the conversation; anything they ruled out does not appear as an option.
  - Treat the reply as an opinion; check it against what the owner has already decided before acting on it. Building on a recommendation that contradicts the owner is the session's error, not the consultant's.
