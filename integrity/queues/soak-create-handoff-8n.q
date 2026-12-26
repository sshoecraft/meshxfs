# Diagnostic, not a release run: the other edge of the cycle soak-hold-ab-8n.q names.  With
# create_agwait_handoff=1 a create that would wait for a peer-held AG with the shared directory
# pinned lets the directory go first and waits holding nothing (at most twice), so the holder of the
# AG gets the directory at once and its hold ends by itself.
# Predicted: create_agwait_handoff_n > 0 on every node, few or no P-PREACQ-HOLD-FIRED, no operation
# past ~13 s.  Falsified: holds still fire, or long waits stay.
#
#   harness/queue.sh integrity/queues/soak-create-handoff-8n.q
INTEG_SOAK_STACKS_S=2 INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_MODARGS=create_agwait_handoff=1 CMPBENCH_MXFS_PROBES=P-PREACQ,P271-,P1-AGWAIT CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-caw 8 integ-soak
