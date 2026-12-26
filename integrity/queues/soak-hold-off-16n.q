# Diagnostic, not a release run: the soak at 16 nodes with the pre-acquire hold off, before the release
# is rebuilt with that default.  At 8 nodes the hold off gave 6.3 s (on-disk locks) and 13.4 s (network
# locks) as the slowest operation, against 29.2 and 43.9 s with it on.  A wait for one directory grows
# with the nodes in it, so 16 nodes over the network lock manager is the closest to the 30 s limit.
# Predicted: no operation past 30 s, preacq_exhaust_n 0.  Falsified: either.
#
#   harness/queue.sh integrity/queues/soak-hold-off-16n.q
CMPBENCH_PLATFORM=rig INTEG_SOAK_STACKS_S=2 INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_MODARGS=preacq_hold_ms=0 CMPBENCH_MXFS_PROBES=P-PREACQ,P271-,P1-AGWAIT CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-tcp 16 integ-soak
CMPBENCH_PLATFORM=rig INTEG_SOAK_STACKS_S=2 INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_MODARGS=preacq_hold_ms=0 CMPBENCH_MXFS_PROBES=P-PREACQ,P271-,P1-AGWAIT CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-caw 16 integ-soak
