# The VM track on clyde's NVMe LUN, MeshXFS 0.90.134: every row the full
# standard set (cmpbench.sh's default list), one row at a time, 3 runs each.
# The development trees come from a copy on clyde's own disk, so this queue
# never touches the QNAP, which the pair's queue measures at the same time.
#
#   CMPBENCH_RESULTS=bench/cmpbench/results-0.90.134 bench/cmpbench/queue.sh bench/cmpbench/queues/v-nvme-0.90.134.q

# 2 nodes: test11/test12 carry 0.90.134
CMPBENCH_NODES=test11,test12 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme xfs 1
CMPBENCH_NODES=test11,test12 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme gfs2 2
CMPBENCH_NODES=test11,test12 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme ocfs2 2
CMPBENCH_NODES=test11,test12 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme mxfs-tcp 2

# the 4- and 8-node rows' VMs move from 0.90.132 to 0.90.134 between rows,
# so no DKMS build runs inside a measured row
run vm_package.sh /home/steve/src/mxfs/dist/0.90.134/mxfs_0.90.134_amd64.deb 0.90.134 test13 test14 test15 test16 test19 test20 test21 test22 test23 test24 test25 test26

CMPBENCH_NODES=test13,test14,test15,test16 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme gfs2 4
CMPBENCH_NODES=test13,test14,test15,test16 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme ocfs2 4
CMPBENCH_NODES=test13,test14,test15,test16 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme mxfs-tcp 4

CMPBENCH_NODES=test19,test20,test21,test22,test23,test24,test25,test26 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme gfs2 8
CMPBENCH_NODES=test19,test20,test21,test22,test23,test24,test25,test26 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme ocfs2 8
CMPBENCH_NODES=test19,test20,test21,test22,test23,test24,test25,test26 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme mxfs-tcp 8
