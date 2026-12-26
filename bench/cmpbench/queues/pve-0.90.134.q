# The physical pair (pve1/pve2), MeshXFS 0.90.134, every row configured as its
# documentation sets it up: the host-level standard set, then guests cloned
# from VM 100 at 2, 4 and 8 (XFS on one host: 2 and 4, eight 2 GiB guests do
# not fit beside the source VM on pve1).  One row at a time.  `vms` (the QNAP
# LUN) is taken offline with mxfs_admin first and brought back at the end.
# OCFS2 runs last: its stock o2cb fencing has rebooted both hosts before, and a
# fence there would void every row after it.
#
#   CMPBENCH_RESULTS=bench/cmpbench/results-0.90.134 bench/cmpbench/queue.sh bench/cmpbench/queues/pve-0.90.134.q

run pve_vms.sh offline

p-qnap xfs 1 fio-own fio-own-buf md-private tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn guests-2 guests-4
p-qnap mxfs-tcp 2 fio-own fio-own-buf fio-shared-overlap fio-shared-stripe md-private md-shared md-samename tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn guests-2 guests-4 guests-8
p-qnap gfs2 2 fio-own fio-own-buf fio-shared-overlap fio-shared-stripe md-private md-shared md-samename tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn guests-2 guests-4 guests-8

p-drbd mxfs-tcp 2 fio-own fio-own-buf fio-shared-overlap fio-shared-stripe md-private md-shared md-samename tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn guests-2 guests-4 guests-8
p-drbd xfs 1 fio-own fio-own-buf md-private tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn guests-2 guests-4

p-qnap ocfs2 2 fio-own fio-own-buf fio-shared-overlap fio-shared-stripe md-private md-shared md-samename tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn guests-2 guests-4 guests-8

run pve_vms.sh online
