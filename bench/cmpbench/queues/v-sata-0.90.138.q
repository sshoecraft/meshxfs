# The filesystem test on the release build 0.90.138 (dist/0.90.138's own package): its numbers go on
# bench/RESULTS.md before the release is committed and published.
#
# XFS first: the host has changed since the other filesystems' rows of 2026-11-02 (moved, 94 GB of
# RAM to 78 GB).  If XFS repeats its own November numbers inside the bench's noise bands, the GFS2 and OCFS2
# rows stand; if not, they are run again (the last two lines, commented out).
#
#   harness/queue.sh bench/cmpbench/queues/v-sata-0.90.138.q
bench v-sata xfs 1
CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb bench v-sata mxfs-caw 2
CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb bench v-sata mxfs-tcp 2
#bench v-sata gfs2 2
#bench v-sata ocfs2 2
