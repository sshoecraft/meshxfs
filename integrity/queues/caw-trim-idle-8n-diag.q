# Diagnostic, not a release run: devtree on 8-node CAW with the share bound's idle window at 30 s
# instead of 2 s (caw_trim_idle_ms), one change against the release build's run.
# The release build's 8-node CAW devtree (results v-sata/mxfs-caw/8n/20261221T070530Z) ran out
# its 420 s copy bound on three nodes: OrcaSlicer 210-420 s and ccenv 27-50 s, where TCP at 8
# nodes took 58-64 s and 3-7 s, and TensorRT, copied while every node was under its share
# (2,047 inodes against 6,144), took 13-15 s on both.  Hypothesis: the cost is the bound taking
# back grants of files written seconds before, each release waiting out that file's flush.  At
# 30 s the bound takes mostly grants writeback has already cleaned.  Disproved if OrcaSlicer
# still takes over 200 s.  Its results go under their own directory, never the release's.
#
#   harness/queue.sh integrity/queues/caw-trim-idle-8n-diag.q
INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees CMPBENCH_REPS=1 CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_MODARGS=caw_trim_idle_ms=30000 CMPBENCH_MXFS_PROBES=P-CAW-TRIM-DECIDE CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-caw 8 devtree
