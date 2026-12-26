# Diagnostic, not a release run: soak-hold-ab-8n.q's question over the network lock manager.  There the
# hold was added against a two-node livelock (each node's cached allocation group taken by the other
# while it relocks: P271-PREACQ-EXHAUST, 36-100 s stalls under a host write storm).
# On disk locks preacq_hold_ms=0 took the slowest operation of the 8-node soak from 27.6 s to 6.3 s with
# no exhaust (mxfs-caw 8n 20261221T234916Z).
# Predicted: the same here: with the hold off no operation past ~13 s and preacq_exhaust_n 0.
# Falsified: exhausts, or longer waits with the hold off than on.
#
#   harness/queue.sh integrity/queues/soak-hold-ab-tcp-8n.q
INTEG_SOAK_STACKS_S=2 INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_MODARGS=preacq_hold_ms=0 CMPBENCH_MXFS_PROBES=P-PREACQ,P271-,P1-AGWAIT CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-tcp 8 integ-soak
INTEG_SOAK_STACKS_S=2 INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_MODARGS=preacq_hold_ms=6000 CMPBENCH_MXFS_PROBES=P-PREACQ,P271-,P1-AGWAIT CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-tcp 8 integ-soak
