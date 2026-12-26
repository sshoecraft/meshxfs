# Diagnostic, not a release run: the 30-minute soak on 8 nodes with on-disk locks, to name what holds
# the shared directory while every node waits for it.  The 0.90.138 release run on this module
# (mxfs-caw 8n 20261221T211909Z) stalled all 8 nodes' renames and unlinks twice, 38-40 s and
# 40-47 s, with the drive under the LUN half idle; its kernel ring had wrapped past both.  The logs
# it kept show the same wait in smaller steps, every node at once: 6.2 s five times, 13.0 and 13.4 s.
# Reads: slow_ops.<node>.txt (stacks past 2 s) for the node whose operation or kernel thread is not
# itself waiting for inode 133's lock; kmsg.<node>.txt for its P-NOINO-ACQ-WAIT / P-NOINO-WAIT-REPORT.
# Hypothesis to test (H-SDW1): the holder's own create or unlink waits out the 2000 rounds (~6 s) of
# mxfs_ilock_acquire_from_dlm's wait for a no-inode release, whose drain fence cannot pass log items
# that same transaction holds.  Falsified if the holder's stack is anywhere else.
# H-SDW2, the shape expected inside it: a rename or unlink holds the shared directory (EX grant and
# ILOCK) and waits for a release of the target file's number; the log's oldest item is that directory,
# which the fence cannot write while its ILOCK is held, and noino_acq_takeover does not act because the
# directory is not yet joined to the transaction (no items).  Expected: P-NOINO-WAIT-REPORT
# min_item=[INODE ino=133 ilocked=1] waiter_trans_items=0, P-NOINO-ACQ-WAIT (TIMEOUT) at ~6 s.
# Falsified by a report naming another item, or a waiter whose transaction holds items.
#
#   harness/queue.sh integrity/queues/soak-stall-8n-diag.q
INTEG_SOAK_STACKS_S=2 INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_PROBES=P-NOINO-ACQ-WAIT,P36-EXH-STACK,P36-MHT-REARM,P34-ACQ-SLOW,P72-REQUEUE-LIVE CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-caw 8 integ-soak
