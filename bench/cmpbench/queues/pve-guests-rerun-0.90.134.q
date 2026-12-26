# The pair's rows that never ran their host-level and integrity sets in the
# first pass, without guests (those wait for queues/pve-guests-0.90.134.q):
#   - OCFS2 on the QNAP: its mount hit two dead XFS mounts left on pve1's
#     /mnt/cmpbench by killed rows, which fs.sh's umount_if (mountpoint(1))
#     did not see; it reads /proc/mounts now;
#   - MeshXFS on the DRBD resource: its mount was refused (P-DRBD-ARM-REFUSED,
#     no third vote) because the pair had no /etc/mxfs/drbd-fence.conf; the
#     guide's section 7 config (agent=self, authority=quorum, the QDevice on
#     serv) is now on both hosts.
#
#   CMPBENCH_RESULTS=bench/cmpbench/results-0.90.134 bench/cmpbench/queue.sh bench/cmpbench/queues/pve-guests-rerun-0.90.134.q

run pve_vms.sh offline
p-qnap ocfs2 2 fio-own fio-own-buf fio-shared-overlap fio-shared-stripe md-private md-shared md-samename tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn
run pve_vms.sh online
p-drbd mxfs-tcp 2 fio-own fio-own-buf fio-shared-overlap fio-shared-stripe md-private md-shared md-samename tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn
