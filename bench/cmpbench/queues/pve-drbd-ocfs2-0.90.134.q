# OCFS2 on the physical pair's dual-primary DRBD resource, beside the 0.90.134
# comparison's MeshXFS and XFS DRBD rows (queues/pve-0.90.134.q left it out;
# it ran clean on this pair in the 0.90.132 set,
# results/p-drbd/ocfs2/2n/20261028T013343Z).  Stock o2cb, default fencing
# (reset), as the comparison runs OCFS2 everywhere: if it fences a host, that
# is OCFS2's result.  The host-level set only: the guests-* workloads fail for
# every filesystem until the guest harness is fixed.
#
#   CMPBENCH_RESULTS=bench/cmpbench/results-0.90.134 bench/cmpbench/queue.sh bench/cmpbench/queues/pve-drbd-ocfs2-0.90.134.q

p-drbd ocfs2 2 fio-own fio-own-buf fio-shared-overlap fio-shared-stripe md-private md-shared md-samename tree-untar-rm tree-walk integrity integ-ledger integ-overlap integ-raw integ-churn
