---
name: compiled-benchmark-script-development-and-bench-platform-reproducibility
description: Owner's bench standard (script development, 2-run qualify, bench alone, scope per fs, VM-centric Proxmox) plus clyde bench platform traps and decide-…
metadata:
  type: feedback
tags: [compiled, benchmark, cmpbench, feedback, reproducibility, clyde]
---

Central topic: how bench/cmpbench work is run (owner's standards) and the platform traps on clyde that make bench numbers swing. Owner dates are 2026-10-30 unless noted.

## Owner standards for bench work

### Script development, not benchmarks
`feedback-benchmark-script-development-is-one-script-at-a-time-not-bench-rows` — Owner correction (dated 2026-10-31 in the note), ending a session that ran whole cmpbench rows twice on XFS, GFS2 and OCFS2 for hours: "We aren't doing benchmark tests. We are doing script development." "You run it once, you check it, you run it again. Did it variate? ... If yes ... you go back and you rework the script to ensure that you don't get any [...] variance."
- ONE workload script at a time: run, check, run again; if they differ rework THAT script (or the platform under it). Iteration count is not the point; the reproducible script is.
- Next script only when the current gives the same output run after run (no variance, or a very tiny bit).
- Do NOT run full cmpbench.sh rows, every workload on several filesystems, or "qualify" by rows. Benchmarks start only after every script is done.
- Develop on the simplest filesystem that runs the script (XFS 1-node; a 2-node clustered fs only for shared/2-node scripts); say plainly which scripts are done and which not.
- Lay out what each step will run and roughly how long before running; never surprise the owner with hours of rows.

### Tests must reproduce; no smoothing
`feedback-tests-must-reproduce-never-repeat-to-smooth-stop-on-unexplained-variance` — Owner, looking at three-run spreads (MeshXFS fio seq_write 1,780 / 1,991 / 951 MiB/s on 0.90.134; 1,353 / 503 / 606 on 0.90.135): "if I had been doing these tests and I did one test and it did 1780 in the next 1991 I'd be kind of like wait a minute what happened there and then if the third one was 951 I would stop everything and say wow what happened here ... I wouldn't continue on." "In my entire career of engineering. I never repeated tests simply to smooth data. What I did was I insured the test produced accurate data every single time. You can repeat the test a thousand times, it produces the same result. So then, from then on forever, anytime I needed to do the test, I could trust the result." Also "How many admins do you think are going to run three FIO tests just to see what the median is?" and "what is most important is finding out how to get each test with very little variance."
- Never propose medians, repetitions or confidence bands as the fix; a non-reproducing test is a broken test or a defective system; find which.
- Qualify a workload once: back-to-back runs from a defined starting state (caches dropped, writeback finished, background frees drained, same layout) agree within a few percent; then a single run is the result.
- A result outside the qualified band during a run stops the run and preserves state and logs; never roll on to the next workload.
- A filesystem whose result depends on what the previous job left behind has a defect.
- "What else was running on the host" was judged beside the point by the owner; the useful question is what makes each run start from the same state and measure the same thing.

### Qualify with two runs
`feedback-qualify-a-test-with-two-runs-never-repeat-past-the-point-it-decides` — Owner, after a session ran 5 back-to-back runs per test: "If you run a test and you run it again and there's no variance between the two tests, then you know your test is good ... you gotta stop doing it. Use a little bit of logic."
- Qualifying = 2 back-to-back runs from the defined starting state. Disagree beyond the bar -> broken, stop and fix (runs 3-5 add nothing). Agree -> passes.
- Afterwards each filesystem/release gets ONE run; bench/cmpbench/bands.py compares each single run with the previous run of the same row against the test's measured noise.
- Every repetition must decide something; applies to platform A/Bs and probes too.
- Data: the 5-run qualification gave the same verdicts as its first two runs (rand_read_buf 9.1% vs 9.5% over 5; md-private stat 9.7% vs 11.2%; tree-untar-rm 0.6% vs 2.5%); the 990 EVO Plus failure showed on run 2 (1894 then 676). Owner considered 3; 2 kept because no measured case needed a third run to fail.

### Bench runs alone on clyde
`feedback-clyde-bench-runs-alone-no-other-bench-or-rig-lane` — Owner: "if we are doing a bench on clyde no other benches can run." No other bench row (any track), no rig lane beside it.
- Why: bench LUN (SCST `cmpnvme`, vdisk_fileio o_direct on the 990 EVO Plus) shares the NVMe, SCST target, clyde's root ext4/jbd2 and CPUs. A rig lane's prep suspends the SCST target target-wide, stalling the bench LUN mid-measurement.
- Before a clyde bench: no rig-group run holding /tmp/mxfs_run.lock, no other cmpbench driver, no VM outside the row's nodes, no other initiator logged into the bench target.
- Harness should enforce it (exclusive /tmp/mxfs_run.lock via tests/lib/runlock.sh runlock_take, plus a bench-wide lock), re-checking before each workload; a violation mid-row voids the run. The old cmpbench.sh took the lock SHARED, letting rig-group runs proceed beside the bench — that was the gap.

### What a Proxmox benchmark measures
`feedback-proxmox-benchmark-measures-vms-and-host-cost-not-the-host-filesystem` — Owner, after seeing bench/cmpbench results: the bench measured the filesystem (fio/mdtest/tree on clyde's libvirt VMs as nodes and on physical Proxmox hosts directly) while the only VM-on-Proxmox workload (guests-*) failed for every filesystem — "apples to oranges".
- "a virtualization admin is going to give a rat's ass how the host did. They are going to absolutely need to know what the VMs do": guest I/O performance and latency, and clean HA-migration and live-migration.
- Host cost counts: "Let's say I have a two node Proxmox cluster ... I get 3 Gbps out of that file system. But it pegs my CPU at 100% and I can't run any more VMs on it than two VMs on two physical hosts. No admin is going to run that file system." Hundreds/thousands of VMs need a speed vs host-cost balance.
- "integrity is a MUST HAVE - no one is going to use any file system on any host that crashes the host or the VMs. No one. It's a deal killer." Same for data integrity, measured from inside the guests: acknowledged guest writes intact after host power cuts, HA failover, live migration, partitions and path loss.
- Host-level numbers may appear as a "physical host benchmark" section; admins do not care.
- Apply: run the fs as Proxmox shared VM storage, measure in guests: performance, guest integrity, host CPU/memory per unit of guest throughput, VM density at acceptable latency, lifecycle ops (clone, snapshot, backup), live migration, HA failover (restart time, fencing). Integrity and stability are gates before any performance number counts. Never present clyde libvirt-VM or host-level numbers as what a Proxmox user sees.

### Workload scope per filesystem
`feedback-benchmark-workload-scope-meshxfs-all-cetrafs-virt-only-on-pve9-7x` — Owner, adding CetraFS (~/src/cetrafs, github.com/cetrafs/cetrafs) to bench/cmpbench: "meshXFS is a POSIX clustered filesystem so all benches apply to it ... whereas cetra is a VMFS replacement so only the virt workloads apply to it ... and only on pve9 7 kernels". Then "you can test CetraFS on the host itself, yes? its not HUGELY useful but interesting" -> host-level rows allowed as a labelled secondary section. "only do the tests appropriate for the FS - just like we do XFS" (XFS = single-node reference, skips shared workloads). "instead of installing from source, you should prob use the latest release" (0.9.1: cetrafs-dkms_0.9.1_all.deb + cetrafs-tools_0.9.1_amd64.deb from GitHub release; copies in dist/cetrafs-0.9.1/).
- Nested Proxmox hosts are no place for the VM benchmark: "we dont care how well PVE9 nested hosts (qemu vms) run the filesystem ... we need to know how well the VMs on the filesystem do"; for MeshXFS both matter. A clyde LUN and a QNAP LUN to pve1/pve2 cross the same 1 Gb link, so one CAW storage (QNAP) suffices.
- CetraFS: VM workloads (guests-*, VM-centric Proxmox benchmark) on physical PVE 9 hosts with 7.x pve kernel and a CAW LUN (pve1/pve2 on the QNAP). Secondary host-level section only with large-file workloads: fio-own, fio-own-buf, fio-shared-overlap, fio-shared-stripe, integ-ledger/-overlap/-raw/-powercut/-partition. Never file-count workloads (tree-*, md-*, devtree): stock mkfs.cetra holds 1 inode per 4 MiB capped at 65536 by design. Never on clyde's v-nvme libvirt guests (Ubuntu 6.8). Not on DRBD (no COMPARE AND WRITE, single mounter).
- MeshXFS: every workload on every track. Install every filesystem from released packages, never a source build.

### Decide by evidence, do not ask which
`feedback-decide-design-and-host-choices-by-evidence-and-report-never-ask-which` — The session laid out two GFS2-on-DRBD fencing designs (disk SBD + standalone dlm_controld vs diskless SBD + Pacemaker) and asked the owner to pick; earlier it asked whether to remove stale 6.17 kernel headers that broke a package postinst. Owner: "So if you were running autonomously, what choices would you make?" then "Okay, so why are you asking me?" Extends feedback-pick-the-next-item-and-start-never-ask-which to design, host package hygiene and lab setup.
- Decide by evidence and project rules (documented configs, least invasive host change, nothing that waits on a person), act, report in one or two lines with the reason. Ask only for genuinely owner decisions: spending, outward-facing, irreversible data change, or no evidence can settle it.
- Decided that day: disk-based SBD on a 16 MB clyde SCST LUN (added after the clyde bench, since an SCST change suspends the target), sbd on the iTCO hardware watchdog so Proxmox's softdog/watchdog-mux stay untouched, dlm_controld standalone with fence_sbd; remove only proxmox-headers-6.17.2-1-pve (keep the 6.17 fallback kernel) so cetrafs-dkms's postinst stops building for an unsupported kernel.

## Platform traps (clyde bench rig), all measured 2026-10-30

### 990 EVO Plus write cache
`trap-clyde-990-evo-plus-write-cache-makes-every-write-bench-number-depend-on-the-run-before` — bench/cmpbench/platform_qual.sh host layer (fio on the LUN's backing image from clyde, no SCST, no VM, no fs, all VMs off), bench's fio-own phases, 5 runs.
- Samsung 990 EVO Plus 2TB NVMe (clyde root disk; backs cmpnvme and every lane/pool image under /home/steve): seq_write 1894 / 676 / 750 / 744 / 518 MiB/s, 185% spread, p99 32 ms -> ~500 ms (results-qual/host/20261030T155808Z). Run 1: ~2800 MiB/s for ~20 s then a step down after ~80 GB written; later runs wander 209-1107 MiB/s per 10 s window. Not thermal: composite peaked 62 C vs 81 C warning, Warning Comp. Temperature Time 0. 920 GB of 2 TB used, shared with root ext4/jbd2 and VM qcow2 roots.
- Samsung 870 EVO 2TB SATA (/dev/sda = /mxfs, XFS; backs cmpsata), results-qual/sata/host/*: seq_write 505-507 MiB/s (0.6%), seq_read 538-539 (0.0%), rand_write 4k 84,270-84,947 IOPS (0.8%), rand_read 4k 96,655-97,348 (0.7%); flat in every run (10 s windows 500-508) across ~186 GB written; 41 C peak. Seq numbers are the SATA link ceiling.
- Consequences: any write-heavy number on a cmpnvme/lane/pool LUN depends on minutes-before writes; the 0.90.134/0.90.135 comparison's seq_write cells measured that, not the filesystems. Before blaming a fs for swing on clyde, run platform_qual.sh host on the same LUN. Fitting the workload inside the 990's cache with rests is no fix (cache moves with fill and other writers; post-cache rate swings 5x). /mxfs also holds rig pool LUN images (/home/steve/disks -> /mxfs/disks), /mxfs/vms, /mxfs/evidence: write only inside the cmpsata image (platform_qual.sh refuses unless target is SCST's backing file, 64 GiB, fully allocated; fio allow_file_create=0). pve1/pve2's DRBD sits on consumer Samsung 850 EVOs: qualify before trusting.

### Guest IRQ vCPU placement
`trap-bench-guest-io-swings-with-workload-placement-next-to-storage-nic-irq-vcpu` — (platform_qual.sh lun on cmpsata from test11; tests/iscsi_path_cpu_probe.sh.) Raw-LUN 4 KiB random write from a 2-vCPU guest swung 21k-52k IOPS second to second (11-14% run spread) while the bare drive held 85k flat. Ruled out: host NUMA pinning of vCPUs/emulator/vhost/SCST vdisk threads (bench/cmpbench/pin.sh; fixed SEQUENTIAL variance, seq_write 1.6% -> 0.0%, read p99 stalls gone, not random); performance governor (14.4%, reverted); pinning SCST iscsird/iscsiwr pool to node 0 (13.0%; pool not per-CPU, floated on node 1, 112 threads shared by every SCST target); the drive (sda write latency 0.03 ms fast and slow seconds).
- Cause (A/B): guest virtio storage NIC (one rx + one tx queue) takes ALL receive interrupts on one vCPU. fio held on rx vCPU = 29.9k IOPS (0.2%), on the other = 48.6k (1.1%), unpinned swings between.
- Fix: dedicated guest storage vCPU — 3 vCPUs, storage NIC IRQs on vCPU 2, `systemctl set-property --runtime {user,system}.slice init.scope AllowedCPUs=0-1` (platform_qual.sh PQ_STORAGE_VCPU=2). Result 50.7k-51.4k IOPS, 1.4% spread, p99 0.8-1.3 ms.
- vhost-net workers are threads INSIDE the qemu process (comm vhost-<qemupid>) under /proc/<qemupid>/task; libvirt emulatorpin covers them.

### iSCSI zero-window read stalls
`trap-iscsi-guest-softirq-receive-zero-window-stalls-reads-200ms` — cmpsata (870) from test11, with NUMA pinning and dedicated storage vCPU. 1 MiB QD32 seq reads ran 483-510 MiB/s, p99 246-261 ms every run (normal 540 MiB/s, p99 ~60 ms). Host /proc/diskstats once a second showed ~30 in flight, LOOKING like a drive stall; it was not (sampled in-flight is no proof of outstanding commands during a gap).
- Proof: trace-cmd block:block_rq_issue/complete on host sda: 13 completion gaps of 175-182 ms in 15 s, ZERO requests outstanding. Clyde-side fio on the same region between two slow guest reads: 540 MiB/s. nstat over one slow run: guest TcpExtTCPToZeroWindowAdv +18, host TcpExtTCPWinProbe +17; host socket rto:201 ms (persist timer = RTO). Guest iscsi_tcp recv_from_iscsi_q=N (receive in softirq); Y (applies to new connections: set between logout and login) -> 540 MiB/s, p99 59.5 ms, zero new zero-window advertisements or probes.
- Falsified (one-variable A/Bs): drive globally busy (QD1 probe other region), flash layout, guest root qcow2 flushing the bench drive (moved to NVMe: seq_write 495->512 only), SCST threads_num 8->1, 15 s idle gap, guest reboot, sda scheduler none vs mq-deadline.
- Fix in bench/cmpbench/node/attach.sh third arg `recvq` (cmpbench.sh passes it on VM tracks; integ.sh rejoin and platform_qual.sh too). Not applied on the physical pair (its other iSCSI sessions would get it).
- All 32 test VM roots live on /mxfs (the 870) via /home/steve/vms/qemu -> /mxfs/vms/qemu since 2026-10-22; a bench guest's root I/O and 5 s journal flushes hit the bench drive unless its root is moved (test11's copy: /home/steve/vms-bench/test11/test11, original XML in bench/cmpbench/vmxml/).

### Working set at guest memory edge
`trap-bench-working-set-at-guest-memory-edge-makes-cached-metrics-swing` — XFS 1-node on cmpsata from test11, 2 runs per change (cmpbench.sh, fresh fs each run).
- Guest ballooned to 2.5 of 4 GiB: fio-own-buf rand_read_buf (2 GiB file) 9.1% apart, md-private stat 9.7%. Full 4 GiB (virsh setmem --config, balloon at max): 3.1% and 3.1%.
- With 4 GiB, md-private unlink 7.2%: mdtest phases ran back to back with create's metadata unwritten. mdtest -Y (sync at end of each phase, inside timing) -> unlink 2.4%.
- -Y made stat 22% apart: create hit the 2,000,000-item cap whose inodes about fill 4 GiB; clean inodes are reclaimable, so stat depended on reclaim (before -Y dirty inodes could not be evicted, so stat looked steady). ITEMS 2M -> 1M: create 2.7%, stat 2.6% (~330k ops/s, all cached), unlink 4.6%.
- Rules: a cache-served metric needs working set well inside (or well outside) guest memory; at the edge it measures reclaim luck. Every timed phase ends durable (sync inside the span), like untar/rm syncfs. Guest vCPUs and memory are platform: cmpbench.sh writes `GUEST <node> vcpus= mem_kib=` into config.txt, bands.py keys on it; bench guests test11/test12 run 3 vCPUs / 4 GiB unballooned.
