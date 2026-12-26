// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2000-2005 Silicon Graphics, Inc.
 * All Rights Reserved.
 */
#include "xfs_platform.h"
#include "xfs_fs.h"
#include "xfs_shared.h"
#include "xfs_format.h"
#include "xfs_log_format.h"
#include "xfs_trans_resv.h"
#include "xfs_mount.h"
#include "xfs_inode.h"
#include "xfs_trans.h"
#include "xfs_inode_item.h"
#include "xfs_bmap.h"
#include "xfs_bmap_util.h"
#include "xfs_dir2.h"
#include "xfs_dir2_priv.h"
#include "xfs_ioctl.h"
#include "xfs_trace.h"
#include "xfs_log.h"
#include "xfs_icache.h"
#include "xfs_pnfs.h"
#include "xfs_iomap.h"
#include "xfs_reflink.h"
#include "xfs_file.h"
#include "xfs_aops.h"
#include "xfs_zone_alloc.h"
#include "xfs_error.h"
#include "xfs_errortag.h"
#include "xfs_mxfs_dlm.h"
#include "xfs_mxfs_dirshard.h"	/* sharded-parent readdir/fsync */
#include "../../dlm/v5_mount.h"	/* open-tracking publish at open */
#include <mxfs/mxfs_dlm.h>

#include <linux/dax.h>
#include <linux/falloc.h>
#include <linux/backing-dev.h>
#include <linux/mman.h>
#include <linux/fadvise.h>
#include <linux/mount.h>
#if __has_include(<linux/filelock.h>)	/* split out of fs.h in 6.3 */
#include <linux/filelock.h>
#endif
#include <linux/hashtable.h>

#include "mxfs_ioq.h"	/* the DRBD write bound on direct writes */

static void mxfs_open_estale_note(struct file *file, int rc, const char *site);

static const struct vm_operations_struct xfs_file_vm_ops;

/*
 * Decide if the given file range is aligned to the size of the fundamental
 * allocation unit for the file.
 */
bool
xfs_is_falloc_aligned(
	struct xfs_inode	*ip,
	loff_t			pos,
	long long int		len)
{
	unsigned int		alloc_unit = xfs_inode_alloc_unitsize(ip);

	if (!is_power_of_2(alloc_unit))
		return isaligned_64(pos, alloc_unit) &&
		       isaligned_64(len, alloc_unit);

	return !((pos | len) & (alloc_unit - 1));
}

/*
 * Fsync operations on directories are much simpler than on regular files,
 * as there is no file data to flush, and thus also no need for explicit
 * cache flush operations, and there are no non-transaction metadata updates
 * on directories either.
 */
STATIC int
xfs_dir_fsync(
	struct file		*file,
	loff_t			start,
	loff_t			end,
	int			datasync)
{
	struct xfs_inode	*ip = XFS_I(file->f_mapping->host);
	int			error;

	/* (D-512 ruling): -ESTALE, never stale durability — a
	 * poisoned dead incarnation has nothing whose persistence could
	 * be honestly acknowledged */
	error = mxfs_inode_incarn_estale(ip);
	if (error)
		return error;

	/* (docs/dir-sharding.md, stage 1): a sharded parent's
	 * durability spans N containers; until the barrier fsync lands an
	 * honest refusal beats a force of the parent's own (always empty)
	 * dir2 alone. */
	if (mxfs_is_dirshard_parent(ip))
		return -EOPNOTSUPP;

	trace_xfs_dir_fsync(ip);
	return xfs_log_force_inode(ip);
}

/*
 * All metadata updates are logged, which means that we just have to push the
 * journal to the required sequence number than holds the updates. We track
 * datasync commits separately to full sync commits, and hence only need to
 * select the correct sequence number for the log force here.
 *
 * We don't have to serialise against concurrent modifications, as we do not
 * have to wait for modifications that have not yet completed. We define a
 * transaction commit as completing when the commit sequence number is updated,
 * hence if the sequence number has not updated, the sync operation has been
 * run before the commit completed and we don't have to wait for it.
 *
 * If we have concurrent fsync/fdatasync() calls, the sequence numbers remain
 * set on the log item until - at least - the journal flush completes. In
 * reality, they are only cleared when the inode is fully unpinned (i.e.
 * persistent in the journal and not dirty in the CIL), and so we rely on
 * xfs_log_force_seq() either skipping sequences that have been persisted or
 * waiting on sequences that are still in flight to correctly order concurrent
 * sync operations.
 */
static int
xfs_fsync_flush_log(
	struct xfs_inode	*ip,
	bool			datasync,
	int			*log_flushed)
{
	struct xfs_inode_log_item *iip = ip->i_itemp;
	xfs_csn_t		seq = 0;

	spin_lock(&iip->ili_lock);
	if (datasync)
		seq = iip->ili_datasync_seq;
	else
		seq = iip->ili_commit_seq;
	spin_unlock(&iip->ili_lock);

	if (!seq)
		return 0;

	return xfs_log_force_seq(ip->i_mount, seq, XFS_LOG_SYNC,
					  log_flushed);
}

STATIC int
xfs_file_fsync(
	struct file		*file,
	loff_t			start,
	loff_t			end,
	int			datasync)
{
	struct xfs_inode	*ip = XFS_I(file->f_mapping->host);
	struct xfs_mount	*mp = ip->i_mount;
	int			error, err2;
	int			log_flushed = 0;

	trace_xfs_file_fsync(ip);

	/* (D-512 ruling): -ESTALE, never stale durability — and
	 * never flush this shell's pages through its dead bmap (the write-
	 * and-wait below would submit them to blocks that may now belong
	 * to another live file) */
	error = mxfs_inode_incarn_estale(ip);
	if (error)
		return error;

	error = file_write_and_wait_range(file, start, end);
	if (error)
		return error;

	if (xfs_is_shutdown(mp))
		return -EIO;

	xfs_iflags_clear(ip, XFS_ITRUNCATED);

	/*
	 * If we have an RT and/or log subvolume we need to make sure to flush
	 * the write cache the device used for file data first.  This is to
	 * ensure newly written file data make it to disk before logging the new
	 * inode size in case of an extending write.
	 */
	if (XFS_IS_REALTIME_INODE(ip) && mp->m_rtdev_targp != mp->m_ddev_targp)
		error = blkdev_issue_flush(mp->m_rtdev_targp->bt_bdev);
	else if (mp->m_logdev_targp != mp->m_ddev_targp)
		error = blkdev_issue_flush(mp->m_ddev_targp->bt_bdev);

	/*
	 * If the inode has a inode log item attached, it may need the journal
	 * flushed to persist any changes the log item might be tracking.
	 */
	if (ip->i_itemp) {
		err2 = xfs_fsync_flush_log(ip, datasync, &log_flushed);
		if (err2 && !error)
			error = err2;
	}

	/*
	 * If we only have a single device, and the log force about was
	 * a no-op we might have to flush the data device cache here.
	 * This can only happen for fdatasync/O_DSYNC if we were overwriting
	 * an already allocated file and thus do not have any metadata to
	 * commit.
	 */
	if (!log_flushed && !XFS_IS_REALTIME_INODE(ip) &&
	    mp->m_logdev_targp == mp->m_ddev_targp) {
		err2 = blkdev_issue_flush(mp->m_ddev_targp->bt_bdev);
		if (err2 && !error)
			error = err2;
	}

	return error;
}

static int
xfs_ilock_iocb(
	struct kiocb		*iocb,
	unsigned int		lock_mode)
{
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));

	/* nowait-iolock-only: an IOLOCK nowait takes its own DLM try, so the
	 * caller's plain xfs_iunlock pairs.  An ILOCK here would not (D-0532). */
	WARN_ON_ONCE(lock_mode & (XFS_ILOCK_EXCL | XFS_ILOCK_SHARED));
	if (iocb->ki_flags & IOCB_NOWAIT) {
		if (!xfs_ilock_nowait(ip, lock_mode))
			return -EAGAIN;
	} else {
		xfs_ilock(ip, lock_mode);
	}

	return 0;
}

/*
 * 0.84.2: the READ path's IOLOCK ride, as a fallible acquire.  The cluster
 * grant under it may be abandoned (the master never acknowledged the
 * request past the budget, or this task was killed); the read then fails
 * with nothing held instead of waiting without bound.  Reads only: nothing
 * is dirty here and no transaction is open.  The write path keeps
 * xfs_ilock_iocb, because a failed acquire there has not been audited.
 */
static int
xfs_ilock_iocb_read(
	struct kiocb		*iocb,
	unsigned int		lock_mode)
{
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));
	extern int		mxfs_ilock_fallible(struct xfs_inode *, uint);

	/* nowait-iolock-only (see xfs_ilock_iocb) */
	WARN_ON_ONCE(lock_mode & (XFS_ILOCK_EXCL | XFS_ILOCK_SHARED));
	if (iocb->ki_flags & IOCB_NOWAIT) {
		if (!xfs_ilock_nowait(ip, lock_mode))
			return -EAGAIN;
		return 0;
	}
	if (!ip->i_mount->m_mxfs_dlm) {
		xfs_ilock(ip, lock_mode);
		return 0;
	}
	return mxfs_ilock_fallible(ip, lock_mode);
}

/*
 * 0.84.10 (D-0958): the WRITE path's IOLOCK ride, as a fallible acquire, at
 * every acquire that precedes any data movement: the first ride of each
 * writer (buffered, DAX, aligned / atomic / unaligned direct), the relock for
 * security-attribute removal and the exclusive re-take before EOF zeroing in
 * xfs_file_write_checks.  At each of these nothing has been copied, dirtied,
 * allocated or submitted: generic_write_checks and the layout break are the
 * only work behind them, and the ordinary error return unwinds them.  The
 * cluster grant under the ride may be abandoned (unacknowledged by a live
 * master past the budget, or this task killed), and the write then fails
 * with -EIO holding nothing instead of waiting without bound.
 *
 * NOT converted: the exclusive retry of an unaligned direct write after an
 * -EAGAIN under IOMAP_DIO_OVERWRITE_ONLY, and the COW retry of an atomic
 * write.  Those re-acquire after a first attempt that may already have
 * submitted part of the range, and an error there would report a write that
 * partly landed as -EIO; they keep the blocking acquire until that boundary
 * is audited for what it must return.  IOCB_NOWAIT never enters the wait:
 * it takes the nowait local lock as before.
 */
static int
xfs_ilock_iocb_write(
	struct kiocb		*iocb,
	unsigned int		lock_mode,
	const char		*stage)
{
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));
	extern int		mxfs_ilock_fallible(struct xfs_inode *, uint);
	int			ret;

	/* nowait-iolock-only (see xfs_ilock_iocb) */
	WARN_ON_ONCE(lock_mode & (XFS_ILOCK_EXCL | XFS_ILOCK_SHARED));
	if (iocb->ki_flags & IOCB_NOWAIT) {
		if (!xfs_ilock_nowait(ip, lock_mode))
			return -EAGAIN;
		return 0;
	}
	if (!ip->i_mount->m_mxfs_dlm) {
		xfs_ilock(ip, lock_mode);
		return 0;
	}
	ret = mxfs_ilock_fallible(ip, lock_mode);
	if (ret)
		pr_warn_ratelimited(
		    "mxfs: P958-WRITE-REFUSED ino=%llu stage=%s mode=%s rc=%d comm=%s -- write refused: the cluster acquire was abandoned; failing the write with nothing held instead of waiting on it\n",
			(unsigned long long)ip->i_ino, stage,
			lock_mode == XFS_IOLOCK_EXCL ? "excl" : "shared", ret,
			current->comm);
	return ret;
}

/*
 * `stage` names the ride for the refusal line; NULL keeps the blocking
 * acquire (no caller passes NULL since 0.84.12 — every writer's ride,
 * first or retry, is an audited boundary).
 */
static int
xfs_ilock_iocb_for_write(
	struct kiocb		*iocb,
	unsigned int		*lock_mode,
	const char		*stage)
{
	ssize_t			ret;
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));

	ret = stage ? xfs_ilock_iocb_write(iocb, *lock_mode, stage) :
		      xfs_ilock_iocb(iocb, *lock_mode);
	if (ret)
		return ret;

	/*
	 * If a reflink remap is in progress we always need to take the iolock
	 * exclusively to wait for it to finish.
	 */
	if (*lock_mode == XFS_IOLOCK_SHARED &&
	    xfs_iflags_test(ip, XFS_IREMAPPING)) {
		xfs_iunlock(ip, *lock_mode);
		*lock_mode = XFS_IOLOCK_EXCL;
		return stage ?
			xfs_ilock_iocb_write(iocb, *lock_mode, "remap-excl") :
			xfs_ilock_iocb(iocb, *lock_mode);
	}

	return 0;
}

/*
 * A READ ANSWERS FOR ITS BYTES WHEN THEY ARRIVE
 * (D-WITHDRAWAL-DOES-NOT-WAIT-FOR-READS-ALREADY-PAST-THE-SHUTDOWN-CHECK).
 *
 * A read is admitted before it starts: the shutdown check, and the
 * incarnation's authority through the cluster lock it takes.  Then it takes an
 * extent mapping and submits a bio, or copies folios already cached, and
 * nothing waits for it at the withdrawal.  Nothing could: a bio queued on a
 * dead path, in the multipath queue or in an iSCSI session's recovery is
 * served whenever it reaches the target, and a Write Exclusive reservation
 * stops no read.  Served after the survivors recovered this node, it returns
 * blocks they freed and wrote to another file.  So a read answers at the end
 * as well: once its bytes are in the caller's buffer it asks
 * mxfs_mount_read_trusted (the mount not shut down, and the clock before the
 * earliest moment a peer may count this node dead), and on no it fails with
 * EIO, its file position unmoved and, where this task can reach the caller's
 * buffer, the bytes it copied zeroed.  What a read returns was then on the LUN
 * before any survivor could have changed it.  Three places:
 *   - every return of ->read_iter that carries bytes (xfs_file_read_iter);
 *   - the completion of an asynchronous direct read, which comes after the
 *     call returned (xfs_dio_read_recheck_end_io); its buffer cannot be
 *     reached from there, so it is the EIO alone;
 *   - splice, whose bytes would reach the pipe before any check: it reads
 *     through ->read_iter into pages of its own (copy_splice_read) and gives
 *     the pipe nothing on a refusal.
 * 1 is the default: a read parked past its shutdown check through the
 * survivor's recovery returned another file's bytes with 0 and failed with EIO
 * with 1, twice each on one build.  0, the control, does none of it.
 */
int mxfs_withdraw_read_recheck = 1;
module_param_named(withdraw_read_recheck, mxfs_withdraw_read_recheck, int, 0644);
MODULE_PARM_DESC(withdraw_read_recheck,
	"on a clustered mount a read whose bytes arrive after the mount shut down, or once its authority could have lapsed, fails with EIO instead of returning them (1 = on, the default; 0 = off)");
static atomic_t mxfs_read_recheck_refused = ATOMIC_INIT(0);
module_param_named(withdraw_read_recheck_refused,
		   mxfs_read_recheck_refused.counter, int, 0444);
MODULE_PARM_DESC(withdraw_read_recheck_refused,
	"reads whose arrived bytes withdraw_read_recheck refused (EIO)");

static void
mxfs_read_recheck_note(
	struct xfs_inode	*ip,
	const char		*site,
	ssize_t			bytes)
{
	atomic_inc(&mxfs_read_recheck_refused);
	pr_warn_ratelimited(
	    "mxfs: P-READ-RECHECK-REFUSED ino=%llu site=%s bytes=%zd shutdown=%d -- the read's bytes arrived after this node's reads stopped being current (shut down, or its authority could have lapsed); EIO instead of them\n",
		(unsigned long long)ip->i_ino, site, bytes,
		xfs_is_shutdown(ip->i_mount) ? 1 : 0);
}

/* a read into user memory, which reaches ->read_iter holding no lock */
static bool
mxfs_read_recheck_may_wait(
	const struct iov_iter	*it)
{
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 0, 0)
	return user_backed_iter(it);
#else
	/* a backported ITER_UBUF reads as not user-backed here, and the read
	 * answers without waiting: the refusal, never a wait under a lock */
	return iter_is_iovec(it);
#endif
}

/*
 * withdraw_read_recheck at a return of ->read_iter.  @saved is the destination
 * as the read received it, @pos0 the file position.  A queued asynchronous
 * direct read answers in its completion; any other error stands, with the
 * buffer zeroed when the mount's reads are no longer current, since a direct
 * read's DMA may have landed in it (and an asynchronous one that completed
 * before the call returned comes back here as its completion's EIO).
 */
static ssize_t
mxfs_read_recheck(
	struct kiocb		*iocb,
	struct iov_iter		*saved,
	loff_t			pos0,
	ssize_t			ret)
{
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));
	size_t			n;
	ssize_t			err = -EIO;
	bool			nowait;

	if (ret <= 0 && ret != -EIO)
		return ret;
	/*
	 * Under dl_auth_deep_suspend an unclosed suspension is waited out, but
	 * only by a read into user memory (read(2) and its kin, io_uring), which
	 * comes here holding no lock.  A splice read reaches ->read_iter with a
	 * kernel iterator (copy_splice_read's pages, or before 6.5 the pipe)
	 * under pipe_lock (splice_file_to_pipe), and kernel_read's callers hold
	 * their own locks (exec, cred_guard_mutex): a wait there would hold
	 * every other user of the lock, uninterruptibly, for as long as the
	 * stall lasts.  Those answer at once, as a read that may not sleep does.
	 */
	/*
	 * Nor does a read that asked not to block (IOCB_NOWAIT: RWF_NOWAIT, and
	 * io_uring's inline first attempt, issued under the ring's uring_lock).
	 * While the suspension may still end in a readmission it answers
	 * -EAGAIN, so io_uring retries from its worker, which holds no lock.
	 */
	nowait = (iocb->ki_flags & IOCB_NOWAIT) != 0;
	if ((mxfs_read_recheck_may_wait(saved) && !nowait) ?
	    mxfs_mount_read_trusted_wait(ip->i_mount, "read-recheck") :
	    mxfs_mount_read_trusted(ip->i_mount))
		return ret;
	if (nowait && mxfs_mount_read_may_resume(ip->i_mount))
		err = -EAGAIN;
	n = ret > 0 ? (size_t)ret : iov_iter_count(saved);
#ifdef MXFS_HAVE_FILEMAP_SPLICE_READ
	/* From 6.5 no read is handed a pipe iterator (splice reads into pages
	 * of its own), so a copy of the iterator the read came in with writes
	 * over exactly what it was given.  Before, a splice's pipe discards
	 * what it was given when the read fails. */
	if (n)
		iov_iter_zero(n, saved);
#endif
	iocb->ki_pos = pos0;
	if (ret > 0)
		mxfs_read_recheck_note(ip,
			(iocb->ki_flags & IOCB_DIRECT) ? "dio" : "buffered", ret);
	return err;
}

/*
 * withdraw_read_recheck for a direct read whose completion comes after the
 * call returned.  The completion may run in the bio's interrupt, so it asks the
 * question that never sleeps, and it cannot reach the caller's buffer.  A
 * synchronous read is answered by xfs_file_read_iter instead, which can.
 */
static int
xfs_dio_read_recheck_end_io(
	struct kiocb		*iocb,
	ssize_t			size,
	int			error,
	unsigned		flags)
{
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));

	if (error || size <= 0 || is_sync_kiocb(iocb))
		return error;
	if (mxfs_mount_read_trusted(ip->i_mount))
		return 0;
	mxfs_read_recheck_note(ip, "dio-async", size);
	return -EIO;
}

static const struct iomap_dio_ops xfs_dio_read_recheck_ops = {
	.end_io		= xfs_dio_read_recheck_end_io,
};

/*
 * THE SHARED-LUN BOUND, direct-read arm (lun_inflight_gate, pal/linux/drbd.c):
 * on a shared LUN a direct read waits at the target behind the same queue as
 * the heartbeat, so the mount's bound holds reads too.  Used only when the
 * mount's bound takes reads (mxfs_pal_ioq_bounds_reads); otherwise the read
 * goes to iomap's own submission as before.  Like the write arm, it submits
 * with submit_bio, which is iomap's own path for a bio that carries no
 * integrity payload or inline-encryption context, and XFS attaches neither.
 */
static void
xfs_dio_read_bound_submit_io(
	const struct iomap_iter	*iter,
	struct bio		*bio,
	loff_t			file_offset)
{
	mxfs_pal_ioq_submit(XFS_I(iter->inode)->i_mount->m_mxfs_ioq, bio,
			    MXFS_IOQ_DATA);
}

static const struct iomap_dio_ops xfs_dio_read_bound_ops = {
	.submit_io	= xfs_dio_read_bound_submit_io,
};

/* the same, answering for its bytes (withdraw_read_recheck) */
static const struct iomap_dio_ops xfs_dio_read_bound_recheck_ops = {
	.submit_io	= xfs_dio_read_bound_submit_io,
	.end_io		= xfs_dio_read_recheck_end_io,
};

/* Bouncing a direct read for a stable-writes mapping needs the kernel's iomap
 * to bounce (IOMAP_DIO_BOUNCE) and iomap_dio_ops to name its ioend bio_set.
 * Where either is missing (6.8, RHEL 9, any kernel before iomap bounced) the
 * read is issued directly, as that kernel's own XFS issues it. */
#if defined(MXFS_HAVE_IOMAP_DIO_BOUNCE) && defined(MXFS_DIO_IOEND_BIOSET)
#define MXFS_DIO_READ_BOUNCE 1
/*
 * Bounce buffering dio reads need a user context to copy back the data.
 * Use an ioend to provide that.
 */
static void
xfs_dio_read_bounce_submit_io(
	const struct iomap_iter	*iter,
	struct bio		*bio,
	loff_t			file_offset)
{
	iomap_init_ioend(iter->inode, bio, file_offset, IOMAP_IOEND_DIRECT);
	bio->bi_end_io = xfs_end_bio;
	submit_bio(bio);
}

static const struct iomap_dio_ops xfs_dio_read_bounce_ops = {
	.submit_io	= xfs_dio_read_bounce_submit_io,
	.bio_set	= &iomap_ioend_bioset,
};

/* the same, answering for its bytes (withdraw_read_recheck) */
static const struct iomap_dio_ops xfs_dio_read_bounce_recheck_ops = {
	.submit_io	= xfs_dio_read_bounce_submit_io,
	.bio_set	= &iomap_ioend_bioset,
	.end_io		= xfs_dio_read_recheck_end_io,
};
#endif

/* the read's IOLOCK flags: shared, with the write intent of this node's POSIX
 * write lock when cplock_wr_ex is on (defined with the cluster POSIX locks) */
unsigned int mxfs_read_iolock(struct inode *inode);

/* iolock: the read's IOLOCK flags, decided once by xfs_file_read_iter before
 * its coherency envelope, which asked the cluster lock in the mode they imply */
STATIC ssize_t
xfs_file_dio_read(
	struct kiocb		*iocb,
	struct iov_iter		*to,
	bool			recheck,
	unsigned int		iolock)
{
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));
	unsigned int		dio_flags = 0;
	const struct iomap_dio_ops *dio_ops = NULL;
	ssize_t			ret;

	trace_xfs_file_direct_read(iocb, to);

	if (!iov_iter_count(to))
		return 0; /* skip atime */

	/*
	 * D-0971: polled direct I/O is refused on a clustered mount.  A
	 * polled completion is driven by the submitter's ring, and a later
	 * submission on that ring parks in the release pipeline's demote-wait
	 * while the pipeline waits for the polled I/O to complete: the ring
	 * cannot poll, the I/O never completes, the release never happens.
	 * Nothing here polls on the pipeline's behalf, so the mode is not
	 * supported rather than half-supported.
	 */
	if ((iocb->ki_flags & IOCB_HIPRI) && ip->i_mount->m_mxfs_dlm) {
		extern atomic_t mxfs_dio_hipri_refused;

		atomic_inc(&mxfs_dio_hipri_refused);
		pr_warn_ratelimited("mxfs: P971-DIO-HIPRI-REFUSED ino=%llu op=read comm=%s -- polled direct I/O is not supported on a clustered mount\n",
			(unsigned long long)ip->i_ino, current->comm);
		return -EOPNOTSUPP;
	}

	file_accessed(iocb->ki_filp);

	ret = xfs_ilock_iocb_read(iocb, iolock);
	if (ret)
		return ret;
	/* 0.89.0 (D-0977): re-check under the I/O lock — the acquire the lock
	 * ride just ran may have found the platter naming another incarnation
	 * and poisoned this shell; the entry gate ran before that.  The gate's
	 * own verdict is returned (see xfs_file_read_iter). */
	ret = mxfs_inode_incarn_estale(ip);
	if (ret) {
		xfs_iunlock(ip, iolock);
		mxfs_open_estale_note(iocb->ki_filp, ret, "dio-read");
		return ret;
	}
	/* withdraw_read_recheck: an asynchronous read answers in its completion */
	if (recheck)
		dio_ops = &xfs_dio_read_recheck_ops;
	if (mxfs_pal_ioq_bounds_reads(ip->i_mount->m_mxfs_ioq))
		dio_ops = recheck ? &xfs_dio_read_bound_recheck_ops :
				    &xfs_dio_read_bound_ops;
#ifdef MXFS_DIO_READ_BOUNCE
	if (mapping_stable_writes(iocb->ki_filp->f_mapping)) {
		dio_ops = recheck ? &xfs_dio_read_bounce_recheck_ops :
				    &xfs_dio_read_bounce_ops;
		dio_flags |= IOMAP_DIO_BOUNCE;
	}
#endif
	ret = mxfs_iomap_dio_rw(iocb, to, &xfs_read_iomap_ops, dio_ops, dio_flags,
			NULL, 0);
	xfs_iunlock(ip, iolock);

	return ret;
}

static noinline ssize_t
xfs_file_dax_read(
	struct kiocb		*iocb,
	struct iov_iter		*to)
{
	struct xfs_inode	*ip = XFS_I(iocb->ki_filp->f_mapping->host);
	ssize_t			ret = 0;

	trace_xfs_file_dax_read(iocb, to);

	if (!iov_iter_count(to))
		return 0; /* skip atime */

	ret = xfs_ilock_iocb_read(iocb, XFS_IOLOCK_SHARED);
	if (ret)
		return ret;
	ret = dax_iomap_rw(iocb, to, &xfs_read_iomap_ops);
	xfs_iunlock(ip, XFS_IOLOCK_SHARED);

	file_accessed(iocb->ki_filp);
	return ret;
}

/* iolock: as xfs_file_dio_read's */
STATIC ssize_t
xfs_file_buffered_read(
	struct kiocb		*iocb,
	struct iov_iter		*to,
	unsigned int		iolock)
{
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));
	ssize_t			ret;

	trace_xfs_file_buffered_read(iocb, to);

	ret = xfs_ilock_iocb_read(iocb, iolock);
	if (ret)
		return ret;
	/* 0.89.0 (D-0977): see xfs_file_dio_read — the gate at entry ran
	 * before the coherency envelope's acquire, which is where a freed or
	 * reused incarnation is discovered and the shell poisoned; a read that
	 * went on would copy the successor file's blocks to the caller.  The
	 * gate's own verdict is returned (see xfs_file_read_iter). */
	ret = mxfs_inode_incarn_estale(ip);
	if (ret) {
		xfs_iunlock(ip, iolock);
		mxfs_open_estale_note(iocb->ki_filp, ret, "buffered-read");
		return ret;
	}
	/*
	 * NOTE: SIXTH and final VFS-layer trigger attempt — a di_size==0
	 * gated DIRECT mxfs_dlm_reload_inode from the read path (build 8DA09749) —
	 * also REVERTED: it WEDGED a node (reload's down_write(i_lock) deadlocks
	 * under concurrent readers holding i_lock read).  Conclusive: NO VFS-layer
	 * per-access reload/acquire works for the di_size/content residual
	 * (getattr/iomap/open/per-read/di0-CAW/di0-direct all net-negative).  The
	 * stale grant-less-inode refresh MUST be EVENT-DRIVEN at the DLM layer.
	 */
	ret = generic_file_read_iter(iocb, to);
	xfs_iunlock(ip, iolock);

	return ret;
}

STATIC ssize_t
xfs_file_read_iter(
	struct kiocb		*iocb,
	struct iov_iter		*to)
{
	struct inode		*inode = file_inode(iocb->ki_filp);
	struct xfs_mount	*mp = XFS_I(inode)->i_mount;
	ssize_t			ret = 0;
	/* withdraw_read_recheck, read once for the whole read */
	bool			recheck = READ_ONCE(mxfs_withdraw_read_recheck) &&
					  READ_ONCE(mp->m_mxfs_clustered);
	struct iov_iter		saved;
	loff_t			pos0;
	unsigned int		iolock;

	XFS_STATS_INC(mp, xs_read_calls);

	if (xfs_is_shutdown(mp))
		return -EIO;

	/* poisoned dead incarnation — its bmap's blocks belong to
	 * another live file now (D-INCARN-STALE-SHELL-UNGATED-FILE-READS-512).
	 * 0.90.14 (D-FILE-OP-GATES-ANSWER-ESTALE-FOR-THE-FAIL-FAST-EIO-VERDICT):
	 * the gate's own verdict is returned — -ESTALE for a poisoned shell,
	 * -EIO for a grant held or mastered by a dead node in blocked or
	 * refused recovery and for a quarantined victim domain.  A hard-coded
	 * -ESTALE here answered the fail-fast EIO verdicts with "stale file
	 * handle": measured 4/tcp (laps s7a_realignA/B), 13 and 17 of 40 reads
	 * through held descriptors, each an inode the dead node mastered
	 * (P-RBLK-COVERS-DEAD-MASTER).  Every gate in this file does the same. */
	ret = mxfs_inode_incarn_estale(XFS_I(inode));
	if (ret) {
		mxfs_open_estale_note(iocb->ki_filp, ret, "read-iter");
		return ret;
	}

	/*
	 * STICKY-PR coherency envelope (see coherency-sticky-pr-fix.md):
	 * acquire the inode DLM PR grant BEFORE any VFS lock so a grant-less/stale
	 * cached regular-file inode is revalidated (reload + page-drop) and
	 * registered as a grant holder (so a future writer's EX BASTs us).  Sticky:
	 * repeat reads hit the cached-PR fast path with no CAW.  No-op single-node /
	 * non-regular.  Gating + the actual work live in the helper.
	 *
	 * The read's IOLOCK flags are decided here, once, before the envelope:
	 * a read carrying this node's POSIX write intent (cplock_wr_ex) asks
	 * EX in the envelope as its I/O lock does, so the hand-off that grants
	 * the envelope also covers the I/O lock and the write that follows.
	 */
	iolock = IS_DAX(inode) ? XFS_IOLOCK_SHARED : mxfs_read_iolock(inode);
	{
		extern int mxfs_read_coherency_envelope(struct xfs_inode *, uint8_t);
		/* 0.84.2: the envelope's acquire was abandoned (unacknowledged
		 * past the budget, or this task was killed) — fail the read. */
		ret = mxfs_read_coherency_envelope(XFS_I(inode),
				(iolock & XFS_IOLOCK_MXFS_WRINT) ?
				MXFS_LOCK_EX : MXFS_LOCK_PR);
		if (ret)
			return ret;
	}

	/* r7_census class 1: a cached-install file whose first read starts at
	 * or past its in-core size maps nothing, so xfs_read_iomap_begin never
	 * sees it; follow it here, after the envelope's reload (count-only) */
	if (unlikely(READ_ONCE(mxfs_r7_census)) &&
	    unlikely(READ_ONCE(XFS_I(inode)->i_flags) & MXFS_IF_R7_CINST) &&
	    iocb->ki_pos >= i_size_read(inode))
		mxfs_r7_cinst_firstmap(XFS_I(inode), true);

	/* the destination and position as the read found them, for a refusal
	 * of what it returns (mxfs_read_recheck) */
	saved = *to;
	pos0 = iocb->ki_pos;
	if (IS_DAX(inode))
		ret = xfs_file_dax_read(iocb, to);
	else if (iocb->ki_flags & IOCB_DIRECT)
		ret = xfs_file_dio_read(iocb, to, recheck, iolock);
	else
		ret = xfs_file_buffered_read(iocb, to, iolock);
	if (recheck)
		ret = mxfs_read_recheck(iocb, &saved, pos0, ret);

	if (ret > 0)
		XFS_STATS_ADD(mp, xs_read_bytes, ret);
	return ret;
}

/*
 * Which way each splice read went, so an A/B of the two can be read from what
 * ran rather than from the switches: through the wrapper's own I/O lock
 * (xfs_file_splice_read below; before 6.5 the generic read it calls takes the
 * lock again), or through ->read_iter alone (withdraw_read_recheck on a
 * clustered mount, or splice_read_iolock_once).  lapq_spl1's control arm never
 * took the wrapper: withdraw_read_recheck, 1 by default on its build, sent
 * every splice of its clustered mount through ->read_iter first.
 */
static atomic_t mxfs_splice_wrapper_lock_n = ATOMIC_INIT(0);
module_param_named(splice_wrapper_lock_n, mxfs_splice_wrapper_lock_n.counter,
		   int, 0444);
MODULE_PARM_DESC(splice_wrapper_lock_n,
	"splice reads that took the splice wrapper's own I/O lock (before 6.5 the generic read they call takes it again)");
static atomic_t mxfs_splice_read_iter_n = ATOMIC_INIT(0);
module_param_named(splice_read_iter_n, mxfs_splice_read_iter_n.counter, int,
		   0444);
MODULE_PARM_DESC(splice_read_iter_n,
	"splice reads that went through ->read_iter alone (withdraw_read_recheck on a clustered mount, or splice_read_iolock_once)");

/*
 * withdraw_read_recheck's splice: read through ->read_iter into pages of the
 * splice's own, so the read answers for its bytes before any reaches the pipe
 * (see mxfs_withdraw_read_recheck).  ->read_iter takes the gates and the locks
 * itself.
 */
static ssize_t
mxfs_splice_read_through_read_iter(
	struct file		*in,
	loff_t			*ppos,
	struct pipe_inode_info	*pipe,
	size_t			len,
	unsigned int		flags)
{
	atomic_inc(&mxfs_splice_read_iter_n);
#ifdef MXFS_HAVE_FILEMAP_SPLICE_READ
	/* copy_splice_read came in the 6.5 series that added
	 * filemap_splice_read and retired the pipe iterator */
	return copy_splice_read(in, ppos, pipe, len, flags);
#else
	/* before it, the generic splice read is itself a ->read_iter into the
	 * pipe, and discards what it emitted when the read fails */
	return generic_file_splice_read(in, ppos, pipe, len, flags);
#endif
}

/*
 * BEFORE 6.5 THE GENERIC SPLICE READ IS ITSELF A ->read_iter
 * (D-PRE65-SPLICE-READ-TAKES-THE-IOLOCK-AGAIN-INSIDE-THE-GENERIC-READ-IT-CALLS).
 * A kernel without filemap_splice_read (Debian 12's 6.1; RHEL 9 unless it
 * carries the 6.5 splice series) gets generic_file_splice_read in its place
 * (xfs/xfs_platform.h), which builds a pipe iterator and calls ->read_iter, and
 * xfs_file_read_iter takes the gates, the coherency envelope and IOLOCK_SHARED
 * itself.  Taking IOLOCK_SHARED below first makes that a second shared
 * acquisition of the same i_rwsem by one task: a writer that queues between
 * the two makes the second wait behind it (a reader that already holds the
 * lock is not let past a queued writer) while the writer waits for the first,
 * and both hang for good.  Upstream XFS on those kernels has no wrapper; its
 * .splice_read is generic_file_splice_read, which takes the lock once, inside
 * ->read_iter.  splice_read_iolock_once=1, the default, does the same here.
 * Measured on Debian 12 (6.1.0-53, no filemap_splice_read; lapq_spl2,
 * 2026-11-07, withdraw_read_recheck=0 so the wrapper's path was reached):
 * at 0 every lap (4 of 4) hung a splicer and a writer within a minute, the
 * splicers in xfs_ilock under two read frames; at 1 every lap (3 of 3) ran
 * 120 s clean, 6.3-8.7 million splices through ->read_iter.  0 keeps the
 * wrapper's own lock: the control, test only.  A kernel with
 * filemap_splice_read never reads it.
 */
static int mxfs_splice_read_iolock_once = 1;
module_param_named(splice_read_iolock_once, mxfs_splice_read_iolock_once, int, 0644);
MODULE_PARM_DESC(splice_read_iolock_once,
	"kernels before 6.5 only: splice reads through ->read_iter alone, taking the inode's I/O lock once as upstream XFS does there (1, the default), instead of also taking it in the splice wrapper (0, the control, test only); a kernel with filemap_splice_read ignores it");

STATIC ssize_t
xfs_file_splice_read(
	struct file		*in,
	loff_t			*ppos,
	struct pipe_inode_info	*pipe,
	size_t			len,
	unsigned int		flags)
{
	struct inode		*inode = file_inode(in);
	struct xfs_inode	*ip = XFS_I(inode);
	struct xfs_mount	*mp = ip->i_mount;
	ssize_t			ret = 0;

	/* withdraw_read_recheck: ->read_iter counts the call */
	if (READ_ONCE(mxfs_withdraw_read_recheck) && READ_ONCE(mp->m_mxfs_clustered))
		return mxfs_splice_read_through_read_iter(in, ppos, pipe, len,
							  flags);
#ifndef MXFS_HAVE_FILEMAP_SPLICE_READ
	/* the generic splice read takes the gates and the I/O lock itself */
	if (READ_ONCE(mxfs_splice_read_iolock_once))
		return mxfs_splice_read_through_read_iter(in, ppos, pipe, len,
							  flags);
#endif

	XFS_STATS_INC(mp, xs_read_calls);

	if (xfs_is_shutdown(mp))
		return -EIO;

	/* see xfs_file_read_iter: the gate's own verdict is returned */
	ret = mxfs_inode_incarn_estale(ip);
	if (ret)
		return ret;

	trace_xfs_file_splice_read(ip, *ppos, len);

	/* 0.84.2: a read path; the acquire may be abandoned (see
	 * xfs_ilock_iocb_read) and the splice then fails with nothing held. */
	if (mp->m_mxfs_dlm) {
		extern int mxfs_ilock_fallible(struct xfs_inode *, uint);

		ret = mxfs_ilock_fallible(ip, XFS_IOLOCK_SHARED);
		if (ret)
			return ret;
	} else {
		xfs_ilock(ip, XFS_IOLOCK_SHARED);
	}
	atomic_inc(&mxfs_splice_wrapper_lock_n);
	/* 0.89.0 (D-0977): re-check under the lock (see xfs_file_dio_read) */
	ret = mxfs_inode_incarn_estale(ip);
	if (ret) {
		xfs_iunlock(ip, XFS_IOLOCK_SHARED);
		return ret;
	}
	ret = filemap_splice_read(in, ppos, pipe, len, flags);
	xfs_iunlock(ip, XFS_IOLOCK_SHARED);
	if (ret > 0)
		XFS_STATS_ADD(mp, xs_read_bytes, ret);
	return ret;
}

/*
 * Take care of zeroing post-EOF blocks when they might exist.
 *
 * Returns 0 if successfully, a negative error for a failure, or 1 if this
 * function dropped the iolock and reacquired it exclusively and the caller
 * needs to restart the write sanity checks.
 */
static ssize_t
xfs_file_write_zero_eof(
	struct kiocb		*iocb,
	struct iov_iter		*from,
	unsigned int		*iolock,
	size_t			count,
	bool			*drained_dio,
	struct xfs_zone_alloc_ctx *ac)
{
	struct xfs_inode	*ip = XFS_I(iocb->ki_filp->f_mapping->host);
	loff_t			isize;
	int			error;

	/*
	 * We need to serialise against EOF updates that occur in IO completions
	 * here. We want to make sure that nobody is changing the size while
	 * we do this check until we have placed an IO barrier (i.e. hold
	 * XFS_IOLOCK_EXCL) that prevents new IO from being dispatched.  The
	 * spinlock effectively forms a memory barrier once we have
	 * XFS_IOLOCK_EXCL so we are guaranteed to see the latest EOF value and
	 * hence be able to correctly determine if we need to run zeroing.
	 */
	spin_lock(&ip->i_flags_lock);
	isize = i_size_read(VFS_I(ip));
	if (iocb->ki_pos <= isize) {
		spin_unlock(&ip->i_flags_lock);
		return 0;
	}
	spin_unlock(&ip->i_flags_lock);

	if (iocb->ki_flags & IOCB_NOWAIT)
		return -EAGAIN;

	if (!*drained_dio) {
		/*
		 * If zeroing is needed and we are currently holding the iolock
		 * shared, we need to update it to exclusive which implies
		 * having to redo all checks before.
		 */
		if (*iolock == XFS_IOLOCK_SHARED) {
			xfs_iunlock(ip, *iolock);
			*iolock = XFS_IOLOCK_EXCL;
			/* 0.84.10: nothing zeroed yet — this re-take may be
			 * refused, and the caller then unlocks nothing */
			error = xfs_ilock_iocb_write(iocb, *iolock, "zero-eof-excl");
			if (error) {
				*iolock = 0;
				return error;
			}
			iov_iter_reexpand(from, count);
		}

		/*
		 * We now have an IO submission barrier in place, but AIO can do
		 * EOF updates during IO completion and hence we now need to
		 * wait for all of them to drain.  Non-AIO DIO will have drained
		 * before we are given the XFS_IOLOCK_EXCL, and so for most
		 * cases this wait is a no-op.
		 */
		inode_dio_wait(VFS_I(ip));
		*drained_dio = true;
		return 1;
	}

	trace_xfs_zero_eof(ip, isize, iocb->ki_pos - isize);

	xfs_ilock(ip, XFS_MMAPLOCK_EXCL);
	error = xfs_zero_range(ip, isize, iocb->ki_pos - isize, ac, NULL);
	xfs_iunlock(ip, XFS_MMAPLOCK_EXCL);

	return error;
}

/*
 * Common pre-write limit and setup checks.
 *
 * Called with the iolock held either shared and exclusive according to
 * @iolock, and returns with it held.  Might upgrade the iolock to exclusive
 * if called for a direct write beyond i_size.
 */
STATIC ssize_t
xfs_file_write_checks(
	struct kiocb		*iocb,
	struct iov_iter		*from,
	unsigned int		*iolock,
	struct xfs_zone_alloc_ctx *ac)
{
	struct inode		*inode = iocb->ki_filp->f_mapping->host;
	size_t			count = iov_iter_count(from);
	bool			drained_dio = false;
	ssize_t			error;

	/* 0.89.0 (D-0977): the write's entry gate ran before the I/O lock
	 * ride; the acquire it ran may have found the platter naming another
	 * incarnation and poisoned this shell.  A write that went on would
	 * dirty pages against a bmap whose blocks belong to the successor. */
	error = mxfs_inode_incarn_estale(XFS_I(inode));
	if (error)
		return error;

restart:
	error = generic_write_checks(iocb, from);
	if (error <= 0)
		return error;

	if (iocb->ki_flags & IOCB_NOWAIT) {
		error = break_layout(inode, false);
		if (error == -EWOULDBLOCK)
			error = -EAGAIN;
	} else {
		error = xfs_break_layouts(inode, iolock, BREAK_WRITE);
	}

	if (error)
		return error;

	/*
	 * For changing security info in file_remove_privs() we need i_rwsem
	 * exclusively.
	 *
	 * D-0970: on a clustered mount the timestamp update at the end of these
	 * checks takes ILOCK_EXCL, a cluster EX, and a shared ride here is a
	 * counted PR on the same inode held by this same task.  Two nodes each
	 * doing that — both direct writers of one file — hold PR and ask EX;
	 * the master denies the conversion (-EDEADLK), the self-demote cannot
	 * release a PR its own requester holds, and after 65 retry laps the
	 * node shuts down (measured: both nodes, plain O_DIRECT dd, ~70 s).
	 * So a shared ride never reaches the timestamp update on a clustered
	 * mount: retake it exclusive first, so the update's EX nests on the
	 * EX the ride holds.  The aligned and atomic writers demote back to
	 * shared for the transfer itself (holder accounting moves EX->PR).
	 */
	if (*iolock == XFS_IOLOCK_SHARED &&
	    (!IS_NOSEC(inode) || XFS_I(inode)->i_mount->m_mxfs_dlm)) {
		extern atomic_t	mxfs_write_checks_excl;
		bool		nosec = !IS_NOSEC(inode);

		xfs_iunlock(XFS_I(inode), *iolock);
		*iolock = XFS_IOLOCK_EXCL;
		error = xfs_ilock_iocb_write(iocb, *iolock,
				nosec ? "nosec-excl" : "timestamp-excl");
		if (error) {
			*iolock = 0;
			return error;
		}
		if (!nosec)
			atomic_inc(&mxfs_write_checks_excl);
		goto restart;
	}

	/*
	 * If the offset is beyond the size of the file, we need to zero all
	 * blocks that fall between the existing EOF and the start of this
	 * write.
	 *
	 * We can do an unlocked check for i_size here safely as I/O completion
	 * can only extend EOF.  Truncate is locked out at this point, so the
	 * EOF can not move backwards, only forwards. Hence we only need to take
	 * the slow path when we are at or beyond the current EOF.
	 */
	if (iocb->ki_pos > i_size_read(inode)) {
		error = xfs_file_write_zero_eof(iocb, from, iolock, count,
				&drained_dio, ac);
		if (error == 1)
			goto restart;
		if (error)
			return error;
	}

	/*
	 * 0.84.14 (D-0958): the mtime/ctime update is the FIRST request a
	 * direct write sends when its data grant is a cached PR — the shared
	 * ride above fast-paths, and xfs_vn_update_time then takes ILOCK_EXCL,
	 * a cluster EX, inside a transaction that is reserved and clean with
	 * nothing joined.  Measured s596d: that acquire, not the exclusive
	 * retry, is what a discarded request meets.  Register the inode for
	 * the duration of the update so that acquire is fallible; a refusal
	 * cancels the clean reservation inside xfs_vn_update_time and fails
	 * the write here with nothing written (stage=timestamp).  IOCB_NOWAIT
	 * never enters the wait and keeps the plain call.
	 */
	if (XFS_I(inode)->i_mount->m_mxfs_dlm &&
	    !(iocb->ki_flags & IOCB_NOWAIT))
		return mxfs_kiocb_modified_fallible(iocb);
	return kiocb_modified(iocb);
}

static ssize_t
xfs_zoned_write_space_reserve(
	struct xfs_mount		*mp,
	struct kiocb			*iocb,
	struct iov_iter			*from,
	unsigned int			flags,
	struct xfs_zone_alloc_ctx	*ac)
{
	loff_t				count = iov_iter_count(from);
	int				error;

	if (iocb->ki_flags & IOCB_NOWAIT)
		flags |= XFS_ZR_NOWAIT;

	/*
	 * Check the rlimit and LFS boundary first so that we don't over-reserve
	 * by possibly a lot.
	 *
	 * The generic write path will redo this check later, and it might have
	 * changed by then.  If it got expanded we'll stick to our earlier
	 * smaller limit, and if it is decreased the new smaller limit will be
	 * used and our extra space reservation will be returned after finishing
	 * the write.
	 */
	error = generic_write_check_limits(iocb->ki_filp, iocb->ki_pos, &count);
	if (error)
		return error;

	/*
	 * Sloppily round up count to file system blocks.
	 *
	 * This will often reserve an extra block, but that avoids having to look
	 * at the start offset, which isn't stable for O_APPEND until taking the
	 * iolock.  Also we need to reserve a block each for zeroing the old
	 * EOF block and the new start block if they are unaligned.
	 *
	 * Any remaining block will be returned after the write.
	 */
	return xfs_zoned_space_reserve(mp, XFS_B_TO_FSB(mp, count) + 1 + 2,
			flags, ac);
}

static int
xfs_dio_write_end_io_body(
	struct kiocb		*iocb,
	ssize_t			size,
	int			error,
	unsigned		flags)
{
	struct inode		*inode = file_inode(iocb->ki_filp);
	struct xfs_inode	*ip = XFS_I(inode);
	loff_t			offset = iocb->ki_pos;
	unsigned int		nofs_flag;

	ASSERT(!xfs_is_zoned_inode(ip) ||
	       !(flags & (IOMAP_DIO_UNWRITTEN | IOMAP_DIO_COW)));

	trace_xfs_end_io_direct_write(ip, offset, size);

	if (xfs_is_shutdown(ip->i_mount))
		return -EIO;

	if (error)
		return error;
	if (!size)
		return 0;

	/*
	 * Capture amount written on completion as we can't reliably account
	 * for it on submission.
	 */
	XFS_STATS_ADD(ip->i_mount, xs_write_bytes, size);

	/*
	 * We can allocate memory here while doing writeback on behalf of
	 * memory reclaim.  To avoid memory allocation deadlocks set the
	 * task-wide nofs context for the following operations.
	 */
	nofs_flag = memalloc_nofs_save();

	if (flags & IOMAP_DIO_COW) {
		if (iocb->ki_flags & IOCB_ATOMIC)
			error = xfs_reflink_end_atomic_cow(ip, offset, size);
		else
			error = xfs_reflink_end_cow(ip, offset, size);
		if (error)
			goto out;
	}

	/*
	 * Unwritten conversion updates the in-core isize after extent
	 * conversion but before updating the on-disk size. Updating isize any
	 * earlier allows a racing dio read to find unwritten extents before
	 * they are converted.
	 */
	if (flags & IOMAP_DIO_UNWRITTEN) {
		error = xfs_iomap_write_unwritten(ip, offset, size, true);
		goto out;
	}

	/*
	 * We need to update the in-core inode size here so that we don't end up
	 * with the on-disk inode size being outside the in-core inode size. We
	 * have no other method of updating EOF for AIO, so always do it here
	 * if necessary.
	 *
	 * We need to lock the test/set EOF update as we can be racing with
	 * other IO completions here to update the EOF. Failing to serialise
	 * here can result in EOF moving backwards and Bad Things Happen when
	 * that occurs.
	 *
	 * As IO completion only ever extends EOF, we can do an unlocked check
	 * here to avoid taking the spinlock. If we land within the current EOF,
	 * then we do not need to do an extending update at all, and we don't
	 * need to take the lock to check this. If we race with an update moving
	 * EOF, then we'll either still be beyond EOF and need to take the lock,
	 * or we'll be within EOF and we don't need to take it at all.
	 */
	if (offset + size <= i_size_read(inode))
		goto out;

	spin_lock(&ip->i_flags_lock);
	if (offset + size > i_size_read(inode)) {
		i_size_write(inode, offset + size);
		spin_unlock(&ip->i_flags_lock);
		error = xfs_setfilesize(ip, offset, size);
	} else {
		spin_unlock(&ip->i_flags_lock);
	}

out:
	memalloc_nofs_restore(nofs_flag);
	return error;
}

/*
 * D-0971: the completion of an asynchronous direct write runs after its
 * IOLOCK ride is gone, and its unwritten conversion and size update take
 * ILOCK_EXCL.  While this inode's release pipeline waits for the inode's
 * direct I/O to drain (its BAST state parks ordinary lock requests), this
 * task must be recognised as that inode's completion so the DLM admits it
 * as a nested holder under the still-granted mirror.  Bracket the whole
 * completion, every return path included.
 */
static int
xfs_dio_write_end_io(
	struct kiocb		*iocb,
	ssize_t			size,
	int			error,
	unsigned		flags)
{
	struct xfs_diotask	dt;
	int			ret;

	xfs_diotask_enter(&dt, XFS_I(file_inode(iocb->ki_filp)));
	ret = xfs_dio_write_end_io_body(iocb, size, error, flags);
	xfs_diotask_exit(&dt);
	return ret;
}

/*
 * THE DRBD WRITE BOUND, direct-write arm (pal/linux/mxfs_ioq.h).  iomap
 * submits a direct bio with submit_bio when it carries no inline-encryption
 * context, and XFS never attaches one, so the only change here is the wait:
 * on a mount with no bound — any device that is not a DRBD attachment — the
 * bio goes straight to submit_bio.
 */
static void
xfs_dio_write_submit_io(
	const struct iomap_iter	*iter,
	struct bio		*bio,
	loff_t			file_offset)
{
	/* a direct write that may still have a copy in flight on a failed
	 * multipath path is not complete until that copy can no longer execute
	 * (mp_abandoned_fence, pal/linux/kern.c) */
	mxfs_pal_mp_wrap_bio(bio);
	mxfs_pal_ioq_submit(XFS_I(iter->inode)->i_mount->m_mxfs_ioq, bio,
			    MXFS_IOQ_DATA);
}

static const struct iomap_dio_ops xfs_dio_write_ops = {
	.end_io		= xfs_dio_write_end_io,
	.submit_io	= xfs_dio_write_submit_io,
};

static void
xfs_dio_zoned_submit_io(
	const struct iomap_iter	*iter,
	struct bio		*bio,
	loff_t			file_offset)
{
	struct xfs_mount	*mp = XFS_I(iter->inode)->i_mount;
	struct xfs_zone_alloc_ctx *ac = mxfs_iomap_iter_private(iter);
	xfs_filblks_t		count_fsb;
	struct iomap_ioend	*ioend;

	/* The authority gate, on the one direct-write path that does own its
	 * bio submission.  Same refusal, same error completion as the
	 * over-reservation arm below. */
	if (!mxfs_mount_write_admitted(mp, "dio-zoned")) {
		pr_err_ratelimited("mxfs: P290-AUTH-REFUSED-DIO ino=%llu zoned off=%lld -- this node's authority over the shared LUN has expired; the direct write is REFUSED\n",
			(unsigned long long)XFS_I(iter->inode)->i_ino,
			(long long)file_offset);
		bio_io_error(bio);
		return;
	}

	count_fsb = XFS_B_TO_FSB(mp, bio->bi_iter.bi_size);
	if (count_fsb > ac->reserved_blocks) {
		xfs_err(mp,
"allocation (%lld) larger than reservation (%lld).",
			count_fsb, ac->reserved_blocks);
		xfs_force_shutdown(mp, SHUTDOWN_CORRUPT_INCORE);
		bio_io_error(bio);
		return;
	}
	ac->reserved_blocks -= count_fsb;

	bio->bi_end_io = xfs_end_bio;
	ioend = iomap_init_ioend(iter->inode, bio, file_offset,
			IOMAP_IOEND_DIRECT);
	xfs_zone_alloc_and_submit(ioend, &ac->open_zone);
}

/* Without iomap's ioend bio_set (6.8, RHEL 9) a zoned filesystem is refused
 * at mount (xfs_super.c), so these ops are never installed there. */
static const struct iomap_dio_ops xfs_dio_zoned_write_ops = {
#ifdef MXFS_DIO_IOEND_BIOSET
	.bio_set	= &iomap_ioend_bioset,
#endif
	.submit_io	= xfs_dio_zoned_submit_io,
	.end_io		= xfs_dio_write_end_io,
};

/*
 * Handle block aligned direct I/O writes.
 */
static noinline ssize_t
xfs_file_dio_write_aligned(
	struct xfs_inode	*ip,
	struct kiocb		*iocb,
	struct iov_iter		*from,
	const struct iomap_ops	*ops,
	const struct iomap_dio_ops *dops,
	struct xfs_zone_alloc_ctx *ac)
{
	unsigned int		iolock = XFS_IOLOCK_SHARED;
	unsigned int		dio_flags = 0;
	ssize_t			ret;

	/*
	 * For always COW inodes, each bio must be aligned to the file system
	 * block size and not just the device sector size because we need to
	 * allocate a block-aligned amount of space for each write.
	 */
	if (xfs_is_always_cow_inode(ip))
		dio_flags |= IOMAP_DIO_FSBLOCK_ALIGNED;

	/* 0.84.15: this passed the boolean `true` where the stage NAME goes,
	 * so an aligned direct write's refusal line printed stage=(efault);
	 * the ride itself was fallible (any non-NULL stage is) all along. */
	ret = xfs_ilock_iocb_for_write(iocb, &iolock, "first");
	if (ret)
		return ret;
	ret = xfs_file_write_checks(iocb, from, &iolock, ac);
	if (ret)
		goto out_unlock;

	/*
	 * We don't need to hold the IOLOCK exclusively across the IO, so demote
	 * the iolock back to shared if we had to take the exclusive lock in
	 * xfs_file_write_checks() for other reasons.
	 */
	if (iolock == XFS_IOLOCK_EXCL) {
		xfs_ilock_demote(ip, XFS_IOLOCK_EXCL);
		iolock = XFS_IOLOCK_SHARED;
	}
	if (mapping_stable_writes(iocb->ki_filp->f_mapping))
		dio_flags |= IOMAP_DIO_BOUNCE;
	trace_xfs_file_direct_write(iocb, from);
	ret = mxfs_iomap_dio_rw(iocb, from, ops, dops, dio_flags, ac, 0);
out_unlock:
	/* 0.84.10: a refused relock inside write_checks leaves iolock 0 */
	if (iolock)
		xfs_iunlock(ip, iolock);
	return ret;
}

/*
 * Handle block aligned direct I/O writes to zoned devices.
 */
static noinline ssize_t
xfs_file_dio_write_zoned(
	struct xfs_inode	*ip,
	struct kiocb		*iocb,
	struct iov_iter		*from)
{
	struct xfs_zone_alloc_ctx ac = { };
	ssize_t			ret;

	ret = xfs_zoned_write_space_reserve(ip->i_mount, iocb, from, 0, &ac);
	if (ret < 0)
		return ret;
	ret = xfs_file_dio_write_aligned(ip, iocb, from,
			&xfs_zoned_direct_write_iomap_ops,
			&xfs_dio_zoned_write_ops, &ac);
	xfs_zoned_space_unreserve(ip->i_mount, &ac);
	return ret;
}

/*
 * Handle block atomic writes
 *
 * Two methods of atomic writes are supported:
 * - REQ_ATOMIC-based, which would typically use some form of HW offload in the
 *   disk
 * - COW-based, which uses a COW fork as a staging extent for data updates
 *   before atomically updating extent mappings for the range being written
 *
 */
static noinline ssize_t
xfs_file_dio_write_atomic(
	struct xfs_inode	*ip,
	struct kiocb		*iocb,
	struct iov_iter		*from)
{
	unsigned int		iolock = XFS_IOLOCK_SHARED;
	ssize_t			ret, ocount = iov_iter_count(from);
	unsigned int		dio_flags = 0;
	bool			first_ride = true;
	const struct iomap_ops	*dops;

	/*
	 * HW offload should be faster, so try that first if it is already
	 * known that the write length is not too large.
	 */
	if (ocount > xfs_inode_buftarg(ip)->bt_awu_max)
		dops = &xfs_atomic_write_cow_iomap_ops;
	else
		dops = &xfs_direct_write_iomap_ops;

retry:
	/*
	 * 0.84.13 (D-0958): the COW retry's ride is fallible as well.  The
	 * -ENOPROTOOPT that sends us here is answered by the FIRST mapping of
	 * the request — an atomic write is a single extent or it is not
	 * possible at all — so the attempt behind this re-acquire built no
	 * bio and moved no bytes; a refusal here reports -EIO for a write
	 * that landed nothing, exactly as the first ride does.
	 */
	ret = xfs_ilock_iocb_for_write(iocb, &iolock,
				       first_ride ? "first" : "atomic-cow-retry");
	first_ride = false;
	if (ret)
		return ret;

	ret = xfs_file_write_checks(iocb, from, &iolock, NULL);
	if (ret)
		goto out_unlock;

	/* Demote similar to xfs_file_dio_write_aligned() */
	if (iolock == XFS_IOLOCK_EXCL) {
		xfs_ilock_demote(ip, XFS_IOLOCK_EXCL);
		iolock = XFS_IOLOCK_SHARED;
	}

	trace_xfs_file_direct_write(iocb, from);
	if (mapping_stable_writes(iocb->ki_filp->f_mapping))
		dio_flags |= IOMAP_DIO_BOUNCE;
	ret = mxfs_iomap_dio_rw(iocb, from, dops, &xfs_dio_write_ops, dio_flags,
			NULL, 0);

	/*
	 * The retry mechanism is based on the ->iomap_begin method returning
	 * -ENOPROTOOPT, which would be when the REQ_ATOMIC-based write is not
	 * possible. The REQ_ATOMIC-based method typically not be possible if
	 * the write spans multiple extents or the disk blocks are misaligned.
	 */
	if (ret == -ENOPROTOOPT && dops == &xfs_direct_write_iomap_ops) {
		xfs_iunlock(ip, iolock);
		dops = &xfs_atomic_write_cow_iomap_ops;
		goto retry;
	}

out_unlock:
	if (iolock)
		xfs_iunlock(ip, iolock);
	return ret;
}

/*
 * Handle block unaligned direct I/O writes
 *
 * In most cases direct I/O writes will be done holding IOLOCK_SHARED, allowing
 * them to be done in parallel with reads and other direct I/O writes.  However,
 * if the I/O is not aligned to filesystem blocks, the direct I/O layer may need
 * to do sub-block zeroing and that requires serialisation against other direct
 * I/O to the same block.  In this case we need to serialise the submission of
 * the unaligned I/O so that we don't get racing block zeroing in the dio layer.
 * In the case where sub-block zeroing is not required, we can do concurrent
 * sub-block dios to the same block successfully.
 *
 * Optimistically submit the I/O using the shared lock first, but use the
 * IOMAP_DIO_OVERWRITE_ONLY flag to tell the lower layers to return -EAGAIN
 * if block allocation or partial block zeroing would be required.  In that case
 * we try again with the exclusive lock.
 */
static noinline ssize_t
xfs_file_dio_write_unaligned(
	struct xfs_inode	*ip,
	struct kiocb		*iocb,
	struct iov_iter		*from)
{
	size_t			isize = i_size_read(VFS_I(ip));
	size_t			count = iov_iter_count(from);
	unsigned int		iolock = XFS_IOLOCK_SHARED;
	unsigned int		flags = IOMAP_DIO_OVERWRITE_ONLY;
	bool			first_ride = true;
	ssize_t			ret;

	/*
	 * Extending writes need exclusivity because of the sub-block zeroing
	 * that the DIO code always does for partial tail blocks beyond EOF, so
	 * don't even bother trying the fast path in this case.
	 */
	if (iocb->ki_pos > isize || iocb->ki_pos + count >= isize) {
		if (iocb->ki_flags & IOCB_NOWAIT)
			return -EAGAIN;
retry_exclusive:
		iolock = XFS_IOLOCK_EXCL;
		flags = IOMAP_DIO_FORCE_WAIT;
	}

	/*
	 * 0.84.13 (D-0958): the exclusive retry's ride is fallible as well.
	 * 0.84.10 left it blocking on the assumption that the -EAGAIN it
	 * follows may come after part of the range was submitted.  It cannot:
	 * under IOMAP_OVERWRITE_ONLY the direct-write mapping must span the
	 * ENTIRE request with one written map or answer -EAGAIN at the first
	 * ->iomap_begin (xfs_direct_write_iomap_begin, "avoid partial IO
	 * failures"), and the iomap layer's own pre-check answers it before
	 * the dio is even built.  So the attempt behind this re-acquire moved
	 * no bytes, and a refusal here is a write that landed nothing: -EIO,
	 * as at the first ride.
	 */
	ret = xfs_ilock_iocb_for_write(iocb, &iolock,
				       first_ride ? "first" : "unaligned-excl-retry");
	first_ride = false;
	if (ret)
		return ret;

	/*
	 * We can't properly handle unaligned direct I/O to reflink files yet,
	 * as we can't unshare a partial block.
	 */
	if (xfs_is_cow_inode(ip)) {
		trace_xfs_reflink_bounce_dio_write(iocb, from);
		ret = -ENOTBLK;
		goto out_unlock;
	}

	ret = xfs_file_write_checks(iocb, from, &iolock, NULL);
	if (ret)
		goto out_unlock;

	/*
	 * If we are doing exclusive unaligned I/O, this must be the only I/O
	 * in-flight.  Otherwise we risk data corruption due to unwritten extent
	 * conversions from the AIO end_io handler.  Wait for all other I/O to
	 * drain first.
	 */
	if (flags & IOMAP_DIO_FORCE_WAIT)
		inode_dio_wait(VFS_I(ip));

	if (mapping_stable_writes(iocb->ki_filp->f_mapping))
		flags |= IOMAP_DIO_BOUNCE;

	trace_xfs_file_direct_write(iocb, from);
	ret = mxfs_iomap_dio_rw(iocb, from, &xfs_direct_write_iomap_ops,
			   &xfs_dio_write_ops, flags, NULL, 0);

	/*
	 * Retry unaligned I/O with exclusive blocking semantics if the DIO
	 * layer rejected it for mapping or locking reasons. If we are doing
	 * nonblocking user I/O, propagate the error.
	 */
	if (ret == -EAGAIN && !(iocb->ki_flags & IOCB_NOWAIT)) {
		ASSERT(flags & IOMAP_DIO_OVERWRITE_ONLY);
		xfs_iunlock(ip, iolock);
		goto retry_exclusive;
	}

out_unlock:
	if (iolock)
		xfs_iunlock(ip, iolock);
	return ret;
}

static ssize_t
xfs_file_dio_write(
	struct kiocb		*iocb,
	struct iov_iter		*from)
{
	struct xfs_inode	*ip = XFS_I(file_inode(iocb->ki_filp));
	struct xfs_buftarg      *target = xfs_inode_buftarg(ip);
	size_t			count = iov_iter_count(from);

	/* direct I/O must be aligned to device logical sector size */
	if ((iocb->ki_pos | count) & target->bt_logical_sectormask)
		return -EINVAL;

	/*
	 * THE AUTHORITY GATE, direct-I/O arm.  An O_DIRECT overwrite of an
	 * already-allocated block reaches the LUN without touching metadata or
	 * the journal, so neither of the other two gates sees it — measured, it
	 * was the arm that put a fenced incarnation's bytes on the platter in
	 * 1 ms, and reading that block back off /dev/sda with no filesystem in
	 * the path is what proved the defect.
	 *
	 * This is the entry to the path rather than its bio submission, because
	 * iomap's default submission is crypto-aware and overriding it here
	 * would change more than this gate is entitled to.  Refusing before
	 * iomap_dio_rw means no bio is ever built, which covers everything this
	 * call would have issued, synchronous or async.  What it does NOT cover
	 * is a direct write already submitted when authority expired; nothing
	 * at this layer can retract those, and that residue is the same open
	 * obligation the design consult named — no software gate establishes
	 * that an already-issued SCSI command can never execute later.
	 */
	if (!mxfs_mount_write_admitted(ip->i_mount, "dio")) {
		pr_err_ratelimited("mxfs: P290-AUTH-REFUSED-DIO ino=%llu pos=%lld count=%zu comm=%s -- this node's authority over the shared LUN has expired; the direct write is REFUSED (-EIO)\n",
			(unsigned long long)ip->i_ino,
			(long long)iocb->ki_pos, count, current->comm);
		return -EIO;
	}

	/* D-0971: polled direct I/O is refused on a clustered mount; see
	 * xfs_file_dio_read for why. */
	if ((iocb->ki_flags & IOCB_HIPRI) && ip->i_mount->m_mxfs_dlm) {
		extern atomic_t mxfs_dio_hipri_refused;

		atomic_inc(&mxfs_dio_hipri_refused);
		pr_warn_ratelimited("mxfs: P971-DIO-HIPRI-REFUSED ino=%llu op=write comm=%s -- polled direct I/O is not supported on a clustered mount\n",
			(unsigned long long)ip->i_ino, current->comm);
		return -EOPNOTSUPP;
	}

	if ((iocb->ki_pos | count) & ip->i_mount->m_blockmask)
		return xfs_file_dio_write_unaligned(ip, iocb, from);
	if (xfs_is_zoned_inode(ip))
		return xfs_file_dio_write_zoned(ip, iocb, from);
	if (iocb->ki_flags & IOCB_ATOMIC)
		return xfs_file_dio_write_atomic(ip, iocb, from);
	return xfs_file_dio_write_aligned(ip, iocb, from,
			&xfs_direct_write_iomap_ops, &xfs_dio_write_ops, NULL);
}

static noinline ssize_t
xfs_file_dax_write(
	struct kiocb		*iocb,
	struct iov_iter		*from)
{
	struct inode		*inode = iocb->ki_filp->f_mapping->host;
	struct xfs_inode	*ip = XFS_I(inode);
	unsigned int		iolock = XFS_IOLOCK_EXCL;
	ssize_t			ret, error = 0;
	loff_t			pos;

	ret = xfs_ilock_iocb_write(iocb, iolock, "first");
	if (ret)
		return ret;
	ret = xfs_file_write_checks(iocb, from, &iolock, NULL);
	if (ret)
		goto out;

	pos = iocb->ki_pos;

	trace_xfs_file_dax_write(iocb, from);
	ret = dax_iomap_rw(iocb, from, &xfs_dax_write_iomap_ops);
	if (ret > 0 && iocb->ki_pos > i_size_read(inode)) {
		i_size_write(inode, iocb->ki_pos);
		error = xfs_setfilesize(ip, pos, ret);
	}
out:
	if (iolock)
		xfs_iunlock(ip, iolock);
	if (error)
		return error;

	if (ret > 0) {
		XFS_STATS_ADD(ip->i_mount, xs_write_bytes, ret);

		/* Handle various SYNC-type writes */
		ret = generic_write_sync(iocb, ret);
	}
	return ret;
}

STATIC ssize_t
xfs_file_buffered_write(
	struct kiocb		*iocb,
	struct iov_iter		*from)
{
	struct inode		*inode = iocb->ki_filp->f_mapping->host;
	struct xfs_inode	*ip = XFS_I(inode);
	ssize_t			ret;
	bool			cleared_space = false;
	unsigned int		iolock;

write_retry:
	iolock = XFS_IOLOCK_EXCL;
	/* 0.84.10: fallible at the first ride and at the space-reclaim retry
	 * alike — a retry runs only after -EDQUOT / -ENOSPC, which the
	 * buffered write returns only when it wrote nothing */
	ret = xfs_ilock_iocb_write(iocb, iolock,
				   cleared_space ? "retry" : "first");
	if (ret)
		return ret;

	ret = xfs_file_write_checks(iocb, from, &iolock, NULL);
	if (ret)
		goto out;

	trace_xfs_file_buffered_write(iocb, from);
	ret = mxfs_iomap_file_buffered_write(iocb, from,
			&xfs_buffered_write_iomap_ops, &xfs_iomap_write_ops,
			NULL);

	/*
	 * If we hit a space limit, try to free up some lingering preallocated
	 * space before returning an error. In the case of ENOSPC, first try to
	 * write back all dirty inodes to free up some of the excess reserved
	 * metadata space. This reduces the chances that the eofblocks scan
	 * waits on dirty mappings. Since xfs_flush_inodes() is serialized, this
	 * also behaves as a filter to prevent too many eofblocks scans from
	 * running at the same time.  Use a synchronous scan to increase the
	 * effectiveness of the scan.
	 */
	if (ret == -EDQUOT && !cleared_space) {
		xfs_iunlock(ip, iolock);
		xfs_blockgc_free_quota(ip, XFS_ICWALK_FLAG_SYNC);
		cleared_space = true;
		goto write_retry;
	} else if (ret == -ENOSPC && !cleared_space) {
		struct xfs_icwalk	icw = {0};

		cleared_space = true;
		/*
		 * MXFS: the flush exists to turn delayed allocations into real
		 * ones and give back their worst-case reservations.  A cluster
		 * mount allocates at write time, so with no delayed blocks
		 * outstanding the flush frees nothing; it only makes this
		 * refused writer wait, under its IOLOCK, for every dirty page on
		 * the host to reach the disk (on the physical DRBD pair a dd sat
		 * in it past 150 s and was reported hung).
		 */
		if (percpu_counter_sum(&ip->i_mount->m_delalloc_blks) > 0)
			xfs_flush_inodes(ip->i_mount);

		xfs_iunlock(ip, iolock);
		icw.icw_flags = XFS_ICWALK_FLAG_SYNC;
		xfs_blockgc_free_space(ip->i_mount, &icw);
		mxfs_freecount_refresh_enospc(ip->i_mount);
		goto write_retry;
	}

out:
	if (iolock)
		xfs_iunlock(ip, iolock);

	if (ret > 0) {
		XFS_STATS_ADD(ip->i_mount, xs_write_bytes, ret);
		/* Handle various SYNC-type writes */
		ret = generic_write_sync(iocb, ret);
	}
	return ret;
}

STATIC ssize_t
xfs_file_buffered_write_zoned(
	struct kiocb		*iocb,
	struct iov_iter		*from)
{
	struct xfs_inode	*ip = XFS_I(iocb->ki_filp->f_mapping->host);
	struct xfs_mount	*mp = ip->i_mount;
	unsigned int		iolock = XFS_IOLOCK_EXCL;
	bool			cleared_space = false;
	struct xfs_zone_alloc_ctx ac = { };
	ssize_t			ret;

	ret = xfs_zoned_write_space_reserve(mp, iocb, from, XFS_ZR_GREEDY, &ac);
	if (ret < 0)
		return ret;

	ret = xfs_ilock_iocb_write(iocb, iolock, "first");
	if (ret)
		goto out_unreserve;

	ret = xfs_file_write_checks(iocb, from, &iolock, &ac);
	if (ret)
		goto out_unlock;

	/*
	 * Truncate the iter to the length that we were actually able to
	 * allocate blocks for.  This needs to happen after
	 * xfs_file_write_checks, because that assigns ki_pos for O_APPEND
	 * writes.
	 */
	iov_iter_truncate(from,
			XFS_FSB_TO_B(mp, ac.reserved_blocks) -
			(iocb->ki_pos & mp->m_blockmask));
	if (!iov_iter_count(from))
		goto out_unlock;

retry:
	trace_xfs_file_buffered_write(iocb, from);
	ret = mxfs_iomap_file_buffered_write(iocb, from,
			&xfs_buffered_write_iomap_ops, &xfs_iomap_write_ops,
			&ac);
	if (ret == -ENOSPC && !cleared_space) {
		/*
		 * Kick off writeback to convert delalloc space and release the
		 * usually too pessimistic indirect block reservations.
		 */
		xfs_flush_inodes(mp);
		cleared_space = true;
		goto retry;
	}

out_unlock:
	if (iolock)
		xfs_iunlock(ip, iolock);
out_unreserve:
	xfs_zoned_space_unreserve(ip->i_mount, &ac);
	if (ret > 0) {
		XFS_STATS_ADD(mp, xs_write_bytes, ret);
		ret = generic_write_sync(iocb, ret);
	}
	return ret;
}

STATIC ssize_t
xfs_file_write_iter(
	struct kiocb		*iocb,
	struct iov_iter		*from)
{
	struct inode		*inode = iocb->ki_filp->f_mapping->host;
	struct xfs_inode	*ip = XFS_I(inode);
	ssize_t			ret;
	size_t			ocount = iov_iter_count(from);

	XFS_STATS_INC(ip->i_mount, xs_write_calls);

	if (ocount == 0)
		return 0;

	if (xfs_is_shutdown(ip->i_mount))
		return -EIO;

	/* a poisoned shell must never dirty pages / write through
	 * a stale bmap (D-INCARN-STALE-SHELL-UNGATED-FILE-READS-512); the
	 * gate's own verdict is returned (see xfs_file_read_iter) */
	ret = mxfs_inode_incarn_estale(ip);
	if (ret)
		return ret;
	mxfs_dbg_incarn_racewin(ip, "write_iter");

	if (iocb->ki_flags & IOCB_ATOMIC) {
		if (ocount < xfs_get_atomic_write_min(ip))
			return -EINVAL;

		if (ocount > xfs_get_atomic_write_max(ip))
			return -EINVAL;

		ret = mxfs_generic_atomic_write_valid(iocb, from);
		if (ret)
			return ret;
	}

	if (IS_DAX(inode))
		return xfs_file_dax_write(iocb, from);

	if (iocb->ki_flags & IOCB_DIRECT) {
		/*
		 * Allow a directio write to fall back to a buffered
		 * write *only* in the case that we're doing a reflink
		 * CoW.  In all other directio scenarios we do not
		 * allow an operation to fall back to buffered mode.
		 */
		ret = xfs_file_dio_write(iocb, from);
		if (ret != -ENOTBLK)
			return ret;
	}

	if (xfs_is_zoned_inode(ip))
		return xfs_file_buffered_write_zoned(iocb, from);
	return xfs_file_buffered_write(iocb, from);
}

/* Does this file, inode, or mount want synchronous writes? */
static inline bool xfs_file_sync_writes(struct file *filp)
{
	struct xfs_inode	*ip = XFS_I(file_inode(filp));

	if (xfs_has_wsync(ip->i_mount))
		return true;
	if (filp->f_flags & (__O_SYNC | O_DSYNC))
		return true;
	if (IS_SYNC(file_inode(filp)))
		return true;

	return false;
}

static int
xfs_falloc_newsize(
	struct file		*file,
	int			mode,
	loff_t			offset,
	loff_t			len,
	loff_t			*new_size)
{
	struct inode		*inode = file_inode(file);

	if ((mode & FALLOC_FL_KEEP_SIZE) || offset + len <= i_size_read(inode))
		return 0;
	*new_size = offset + len;
	return inode_newsize_ok(inode, *new_size);
}

static int
xfs_falloc_setsize(
	struct file		*file,
	loff_t			new_size)
{
	struct iattr iattr = {
		.ia_valid	= ATTR_SIZE,
		.ia_size	= new_size,
	};

	if (!new_size)
		return 0;
	return xfs_vn_setattr_size(file_mnt_idmap(file), file_dentry(file),
			&iattr);
}

static int
xfs_falloc_collapse_range(
	struct file		*file,
	loff_t			offset,
	loff_t			len,
	struct xfs_zone_alloc_ctx *ac)
{
	struct inode		*inode = file_inode(file);
	loff_t			new_size = i_size_read(inode) - len;
	int			error;

	if (!xfs_is_falloc_aligned(XFS_I(inode), offset, len))
		return -EINVAL;

	/*
	 * There is no need to overlap collapse range with EOF, in which case it
	 * is effectively a truncate operation
	 */
	if (offset + len >= i_size_read(inode))
		return -EINVAL;

	error = xfs_collapse_file_space(XFS_I(inode), offset, len, ac);
	if (error)
		return error;
	return xfs_falloc_setsize(file, new_size);
}

static int
xfs_falloc_insert_range(
	struct file		*file,
	loff_t			offset,
	loff_t			len)
{
	struct inode		*inode = file_inode(file);
	loff_t			isize = i_size_read(inode);
	int			error;

	if (!xfs_is_falloc_aligned(XFS_I(inode), offset, len))
		return -EINVAL;

	/*
	 * New inode size must not exceed ->s_maxbytes, accounting for
	 * possible signed overflow.
	 */
	if (inode->i_sb->s_maxbytes - isize < len)
		return -EFBIG;

	/* Offset should be less than i_size */
	if (offset >= isize)
		return -EINVAL;

	error = xfs_falloc_setsize(file, isize + len);
	if (error)
		return error;

	/*
	 * Perform hole insertion now that the file size has been updated so
	 * that if we crash during the operation we don't leave shifted extents
	 * past EOF and hence losing access to the data that is contained within
	 * them.
	 */
	return xfs_insert_file_space(XFS_I(inode), offset, len);
}

/*
 * For various operations we need to zero up to one block at each end of
 * the affected range.  For zoned file systems this will require a space
 * allocation, for which we need a reservation ahead of time.
 */
#define XFS_ZONED_ZERO_EDGE_SPACE_RES		2

/*
 * Zero range implements a full zeroing mechanism but is only used in limited
 * situations. It is more efficient to allocate unwritten extents than to
 * perform zeroing here, so use an errortag to randomly force zeroing on DEBUG
 * kernels for added test coverage.
 *
 * On zoned file systems, the error is already injected by
 * xfs_file_zoned_fallocate, which then reserves the additional space needed.
 * We only check for this extra space reservation here.
 */
static inline bool
xfs_falloc_force_zero(
	struct xfs_inode		*ip,
	struct xfs_zone_alloc_ctx	*ac)
{
	if (xfs_is_zoned_inode(ip)) {
		if (ac->reserved_blocks > XFS_ZONED_ZERO_EDGE_SPACE_RES) {
			ASSERT(IS_ENABLED(CONFIG_XFS_DEBUG));
			return true;
		}
		return false;
	}
	return XFS_TEST_ERROR(ip->i_mount, XFS_ERRTAG_FORCE_ZERO_RANGE);
}

/*
 * Punch a hole and prealloc the range.  We use a hole punch rather than
 * unwritten extent conversion for two reasons:
 *
 *   1.) Hole punch handles partial block zeroing for us.
 *   2.) If prealloc returns ENOSPC, the file range is still zero-valued by
 *	 virtue of the hole punch.
 */
static int
xfs_falloc_zero_range(
	struct file		*file,
	int			mode,
	loff_t			offset,
	loff_t			len,
	struct xfs_zone_alloc_ctx *ac)
{
	struct inode		*inode = file_inode(file);
	struct xfs_inode	*ip = XFS_I(inode);
	unsigned int		blksize = i_blocksize(inode);
	loff_t			new_size = 0;
	int			error;

	trace_xfs_zero_file_space(ip);

	error = xfs_falloc_newsize(file, mode, offset, len, &new_size);
	if (error)
		return error;

	if (xfs_falloc_force_zero(ip, ac)) {
		error = xfs_zero_range(ip, offset, len, ac, NULL);
	} else {
		error = xfs_free_file_space(ip, offset, len, ac);
		if (error)
			return error;

		len = round_up(offset + len, blksize) -
			round_down(offset, blksize);
		offset = round_down(offset, blksize);
		error = xfs_alloc_file_space(ip, offset, len);
	}
	if (error)
		return error;
	return xfs_falloc_setsize(file, new_size);
}

static int
xfs_falloc_unshare_range(
	struct file		*file,
	int			mode,
	loff_t			offset,
	loff_t			len)
{
	struct inode		*inode = file_inode(file);
	loff_t			new_size = 0;
	int			error;

	error = xfs_falloc_newsize(file, mode, offset, len, &new_size);
	if (error)
		return error;

	error = xfs_reflink_unshare(XFS_I(inode), offset, len);
	if (error)
		return error;

	error = xfs_alloc_file_space(XFS_I(inode), offset, len);
	if (error)
		return error;
	return xfs_falloc_setsize(file, new_size);
}

static int
xfs_falloc_allocate_range(
	struct file		*file,
	int			mode,
	loff_t			offset,
	loff_t			len)
{
	struct inode		*inode = file_inode(file);
	loff_t			new_size = 0;
	int			error;

	/*
	 * If always_cow mode we can't use preallocations and thus should not
	 * create them.
	 */
	if (xfs_is_always_cow_inode(XFS_I(inode)))
		return -EOPNOTSUPP;

	error = xfs_falloc_newsize(file, mode, offset, len, &new_size);
	if (error)
		return error;

	error = xfs_alloc_file_space(XFS_I(inode), offset, len);
	if (error)
		return error;
	return xfs_falloc_setsize(file, new_size);
}

#define	XFS_FALLOC_FL_SUPPORTED						\
		(FALLOC_FL_ALLOCATE_RANGE | FALLOC_FL_KEEP_SIZE |	\
		 FALLOC_FL_PUNCH_HOLE |	FALLOC_FL_COLLAPSE_RANGE |	\
		 FALLOC_FL_ZERO_RANGE |	FALLOC_FL_INSERT_RANGE |	\
		 FALLOC_FL_UNSHARE_RANGE)

STATIC long
__xfs_file_fallocate(
	struct file		*file,
	int			mode,
	loff_t			offset,
	loff_t			len,
	struct xfs_zone_alloc_ctx *ac)
{
	struct inode		*inode = file_inode(file);
	struct xfs_inode	*ip = XFS_I(inode);
	long			error;
	uint			iolock = XFS_IOLOCK_EXCL | XFS_MMAPLOCK_EXCL;

	/*
	 * 0.84.15 (D-0958): this take is fallocate's first cluster acquire (a
	 * cluster EX under IOLOCK_EXCL; the MMAPLOCK component is local) and
	 * nothing precedes it, so an acquire the master never acknowledged
	 * fails the fallocate with -EIO holding nothing instead of waiting
	 * without bound.  file_modified below then runs unregistered on the
	 * grant this take established.
	 */
	if (ip->i_mount->m_mxfs_dlm) {
		extern int mxfs_ilock_fallible(struct xfs_inode *, uint);

		error = mxfs_ilock_fallible(ip, iolock);
		if (error) {
			pr_warn_ratelimited(
			    "mxfs: P958-FALLOCATE-REFUSED ino=%llu fmode=0x%x rc=%ld comm=%s -- fallocate refused: the cluster acquire was abandoned; failing it with nothing held instead of waiting on it\n",
				(unsigned long long)ip->i_ino, mode, error,
				current->comm);
			return error;
		}
	} else {
		xfs_ilock(ip, iolock);
	}
	error = xfs_break_layouts(inode, &iolock, BREAK_UNMAP);
	if (error)
		goto out_unlock;

	/*
	 * Must wait for all AIO to complete before we continue as AIO can
	 * change the file size on completion without holding any locks we
	 * currently hold. We must do this first because AIO can update both
	 * the on disk and in memory inode sizes, and the operations that follow
	 * require the in-memory size to be fully up-to-date.
	 */
	inode_dio_wait(inode);

	error = file_modified(file);
	if (error)
		goto out_unlock;

	switch (mode & FALLOC_FL_MODE_MASK) {
	case FALLOC_FL_PUNCH_HOLE:
		error = xfs_free_file_space(ip, offset, len, ac);
		break;
	case FALLOC_FL_COLLAPSE_RANGE:
		error = xfs_falloc_collapse_range(file, offset, len, ac);
		break;
	case FALLOC_FL_INSERT_RANGE:
		error = xfs_falloc_insert_range(file, offset, len);
		break;
	case FALLOC_FL_ZERO_RANGE:
		error = xfs_falloc_zero_range(file, mode, offset, len, ac);
		break;
	case FALLOC_FL_UNSHARE_RANGE:
		error = xfs_falloc_unshare_range(file, mode, offset, len);
		break;
	case FALLOC_FL_ALLOCATE_RANGE:
		error = xfs_falloc_allocate_range(file, mode, offset, len);
		break;
	default:
		error = -EOPNOTSUPP;
		break;
	}

	if (!error && xfs_file_sync_writes(file))
		error = xfs_log_force_inode(ip);

out_unlock:
	xfs_iunlock(ip, iolock);
	return error;
}

static long
xfs_file_zoned_fallocate(
	struct file		*file,
	int			mode,
	loff_t			offset,
	loff_t			len)
{
	struct xfs_zone_alloc_ctx ac = { };
	struct xfs_inode	*ip = XFS_I(file_inode(file));
	struct xfs_mount	*mp = ip->i_mount;
	xfs_filblks_t		count_fsb;
	int			error;

	/*
	 * If full zeroing is forced by the error injection knob, we need a
	 * space reservation that covers the entire range.  See the comment in
	 * xfs_zoned_write_space_reserve for the rationale for the calculation.
	 * Otherwise just reserve space for the two boundary blocks.
	 */
	count_fsb = XFS_ZONED_ZERO_EDGE_SPACE_RES;
	if ((mode & FALLOC_FL_MODE_MASK) == FALLOC_FL_ZERO_RANGE &&
	    XFS_TEST_ERROR(mp, XFS_ERRTAG_FORCE_ZERO_RANGE))
		count_fsb += XFS_B_TO_FSB(mp, len) + 1;

	error = xfs_zoned_space_reserve(mp, count_fsb, XFS_ZR_RESERVED, &ac);
	if (error)
		return error;
	error = __xfs_file_fallocate(file, mode, offset, len, &ac);
	xfs_zoned_space_unreserve(mp, &ac);
	return error;
}

static long
xfs_file_fallocate(
	struct file		*file,
	int			mode,
	loff_t			offset,
	loff_t			len)
{
	struct inode		*inode = file_inode(file);
	int			gate;

	if (!S_ISREG(inode->i_mode))
		return -EINVAL;
	if (mode & ~XFS_FALLOC_FL_SUPPORTED)
		return -EOPNOTSUPP;
	/* no allocation changes through a poisoned dead incarnation; the
	 * gate's own verdict is returned (see xfs_file_read_iter) */
	gate = mxfs_inode_incarn_estale(XFS_I(inode));
	if (gate)
		return gate;

	/*
	 * For zoned file systems, zeroing the first and last block of a hole
	 * punch requires allocating a new block to rewrite the remaining data
	 * and new zeroes out of place.  Get a reservations for those before
	 * taking the iolock.  Dip into the reserved pool because we are
	 * expected to be able to punch a hole even on a completely full
	 * file system.
	 */
	if (xfs_is_zoned_inode(XFS_I(inode)) &&
	    (mode & (FALLOC_FL_PUNCH_HOLE | FALLOC_FL_ZERO_RANGE |
		     FALLOC_FL_COLLAPSE_RANGE)))
		return xfs_file_zoned_fallocate(file, mode, offset, len);
	return __xfs_file_fallocate(file, mode, offset, len, NULL);
}

STATIC int
xfs_file_fadvise(
	struct file	*file,
	loff_t		start,
	loff_t		end,
	int		advice)
{
	struct xfs_inode *ip = XFS_I(file_inode(file));
	int ret;
	int lockflags = 0;

	/*
	 * Operations creating pages in page cache need protection from hole
	 * punching and similar ops
	 */
	if (advice == POSIX_FADV_WILLNEED) {
		lockflags = XFS_IOLOCK_SHARED;
		xfs_ilock(ip, lockflags);
	}
	ret = generic_fadvise(file, start, end, advice);
	if (lockflags)
		xfs_iunlock(ip, lockflags);
	return ret;
}

STATIC loff_t
xfs_file_remap_range(
	struct file		*file_in,
	loff_t			pos_in,
	struct file		*file_out,
	loff_t			pos_out,
	loff_t			len,
	unsigned int		remap_flags)
{
	struct inode		*inode_in = file_inode(file_in);
	struct xfs_inode	*src = XFS_I(inode_in);
	struct inode		*inode_out = file_inode(file_out);
	struct xfs_inode	*dest = XFS_I(inode_out);
	struct xfs_mount	*mp = src->i_mount;
	loff_t			remapped = 0;
	xfs_extlen_t		cowextsize;
	int			ret;

	if (remap_flags & ~(REMAP_FILE_DEDUP | REMAP_FILE_ADVISORY))
		return -EINVAL;

	/* neither side of a remap may be a poisoned dead incarnation; the
	 * gate's own verdict is returned (see xfs_file_read_iter) */
	ret = mxfs_inode_incarn_estale(src);
	if (!ret)
		ret = mxfs_inode_incarn_estale(dest);
	if (ret)
		return ret;

	if (!xfs_has_reflink(mp))
		return -EOPNOTSUPP;

	if (xfs_is_shutdown(mp))
		return -EIO;

	/* Prepare and then clone file data. */
	ret = xfs_reflink_remap_prep(file_in, pos_in, file_out, pos_out,
			&len, remap_flags);
	if (ret || len == 0)
		return ret;

	trace_xfs_reflink_remap_range(src, pos_in, len, dest, pos_out);

	ret = xfs_reflink_remap_blocks(src, pos_in, dest, pos_out, len,
			&remapped);
	if (ret)
		goto out_unlock;

	/*
	 * Carry the cowextsize hint from src to dest if we're sharing the
	 * entire source file to the entire destination file, the source file
	 * has a cowextsize hint, and the destination file does not.
	 */
	cowextsize = 0;
	if (pos_in == 0 && len == i_size_read(inode_in) &&
	    (src->i_diflags2 & XFS_DIFLAG2_COWEXTSIZE) &&
	    pos_out == 0 && len >= i_size_read(inode_out) &&
	    !(dest->i_diflags2 & XFS_DIFLAG2_COWEXTSIZE))
		cowextsize = src->i_cowextsize;

	ret = xfs_reflink_update_dest(dest, pos_out + len, cowextsize,
			remap_flags);
	if (ret)
		goto out_unlock;

	if (xfs_file_sync_writes(file_in) || xfs_file_sync_writes(file_out))
		xfs_log_force_inode(dest);
out_unlock:
	xfs_iunlock2_remapping(src, dest);
	if (ret)
		trace_xfs_reflink_remap_range_error(dest, ret, _RET_IP_);
	/*
	 * If the caller did not set CAN_SHORTEN, then it is not prepared to
	 * handle partial results -- either the whole remap succeeds, or we
	 * must say why it did not.  In this case, any error should be returned
	 * to the caller.
	 */
	if (ret && remapped < len && !(remap_flags & REMAP_FILE_CAN_SHORTEN))
		return ret;
	return remapped > 0 ? remapped : ret;
}

/*
 * (D-512 verification knob): force-poison the nominated inode at its
 * next open on this node, exactly as a protective reload would on a genuine
 * cross-incarnation detection.  Lets the gate/revocation matrix be exercised
 * deterministically: establish fds/mappings, arm the knob, re-open the file.
 * Self-clears after firing.  0 = disarmed.
 */
static unsigned long long mxfs_dbg_incarn_poison_ino;
module_param_named(dbg_incarn_poison_ino, mxfs_dbg_incarn_poison_ino,
		   ullong, 0644);
MODULE_PARM_DESC(dbg_incarn_poison_ino,
	"DEBUG: poison this inode number as a dead incarnation at next open (self-clears); its committed changes are landed first under the EX held, and a shell that cannot be landed is refused, never poisoned");

/*
 * The injector holds the precondition every genuine poison site holds: a shell
 * with no local provenance.  The platter names another incarnation only after a
 * peer took the number, and this node's release to that peer passed the
 * publication gate first, so its committed changes were home.  The genuine
 * sites test exactly that (xfs_mxfs_reload.c: the fresh-source, freed-reuse and
 * cross-incarnation arms poison only with no pin, no logged fields and nothing
 * in the AIL; the one dirty arm, P-D512-DIRTY-MISMATCH, shuts the node down
 * itself), and the retirement in xfs_lookup relies on it ("the poison site only
 * fires with no local provenance").  Forced onto a file this node has just
 * written, the poison discarded a committed change that never reached home,
 * and the eviction tripwire (P237-EVICT-OBLIGATION) shut the node down, as it
 * must: D-FORCED-POISON-OF-AN-EX-HELD-INODE-IN-THE-AIL-SHUTS-THE-FS-DOWN,
 * every run of lapq_prc1/prc2 poisoned ili=0x4005 in_ail=1 dlm_mode=5.
 *
 * So the injector first does what that release would have done: under the EX
 * this node holds it lands the shell's inode cluster with the evict-side
 * last-chance publish, then poisons only when nothing is left (no pin, no
 * logged fields, out of the AIL, pending == durable).  Otherwise it refuses
 * and says why.  The knob is spent either way.  Dirty data pages are not
 * landed: discarding a dead incarnation's dirty page is the revocation's job,
 * and the d512 matrix asserts it.
 */
static bool
mxfs_dbg_poison_provenance(
	struct xfs_inode	*ip)
{
	struct xfs_inode_log_item *iip = ip->i_itemp;

	return atomic_read(&ip->i_pincount) > 0 ||
	       (iip && (iip->ili_fields ||
			test_bit(XFS_LI_IN_AIL, &iip->ili_item.li_flags))) ||
	       READ_ONCE(ip->i_mxfs_pub_pending_seq) !=
			READ_ONCE(ip->i_mxfs_pub_durable_seq);
}

static void
mxfs_dbg_incarn_poison_at_open(
	struct xfs_inode	*ip)
{
	extern bool mxfs_inode_cluster_durable(struct xfs_inode *ip);
	struct xfs_inode_log_item *iip = ip->i_itemp;
	uint64_t	pend0 = READ_ONCE(ip->i_mxfs_pub_pending_seq);
	uint64_t	dur0 = READ_ONCE(ip->i_mxfs_pub_durable_seq);
	unsigned int	ili0 = iip ? iip->ili_fields : 0;
	int		ail0 = (iip && test_bit(XFS_LI_IN_AIL,
						&iip->ili_item.li_flags)) ? 1 : 0;
	int		pin0 = atomic_read(&ip->i_pincount);
	unsigned int	mode = READ_ONCE(ip->i_dlm_mode);
	bool		landed = false;

	if (mxfs_dbg_poison_provenance(ip) && mode == MXFS_LOCK_EX &&
	    !xfs_iflags_test(ip, XFS_ISTALE_CAW)) {
		(void)mxfs_inode_cluster_durable(ip);
		landed = true;
	}
	if (mxfs_dbg_poison_provenance(ip)) {
		pr_warn("mxfs: P34H-DBG-POISON-REFUSED ino=%llu dlm_mode=%u landed=%d pend=%llu->%llu dur=%llu->%llu pin=%d->%d ili=0x%x->0x%x in_ail=%d->%d -- the shell keeps local provenance no genuine poison meets; not poisoned\n",
			(unsigned long long)ip->i_ino, mode, landed ? 1 : 0,
			(unsigned long long)pend0,
			(unsigned long long)READ_ONCE(ip->i_mxfs_pub_pending_seq),
			(unsigned long long)dur0,
			(unsigned long long)READ_ONCE(ip->i_mxfs_pub_durable_seq),
			pin0, atomic_read(&ip->i_pincount),
			ili0, iip ? iip->ili_fields : 0,
			ail0, (iip && test_bit(XFS_LI_IN_AIL,
					       &iip->ili_item.li_flags)) ? 1 : 0);
		return;
	}
	pr_warn("mxfs: P34H-DBG-POISON ino=%llu dlm_mode=%u landed=%d pend=%llu->%llu dur=%llu->%llu was_pin=%d was_ili=0x%x was_in_ail=%d -- debug-forced incarnation poison at open\n",
		(unsigned long long)ip->i_ino, mode, landed ? 1 : 0,
		(unsigned long long)pend0,
		(unsigned long long)READ_ONCE(ip->i_mxfs_pub_pending_seq),
		(unsigned long long)dur0,
		(unsigned long long)READ_ONCE(ip->i_mxfs_pub_durable_seq),
		pin0, ili0, ail0);
	mxfs_incarn_poison(ip);
}

/*
 * D-512 race-injection legs (ruling verification matrix;
 * ruling says these are safe on the current build): a debug window that
 * holds a gated data path OPEN between its poison gate check and the work
 * it guards, so a test can publish the poison mid-window (a second
 * process's open() fires dbg_incarn_poison_ino) and assert the sync model:
 * the racing op either completes with pre-poison semantics or fails
 * -ESTALE, the revocation worker drains it without deadlock, and nothing
 * of the dead incarnation survives the revoke (racing WRITES die with the
 * discard; a mid-window writepages loses its folios to the worker's
 * truncate via folio locks).  Windows: write_iter / filemap_fault /
 * vm_writepages (see mxfs_dbg_incarn_racewin call sites).
 */
unsigned long long mxfs_dbg_incarn_race_ino;
module_param_named(dbg_incarn_race_ino, mxfs_dbg_incarn_race_ino,
		   ullong, 0644);
MODULE_PARM_DESC(dbg_incarn_race_ino,
	"DEBUG: inode whose gated data paths hold a post-gate-check window of dbg_incarn_racewin_ms (race injection)");
unsigned int mxfs_dbg_incarn_racewin_ms;
module_param_named(dbg_incarn_racewin_ms, mxfs_dbg_incarn_racewin_ms,
		   uint, 0644);
MODULE_PARM_DESC(dbg_incarn_racewin_ms,
	"DEBUG: width of the dbg_incarn_race_ino post-gate window in ms (0=off)");

#include <linux/delay.h>	/* msleep, debug-only race window below */
void
mxfs_dbg_incarn_racewin(
	struct xfs_inode	*ip,
	const char		*site)
{
	unsigned int	ms = READ_ONCE(mxfs_dbg_incarn_racewin_ms);

	if (likely(!ms) ||
	    READ_ONCE(mxfs_dbg_incarn_race_ino) != ip->i_ino)
		return;
	mxfs_probe("mxfs: P-D512-RACEWIN ino=%llu site=%s ms=%u -- holding post-gate race window\n",
		(unsigned long long)ip->i_ino, site, ms);
	msleep(ms);
}

/*
 * Every -ESTALE an open or a read returns, with the name it was opened by and
 * how the last open of this inode was admitted (open_arm: 1 = on the cached
 * grant with no ride, otherwise the admitting arm's source line; see
 * mxfs_drevalidate_traced: with the LOOKUP_REVAL revalidation lines, one
 * application-visible ESTALE reads as refusal, re-walk verdict, refusal).
 */
static void
mxfs_open_estale_note(
	struct file	*file,
	int		rc,
	const char	*site)
{
	static atomic_t		n = ATOMIC_INIT(0);
	struct dentry		*de = file->f_path.dentry;
	struct xfs_inode	*ip = XFS_I(file_inode(file));
	extern void mxfs_estale_out_file(struct file *file, bool read);

	if (rc != -ESTALE)
		return;
	/* counted exactly, first attempt or retry, before this line's cap */
	mxfs_estale_out_file(file, strstr(site, "read") != NULL);
	if (atomic_inc_return(&n) > 4000)
		return;
	/* rl / prev_rl: the last two reloads' image source, its generation,
	 * their age and task (H-E5, see i_mxfs_rl_src) */
	mxfs_probe("mxfs: P-OPEN-ESTALE site=%s ino=%llu mode=0%o gen=%u name=%.*s open_arm=%u pid=%d comm=%s rl=%s/%u/%lldms/%d prev_rl=%s/%u/%lldms/%d\n",
		site, (unsigned long long)ip->i_ino, VFS_I(ip)->i_mode,
		VFS_I(ip)->i_generation, de->d_name.len, de->d_name.name,
		READ_ONCE(ip->i_mxfs_openprot_arm), current->pid,
		current->comm,
		mxfs_rl_src_name(READ_ONCE(ip->i_mxfs_rl_src)),
		READ_ONCE(ip->i_mxfs_rl_gen),
		mxfs_rl_age_ms(READ_ONCE(ip->i_mxfs_rl_ns)),
		READ_ONCE(ip->i_mxfs_rl_pid),
		mxfs_rl_src_name(READ_ONCE(ip->i_mxfs_rl_prev_src)),
		READ_ONCE(ip->i_mxfs_rl_prev_gen),
		mxfs_rl_age_ms(READ_ONCE(ip->i_mxfs_rl_prev_ns)),
		READ_ONCE(ip->i_mxfs_rl_prev_pid));
}

STATIC int
xfs_file_open(
	struct inode	*inode,
	struct file	*file)
{
	int		rc;

	if (xfs_is_shutdown(XFS_M(inode->i_sb)))
		return -EIO;
	if (unlikely(READ_ONCE(mxfs_dbg_incarn_poison_ino) != 0) &&
	    XFS_M(inode->i_sb)->m_mxfs_dlm &&
	    READ_ONCE(mxfs_dbg_incarn_poison_ino) == XFS_I(inode)->i_ino) {
		WRITE_ONCE(mxfs_dbg_incarn_poison_ino, 0);
		mxfs_dbg_incarn_poison_at_open(XFS_I(inode));
	}
	/* TEST ONLY: see dbg_open_delay_ms (xfs_mxfs_dlm.c) */
	{
		extern int mxfs_dbg_open_delay_ms;

		if (unlikely(READ_ONCE(mxfs_dbg_open_delay_ms) > 0) &&
		    XFS_M(inode->i_sb)->m_mxfs_dlm)
			msleep(READ_ONCE(mxfs_dbg_open_delay_ms));
	}
	/* never hand out an fd on a poisoned dead incarnation; the
	 * -ESTALE makes the VFS re-walk with LOOKUP_REVAL → fresh lookup →
	 * the retire arm re-igets the live incarnation.  The gate's own
	 * verdict is returned: its fail-fast and quarantine answers are -EIO,
	 * and a re-walk would only meet the same refusal at the lookup. */
	rc = mxfs_inode_incarn_estale(XFS_I(inode));
	if (rc) {
		mxfs_open_estale_note(file, rc, "incarn-gate");
		return rc;
	}
	/*
	 * NOTE: an open-time mxfs_dlm_reload_inode for peer-AG regular
	 * files was TRIED here (build F3CA2903) to trigger the reused-inode
	 * reload+page-drop, and REVERTED — it REGRESSED cross_visibility (nodes
	 * couldn't see files, incl. own) and did NOT fix rename/cwr.  Reloading
	 * the inode at open without holding the DLM grant is too broad/racy.  The
	 * reused-inode reload must be triggered at the DLM layer (free-time BAST
	 * peers off the inode number).
	 */
	file->f_mode |= FMODE_CAN_ODIRECT;
	if (xfs_get_atomic_write_min(XFS_I(inode)) > 0)
		file->f_mode |= FMODE_CAN_ATOMIC_WRITE;
	{
		int mxfs_rc = generic_file_open(inode, file);

		/*
		 * (D-CROSSNODE-OPEN-UNLINK): track open file
		 * descriptions per inode.  MEASURED WHY THIS IS A COUNTER
		 * AND NOT A SLOT CAS HERE (0.11.334): publishing the cluster
		 * open bit at every open() put one generation-bumping CAS on
		 * the shared slot per open — zero_silent_loss issues ~20k
		 * opens per node and 32 nodes' CASes invalidated each other's
		 * in-flight compares, starving real acquires (ea_claim=100 ->
		 * rc=-110 -> SHUTDOWN_CORRUPT_INCORE, 234/644 zsl checks
		 * lost).  The bit is instead published on the BAST release
		 * CAS that already happens — which is exactly (and only) the
		 * moment a peer can be about to run destructive
		 * inactivation, since it must BAST us off the grant first.
		 */
		if (!mxfs_rc) {
			/* 0.89.1 (D-0979): in flight first, then counted — a
			 * reader that sees the count sees the in-flight mark
			 * too, so this open is never mistaken for a usable
			 * descriptor of the shell's CURRENT incarnation while
			 * its protecting acquire (and the reload under it) is
			 * still deciding which incarnation that is. */
			atomic_inc(&XFS_I(inode)->i_mxfs_open_inflight);
			smp_mb__after_atomic();
			atomic_inc(&XFS_I(inode)->i_mxfs_open_n);
		}
		/*
		 * (design review audit C3): a dcache-served open can complete
		 * with the inode at NL (grant idle-released/close-demoted) —
		 * no grant means no BAST, no P90 publish, and a peer's
		 * unlink frees the file under this live fd.  Ensure a grant
		 * (or fail the open) BEFORE the fd becomes usable.  Counter
		 * increment above must precede this call.
		 */
		if (!mxfs_rc) {
			int mxfs_prc = mxfs_dlm_open_protect(XFS_I(inode),
					!!(file->f_mode & FMODE_WRITE));

			if (mxfs_prc) {
				if (atomic_read(&XFS_I(inode)->i_mxfs_open_n) > 0)
					atomic_dec(&XFS_I(inode)->i_mxfs_open_n);
			}
			/* usable (or refused) from here: no longer in flight */
			smp_mb__before_atomic();
			atomic_dec(&XFS_I(inode)->i_mxfs_open_inflight);
			if (mxfs_prc) {
				mxfs_open_estale_note(file, mxfs_prc,
						      "open-protect");
				return mxfs_prc;
			}
		}
		return mxfs_rc;
	}
}

STATIC int
xfs_dir_open(
	struct inode	*inode,
	struct file	*file)
{
	struct xfs_inode *ip = XFS_I(inode);
	unsigned int	mode;
	int		error;

	if (xfs_is_shutdown(ip->i_mount))
		return -EIO;
	error = generic_file_open(inode, file);
	if (error)
		return error;

	/*
	 * INSTR (instrumented): Face A decisive probe.  xfs_lookup correctly
	 * repairs the reused inode to REG (P-EVICT-RESULT final_ftype=1) and
	 * splices a REG dentry, yet `cat node1_after_1` still gets EISDIR.
	 * That means cat's open binds the DIRECTORY file_operations — i.e. it
	 * resolved a dentry whose inode is (or presents as) a DIR.  Log every
	 * directory open under a multi-node mount with the ino, mode and the
	 * name cat used; if node1_after_1 appears here, the bug is a stale
	 * dentry binding a DIR inode object distinct from the repaired REG one.
	 */
	{ extern int mxfs_instr_enabled; extern int mxfs_dirwr_enabled;
	if (unlikely(mxfs_dirwr_enabled || mxfs_instr_enabled) &&
	    ip->i_mount->m_mxfs_dlm && file->f_path.dentry)
		mxfs_probe_ratelimited(
			"mxfs: P-DIROPEN ino=%llu ip=%px mode=0%o name=%.*s\n",
			(unsigned long long)ip->i_ino, ip, VFS_I(ip)->i_mode,
			(int)file->f_path.dentry->d_name.len,
			file->f_path.dentry->d_name.name);
	}

	/*
	 * If there are any blocks, read-ahead block 0 as we're almost
	 * certain to have the next operation be a read there.
	 */
	mode = xfs_ilock_data_map_shared(ip);
	if (ip->i_df.if_nextents > 0)
		error = xfs_dir3_data_readahead(ip, 0, 0);
	xfs_iunlock(ip, mode);
	return error;
}

/*
 * Don't bother propagating errors.  We're just doing cleanup, and the caller
 * ignores the return value anyway.
 */
STATIC int
xfs_file_release(
	struct inode		*inode,
	struct file		*file)
{
	struct xfs_inode	*ip = XFS_I(inode);
	struct xfs_mount	*mp = ip->i_mount;

	/* this open file description is going away (see
	 * i_mxfs_open_n).  Before any early-return so the count cannot drift
	 * upward on a read-only/shutdown mount and pin a peer's reap. */
	if (atomic_read(&ip->i_mxfs_open_n) > 0)
		atomic_dec(&ip->i_mxfs_open_n);

	/*
	 * If this is a read-only mount or the file system has been shut down,
	 * don't generate I/O.
	 */
	if (xfs_is_readonly(mp) || xfs_is_shutdown(mp))
		return 0;

	/*
	 * v0.10.36 read-once demote: a read-only close of a PR-held clean
	 * regular file queues the DLM release so the PR grant does not
	 * linger to be BAST-stripped one-by-one by a later unlink storm
	 * (32-node dir_reuse rm: 31 lingering PR holders x serialized slot
	 * CAS = ~45ms per unlink).  Async and drain-free; the next local
	 * read re-acquires and revalidates like any BAST-evicted reader.
	 */
	/*  also hook WRITE-mode closes — the DLM layer
	 * routes read closes to the PR demote (2ms) and written-file closes
	 * to the delayed EX demote (ex_close_release_ms), so fresh files stop
	 * pinning their creator's EX and cross-node first readers claim a
	 * free slot (~1ms) instead of paying a 6ms on-demand handoff. */
	mxfs_dlm_close_release(ip);
	/* (design review audit C4): last close with a published open bit —
	 * clear it now instead of at evict, so a peer's deferred reap of a
	 * file we no longer hold open converges in seconds, not hours. */
	mxfs_dlm_open_last_close(ip);

	/*
	 * If we previously truncated this file and removed old data in the
	 * process, we want to initiate "early" writeout on the last close.
	 * This is an attempt to combat the notorious NULL files problem which
	 * is particularly noticeable from a truncate down, buffered (re-)write
	 * (delalloc), followed by a crash.  What we are effectively doing here
	 * is significantly reducing the time window where we'd otherwise be
	 * exposed to that problem.
	 */
	if (xfs_iflags_test_and_clear(ip, XFS_ITRUNCATED)) {
		xfs_iflags_clear(ip, XFS_EOFBLOCKS_RELEASED);
		if (ip->i_delayed_blks > 0)
			filemap_flush(inode->i_mapping);
	}

	/*
	 * XFS aggressively preallocates post-EOF space to generate contiguous
	 * allocations for writers that append to the end of the file.
	 *
	 * To support workloads that close and reopen the file frequently, these
	 * preallocations usually persist after a close unless it is the first
	 * close for the inode.  This is a tradeoff to generate tightly packed
	 * data layouts for unpacking tarballs or similar archives that write
	 * one file after another without going back to it while keeping the
	 * preallocation for files that have recurring open/write/close cycles.
	 *
	 * This heuristic is skipped for inodes with the append-only flag as
	 * that flag is rather pointless for inodes written only once.
	 *
	 * There is no point in freeing blocks here for open but unlinked files
	 * as they will be taken care of by the inactivation path soon.
	 *
	 * When releasing a read-only context, don't flush data or trim post-EOF
	 * blocks.  This avoids open/read/close workloads from removing EOF
	 * blocks that other writers depend upon to reduce fragmentation.
	 *
	 * Inodes on the zoned RT device never have preallocations, so skip
	 * taking the locks below.
	 */
	if (!inode->i_nlink ||
	    !(file->f_mode & FMODE_WRITE) ||
	    (ip->i_diflags & XFS_DIFLAG_APPEND) ||
	    xfs_is_zoned_inode(ip))
		return 0;

	/*
	 * If we can't get the iolock just skip truncating the blocks past EOF
	 * because we could deadlock with the mmap_lock otherwise. We'll get
	 * another chance to drop them once the last reference to the inode is
	 * dropped, so we'll never leak blocks permanently.
	 */
	if (!xfs_iflags_test(ip, XFS_EOFBLOCKS_RELEASED) &&
	    xfs_ilock_nowait(ip, XFS_IOLOCK_EXCL)) {
		if (xfs_can_free_eofblocks(ip) &&
		    !xfs_iflags_test_and_set(ip, XFS_EOFBLOCKS_RELEASED))
			xfs_free_eofblocks(ip);
		xfs_iunlock(ip, XFS_IOLOCK_EXCL);
	}

	return 0;
}

STATIC int
xfs_file_readdir(
	struct file	*file,
	struct dir_context *ctx)
{
	struct inode	*inode = file_inode(file);
	xfs_inode_t	*ip = XFS_I(inode);
	size_t		bufsize;
	int		error;

	/*
	 * The Linux API doesn't pass down the total size of the buffer
	 * we read into down to the filesystem.  With the filldir concept
	 * it's not needed for correct information, but the XFS dir2 leaf
	 * code wants an estimate of the buffer size to calculate it's
	 * readahead window and size the buffers used for mapping to
	 * physical blocks.
	 *
	 * Try to give it an estimate that's good enough, maybe at some
	 * point we can change the ->readdir prototype to include the
	 * buffer size.  For now we use the current glibc buffer size.
	 */
	bufsize = (size_t)min_t(loff_t, XFS_READDIR_BUFSIZE, ip->i_disk_size);

	/*
	 * Take ILOCK_SHARED so the MXFS DLM hook (in xfs_ilock) fires.
	 * Without this, shortform-dir readdir returns from xfs_readdir
	 * without ever taking ILOCK (xfs_dir2_readdir.c:537), so a
	 * peer's directory updates are never observed — the in-memory
	 * if_data is stale until something else reloads the inode.
	 * For non-shortform formats, xfs_readdir takes ILOCK_SHARED
	 * again via xfs_ilock_data_map_shared; nested ILOCK_SHARED is
	 * allowed and just bumps the DLM holder count.
	 */
	/*
	 * consumer-side eager dir-block refresh BEFORE the read.  If a
	 * peer modified this dir since our last refresh, drop all clean cached
	 * dir DATA blocks so xfs_readdir below refetches the peer's durable
	 * committed image (no-op single-node / unchanged dir).  Takes its own
	 * ILOCK_SHARED; done before the readdir lock so the read is a clean
	 * cache miss.
	 */
	/*
	 * 0.84.4: readdir is an audited fallible site — nothing dirty, no
	 * transaction, the VFS holds only this directory's i_rwsem.  The
	 * refresh's own cluster acquire may be refused (the master never
	 * acknowledged the request past the budget, or this task was killed),
	 * and then the listing fails here with nothing held and the refresh
	 * still pending for the next read.
	 */
	{
		extern int mxfs_dlm_dir_consumer_refresh_fallible(struct xfs_inode *);
		error = mxfs_dlm_dir_consumer_refresh_fallible(ip);
		if (error)
			return error;
	}

	/*
	 * 16/cawd ghost-dirent ROOT FIX: if a peer
	 * staled this dir (BAST/epoch arm -> i_dlm_stale), the reload MUST
	 * land BEFORE we take ILOCK_SHARED below — the DLM hook inside
	 * xfs_ilock arms mxfs_dlm_reload_inode, but the reload needs the
	 * ilock WRITE side and our own read hold makes it bail forever
	 * ("DLM reload BAIL ... rd_last=xfs_file_readdir" x256 captured),
	 * so readdir serves the stale inline body: a removed name stayed
	 * listed cluster-wide for minutes (stat=ENOENT, ls=present,
	 * drop_caches-immune — the pinned in-core SF fork never converges
	 * until some EX op reloads it).  Same bounded-blocking contract as
	 * the P95B/C lookup arms: reload clears i_dlm_stale on success,
	 * leaves it set on any bail.  No locks held here.  Gated on the
	 * flag so a coherent dir costs one test.
	 */
	if (ip->i_dlm_stale) {
		int p95d = 0;

		while (p95d++ < 200 && !xfs_is_shutdown(ip->i_mount)) {
			mxfs_dlm_reload_inode(ip, XFS_DIR3_FT_UNKNOWN, false);
			if (!ip->i_dlm_stale)
				break;
			ip->i_dlm_stale = true; ip->i_dlm_stale_src = 27;	/* keep armed across bails */
			msleep(10);
		}
		mxfs_probe_ratelimited(
			"mxfs: P95D-READDIR-WAIT ino=%llu resolved=%d rounds=%d fmt=%d\n",
			(unsigned long long)ip->i_ino,
			ip->i_dlm_stale ? 0 : 1, p95d,
			ip->i_df.if_format);
	}

	/*
	 * SELF-DEADLOCK FIX (instrumented, PROVEN by
	 * P73-ILOCK-STUCK ino=131 want=EX rd_held=1: find holds ILOCK_SHARED from
	 * here while xfs_readdir's xfs_ilock_data_map_shared wants ILOCK_EXCL):
	 * the old code unconditionally held ILOCK_SHARED across xfs_readdir on the
	 * assumption that xfs_readdir only re-takes ILOCK_SHARED (nested-shared is
	 * fine).  That is FALSE for a non-shortform dir whose data-fork extents are
	 * NOT loaded (need_iread=1, the state a peer-driven mxfs_dlm_reload_inode
	 * leaves behind via xfs_idestroy_fork + xfs_inode_from_disk): then
	 * xfs_ilock_data_map_shared takes ILOCK_EXCL, and upgrading SHARED->EXCL on
	 * the same rwsem by the same thread DEADLOCKS forever — wedging the hot
	 * shared dir (the zero_silent_loss verify-find hang; the BMBT reload also
	 * BAILs "i_lock contended" so need_iread never clears = permanent).
	 *
	 * Only SHORTFORM (LOCAL-format) readdir needs an outer lock: xfs_dir2_sf_
	 * getdents reads the inline if_data WITHOUT taking ILOCK, so we hold
	 * ILOCK_SHARED to fire the MXFS DLM coherency hook and stabilize if_data
	 * across the read — and shortform never loads extents, so it never wants
	 * EXCL (no self-deadlock).  For every other format xfs_readdir takes its
	 * OWN ILOCK (SHARED normally, EXCL when it must xfs_iread_extents), which
	 * already fires the DLM hook; holding an outer lock here only blocks that
	 * EXCL upgrade.  consumer_refresh() above already settled any peer reload.
	 */
	/*
	 * (docs/dir-sharding.md): a sharded parent's listing is the
	 * concatenation of its containers under the pin; the module takes the
	 * parent ILOCK_SHARED itself and applies the same per-format lock rule
	 * to each shard.  bufsize from the parent's (empty) size would be 0;
	 * use the readdir default so the shard leaf code gets a real window.
	 */
	if (mxfs_is_dirshard_parent(ip))
		return mxfs_dirshard_readdir(ip, ctx, XFS_READDIR_BUFSIZE);

	if (ip->i_df.if_format == XFS_DINODE_FMT_LOCAL) {
		/* 0.84.4: the shortform listing's only cluster acquire, and
		 * it may be refused like the others on this path. */
		if (ip->i_mount->m_mxfs_dlm) {
			extern int mxfs_ilock_fallible(struct xfs_inode *, uint);
			extern int mxfs_readdir_refused(struct xfs_inode *,
							const char *, int);
			error = mxfs_ilock_fallible(ip, XFS_ILOCK_SHARED);
			if (error)
				return mxfs_readdir_refused(ip, "sf", error);
		} else {
			xfs_ilock(ip, XFS_ILOCK_SHARED);
		}
		error = xfs_readdir(NULL, ip, ctx, bufsize);
		xfs_iunlock(ip, XFS_ILOCK_SHARED);
	} else {
		error = xfs_readdir(NULL, ip, ctx, bufsize);
	}
	return error;
}

STATIC loff_t
xfs_file_llseek(
	struct file	*file,
	loff_t		offset,
	int		whence)
{
	struct inode		*inode = file->f_mapping->host;

	if (xfs_is_shutdown(XFS_I(inode)->i_mount))
		return -EIO;

	switch (whence) {
	default:
		return generic_file_llseek(file, offset, whence);
	case SEEK_HOLE:
		offset = iomap_seek_hole(inode, offset, &xfs_seek_iomap_ops);
		break;
	case SEEK_DATA:
		offset = iomap_seek_data(inode, offset, &xfs_seek_iomap_ops);
		break;
	}

	if (offset < 0)
		return offset;
	return vfs_setpos(file, offset, inode->i_sb->s_maxbytes);
}

static inline vm_fault_t
xfs_dax_fault_locked(
	struct vm_fault		*vmf,
	unsigned int		order,
	bool			write_fault)
{
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)
	vm_fault_t		ret;
	unsigned long		pfn;

	if (!IS_ENABLED(CONFIG_FS_DAX)) {
		ASSERT(0);
		return VM_FAULT_SIGBUS;
	}
	ret = dax_iomap_fault(vmf, order, &pfn, NULL,
			(write_fault && !vmf->cow_page) ?
				&xfs_dax_write_iomap_ops :
				&xfs_read_iomap_ops);
	if (ret & VM_FAULT_NEEDDSYNC)
		ret = dax_finish_sync_fault(vmf, order, pfn);
	return ret;
#else
	pfn_t			pfn;
	vm_fault_t		ret;

	if (!IS_ENABLED(CONFIG_FS_DAX))
		return VM_FAULT_SIGBUS;
	ret = dax_iomap_fault(vmf, order, &pfn, NULL,
			(write_fault && !vmf->cow_page) ?
				&xfs_dax_write_iomap_ops :
				&xfs_read_iomap_ops);
	if (ret & VM_FAULT_NEEDDSYNC)
		ret = dax_finish_sync_fault(vmf, order, pfn);
	return ret;
#endif
}

static vm_fault_t
xfs_dax_read_fault(
	struct vm_fault		*vmf,
	unsigned int		order)
{
	struct xfs_inode	*ip = XFS_I(file_inode(vmf->vma->vm_file));
	vm_fault_t		ret;

	trace_xfs_read_fault(ip, order);

	xfs_ilock(ip, XFS_MMAPLOCK_SHARED);
	ret = xfs_dax_fault_locked(vmf, order, false);
	xfs_iunlock(ip, XFS_MMAPLOCK_SHARED);

	return ret;
}

/*
 * Locking for serialisation of IO during page faults. This results in a lock
 * ordering of:
 *
 * mmap_lock (MM)
 *   sb_start_pagefault(vfs, freeze)
 *     invalidate_lock (vfs/XFS_MMAPLOCK - truncate serialisation)
 *       page_lock (MM)
 *         i_lock (XFS - extent map serialisation)
 */
static vm_fault_t
__xfs_write_fault(
	struct vm_fault		*vmf,
	unsigned int		order,
	struct xfs_zone_alloc_ctx *ac)
{
	struct inode		*inode = file_inode(vmf->vma->vm_file);
	struct xfs_inode	*ip = XFS_I(inode);
	unsigned int		lock_mode = XFS_MMAPLOCK_SHARED;
	vm_fault_t		ret;
	int			error;

	trace_xfs_write_fault(ip, order);

	sb_start_pagefault(inode->i_sb);
	/*
	 * 0.84.21 (D-0958): the timestamp update's ILOCK_EXCL is the first
	 * request a write fault sends when its grant is gone; registered, so
	 * a request the live master never receipts refuses the fault (SIGBUS)
	 * instead of parking the task for ever under mmap_lock.
	 */
	error = mxfs_fault_update_time_fallible(vmf->vma->vm_file);
	if (unlikely(error)) {
		mxfs_fault_refused(ip, "timestamp", error);
		sb_end_pagefault(inode->i_sb);
		return VM_FAULT_SIGBUS;
	}

	/*
	 * Normally we only need the shared mmaplock, but if a reflink remap is
	 * in progress we take the exclusive lock to wait for the remap to
	 * finish before taking a write fault.
	 */
	xfs_ilock(ip, XFS_MMAPLOCK_SHARED);
	if (xfs_iflags_test(ip, XFS_IREMAPPING)) {
		xfs_iunlock(ip, XFS_MMAPLOCK_SHARED);
		xfs_ilock(ip, XFS_MMAPLOCK_EXCL);
		lock_mode = XFS_MMAPLOCK_EXCL;
	}

	if (IS_DAX(inode)) {
		ret = xfs_dax_fault_locked(vmf, order, true);
	} else {
		/*
		 * MXFS: counted EX hold across page_mkwrite — the write-fault
		 * flavor of the xfs_filemap_fault folio-lock vs inode-DLM
		 * inversion (iomap_page_mkwrite locks the folio, then
		 * iomap_begin takes ILOCK_EXCL -> cluster EX).  EX because
		 * that inner acquire needs EX.  MMAPLOCK above is the local
		 * invalidate_lock only; it counts nothing at the DLM.
		 * 0.84.21: the hold is a fallible boundary — no folio is
		 * locked yet and nothing is dirty, so a refusal ends the hook
		 * for a begin that installed nothing and answers SIGBUS.
		 */
		error = mxfs_dlm_ilock_begin_fallible(ip, MXFS_LOCK_EX);
		if (unlikely(error)) {
			mxfs_fault_refused(ip, "write-hold", error);
			ret = VM_FAULT_SIGBUS;
		} else {
			ret = mxfs_iomap_page_mkwrite(vmf,
					&xfs_buffered_write_iomap_ops, ac);
			mxfs_dlm_ilock_end(ip, MXFS_LOCK_EX);
		}
	}
	xfs_iunlock(ip, lock_mode);

	sb_end_pagefault(inode->i_sb);
	return ret;
}

static vm_fault_t
xfs_write_fault_zoned(
	struct vm_fault		*vmf,
	unsigned int		order)
{
	struct xfs_inode	*ip = XFS_I(file_inode(vmf->vma->vm_file));
	unsigned int		len = folio_size(page_folio(vmf->page));
	struct xfs_zone_alloc_ctx ac = { };
	int			error;
	vm_fault_t		ret;

	/*
	 * This could over-allocate as it doesn't check for truncation.
	 *
	 * But as the overallocation is limited to less than a folio and will be
	 * release instantly that's just fine.
	 */
	error = xfs_zoned_space_reserve(ip->i_mount,
			XFS_B_TO_FSB(ip->i_mount, len), 0, &ac);
	if (error < 0)
		return vmf_fs_error(error);
	ret = __xfs_write_fault(vmf, order, &ac);
	xfs_zoned_space_unreserve(ip->i_mount, &ac);
	return ret;
}

static vm_fault_t
xfs_write_fault(
	struct vm_fault		*vmf,
	unsigned int		order)
{
	if (xfs_is_zoned_inode(XFS_I(file_inode(vmf->vma->vm_file))))
		return xfs_write_fault_zoned(vmf, order);
	return __xfs_write_fault(vmf, order, NULL);
}

static inline bool
xfs_is_write_fault(
	struct vm_fault		*vmf)
{
	return (vmf->flags & FAULT_FLAG_WRITE) &&
	       (vmf->vma->vm_flags & VM_SHARED);
}

/*
 * D-WITHDRAWN-NODE-SERVES-STALE-MMAP-PAGES: a shut-down MeshXFS mount has
 * withdrawn, or is about to, and the survivors will fence it, replay its
 * journal slice and grant its resources to others.  read() is refused from
 * the shutdown on (xfs_file_read_iter), but a load through a resident mapping
 * takes no fault and asks nothing, so a process holding a MAP_SHARED mapping
 * went on reading the pages this node had cached while a survivor changed the
 * file.  The withdrawal rulings require the node's reads, loads through
 * resident mappings included, to end before the earliest moment survivors may
 * recover it (docs/rulings/silent-peer-death-under-the-stall-limit.md item 2,
 * docs/rulings/lock-network-partition-at-three-or-more-nodes.md condition 3).
 * Two halves, both behind withdraw_read_stop (default 1 = on; 0 = the
 * control, the behaviour before it, kept for an A/B):
 *   - every fault and fault-around on a shut-down mount is refused (SIGBUS,
 *     or nothing mapped), including a fault that found its folio before the
 *     shutdown and returns after it: that folio is released, never mapped;
 *   - the withdrawal zaps the page-table entries of every mapped regular file
 *     (mxfs_withdraw_stop_mappings) before it stops the heartbeat whose
 *     silence lets survivors recover this node, so the next load faults into
 *     the refusal.  Copies a process already made of a private mapping are
 *     its own data and stay (even_cows = 0).
 */
int mxfs_withdraw_read_stop = 1;
module_param_named(withdraw_read_stop, mxfs_withdraw_read_stop, int, 0644);
MODULE_PARM_DESC(withdraw_read_stop,
	"on a shut-down mount refuse page faults and zap every file mapping before the withdrawal stops the heartbeat (default 1 = on, 0 = the control)");
static atomic_t mxfs_withdraw_mmap_refused = ATOMIC_INIT(0);
module_param_named(withdraw_mmap_refused, mxfs_withdraw_mmap_refused.counter,
		   int, 0444);
MODULE_PARM_DESC(withdraw_mmap_refused,
	"faults and fault-arounds refused because the mount was shut down (withdraw_read_stop=1)");
static atomic_t mxfs_withdraw_read_stop_runs = ATOMIC_INIT(0);
module_param_named(withdraw_read_stop_runs, mxfs_withdraw_read_stop_runs.counter,
		   int, 0444);
MODULE_PARM_DESC(withdraw_read_stop_runs,
	"withdrawals that ran the mapping read stop");
static atomic_t mxfs_withdraw_read_stop_files = ATOMIC_INIT(0);
module_param_named(withdraw_read_stop_files, mxfs_withdraw_read_stop_files.counter,
		   int, 0444);
MODULE_PARM_DESC(withdraw_read_stop_files,
	"mapped regular files whose page-table entries a read stop zapped (first pass)");
/* faults and fault-arounds inside the MeshXFS handlers while the switch is on */
static atomic_t mxfs_mmap_fault_inflight = ATOMIC_INIT(0);
/* of them, the fault-arounds: they never wait on I/O, so they can be drained */
static atomic_t mxfs_mmap_mappages_inflight = ATOMIC_INIT(0);

/* the withdrawal's drain of the faults in flight, and its grace before the
 * second zap (mxfs_withdraw_stop_mappings) */
#define MXFS_WITHDRAW_FAULT_DRAIN_MS	1000
#define MXFS_WITHDRAW_MAP_GRACE_MS	20

/*
 * THE FAULT IN TRANSIT TO THE CORE'S MAPPING
 * (D-WITHDRAWAL-DOES-NOT-WAIT-FOR-READS-ALREADY-PAST-THE-SHUTDOWN-CHECK, sites
 * 2 and 3).
 *
 * A fault that passed its late shutdown check returns its folio locked, and
 * the core maps it after the handler has returned.  The withdrawal's drain
 * stops waiting at MXFS_WITHDRAW_FAULT_DRAIN_MS and its second zap follows
 * MXFS_WITHDRAW_MAP_GRACE_MS later, so a fault held longer anywhere between
 * that check and the core's mapping maps the folio after the last zap, and
 * every later load through it serves what this node cached while a survivor
 * changes the file.  Nothing in the kernel tells the handler when the core
 * has mapped, but one thing marks it exactly: the core maps a folio returned
 * locked and only then unlocks it, and nobody else can unlock a folio this
 * fault holds.  So the fault queues a waiter of its own on the folio's lock
 * bit before the late check (mxfs_fault_transit_begin), and the unlock that
 * ends the transit, mapped or given up, takes it off the transit list
 * (mxfs_fault_transit_end).  The withdrawal then waits for its mount's
 * transits to end, after its second zap, and zaps once more
 * (mxfs_withdraw_transit_stop): every folio a fault was carrying is mapped by
 * then, so the last zap takes it, and a fault that queues itself after the
 * withdrawal looked finds the shutdown at its late check, since the list's
 * lock orders the look before that check.  A transit still running after
 * MXFS_WITHDRAW_FAULT_DRAIN_MS is CPU work only (no I/O lies between the
 * check and the mapping), so the wait has no time bound; its task is sent
 * SIGKILL at that point, so a sleep the fault is held in ends and the
 * process, whose mapping this withdrawal is revoking, never runs again.  The
 * fault-arounds, which map under the folio lock too but never wait on I/O,
 * are drained to zero first.  A private mapping's write fault maps a copy of
 * its own, not the folio, and is not tracked.
 *
 * withdraw_fault_transit: 1 is the default: a fault parked inside the in-flight
 * count, or after leaving it and before the core mapped its folio, outlived the
 * drain and served the file's old copy after the survivor rewrote it with 0,
 * and was stopped before any such load with 1, twice each at both places on
 * one build.  0, the control, does none of it.  Only with withdraw_read_stop
 * on.
 */
/* both mechanisms count here: the folio waiter below, and the polled records
 * after it, which every kernel has */
static atomic_t mxfs_withdraw_transit_waited = ATOMIC_INIT(0);
module_param_named(withdraw_fault_transit_waited,
		   mxfs_withdraw_transit_waited.counter, int, 0444);
MODULE_PARM_DESC(withdraw_fault_transit_waited,
	"faults in transit a withdrawal waited for (withdraw_fault_transit, withdraw_fault_transit_poll or withdraw_mkwrite_transit)");
static atomic_t mxfs_withdraw_transit_killed = ATOMIC_INIT(0);
module_param_named(withdraw_fault_transit_killed,
		   mxfs_withdraw_transit_killed.counter, int, 0444);
MODULE_PARM_DESC(withdraw_fault_transit_killed,
	"tasks a withdrawal sent SIGKILL because their fault was still in transit after the drain");

/* one zap of every mapped regular file of the mount; how many it found */
static int mxfs_withdraw_zap_pass(struct super_block *sb);

#ifdef MXFS_HAVE_FOLIO_ADD_WAIT_QUEUE
int mxfs_withdraw_fault_transit = 1;
module_param_named(withdraw_fault_transit, mxfs_withdraw_fault_transit, int, 0644);
MODULE_PARM_DESC(withdraw_fault_transit,
	"with withdraw_read_stop, the withdrawal waits for every fault carrying a folio to the core's mapping and zaps after it (SIGKILL to one still running after the drain); 1 = on, the default; 0 = off");

struct mxfs_fault_transit {
	struct wait_page_queue	wpq;	/* on the folio's lock bit */
	struct list_head	list;	/* mxfs_fault_transits */
	struct super_block	*sb;
	struct task_struct	*task;	/* referenced */
	xfs_ino_t		ino;
	u64			t0_ns;
};
static LIST_HEAD(mxfs_fault_transits);
static DEFINE_SPINLOCK(mxfs_fault_transit_lock);

/*
 * The unlock of the folio: the core has mapped it, or given up on it, or the
 * fault itself let it go.  Runs under the folio waitqueue's lock with
 * interrupts off, from whoever unlocks; the caller keeps its own cursor, so
 * the entry may be freed here.
 */
static int
mxfs_fault_transit_end(
	wait_queue_entry_t	*wait,
	unsigned int		mode,
	int			sync,
	void			*arg)
{
	struct wait_page_queue	*wpq = container_of(wait, struct wait_page_queue,
						    wait);
	struct mxfs_fault_transit *ft = container_of(wpq,
					struct mxfs_fault_transit, wpq);
	unsigned long		flags;

	if (!wake_page_match(wpq, arg))
		return 0;
	list_del_init(&wait->entry);
	spin_lock_irqsave(&mxfs_fault_transit_lock, flags);
	list_del(&ft->list);
	spin_unlock_irqrestore(&mxfs_fault_transit_lock, flags);
	put_task_struct(ft->task);
	kfree(ft);
	return 0;
}

/* With the folio locked by this fault and not yet handed to the core. */
static int
mxfs_fault_transit_begin(
	struct vm_fault		*vmf,
	struct xfs_inode	*ip)
{
	struct folio		*folio = page_folio(vmf->page);
	struct mxfs_fault_transit *ft;
	unsigned long		flags;

	ft = kmalloc(sizeof(*ft), GFP_NOFS);
	if (!ft)
		return -ENOMEM;
	ft->wpq.folio = folio;
	ft->wpq.bit_nr = PG_locked;
	init_waitqueue_func_entry(&ft->wpq.wait, mxfs_fault_transit_end);
	ft->sb = VFS_I(ip)->i_sb;
	ft->task = get_task_struct(current);
	ft->ino = ip->i_ino;
	ft->t0_ns = ktime_get_ns();
	spin_lock_irqsave(&mxfs_fault_transit_lock, flags);
	list_add_tail(&ft->list, &mxfs_fault_transits);
	spin_unlock_irqrestore(&mxfs_fault_transit_lock, flags);
	/* only this fault can unlock the folio before this is queued */
	folio_add_wait_queue(folio, &ft->wpq.wait);
	return 0;
}

static bool
mxfs_fault_transit_on(
	struct vm_fault		*vmf)
{
	/* a private mapping's write fault maps a copy, not the folio */
	return READ_ONCE(mxfs_withdraw_fault_transit) &&
	       !((vmf->flags & FAULT_FLAG_WRITE) &&
		 !(vmf->vma->vm_flags & VM_SHARED));
}

/* Kill the tasks of this mount's transits still running; how many. */
static int
mxfs_withdraw_transit_kill(
	struct super_block	*sb)
{
	struct task_struct	*tasks[16];
	struct mxfs_fault_transit *ft;
	unsigned long		flags;
	int			n = 0, i;

	spin_lock_irqsave(&mxfs_fault_transit_lock, flags);
	list_for_each_entry(ft, &mxfs_fault_transits, list) {
		if (ft->sb != sb)
			continue;
		pr_warn("mxfs: P-WITHDRAW-TRANSIT-KILL ino=%llu pid=%d comm=%s age_ms=%llu -- this fault was still carrying a folio to the core's mapping after the drain; its process is sent SIGKILL, so it never loads through the mapping it is making\n",
			(unsigned long long)ft->ino, task_pid_nr(ft->task),
			ft->task->comm,
			(unsigned long long)((ktime_get_ns() - ft->t0_ns) /
					     NSEC_PER_MSEC));
		if (n < ARRAY_SIZE(tasks))
			tasks[n++] = get_task_struct(ft->task);
	}
	spin_unlock_irqrestore(&mxfs_fault_transit_lock, flags);
	for (i = 0; i < n; i++) {
		send_sig(SIGKILL, tasks[i], 1);
		put_task_struct(tasks[i]);
	}
	atomic_add(n, &mxfs_withdraw_transit_killed);
	return n;
}

/*
 * After the withdrawal's second zap: the fault-arounds drained, this mount's
 * transits ended, and one more zap of every mapping.  Every wait is on CPU
 * work alone.  Returns the files the last zap found mapped.
 */
static int
mxfs_withdraw_transit_stop(
	struct super_block	*sb,
	u64			suspend_by_ns)
{
	struct mxfs_fault_transit *ft;
	unsigned long		flags;
	u64			t0 = ktime_get_ns(), t1, now, next_note;
	int			n, max_n = 0, killed = 0, third;

	next_note = t0 + 5 * NSEC_PER_SEC;
	while (atomic_read(&mxfs_mmap_mappages_inflight) > 0) {
		now = ktime_get_ns();
		if (now >= next_note) {
			pr_warn("mxfs: P-WITHDRAW-TRANSIT-WAIT fault-arounds=%d waited_ms=%llu -- fault-arounds that entered before the shutdown are still mapping\n",
				atomic_read(&mxfs_mmap_mappages_inflight),
				(unsigned long long)((now - t0) / NSEC_PER_MSEC));
			next_note = now + 5 * NSEC_PER_SEC;
		}
		/* a suspension's stop is bounded and re-run (see the caller) */
		if (suspend_by_ns && now >= suspend_by_ns)
			return -1;
		msleep(1);
	}
	t1 = ktime_get_ns();
	next_note = t1 + 5 * NSEC_PER_SEC;
	for (;;) {
		n = 0;
		spin_lock_irqsave(&mxfs_fault_transit_lock, flags);
		list_for_each_entry(ft, &mxfs_fault_transits, list)
			if (ft->sb == sb)
				n++;
		spin_unlock_irqrestore(&mxfs_fault_transit_lock, flags);
		if (n > max_n)
			max_n = n;
		if (!n)
			break;
		now = ktime_get_ns();
		/* a suspension may end in a readmission: its stop kills nobody;
		 * it gives up after the drain and is run again (see the caller) */
		if (suspend_by_ns && now >= suspend_by_ns)
			return -1;
		if (!killed &&
		    now - t1 >= (u64)MXFS_WITHDRAW_FAULT_DRAIN_MS * NSEC_PER_MSEC)
			killed = mxfs_withdraw_transit_kill(sb);
		if (now >= next_note) {
			pr_warn("mxfs: P-WITHDRAW-TRANSIT-WAIT transits=%d waited_ms=%llu killed=%d -- faults carrying a folio to the core's mapping have not ended; the heartbeat keeps going until they do\n",
				n, (unsigned long long)((now - t1) / NSEC_PER_MSEC),
				killed);
			next_note = now + 5 * NSEC_PER_SEC;
		}
		msleep(10);
	}
	now = ktime_get_ns();
	atomic_add(max_n, &mxfs_withdraw_transit_waited);
	third = mxfs_withdraw_zap_pass(sb);
	pr_warn("mxfs: P-WITHDRAW-TRANSIT transits=%d killed=%d transit_wait_ms=%llu faultaround_wait_ms=%llu files_third=%d ms=%llu -- every fault that passed its late check before the shutdown has mapped or given up, and the mappings were zapped once more after it\n",
		max_n, killed,
		(unsigned long long)((now - t1) / NSEC_PER_MSEC),
		(unsigned long long)((t1 - t0) / NSEC_PER_MSEC), third,
		(unsigned long long)((ktime_get_ns() - t0) / NSEC_PER_MSEC));
	return third;
}

static bool
mxfs_withdraw_transit_armed(void)
{
	return READ_ONCE(mxfs_withdraw_fault_transit);
}
#else
/* no waiter of one's own on a folio's lock: the switch does not exist */
static inline bool
mxfs_fault_transit_on(struct vm_fault *vmf)
{
	return false;
}

static inline int
mxfs_fault_transit_begin(struct vm_fault *vmf, struct xfs_inode *ip)
{
	return 0;
}

static inline bool
mxfs_withdraw_transit_armed(void)
{
	return false;
}

static inline int
mxfs_withdraw_transit_stop(struct super_block *sb, u64 suspend_by_ns)
{
	return 0;
}
#endif

/*
 * THE FAULT IN TRANSIT, POLLED
 * (D-WITHDRAWAL-DOES-NOT-WAIT-FOR-READS-ALREADY-PAST-THE-SHUTDOWN-CHECK: sites
 * 2 and 3 on every kernel, and site 4).
 *
 * The waiter above needs folio_add_wait_queue, which the 6.17 and 7.0 kernels
 * of Proxmox VE 9 and Ubuntu 26.04 do not have, so there the fault sites had
 * no fix.  This follows the same transit with nothing from the kernel but the
 * task's own fault count.  A record is made while the fault holds its folio
 * locked and before the late shutdown check.  The core maps that folio, only
 * then unlocks it, and once the whole fault has returned it counts it on the
 * task (mm_account_fault: maj_flt or min_flt, for every fault that was neither
 * retried nor failed).  A task carries one fault at a time.  So a record has
 * ended once
 *   - its task's maj_flt + min_flt differ from their sum at the record's
 *     creation (this fault completed, or a later one did), or
 *   - its task is exiting, or
 *   - a newer record was made for the same task, or for the same folio (the
 *     newer record's fault holds that folio's lock, so this one let it go).
 * A fault that failed after taking its folio over and was not counted (out of
 * memory, a retry) faults again or dies, and ends its record either way.
 * The record holds a task reference and nothing of the folio: the folio's
 * address is compared, never followed.  A reference would make the cross-node
 * reload's invalidate_mapping_pages skip that folio for as long as the record
 * lived, and a clean stale page it skips is served to the next read.
 * Records are reaped at every new record, and a mount's at its kill_sb, when
 * nothing maps it and so no fault on it can be in transit.
 *
 * Read faults only, at ->fault.  A shared mapping's write fault unlocks the
 * folio ->fault returned and maps it after ->page_mkwrite, which returns it
 * locked again (do_shared_fault), so its transit is page_mkwrite's (site 4,
 * withdraw_mkwrite_transit).  A private mapping's write fault maps a copy.
 *
 * withdraw_fault_transit_poll: with withdraw_read_stop on, read faults are
 * followed this way, in place of withdraw_fault_transit's waiter where the
 * kernel has both.  1 is the default: on Ubuntu 26.04's 7.0 (no
 * folio_add_wait_queue, so no waiter; lapq_wtp5, 2026-11-08) a read fault
 * parked past the drain left the reader loading superseded data 8-11 times
 * after the survivor's write in 4 of 4 laps at 0, and the withdrawal killed
 * the reader before any such load in 4 of 4 at 1.  0 is the control.
 * withdraw_mkwrite_transit: with withdraw_read_stop on, page_mkwrite's locked
 * return is a record of its own, made before a late shutdown check there, so
 * a shared write fault cannot map this node's copy after the withdrawal's last
 * zap.  1 is the default: on Ubuntu 26.04's 7.0 (lapq_wtp5, 2026-11-08) a
 * shared write fault parked in page_mkwrite left the reader loading the
 * superseded copy 11 times after the survivor's write in one of two laps at 0
 * (the other died of SIGBUS first), and the withdrawal killed it before any
 * such load in both laps at 1.  0 is the control.
 * The withdrawal waits for this mount's records after the waiter's, sends
 * SIGKILL once to the tasks of those still open after
 * MXFS_WITHDRAW_FAULT_DRAIN_MS, and zaps once more when none is left.
 */
int mxfs_withdraw_fault_transit_poll = 1;
module_param_named(withdraw_fault_transit_poll, mxfs_withdraw_fault_transit_poll,
		   int, 0644);
MODULE_PARM_DESC(withdraw_fault_transit_poll,
	"with withdraw_read_stop, follow every read fault carrying a folio to the core's mapping by its task's fault count, on any kernel, in place of withdraw_fault_transit's waiter; the withdrawal waits for them (SIGKILL to one still open after the drain) and zaps after; 1 = on (default), 0 = off (the control)");
int mxfs_withdraw_mkwrite_transit = 1;
module_param_named(withdraw_mkwrite_transit, mxfs_withdraw_mkwrite_transit,
		   int, 0644);
MODULE_PARM_DESC(withdraw_mkwrite_transit,
	"with withdraw_read_stop, a shared write fault's page_mkwrite re-checks the shutdown with its folio locked and is a transit the withdrawal waits for; 1 = on (default), 0 = off (the control)");

struct mxfs_fault_poll {
	struct list_head	list;	/* mxfs_fault_polls */
	struct super_block	*sb;	/* compared, never followed */
	const void		*folio;	/* likewise */
	struct task_struct	*task;	/* referenced */
	unsigned long		flt0;	/* the task's maj_flt + min_flt at creation */
	xfs_ino_t		ino;
	u64			t0_ns;
	int			site;	/* 2: ->fault, 4: ->page_mkwrite */
};
static LIST_HEAD(mxfs_fault_polls);
static DEFINE_SPINLOCK(mxfs_fault_poll_lock);

static inline unsigned long
mxfs_task_faults(
	struct task_struct	*t)
{
	return READ_ONCE(t->maj_flt) + READ_ONCE(t->min_flt);
}

static bool
mxfs_fault_poll_ended(
	const struct mxfs_fault_poll *fp)
{
	return (READ_ONCE(fp->task->flags) & PF_EXITING) ||
	       mxfs_task_faults(fp->task) != fp->flt0;
}

/* Free the records the caller took off the list under its lock. */
static void
mxfs_fault_poll_free(
	struct list_head	*dead)
{
	struct mxfs_fault_poll	*fp, *n;

	list_for_each_entry_safe(fp, n, dead, list) {
		list_del(&fp->list);
		put_task_struct(fp->task);
		kfree(fp);
	}
}

static inline bool
mxfs_fault_poll_on(
	struct vm_fault		*vmf)
{
	return READ_ONCE(mxfs_withdraw_fault_transit_poll) &&
	       !(vmf->flags & FAULT_FLAG_WRITE);
}

/*
 * With the folio locked by this fault and not yet handed to the core: the
 * record, after every record that has ended is reaped.  NULL when none could
 * be allocated; the caller then gives the folio up.  Made under the list's
 * lock before the late shutdown check, so a withdrawal that looks at the list
 * after it sees it, and one that looked before set the shutdown that check
 * reads.
 */
static struct mxfs_fault_poll *
mxfs_fault_poll_begin(
	struct vm_fault		*vmf,
	struct xfs_inode	*ip,
	int			site)
{
	struct mxfs_fault_poll	*fp, *old, *n;
	LIST_HEAD(dead);

	fp = kmalloc(sizeof(*fp), GFP_NOFS);
	if (!fp)
		return NULL;
	fp->sb = VFS_I(ip)->i_sb;
	fp->folio = page_folio(vmf->page);
	fp->task = get_task_struct(current);
	fp->flt0 = mxfs_task_faults(current);
	fp->ino = ip->i_ino;
	fp->t0_ns = ktime_get_ns();
	fp->site = site;
	spin_lock(&mxfs_fault_poll_lock);
	list_for_each_entry_safe(old, n, &mxfs_fault_polls, list)
		if (old->task == current || old->folio == fp->folio ||
		    mxfs_fault_poll_ended(old))
			list_move(&old->list, &dead);
	list_add_tail(&fp->list, &mxfs_fault_polls);
	spin_unlock(&mxfs_fault_poll_lock);
	mxfs_fault_poll_free(&dead);
	return fp;
}

/*
 * The fault gives its folio up itself (refused by the late check, or out of
 * memory): its record ends here.  Nothing else frees it meanwhile: no other
 * fault can return this folio locked, and this task's count does not move
 * until its fault returns.
 */
static void
mxfs_fault_poll_drop(
	struct mxfs_fault_poll	*fp)
{
	spin_lock(&mxfs_fault_poll_lock);
	list_del(&fp->list);
	spin_unlock(&mxfs_fault_poll_lock);
	put_task_struct(fp->task);
	kfree(fp);
}

/* Is there anything for the withdrawal to wait for: a switch on, or a record
 * from when one was. */
static bool
mxfs_fault_poll_armed(void)
{
	bool			armed;

	if (READ_ONCE(mxfs_withdraw_fault_transit_poll) ||
	    READ_ONCE(mxfs_withdraw_mkwrite_transit))
		return true;
	spin_lock(&mxfs_fault_poll_lock);
	armed = !list_empty(&mxfs_fault_polls);
	spin_unlock(&mxfs_fault_poll_lock);
	return armed;
}

/*
 * How many of this mount's records are still open, every ended record reaped
 * on the way.  With kill, the tasks of the open ones are sent SIGKILL (at most
 * 16), added to *killed.
 */
static int
mxfs_fault_poll_open(
	struct super_block	*sb,
	bool			kill,
	int			*killed)
{
	struct task_struct	*tasks[16];
	struct mxfs_fault_poll	*fp, *n;
	LIST_HEAD(dead);
	int			open = 0, nt = 0, i;

	spin_lock(&mxfs_fault_poll_lock);
	list_for_each_entry_safe(fp, n, &mxfs_fault_polls, list) {
		if (mxfs_fault_poll_ended(fp)) {
			list_move(&fp->list, &dead);
			continue;
		}
		if (fp->sb != sb)
			continue;
		open++;
		if (!kill)
			continue;
		pr_warn("mxfs: P-WITHDRAW-TRANSIT-KILL ino=%llu pid=%d comm=%s site=%d age_ms=%llu mech=poll -- this fault was still carrying a folio to the core's mapping after the drain; its process is sent SIGKILL, so it never loads through the mapping it is making\n",
			(unsigned long long)fp->ino, task_pid_nr(fp->task),
			fp->task->comm, fp->site,
			(unsigned long long)((ktime_get_ns() - fp->t0_ns) /
					     NSEC_PER_MSEC));
		if (nt < ARRAY_SIZE(tasks))
			tasks[nt++] = get_task_struct(fp->task);
	}
	spin_unlock(&mxfs_fault_poll_lock);
	mxfs_fault_poll_free(&dead);
	for (i = 0; i < nt; i++) {
		send_sig(SIGKILL, tasks[i], 1);
		put_task_struct(tasks[i]);
	}
	if (nt) {
		atomic_add(nt, &mxfs_withdraw_transit_killed);
		*killed += nt;
	}
	return open;
}

/*
 * After the withdrawal's second zap (and the waiter's wait, where it ran): the
 * fault-arounds drained, this mount's records ended, and one more zap of
 * every mapping.  Every wait is on CPU work alone, as in the waiter's.
 * Returns the files the last zap found mapped.
 */
static int
mxfs_withdraw_poll_stop(
	struct super_block	*sb,
	u64			suspend_by_ns)
{
	u64			t0 = ktime_get_ns(), t1, now, next_note;
	int			n, max_n = 0, killed = 0, last;
	bool			kill_sent = false;

	next_note = t0 + 5 * NSEC_PER_SEC;
	while (atomic_read(&mxfs_mmap_mappages_inflight) > 0) {
		now = ktime_get_ns();
		if (now >= next_note) {
			pr_warn("mxfs: P-WITHDRAW-TRANSIT-WAIT fault-arounds=%d waited_ms=%llu mech=poll -- fault-arounds that entered before the shutdown are still mapping\n",
				atomic_read(&mxfs_mmap_mappages_inflight),
				(unsigned long long)((now - t0) / NSEC_PER_MSEC));
			next_note = now + 5 * NSEC_PER_SEC;
		}
		if (suspend_by_ns && now >= suspend_by_ns)
			return -1;
		msleep(1);
	}
	t1 = ktime_get_ns();
	next_note = t1 + 5 * NSEC_PER_SEC;
	for (;;) {
		bool	kill;

		now = ktime_get_ns();
		/* a suspension's stop kills nobody (see the waiter's) */
		kill = !suspend_by_ns && !kill_sent &&
		       now - t1 >= (u64)MXFS_WITHDRAW_FAULT_DRAIN_MS * NSEC_PER_MSEC;
		n = mxfs_fault_poll_open(sb, kill, &killed);
		if (kill)
			kill_sent = true;
		if (n > max_n)
			max_n = n;
		if (!n)
			break;
		if (suspend_by_ns && now >= suspend_by_ns)
			return -1;
		if (now >= next_note) {
			pr_warn("mxfs: P-WITHDRAW-TRANSIT-WAIT transits=%d waited_ms=%llu killed=%d mech=poll -- faults carrying a folio to the core's mapping have not ended; the heartbeat keeps going until they do\n",
				n, (unsigned long long)((now - t1) / NSEC_PER_MSEC),
				killed);
			next_note = now + 5 * NSEC_PER_SEC;
		}
		msleep(10);
	}
	now = ktime_get_ns();
	atomic_add(max_n, &mxfs_withdraw_transit_waited);
	last = mxfs_withdraw_zap_pass(sb);
	pr_warn("mxfs: P-WITHDRAW-TRANSIT transits=%d killed=%d transit_wait_ms=%llu faultaround_wait_ms=%llu files_third=%d ms=%llu mech=poll -- every fault that passed its late check before the shutdown has mapped or given up, and the mappings were zapped once more after it\n",
		max_n, killed,
		(unsigned long long)((now - t1) / NSEC_PER_MSEC),
		(unsigned long long)((t1 - t0) / NSEC_PER_MSEC), last,
		(unsigned long long)((ktime_get_ns() - t0) / NSEC_PER_MSEC));
	return last;
}

/* A mount's kill_sb: nothing maps it, so none of its records is open. */
void
mxfs_fault_poll_sb_gone(
	struct super_block	*sb)
{
	struct mxfs_fault_poll	*fp, *n;
	LIST_HEAD(dead);

	spin_lock(&mxfs_fault_poll_lock);
	list_for_each_entry_safe(fp, n, &mxfs_fault_polls, list)
		if (fp->sb == sb || mxfs_fault_poll_ended(fp))
			list_move(&fp->list, &dead);
	spin_unlock(&mxfs_fault_poll_lock);
	mxfs_fault_poll_free(&dead);
}

/* The module's unload, after every mount's kill_sb. */
void
mxfs_fault_poll_exit(void)
{
	LIST_HEAD(dead);

	spin_lock(&mxfs_fault_poll_lock);
	list_splice_init(&mxfs_fault_polls, &dead);
	spin_unlock(&mxfs_fault_poll_lock);
	mxfs_fault_poll_free(&dead);
}

/*
 * A shut-down mount, or (dl_auth_deep_suspend) one whose authority has closed
 * and whose shutdown has not landed yet: a fault parked at the authority gate
 * that the close lets go must not map a folio this node cached before a peer's
 * replay (mxfs_authority_closed_refuses).  Both reads are atomic, so
 * fault-around asks it under rcu_read_lock.
 */
static inline bool
mxfs_mmap_refused(
	struct xfs_inode	*ip)
{
	return ip->i_mount->m_mxfs_dlm &&
	       (xfs_is_shutdown(ip->i_mount) ||
		mxfs_mount_auth_closed(ip->i_mount));
}

/*
 * dl_auth_suspend_readstop: the authority is suspended under
 * dl_auth_deep_suspend.  Unlike a shutdown, this may end in a readmission, so
 * a fault is held, not refused: it waits at the authority gate on entry, a
 * folio found before the suspension and returned after it is released and the
 * access retried (VM_FAULT_NOPAGE), and fault-around maps nothing.
 */
static atomic_t mxfs_suspend_mmap_held = ATOMIC_INIT(0);
module_param_named(suspend_mmap_held, mxfs_suspend_mmap_held.counter, int, 0444);
MODULE_PARM_DESC(suspend_mmap_held,
	"faults that found the authority suspended (dl_auth_suspend_readstop): held at the gate, or their folio released and the access retried");

static inline bool
mxfs_mmap_held(
	struct xfs_inode	*ip)
{
	return ip->i_mount->m_mxfs_dlm && mxfs_mount_mmap_held(ip->i_mount);
}

static void
mxfs_mmap_held_note(
	struct xfs_inode	*ip,
	const char		*site)
{
	atomic_inc(&mxfs_suspend_mmap_held);
	pr_warn_ratelimited(
	    "mxfs: P-MMAP-HELD-SUSPENDED ino=%llu site=%s comm=%s -- this node's authority is suspended (dl_auth_deep_suspend): a load through a mapping waits for the readmission instead of being served from this node's cache\n",
		(unsigned long long)ip->i_ino, site, current->comm);
}

static void
mxfs_mmap_refused_note(
	struct xfs_inode	*ip,
	const char		*site)
{
	atomic_inc(&mxfs_withdraw_mmap_refused);
	pr_warn_ratelimited(
	    "mxfs: P-MMAP-REFUSED-SHUTDOWN ino=%llu site=%s comm=%s -- the mount is shut down and withdrawing: a load through a mapping is refused (SIGBUS) instead of served from this node's cache\n",
		(unsigned long long)ip->i_ino, site, current->comm);
}

static vm_fault_t
xfs_filemap_fault_body(
	struct vm_fault		*vmf)
{
	struct inode		*inode = file_inode(vmf->vma->vm_file);
	struct xfs_inode	*ip = XFS_I(inode);
	vm_fault_t		ret;

	/* no fault may fill pages from a poisoned dead incarnation's
	 * stale bmap; SIGBUS is the mmap-path shape of -ESTALE
	 * (D-INCARN-STALE-SHELL-UNGATED-FILE-READS-512) */
	if (mxfs_inode_incarn_estale(ip))
		return VM_FAULT_SIGBUS;
	mxfs_dbg_incarn_racewin(ip, "fault");

	/* DAX can shortcut the normal fault path on write faults! */
	if (IS_DAX(inode)) {
		if (xfs_is_write_fault(vmf))
			return xfs_write_fault(vmf, 0);
		return xfs_dax_read_fault(vmf, 0);
	}

	trace_xfs_read_fault(ip, 0);

	/*
	 * MXFS: counted cluster-ilock hold (PR) across the whole fault.
	 *
	 * filemap_fault adds folios to the page cache LOCKED, then calls
	 * ->readahead / ->read_folio, whose iomap_begin takes
	 * xfs_ilock(ILOCK_SHARED) -> the per-inode cluster DLM.  Without an
	 * outer counted hold, that inner acquire can sleep waiting for this
	 * inode's own bast drain — while the drain sits in
	 * invalidate_inode_pages2 -> __folio_lock on a folio THIS task
	 * already locked.  Mutual wait, permanent (test20 2026-07-18,
	 * mmap_coherency 32/cawd: python3 in P73-WAITSTALL
	 * state=DEMOTING work_busy=RUNNING forever vs mxfs-ino-bast kworker
	 * in folio_wait_bit_common; relatime atime-EX BASTs supplied the
	 * demotes).  The buffered-read syscall path is immune only because
	 * xfs_file_buffered_read counts a DLM hold via IOLOCK_SHARED before
	 * any folio lock; do the same here.  DLM hold ONLY — taking i_rwsem
	 * inside a fault would invert against write()'s rwsem->mmap_lock
	 * ordering.  With the hold counted, the inner acquire nests via the
	 * FIX-1 nested-hold arms and the bast release re-arms at its
	 * holders!=0 gate until the fault finishes; ilock_end's 1->0 refire
	 * then drives the deferred release.  Readahead folios still in
	 * flight when we drop the hold unlock at bio completion — I/O-bound,
	 * DLM-independent — so the drain's invalidate only ever waits a
	 * bounded time on them.
	 */
	/* 0.84.21 (D-0958): the hold is a fallible boundary — no folio is
	 * locked yet; a refused acquire answers SIGBUS instead of parking the
	 * task under mmap_lock for ever. */
	{
		int error = mxfs_dlm_ilock_begin_fallible(ip, MXFS_LOCK_PR);

		if (unlikely(error)) {
			mxfs_fault_refused(ip, "read-hold", error);
			return VM_FAULT_SIGBUS;
		}
	}
	/* 0.89.0 (D-0977): re-check under the hold — the acquire may have
	 * poisoned the shell (platter names another incarnation). */
	if (mxfs_inode_incarn_estale(ip)) {
		mxfs_dlm_ilock_end(ip, MXFS_LOCK_PR);
		return VM_FAULT_SIGBUS;
	}
	ret = filemap_fault(vmf);
	mxfs_dlm_ilock_end(ip, MXFS_LOCK_PR);
	return ret;
}

/*
 * The read stop's fault half (see mxfs_withdraw_read_stop).  The switch is
 * read once: a fault that entered with it on leaves the in-flight count it
 * entered, whatever the switch does meanwhile.
 */
static vm_fault_t
xfs_filemap_fault(
	struct vm_fault		*vmf)
{
	struct xfs_inode	*ip = XFS_I(file_inode(vmf->vma->vm_file));
	struct mxfs_fault_poll	*fp = NULL;
	vm_fault_t		ret;
	bool			transit, poll;

	if (!READ_ONCE(mxfs_withdraw_read_stop))
		return xfs_filemap_fault_body(vmf);
	/* dl_auth_suspend_readstop: wait out a suspension before entering the
	 * in-flight count, so the read stop's drain never waits on this */
	if (mxfs_mmap_held(ip)) {
		mxfs_mmap_held_note(ip, "fault");
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 5, 0)
		/*
		 * A suspension can last as long as the storage stall it rides.
		 * Parked here, the fault holds the mm's fault lock: one queued
		 * mmap_write_lock (munmap, mmap, brk on another thread) then
		 * blocks every reader of that mm, /proc/<pid>/cmdline included.
		 * Where the core allows it, the lock is dropped before the wait
		 * (the file pinned, so the inode stays) and the fault retried.
		 */
		if ((vmf->flags & FAULT_FLAG_ALLOW_RETRY) &&
		    !(vmf->flags & FAULT_FLAG_RETRY_NOWAIT)) {
			struct file	*file = get_file(vmf->vma->vm_file);

			release_fault_lock(vmf);
			mxfs_mount_auth_gate(ip->i_mount, "fault");
			fput(file);
			return VM_FAULT_RETRY;
		}
#endif
		mxfs_mount_auth_gate(ip->i_mount, "fault");
	}
	/* one mechanism per fault: the polled record where its switch is on */
	poll = mxfs_fault_poll_on(vmf);
	transit = !poll && mxfs_fault_transit_on(vmf);
	atomic_inc(&mxfs_mmap_fault_inflight);
	smp_mb__after_atomic();
	if (mxfs_mmap_refused(ip)) {
		mxfs_mmap_refused_note(ip, "fault");
		ret = VM_FAULT_SIGBUS;
	} else {
		ret = xfs_filemap_fault_body(vmf);
		/*
		 * withdraw_fault_transit: from here to the folio's unlock this
		 * fault carries it to the core's mapping.  Queued before the
		 * late check below, under the transit list's lock: a
		 * withdrawal that looks at the list after this sees it, and
		 * one that looked before set the shutdown that check reads.
		 */
		if ((ret & VM_FAULT_LOCKED) && transit &&
		    mxfs_fault_transit_begin(vmf, ip)) {
			struct folio	*folio = page_folio(vmf->page);

			folio_unlock(folio);
			folio_put(folio);
			ret = VM_FAULT_OOM;
		}
		/*
		 * withdraw_fault_transit_poll: the same transit, followed by
		 * the task's fault count; the record is made before the late
		 * check below, under the record list's lock, for the same
		 * reason as the waiter.
		 */
		if ((ret & VM_FAULT_LOCKED) && poll) {
			fp = mxfs_fault_poll_begin(vmf, ip, 2);
			if (!fp) {
				struct folio	*folio = page_folio(vmf->page);

				folio_unlock(folio);
				folio_put(folio);
				ret = VM_FAULT_OOM;
			}
		}
		/*
		 * Found before the shutdown, back after it: filemap_fault
		 * returns its folio locked for the caller to map.  Release it
		 * instead; nothing has been mapped yet.
		 */
		if ((ret & VM_FAULT_LOCKED) && mxfs_mmap_refused(ip)) {
			struct folio	*folio = page_folio(vmf->page);

			/* nothing will be mapped: no transit, no record */
			if (fp)
				mxfs_fault_poll_drop(fp);
			folio_unlock(folio);
			folio_put(folio);
			mxfs_mmap_refused_note(ip, "fault-late");
			ret = VM_FAULT_SIGBUS;
		} else if ((ret & VM_FAULT_LOCKED) && mxfs_mmap_held(ip)) {
			struct folio	*folio = page_folio(vmf->page);

			/* found before the suspension, back during it: nothing
			 * is mapped, and the retried access waits at the gate */
			if (fp)
				mxfs_fault_poll_drop(fp);
			folio_unlock(folio);
			folio_put(folio);
			mxfs_mmap_held_note(ip, "fault-late");
			ret = VM_FAULT_NOPAGE;
		} else if (ret & VM_FAULT_LOCKED) {
			/* TEST ONLY (dbg_withdraw_read_park site 2): past the late
			 * re-check, still counted in flight */
			mxfs_dbg_read_park_at(ip, 2);
		}
	}
	smp_mb__before_atomic();
	atomic_dec(&mxfs_mmap_fault_inflight);
	/* TEST ONLY (dbg_withdraw_read_park site 3): out of the count, before the
	 * core maps the folio returned locked */
	if (ret & VM_FAULT_LOCKED)
		mxfs_dbg_read_park_at(ip, 3);
	return ret;
}

/*
 * Fault-around maps folios already in the page cache without calling
 * ->fault, so on a shut-down mount it maps nothing and the fault goes on to
 * xfs_filemap_fault, which refuses.
 */
static vm_fault_t
xfs_filemap_map_pages(
	struct vm_fault		*vmf,
	pgoff_t			start_pgoff,
	pgoff_t			end_pgoff)
{
	struct xfs_inode	*ip = XFS_I(file_inode(vmf->vma->vm_file));
	vm_fault_t		ret = 0;

	if (!READ_ONCE(mxfs_withdraw_read_stop))
		return filemap_map_pages(vmf, start_pgoff, end_pgoff);
	atomic_inc(&mxfs_mmap_fault_inflight);
	atomic_inc(&mxfs_mmap_mappages_inflight);
	smp_mb__after_atomic();
	/* under rcu_read_lock (do_fault_around): the non-evaluating question,
	 * which neither suspends nor closes the authority, so takes no lock */
	if (!mxfs_mmap_refused(ip) && !mxfs_mount_mmap_held_now(ip->i_mount))
		ret = filemap_map_pages(vmf, start_pgoff, end_pgoff);
	smp_mb__before_atomic();
	atomic_dec(&mxfs_mmap_mappages_inflight);
	atomic_dec(&mxfs_mmap_fault_inflight);
	return ret;
}

/*
 * The read stop's withdrawal half (see mxfs_withdraw_read_stop): zap the
 * page-table entries of every mapped regular file of the mount, wait a
 * bounded time for faults that were inside the handlers to leave them, and
 * zap again, so a fault that mapped a folio found before the shutdown while
 * the first pass ran is caught by the second.  Called by the withdrawal work
 * before it stops the heartbeat.  It waits on nothing a dead path can hold:
 * unmap_mapping_range takes i_mmap_rwsem and page-table locks, never a folio
 * lock and never I/O, and the drain is bounded.  (The two bounds are defined
 * above the fault handlers, which the transit wait shares.)
 */

/*
 * The zap pass's reference on an inode is never the last one while the file is
 * mapped, but the mapping can go away while the pass holds it.  Dropping the
 * last reference to an unlinked inode evicts it, and eviction waits on folio
 * locks held by reads stuck in the very storage stall a suspension rides: the
 * withdraw thread would never come back to finish the stop or report it.  So a
 * last reference is dropped on a workqueue instead; xfs_kill_sb waits for those
 * (mxfs_zap_iput_drain) before the superblock's inodes are evicted.
 */
struct mxfs_zap_iput_work {
	struct work_struct	work;
	struct inode		*inode;
};

static atomic_t mxfs_zap_iput_pending = ATOMIC_INIT(0);

static void
mxfs_zap_iput_fn(
	struct work_struct	*w)
{
	struct mxfs_zap_iput_work *z =
		container_of(w, struct mxfs_zap_iput_work, work);

	iput(z->inode);
	kfree(z);
	if (atomic_dec_and_test(&mxfs_zap_iput_pending))
		wake_up_var(&mxfs_zap_iput_pending);
}

static void
mxfs_zap_iput(
	struct inode		*inode)
{
	struct mxfs_zap_iput_work *z;

	if (!inode)
		return;
	/* not the last reference: what iput would do, without its final step */
	if (atomic_add_unless(&inode->i_count, -1, 1))
		return;
	z = kmalloc(sizeof(*z), GFP_NOFS);
	if (!z) {
		iput(inode);
		return;
	}
	INIT_WORK(&z->work, mxfs_zap_iput_fn);
	z->inode = inode;
	atomic_inc(&mxfs_zap_iput_pending);
	queue_work(system_unbound_wq, &z->work);
}

void
mxfs_zap_iput_drain(void)
{
	wait_var_event(&mxfs_zap_iput_pending,
		       atomic_read(&mxfs_zap_iput_pending) == 0);
}

static int
mxfs_withdraw_zap_pass(
	struct super_block	*sb)
{
	struct inode		*inode, *toput = NULL;
	int			n = 0;

	spin_lock(&sb->s_inode_list_lock);
	list_for_each_entry(inode, &sb->s_inodes, i_sb_list) {
		if (!S_ISREG(inode->i_mode) || !mapping_mapped(inode->i_mapping))
			continue;
		if (!igrab(inode))
			continue;
		spin_unlock(&sb->s_inode_list_lock);
		unmap_mapping_range(inode->i_mapping, 0, 0, 0);
		n++;
		/* the reference held keeps this inode on the list we resume */
		mxfs_zap_iput(toput);
		toput = inode;
		cond_resched();
		spin_lock(&sb->s_inode_list_lock);
	}
	spin_unlock(&sb->s_inode_list_lock);
	mxfs_zap_iput(toput);
	return n;
}

static bool mxfs_stop_mappings_run(struct super_block *sb, bool suspend);

void
mxfs_withdraw_stop_mappings(
	struct xfs_mount	*mp)
{
	if (!READ_ONCE(mxfs_withdraw_read_stop) || !mp->m_super)
		return;
	(void)mxfs_stop_mappings_run(mp->m_super, false);
}

/*
 * dl_auth_suspend_readstop: the authority suspended under dl_auth_deep_suspend,
 * a reserve's worth of time before any peer may declare this node and replay
 * its slice.  The same passes as the withdrawal's; the late checks they rely on
 * find the suspension (mxfs_mmap_held) as the withdrawal's find the shutdown,
 * and a readmission before they finish only costs the zapped mappings a fault.
 */
static atomic_t mxfs_suspend_read_stop_runs = ATOMIC_INIT(0);
module_param_named(suspend_read_stop_runs, mxfs_suspend_read_stop_runs.counter,
		   int, 0444);
MODULE_PARM_DESC(suspend_read_stop_runs,
	"suspensions that ran the mapping read stop (dl_auth_suspend_readstop)");

/*
 * Returns 1 when faults that passed their late check before the suspension were
 * still carrying a folio to a mapping when the stop gave up (it kills nobody: a
 * suspension may end in a readmission), so the stop is owed again
 * (mxfs_authority_readstop_incomplete); 0 when it is done; -1 when it did not
 * run at all (withdraw_read_stop=0, or no super yet), which must not count as
 * done: nothing was zapped, and a suspension that went deep on it would leave
 * resident mappings serving cached bytes after a peer replays.
 */
int
mxfs_suspend_stop_mappings(
	void			*data)
{
	struct xfs_mount	*mp = data;

	if (!mp || !READ_ONCE(mxfs_withdraw_read_stop) || !mp->m_super)
		return -1;
	atomic_inc(&mxfs_suspend_read_stop_runs);
	return mxfs_stop_mappings_run(mp->m_super, true) ? 0 : 1;
}

/* false only for a suspension's stop that gave up on a fault in transit */
static bool
mxfs_stop_mappings_run(
	struct super_block	*sb,
	bool			suspend)
{
	u64			t0 = ktime_get_ns();
	/* a suspension's whole run, every wait in it, ends by one deadline:
	 * MXFS_AUTH_READSTOP_RUN_MS (dlm/disklock.c) re-arms it only with
	 * this much and the zaps left before revalidate_by */
	u64			by = suspend ? t0 + (u64)MXFS_WITHDRAW_FAULT_DRAIN_MS *
					    NSEC_PER_MSEC : 0;
	int			first, second, infl0, infl1, waited = 0;
	bool			done = true;

	infl0 = atomic_read(&mxfs_mmap_fault_inflight);
	first = mxfs_withdraw_zap_pass(sb);
	while ((infl1 = atomic_read(&mxfs_mmap_fault_inflight)) > 0 &&
	       waited < MXFS_WITHDRAW_FAULT_DRAIN_MS) {
		msleep(10);
		waited += 10;
	}
	/* a fault leaves the handler before the core maps what it returned */
	msleep(MXFS_WITHDRAW_MAP_GRACE_MS);
	second = mxfs_withdraw_zap_pass(sb);
	/* withdraw_fault_transit: the faults still carrying a folio to the
	 * core's mapping, waited for, and a last zap after them */
	if (mxfs_withdraw_transit_armed() &&
	    mxfs_withdraw_transit_stop(sb, by) < 0)
		done = false;
	/* withdraw_fault_transit_poll and withdraw_mkwrite_transit: the polled
	 * records, waited for after the waiter's, and a last zap after them */
	if (done && mxfs_fault_poll_armed() &&
	    mxfs_withdraw_poll_stop(sb, by) < 0)
		done = false;
	if (suspend) {
		pr_warn("mxfs: P-SUSPEND-READSTOP files=%d files_second=%d inflight_at_start=%d inflight_left=%d drained_ms=%d ms=%llu complete=%d -- the authority suspended (dl_auth_deep_suspend): every mapping of a regular file zapped before any peer may declare this node; a load through one now waits for the readmission%s\n",
			first, second, infl0, infl1, waited,
			(unsigned long long)((ktime_get_ns() - t0) / NSEC_PER_MSEC),
			done ? 1 : 0,
			done ? "" : " (a fault was still carrying a folio to a mapping; nobody is killed and the stop runs again)");
		return done;
	}
	atomic_inc(&mxfs_withdraw_read_stop_runs);
	atomic_add(first, &mxfs_withdraw_read_stop_files);
	pr_warn("mxfs: P-WITHDRAW-READSTOP files=%d files_second=%d inflight_at_start=%d inflight_left=%d drained_ms=%d ms=%llu -- every mapping of a regular file zapped before the heartbeat stops; a load through one now faults and is refused\n",
		first, second, infl0, infl1, waited,
		(unsigned long long)((ktime_get_ns() - t0) / NSEC_PER_MSEC));
	return true;
}

/*
 * TEST ONLY: the reproducer of
 * D-WITHDRAWAL-DOES-NOT-WAIT-FOR-READS-ALREADY-PAST-THE-SHUTDOWN-CHECK
 * (tests/withdrawn_mmap_lap.sh PARK=read|fault-in|fault-out).  Parks one read
 * or fault of one inode, at one site past its shutdown check, for a set time,
 * so the mount can shut down, withdraw and be recovered by a survivor while
 * it is parked.  Sites:
 *   1  xfs_read_iomap_begin: the extent mapping taken, its bio next (not a
 *      FIEMAP report, which takes the same mapping)
 *   2  xfs_filemap_fault: past its late shutdown re-check and still counted
 *      in flight, so the withdrawal's drain waits for it, at most
 *      MXFS_WITHDRAW_FAULT_DRAIN_MS
 *   3  xfs_filemap_fault: past the late re-check and out of the count,
 *      before the core maps the folio the fault returns
 *   4  xfs_filemap_page_mkwrite: its folio returned locked for the core to
 *      map writable, past the late check withdraw_mkwrite_transit adds (with
 *      the switch at 0 there is no such check, and the park is the defect's)
 * dbg_withdraw_read_park_ino names the inode.  One park per arming: the knob
 * goes back to 0 as it fires.  The sleep is interruptible (a signal ends it)
 * and at most 100 s.  0, the default, parks nothing.
 */
int mxfs_dbg_withdraw_read_park;
module_param_named(dbg_withdraw_read_park, mxfs_dbg_withdraw_read_park, int, 0644);
MODULE_PARM_DESC(dbg_withdraw_read_park,
	"TEST ONLY: park the next read (1: its mapping taken, bio next) or fault (2: past the late shutdown re-check, counted in flight; 3: past it and out of the count; 4: page_mkwrite's locked return) of dbg_withdraw_read_park_ino for dbg_withdraw_read_park_ms; one park per arming; 0 = off (default)");
static unsigned long long mxfs_dbg_withdraw_read_park_ino;
module_param_named(dbg_withdraw_read_park_ino, mxfs_dbg_withdraw_read_park_ino,
		   ullong, 0644);
MODULE_PARM_DESC(dbg_withdraw_read_park_ino,
	"TEST ONLY: the inode dbg_withdraw_read_park parks");
static unsigned int mxfs_dbg_withdraw_read_park_ms = 60000;
module_param_named(dbg_withdraw_read_park_ms, mxfs_dbg_withdraw_read_park_ms,
		   uint, 0644);
MODULE_PARM_DESC(dbg_withdraw_read_park_ms,
	"TEST ONLY: how long dbg_withdraw_read_park parks, in ms (at most 100000)");

void
mxfs_dbg_read_park_at(
	struct xfs_inode	*ip,
	int			site)
{
	unsigned int		ms;
	unsigned long		left;
	u64			t0;

	if (likely(READ_ONCE(mxfs_dbg_withdraw_read_park) != site) ||
	    READ_ONCE(mxfs_dbg_withdraw_read_park_ino) != ip->i_ino ||
	    cmpxchg(&mxfs_dbg_withdraw_read_park, site, 0) != site)
		return;
	ms = min_t(unsigned int, READ_ONCE(mxfs_dbg_withdraw_read_park_ms), 100000);
	pr_warn("mxfs: P-DBG-READ-PARK begin site=%d ino=%llu ms=%u shutdown=%d pid=%d comm=%s -- TEST ONLY: a read or fault parked past its shutdown check\n",
		site, (unsigned long long)ip->i_ino, ms,
		xfs_is_shutdown(ip->i_mount) ? 1 : 0, current->pid, current->comm);
	t0 = ktime_get_ns();
	left = msleep_interruptible(ms);
	pr_warn("mxfs: P-DBG-READ-PARK end site=%d ino=%llu slept_ms=%llu left_ms=%lu shutdown=%d pid=%d comm=%s\n",
		site, (unsigned long long)ip->i_ino,
		(unsigned long long)((ktime_get_ns() - t0) / NSEC_PER_MSEC), left,
		xfs_is_shutdown(ip->i_mount) ? 1 : 0, current->pid, current->comm);
}

static vm_fault_t
xfs_filemap_huge_fault(
	struct vm_fault		*vmf,
	unsigned int		order)
{
	if (!IS_DAX(file_inode(vmf->vma->vm_file)))
		return VM_FAULT_FALLBACK;

	/* DAX can shortcut the normal fault path on write faults! */
	if (xfs_is_write_fault(vmf))
		return xfs_write_fault(vmf, order);
	return xfs_dax_read_fault(vmf, order);
}

static vm_fault_t
xfs_filemap_page_mkwrite(
	struct vm_fault		*vmf)
{
	struct xfs_inode	*ip = XFS_I(file_inode(vmf->vma->vm_file));
	struct mxfs_fault_poll	*fp = NULL;
	struct folio		*folio;
	vm_fault_t		ret;

	/* no dirty page may be created against a poisoned shell */
	if (mxfs_inode_incarn_estale(ip))
		return VM_FAULT_SIGBUS;
	/* nor through a mapping of a shut-down mount (withdraw_read_stop) */
	if (READ_ONCE(mxfs_withdraw_read_stop) && mxfs_mmap_refused(ip)) {
		mxfs_mmap_refused_note(ip, "mkwrite");
		return VM_FAULT_SIGBUS;
	}
	/* dl_auth_suspend_readstop: wait out a suspension first */
	if (READ_ONCE(mxfs_withdraw_read_stop) && mxfs_mmap_held(ip)) {
		mxfs_mmap_held_note(ip, "mkwrite");
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 5, 0)
		/*
		 * As the read fault: never wait out a stall with the fault lock.
		 * do_page_mkwrite passes a return on only with VM_FAULT_NOPAGE
		 * (its callers then drop their folio reference and return it, so
		 * the retry reaches the arch handler with nothing else touched);
		 * without it the core would go on as if the page were made
		 * writable, under a lock this has already dropped.
		 */
		if ((vmf->flags & FAULT_FLAG_ALLOW_RETRY) &&
		    !(vmf->flags & FAULT_FLAG_RETRY_NOWAIT)) {
			struct file	*file = get_file(vmf->vma->vm_file);

			release_fault_lock(vmf);
			mxfs_mount_auth_gate(ip->i_mount, "mkwrite");
			fput(file);
			return VM_FAULT_RETRY | VM_FAULT_NOPAGE;
		}
#endif
		mxfs_mount_auth_gate(ip->i_mount, "mkwrite");
	}
	ret = xfs_write_fault(vmf, 0);
	if (!(ret & VM_FAULT_LOCKED) || IS_DAX(VFS_I(ip)))
		return ret;
	/*
	 * withdraw_mkwrite_transit (site 4): a shared write fault with no PTE
	 * maps, writable, the folio returned locked here (do_shared_fault's
	 * finish_fault), and the check at entry is behind the whole write
	 * fault.  The transit's record first, then the late check, as in
	 * xfs_filemap_fault.  On a refusal the folio goes back unlocked with
	 * the error, and the core puts it.
	 */
	folio = page_folio(vmf->page);
	if (READ_ONCE(mxfs_withdraw_read_stop) &&
	    READ_ONCE(mxfs_withdraw_mkwrite_transit)) {
		fp = mxfs_fault_poll_begin(vmf, ip, 4);
		if (!fp) {
			folio_unlock(folio);
			return VM_FAULT_OOM;
		}
		if (mxfs_mmap_refused(ip)) {
			mxfs_fault_poll_drop(fp);
			folio_unlock(folio);
			mxfs_mmap_refused_note(ip, "mkwrite-late");
			return VM_FAULT_SIGBUS;
		}
	}
	/* dl_auth_suspend_readstop: suspended since the entry check; nothing is
	 * mapped, the folio goes back unlocked and the access is retried */
	if (READ_ONCE(mxfs_withdraw_read_stop) && mxfs_mmap_held(ip)) {
		if (fp)
			mxfs_fault_poll_drop(fp);
		folio_unlock(folio);
		mxfs_mmap_held_note(ip, "mkwrite-late");
		return VM_FAULT_NOPAGE;
	}
	/* TEST ONLY (dbg_withdraw_read_park site 4): past that check where it
	 * is on, the folio locked for the core to map writable */
	mxfs_dbg_read_park_at(ip, 4);
	return ret;
}

/*
 * pfn_mkwrite was originally intended to ensure we capture time stamp updates
 * on write faults. In reality, it needs to serialise against truncate and
 * prepare memory for writing so handle is as standard write fault.
 */
static vm_fault_t
xfs_filemap_pfn_mkwrite(
	struct vm_fault		*vmf)
{
	struct xfs_inode	*ip = XFS_I(file_inode(vmf->vma->vm_file));

	/* see xfs_filemap_page_mkwrite */
	if (mxfs_inode_incarn_estale(ip))
		return VM_FAULT_SIGBUS;
	if (READ_ONCE(mxfs_withdraw_read_stop) && mxfs_mmap_refused(ip)) {
		mxfs_mmap_refused_note(ip, "pfn-mkwrite");
		return VM_FAULT_SIGBUS;
	}
	return xfs_write_fault(vmf, 0);
}

static const struct vm_operations_struct xfs_file_vm_ops = {
	.fault		= xfs_filemap_fault,
	.huge_fault	= xfs_filemap_huge_fault,
	.map_pages	= xfs_filemap_map_pages,
	.page_mkwrite	= xfs_filemap_page_mkwrite,
	.pfn_mkwrite	= xfs_filemap_pfn_mkwrite,
};

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
STATIC int
xfs_file_mmap_prepare(
	struct vm_area_desc	*desc)
{
	struct file		*file = desc->file;
	struct inode		*inode = file_inode(file);
	struct xfs_buftarg	*target = xfs_inode_buftarg(XFS_I(inode));
	int			rc;

	/* From 7.0 the descriptor's flags are a vma_flags_t behind helpers. */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(7, 0, 0)
	if (!daxdev_mapping_supported(desc, file_inode(file),
				      target->bt_daxdev))
		return -EOPNOTSUPP;
#else
	if (!daxdev_mapping_supported(desc->vm_flags, file_inode(file),
				      target->bt_daxdev))
		return -EOPNOTSUPP;
#endif

	/* no new mapping of a poisoned dead incarnation; the gate's own
	 * verdict is returned (see xfs_file_read_iter) */
	rc = mxfs_inode_incarn_estale(XFS_I(inode));
	if (rc)
		return rc;

	file_accessed(file);
	desc->vm_ops = &xfs_file_vm_ops;
	if (IS_DAX(inode))
#if LINUX_VERSION_CODE >= KERNEL_VERSION(7, 0, 0)
		vma_desc_set_flags(desc, VMA_HUGEPAGE_BIT);
#else
		desc->vm_flags |= VM_HUGEPAGE;
#endif
	return 0;
}
#else
STATIC int
xfs_file_mmap(
	struct file		*file,
	struct vm_area_struct	*vma)
{
	struct inode		*inode = file_inode(file);
	int			rc;

	/*
	 * MAP_SYNC promises that a write fault leaves the metadata needed to
	 * reach the data durable, which only a DAX mapping on a synchronous
	 * dax device keeps (what daxdev_mapping_supported decides on 6.19+).
	 * With FOP_MMAP_SYNC set the VFS lets the flag through to here, and
	 * without this check an ordinary file accepted it.
	 */
	if ((vma->vm_flags & VM_SYNC) &&
	    !(IS_DAX(inode) &&
	      dax_synchronous(xfs_inode_buftarg(XFS_I(inode))->bt_daxdev)))
		return -EOPNOTSUPP;

	/* no new mapping of a poisoned dead incarnation; the gate's own
	 * verdict is returned (see xfs_file_read_iter) */
	rc = mxfs_inode_incarn_estale(XFS_I(inode));
	if (rc)
		return rc;
	file_accessed(file);
	vma->vm_ops = &xfs_file_vm_ops;
	return 0;
}
#endif

/*
 * flock(2) ACROSS THE CLUSTER.
 *
 * Without a ->flock the VFS keeps flock locks in the inode's own list, so a
 * LOCK_EX taken on one node excludes nothing on another.  With cluster_flock
 * on, this node holds the inode's FLOCK resource (MXFS_LTYPE_FLOCK) at the
 * strongest mode its own open files hold: PR while any holds LOCK_SH, EX while
 * one holds LOCK_EX.  Exclusion among this node's open files stays the VFS's
 * (locks_lock_file_wait); the cluster resource excludes the other nodes.
 *
 * What keeps a holder from ever relying on a grant that is not there:
 *  - One operation at a time per open file (`ops`), since flock owns its
 *    locks per open file description: a thread sharing the file never reads
 *    "held already" off a local grant whose raise is still in flight, or
 *    failed and is about to be undone.
 *  - A lock is granted locally first, then the node's grant is raised to
 *    cover it.  A raise from PR to EX releases the PR and acquires EX afresh:
 *    the local EX proves no LOCK_SH holder is left, and an upgrade in place
 *    would deadlock two nodes converting at once.
 *  - The node's grant changes one step at a time per inode (`busy`).  An
 *    unlock marks busy BEFORE its local removal, so a local waiter that the
 *    removal lets in finds busy, waits, and raises from what the unlock left;
 *    it never returns on the grant the unlock is about to release.
 *  - An unlock of the EX holder releases the grant; an unlock of a LOCK_SH
 *    holder releases it once no LOCK_SH holder is left.  EX is never lowered
 *    to PR in place: the TCP lock manager has no remote convert, and with the
 *    rule above nothing needs one.
 *  - A conversion (LOCK_SH <-> LOCK_EX on one open file) is an unlock and
 *    then a lock; Linux's own conversion is not atomic either.
 *  - Waiting on another node is a loop of single no-queue attempts.  The
 *    local grant is undone after each one that fails, so a waiter holds
 *    nothing on this node or on the cluster while it sleeps (a jittered
 *    backoff up to 64 ms, a signal check each round), and a LOCK_SH|LOCK_NB
 *    from another local file is not refused on a waiter's behalf.  Never the
 *    lock layer's bounded wait and never a revoke, because an application may
 *    hold a flock for days; a no-queue loser leaves nothing on the resource.
 *
 * A node declared dead loses its grant with its recovery (fence, replay,
 * purge); only then may another node take the lock.  A process on a
 * falsely-declared-dead node may still believe it holds the lock: the fence
 * ends its storage access, not its belief.
 */
/* read-only once loaded: a lock taken node-local while it was 0 would read
 * as held, uncovered, the moment it became 1 */
int mxfs_cluster_flock = 1;
module_param_named(cluster_flock, mxfs_cluster_flock, int, 0444);
MODULE_PARM_DESC(cluster_flock,
	"flock(2) on a clustered mount: 1 = a lock excludes processes on every node (the inode's FLOCK resource, held PR for LOCK_SH and EX for LOCK_EX); 0 = node-local, the VFS's own list only.  Default 1.  Every node of a cluster must load the same value: a node whose value differs from a live member's is refused at mount.  Set at load only");

#ifdef MXFS_HAVE_FILE_LOCK_CORE
#define MXFS_FL_TYPE(fl)	((fl)->c.flc_type)
#define MXFS_FL_FLAGS(fl)	((fl)->c.flc_flags)
#define MXFS_FL_FILE(fl)	((fl)->c.flc_file)
#define MXFS_FL_OWNER(fl)	((fl)->c.flc_owner)
#define MXFS_FL_PID(fl)		((fl)->c.flc_pid)
#define MXFS_FL_LIST		c.flc_list
#else
#define MXFS_FL_TYPE(fl)	((fl)->fl_type)
#define MXFS_FL_FLAGS(fl)	((fl)->fl_flags)
#define MXFS_FL_FILE(fl)	((fl)->fl_file)
#define MXFS_FL_OWNER(fl)	((fl)->fl_owner)
#define MXFS_FL_PID(fl)		((fl)->fl_pid)
#define MXFS_FL_LIST		fl_list
#endif

/* this node's hold on one inode's FLOCK resource */
struct mxfs_cflock {
	struct hlist_node	hash;
	struct xfs_mount	*mp;	/* compared, never followed */
	xfs_ino_t		ino;
	uint8_t			mode;	/* MXFS_LOCK_NL, MXFS_LOCK_PR or MXFS_LOCK_EX */
	bool			busy;	/* a change of mode is in progress */
	unsigned int		refs;	/* threads inside an operation on it */
	struct list_head	ops;	/* operations in progress, at most one per file */
};

/* one thread's operation on one open file's flock, while it runs */
struct mxfs_cflock_op {
	struct list_head	link;
	struct file		*file;
};
static DEFINE_SPINLOCK(mxfs_cflock_lock);
static DEFINE_HASHTABLE(mxfs_cflock_tab, 8);
static DECLARE_WAIT_QUEUE_HEAD(mxfs_cflock_wq);	/* some entry's busy cleared */

static unsigned long
mxfs_cflock_key(struct xfs_mount *mp, xfs_ino_t ino)
{
	return (unsigned long)ino ^ ((unsigned long)mp >> 4);
}

/* (mp, ino)'s entry with a reference taken; made when `create`; NULL if none */
static struct mxfs_cflock *
mxfs_cflock_get(struct xfs_mount *mp, xfs_ino_t ino, bool create)
{
	unsigned long		key = mxfs_cflock_key(mp, ino);
	struct mxfs_cflock	*cf, *n = NULL;

	for (;;) {
		spin_lock(&mxfs_cflock_lock);
		hash_for_each_possible(mxfs_cflock_tab, cf, hash, key) {
			if (cf->mp == mp && cf->ino == ino) {
				cf->refs++;
				spin_unlock(&mxfs_cflock_lock);
				kfree(n);
				return cf;
			}
		}
		if (n) {
			n->mp = mp;
			n->ino = ino;
			n->mode = MXFS_LOCK_NL;
			n->refs = 1;
			INIT_LIST_HEAD(&n->ops);
			hash_add(mxfs_cflock_tab, &n->hash, key);
			spin_unlock(&mxfs_cflock_lock);
			return n;
		}
		spin_unlock(&mxfs_cflock_lock);
		if (!create)
			return NULL;
		n = kzalloc(sizeof(*n), GFP_KERNEL);
		if (!n)
			return NULL;
	}
}

/* the entry goes once nobody is inside it and this node holds nothing */
static void
mxfs_cflock_put(struct mxfs_cflock *cf)
{
	spin_lock(&mxfs_cflock_lock);
	if (--cf->refs == 0 && cf->mode == MXFS_LOCK_NL && !cf->busy) {
		hash_del(&cf->hash);
		spin_unlock(&mxfs_cflock_lock);
		kfree(cf);
		return;
	}
	spin_unlock(&mxfs_cflock_lock);
}

/* Enter an operation on op->file's flock: false while another thread's
 * operation on the same open file is in progress (a wait condition) */
static bool
mxfs_cflock_op_enter(struct mxfs_cflock *cf, struct mxfs_cflock_op *op)
{
	struct mxfs_cflock_op	*o;

	spin_lock(&mxfs_cflock_lock);
	list_for_each_entry(o, &cf->ops, link) {
		if (o->file == op->file) {
			spin_unlock(&mxfs_cflock_lock);
			return false;
		}
	}
	list_add_tail(&op->link, &cf->ops);
	spin_unlock(&mxfs_cflock_lock);
	return true;
}

static void
mxfs_cflock_op_exit(struct mxfs_cflock *cf, struct mxfs_cflock_op *op)
{
	spin_lock(&mxfs_cflock_lock);
	list_del(&op->link);
	spin_unlock(&mxfs_cflock_lock);
	wake_up_all(&mxfs_cflock_wq);
}

/* The strongest flock this node's open files hold on the inode
 * (MXFS_LOCK_NL, _PR or _EX), and in *mine the type `file` holds (F_UNLCK if
 * it holds none, or if `file` is NULL). */
static uint8_t
mxfs_cflock_local(struct inode *inode, struct file *file, int *mine)
{
	struct file_lock_context *flctx = smp_load_acquire(&inode->i_flctx);
	struct file_lock	*fl;
	uint8_t			need = MXFS_LOCK_NL;

	*mine = F_UNLCK;
	if (!flctx)
		return need;
	spin_lock(&flctx->flc_lock);
	list_for_each_entry(fl, &flctx->flc_flock, MXFS_FL_LIST) {
		if (file && MXFS_FL_FILE(fl) == file)
			*mine = MXFS_FL_TYPE(fl);
		if (MXFS_FL_TYPE(fl) == F_WRLCK)
			need = MXFS_LOCK_EX;
		else if (need == MXFS_LOCK_NL)
			need = MXFS_LOCK_PR;
	}
	spin_unlock(&flctx->flc_lock);
	return need;
}

/* an unlock of `file`'s flock, built as the kernel's flock(2) builds one */
static void
mxfs_cflock_unlock_req(struct file *file, struct file_lock *fl)
{
	locks_init_lock(fl);
#ifdef MXFS_HAVE_FILE_LOCK_CORE
	fl->c.flc_file = file;
	fl->c.flc_owner = file;
	fl->c.flc_pid = current->tgid;
	fl->c.flc_flags = FL_FLOCK;
	fl->c.flc_type = F_UNLCK;
#else
	fl->fl_file = file;
	fl->fl_owner = file;
	fl->fl_pid = current->tgid;
	fl->fl_flags = FL_FLOCK;
	fl->fl_type = F_UNLCK;
#endif
	fl->fl_end = OFFSET_MAX;
}

/* The lock layer's release of the node's grant.  A failure is the lock
 * layer's to retry (TCP re-sends a release until it is acknowledged, CAW
 * publishes a residue obligation), so the node's view moves on either way. */
static void
mxfs_cflock_release(struct mxfs_cflock *cf, struct xfs_mount *mp, uint8_t mode)
{
	int rc = mxfs_v5_dlm_flock_release(mp->m_mxfs_dlm, cf->ino);

	if (rc && rc != -ESHUTDOWN)
		pr_warn_ratelimited("mxfs: P-CFLOCK-RELEASE-FAIL ino=%llu mode=%u rc=%d -- the lock layer owns its retry\n",
				    (unsigned long long)cf->ino, mode, rc);
}

/*
 * One attempt to raise this node's grant to cover a lock of `need` that a
 * file was just granted locally.  0; -EAGAIN when another node holds a
 * conflicting mode; -ERESTARTSYS on a signal; -EIO when the lock layer failed
 * or the mount withdrew.  On an error the node holds nothing more than before
 * and the caller undoes its local grant.
 */
static int
mxfs_cflock_raise(struct mxfs_cflock *cf, struct xfs_mount *mp, uint8_t need)
{
	uint8_t		old;
	int		rc;

	spin_lock(&mxfs_cflock_lock);
	while (cf->busy) {
		spin_unlock(&mxfs_cflock_lock);
		if (wait_event_interruptible(mxfs_cflock_wq, !READ_ONCE(cf->busy)))
			return -ERESTARTSYS;
		spin_lock(&mxfs_cflock_lock);
	}
	if (cf->mode >= need) {
		spin_unlock(&mxfs_cflock_lock);
		return 0;
	}
	cf->busy = true;
	old = cf->mode;
	spin_unlock(&mxfs_cflock_lock);

	/* a PR for LOCK_SH holders that are gone (this file's local EX says
	 * so): released, never upgraded in place */
	if (old != MXFS_LOCK_NL)
		mxfs_cflock_release(cf, mp, old);
	rc = mxfs_v5_dlm_flock_try(mp->m_mxfs_dlm, cf->ino, need);
	spin_lock(&mxfs_cflock_lock);
	cf->mode = rc == 0 ? need : MXFS_LOCK_NL;
	cf->busy = false;
	spin_unlock(&mxfs_cflock_lock);
	wake_up_all(&mxfs_cflock_wq);
	if (rc && rc != -EAGAIN) {
		pr_warn_ratelimited("mxfs: P-CFLOCK-ACQUIRE-FAIL ino=%llu mode=%u rc=%d -- flock refused with EIO\n",
				    (unsigned long long)cf->ino, need, rc);
		rc = -EIO;
	}
	return rc;
}

/*
 * An unlock of `file`'s flock: its local removal inside `busy`, then the
 * node's grant lowered to what is left.  Returns the VFS's answer.
 */
static int
mxfs_cflock_unlock(struct mxfs_cflock *cf, struct xfs_mount *mp,
		   struct inode *inode, struct file *file, struct file_lock *fl)
{
	uint8_t		old, left, newmode;
	int		mine, rc;

	/* a file that holds none (the close of one that never locked) owns
	 * nothing of the node's grant */
	mxfs_cflock_local(inode, file, &mine);
	if (mine == F_UNLCK)
		return locks_lock_file_wait(file, fl);

	spin_lock(&mxfs_cflock_lock);
	while (cf->busy) {
		spin_unlock(&mxfs_cflock_lock);
		wait_event(mxfs_cflock_wq, !READ_ONCE(cf->busy));
		spin_lock(&mxfs_cflock_lock);
	}
	cf->busy = true;
	old = cf->mode;
	spin_unlock(&mxfs_cflock_lock);

	rc = locks_lock_file_wait(file, fl);
	/* every holder present now was let in by this removal and waits on
	 * busy to raise, except LOCK_SH holders that were there before it */
	left = mxfs_cflock_local(inode, NULL, &mine);
	newmode = old;
	if (old == MXFS_LOCK_EX || (old == MXFS_LOCK_PR && left != MXFS_LOCK_PR))
		newmode = MXFS_LOCK_NL;
	if (newmode != old)
		mxfs_cflock_release(cf, mp, old);
	spin_lock(&mxfs_cflock_lock);
	cf->mode = newmode;
	cf->busy = false;
	spin_unlock(&mxfs_cflock_lock);
	wake_up_all(&mxfs_cflock_wq);
	return rc;
}

STATIC int
xfs_file_flock(
	struct file		*file,
	int			cmd,
	struct file_lock	*fl)
{
	struct inode		*inode = file_inode(file);
	struct xfs_inode	*ip = XFS_I(inode);
	struct xfs_mount	*mp = ip->i_mount;
	struct mxfs_cflock_op	op = { .file = file };
	struct mxfs_cflock	*cf;
	struct file_lock	un;
	unsigned int		backoff = 1;
	uint8_t			need;
	bool			can_sleep;
	int			mine, rc;

	if (!(MXFS_FL_FLAGS(fl) & FL_FLOCK))
		return -ENOLCK;
	if (!mp->m_mxfs_dlm)
		return locks_lock_file_wait(file, fl);

	/* an unlock lowers whatever grant the node holds for the inode */
	cf = mxfs_cflock_get(mp, ip->i_ino, false);
	if (MXFS_FL_TYPE(fl) == F_UNLCK) {
		if (!cf)
			return locks_lock_file_wait(file, fl);
		/* close's unlock (FL_CLOSE) must remove the lock whatever is
		 * pending, and no other thread can be inside an operation on a
		 * file being released; an explicit LOCK_UN gives way only to a
		 * fatal signal */
		if (MXFS_FL_FLAGS(fl) & FL_CLOSE) {
			wait_event(mxfs_cflock_wq, mxfs_cflock_op_enter(cf, &op));
		} else if (wait_event_killable(mxfs_cflock_wq,
					       mxfs_cflock_op_enter(cf, &op))) {
			mxfs_cflock_put(cf);
			return -EINTR;
		}
		rc = mxfs_cflock_unlock(cf, mp, inode, file, fl);
		mxfs_cflock_op_exit(cf, &op);
		mxfs_cflock_put(cf);
		return rc;
	}
	if (!mxfs_cluster_flock || xfs_is_shutdown(mp)) {
		if (cf)
			mxfs_cflock_put(cf);
		if (mxfs_cluster_flock)
			return -EIO;
		return locks_lock_file_wait(file, fl);
	}
	if (!cf) {
		cf = mxfs_cflock_get(mp, ip->i_ino, true);
		if (!cf)
			return -ENOMEM;
	}
	need = MXFS_FL_TYPE(fl) == F_WRLCK ? MXFS_LOCK_EX : MXFS_LOCK_PR;
	/* flock(2) sets FL_SLEEP for every blocking request; the only other
	 * caller of ->flock is close's unlock */
	can_sleep = (MXFS_FL_FLAGS(fl) & FL_SLEEP) != 0;
	for (;;) {
		if (wait_event_interruptible(mxfs_cflock_wq,
					     mxfs_cflock_op_enter(cf, &op))) {
			rc = -ERESTARTSYS;
			break;
		}
		/* held already, with no other operation on this file in
		 * flight: the node's grant covers it */
		mxfs_cflock_local(inode, file, &mine);
		if (mine == MXFS_FL_TYPE(fl)) {
			mxfs_cflock_op_exit(cf, &op);
			rc = 0;
			break;
		}
		if (mine != F_UNLCK) {		/* a conversion: unlock, then lock */
			mxfs_cflock_unlock_req(file, &un);
			mxfs_cflock_unlock(cf, mp, inode, file, &un);
		}
		rc = locks_lock_file_wait(file, fl);
		if (!rc) {
			rc = mxfs_cflock_raise(cf, mp, need);
			if (rc) {
				/* nothing of the node's grant was raised
				 * for it */
				mxfs_cflock_unlock_req(file, &un);
				locks_lock_file_wait(file, &un);
			}
		}
		mxfs_cflock_op_exit(cf, &op);
		if (rc != -EAGAIN || !can_sleep)
			break;
		/* another node holds a conflicting mode: wait holding
		 * nothing, then try again */
		if (signal_pending(current)) {
			rc = -ERESTARTSYS;
			break;
		}
		if (xfs_is_shutdown(mp)) {
			rc = -EIO;
			break;
		}
		msleep_interruptible(backoff + (current->pid % (backoff + 1)));
		if (backoff < 64)
			backoff <<= 1;
	}
	mxfs_cflock_put(cf);
	return rc;
}

/*
 * POSIX AND OFD LOCKS ACROSS THE CLUSTER (docs/cluster-posix-locks.md).
 *
 * Without a ->lock the VFS keeps fcntl/lockf and OFD byte-range locks in the
 * inode's own list, so a write lock on one node excludes nothing on another.
 * With cluster_plock on, each node publishes the POSIX and OFD locks its own
 * processes hold as records in its slot of the lock-record region, one bucket
 * per inode hash (dlm/v5_mount.c, "POSIX and OFD lock records").  A lock is
 * granted only when no other node's record in force conflicts with it, and
 * the VFS's list still does all the local work: merging and splitting, waits
 * on this node's own holders, deadlock detection among this node's processes,
 * /proc/locks, and the removal at close.
 *
 * One operation per bucket at a time on this node (mxfs_cplock_busy), and
 * inside it the bucket's cluster mutex (MXFS_LTYPE_PLOCK: EX to change this
 * node's records, PR to read them):
 *  - A set checks the other nodes' records first, applies the lock to the
 *    VFS's list (posix_lock_file), then publishes this node's records of the
 *    inode, all inside the mutex, so no other node can grant a conflicting
 *    lock between the check and the publish.  Room for the records is
 *    reserved before the VFS's list changes (one lock can split a range into
 *    three, an unlock one into two), so a full slot refuses with ENOLCK and
 *    leaves nothing half done.
 *  - A conflict on another node is waited for holding nothing: a jittered
 *    backoff up to 64 ms with a signal check each round.  A conflict on this
 *    node is the VFS's own wait (FILE_LOCK_DEFERRED), also taken outside the
 *    mutex; the VFS calls back here when it ends, and the other nodes are
 *    checked again.
 *  - An unlock removes, then publishes.  An unlock that removes nothing its
 *    owner holds (most closes of a file somebody else locked) touches no
 *    record.  A close's unlock never fails and never gives way to a signal:
 *    if the mutex cannot be had for a reason other than another node's brief
 *    hold, or the slot has no room for the copy-on-write, the removal is kept
 *    in memory and published with the bucket's next change (until then the
 *    other nodes see a lock that is gone, which over-excludes, never
 *    under-excludes).
 *  - F_GETLK reports this node's conflicting lock first (posix_test_lock),
 *    then another node's, with a negative pid (an OFD lock's as -1), which is
 *    how the VFS reports any remote lock.
 * A record that fails its checks fails the call with EIO; it never reads as
 * "no lock".  A publish that fails after the VFS's list changed shuts the
 * mount down, since this node's records no longer say what it holds.  A
 * node's records count until its recovery completes (fence, replay, purge).
 * A process on a falsely-declared-dead node may still believe it holds its
 * lock: the fence ends its storage access, not its belief.
 *
 * lockd and nfsd send their blocking requests non-blocking here (no
 * FOP_ASYNC_LOCK): the server answers "blocked" and the client asks again.
 * At cluster_plock=0 every call goes to the VFS's own functions, as it would
 * with no ->lock.
 */
/* read-only once loaded, as cluster_flock: a lock taken node-local while it
 * was 0 has no record, and would be invisible to the other nodes at 1 */
/*
 * (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR)
 * A blocking lock that meets another node's conflicting record takes the
 * bucket's cluster mutex EX, reads the records, finds the conflict, hands the
 * mutex back and backs off -- two lock-manager transitions for nothing, each a
 * durable ledger commit on TCP: under a host write storm ~0.5 s each, ~8 ledger
 * ops per lock/unlock pair of the soak's counter, 37% of its master's ledger
 * work (lapq_typ1).  1 = a blocking set (F_SETLKW) first reads the other
 * nodes' records without the mutex; a conflict seen there backs off exactly as
 * the mutex path would, having taken nothing.  No conflict seen, or any read
 * failure, goes on to the mutex path unchanged, which decides as before: the
 * peek only skips mutex acquisitions that the records already show would fail.
 * A non-blocking set never peeks (an unlocked view must not refuse it).
 * 0 = every attempt takes the mutex, as before (the same-build control).
 *
 * On since the waiters of a contended lock were seen to starve each other and
 * the node that unlocks, which needs the mutex too: 16 nodes, 64 processes on
 * two locks held 2 ms a turn, longest wait 24 to 36 s without it, 4 s with it.
 * Polling more often the longer a call has waited made it worse without this
 * (54 and 65 s) and no better with it.
 */
static int mxfs_cplock_peek = 1;
module_param_named(cplock_peek, mxfs_cplock_peek, int, 0644);
MODULE_PARM_DESC(cplock_peek,
	"a blocking cluster POSIX/OFD lock reads the other nodes' records before taking the bucket mutex and backs off on a conflict seen there: 1=on (default), 0=always take the mutex (the same-build control)");
static atomic_t mxfs_cplock_peek_backoffs = ATOMIC_INIT(0);
module_param_named(cplock_peek_backoffs, mxfs_cplock_peek_backoffs.counter, int, 0444);
MODULE_PARM_DESC(cplock_peek_backoffs,
	"read-only: blocking lock attempts that backed off on a conflict seen without the bucket mutex");

int mxfs_cluster_plock = 1;
module_param_named(cluster_plock, mxfs_cluster_plock, int, 0444);
MODULE_PARM_DESC(cluster_plock,
	"POSIX (fcntl/lockf) and OFD locks on a clustered mount: 1 = a lock excludes processes on every node (each node's lock records, checked under the record bucket's cluster mutex); 0 = node-local, the VFS's own list only.  Default 1.  Every node of a cluster must load the same value: a node whose value differs from a live member's is refused at mount.  Set at load only");

/* one operation per (mount, bucket) at a time on this node; two pairs that
 * share a bit only wait for each other */
#define MXFS_CPLOCK_SLOTS	1024
static DECLARE_BITMAP(mxfs_cplock_busy, MXFS_CPLOCK_SLOTS);
static DECLARE_WAIT_QUEUE_HEAD(mxfs_cplock_wq);

/*
 * The busy bit of (mp, b): this mount's own bitmap, one bit per bucket, once
 * mxfs_cplock_mount_init allocated it; the shared hash only before that (or
 * when the allocation failed, where nothing is ever kept).  A kept grant's
 * hand-back takes the busy bit, so it must never contend with another mount's
 * operation: two mounts sharing a hashed slot on two nodes could each wait on
 * the other node's hand-back.
 */
static unsigned long *
mxfs_cplock_busy_bit(struct xfs_mount *mp, uint32_t b, unsigned int *bit)
{
	if (mp->m_mxfs_cplock_busy && b < 1024) {
		*bit = b;
		return mp->m_mxfs_cplock_busy;
	}
	*bit = (b ^ (unsigned int)((unsigned long)mp >> 6)) % MXFS_CPLOCK_SLOTS;
	return mxfs_cplock_busy;
}

/* Enter this node's one operation on bucket b: 0, or -EINTR on a fatal
 * signal.  A close waits without counting as uninterruptible. */
static int
mxfs_cplock_enter(struct xfs_mount *mp, uint32_t b, bool closing)
{
	unsigned int	s;
	unsigned long	*map = mxfs_cplock_busy_bit(mp, b, &s);

	if (closing) {
		wait_event_idle(mxfs_cplock_wq, !test_and_set_bit_lock(s, map));
		return 0;
	}
	if (wait_event_killable(mxfs_cplock_wq, !test_and_set_bit_lock(s, map)))
		return -EINTR;
	return 0;
}

/* The non-blocking enter the hand-back work uses: true when taken. */
static bool
mxfs_cplock_tryenter(struct xfs_mount *mp, uint32_t b)
{
	unsigned int	s;
	unsigned long	*map = mxfs_cplock_busy_bit(mp, b, &s);

	return !test_and_set_bit_lock(s, map);
}

static void
mxfs_cplock_exit(struct xfs_mount *mp, uint32_t b)
{
	unsigned int	s;
	unsigned long	*map = mxfs_cplock_busy_bit(mp, b, &s);

	clear_bit_unlock(s, map);
	wake_up_all(&mxfs_cplock_wq);
}

/*
 * (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR)
 * cplock_cache: keep a bucket's cluster mutex (EX) between this node's
 * operations instead of handing it back after every set and unlock, and let it
 * go when a peer asks (a BAST).  Under a saturated host disk the soak's counter
 * paid 7.36 bucket transitions a lock/unlock pair against 4.74 on a quiet host
 * (each a ~0.5-0.7 s ledger commit at the master); with the grant kept, two
 * nodes alternating on one counter pay one hand-off each way.
 *
 * Exclusion is unchanged: a node publishes its records only under the mutex
 * and a peer reads them only after taking the mutex, which it cannot while
 * this node keeps it; a kept grant is handed back through the same unlock,
 * after this node's last publish.  A node that dies keeping one is recovered
 * as one that died inside an operation (its records count until its recovery
 * completes).  A peer refused once asks again with DEMAND
 * (mxfs_v5_dlm_plock_try_demand), so the master tells the holder; DEMAND is
 * sent whatever this node's own switch says, so a holder whose switch differs
 * is still told.  The flags are this mount's own (m_mxfs_cplock_*), never the
 * shared busy hash: a mount that wrongly believed it held a bucket would
 * exclude nothing.  0 = hand back after every operation (default, the A/B
 * control); turning it off hands a kept grant back at its next operation.
 */
#define MXFS_CPLOCK_BUCKETS	1024	/* mxfs_v5_dlm_plock_bucket: 10 bits */
static int mxfs_cplock_cache;
module_param_named(cplock_cache, mxfs_cplock_cache, int, 0644);
MODULE_PARM_DESC(cplock_cache,
	"cluster POSIX/OFD locks: keep a record bucket's cluster mutex between this node's operations and hand it back when a peer asks: 1=on, 0=hand back after every operation (default, the A/B control)");
static atomic_t mxfs_cplock_cache_hits = ATOMIC_INIT(0);
module_param_named(cplock_cache_hits, mxfs_cplock_cache_hits.counter, int, 0444);
MODULE_PARM_DESC(cplock_cache_hits, "read-only: bucket mutex acquisitions answered by a kept grant, no lock-manager call");
static atomic_t mxfs_cplock_cache_kept = ATOMIC_INIT(0);
module_param_named(cplock_cache_kept, mxfs_cplock_cache_kept.counter, int, 0444);
MODULE_PARM_DESC(cplock_cache_kept, "read-only: bucket grants kept at the end of an operation");
static atomic_t mxfs_cplock_cache_basts = ATOMIC_INIT(0);
module_param_named(cplock_cache_basts, mxfs_cplock_cache_basts.counter, int, 0444);
MODULE_PARM_DESC(cplock_cache_basts, "read-only: peer requests (BASTs) received for a bucket of this mount");
static atomic_t mxfs_cplock_cache_released = ATOMIC_INIT(0);
module_param_named(cplock_cache_released, mxfs_cplock_cache_released.counter, int, 0444);
MODULE_PARM_DESC(cplock_cache_released, "read-only: kept bucket grants handed back (on a BAST, the switch turned off, or unmount)");

static void mxfs_cplock_bucket_put_raw(struct xfs_mount *mp, uint32_t b);

/*
 * (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR)
 * cplock_fair_ms: a node that has just let go of a POSIX lock a peer is waiting
 * for gives the peer its turn.  A waiter that meets another node's record backs
 * off holding nothing (1..64 ms, jittered) and asks again; the holder's own next
 * lock, 0-2 ms after its unlock in the soak's counter loop, takes the bucket
 * first and re-publishes before the waiter's next look.  Measured, lapq_nit2 d1
 * (host write storm, every bucket transfer 1-3 s): B's counter lock waited
 * 59.6 s while A took the bucket every 3-6 s; B took the bucket itself twice in
 * that time and found A's record in force both times.
 * >0 = a blocking set on a bucket a peer has asked for since this node last
 * took a lock in it waits, holding nothing, until this node's last unlock in
 * that bucket is twice its mean bucket acquisition old (at least 50 ms, at most
 * this many ms).  Only when a set may happen: the records still decide every
 * grant, so exclusion is unchanged; the wait is bounded and killable.  0 = no
 * wait (default, the A/B control).
 */
struct mxfs_cplock_fair {
	u64	peer_ns;	/* a peer's request reached this node (BAST) */
	u64	lock_ns;	/* this node's last lock set in the bucket */
	u64	unlock_ns;	/* this node's last unlock published in it */
};
static int mxfs_cplock_fair_ms;
module_param_named(cplock_fair_ms, mxfs_cplock_fair_ms, int, 0644);
MODULE_PARM_DESC(cplock_fair_ms,
	"cluster POSIX/OFD locks: after this node's unlock in a record bucket a peer asked for, its next blocking lock there waits up to twice its mean bucket acquisition, at most this many ms, so the waiting peer gets its turn; 0 = no wait (default, the A/B control)");
static atomic_t mxfs_cplock_fair_defers = ATOMIC_INIT(0);
module_param_named(cplock_fair_defers, mxfs_cplock_fair_defers.counter, int, 0444);
MODULE_PARM_DESC(cplock_fair_defers, "read-only: blocking locks that waited for a peer's turn (cplock_fair_ms)");
static atomic_t mxfs_cplock_fair_defer_ms = ATOMIC_INIT(0);
module_param_named(cplock_fair_defer_ms, mxfs_cplock_fair_defer_ms.counter, int, 0444);
MODULE_PARM_DESC(cplock_fair_defer_ms, "read-only: total ms those waits took");

static struct mxfs_cplock_fair *
mxfs_cplock_fair_of(struct xfs_mount *mp, uint32_t b)
{
	return (mp->m_mxfs_cplock_fair && b < 1024) ? &mp->m_mxfs_cplock_fair[b] : NULL;
}

/* Before a blocking set: wait out the peer's turn if one is owed.  0, or
 * -ERESTARTSYS / -EIO as the set's own backoff returns them.  *waited_ms is
 * what the wait took. */
static int
mxfs_cplock_fair_wait(struct xfs_mount *mp, uint32_t b, unsigned int *waited_ms)
{
	struct mxfs_cplock_fair	*f = mxfs_cplock_fair_of(mp, b);
	unsigned int		cap = READ_ONCE(mxfs_cplock_fair_ms);
	u64			now, u, until, win_ns, t0;

	*waited_ms = 0;
	if (!cap || !f)
		return 0;
	u = READ_ONCE(f->unlock_ns);
	if (!u || READ_ONCE(f->peer_ns) <= READ_ONCE(f->lock_ns))
		return 0;
	win_ns = 2 * READ_ONCE(mp->m_mxfs_cplock_get_mean_us) * NSEC_PER_USEC;
	win_ns = clamp_t(u64, win_ns, 50 * NSEC_PER_MSEC, (u64)cap * NSEC_PER_MSEC);
	until = u + win_ns;
	t0 = now = ktime_get_ns();
	if (now >= until)
		return 0;
	while (now < until) {
		if (signal_pending(current))
			return -ERESTARTSYS;
		if (xfs_is_shutdown(mp))
			return -EIO;
		msleep_interruptible(min_t(u64, 50, div_u64(until - now, NSEC_PER_MSEC) + 1));
		now = ktime_get_ns();
	}
	*waited_ms = (unsigned int)div_u64(now - t0, NSEC_PER_MSEC);
	atomic_inc(&mxfs_cplock_fair_defers);
	atomic_add(*waited_ms, &mxfs_cplock_fair_defer_ms);
	return 0;
}

static bool
mxfs_cplock_is_cached(struct xfs_mount *mp, uint32_t b)
{
	return mp->m_mxfs_cplock_cached && b < MXFS_CPLOCK_BUCKETS &&
	       test_bit(b, mp->m_mxfs_cplock_cached);
}

/*
 * Caller holds the bucket's busy bit: hand a kept grant back.  One handed back
 * because a peer asked marks the bucket yielded: the next operation of this
 * node does not keep its grant, so the asking peer gets the gaps between this
 * node's operations it had before the cache (without it a busy holder re-takes
 * the bucket at once and the peer, never queued, can lose every round).
 */
static void
mxfs_cplock_release_kept(struct xfs_mount *mp, uint32_t b)
{
	if (!test_and_clear_bit(b, mp->m_mxfs_cplock_cached))
		return;
	if (test_and_clear_bit(b, mp->m_mxfs_cplock_bastp))
		set_bit(b, mp->m_mxfs_cplock_yielded);
	mxfs_cplock_bucket_put_raw(mp, b);
	atomic_inc(&mxfs_cplock_cache_released);
}

/* A peer wants bucket `ino`: lock-manager receive context, so queue only.
 * Nothing is queued once the unmount has begun. */
static void
mxfs_cplock_bast_notify(void *data, uint64_t ino, uint8_t mode)
{
	struct xfs_mount	*mp = data;
	uint32_t		b = (uint32_t)ino;

	(void)mode;
	if (!mp || !mp->m_mxfs_cplock_bastp || ino >= MXFS_CPLOCK_BUCKETS)
		return;
	if (mp->m_mxfs_cplock_fair)
		WRITE_ONCE(mp->m_mxfs_cplock_fair[b].peer_ns, ktime_get_ns());
	set_bit(b, mp->m_mxfs_cplock_bastp);
	smp_mb__after_atomic();
	atomic_inc(&mxfs_cplock_cache_basts);
	if (test_bit(b, mp->m_mxfs_cplock_cached) &&
	    !READ_ONCE(mp->m_mxfs_cplock_stopping))
		mod_delayed_work(system_unbound_wq, &mp->m_mxfs_cplock_rel_work, 0);
}

/*
 * Hand back every kept grant a peer has asked for whose bucket no operation of
 * this node is inside; one that is busy hands back at its own end (the bit is
 * set).  The busy bits are this mount's own, so only an operation on the same
 * bucket can hold one, and it ends promptly on a kept grant: retry shortly.
 */
static void
mxfs_cplock_rel_work_fn(struct work_struct *work)
{
	struct xfs_mount	*mp = container_of(to_delayed_work(work),
						   struct xfs_mount,
						   m_mxfs_cplock_rel_work);
	unsigned long		b;
	bool			again = false;

	for_each_set_bit(b, mp->m_mxfs_cplock_bastp, MXFS_CPLOCK_BUCKETS) {
		if (!test_bit(b, mp->m_mxfs_cplock_cached))
			continue;
		if (!mxfs_cplock_tryenter(mp, b)) {
			again = true;
			continue;
		}
		mxfs_cplock_release_kept(mp, b);
		mxfs_cplock_exit(mp, b);
	}
	if (again && !READ_ONCE(mp->m_mxfs_cplock_stopping))
		mod_delayed_work(system_unbound_wq, &mp->m_mxfs_cplock_rel_work,
				 msecs_to_jiffies(5));
}

static void
mxfs_cplock_bitmaps_free(struct xfs_mount *mp)
{
	bitmap_free(mp->m_mxfs_cplock_cached);
	bitmap_free(mp->m_mxfs_cplock_bastp);
	bitmap_free(mp->m_mxfs_cplock_yielded);
	bitmap_free(mp->m_mxfs_cplock_busy);
	kvfree(mp->m_mxfs_cplock_fair);
	mp->m_mxfs_cplock_fair = NULL;
	mp->m_mxfs_cplock_cached = NULL;
	mp->m_mxfs_cplock_bastp = NULL;
	mp->m_mxfs_cplock_yielded = NULL;
	mp->m_mxfs_cplock_busy = NULL;
}

/* At mount, once the lock manager is up and before any file is open: the
 * flags, this mount's busy bits and the BAST handler.  An allocation failure
 * leaves the cache off for this mount (and the shared busy hash in use). */
void
mxfs_cplock_mount_init(struct xfs_mount *mp)
{
	INIT_DELAYED_WORK(&mp->m_mxfs_cplock_rel_work, mxfs_cplock_rel_work_fn);
	mp->m_mxfs_cplock_stopping = false;
	mp->m_mxfs_cplock_cached = bitmap_zalloc(MXFS_CPLOCK_BUCKETS, GFP_KERNEL);
	mp->m_mxfs_cplock_bastp = bitmap_zalloc(MXFS_CPLOCK_BUCKETS, GFP_KERNEL);
	mp->m_mxfs_cplock_yielded = bitmap_zalloc(MXFS_CPLOCK_BUCKETS, GFP_KERNEL);
	mp->m_mxfs_cplock_busy = bitmap_zalloc(MXFS_CPLOCK_BUCKETS, GFP_KERNEL);
	/* cplock_fair_ms's times; without them the switch does nothing here */
	mp->m_mxfs_cplock_fair = kvcalloc(MXFS_CPLOCK_BUCKETS,
					  sizeof(struct mxfs_cplock_fair), GFP_KERNEL);
	mp->m_mxfs_cplock_get_mean_us = 0;
	if (!mp->m_mxfs_cplock_cached || !mp->m_mxfs_cplock_bastp ||
	    !mp->m_mxfs_cplock_yielded || !mp->m_mxfs_cplock_busy) {
		mxfs_cplock_bitmaps_free(mp);
		return;
	}
	mxfs_v5_dlm_set_plock_bast_notify(mp->m_mxfs_dlm,
					  mxfs_cplock_bast_notify, mp);
}

/*
 * At unmount, while the lock manager is still up and no file is open: stop
 * the handler and the work and hand back every kept grant, exactly once each
 * (test_and_clear: a work run that a notification in flight queued may race
 * this loop), then wait out that run before the lock manager's context goes.
 * The flags stay allocated until mxfs_cplock_free.
 */
void
mxfs_cplock_unmount(struct xfs_mount *mp)
{
	unsigned long	b;

	if (!mp->m_mxfs_cplock_cached)
		return;
	WRITE_ONCE(mp->m_mxfs_cplock_stopping, true);
	smp_mb();
	if (mp->m_mxfs_dlm)
		mxfs_v5_dlm_set_plock_bast_notify(mp->m_mxfs_dlm, NULL, NULL);
	cancel_delayed_work_sync(&mp->m_mxfs_cplock_rel_work);
	for_each_set_bit(b, mp->m_mxfs_cplock_cached, MXFS_CPLOCK_BUCKETS) {
		if (!test_and_clear_bit(b, mp->m_mxfs_cplock_cached))
			continue;
		if (mp->m_mxfs_dlm)
			mxfs_cplock_bucket_put_raw(mp, b);
		atomic_inc(&mxfs_cplock_cache_released);
	}
	cancel_delayed_work_sync(&mp->m_mxfs_cplock_rel_work);
}

/* After the lock manager's shutdown (its receive threads joined): no handler
 * can run any more; free the flags.  A work run a late notification queued
 * finds nothing kept. */
void
mxfs_cplock_free(struct xfs_mount *mp)
{
	if (!mp->m_mxfs_cplock_cached)
		return;
	cancel_delayed_work_sync(&mp->m_mxfs_cplock_rel_work);
	mxfs_cplock_bitmaps_free(mp);
}

/*
 * The bucket's cluster mutex, EX to change this node's records or PR to read
 * the others', retried while another node holds it for its own few I/Os or a
 * dead holder awaits its recovery (the lock layer answers busy until the
 * recovery purges that grant).  0; -EIO when the mount is shut down or the
 * lock layer failed; -EINTR on a fatal signal.  A close keeps waiting while
 * the bucket is busy and returns the lock layer's error otherwise.
 */
/*
 * (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR)
 * cplock_queued: after a refusal, a blocking set (F_SETLKW) waits for the
 * bucket's mutex as a QUEUED ask, two attempts at a time
 * (mxfs_v5_dlm_plock_wait), instead of re-asking no-queue on a timer: the
 * master then grants waiters in arrival order, and the peer is no longer
 * overtaken by the master's own local requests or dropped as a stale no-queue
 * ask -- the unfairness that turns a ~9 s mean cycle into a 30+ s counter tail
 * under a saturated host disk.  The wait holds nothing but this node's busy
 * bit.  A non-blocking set, a close and F_GETLK keep the no-queue path.
 * 0 = no-queue retries only (default, the A/B control).
 */
static int mxfs_cplock_queued;
module_param_named(cplock_queued, mxfs_cplock_queued, int, 0644);
MODULE_PARM_DESC(cplock_queued,
	"a blocking cluster POSIX/OFD lock waits for its record bucket's mutex as a queued (arrival-order) ask after a refusal: 1=on, 0=no-queue retries only (default, the A/B control)");
static atomic_t mxfs_cplock_queued_waits = ATOMIC_INIT(0);
module_param_named(cplock_queued_waits, mxfs_cplock_queued_waits.counter, int, 0444);
MODULE_PARM_DESC(cplock_queued_waits, "read-only: queued bucket-mutex asks made (cplock_queued)");
#define MXFS_CPLOCK_QUEUED_ATTEMPTS	2

/*
 * The tasks inside a queued bucket wait, for the lock manager's
 * fallible-boundary question (v5_acq_fallible_cb): without it the wait is
 * treated as a boundary that cannot fail, so during a page takeover it neither
 * spends its budget nor sees a fatal signal and sleeps uninterruptibly while
 * holding the bucket's busy bit.  Stack entries keyed by task: a task is in at
 * most one bucket wait.
 */
struct mxfs_cplock_qent {
	struct hlist_node	node;
	struct task_struct	*task;
};
static DEFINE_SPINLOCK(mxfs_cplock_q_lock);
static DEFINE_HASHTABLE(mxfs_cplock_q_hash, 6);

int
mxfs_acq_task_fallible_plock(void)
{
	struct mxfs_cplock_qent	*e;
	int			hit = 0;

	spin_lock(&mxfs_cplock_q_lock);
	hash_for_each_possible(mxfs_cplock_q_hash, e, node,
			       (unsigned long)current) {
		if (e->task == current) {
			hit = 1;
			break;
		}
	}
	spin_unlock(&mxfs_cplock_q_lock);
	return hit;
}

/* One queued attempt, registered as a fallible boundary for its duration. */
static int
mxfs_cplock_wait_registered(struct xfs_mount *mp, uint32_t b, bool ex)
{
	struct mxfs_cplock_qent	ent = { .task = current };
	int			rc;

	spin_lock(&mxfs_cplock_q_lock);
	hash_add(mxfs_cplock_q_hash, &ent.node, (unsigned long)current);
	spin_unlock(&mxfs_cplock_q_lock);
	rc = mxfs_v5_dlm_plock_wait(mp->m_mxfs_dlm, b, ex,
				    MXFS_CPLOCK_QUEUED_ATTEMPTS);
	spin_lock(&mxfs_cplock_q_lock);
	hash_del(&ent.node);
	spin_unlock(&mxfs_cplock_q_lock);
	return rc;
}

static int
mxfs_cplock_bucket_get(struct xfs_mount *mp, uint32_t b, bool ex, bool closing,
		       bool can_queue)
{
	unsigned int	backoff = 1;
	bool		refused = false;
	bool		queued = false;	/* a queued ask was made: abandon it on failure */
	int		rc;

	/* cplock_cache: this node kept the grant (EX, which covers a PR) */
	if (mxfs_cplock_is_cached(mp, b) && !xfs_is_shutdown(mp)) {
		atomic_inc(&mxfs_cplock_cache_hits);
		return 0;
	}
	for (;;) {
		if (xfs_is_shutdown(mp)) {
			rc = -EIO;
			goto fail;
		}
		if (refused && can_queue && !closing &&
		    READ_ONCE(mxfs_cplock_queued) &&
		    mxfs_v5_dlm_is_tcp(mp->m_mxfs_dlm)) {
			/* cplock_queued: wait in the master's queue */
			atomic_inc(&mxfs_cplock_queued_waits);
			queued = true;
			rc = mxfs_cplock_wait_registered(mp, b, ex);
			if (rc == 0)
				return 0;
			if (rc == -EINTR)	/* killed inside the wait */
				goto fail;
			/* not yet (a timed-out last attempt), a transport
			 * error the no-queue path also retries, or a stalled
			 * takeover failing this boundary (-EREMCHG): the record
			 * waits on; check the signals and ask again */
			if (rc == -ETIMEDOUT || rc == -ENOTCONN ||
			    rc == -EPIPE || rc == -ECONNRESET ||
			    rc == -EHOSTDOWN || rc == -EREMCHG) {
				if (fatal_signal_pending(current)) {
					rc = -EINTR;
					goto fail;
				}
				if (rc != -ETIMEDOUT)
					schedule_timeout_killable(
						msecs_to_jiffies(64));
				continue;
			}
		} else {
			/* after a refusal, DEMAND: a holder keeping the grant
			 * is told */
			rc = refused ?
			     mxfs_v5_dlm_plock_try_demand(mp->m_mxfs_dlm, b, ex) :
			     mxfs_v5_dlm_plock_try(mp->m_mxfs_dlm, b, ex);
		}
		if (rc == 0)
			return 0;
		refused = true;
		if (rc == -ESHUTDOWN) {
			rc = -EIO;
			goto fail;
		}
		if (rc != -EAGAIN && (closing || rc != -EHOSTDOWN)) {
			pr_warn_ratelimited("mxfs: P-CPLOCK-BUCKET-FAIL bucket=%u ex=%d rc=%d closing=%d -- %s\n",
					    b, ex, rc, closing,
					    closing ? "the close's removal is kept in memory" :
						      "the lock call is refused with EIO");
			rc = closing ? rc : -EIO;
			goto fail;
		}
		if (closing) {
			schedule_timeout_idle(msecs_to_jiffies(backoff));
		} else {
			if (fatal_signal_pending(current)) {
				rc = -EINTR;
				goto fail;
			}
			schedule_timeout_killable(msecs_to_jiffies(backoff));
		}
		if (backoff < 64)
			backoff <<= 1;
	}
fail:
	/* a queued ask left behind would become a grant nobody releases */
	if (queued)
		mxfs_v5_dlm_plock_abandon(mp->m_mxfs_dlm, b, ex);
	return rc;
}

/* The bucket's mutex handed back.  A failure is the lock layer's to retry (TCP
 * re-sends a release until it is acknowledged, CAW publishes a residue). */
static void
mxfs_cplock_bucket_put_raw(struct xfs_mount *mp, uint32_t b)
{
	int	rc = mxfs_v5_dlm_plock_release(mp->m_mxfs_dlm, b);

	if (rc && rc != -ESHUTDOWN)
		pr_warn_ratelimited("mxfs: P-CPLOCK-RELEASE-FAIL bucket=%u rc=%d -- the lock layer owns its retry\n",
				    b, rc);
}

/*
 * The end of an operation on the bucket, its busy bit still held.  `ex`: the
 * grant taken was EX; `keep`: the operation ended normally, so cplock_cache may
 * keep an EX grant.  A conflict or a refusal hands it back (keep false): the
 * peer whose record conflicts needs the mutex to change it.  A kept grant
 * leaves when a peer has asked, when this operation says not to keep, or when
 * the switch has been turned off.
 */
static void
mxfs_cplock_bucket_put(struct xfs_mount *mp, uint32_t b, bool ex, bool keep)
{
	bool	on = READ_ONCE(mxfs_cplock_cache) != 0;

	if (mxfs_cplock_is_cached(mp, b)) {
		if (!keep || !on || test_bit(b, mp->m_mxfs_cplock_bastp))
			mxfs_cplock_release_kept(mp, b);
		return;
	}
	/* the first operation after a hand-back a peer asked for does not
	 * keep (the yielded mark is consumed here either way) */
	if (mp->m_mxfs_cplock_yielded && b < MXFS_CPLOCK_BUCKETS &&
	    test_and_clear_bit(b, mp->m_mxfs_cplock_yielded))
		keep = false;
	if (ex && keep && on && mp->m_mxfs_cplock_cached &&
	    b < MXFS_CPLOCK_BUCKETS &&
	    !test_bit(b, mp->m_mxfs_cplock_bastp)) {
		set_bit(b, mp->m_mxfs_cplock_cached);
		smp_mb__after_atomic();
		/* a peer's request that raced in before the bit was set */
		if (test_bit(b, mp->m_mxfs_cplock_bastp))
			mxfs_cplock_release_kept(mp, b);
		else
			atomic_inc(&mxfs_cplock_cache_kept);
		return;
	}
	if (mp->m_mxfs_cplock_bastp && b < MXFS_CPLOCK_BUCKETS)
		clear_bit(b, mp->m_mxfs_cplock_bastp);
	mxfs_cplock_bucket_put_raw(mp, b);
}

/* how many POSIX and OFD locks this node's processes hold on the inode */
static uint32_t
mxfs_cplock_count(struct inode *inode)
{
	struct file_lock_context *flctx = smp_load_acquire(&inode->i_flctx);
	struct file_lock	*l;
	uint32_t		n = 0;

	if (!flctx)
		return 0;
	spin_lock(&flctx->flc_lock);
	list_for_each_entry(l, &flctx->flc_posix, MXFS_FL_LIST)
		n++;
	spin_unlock(&flctx->flc_lock);
	return n;
}

/*
 * D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR:
 * a read of a regular file by a process of a node that holds a cluster POSIX
 * write lock on it asks the file's cluster lock at EX (XFS_IOLOCK_MXFS_WRINT,
 * xfs/xfs_inode.h).  A write lock held around a read is a read-then-write: the
 * integ soak's counter (lock, read, write+fsync, unlock) paid two serial ledger
 * commits on the master per hand-off -- the release granting the reader PR,
 * then the reader's PR->EX conversion at the write's timestamp update -- and
 * those conversions were 35-40% of every commit the master made.  With the
 * read asking EX the hand-off that grants it also covers the write.  Only the
 * cluster mode changes: the local i_rwsem stays shared, and EX is a stronger
 * grant than the read needs, never a weaker one.  A peer's plain read of the
 * file meanwhile waits for one hand-off it could otherwise have shared, which
 * is why the knob exists; 0 is the A/B control and the default until measured.
 */
static int mxfs_cplock_wr_ex;
module_param_named(cplock_wr_ex, mxfs_cplock_wr_ex, int, 0644);
MODULE_PARM_DESC(cplock_wr_ex,
	"1 = a read of a regular file whose cluster POSIX write lock this node holds asks the file's cluster lock at EX, so the hand-off that grants the read also covers the write that follows; 0 = the read asks PR (default, the A/B control)");
static atomic_t mxfs_cplock_wr_ex_reads = ATOMIC_INIT(0);
module_param_named(cplock_wr_ex_reads, mxfs_cplock_wr_ex_reads.counter, int, 0444);
MODULE_PARM_DESC(cplock_wr_ex_reads,
	"read-only: reads that asked the cluster lock at EX under this node's POSIX write lock (cplock_wr_ex)");

/* whether a process of this node holds a POSIX or OFD write lock on the inode */
static bool
mxfs_cplock_wr_held(struct inode *inode)
{
	struct file_lock_context *flctx = smp_load_acquire(&inode->i_flctx);
	struct file_lock	*l;
	bool			wr = false;

	if (!flctx)
		return false;
	spin_lock(&flctx->flc_lock);
	list_for_each_entry(l, &flctx->flc_posix, MXFS_FL_LIST) {
		if (MXFS_FL_TYPE(l) == F_WRLCK) {
			wr = true;
			break;
		}
	}
	spin_unlock(&flctx->flc_lock);
	return wr;
}

/*
 * The IOLOCK flags a read takes, decided once: the caller passes the same
 * value to every unlock of that read, so the cluster holder released is the
 * one taken even if the POSIX lock changes meanwhile.
 */
unsigned int
mxfs_read_iolock(struct inode *inode)
{
	if (!READ_ONCE(mxfs_cplock_wr_ex) || !mxfs_cluster_plock ||
	    !S_ISREG(inode->i_mode) || !XFS_I(inode)->i_mount->m_mxfs_dlm ||
	    !mxfs_cplock_wr_held(inode))
		return XFS_IOLOCK_SHARED;
	atomic_inc(&mxfs_cplock_wr_ex_reads);
	return XFS_IOLOCK_SHARED | XFS_IOLOCK_MXFS_WRINT;
}

/* This node's POSIX and OFD locks on the inode as records, at most cap of
 * them in recs; returns how many there are (more than cap: they did not fit). */
static uint32_t
mxfs_cplock_collect(struct inode *inode, xfs_ino_t ino, uint32_t igen,
		    struct mxfs_plock_rec *recs, uint32_t cap)
{
	struct file_lock_context *flctx = smp_load_acquire(&inode->i_flctx);
	struct file_lock	*l;
	uint32_t		n = 0;

	if (!flctx)
		return 0;
	spin_lock(&flctx->flc_lock);
	list_for_each_entry(l, &flctx->flc_posix, MXFS_FL_LIST) {
		if (n < cap) {
			struct mxfs_plock_rec *r = &recs[n];

			r->ino = ino;
			r->igen = igen;
			r->start = l->fl_start;
			r->end = l->fl_end;
			r->pid = MXFS_FL_PID(l);
			r->type = MXFS_FL_TYPE(l) == F_WRLCK ? MXFS_PLOCK_WR :
							       MXFS_PLOCK_RD;
			r->ofd = (MXFS_FL_FLAGS(l) & FL_OFDLCK) != 0;
		}
		n++;
	}
	spin_unlock(&flctx->flc_lock);
	return n;
}

/* whether the unlock `fl` would remove or shrink anything its owner holds */
static bool
mxfs_cplock_unlock_hits(struct inode *inode, struct file_lock *fl)
{
	struct file_lock_context *flctx = smp_load_acquire(&inode->i_flctx);
	struct file_lock	*l;
	bool			hit = false;

	if (!flctx)
		return false;
	spin_lock(&flctx->flc_lock);
	list_for_each_entry(l, &flctx->flc_posix, MXFS_FL_LIST) {
		if (MXFS_FL_OWNER(l) == MXFS_FL_OWNER(fl) &&
		    l->fl_start <= fl->fl_end && fl->fl_start <= l->fl_end) {
			hit = true;
			break;
		}
	}
	spin_unlock(&flctx->flc_lock);
	return hit;
}

/*
 * A set or an unlock (F_SETLK, F_SETLKW and their OFD and 64-bit forms, and a
 * close's unlock).  Returns what the VFS's posix_lock_file returned (0,
 * FILE_LOCK_DEFERRED, -EAGAIN, -EDEADLK, ...), -EAGAIN for a conflict on
 * another node, -ERESTARTSYS when a wait for one is interrupted, -ENOLCK when
 * the slot has no room for the records, or -EIO.
 */
static int
mxfs_cplock_set(struct file *file, struct xfs_mount *mp, struct inode *inode,
		struct file_lock *fl)
{
	struct xfs_inode	*ip = XFS_I(inode);
	struct mxfs_v5_dlm	*ctx = mp->m_mxfs_dlm;
	uint32_t		b = mxfs_v5_dlm_plock_bucket(ip->i_ino);
	uint32_t		igen = inode->i_generation;
	bool			unlock = MXFS_FL_TYPE(fl) == F_UNLCK;
	bool			closing = unlock &&
					  (MXFS_FL_FLAGS(fl) & FL_CLOSE);
	bool			can_sleep = !unlock &&
					    (MXFS_FL_FLAGS(fl) & FL_SLEEP);
	struct mxfs_plock_rec	want, found, *recs;
	unsigned int		backoff = 1;
	uint32_t		cap, n;
	int			rc, prc;
	/* instrument (both modes): a blocking set's whole wait, its record
	 * conflicts and peek backoffs, and any cplock_fair_ms wait */
	u64			t_set0 = ktime_get_ns(), t_get;
	unsigned int		conflicts = 0, peeks = 0, fair_waited = 0;
	struct mxfs_cplock_fair	*fair = mxfs_cplock_fair_of(mp, b);

	if (can_sleep) {
		rc = mxfs_cplock_fair_wait(mp, b, &fair_waited);
		if (rc)
			return rc;
	}
	for (;;) {
		rc = mxfs_cplock_enter(mp, b, closing);
		if (rc)
			return rc;
		/* an unlock of nothing its owner holds changes no record */
		if (unlock && !mxfs_cplock_unlock_hits(inode, fl)) {
			rc = posix_lock_file(file, fl, NULL);
			mxfs_cplock_exit(mp, b);
			return rc;
		}
		if (can_sleep && READ_ONCE(mxfs_cplock_peek)) {
			/* cplock_peek: a conflict the records already show is
			 * waited out without taking the mutex */
			memset(&want, 0, sizeof(want));
			want.ino = ip->i_ino;
			want.igen = igen;
			want.start = fl->fl_start;
			want.end = fl->fl_end;
			want.type = MXFS_FL_TYPE(fl) == F_WRLCK ? MXFS_PLOCK_WR :
								  MXFS_PLOCK_RD;
			if (mxfs_v5_dlm_plock_find(ctx, b, &want, &found) == 1) {
				atomic_inc(&mxfs_cplock_peek_backoffs);
				peeks++;
				/* the record's owner needs the mutex to change
				 * it: a kept grant goes back before the wait */
				if (mxfs_cplock_is_cached(mp, b))
					mxfs_cplock_release_kept(mp, b);
				mxfs_cplock_exit(mp, b);
				if (signal_pending(current))
					return -ERESTARTSYS;
				if (xfs_is_shutdown(mp))
					return -EIO;
				msleep_interruptible(backoff + (current->pid % (backoff + 1)));
				if (backoff < 64)
					backoff <<= 1;
				continue;
			}
		}
		t_get = ktime_get_ns();
		rc = mxfs_cplock_bucket_get(mp, b, true, closing, can_sleep);
		if (rc) {
			if (closing)
				goto close_unpublished;
			mxfs_cplock_exit(mp, b);
			return rc;
		}
		{
			/* the running mean cplock_fair_ms scales its wait by */
			u64 dt = div_u64(ktime_get_ns() - t_get, NSEC_PER_USEC);
			u64 m = READ_ONCE(mp->m_mxfs_cplock_get_mean_us);

			WRITE_ONCE(mp->m_mxfs_cplock_get_mean_us,
				   m ? div_u64(7 * m + dt, 8) : dt);
		}
		if (unlock)
			break;
		memset(&want, 0, sizeof(want));
		want.ino = ip->i_ino;
		want.igen = igen;
		want.start = fl->fl_start;
		want.end = fl->fl_end;
		want.type = MXFS_FL_TYPE(fl) == F_WRLCK ? MXFS_PLOCK_WR :
							  MXFS_PLOCK_RD;
		rc = mxfs_v5_dlm_plock_find(ctx, b, &want, &found);
		if (rc == 0)
			break;
		/* a conflict (or a failed read): hand the mutex back, the
		 * record's owner needs it */
		mxfs_cplock_bucket_put(mp, b, true, false);
		mxfs_cplock_exit(mp, b);
		if (rc < 0) {
			pr_warn_ratelimited("mxfs: P-CPLOCK-FIND-FAIL ino=%llu bucket=%u rc=%d -- the lock call is refused with EIO\n",
					    (unsigned long long)ip->i_ino, b, rc);
			return -EIO;
		}
		/* another node holds a conflicting lock */
		conflicts++;
		if (!can_sleep)
			return -EAGAIN;
		if (signal_pending(current))
			return -ERESTARTSYS;
		if (xfs_is_shutdown(mp))
			return -EIO;
		msleep_interruptible(backoff + (current->pid % (backoff + 1)));
		if (backoff < 64)
			backoff <<= 1;
	}

	/*
	 * The mutex is held EX and the other nodes' records allow the lock.
	 * Room first: a lock can split one of its owner's ranges into three,
	 * an unlock one into two, a close's unlock only removes.
	 */
	cap = mxfs_cplock_count(inode) + (closing ? 0 : unlock ? 1 : 2);
	recs = kmalloc_array(cap ? cap : 1, sizeof(*recs), GFP_KERNEL);
	rc = recs ? mxfs_v5_dlm_plock_reserve(ctx, b, ip->i_ino, cap) : -ENOMEM;
	if (rc) {
		kfree(recs);
		mxfs_cplock_bucket_put(mp, b, true, false);
		if (closing)
			goto close_unpublished;
		mxfs_cplock_exit(mp, b);
		return rc;
	}
	rc = posix_lock_file(file, fl, NULL);
	if (rc) {
		/* the VFS's list did not change (a wait on this node, a local
		 * conflict, a deadlock, no memory): nothing to publish */
		mxfs_v5_dlm_plock_unreserve(ctx, b);
	} else {
		n = mxfs_cplock_collect(inode, ip->i_ino, igen, recs, cap);
		prc = n <= cap ? mxfs_v5_dlm_plock_publish(ctx, b, ip->i_ino,
							   recs, n) : -EOVERFLOW;
		if (prc) {
			pr_err("mxfs: P-CPLOCK-PUBLISH-FAIL ino=%llu bucket=%u records=%u cap=%u rc=%d -- this node's lock records do not say what it holds; shutting the mount down\n",
			       (unsigned long long)ip->i_ino, b, n, cap, prc);
			mxfs_v5_dlm_plock_unreserve(ctx, b);
			xfs_force_shutdown(mp, SHUTDOWN_META_IO_ERROR);
			if (!unlock)
				rc = -EIO;
		} else if (fair) {
			/* published: what cplock_fair_ms compares a peer's ask to */
			if (unlock)
				WRITE_ONCE(fair->unlock_ns, ktime_get_ns());
			else
				WRITE_ONCE(fair->lock_ns, ktime_get_ns());
		}
	}
	kfree(recs);
	/* a normal end may keep the grant (cplock_cache); a shutdown never */
	mxfs_cplock_bucket_put(mp, b, true, !xfs_is_shutdown(mp));
	mxfs_cplock_exit(mp, b);
	if (can_sleep) {
		u64 waited = div_u64(ktime_get_ns() - t_set0, NSEC_PER_MSEC);

		if (waited >= 5000)
			pr_warn_ratelimited("mxfs: P-CPLOCK-WAIT-LONG ino=%llu bucket=%u waited_ms=%llu conflicts=%u peeks=%u fair_wait_ms=%u get_mean_us=%llu rc=%d -- a blocking POSIX/OFD lock's whole wait; conflicts = mutex takes that found another node's record in force\n",
					    (unsigned long long)ip->i_ino, b,
					    (unsigned long long)waited, conflicts, peeks,
					    fair_waited,
					    (unsigned long long)READ_ONCE(mp->m_mxfs_cplock_get_mean_us),
					    rc);
	}
	return rc;

close_unpublished:
	/*
	 * A close's unlock without the mutex or without room, still inside
	 * the operation's bit: the VFS's list loses the locks (a closed file
	 * must keep none), and this node's records of the inode shrink in
	 * memory, to be published with the bucket's next change.  Nothing is
	 * written now, so the disk keeps showing the locks: the other nodes
	 * are excluded too much meanwhile, never too little.
	 */
	rc = posix_lock_file(file, fl, NULL);
	cap = mxfs_cplock_count(inode);
	recs = kmalloc_array(cap ? cap : 1, sizeof(*recs), GFP_KERNEL);
	if (recs) {
		n = mxfs_cplock_collect(inode, ip->i_ino, igen, recs, cap);
		if (n <= cap)
			mxfs_v5_dlm_plock_forget(ctx, b, ip->i_ino, recs, n);
		kfree(recs);
	}
	mxfs_cplock_exit(mp, b);
	return rc;
}

/*
 * F_GETLK and F_OFD_GETLK: this node's conflicting lock first, then another
 * node's.  0 with the conflict in *fl, or F_UNLCK in its type; -EINTR on a
 * fatal signal; -EIO.
 */
static int
mxfs_cplock_test(struct file *file, struct xfs_mount *mp, struct inode *inode,
		 struct file_lock *fl)
{
	struct xfs_inode	*ip = XFS_I(inode);
	uint32_t		b = mxfs_v5_dlm_plock_bucket(ip->i_ino);
	struct mxfs_plock_rec	want, found;
	int			rc;

	memset(&want, 0, sizeof(want));
	want.ino = ip->i_ino;
	want.igen = inode->i_generation;
	want.start = fl->fl_start;
	want.end = fl->fl_end;
	want.type = MXFS_FL_TYPE(fl) == F_WRLCK ? MXFS_PLOCK_WR : MXFS_PLOCK_RD;
	posix_test_lock(file, fl);
	if (MXFS_FL_TYPE(fl) != F_UNLCK)
		return 0;
	rc = mxfs_cplock_enter(mp, b, false);
	if (rc)
		return rc;
	rc = mxfs_cplock_bucket_get(mp, b, false, false, false);
	if (rc) {
		mxfs_cplock_exit(mp, b);
		return rc;
	}
	rc = mxfs_v5_dlm_plock_find(mp->m_mxfs_dlm, b, &want, &found);
	/* a PR is never kept; a kept EX that answered it stays kept */
	mxfs_cplock_bucket_put(mp, b, false, true);
	mxfs_cplock_exit(mp, b);
	if (rc < 0) {
		pr_warn_ratelimited("mxfs: P-CPLOCK-FIND-FAIL ino=%llu bucket=%u rc=%d -- F_GETLK refused with EIO\n",
				    (unsigned long long)ip->i_ino, b, rc);
		return -EIO;
	}
	if (rc == 0)
		return 0;	/* F_UNLCK, as posix_test_lock left it */
	/* reported as locks_copy_conflock reports a conflict: the holder's
	 * type, range and flags, no file and no owner of this node's */
	MXFS_FL_TYPE(fl) = found.type == MXFS_PLOCK_WR ? F_WRLCK : F_RDLCK;
	MXFS_FL_FLAGS(fl) = FL_POSIX | (found.ofd ? FL_OFDLCK : 0);
	MXFS_FL_PID(fl) = found.pid > 0 ? -found.pid : -1;
	MXFS_FL_OWNER(fl) = NULL;
	MXFS_FL_FILE(fl) = NULL;
	fl->fl_start = found.start;
	fl->fl_end = found.end;
	return 0;
}

STATIC int
xfs_file_lock(
	struct file		*file,
	int			cmd,
	struct file_lock	*fl)
{
	struct inode		*inode = file_inode(file);
	struct xfs_mount	*mp = XFS_I(inode)->i_mount;

	/* what the VFS does with no ->lock: nothing to cancel here, since no
	 * request is ever left pending in this method */
	if (cmd == F_CANCELLK)
		return 0;
	if (!mxfs_cluster_plock || !mp->m_mxfs_dlm) {
		if (IS_GETLK(cmd)) {
			posix_test_lock(file, fl);
			return 0;
		}
		return posix_lock_file(file, fl, NULL);
	}
	if (!(MXFS_FL_FLAGS(fl) & FL_POSIX))
		return -ENOLCK;
	if (!mxfs_v5_dlm_plock_ready(mp->m_mxfs_dlm)) {
		/* a close must still drop the VFS's locks; P-PLOCK-UNAVAILABLE
		 * at mount said why nothing else is served */
		if (MXFS_FL_TYPE(fl) == F_UNLCK &&
		    (MXFS_FL_FLAGS(fl) & FL_CLOSE))
			return posix_lock_file(file, fl, NULL);
		return -ENOLCK;
	}
	if (IS_GETLK(cmd))
		return mxfs_cplock_test(file, mp, inode, fl);
	return mxfs_cplock_set(file, mp, inode, fl);
}

/*
 * File leases are refused: F_SETLEASE, and the kernel's own lease users
 * (nfsd's delegations and pNFS layouts, Samba's kernel oplocks).  A lease
 * promises its holder that a conflicting open, truncate or rename is
 * announced to it before that proceeds.  The VFS keeps leases in the in-core
 * inode's own list, so only an open on the holder's node would ever break
 * one: a holder caching under its lease would go on serving data another node
 * had changed, and later write its cached copy over that node's.  A node
 * alone is no exception, since another node may mount at any moment and
 * nothing would break the leases granted before it came.
 *
 * Refusal is what every lease user is built to meet: nfsd hands out no
 * delegation or layout, Samba grants no kernel oplock, and each serves the
 * file uncached.  An F_UNLCK still reaches the VFS, so a lease granted while
 * dbg_lease_node_local was set can be given up.
 */
static int mxfs_dbg_lease_node_local;
module_param_named(dbg_lease_node_local, mxfs_dbg_lease_node_local, int, 0644);
MODULE_PARM_DESC(dbg_lease_node_local,
	"Test only: 1 = grant file leases node-locally (the VFS's generic_setlease), which no other node's open ever breaks; 0 = refuse every lease (default)");
static atomic_t mxfs_lease_refused_n = ATOMIC_INIT(0);
module_param_named(lease_refused_n, mxfs_lease_refused_n.counter, int, 0444);
MODULE_PARM_DESC(lease_refused_n,
	"lease requests refused (F_SETLEASE, nfsd delegations and layouts, Samba kernel oplocks)");

#if defined(MXFS_HAVE_SETLEASE_FILE_LEASE)
#define MXFS_SETLEASE_ARGS	int arg, struct file_lease **flp, void **priv
#elif defined(MXFS_HAVE_SETLEASE_INT_FILE_LOCK)
#define MXFS_SETLEASE_ARGS	int arg, struct file_lock **flp, void **priv
#else
#define MXFS_SETLEASE_ARGS	long arg, struct file_lock **flp, void **priv
#endif

static int
xfs_file_setlease(
	struct file		*file,
	MXFS_SETLEASE_ARGS)
{
	if (arg == F_UNLCK || READ_ONCE(mxfs_dbg_lease_node_local))
		return generic_setlease(file, arg, flp, priv);
	atomic_inc(&mxfs_lease_refused_n);
	return -EINVAL;
}

const struct file_operations xfs_file_operations = {
	.llseek		= xfs_file_llseek,
	.read_iter	= xfs_file_read_iter,
	.write_iter	= xfs_file_write_iter,
	.splice_read	= xfs_file_splice_read,
	.splice_write	= iter_file_splice_write,
	.iopoll		= iocb_bio_iopoll,
	.unlocked_ioctl	= xfs_file_ioctl,
#ifdef CONFIG_COMPAT
	.compat_ioctl	= xfs_file_compat_ioctl,
#endif
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
	.mmap_prepare	= xfs_file_mmap_prepare,
#else
	.mmap		= xfs_file_mmap,
#endif
	.open		= xfs_file_open,
	.release	= xfs_file_release,
	.fsync		= xfs_file_fsync,
	.lock		= xfs_file_lock,
	.flock		= xfs_file_flock,
	.get_unmapped_area = thp_get_unmapped_area,
	.fallocate	= xfs_file_fallocate,
	.fadvise	= xfs_file_fadvise,
	.remap_file_range = xfs_file_remap_range,
	/* fop_flags arrived with its FOP_* macros, so the macro says whether
	 * the member exists; a 6.15 gate left it unset on 6.12, where io_uring
	 * then serialized every O_DIRECT write to a file */
#ifdef FOP_BUFFER_RASYNC
	.fop_flags	= FOP_MMAP_SYNC | FOP_BUFFER_RASYNC |
			  FOP_BUFFER_WASYNC | FOP_DIO_PARALLEL_WRITE |
			  MXFS_FOP_DONTCACHE,
#endif
	.setlease	= xfs_file_setlease,
};

const struct file_operations xfs_dir_file_operations = {
	.open		= xfs_dir_open,
	.read		= generic_read_dir,
	.iterate_shared	= xfs_file_readdir,
	.llseek		= generic_file_llseek,
	.unlocked_ioctl	= xfs_file_ioctl,
#ifdef CONFIG_COMPAT
	.compat_ioctl	= xfs_file_compat_ioctl,
#endif
	.fsync		= xfs_dir_fsync,
	.setlease	= xfs_file_setlease,
	.flock		= xfs_file_flock,
};
