# Diagnostic, not a release run: is the shared-directory freeze of the 8-node on-disk-lock soak
# (D-8CAW-SOAK-SHARED-DIR-RENAMES-AND-UNLINKS-STALL-EVERY-NODE-38-47S) the pre-acquire hand-off's
# pre-grant hold?  A rename or unlink keeps the victim's AG held (preacq_hold_ms, 6000) while it
# waits to take its inode locks again; a create on another node holds the shared directory and waits
# for that AG in xfs_dialloc.  Nothing but the hold's timer ends that.
# Predicted if so: with the hold on, each long wait has P-PREACQ-HOLD-FIRED in it on some node, about
# 6 s apart (outcome=lost relocks near the bound); with preacq_hold_ms=0 none fire and no operation
# passes ~13 s.
# Falsified: long waits with no hold fired in them, or the same waits at preacq_hold_ms=0.
#
#   harness/queue.sh integrity/queues/soak-hold-ab-8n.q
INTEG_SOAK_STACKS_S=2 INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_MODARGS=preacq_hold_ms=0 CMPBENCH_MXFS_PROBES=P-PREACQ,P271-,P1-AGWAIT CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-caw 8 integ-soak
INTEG_SOAK_STACKS_S=2 INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_MODARGS=preacq_hold_ms=6000 CMPBENCH_MXFS_PROBES=P-PREACQ,P271-,P1-AGWAIT CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-caw 8 integ-soak
