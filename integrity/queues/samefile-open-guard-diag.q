# Diagnostic, not a release run: integ-samefile on 2-node CAW with the destructive-inactivation
# guards' probes on, to read what the open-holder guard (B6, xfs/xfs_inode.c P87-OPEN-CHECK) and
# the release-time open publication (xfs/xfs_mxfs_bast.c P90-OPEN-PUBLISH) saw when an unlinked
# file still open on the other node was freed (0.90.138 release run, mxfs-caw 2n
# 20261220T192440Z integ-samefile: P-INACT-LOCAL-EPOCH verdict=ours, then two files sharing blocks).
# Its results go under their own directory, never the release's.
#
#   harness/queue.sh integrity/queues/samefile-open-guard-diag.q
INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_REPS=3 CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_PROBES=P87-OPEN,P90-OPEN-PUBLISH,P-SOLE-SURVIVOR,P2I-INACT-UPG,P977,P-INACT CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-caw 2 integ-samefile
