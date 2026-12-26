# MeshXFS 0.90.135 on the VM track (clyde's NVMe LUN): the MeshXFS rows and workloads that failed in
# results-0.90.134 (REPORT.md), re-run on the same nodes, one row at a time, 3 runs each.
#   2n and 8n failed nearly every workload (most through their filesystem checks): their full standard set.
#   4n failed devtree, tree-untar-rm and tree-walk.
# The nodes move to 0.90.135 the way a user upgrades (vm_package.sh: apt + DKMS), before any measured row.
#
#   CMPBENCH_RESULTS=bench/cmpbench/results-0.90.135 bench/cmpbench/queue.sh bench/cmpbench/queues/v-nvme-mxfs-rerun-0.90.135.q

run vm_package.sh /home/steve/src/mxfs/dist/0.90.135/mxfs_0.90.135_amd64.deb 0.90.135 test11 test12 test13 test14 test15 test16 test19 test20 test21 test22 test23 test24 test25 test26

CMPBENCH_MXFS_RELEASE=0.90.135 CMPBENCH_NODES=test11,test12 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme mxfs-tcp 2
CMPBENCH_MXFS_RELEASE=0.90.135 CMPBENCH_NODES=test13,test14,test15,test16 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme mxfs-tcp 4 devtree tree-untar-rm tree-walk
CMPBENCH_MXFS_RELEASE=0.90.135 CMPBENCH_NODES=test19,test20,test21,test22,test23,test24,test25,test26 CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees v-nvme mxfs-tcp 8
