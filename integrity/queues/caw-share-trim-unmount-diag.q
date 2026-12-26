# Diagnostic, not a release run: devtree on 4-node CAW with the lock-table share bound's probes
# on, to read what left a stale entry in a node's held list at unmount.  The 0.90.138 rerun of
# devtree (mxfs-caw 4n 20261221T022249Z, the first with caw_held_share) passed its data checks,
# but test12's release-all found slot 5882 (the superblock summary key, ino 813694977) on its held
# list as a tombstone (P257-RELEASEALL-LOST rc=-9), so its departure was refused as unclean
# (P259-DEPART-UNCLEAN) and the check found its journal slice unreplayed.  No earlier run of the
# release logged it; that run is the only one in which the share bound gave back locks
# (P-CAW-SHARE-TRIM).  Hypothesis: the bound's EX request for the summary key is served as an
# orphan release (P-SB-SUMMARY-BAST action=orphan-release) and interleaves with the unmount's own
# grant of it.  Its results go under their own directory, never the release's.
# First pass (20261221T031404Z): reproduced in r1 on test14, slots 1593 and 1036, with every
# summary-key request refused under a live holder: the hypothesis did not hold.  Second pass, on
# caw_relall_stale_clear: P257-RELEASEALL-STALE names each such slot's resource and whether the
# local request registry still held a tenure on it.  Second pass (20261221T043132Z): every node
# departed clean (test13 stale=1, no tenure warning), but test12's churn-over ran out its 420 s
# with the bound taking back every lock it met.  Third pass, on caw_trim_idle_ms: the bound's
# requests are served only on idle cached inodes (P-CAW-TRIM-DECIDE).
#
#   harness/queue.sh integrity/queues/caw-share-trim-unmount-diag.q
INTEGRITY_RESULTS=/home/steve/.local/state/mxfs/integrity/diag CMPBENCH_DEVTREE_SRC=/src/cmpbench_devtrees CMPBENCH_REPS=2 CMPBENCH_KLOG_TAIL=0 CMPBENCH_MXFS_RELEASE=0.90.138 CMPBENCH_MXFS_PROBES=P-SB-SUMMARY,P-CAW-TRIM-DECIDE,P380-RA-CASRETRY CMPBENCH_MXFS_DEB=/src/mxfs/dist/0.90.138/mxfs_0.90.138_amd64.deb integrity v-sata mxfs-caw 4 devtree
