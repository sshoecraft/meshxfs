# The 2-node failure tests the first pass could not judge:
#   - GFS2's power cut and partition: GFS2 withdrew on the survivor after the
#     first cut-and-rejoin cycle and every later cycle could not run; the
#     cause preceding the withdraw was not kept (a failed gate now keeps each
#     node's whole kernel log);
#   - OCFS2's partition: the survivor probe gave a node 60 s, under OCFS2's
#     documented eviction time; it now gives 180 s and records the wait.
# Each invocation forms the filesystem fresh, as every row does.
#
#   CMPBENCH_RESULTS=bench/cmpbench/results-0.90.134 bench/cmpbench/queue.sh bench/cmpbench/queues/v-nvme-failure-rerun-0.90.134.q

CMPBENCH_NODES=test11,test12 v-nvme gfs2 2 integ-powercut integ-partition
CMPBENCH_NODES=test11,test12 v-nvme ocfs2 2 integ-partition
