// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2000-2005 Silicon Graphics, Inc.
 * All Rights Reserved.
 */
#include "xfs_platform.h"
#include <linux/namei.h>	/* CREATEINT: LOOKUP_CREATE/LOOKUP_EXCL */
#include "xfs_fs.h"
#include "xfs_shared.h"
#include "xfs_format.h"
#include "xfs_log_format.h"
#include "xfs_trans_resv.h"
#include "xfs_mount.h"
#include "xfs_inode.h"
#include "xfs_acl.h"
#include "xfs_quota.h"
#include "xfs_da_format.h"
#include "xfs_da_btree.h"
#include "xfs_attr.h"
#include "xfs_trans.h"
#include "xfs_trans_space.h"
#include "xfs_bmap_btree.h"
#include "xfs_trace.h"
#include "xfs_icache.h"
#include "xfs_symlink.h"
#include "xfs_mxfs_dirshard.h"	/* sharded-parent dispatch */
#include "xfs_dir2.h"
#include "xfs_iomap.h"
#include "xfs_error.h"
#include "xfs_ioctl.h"
#include "xfs_xattr.h"
#include "xfs_file.h"
#include "xfs_bmap.h"
#include "xfs_zone_alloc.h"
#include "xfs_rtbitmap.h"	/* xfs_extlen_to_rtxmod (fileattr) */

/* igrab call-site attribution — see mxfs_igrab_tracked. */
#define igrab(vi) mxfs_igrab_tracked((vi), __LINE__, 3)
#define iput(vi) mxfs_iput_tracked((vi), __LINE__, 3)

#include <linux/posix_acl.h>
#include <linux/security.h>
#include <linux/iversion.h>
#include <linux/fiemap.h>

struct mxfs_v5_dlm;

/*
 * Directories have different lock order w.r.t. mmap_lock compared to regular
 * files. This is due to readdir potentially triggering page faults on a user
 * buffer inside filldir(), and this happens with the ilock on the directory
 * held. For regular files, the lock order is the other way around - the
 * mmap_lock is taken during the page fault, and then we lock the ilock to do
 * block mapping. Hence we need a different class for the directory ilock so
 * that lockdep can tell them apart.  Directories in the metadata directory
 * tree get a separate class so that lockdep reports will warn us if someone
 * ever tries to lock regular directories after locking metadata directories.
 */
static struct lock_class_key xfs_nondir_ilock_class;
static struct lock_class_key xfs_dir_ilock_class;

static int
xfs_initxattrs(
	struct inode		*inode,
	const struct xattr	*xattr_array,
	void			*fs_info)
{
	const struct xattr	*xattr;
	struct xfs_inode	*ip = XFS_I(inode);
	int			error = 0;

	for (xattr = xattr_array; xattr->name != NULL; xattr++) {
		struct xfs_da_args	args = {
			.dp		= ip,
			.attr_filter	= XFS_ATTR_SECURE,
			.name		= xattr->name,
			.namelen	= strlen(xattr->name),
			.value		= xattr->value,
			.valuelen	= xattr->value_len,
		};
		error = xfs_attr_change(&args, XFS_ATTRUPDATE_UPSERT);
		if (error < 0)
			break;
	}
	return error;
}

/*
 * Hook in SELinux.  This is not quite correct yet, what we really need
 * here (as we do for default ACLs) is a mechanism by which creation of
 * these attrs can be journalled at inode creation time (along with the
 * inode, of course, such that log replay can't cause these to be lost).
 */
int
xfs_inode_init_security(
	struct inode	*inode,
	struct inode	*dir,
	const struct qstr *qstr)
{
	return security_inode_init_security(inode, dir, qstr,
					     &xfs_initxattrs, NULL);
}

static void
xfs_dentry_to_name(
	struct xfs_name	*namep,
	struct dentry	*dentry)
{
	namep->name = dentry->d_name.name;
	namep->len = dentry->d_name.len;
	namep->type = XFS_DIR3_FT_UNKNOWN;
}

static int
xfs_dentry_mode_to_name(
	struct xfs_name	*namep,
	struct dentry	*dentry,
	int		mode)
{
	namep->name = dentry->d_name.name;
	namep->len = dentry->d_name.len;
	namep->type = xfs_mode_to_ftype(mode);

	if (unlikely(namep->type == XFS_DIR3_FT_UNKNOWN))
		return -EFSCORRUPTED;

	return 0;
}

STATIC void
xfs_cleanup_inode(
	struct inode	*dir,
	struct inode	*inode,
	struct dentry	*dentry)
{
	struct xfs_name	teardown;

	/* Oh, the horror.
	 * If we can't add the ACL or we fail in
	 * xfs_inode_init_security we must back out.
	 * ENOSPC can hit here, among other things.
	 */
	xfs_dentry_to_name(&teardown, dentry);

	xfs_remove(XFS_I(dir), &teardown, XFS_I(inode));
}

/*
 * Check to see if we are likely to need an extended attribute to be added to
 * the inode we are about to allocate. This allows the attribute fork to be
 * created during the inode allocation, reducing the number of transactions we
 * need to do in this fast path.
 *
 * The security checks are optimistic, but not guaranteed. The two LSMs that
 * require xattrs to be added here (selinux and smack) are also the only two
 * LSMs that add a sb->s_security structure to the superblock. Hence if security
 * is enabled and sb->s_security is set, we have a pretty good idea that we are
 * going to be asked to add a security xattr immediately after allocating the
 * xfs inode and instantiating the VFS inode.
 */
static inline bool
xfs_create_need_xattr(
	struct inode	*dir,
	struct posix_acl *default_acl,
	struct posix_acl *acl)
{
	if (acl)
		return true;
	if (default_acl)
		return true;
#if IS_ENABLED(CONFIG_SECURITY)
	if (dir->i_sb->s_security)
		return true;
#endif
	return false;
}

/*
 * dbg_mkdir_setup_delay_ms (TEST ONLY; 0, off, by default): a new directory's
 * create on a cluster mount sleeps this long after xfs_create returns and
 * before xfs_finish_inode_setup clears XFS_INEW.  xfs_create has released the
 * parent's and the child's inode locks by then, so a publish drain that a
 * peer's BAST on the parent starts inside the sleep pops a child that is still
 * XFS_INEW: H-DIR3 of D-SURVIVOR-REFUSES-A-VICTIM-TXN-WITH-CLASSLESS-DIR-
 * IMAGES-AND-QUARANTINES-AGS, where the drain's INCORE lookup refuses such a
 * child and its claim installs nothing.  It changes when the setup finishes,
 * never what it does.  dbg_mkdir_setup_delay_n counts the delays.
 */
static int mxfs_dbg_mkdir_setup_delay_ms;
module_param_named(dbg_mkdir_setup_delay_ms, mxfs_dbg_mkdir_setup_delay_ms,
		   int, 0644);
MODULE_PARM_DESC(dbg_mkdir_setup_delay_ms,
	"TEST ONLY: a new directory's create sleeps this many ms between xfs_create and xfs_finish_inode_setup, no inode lock held (0 = off)");
static atomic_t mxfs_dbg_mkdir_setup_delay_n = ATOMIC_INIT(0);
module_param_named(dbg_mkdir_setup_delay_n, mxfs_dbg_mkdir_setup_delay_n.counter,
		   int, 0444);
MODULE_PARM_DESC(dbg_mkdir_setup_delay_n,
	"directory creates dbg_mkdir_setup_delay_ms held before xfs_finish_inode_setup since load");

STATIC int
xfs_generic_create(
	struct mnt_idmap	*idmap,
	struct inode		*dir,
	struct dentry		*dentry,
	umode_t			mode,
	dev_t			rdev,
	struct file		*tmpfile)	/* unnamed file */
{
	struct xfs_icreate_args	args = {
		.idmap		= idmap,
		.pip		= XFS_I(dir),
		.rdev		= rdev,
		.mode		= mode,
	};
	struct inode		*inode;
	struct xfs_inode	*ip = NULL;
	struct posix_acl	*default_acl, *acl;
	struct xfs_name		name;
	int			error;

	/*
	 * Irix uses Missed'em'V split, but doesn't want to see
	 * the upper 5 bits of (14bit) major.
	 */
	if (S_ISCHR(args.mode) || S_ISBLK(args.mode)) {
		if (unlikely(!sysv_valid_dev(args.rdev) ||
			     MAJOR(args.rdev) & ~0x1ff))
			return -EINVAL;
	} else {
		args.rdev = 0;
	}

	/* D-0515: never build a create/mkdir/mknod/tmpfile transaction
	 * under a quarantined (or stale) parent — see mxfs_quar_gate_op. */
	error = mxfs_quar_gate_op(XFS_I(dir), tmpfile ? "tmpfile" : "create");
	if (unlikely(error))
		return error;

	/*
	 * (docs/dir-sharding.md, stage 2 Model A): under a sharded
	 * parent only named non-directory creates are routed to a shard;
	 * mkdir (a child whose ".." would name a container) and O_TMPFILE (a
	 * later linkat would need routing) are refused, never mis-parented.
	 */
	if (mxfs_is_dirshard_parent(XFS_I(dir)) &&
	    (tmpfile || S_ISDIR(args.mode)))
		return -EOPNOTSUPP;

	error = posix_acl_create(dir, &args.mode, &default_acl, &acl);
	if (error)
		return error;

	/* Verify mode is valid also for tmpfile case */
	error = xfs_dentry_mode_to_name(&name, dentry, args.mode);
	if (unlikely(error))
		goto out_free_acl;

	/*
	 * INSTR (instrumented): capture EVERY create's PARENT dir inode + the
	 * dentry's pre-create positive/negative state.  The create-race-loser
	 * blocker (test_unlink_visibility: a node that lost the unlink_visibility
	 * mkdir creates ZERO files into the shared winner dir — P105-CREATE-PARENT
	 * never fires for it) means its `echo > dir/file` creates either never
	 * reach here or reach here with the WRONG parent inode (its abandoned
	 * loser dir).  This probe (BEFORE xfs_create) shows which.  Ratelimited. */
	{ extern int mxfs_instr_enabled; extern int mxfs_dirwr_enabled;
	if (unlikely(mxfs_dirwr_enabled || mxfs_instr_enabled) &&
	    XFS_I(dir)->i_mount->m_mxfs_dlm)
		mxfs_probe_ratelimited(
			"mxfs: P-GENCREATE dir_ino=%llu dir_mode=0%o pos=%d name=%.*s\n",
			(unsigned long long)XFS_I(dir)->i_ino,
			dir->i_mode,
			d_really_is_positive(dentry) ? 1 : 0,
			(int)dentry->d_name.len, dentry->d_name.name);
	}

	if (!tmpfile) {
		if (xfs_create_need_xattr(dir, default_acl, acl))
			args.flags |= XFS_ICREATE_INIT_XATTRS;

		if (mxfs_is_dirshard_parent(XFS_I(dir)))
			error = mxfs_dirshard_create(idmap, XFS_I(dir), &name,
						     args.mode, args.rdev,
						     args.flags, &ip);
		else
			error = xfs_create(&args, &name, &ip);
		/*
		 * MXFS Mode A fix: xfs_create returns -EEXIST only in
		 * the cross-node create-race case.  The VFS dentry is still
		 * NEGATIVE (our stale lookup) and XFS has no d_revalidate, so a
		 * later stat() would reuse it and wrongly return ENOENT --
		 * breaking `mkdir -p` (stats on EEXIST) and the cluster test
		 * barriers.  Drop the stale negative dentry so the next lookup
		 * re-resolves and sees the peer's directory.
		 */
		if (error == -EEXIST && XFS_I(dir)->i_mount->m_mxfs_dlm &&
		    !d_really_is_positive(dentry))
			d_drop(dentry);
	} else {
		args.flags |= XFS_ICREATE_TMPFILE;

		/*
		 * If this temporary file will not be linkable, don't bother
		 * creating an attr fork to receive a parent pointer.
		 */
		if (tmpfile->f_flags & O_EXCL)
			args.flags |= XFS_ICREATE_UNLINKABLE;

		error = xfs_create_tmpfile(&args, &ip);
	}
	if (unlikely(error))
		goto out_free_acl;

	inode = VFS_I(ip);

	/* dbg_mkdir_setup_delay_ms: see its declaration.  No inode lock is
	 * held here: xfs_create released the parent's and the child's. */
	if (unlikely(READ_ONCE(mxfs_dbg_mkdir_setup_delay_ms) > 0) &&
	    !tmpfile && S_ISDIR(args.mode) && ip->i_mount->m_mxfs_dlm) {
		atomic_inc(&mxfs_dbg_mkdir_setup_delay_n);
		msleep(READ_ONCE(mxfs_dbg_mkdir_setup_delay_ms));
	}

	error = xfs_inode_init_security(inode, dir, &dentry->d_name);
	if (unlikely(error))
		goto out_cleanup_inode;

	if (default_acl) {
		error = __xfs_set_acl(inode, default_acl, ACL_TYPE_DEFAULT);
		if (error)
			goto out_cleanup_inode;
	}
	if (acl) {
		error = __xfs_set_acl(inode, acl, ACL_TYPE_ACCESS);
		if (error)
			goto out_cleanup_inode;
	}

	xfs_setup_iops(ip);

	if (tmpfile) {
		/*
		 * The VFS requires that any inode fed to d_tmpfile must have
		 * nlink == 1 so that it can decrement the nlink in d_tmpfile.
		 * However, we created the temp file with nlink == 0 because
		 * we're not allowed to put an inode with nlink > 0 on the
		 * unlinked list.  Therefore we have to set nlink to 1 so that
		 * d_tmpfile can immediately set it back to zero.
		 */
		mxfs_set_nlink(ip, 1);
		d_tmpfile(tmpfile, inode);
		/* shadow ledger: d_tmpfile's internal drop_nlink took
		 * i_nlink back to 0 and INC'd s_remove_count outside our
		 * wrappers — re-arm the accounted flag to match. */
		if (inode->i_nlink == 0) {
			xfs_iflags_set(ip, MXFS_IF_RMC_ACCT);
			ip->i_rmc_last0_ra = __builtin_return_address(0);
		}
	} else
		d_instantiate(dentry, inode);

	xfs_finish_inode_setup(ip);

 out_free_acl:
	posix_acl_release(default_acl);
	posix_acl_release(acl);
	return error;

 out_cleanup_inode:
	xfs_finish_inode_setup(ip);
	if (!tmpfile)
		xfs_cleanup_inode(dir, inode, dentry);
	xfs_irele(ip);
	goto out_free_acl;
}

STATIC int
xfs_vn_mknod(
	struct mnt_idmap	*idmap,
	struct inode		*dir,
	struct dentry		*dentry,
	umode_t			mode,
	dev_t			rdev)
{
	return xfs_generic_create(idmap, dir, dentry, mode, rdev, NULL);
}

STATIC int
xfs_vn_create(
	struct mnt_idmap	*idmap,
	struct inode		*dir,
	struct dentry		*dentry,
	umode_t			mode,
	bool			excl)
{
	int			error;

	error = xfs_generic_create(idmap, dir, dentry, mode, 0, NULL);
	/*
	 * 0.75.48 (D-0921): on a multi-node mount -EEXIST from a create means
	 * this node lost the cross-node create race — its lookup found the
	 * name absent, a peer created it first, and xfs_create's loser branch
	 * orphaned this node's allocation (P127-EEXIST-LOSER).  The VFS hands
	 * a create error straight to open(2), and for O_CREAT without O_EXCL
	 * POSIX requires the open to succeed on the file that now exists: on
	 * the two-node TCP rig the losing appender's first 64 KiB record was
	 * never written (lap s525e, B1 missing, EEXIST discarded by the
	 * shell).  The negative dentry is already dropped above; -ESTALE makes
	 * do_filp_open retry the whole open once with LOOKUP_REVAL, so the
	 * name is re-resolved under the reloaded directory and the open lands
	 * on the winner's inode with the VFS's own O_TRUNC and permission
	 * handling.  Instantiating the winner from here would set
	 * FMODE_CREATED and skip both.  O_EXCL keeps EEXIST: that is the
	 * answer it asked for.
	 */
	if (error == -EEXIST && !excl && XFS_I(dir)->i_mount->m_mxfs_dlm)
		error = -ESTALE;
	return error;
}

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)
STATIC struct dentry *
xfs_vn_mkdir(
	struct mnt_idmap	*idmap,
	struct inode		*dir,
	struct dentry		*dentry,
	umode_t			mode)
{
	return ERR_PTR(xfs_generic_create(idmap, dir, dentry, mode | S_IFDIR, 0, NULL));
}
#else
STATIC int
xfs_vn_mkdir(
	struct mnt_idmap	*idmap,
	struct inode		*dir,
	struct dentry		*dentry,
	umode_t			mode)
{
	return xfs_generic_create(idmap, dir, dentry, mode | S_IFDIR, 0, NULL);
}
#endif

STATIC struct dentry *
xfs_vn_lookup(
	struct inode	*dir,
	struct dentry	*dentry,
	unsigned int flags)
{
	struct inode *inode;
	struct xfs_inode *cip;
	struct xfs_name	name;
	int		error;

	if (dentry->d_name.len >= MAXNAMELEN)
		return ERR_PTR(-ENAMETOOLONG);

	/* D-0515: a quarantined directory's names come from a torn
	 * platter — refuse the lookup rather than instantiate them. */
	error = mxfs_quar_gate_op(XFS_I(dir), "lookup");
	if (unlikely(error))
		return ERR_PTR(error);

	xfs_dentry_to_name(&name, dentry);
	{
		extern int mxfs_create_intent_rename;
		/* create_intent_rename: a rename target's lookup too */
		bool intent = (flags & (LOOKUP_CREATE | LOOKUP_EXCL)) != 0 ||
			      (READ_ONCE(mxfs_create_intent_rename) &&
			       (flags & LOOKUP_RENAME_TARGET));

		/* a sharded parent keeps the create-only flag: its lookup's
		 * boolean is not read here as lock intent alone */
		if (mxfs_is_dirshard_parent(XFS_I(dir)))	/* */
			error = mxfs_dirshard_lookup(XFS_I(dir), &name, &cip,
				(flags & (LOOKUP_CREATE | LOOKUP_EXCL)) != 0);
		else
			error = xfs_lookup(XFS_I(dir), &name, &cip, NULL,
					   intent);
	}
	if (likely(!error))
		inode = VFS_I(cip);
	else if (likely(error == -ENOENT))
		inode = NULL;
	else
		inode = ERR_PTR(error);
	/*
	 * INSTR (instrumented): confirm whether a cache-cold `cat` of a
	 * reused/renamed name actually reaches ->lookup (the path that runs
	 * the INODE-REUSE-EVICT repair) or is served from a stale cached
	 * dentry that bypasses us.  Ratelimited, always-on.
	 */
	/* 0.75.39: also printed under the dentry revalidation trace knob for
	 * the traced parent — a fresh lookup is the name-level re-verification
	 * that lets a harness tell a blessing of a re-established binding
	 * from a blessing of one the peer destroyed. */
	{ extern int mxfs_instr_enabled; extern int mxfs_dirwr_enabled;
	  extern unsigned long long mxfs_dbg_dreval_trace_ino;
	if (XFS_I(dir)->i_mount->m_mxfs_dlm && !IS_ERR(inode)) {
		/* 0.75.44: under the traced parent this line is the harness's
		 * re-verification evidence and must never be dropped — eight
		 * lookups in 150 ms hit the ratelimit's burst and the blessing
		 * that followed read as "unverified" (s523w).  Uncapped for the
		 * traced parent (the knob is per directory, so bounded by the
		 * harness's own name count); ratelimited for the wide knobs. */
		if (unlikely(READ_ONCE(mxfs_dbg_dreval_trace_ino) ==
			     XFS_I(dir)->i_ino))
			mxfs_probe("mxfs: P-VNLOOKUP dp=%llu ino=%llu mode=0%o name=%.*s\n",
				(unsigned long long)XFS_I(dir)->i_ino,
				inode ? (unsigned long long)XFS_I(inode)->i_ino : 0ULL,
				inode ? inode->i_mode : 0,
				(int)dentry->d_name.len, dentry->d_name.name);
		else if (unlikely(mxfs_dirwr_enabled || mxfs_instr_enabled))
			mxfs_probe_ratelimited(
				"mxfs: P-VNLOOKUP dp=%llu ino=%llu mode=0%o name=%.*s\n",
				(unsigned long long)XFS_I(dir)->i_ino,
				inode ? (unsigned long long)XFS_I(inode)->i_ino : 0ULL,
				inode ? inode->i_mode : 0,
				(int)dentry->d_name.len, dentry->d_name.name);
	}
	}
	return d_splice_alias(inode, dentry);
}

STATIC struct dentry *
xfs_vn_ci_lookup(
	struct inode	*dir,
	struct dentry	*dentry,
	unsigned int flags)
{
	struct xfs_inode *ip;
	struct xfs_name	xname;
	struct xfs_name ci_name;
	struct qstr	dname;
	int		error;

	if (dentry->d_name.len >= MAXNAMELEN)
		return ERR_PTR(-ENAMETOOLONG);

	error = mxfs_quar_gate_op(XFS_I(dir), "ci_lookup");	/* D-0515 */
	if (unlikely(error))
		return ERR_PTR(error);
	/* mkfs_mxfs never formats asciici; a sharded parent routes
	 * exact bytes only (MXFS_DIRSHARD_CANON_EXACT). */
	if (mxfs_is_dirshard_parent(XFS_I(dir)))
		return ERR_PTR(-EOPNOTSUPP);

	xfs_dentry_to_name(&xname, dentry);
	error = xfs_lookup(XFS_I(dir), &xname, &ip, &ci_name,
			   (flags & (LOOKUP_CREATE | LOOKUP_EXCL)) != 0);
	if (unlikely(error)) {
		if (unlikely(error != -ENOENT))
			return ERR_PTR(error);
		/*
		 * call d_add(dentry, NULL) here when d_drop_negative_children
		 * is called in xfs_vn_mknod (ie. allow negative dentries
		 * with CI filesystems).
		 */
		return NULL;
	}

	/* if exact match, just splice and exit */
	if (!ci_name.name)
		return d_splice_alias(VFS_I(ip), dentry);

	/* else case-insensitive match... */
	dname.name = ci_name.name;
	dname.len = ci_name.len;
	dentry = d_add_ci(dentry, VFS_I(ip), &dname);
	kfree(ci_name.name);
	return dentry;
}

STATIC int
xfs_vn_link(
	struct dentry	*old_dentry,
	struct inode	*dir,
	struct dentry	*dentry)
{
	struct inode	*inode = d_inode(old_dentry);
	struct xfs_name	name;
	int		error;

	error = xfs_dentry_mode_to_name(&name, dentry, inode->i_mode);
	if (unlikely(error))
		return error;

	if (IS_PRIVATE(inode))
		return -EPERM;

	error = mxfs_quar_gate_op(XFS_I(dir), "link");		/* D-0515 */
	if (!error)
		error = mxfs_quar_gate_op(XFS_I(inode), "link");
	if (unlikely(error))
		return error;
	if (mxfs_is_dirshard_parent(XFS_I(dir)))	/* Model A */
		return -EOPNOTSUPP;

	error = xfs_link(XFS_I(dir), XFS_I(inode), &name);
	if (unlikely(error)) {
		/*
		 * EEXIST from a multi-node link is the name a peer created after
		 * the VFS lookup (ns_insert_recheck): the dentry is a stale
		 * negative one, dropped so the next lookup sees the peer's entry,
		 * as for a create that lost the same race.
		 */
		if (error == -EEXIST && XFS_I(dir)->i_mount->m_mxfs_dlm &&
		    !d_really_is_positive(dentry))
			d_drop(dentry);
		return error;
	}

	ihold(inode);
	d_instantiate(dentry, inode);
	return 0;
}

STATIC int
xfs_vn_unlink(
	struct inode	*dir,
	struct dentry	*dentry)
{
	extern int	mxfs_dbg_unlink_live_delay_ms;
	struct xfs_name	name;
	int		error;

	xfs_dentry_to_name(&name, dentry);

	error = mxfs_quar_gate_op(XFS_I(dir), "unlink");	/* D-0515 */
	if (!error)
		error = mxfs_quar_gate_op(XFS_I(d_inode(dentry)), "unlink");
	if (unlikely(error))
		return error;

	if (mxfs_is_dirshard_parent(XFS_I(dir)))	/* unlink in a shard */
		error = mxfs_dirshard_remove(XFS_I(dir), &name,
					     XFS_I(d_inode(dentry)));
	else
		error = xfs_remove(XFS_I(dir), &name, XFS_I(d_inode(dentry)));
	if (error)
		return error;

	/* TEST ONLY: see dbg_unlink_live_delay_ms (xfs_mxfs_dlm.c) */
	if (unlikely(READ_ONCE(mxfs_dbg_unlink_live_delay_ms) > 0) &&
	    S_ISREG(d_inode(dentry)->i_mode) &&
	    d_inode(dentry)->i_nlink == 0 &&
	    xfs_iflags_test(XFS_I(d_inode(dentry)), MXFS_IF_LOCAL_UNLINK))
		msleep(READ_ONCE(mxfs_dbg_unlink_live_delay_ms));

	/*
	 * With unlink, the VFS makes the dentry "negative": no inode,
	 * but still hashed. This is incompatible with case-insensitive
	 * mode, so invalidate (unhash) the dentry in CI-mode.
	 */
	if (xfs_has_asciici(XFS_M(dir->i_sb)))
		d_invalidate(dentry);
	return 0;
}

STATIC int
xfs_vn_symlink(
	struct mnt_idmap	*idmap,
	struct inode		*dir,
	struct dentry		*dentry,
	const char		*symname)
{
	struct inode		*inode;
	struct xfs_inode	*cip = NULL;
	struct xfs_name		name;
	int			error;
	umode_t			mode = S_IFLNK | S_IRWXUGO;

	error = xfs_dentry_mode_to_name(&name, dentry, mode);
	if (unlikely(error))
		goto out;

	error = mxfs_quar_gate_op(XFS_I(dir), "symlink");	/* D-0515 */
	if (!error && mxfs_is_dirshard_parent(XFS_I(dir)))	/* Model A */
		error = -EOPNOTSUPP;
	if (unlikely(error))
		goto out;

	error = xfs_symlink(idmap, XFS_I(dir), &name, symname, mode, &cip);
	if (unlikely(error)) {
		/* EEXIST: a peer created the name after the VFS lookup
		 * (ns_insert_recheck); drop the stale negative dentry, as
		 * xfs_vn_link does */
		if (error == -EEXIST && XFS_I(dir)->i_mount->m_mxfs_dlm &&
		    !d_really_is_positive(dentry))
			d_drop(dentry);
		goto out;
	}

	inode = VFS_I(cip);

	error = xfs_inode_init_security(inode, dir, &dentry->d_name);
	if (unlikely(error))
		goto out_cleanup_inode;

	xfs_setup_iops(cip);

	d_instantiate(dentry, inode);
	xfs_finish_inode_setup(cip);
	return 0;

 out_cleanup_inode:
	xfs_finish_inode_setup(cip);
	xfs_cleanup_inode(dir, inode, dentry);
	xfs_irele(cip);
 out:
	return error;
}

STATIC int
xfs_vn_rename(
	struct mnt_idmap	*idmap,
	struct inode		*odir,
	struct dentry		*odentry,
	struct inode		*ndir,
	struct dentry		*ndentry,
	unsigned int		flags)
{
	struct inode	*new_inode = d_inode(ndentry);
	int		omode = 0;
	int		error;
	struct xfs_name	oname;
	struct xfs_name	nname;

	if (flags & ~(RENAME_NOREPLACE | RENAME_EXCHANGE | RENAME_WHITEOUT))
		return -EINVAL;

	/* D-0515: every inode a rename touches must be outside a
	 * quarantined victim domain before the transaction is built. */
	error = mxfs_quar_gate_op(XFS_I(odir), "rename");
	if (!error)
		error = mxfs_quar_gate_op(XFS_I(ndir), "rename");
	if (!error)
		error = mxfs_quar_gate_op(XFS_I(d_inode(odentry)), "rename");
	if (!error && new_inode)
		error = mxfs_quar_gate_op(XFS_I(new_inode), "rename");
	if (unlikely(error))
		return error;
	/* (docs/dir-sharding.md, Model A): rename into or out of a
	 * sharded parent needs the cross-shard multi-inode record (stage 5). */
	if (mxfs_is_dirshard_parent(XFS_I(odir)) ||
	    mxfs_is_dirshard_parent(XFS_I(ndir)))
		return -EOPNOTSUPP;

	/* if we are exchanging files, we need to set i_mode of both files */
	if (flags & RENAME_EXCHANGE)
		omode = d_inode(ndentry)->i_mode;

	error = xfs_dentry_mode_to_name(&oname, odentry, omode);
	if (omode && unlikely(error))
		return error;

	error = xfs_dentry_mode_to_name(&nname, ndentry,
					d_inode(odentry)->i_mode);
	if (unlikely(error))
		return error;

	return xfs_rename(idmap, XFS_I(odir), &oname,
			  XFS_I(d_inode(odentry)), XFS_I(ndir), &nname,
			  new_inode ? XFS_I(new_inode) : NULL, flags);
}

/*
 * careful here - this function can get called recursively, so
 * we need to be very careful about how much stack we use.
 * uio is kmalloced for this reason...
 */
STATIC const char *
xfs_vn_get_link(
	struct dentry		*dentry,
	struct inode		*inode,
	struct delayed_call	*done)
{
	char			*link;
	int			error = -ENOMEM;

	if (!dentry)
		return ERR_PTR(-ECHILD);

	error = mxfs_quar_gate_op(XFS_I(d_inode(dentry)), "readlink");	/* D-0515 */
	if (unlikely(error))
		goto out_err;

	link = kmalloc(XFS_SYMLINK_MAXLEN+1, GFP_KERNEL);
	if (!link)
		goto out_err;

	error = xfs_readlink(XFS_I(d_inode(dentry)), link);
	if (unlikely(error))
		goto out_kfree;

	set_delayed_call(done, kfree_link, link);
	return link;

 out_kfree:
	kfree(link);
 out_err:
	return ERR_PTR(error);
}

static uint32_t
xfs_stat_blksize(
	struct xfs_inode	*ip)
{
	struct xfs_mount	*mp = ip->i_mount;

	/*
	 * If the file blocks are being allocated from a realtime volume, then
	 * always return the realtime extent size.
	 */
	if (XFS_IS_REALTIME_INODE(ip))
		return XFS_FSB_TO_B(mp, xfs_get_extsz_hint(ip) ? : 1);

	/*
	 * Allow large block sizes to be reported to userspace programs if the
	 * "largeio" mount option is used.
	 *
	 * If compatibility mode is specified, simply return the basic unit of
	 * caching so that we don't get inefficient read/modify/write I/O from
	 * user apps. Otherwise....
	 *
	 * If the underlying volume is a stripe, then return the stripe width in
	 * bytes as the recommended I/O size. It is not a stripe and we've set a
	 * default buffered I/O size, return that, otherwise return the compat
	 * default.
	 */
	if (xfs_has_large_iosize(mp)) {
		if (mp->m_swidth)
			return XFS_FSB_TO_B(mp, mp->m_swidth);
		if (xfs_has_allocsize(mp))
			return 1U << mp->m_allocsize_log;
	}

	return max_t(uint32_t, PAGE_SIZE, mp->m_sb.sb_blocksize);
}

static void
xfs_report_dioalign(
	struct xfs_inode	*ip,
	struct kstat		*stat)
{
	struct xfs_buftarg	*target = xfs_inode_buftarg(ip);
	struct block_device	*bdev = target->bt_bdev;

	stat->result_mask |= STATX_DIOALIGN;
	stat->dio_mem_align = bdev_dma_alignment(bdev) + 1;

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)
	stat->result_mask |= STATX_DIO_READ_ALIGN;
	stat->dio_read_offset_align = bdev_logical_block_size(bdev);
	if (xfs_is_cow_inode(ip))
		stat->dio_offset_align = xfs_inode_alloc_unitsize(ip);
	else
		stat->dio_offset_align = stat->dio_read_offset_align;
#else
	stat->dio_offset_align = bdev_logical_block_size(bdev);
#endif
}

unsigned int
xfs_get_atomic_write_min(
	struct xfs_inode	*ip)
{
	struct xfs_mount	*mp = ip->i_mount;

	/*
	 * If we can complete an atomic write via atomic out of place writes,
	 * then advertise a minimum size of one fsblock.  Without this
	 * mechanism, we can only guarantee atomic writes up to a single LBA.
	 *
	 * If out of place writes are not available, we can guarantee an atomic
	 * write of exactly one single fsblock if the bdev will make that
	 * guarantee for us.
	 */
	if (xfs_inode_can_hw_atomic_write(ip) ||
	    xfs_inode_can_sw_atomic_write(ip))
		return mp->m_sb.sb_blocksize;

	return 0;
}

unsigned int
xfs_get_atomic_write_max(
	struct xfs_inode	*ip)
{
	struct xfs_mount	*mp = ip->i_mount;

	/*
	 * If out of place writes are not available, we can guarantee an atomic
	 * write of exactly one single fsblock if the bdev will make that
	 * guarantee for us.
	 */
	if (!xfs_inode_can_sw_atomic_write(ip)) {
		if (xfs_inode_can_hw_atomic_write(ip))
			return mp->m_sb.sb_blocksize;
		return 0;
	}

	/*
	 * If we can complete an atomic write via atomic out of place writes,
	 * then advertise a maximum size of whatever we can complete through
	 * that means.  Hardware support is reported via max_opt, not here.
	 */
	if (XFS_IS_REALTIME_INODE(ip))
		return XFS_FSB_TO_B(mp, mp->m_groups[XG_TYPE_RTG].awu_max);
	return XFS_FSB_TO_B(mp, mp->m_groups[XG_TYPE_AG].awu_max);
}

unsigned int
xfs_get_atomic_write_max_opt(
	struct xfs_inode	*ip)
{
	unsigned int		awu_max = xfs_get_atomic_write_max(ip);

	/* if the max is 1x block, then just keep behaviour that opt is 0 */
	if (awu_max <= ip->i_mount->m_sb.sb_blocksize)
		return 0;

	/*
	 * Advertise the maximum size of an atomic write that we can tell the
	 * block device to perform for us.  In general the bdev limit will be
	 * less than our out of place write limit, but we don't want to exceed
	 * the awu_max.
	 */
	return min(awu_max, xfs_inode_buftarg(ip)->bt_awu_max);
}

static void
xfs_report_atomic_write(
	struct xfs_inode	*ip,
	struct kstat		*stat)
{
	generic_fill_statx_atomic_writes(stat,
			xfs_get_atomic_write_min(ip),
			xfs_get_atomic_write_max(ip),
			xfs_get_atomic_write_max_opt(ip));
}

STATIC int
xfs_vn_getattr(
	struct mnt_idmap	*idmap,
	const struct path	*path,
	struct kstat		*stat,
	u32			request_mask,
	unsigned int		query_flags)
{
	struct inode		*inode = d_inode(path->dentry);
	struct xfs_inode	*ip = XFS_I(inode);
	struct xfs_mount	*mp = ip->i_mount;
	vfsuid_t		vfsuid = i_uid_into_vfsuid(idmap, inode);
	vfsgid_t		vfsgid = i_gid_into_vfsgid(idmap, inode);
	bool			mxfs_getattr_locked = false;

	trace_xfs_getattr(ip);

	if (xfs_is_shutdown(mp))
		return -EIO;

	/* attributes cached under a grant are not served while this node's
	 * authority is suspended (mxfs_mount_auth_gate) */
	mxfs_mount_auth_gate(mp, "getattr");
	if (xfs_is_shutdown(mp) || mxfs_mount_auth_closed(mp))
		return -EIO;

	/* stale size/attrs from a poisoned dead incarnation are a
	 * wrong-object answer; -ESTALE makes the VFS re-walk with LOOKUP_REVAL
	 * (D-INCARN-STALE-SHELL-UNGATED-FILE-READS-512) */
	if (mxfs_inode_incarn_estale(ip))
		return -ESTALE;

	/*
	 * MXFS multi-node: refresh this inode from the cluster under the
	 * inode-DLM before reading its attributes, so a peer's committed
	 * size/attr changes are visible (the cross_write_read di_size=0 root).
	 * See mxfs_getattr_dlm_lock().  Fast-paths out for single-node.  Held
	 * across the whole attribute fill below; released before return.
	 */
	{ extern void mxfs_p98_getattr_check(struct xfs_inode *ip);
	  mxfs_p98_getattr_check(ip); }

	{ extern int mxfs_getattr_dlm_lock(struct xfs_inode *ip);
	  int glk = mxfs_getattr_dlm_lock(ip);

	  /* 0.84.2: the cluster acquire was abandoned (master never
	   * acknowledged it past the budget, or this task was killed):
	   * nothing is held; fail the stat rather than report attributes
	   * this node holds no grant for. */
	  if (glk < 0)
		return glk;
	  mxfs_getattr_locked = glk == 1; }

	stat->size = XFS_ISIZE(ip);
	stat->dev = inode->i_sb->s_dev;
	stat->mode = inode->i_mode;
	stat->nlink = inode->i_nlink;
	stat->uid = vfsuid_into_kuid(vfsuid);
	stat->gid = vfsgid_into_kgid(vfsgid);
	stat->ino = ip->i_ino;
	stat->atime = inode_get_atime(inode);

	fill_mg_cmtime(stat, request_mask, inode);

	stat->blocks = XFS_FSB_TO_BB(mp, ip->i_nblocks + ip->i_delayed_blks);

	/*
	 * (docs/dir-sharding.md): a sharded parent's logical nlink,
	 * size, blocks, mtime and ctime are synthesised over its containers
	 * under the pin; the parent's own core stays 2 / empty.  An error
	 * leaves the core values (the manifest loader already named it).
	 */
	if (mxfs_is_dirshard_parent(ip)) {
		struct mxfs_dirshard_stat ds;

		if (!mxfs_dirshard_stat(ip, &ds)) {
			stat->nlink = ds.nlink;
			stat->size = ds.size;
			stat->blocks = XFS_FSB_TO_BB(mp, ds.blocks);
			stat->mtime = ds.mtime;
			stat->ctime = ds.ctime;
		}
	}

	if (xfs_has_v3inodes(mp)) {
		if (request_mask & STATX_BTIME) {
			stat->result_mask |= STATX_BTIME;
			stat->btime = ip->i_crtime;
		}
	}

	/*
	 * Note: If you add another clause to set an attribute flag, please
	 * update attributes_mask below.
	 */
	if (ip->i_diflags & XFS_DIFLAG_IMMUTABLE)
		stat->attributes |= STATX_ATTR_IMMUTABLE;
	if (ip->i_diflags & XFS_DIFLAG_APPEND)
		stat->attributes |= STATX_ATTR_APPEND;
	if (ip->i_diflags & XFS_DIFLAG_NODUMP)
		stat->attributes |= STATX_ATTR_NODUMP;

	stat->attributes_mask |= (STATX_ATTR_IMMUTABLE |
				  STATX_ATTR_APPEND |
				  STATX_ATTR_NODUMP);

	switch (inode->i_mode & S_IFMT) {
	case S_IFBLK:
	case S_IFCHR:
		stat->blksize = BLKDEV_IOSIZE;
		stat->rdev = inode->i_rdev;
		break;
	case S_IFREG:
		if (request_mask & (STATX_DIOALIGN | STATX_DIO_READ_ALIGN))
			xfs_report_dioalign(ip, stat);
		if (request_mask & STATX_WRITE_ATOMIC)
			xfs_report_atomic_write(ip, stat);
		fallthrough;
	default:
		stat->blksize = xfs_stat_blksize(ip);
		stat->rdev = 0;
		break;
	}

	if (mxfs_getattr_locked) {
		extern void mxfs_getattr_dlm_unlock(struct xfs_inode *ip);
		mxfs_getattr_dlm_unlock(ip);
	}

	return 0;
}

static int
xfs_vn_change_ok(
	struct mnt_idmap	*idmap,
	struct dentry		*dentry,
	struct iattr		*iattr)
{
	struct xfs_mount	*mp = XFS_I(d_inode(dentry))->i_mount;

	if (xfs_is_readonly(mp))
		return -EROFS;

	if (xfs_is_shutdown(mp))
		return -EIO;

	return setattr_prepare(idmap, dentry, iattr);
}

/*
 * Set non-size attributes of an inode.
 *
 * Caution: The caller of this function is responsible for calling
 * setattr_prepare() or otherwise verifying the change is fine.
 */
static int
xfs_setattr_nonsize(
	struct mnt_idmap	*idmap,
	struct dentry		*dentry,
	struct xfs_inode	*ip,
	struct iattr		*iattr)
{
	xfs_mount_t		*mp = ip->i_mount;
	struct inode		*inode = VFS_I(ip);
	int			mask = iattr->ia_valid;
	xfs_trans_t		*tp;
	int			error;
	kuid_t			uid = GLOBAL_ROOT_UID;
	kgid_t			gid = GLOBAL_ROOT_GID;
	struct xfs_dquot	*udqp = NULL, *gdqp = NULL;
	struct xfs_dquot	*old_udqp = NULL, *old_gdqp = NULL;

	ASSERT((mask & ATTR_SIZE) == 0);

	/*
	 * If disk quotas is on, we make sure that the dquots do exist on disk,
	 * before we start any other transactions. Trying to do this later
	 * is messy. We don't care to take a readlock to look at the ids
	 * in inode here, because we can't hold it across the trans_reserve.
	 * If the IDs do change before we take the ilock, we're covered
	 * because the i_*dquot fields will get updated anyway.
	 */
	if (XFS_IS_QUOTA_ON(mp) && (mask & (ATTR_UID|ATTR_GID))) {
		uint	qflags = 0;

		if ((mask & ATTR_UID) && XFS_IS_UQUOTA_ON(mp)) {
			uid = from_vfsuid(idmap, i_user_ns(inode),
					  iattr->ia_vfsuid);
			qflags |= XFS_QMOPT_UQUOTA;
		} else {
			uid = inode->i_uid;
		}
		if ((mask & ATTR_GID) && XFS_IS_GQUOTA_ON(mp)) {
			gid = from_vfsgid(idmap, i_user_ns(inode),
					  iattr->ia_vfsgid);
			qflags |= XFS_QMOPT_GQUOTA;
		}  else {
			gid = inode->i_gid;
		}

		/*
		 * We take a reference when we initialize udqp and gdqp,
		 * so it is important that we never blindly double trip on
		 * the same variable. See xfs_create() for an example.
		 */
		ASSERT(udqp == NULL);
		ASSERT(gdqp == NULL);
		error = xfs_qm_vop_dqalloc(ip, uid, gid, ip->i_projid,
					   qflags, &udqp, &gdqp, NULL);
		if (error)
			return error;
	}

	/*
	 * 0.84.15 (D-0958): the ILOCK_EXCL inside xfs_trans_alloc_ichange is
	 * this change's first cluster acquire, taken on a clean reservation
	 * with nothing joined.  Register the inode around it so an acquire
	 * the master never acknowledged fails THIS chmod/chown/utimes with
	 * -EIO instead of waiting without bound; the allocator cancels the
	 * reservation and the dquots are released below as for any failure.
	 */
	if (mp->m_mxfs_dlm) {
		extern int mxfs_trans_alloc_ichange_fallible(struct xfs_inode *,
				struct xfs_dquot *, struct xfs_dquot *,
				struct xfs_dquot *, bool, struct xfs_trans **,
				const char *);

		error = mxfs_trans_alloc_ichange_fallible(ip, udqp, gdqp, NULL,
				mxfs_current_capable_noaudit(CAP_FOWNER), &tp,
				(mask & ATTR_MODE) ? "chmod" :
				(mask & (ATTR_UID | ATTR_GID)) ? "chown" : "utimes");
	} else {
		error = xfs_trans_alloc_ichange(ip, udqp, gdqp, NULL,
				mxfs_current_capable_noaudit(CAP_FOWNER), &tp);
	}
	if (error)
		goto out_dqrele;

	/*
	 * Register quota modifications in the transaction.  Must be the owner
	 * or privileged.  These IDs could have changed since we last looked at
	 * them.  But, we're assured that if the ownership did change while we
	 * didn't have the inode locked, inode's dquot(s) would have changed
	 * also.
	 */
	if (XFS_IS_UQUOTA_ON(mp) &&
	    i_uid_needs_update(idmap, iattr, inode)) {
		ASSERT(udqp);
		old_udqp = xfs_qm_vop_chown(tp, ip, &ip->i_udquot, udqp);
	}
	if (XFS_IS_GQUOTA_ON(mp) &&
	    i_gid_needs_update(idmap, iattr, inode)) {
		ASSERT(xfs_has_pquotino(mp) || !XFS_IS_PQUOTA_ON(mp));
		ASSERT(gdqp);
		old_gdqp = xfs_qm_vop_chown(tp, ip, &ip->i_gdquot, gdqp);
	}

	setattr_copy(idmap, inode, iattr);
	xfs_trans_log_inode(tp, ip, XFS_ILOG_CORE);

	XFS_STATS_INC(mp, xs_ig_attrchg);

	if (xfs_has_wsync(mp))
		xfs_trans_set_sync(tp);
	error = xfs_trans_commit(tp);

	/*
	 * Release any dquot(s) the inode had kept before chown.
	 */
	xfs_qm_dqrele(old_udqp);
	xfs_qm_dqrele(old_gdqp);
	xfs_qm_dqrele(udqp);
	xfs_qm_dqrele(gdqp);

	if (error)
		return error;

	/*
	 * XXX(hch): Updating the ACL entries is not atomic vs the i_mode
	 * 	     update.  We could avoid this with linked transactions
	 * 	     and passing down the transaction pointer all the way
	 *	     to attr_set.  No previous user of the generic
	 * 	     Posix ACL code seems to care about this issue either.
	 */
	if (mask & ATTR_MODE) {
		error = mxfs_posix_acl_chmod(idmap, dentry, inode->i_mode);
		if (error)
			return error;
	}

	return 0;

out_dqrele:
	xfs_qm_dqrele(udqp);
	xfs_qm_dqrele(gdqp);
	return error;
}

/*
 * Truncate file.  Must have write permission and not be a directory.
 *
 * Caution: The caller of this function is responsible for calling
 * setattr_prepare() or otherwise verifying the change is fine.
 */
STATIC int
xfs_setattr_size(
	struct mnt_idmap	*idmap,
	struct dentry		*dentry,
	struct xfs_inode	*ip,
	struct iattr		*iattr)
{
	struct xfs_mount	*mp = ip->i_mount;
	struct inode		*inode = VFS_I(ip);
	xfs_off_t		oldsize, newsize;
	struct xfs_trans	*tp;
	int			error;
	uint			lock_flags = 0;
	uint			resblks = 0;
	bool			did_zeroing = false;
	struct xfs_zone_alloc_ctx ac = { };

	xfs_assert_ilocked(ip, XFS_IOLOCK_EXCL | XFS_MMAPLOCK_EXCL);
	ASSERT(S_ISREG(inode->i_mode));
	ASSERT((iattr->ia_valid & (ATTR_UID|ATTR_GID|ATTR_ATIME|ATTR_ATIME_SET|
		ATTR_MTIME_SET|ATTR_TIMES_SET)) == 0);

	oldsize = inode->i_size;
	newsize = iattr->ia_size;

	/*
	 * Short circuit the truncate case for zero length files.
	 */
	if (newsize == 0 && oldsize == 0 && ip->i_df.if_nextents == 0) {
		if (!(iattr->ia_valid & (ATTR_CTIME|ATTR_MTIME)))
			return 0;

		/*
		 * Use the regular setattr path to update the timestamps.
		 */
		iattr->ia_valid &= ~ATTR_SIZE;
		return xfs_setattr_nonsize(idmap, dentry, ip, iattr);
	}

	/*
	 * Make sure that the dquots are attached to the inode.
	 */
	error = xfs_qm_dqattach(ip);
	if (error)
		return error;

	/*
	 * Wait for all direct I/O to complete.
	 */
	inode_dio_wait(inode);

	/*
	 * Normally xfs_zoned_space_reserve is supposed to be called outside the
	 * IOLOCK.  For truncate we can't do that since ->setattr is called with
	 * it already held by the VFS.  So for now chicken out and try to
	 * allocate space under it.
	 *
	 * To avoid deadlocks this means we can't block waiting for space, which
	 * can lead to spurious -ENOSPC if there are no directly available
	 * blocks.  We mitigate this a bit by allowing zeroing to dip into the
	 * reserved pool, but eventually the VFS calling convention needs to
	 * change.
	 */
	if (xfs_is_zoned_inode(ip)) {
		error = xfs_zoned_space_reserve(mp, 1,
				XFS_ZR_NOWAIT | XFS_ZR_RESERVED, &ac);
		if (error) {
			if (error == -EAGAIN)
				return -ENOSPC;
			return error;
		}
	}

	/*
	 * File data changes must be complete before we start the transaction to
	 * modify the inode.  This needs to be done before joining the inode to
	 * the transaction because the inode cannot be unlocked once it is a
	 * part of the transaction.
	 *
	 * Start with zeroing any data beyond EOF that we may expose on file
	 * extension, or zeroing out the rest of the block on a downward
	 * truncate.
	 */
	if (newsize > oldsize) {
		trace_xfs_zero_eof(ip, oldsize, newsize - oldsize);
		error = xfs_zero_range(ip, oldsize, newsize - oldsize,
				&ac, &did_zeroing);
	} else {
		error = xfs_truncate_page(ip, newsize, &ac, &did_zeroing);
	}

	if (xfs_is_zoned_inode(ip))
		xfs_zoned_space_unreserve(mp, &ac);

	if (error)
		return error;

	/*
	 * We've already locked out new page faults, so now we can safely remove
	 * pages from the page cache knowing they won't get refaulted until we
	 * drop the XFS_MMAP_EXCL lock after the extent manipulations are
	 * complete. The truncate_setsize() call also cleans partial EOF page
	 * PTEs on extending truncates and hence ensures sub-page block size
	 * filesystems are correctly handled, too.
	 *
	 * We have to do all the page cache truncate work outside the
	 * transaction context as the "lock" order is page lock->log space
	 * reservation as defined by extent allocation in the writeback path.
	 * Hence a truncate can fail with ENOMEM from xfs_trans_alloc(), but
	 * having already truncated the in-memory version of the file (i.e. made
	 * user visible changes). There's not much we can do about this, except
	 * to hope that the caller sees ENOMEM and retries the truncate
	 * operation.
	 *
	 * And we update in-core i_size and truncate page cache beyond newsize
	 * before writeback the [i_disk_size, newsize] range, so we're
	 * guaranteed not to write stale data past the new EOF on truncate down.
	 */
	truncate_setsize(inode, newsize);

	/*
	 * We are going to log the inode size change in this transaction so
	 * any previous writes that are beyond the on disk EOF and the new
	 * EOF that have not been written out need to be written here.  If we
	 * do not write the data out, we expose ourselves to the null files
	 * problem. Note that this includes any block zeroing we did above;
	 * otherwise those blocks may not be zeroed after a crash.
	 */
	if (did_zeroing ||
	    (newsize > ip->i_disk_size && oldsize != ip->i_disk_size)) {
		error = filemap_write_and_wait_range(VFS_I(ip)->i_mapping,
						ip->i_disk_size, newsize - 1);
		if (error)
			return error;
	}

	/*
	 * For realtime inode with more than one block rtextsize, we need the
	 * block reservation for bmap btree block allocations/splits that can
	 * happen since it could split the tail written extent and convert the
	 * right beyond EOF one to unwritten.
	 */
	if (xfs_inode_has_bigrtalloc(ip))
		resblks = XFS_DIOSTRAT_SPACE_RES(mp, 0);

	error = xfs_trans_alloc(mp, &M_RES(mp)->tr_itruncate, resblks,
				0, 0, &tp);
	if (error)
		return error;

	lock_flags |= XFS_ILOCK_EXCL;
	xfs_ilock(ip, XFS_ILOCK_EXCL);

	/*
	 * mxfs (ino 133 autopsy): the DLM EX acquire inside
	 * xfs_ilock can RELOAD this inode to a DIFFERENT incarnation — a peer
	 * freed the number and reused it (P-RELOAD-TYPEFLIP incore=0100644
	 * disk=040755) or the reload adopted a peer-freed image (mode 0).  The
	 * VFS resolved the dentry against the OLD incarnation; truncating the
	 * new one walks a fork in the wrong state (__xfs_bunmapi on a LOCAL-
	 * format dir fork -> !xfs_ifork_has_extents internal error -> dirty
	 * trans_cancel -> cluster shutdown).  The transaction is still clean
	 * here: bail with -ESTALE, which do_filp_open / do_sys_truncate retry
	 * with LOOKUP_REVAL — the re-lookup binds the current incarnation (or
	 * cleanly fails).  Mirrors REMOVE-REVALIDATE-MISS in xfs_remove.
	 */
	if (!S_ISREG(VFS_I(ip)->i_mode)) {
		pr_warn_ratelimited(
		    "mxfs: SETSIZE-REVALIDATE-MISS ino=%llu mode=0%o gen=%u (incarnation changed at EX acquire; clean -ESTALE, no shutdown)\n",
		    (unsigned long long)ip->i_ino, VFS_I(ip)->i_mode,
		    VFS_I(ip)->i_generation);
		error = -ESTALE;
		goto out_trans_cancel;
	}
	/* the same change of incarnation without a change of type: the
	 * acquire above poisoned the shell (see mxfs_incarn_refused_locked) */
	if (mxfs_incarn_refused_locked(ip, "truncate")) {
		error = -ESTALE;
		goto out_trans_cancel;
	}

	/*
	 * mxfs: load the extent list the truncate below walks while the
	 * transaction is still clean.  A reload that rejected the platter
	 * image leaves a fork xfs_iread_extents refuses; found inside
	 * xfs_itruncate_extents, after the size change below is logged, that
	 * refusal cancels a dirty transaction and shuts the filesystem down.
	 * Here it fails the truncate.
	 */
	if (newsize <= oldsize) {
		error = xfs_iread_extents(tp, ip, XFS_DATA_FORK);
		if (error)
			goto out_trans_cancel;
	}
	xfs_trans_ijoin(tp, ip, 0);

	/*
	 * Only change the c/mtime if we are changing the size or we are
	 * explicitly asked to change it.  This handles the semantic difference
	 * between truncate() and ftruncate() as implemented in the VFS.
	 *
	 * The regular truncate() case without ATTR_CTIME and ATTR_MTIME is a
	 * special case where we need to update the times despite not having
	 * these flags set.  For all other operations the VFS set these flags
	 * explicitly if it wants a timestamp update.
	 */
	if (newsize != oldsize &&
	    !(iattr->ia_valid & (ATTR_CTIME | ATTR_MTIME))) {
		iattr->ia_ctime = iattr->ia_mtime =
			current_time(inode);
		iattr->ia_valid |= ATTR_CTIME | ATTR_MTIME;
	}

	/*
	 * The first thing we do is set the size to new_size permanently on
	 * disk.  This way we don't have to worry about anyone ever being able
	 * to look at the data being freed even in the face of a crash.
	 * What we're getting around here is the case where we free a block, it
	 * is allocated to another file, it is written to, and then we crash.
	 * If the new data gets written to the file but the log buffers
	 * containing the free and reallocation don't, then we'd end up with
	 * garbage in the blocks being freed.  As long as we make the new size
	 * permanent before actually freeing any blocks it doesn't matter if
	 * they get written to.
	 */
	ip->i_disk_size = newsize;
	xfs_trans_log_inode(tp, ip, XFS_ILOG_CORE);

	if (newsize <= oldsize) {
		error = xfs_itruncate_extents(&tp, ip, XFS_DATA_FORK, newsize);
		if (error)
			goto out_trans_cancel;

		/*
		 * Truncated "down", so we're removing references to old data
		 * here - if we delay flushing for a long time, we expose
		 * ourselves unduly to the notorious NULL files problem.  So,
		 * we mark this inode and flush it when the file is closed,
		 * and do not wait the usual (long) time for writeout.
		 */
		xfs_iflags_set(ip, XFS_ITRUNCATED);

		/* A truncate down always removes post-EOF blocks. */
		xfs_inode_clear_eofblocks_tag(ip);
	}

	ASSERT(!(iattr->ia_valid & (ATTR_UID | ATTR_GID)));
	setattr_copy(idmap, inode, iattr);
	xfs_trans_log_inode(tp, ip, XFS_ILOG_CORE);

	XFS_STATS_INC(mp, xs_ig_attrchg);

	if (xfs_has_wsync(mp))
		xfs_trans_set_sync(tp);

	error = xfs_trans_commit(tp);
out_unlock:
	if (lock_flags)
		xfs_iunlock(ip, lock_flags);
	return error;

out_trans_cancel:
	xfs_trans_cancel(tp);
	goto out_unlock;
}

int
xfs_vn_setattr_size(
	struct mnt_idmap	*idmap,
	struct dentry		*dentry,
	struct iattr		*iattr)
{
	struct xfs_inode	*ip = XFS_I(d_inode(dentry));
	int error;

	trace_xfs_setattr(ip);

	error = xfs_vn_change_ok(idmap, dentry, iattr);
	if (error)
		return error;
	return xfs_setattr_size(idmap, dentry, ip, iattr);
}

STATIC int
xfs_vn_setattr(
	struct mnt_idmap	*idmap,
	struct dentry		*dentry,
	struct iattr		*iattr)
{
	struct inode		*inode = d_inode(dentry);
	struct xfs_inode	*ip = XFS_I(inode);
	int			error;

	error = mxfs_quar_gate_op(ip, "setattr");		/* D-0515 */
	if (unlikely(error))
		return error;

	/* TEST ONLY: see dbg_setattr_delay_any (xfs_mxfs_dlm.c) */
	{
		extern int mxfs_dbg_setattr_delay_any;
		extern int mxfs_dbg_setattr_time_delay_ms;

		if (unlikely(READ_ONCE(mxfs_dbg_setattr_delay_any)) &&
		    READ_ONCE(mxfs_dbg_setattr_time_delay_ms) > 0 &&
		    S_ISREG(inode->i_mode))
			msleep(READ_ONCE(mxfs_dbg_setattr_time_delay_ms));
	}

	if (iattr->ia_valid & ATTR_SIZE) {
		uint			iolock;

		xfs_ilock(ip, XFS_MMAPLOCK_EXCL);
		iolock = XFS_IOLOCK_EXCL | XFS_MMAPLOCK_EXCL;

		error = xfs_break_layouts(inode, &iolock, BREAK_UNMAP);
		if (error) {
			xfs_iunlock(ip, XFS_MMAPLOCK_EXCL);
			return error;
		}

		error = xfs_vn_setattr_size(idmap, dentry, iattr);
		xfs_iunlock(ip, XFS_MMAPLOCK_EXCL);
	} else {
		extern int mxfs_dbg_setattr_time_delay_ms;
		extern int mxfs_dbg_setattr_delay_any;

		trace_xfs_setattr(ip);

		/* TEST ONLY: see dbg_setattr_time_delay_ms (xfs_mxfs_dlm.c) */
		if (unlikely(READ_ONCE(mxfs_dbg_setattr_time_delay_ms) > 0) &&
		    !READ_ONCE(mxfs_dbg_setattr_delay_any) &&
		    S_ISREG(inode->i_mode) &&
		    (iattr->ia_valid & (ATTR_ATIME | ATTR_MTIME)) &&
		    !(iattr->ia_valid & (ATTR_MODE | ATTR_UID | ATTR_GID)))
			msleep(READ_ONCE(mxfs_dbg_setattr_time_delay_ms));

		error = xfs_vn_change_ok(idmap, dentry, iattr);
		if (!error)
			error = xfs_setattr_nonsize(idmap, dentry, ip, iattr);
	}

	return error;
}

/* enum fs_update_time (3-arg update_time) does not exist in any released
 * kernel through 6.17.2 -- verified absent from 6.17.2-1-pve's actual
 * headers (S_ATIME/S_MTIME/S_CTIME are still a plain enum there, and
 * .update_time is still `int (*)(struct inode *, int)`). It only exists
 * in an unreleased/future commit (no reachable release tag). Gated high
 * until a real shipped kernel is confirmed to need it -- do not lower
 * this without verifying against that kernel's actual headers first. */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 90, 0)
STATIC int
xfs_vn_update_time(
	struct inode		*inode,
	enum fs_update_time	type,
	unsigned int		flags)
#else
STATIC int
xfs_vn_update_time(
	struct inode		*inode,
	int			flags)
#endif
{
	struct xfs_inode	*ip = XFS_I(inode);
	struct xfs_mount	*mp = ip->i_mount;
	int			log_flags = XFS_ILOG_TIMESTAMP;
	struct xfs_trans	*tp;
	int			error;

	trace_xfs_update_time(ip);

	error = mxfs_quar_gate_op(ip, "update_time");	/* D-0515 */
	if (unlikely(error))
		return error;

	/*
	 * never write a PEER node's regular-file inode for a pure
	 * atime (read) update.  Under node-affine allocation the inode's
	 * authoritative state lives on its owning node; if we acquire EX and
	 * iflush it here, xfs_iflush copies our (possibly stale) in-core
	 * di_size into the shared cluster buffer and clobbers the peer's size
	 * to 0 — the cross_write_read di_size=0 root (P97/P100).  atime is the
	 * weakest POSIX timestamp; relaxing it on cross-node reads is the
	 * standard cluster-FS tradeoff and avoids the clobber entirely.
	 *
	 * sess-tcp (PROVEN BY INSTRUMENT): the peer-AG-only skip is INSUFFICIENT.
	 * A relatime atime update on this node's OWN-AG file still takes
	 * ILOCK_EXCL -> a cluster-wide DLM EX acquire (xfs_ilock ->
	 * mxfs_dlm_ilock_begin).  Under the rename_visibility subtest BOTH
	 * nodes read each other's just-renamed files, so a read here (EX for
	 * atime) contends with the peer's cached read-PR on the same inode and
	 * WEDGES (proven: cat D-state 122s+ in mxfs_dlm_ilock_begin, peer idle).
	 * A pure read taking a cluster EX lock is a deadlock/perf hazard with
	 * no POSIX payoff, so skip ALL atime-only updates on a multi-node mount
	 * (= mounting cluster-wide relatime->effectively noatime).  mtime/ctime
	 * updates (real metadata changes) still go through.
	 */
	{ extern bool mxfs_inode_is_peer_ag(struct xfs_inode *ip);
	  extern bool mxfs_v5_dlm_is_single_node(struct mxfs_v5_dlm *);
	  bool atime_only;
/* see the fs_update_time note above xfs_vn_update_time's definition */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 90, 0)
	  atime_only = (type == FS_UPD_ATIME);
#else
	  atime_only = ((flags & (S_ATIME | S_MTIME | S_CTIME)) == S_ATIME);
#endif
	  if (atime_only && mxfs_inode_is_peer_ag(ip))
		return 0;
	  if (atime_only && mp->m_mxfs_dlm &&
	      !mxfs_v5_dlm_is_single_node(mp->m_mxfs_dlm))
		return 0;
	}

	if (inode->i_sb->s_flags & SB_LAZYTIME) {
/* see the fs_update_time note above xfs_vn_update_time's definition */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 90, 0)
		int dirty;

		dirty = inode_update_time(inode, type, flags);
		if (dirty <= 0)
			return dirty;
		if (dirty == I_DIRTY_TIME) {
			__mark_inode_dirty(inode, I_DIRTY_TIME);
			return 0;
		}
#else
		/*
		 * THE SAME NAME IS A DIFFERENT FUNCTION BEFORE 7.0.  Upstream's
		 * inode_update_time(inode, type, flags) sets the timestamps and
		 * returns the I_DIRTY_* flags for the caller to apply.  On every
		 * kernel through 6.x, inode_update_time(inode, flags) is the VFS
		 * DISPATCHER: it calls inode->i_op->update_time when the
		 * filesystem installs one, and XFS does — so calling it from here
		 * is calling this function, and the first timestamp update on a
		 * lazytime mount recursed until the stack guard page was hit and
		 * the node panicked (measured: 169 alternating frames of
		 * xfs_vn_update_time / inode_update_time under a 4 KiB dd on
		 * 6.8.0-101-generic).  The pre-7.0 helper with the contract this
		 * branch wants is generic_update_time(): it sets the timestamps,
		 * marks the inode I_DIRTY_TIME (deferred) or I_DIRTY_SYNC (an
		 * iversion bump), and never re-enters ->update_time.  This is the
		 * shape upstream XFS had on these kernels.
		 */
		if (!((flags & S_VERSION) &&
		      inode_maybe_inc_iversion(inode, false))) {
			mxfs_generic_update_time(inode, flags);
			return 0;
		}
#endif

		/* Capture the iversion update that just occurred */
		log_flags |= XFS_ILOG_CORE;
	} else {
		/*
		 * The IOCB_NOWAIT fast-fail belongs ONLY to the 3-arg
		 * ->update_time form (enum fs_update_time type, unsigned int
		 * flags) where `flags` genuinely carries IOCB_* bits.  That form
		 * was introduced upstream by commit 761475268fa8 ("fs: refactor
		 * ->update_time handling"), first released in v7.0-rc1 (verified
		 * via `git describe --contains` in the reference tree) — the same
		 * boundary the 3-arg-signature gates in this function use.
		 *
		 * Before v7.0 (every kernel through 6.17.2, incl. the 6.17.2-1-pve
		 * target) ->update_time is the 2-arg form whose single `int flags`
		 * carries S_* time bits, and S_VERSION == 8 == IOCB_NOWAIT (0x8).
		 * An ordinary version-bumping write passes flags = S_MTIME|S_CTIME
		 * |S_VERSION (0xE), which the old KERNEL_VERSION(6,15,0) gate then
		 * matched against IOCB_NOWAIT and returned a SPURIOUS -EAGAIN to a
		 * blocking O_DIRECT write.  proven by instrument on pve1/pve2: fio_perf
		 * recorded seqW=0/randW=0 because every rewrite after drop_caches
		 * (which evicts the inode so file_modified re-runs ->update_time)
		 * EAGAIN'd here.  The bug was invisible on 6.8 (< 6.15 => compiled
		 * out) which is where the whole matrix was validated.
		 *
		 * The VFS caller (file_modified_flags) already returns -EAGAIN for
		 * a genuine IOCB_NOWAIT write BEFORE ever calling ->update_time, so
		 * the pre-7.0 (2-arg, S_*) form must not repeat the test here.
		 */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 90, 0)
		if (flags & IOCB_NOWAIT)
			return -EAGAIN;
#endif
	}

	error = xfs_trans_alloc(mp, &M_RES(mp)->tr_fsyncts, 0, 0, 0, &tp);
	if (error)
		return error;

	xfs_ilock(ip, XFS_ILOCK_EXCL);
	/*
	 * 0.84.14 (D-0958): when the caller registered this inode as a
	 * fallible boundary (the write path, around kiocb_modified) and the
	 * cluster acquire under the lock above was abandoned, the local lock
	 * is held with no grant.  Nothing is joined and the reservation is
	 * clean, so cancel it and return the refusal; the registering caller
	 * names the stage.  An unregistered caller (a page fault's
	 * file_update_time) waited above exactly as before.
	 */
	if (mp->m_mxfs_dlm) {
		extern bool mxfs_acqfall_refused(u64 ino);

		if (unlikely(mxfs_acqfall_refused(ip->i_ino))) {
			xfs_iunlock(ip, XFS_ILOCK_EXCL);
			xfs_trans_cancel(tp);
			return -EIO;
		}
	}
	if (mxfs_incarn_refused_locked(ip, "update_time")) {
		xfs_iunlock(ip, XFS_ILOCK_EXCL);
		xfs_trans_cancel(tp);
		return -ESTALE;
	}
/* see the fs_update_time note above xfs_vn_update_time's definition */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 90, 0)
	if (type == FS_UPD_ATIME)
		inode_set_atime_to_ts(inode, current_time(inode));
	else
		inode_set_mtime_to_ts(inode, inode_set_ctime_current(inode));
#else
	if (flags & S_ATIME)
		inode_set_atime_to_ts(inode, current_time(inode));
	if (flags & S_MTIME)
		inode_set_mtime_to_ts(inode, inode_set_ctime_current(inode));
	if (flags & S_CTIME)
		inode_set_ctime_current(inode);
#endif
	xfs_trans_ijoin(tp, ip, XFS_ILOCK_EXCL);
	xfs_trans_log_inode(tp, ip, log_flags);
	return xfs_trans_commit(tp);
}

/*
 * RHEL 9 keeps the pre-6.6 ->update_time slot, which hands in the time to set
 * while carrying the 6.6 helpers (generic_update_time(inode, flags),
 * inode_set_ctime_current).  The body above sets the current time itself, and
 * the VFS computed `now` with current_time() too, so the argument is dropped.
 */
#ifdef MXFS_HAVE_UPDATE_TIME_TIMESPEC
STATIC int
xfs_vn_update_time_timespec(
	struct inode		*inode,
	struct timespec64	*now,
	int			flags)
{
	return xfs_vn_update_time(inode, flags);
}
#define XFS_VN_UPDATE_TIME	xfs_vn_update_time_timespec
#else
#define XFS_VN_UPDATE_TIME	xfs_vn_update_time
#endif

/*
 * Not static: below 6.19 the VFS has no ->sync_lazytime to install this in, and
 * the deferred timestamp is completed through super_operations->dirty_inode
 * instead — which lives in xfs_super.c and calls straight through to here, so
 * the transaction that persists a lazytime timestamp is written once whichever
 * hook the running kernel offers.
 */
void
xfs_vn_sync_lazytime(
	struct inode		*inode)
{
	struct xfs_inode	*ip = XFS_I(inode);
	struct xfs_mount	*mp = ip->i_mount;
	struct xfs_trans	*tp;

	if (xfs_trans_alloc(mp, &M_RES(mp)->tr_fsyncts, 0, 0, 0, &tp))
		return;
	xfs_ilock(ip, XFS_ILOCK_EXCL);
	xfs_trans_ijoin(tp, ip, XFS_ILOCK_EXCL);
	xfs_trans_log_inode(tp, ip, XFS_ILOG_TIMESTAMP);
	xfs_trans_commit(tp);
}

STATIC int
xfs_vn_fiemap(
	struct inode		*inode,
	struct fiemap_extent_info *fieinfo,
	u64			start,
	u64			length)
{
	int			error;

	xfs_ilock(XFS_I(inode), XFS_IOLOCK_SHARED);
	if (fieinfo->fi_flags & FIEMAP_FLAG_XATTR) {
		fieinfo->fi_flags &= ~FIEMAP_FLAG_XATTR;
		error = iomap_fiemap(inode, fieinfo, start, length,
				&xfs_xattr_iomap_ops);
	} else {
		error = iomap_fiemap(inode, fieinfo, start, length,
				&xfs_read_iomap_ops);
	}
	xfs_iunlock(XFS_I(inode), XFS_IOLOCK_SHARED);

	return error;
}

STATIC int
xfs_vn_tmpfile(
	struct mnt_idmap	*idmap,
	struct inode		*dir,
	struct file		*file,
	umode_t			mode)
{
	int err = xfs_generic_create(idmap, dir, file->f_path.dentry, mode, 0, file);

	return finish_open_simple(file, err);
}

/*
 * Linux extended inode flags: FS_IOC_GETFLAGS/SETFLAGS (chattr, lsattr) and
 * FS_IOC_FSGETXATTR/FSSETXATTR (extent size hints, project ids).
 *
 * pal/linux/xfs_ioctl.c is not built (its other ioctls have no cluster
 * semantics), and the stubs these replace answered -EOPNOTSUPP, so chattr +i
 * failed and Proxmox could not protect a template's base disk
 * (D-CHATTR-IMMUTABLE-FAILS-ON-MESHXFS-SO-PROXMOX-CANNOT-PROTECT-A-TEMPLATE-DISK).
 * This is upstream's fileattr code with the cluster gates of getattr and
 * setattr: the read is made under the inode's grant, so a peer's change is
 * seen, and the change is one inode transaction whose ILOCK_EXCL is the
 * cluster acquire, exactly as chmod's is.  A peer that held the inode is
 * revoked and reloads it, and the reload carries the flags into the VFS
 * inode (xfs_diflags_to_iflags in mxfs_dlm_reload_inode).
 */
static void
xfs_fill_fsxattr(
	struct xfs_inode	*ip,
	struct file_kattr	*fa)
{
	struct xfs_mount	*mp = ip->i_mount;
	struct xfs_ifork	*ifp = &ip->i_df;

	fileattr_fill_xflags(fa, xfs_ip2xflags(ip));

	if (ip->i_diflags & XFS_DIFLAG_EXTSIZE) {
		fa->fsx_extsize = XFS_FSB_TO_B(mp, ip->i_extsize);
	} else if (ip->i_diflags & XFS_DIFLAG_EXTSZINHERIT) {
		/*
		 * Don't let a misaligned extent size hint on a directory
		 * escape to userspace if it won't pass the setattr checks
		 * later.
		 */
		if ((ip->i_diflags & XFS_DIFLAG_RTINHERIT) &&
		    xfs_extlen_to_rtxmod(mp, ip->i_extsize) > 0) {
			fa->fsx_xflags &= ~(FS_XFLAG_EXTSIZE |
					    FS_XFLAG_EXTSZINHERIT);
			fa->fsx_extsize = 0;
		} else {
			fa->fsx_extsize = XFS_FSB_TO_B(mp, ip->i_extsize);
		}
	}

	if (ip->i_diflags2 & XFS_DIFLAG2_COWEXTSIZE) {
		if ((ip->i_diflags & XFS_DIFLAG_RTINHERIT) &&
		    ip->i_cowextsize % mp->m_sb.sb_rextsize > 0) {
			fa->fsx_xflags &= ~FS_XFLAG_COWEXTSIZE;
			fa->fsx_cowextsize = 0;
		} else {
			fa->fsx_cowextsize = XFS_FSB_TO_B(mp, ip->i_cowextsize);
		}
	}

	fa->fsx_projid = ip->i_projid;
	if (!xfs_need_iread_extents(ifp))
		fa->fsx_nextents = xfs_iext_count(ifp);
	else
		fa->fsx_nextents = xfs_ifork_nextents(ifp);
}

int
xfs_fileattr_get(
	struct dentry		*dentry,
	struct file_kattr	*fa)
{
	struct xfs_inode	*ip = XFS_I(d_inode(dentry));
	struct xfs_mount	*mp = ip->i_mount;
	extern int mxfs_getattr_dlm_lock(struct xfs_inode *ip);
	extern void mxfs_getattr_dlm_unlock(struct xfs_inode *ip);
	int			glk;

	if (xfs_is_shutdown(mp))
		return -EIO;
	mxfs_mount_auth_gate(mp, "fileattr_get");
	if (xfs_is_shutdown(mp) || mxfs_mount_auth_closed(mp))
		return -EIO;
	if (mxfs_inode_incarn_estale(ip))
		return -ESTALE;

	/* as getattr: the flags a peer committed are read under the grant */
	glk = mxfs_getattr_dlm_lock(ip);
	if (glk < 0)
		return glk;

	xfs_ilock(ip, XFS_ILOCK_SHARED);
	xfs_fill_fsxattr(ip, fa);
	xfs_iunlock(ip, XFS_ILOCK_SHARED);

	if (glk == 1)
		mxfs_getattr_dlm_unlock(ip);
	return 0;
}

static int
xfs_ioctl_setattr_xflags(
	struct xfs_trans	*tp,
	struct xfs_inode	*ip,
	struct file_kattr	*fa)
{
	struct xfs_mount	*mp = ip->i_mount;
	bool			rtflag = (fa->fsx_xflags & FS_XFLAG_REALTIME);
	uint64_t		i_flags2;

	if (rtflag != XFS_IS_REALTIME_INODE(ip)) {
		/* Can't change realtime flag if any extents are allocated. */
		if (xfs_inode_has_filedata(ip))
			return -EINVAL;

		/*
		 * If S_DAX is enabled on this file, we can only switch the
		 * device if both support fsdax.  We can't update S_DAX because
		 * there might be other threads walking down the access paths.
		 */
		if (IS_DAX(VFS_I(ip)) &&
		    (mp->m_ddev_targp->bt_daxdev == NULL ||
		     (mp->m_rtdev_targp &&
		      mp->m_rtdev_targp->bt_daxdev == NULL)))
			return -EINVAL;
	}

	if (rtflag) {
		/* If realtime flag is set then must have realtime device */
		if (mp->m_sb.sb_rblocks == 0 || mp->m_sb.sb_rextsize == 0 ||
		    xfs_extlen_to_rtxmod(mp, ip->i_extsize))
			return -EINVAL;
	}

	/* diflags2 only valid for v3 inodes. */
	i_flags2 = xfs_flags2diflags2(ip, fa->fsx_xflags);
	if (i_flags2 && !xfs_has_v3inodes(mp))
		return -EINVAL;

	ip->i_diflags = xfs_flags2diflags(ip, fa->fsx_xflags);
	ip->i_diflags2 = i_flags2;

	xfs_diflags_to_iflags(ip, false);

	/*
	 * Make the stable writes flag match that of the device the inode
	 * resides on when flipping the RT flag.
	 */
	if (rtflag != XFS_IS_REALTIME_INODE(ip) && S_ISREG(VFS_I(ip)->i_mode))
		xfs_update_stable_writes(ip);

	xfs_trans_ichgtime(tp, ip, XFS_ICHGTIME_CHG);
	xfs_trans_log_inode(tp, ip, XFS_ILOG_CORE);
	XFS_STATS_INC(mp, xs_ig_attrchg);
	return 0;
}

static void
xfs_ioctl_setattr_prepare_dax(
	struct xfs_inode	*ip,
	struct file_kattr	*fa)
{
	struct xfs_mount	*mp = ip->i_mount;
	struct inode            *inode = VFS_I(ip);

	if (S_ISDIR(inode->i_mode))
		return;

	if (xfs_has_dax_always(mp) || xfs_has_dax_never(mp))
		return;

	if (((fa->fsx_xflags & FS_XFLAG_DAX) &&
	    !(ip->i_diflags2 & XFS_DIFLAG2_DAX)) ||
	    (!(fa->fsx_xflags & FS_XFLAG_DAX) &&
	     (ip->i_diflags2 & XFS_DIFLAG2_DAX)))
		d_mark_dontcache(inode);
}

/*
 * Set up the transaction for the change, the inode locked exclusively.  The
 * ILOCK_EXCL is the change's first cluster acquire, so on a cluster mount the
 * inode is registered around it as chmod's is: an acquire the master never
 * acknowledged fails this change with -EIO instead of waiting without bound.
 */
static struct xfs_trans *
xfs_ioctl_setattr_get_trans(
	struct xfs_inode	*ip,
	struct xfs_dquot	*pdqp)
{
	struct xfs_mount	*mp = ip->i_mount;
	struct xfs_trans	*tp;
	int			error = -EROFS;

	if (xfs_is_readonly(mp))
		goto out_error;
	error = -EIO;
	if (xfs_is_shutdown(mp))
		goto out_error;

	if (mp->m_mxfs_dlm) {
		extern int mxfs_trans_alloc_ichange_fallible(struct xfs_inode *,
				struct xfs_dquot *, struct xfs_dquot *,
				struct xfs_dquot *, bool, struct xfs_trans **,
				const char *);

		error = mxfs_trans_alloc_ichange_fallible(ip, NULL, NULL, pdqp,
				mxfs_current_capable_noaudit(CAP_FOWNER), &tp,
				"fileattr");
	} else {
		error = xfs_trans_alloc_ichange(ip, NULL, NULL, pdqp,
				mxfs_current_capable_noaudit(CAP_FOWNER), &tp);
	}
	if (error)
		goto out_error;

	if (xfs_has_wsync(mp))
		xfs_trans_set_sync(tp);

	return tp;

out_error:
	return ERR_PTR(error);
}

/*
 * Validate a proposed extent size hint.  For regular files, the hint can only
 * be changed if no extents are allocated.
 */
static int
xfs_ioctl_setattr_check_extsize(
	struct xfs_inode	*ip,
	struct file_kattr	*fa)
{
	struct xfs_mount	*mp = ip->i_mount;
	xfs_failaddr_t		failaddr;
	uint16_t		new_diflags;

	if (!fa->fsx_valid)
		return 0;

	if (S_ISREG(VFS_I(ip)->i_mode) && xfs_inode_has_filedata(ip) &&
	    XFS_FSB_TO_B(mp, ip->i_extsize) != fa->fsx_extsize)
		return -EINVAL;

	if (fa->fsx_extsize & mp->m_blockmask)
		return -EINVAL;

	new_diflags = xfs_flags2diflags(ip, fa->fsx_xflags);

	/*
	 * Inode verifiers do not check that the extent size hint is an integer
	 * multiple of the rt extent size on a directory with both rtinherit
	 * and extszinherit flags set.  Don't let sysadmins misconfigure
	 * directories.
	 */
	if ((new_diflags & XFS_DIFLAG_RTINHERIT) &&
	    (new_diflags & XFS_DIFLAG_EXTSZINHERIT)) {
		unsigned int	rtextsize_bytes;

		rtextsize_bytes = XFS_FSB_TO_B(mp, mp->m_sb.sb_rextsize);
		if (fa->fsx_extsize % rtextsize_bytes)
			return -EINVAL;
	}

	failaddr = xfs_inode_validate_extsize(ip->i_mount,
			XFS_B_TO_FSB(mp, fa->fsx_extsize),
			VFS_I(ip)->i_mode, new_diflags);
	return failaddr != NULL ? -EINVAL : 0;
}

static int
xfs_ioctl_setattr_check_cowextsize(
	struct xfs_inode	*ip,
	struct file_kattr	*fa)
{
	struct xfs_mount	*mp = ip->i_mount;
	xfs_failaddr_t		failaddr;
	uint64_t		new_diflags2;
	uint16_t		new_diflags;

	if (!fa->fsx_valid)
		return 0;

	if (fa->fsx_cowextsize & mp->m_blockmask)
		return -EINVAL;

	new_diflags = xfs_flags2diflags(ip, fa->fsx_xflags);
	new_diflags2 = xfs_flags2diflags2(ip, fa->fsx_xflags);

	failaddr = xfs_inode_validate_cowextsize(ip->i_mount,
			XFS_B_TO_FSB(mp, fa->fsx_cowextsize),
			VFS_I(ip)->i_mode, new_diflags, new_diflags2);
	return failaddr != NULL ? -EINVAL : 0;
}

static int
xfs_ioctl_setattr_check_projid(
	struct xfs_inode	*ip,
	struct file_kattr	*fa)
{
	if (!fa->fsx_valid)
		return 0;

	/* Disallow 32bit project ids if 32bit IDs are not enabled. */
	if (fa->fsx_projid > (uint16_t)-1 &&
	    !xfs_has_projid32(ip->i_mount))
		return -EINVAL;
	return 0;
}

int
xfs_fileattr_set(
	struct mnt_idmap	*idmap,
	struct dentry		*dentry,
	struct file_kattr	*fa)
{
	struct xfs_inode	*ip = XFS_I(d_inode(dentry));
	struct xfs_mount	*mp = ip->i_mount;
	struct xfs_trans	*tp;
	struct xfs_dquot	*pdqp = NULL;
	struct xfs_dquot	*olddquot = NULL;
	int			error;

	error = mxfs_quar_gate_op(ip, "fileattr");
	if (unlikely(error))
		return error;

	if (!fa->fsx_valid) {
		if (fa->flags & ~(FS_IMMUTABLE_FL | FS_APPEND_FL |
				  FS_NOATIME_FL | FS_NODUMP_FL |
				  FS_SYNC_FL | FS_DAX_FL | FS_PROJINHERIT_FL))
			return -EOPNOTSUPP;
	}

	error = xfs_ioctl_setattr_check_projid(ip, fa);
	if (error)
		return error;

	/*
	 * If disk quotas is on, we make sure that the dquots do exist on disk,
	 * before we start any other transactions. Trying to do this later
	 * is messy. We don't care to take a readlock to look at the ids
	 * in inode here, because we can't hold it across the trans_reserve.
	 * If the IDs do change before we take the ilock, we're covered
	 * because the i_*dquot fields will get updated anyway.
	 */
	if (fa->fsx_valid && XFS_IS_QUOTA_ON(mp)) {
		error = xfs_qm_vop_dqalloc(ip, VFS_I(ip)->i_uid,
				VFS_I(ip)->i_gid, fa->fsx_projid,
				XFS_QMOPT_PQUOTA, NULL, NULL, &pdqp);
		if (error)
			return error;
	}

	xfs_ioctl_setattr_prepare_dax(ip, fa);

	tp = xfs_ioctl_setattr_get_trans(ip, pdqp);
	if (IS_ERR(tp)) {
		error = PTR_ERR(tp);
		goto error_free_dquots;
	}

	error = xfs_ioctl_setattr_check_extsize(ip, fa);
	if (error)
		goto error_trans_cancel;

	error = xfs_ioctl_setattr_check_cowextsize(ip, fa);
	if (error)
		goto error_trans_cancel;

	error = xfs_ioctl_setattr_xflags(tp, ip, fa);
	if (error)
		goto error_trans_cancel;

	if (!fa->fsx_valid)
		goto skip_xattr;
	/*
	 * Change file ownership.  Must be the owner or privileged.  CAP_FSETID
	 * overrides the following restrictions:
	 *
	 * The set-user-ID and set-group-ID bits of a file will be cleared upon
	 * successful return from chown()
	 */

	if ((VFS_I(ip)->i_mode & (S_ISUID|S_ISGID)) &&
	    !capable_wrt_inode_uidgid(idmap, VFS_I(ip), CAP_FSETID))
		VFS_I(ip)->i_mode &= ~(S_ISUID|S_ISGID);

	/* Change the ownerships and register project quota modifications */
	if (ip->i_projid != fa->fsx_projid) {
		if (XFS_IS_PQUOTA_ON(mp)) {
			olddquot = xfs_qm_vop_chown(tp, ip,
						&ip->i_pdquot, pdqp);
		}
		ip->i_projid = fa->fsx_projid;
	}

	/*
	 * Only set the extent size hint if we've already determined that the
	 * extent size hint should be set on the inode. If no extent size flags
	 * are set on the inode then unconditionally clear the extent size hint.
	 */
	if (ip->i_diflags & (XFS_DIFLAG_EXTSIZE | XFS_DIFLAG_EXTSZINHERIT))
		ip->i_extsize = XFS_B_TO_FSB(mp, fa->fsx_extsize);
	else
		ip->i_extsize = 0;

	if (xfs_has_v3inodes(mp)) {
		if (ip->i_diflags2 & XFS_DIFLAG2_COWEXTSIZE)
			ip->i_cowextsize = XFS_B_TO_FSB(mp, fa->fsx_cowextsize);
		else
			ip->i_cowextsize = 0;
	}

skip_xattr:
	error = xfs_trans_commit(tp);

	/*
	 * Release any dquot(s) the inode had kept before chown.
	 */
	xfs_qm_dqrele(olddquot);
	xfs_qm_dqrele(pdqp);

	return error;

error_trans_cancel:
	xfs_trans_cancel(tp);
error_free_dquots:
	xfs_qm_dqrele(pdqp);
	return error;
}

/*
 * D-2NODE-SHARED-DIR-RENAME-UNLINK-CONTENTION-RETURNS-EIO-CAW-ESTALE-TCP:
 * which -ESTALE reaches the application.  The VFS retries an operation that
 * returned -ESTALE once, walking its names again with LOOKUP_REVAL
 * (retry_estale; do_filp_open's third path_openat), so only an -ESTALE the
 * retry itself gets reaches the caller.  The walk's flags are not passed to
 * ->create, ->unlink, ->rename or ->open, so each task is stamped where they
 * are seen: mxfs_estale_reval_mark(), from mxfs_drevalidate_traced and from
 * ->lookup, sets the task's slot on a walk that carries LOOKUP_REVAL and
 * clears it on the task's next walk without it.  An -ESTALE returned while the
 * task's slot is set is the retry's (attempt=2); any other is a first attempt
 * the VFS retries (attempt=1).  A read() has no retry and is always attempt 1.
 * Two tasks whose pids share a slot can misfile each other's retry as a first
 * attempt, never the reverse.
 *
 * estale_out (read; a write zeroes it): per operation, first/retry counts.
 * P-ESTALE-OUT: one line per -ESTALE, the first 4000 since load, with the
 * task, the names and the inodes' stale marks.  Neither changes what any
 * operation returns.
 */
#define MXFS_EO_SLOTS	1024
static atomic64_t mxfs_eo_slot[MXFS_EO_SLOTS];

enum { MXFS_EO_LOOKUP, MXFS_EO_CREATE, MXFS_EO_UNLINK, MXFS_EO_RMDIR,
       MXFS_EO_RENAME, MXFS_EO_GETATTR, MXFS_EO_OPEN, MXFS_EO_READ, MXFS_EO_N };
static const char *const mxfs_eo_name[MXFS_EO_N] = {
	"lookup", "create", "unlink", "rmdir", "rename", "getattr", "open", "read"
};
static atomic64_t mxfs_eo_count[MXFS_EO_N][2];
static atomic64_t mxfs_eo_marks;

/* called from pal/linux/xfs_super.c and pal/linux/xfs_file.c, which declare
 * them where they call them */
void mxfs_estale_reval_mark(unsigned int flags);
void mxfs_estale_out_file(struct file *file, bool read);

void
mxfs_estale_reval_mark(
	unsigned int		flags)
{
	atomic64_t		*s = &mxfs_eo_slot[(u32)current->pid % MXFS_EO_SLOTS];
	u64			me = (u64)(u32)current->pid << 32;

	if (flags & LOOKUP_REVAL) {
		atomic64_set(s, me | (u32)jiffies);
		atomic64_inc(&mxfs_eo_marks);
	} else if ((atomic64_read(s) & ~0xffffffffULL) == me) {
		atomic64_set(s, 0);
	}
}

static void
mxfs_eo_note(
	int			op,
	struct inode		*dir,
	struct dentry		*de,
	struct inode		*inode,
	struct dentry		*de2,
	struct inode		*inode2)
{
	static atomic_t		n = ATOMIC_INIT(0);
	u64			v = atomic64_read(&mxfs_eo_slot[(u32)current->pid %
							     MXFS_EO_SLOTS]);
	int			attempt = op != MXFS_EO_READ &&
					  (v >> 32) == (u32)current->pid ? 2 : 1;
	struct xfs_inode	*ip = inode ? XFS_I(inode) : NULL;
	struct xfs_inode	*ip2 = inode2 ? XFS_I(inode2) : NULL;
	struct xfs_inode	*dp = dir ? XFS_I(dir) : NULL;

	atomic64_inc(&mxfs_eo_count[op][attempt - 1]);
	if (atomic_inc_return(&n) > 4000)
		return;
	pr_warn("mxfs: P-ESTALE-OUT op=%s attempt=%d reval_age_ms=%d pid=%d comm=%s dp=%llu dp_incarn_stale=%d name=%pd ino=%llu incarn_stale=%d dlm_stale=%d name2=%pd ino2=%llu incarn_stale2=%d dlm_stale2=%d -- an -ESTALE returned to the VFS\n",
		mxfs_eo_name[op], attempt,
		attempt == 2 ? (int)jiffies_to_msecs((u32)jiffies - (u32)v) : -1,
		current->pid, current->comm,
		dp ? (unsigned long long)dp->i_ino : 0ULL,
		dp && xfs_iflags_test(dp, MXFS_IF_INCARN_STALE) ? 1 : 0,
		de,
		ip ? (unsigned long long)ip->i_ino : 0ULL,
		ip && xfs_iflags_test(ip, MXFS_IF_INCARN_STALE) ? 1 : 0,
		ip && READ_ONCE(ip->i_dlm_stale) ? 1 : 0,
		de2 ? de2 : de,
		ip2 ? (unsigned long long)ip2->i_ino : 0ULL,
		ip2 && xfs_iflags_test(ip2, MXFS_IF_INCARN_STALE) ? 1 : 0,
		ip2 && READ_ONCE(ip2->i_dlm_stale) ? 1 : 0);
}

/* the file side: an open or a read that returns -ESTALE (mxfs_open_estale_note) */
void
mxfs_estale_out_file(
	struct file		*file,
	bool			read)
{
	mxfs_eo_note(read ? MXFS_EO_READ : MXFS_EO_OPEN, NULL,
		     file->f_path.dentry, file_inode(file), NULL, NULL);
}

static int
mxfs_eo_get(
	char			*buf,
	const struct kernel_param *kp)
{
	int			i, len = 0;

	for (i = 0; i < MXFS_EO_N; i++)
		len += scnprintf(buf + len, PAGE_SIZE - len, "%s%s=%lld/%lld",
				 i ? " " : "", mxfs_eo_name[i],
				 (long long)atomic64_read(&mxfs_eo_count[i][0]),
				 (long long)atomic64_read(&mxfs_eo_count[i][1]));
	len += scnprintf(buf + len, PAGE_SIZE - len, " reval_marks=%lld\n",
			 (long long)atomic64_read(&mxfs_eo_marks));
	return len;
}

static int
mxfs_eo_set(
	const char		*val,
	const struct kernel_param *kp)
{
	int			i;

	for (i = 0; i < MXFS_EO_N; i++) {
		atomic64_set(&mxfs_eo_count[i][0], 0);
		atomic64_set(&mxfs_eo_count[i][1], 0);
	}
	atomic64_set(&mxfs_eo_marks, 0);
	return 0;
}

static const struct kernel_param_ops mxfs_eo_ops = {
	.set	= mxfs_eo_set,
	.get	= mxfs_eo_get,
};
module_param_cb(estale_out, &mxfs_eo_ops, NULL, 0644);
MODULE_PARM_DESC(estale_out,
	"per operation, the -ESTALEs returned to the VFS as first/retry counts (the retry's reach the application); reval_marks counts LOOKUP_REVAL walk steps seen (write zeroes)");

static struct dentry *
mxfs_vn_lookup_eo(
	struct inode		*dir,
	struct dentry		*dentry,
	unsigned int		flags)
{
	struct dentry		*d;

	mxfs_estale_reval_mark(flags);
	d = xfs_vn_lookup(dir, dentry, flags);
	if (unlikely(IS_ERR(d) && PTR_ERR(d) == -ESTALE))
		mxfs_eo_note(MXFS_EO_LOOKUP, dir, dentry, NULL, NULL, NULL);
	return d;
}

static struct dentry *
mxfs_vn_ci_lookup_eo(
	struct inode		*dir,
	struct dentry		*dentry,
	unsigned int		flags)
{
	struct dentry		*d;

	mxfs_estale_reval_mark(flags);
	d = xfs_vn_ci_lookup(dir, dentry, flags);
	if (unlikely(IS_ERR(d) && PTR_ERR(d) == -ESTALE))
		mxfs_eo_note(MXFS_EO_LOOKUP, dir, dentry, NULL, NULL, NULL);
	return d;
}

static int
mxfs_vn_create_eo(
	struct mnt_idmap	*idmap,
	struct inode		*dir,
	struct dentry		*dentry,
	umode_t			mode
#ifndef MXFS_HAVE_CREATE_NO_EXCL
	, bool			excl
#endif
	)
{
#ifdef MXFS_HAVE_CREATE_NO_EXCL
	/*
	 * The kernel no longer says whether the create is exclusive.  For a
	 * system call the lost race's -ESTALE is right either way: the call is
	 * walked again with LOOKUP_REVAL, finds the winner's name, and opens it
	 * or, asked for O_EXCL, fails with -EEXIST.  A kernel thread (an NFS or
	 * SMB server) creates through vfs_create, always exclusively and with no
	 * such second walk, so it is told -EEXIST at once, as before.
	 */
	bool			excl = current->flags & PF_KTHREAD;
#endif
	int			error = xfs_vn_create(idmap, dir, dentry, mode, excl);

	if (unlikely(error == -ESTALE))
		mxfs_eo_note(MXFS_EO_CREATE, dir, dentry, NULL, NULL, NULL);
	return error;
}

/* the VFS holds the dentry, and so its inode, until ->unlink and ->rename return */
static int
mxfs_vn_unlink_eo(
	struct inode		*dir,
	struct dentry		*dentry)
{
	struct inode		*inode = d_inode(dentry);
	int			error = xfs_vn_unlink(dir, dentry);

	if (unlikely(error == -ESTALE))
		mxfs_eo_note(MXFS_EO_UNLINK, dir, dentry, inode, NULL, NULL);
	return error;
}

static int
mxfs_vn_rmdir_eo(
	struct inode		*dir,
	struct dentry		*dentry)
{
	struct inode		*inode = d_inode(dentry);
	int			error = xfs_vn_unlink(dir, dentry);

	if (unlikely(error == -ESTALE))
		mxfs_eo_note(MXFS_EO_RMDIR, dir, dentry, inode, NULL, NULL);
	return error;
}

static int
mxfs_vn_rename_eo(
	struct mnt_idmap	*idmap,
	struct inode		*odir,
	struct dentry		*odentry,
	struct inode		*ndir,
	struct dentry		*ndentry,
	unsigned int		flags)
{
	struct inode		*oinode = d_inode(odentry);
	struct inode		*ninode = d_inode(ndentry);
	int			error = xfs_vn_rename(idmap, odir, odentry, ndir,
						      ndentry, flags);

	if (unlikely(error == -ESTALE))
		mxfs_eo_note(MXFS_EO_RENAME, odir, odentry, oinode, ndentry,
			     ninode);
	return error;
}

static int
mxfs_vn_getattr_eo(
	struct mnt_idmap	*idmap,
	const struct path	*path,
	struct kstat		*stat,
	u32			request_mask,
	unsigned int		query_flags)
{
	int			error = xfs_vn_getattr(idmap, path, stat,
						       request_mask, query_flags);

	if (unlikely(error == -ESTALE))
		mxfs_eo_note(MXFS_EO_GETATTR, NULL, path->dentry,
			     d_inode(path->dentry), NULL, NULL);
	return error;
}

static const struct inode_operations xfs_inode_operations = {
	.MXFS_IOP_GET_INODE_ACL	= xfs_get_acl,
	.set_acl		= xfs_set_acl,
	.getattr		= mxfs_vn_getattr_eo,
	.setattr		= xfs_vn_setattr,
	.listxattr		= xfs_vn_listxattr,
	.fiemap			= xfs_vn_fiemap,
	.update_time		= XFS_VN_UPDATE_TIME,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
	.sync_lazytime		= xfs_vn_sync_lazytime,
#endif
	.fileattr_get		= xfs_fileattr_get,
	.fileattr_set		= xfs_fileattr_set,
#else
	.fileattr_get		= xfs_fileattr_get,
	.fileattr_set		= xfs_fileattr_set,
#endif
};

static const struct inode_operations xfs_dir_inode_operations = {
	.create			= mxfs_vn_create_eo,
	.lookup			= mxfs_vn_lookup_eo,
	.link			= xfs_vn_link,
	.unlink			= mxfs_vn_unlink_eo,
	.symlink		= xfs_vn_symlink,
	.mkdir			= xfs_vn_mkdir,
	/*
	 * Yes, XFS uses the same method for rmdir and unlink.
	 *
	 * There are some subtile differences deeper in the code,
	 * but we use S_ISDIR to check for those.
	 */
	.rmdir			= mxfs_vn_rmdir_eo,
	.mknod			= xfs_vn_mknod,
	.rename			= mxfs_vn_rename_eo,
	.MXFS_IOP_GET_INODE_ACL	= xfs_get_acl,
	.set_acl		= xfs_set_acl,
	.getattr		= mxfs_vn_getattr_eo,
	.setattr		= xfs_vn_setattr,
	.listxattr		= xfs_vn_listxattr,
	.update_time		= XFS_VN_UPDATE_TIME,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
	.sync_lazytime		= xfs_vn_sync_lazytime,
#endif
	.tmpfile		= xfs_vn_tmpfile,
	.fileattr_get		= xfs_fileattr_get,
	.fileattr_set		= xfs_fileattr_set,
};

static const struct inode_operations xfs_dir_ci_inode_operations = {
	.create			= mxfs_vn_create_eo,
	.lookup			= mxfs_vn_ci_lookup_eo,
	.link			= xfs_vn_link,
	.unlink			= mxfs_vn_unlink_eo,
	.symlink		= xfs_vn_symlink,
	.mkdir			= xfs_vn_mkdir,
	/*
	 * Yes, XFS uses the same method for rmdir and unlink.
	 *
	 * There are some subtile differences deeper in the code,
	 * but we use S_ISDIR to check for those.
	 */
	.rmdir			= mxfs_vn_rmdir_eo,
	.mknod			= xfs_vn_mknod,
	.rename			= mxfs_vn_rename_eo,
	.MXFS_IOP_GET_INODE_ACL	= xfs_get_acl,
	.set_acl		= xfs_set_acl,
	.getattr		= mxfs_vn_getattr_eo,
	.setattr		= xfs_vn_setattr,
	.listxattr		= xfs_vn_listxattr,
	.update_time		= XFS_VN_UPDATE_TIME,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
	.sync_lazytime		= xfs_vn_sync_lazytime,
#endif
	.tmpfile		= xfs_vn_tmpfile,
	.fileattr_get		= xfs_fileattr_get,
	.fileattr_set		= xfs_fileattr_set,
};

static const struct inode_operations xfs_symlink_inode_operations = {
	.get_link		= xfs_vn_get_link,
	.getattr		= mxfs_vn_getattr_eo,
	.setattr		= xfs_vn_setattr,
	.listxattr		= xfs_vn_listxattr,
	.update_time		= XFS_VN_UPDATE_TIME,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
	.sync_lazytime		= xfs_vn_sync_lazytime,
#endif
	.fileattr_get		= xfs_fileattr_get,
	.fileattr_set		= xfs_fileattr_set,
};

/* Figure out if this file actually supports DAX. */
static bool
xfs_inode_supports_dax(
	struct xfs_inode	*ip)
{
	struct xfs_mount	*mp = ip->i_mount;

	/* Only supported on regular files. */
	if (!S_ISREG(VFS_I(ip)->i_mode))
		return false;

	/* Block size must match page size */
	if (mp->m_sb.sb_blocksize != PAGE_SIZE)
		return false;

	/* Device has to support DAX too. */
	return xfs_inode_buftarg(ip)->bt_daxdev != NULL;
}

static bool
xfs_inode_should_enable_dax(
	struct xfs_inode *ip)
{
	if (!IS_ENABLED(CONFIG_FS_DAX))
		return false;
	if (xfs_has_dax_never(ip->i_mount))
		return false;
	if (!xfs_inode_supports_dax(ip))
		return false;
	if (xfs_has_dax_always(ip->i_mount))
		return true;
	if (ip->i_diflags2 & XFS_DIFLAG2_DAX)
		return true;
	return false;
}

void
xfs_diflags_to_iflags(
	struct xfs_inode	*ip,
	bool init)
{
	struct inode            *inode = VFS_I(ip);
	unsigned int            xflags = xfs_ip2xflags(ip);
	unsigned int            flags = 0;

	ASSERT(!(IS_DAX(inode) && init));

	if (xflags & FS_XFLAG_IMMUTABLE)
		flags |= S_IMMUTABLE;
	if (xflags & FS_XFLAG_APPEND)
		flags |= S_APPEND;
	if (xflags & FS_XFLAG_SYNC)
		flags |= S_SYNC;
	if (xflags & FS_XFLAG_NOATIME)
		flags |= S_NOATIME;
	if (init && xfs_inode_should_enable_dax(ip))
		flags |= S_DAX;

	/*
	 * S_DAX can only be set during inode initialization and is never set by
	 * the VFS, so we cannot mask off S_DAX in i_flags.
	 */
	inode->i_flags &= ~(S_IMMUTABLE | S_APPEND | S_SYNC | S_NOATIME);
	inode->i_flags |= flags;
}

/*
 * Initialize the Linux inode.
 *
 * When reading existing inodes from disk this is called directly from xfs_iget,
 * when creating a new inode it is called from xfs_init_new_inode after setting
 * up the inode. These callers have different criteria for clearing XFS_INEW, so
 * leave it up to the caller to deal with unlocking the inode appropriately.
 */
void
xfs_setup_inode(
	struct xfs_inode	*ip)
{
	struct inode		*inode = &ip->i_vnode;
	gfp_t			gfp_mask;
	bool			is_meta = xfs_is_internal_inode(ip);

	inode->i_ino = ip->i_ino;
	inode_state_set_raw(inode, I_NEW);

	/*
	 *  instrumented ROOT FIX for the P135-PRSWEEP-CYCLE
	 * list corruption hunted across /6/7.  PROVEN mechanism (P141
	 * instrumentation, live capture, build F7F6D5D9AA96198435A4429):
	 * this call used to be unconditional, unlike stock inode_insert5's
	 * own call (fs/inode.c), which guards with "if (list_empty(&inode->
	 * i_sb_list)) inode_sb_list_add(inode);".  This is the ONLY call
	 * site of inode_sb_list_add() anywhere in the mxfs tree.
	 *
	 * Proven culprit: mxfs_dlm_reset_inode_for_create() (xfs_mxfs_dlm.c)
	 * reuses a struct inode for a brand-new file WITHOUT ever routing it
	 * through VFS evict()/inode_sb_list_del() first -- it resets content
	 * (mode, nlink, forks, size) in place for a still-fully-linked,
	 * never-reclaimed inode (the "MXFS multi-node CREATE" cache-hit
	 * branch in xfs_iget_cache_hit, gated on !XFS_IRECLAIMABLE, i.e. a
	 * local struct whose ino a peer freed+reused while WE never
	 * inactivated it).  Live capture confirmed via stack trace: a plain
	 * open(O_CREAT) -> xfs_create -> xfs_icreate -> HERE, no retry loop,
	 * hitting a struct whose i_sb_list was still validly linked from its
	 * PRIOR incarnation.  Unconditionally calling list_add() on an
	 * already-linked node splices it into a new position without
	 * unlinking the old one -- list_add() only fixes up the NEW
	 * neighbors, leaving the old neighbor's ->next still pointing here.
	 * That is exactly the pointer algebra that produces the observed
	 * self-referential-cycle signature pr_sweep/drop_pagecache_sb choke
	 * on (double inode_sb_list_add() without an intervening delete).
	 *
	 * Fix: mirror stock inode_insert5's own guard exactly.  Verified
	 * SAFE for every other caller: the IRECLAIMABLE recycle path
	 * (xfs_iget_recycle) always finds i_sb_list empty by construction
	 * (xfs_fs_destroy_inode, the only site that sets XFS_IRECLAIMABLE,
	 * runs exclusively from generic evict() strictly AFTER
	 * inode_sb_list_del() in that same call); and every cache-miss
	 * (xfs_inode_alloc) struct's i_sb_list is either freshly
	 * INIT_LIST_HEAD'd by the slab ctor (xfs_fs_inode_init_once) or
	 * left empty by a prior clean __xfs_inode_free() -- so list_empty()
	 * reliably means "not linked" on every path except the one this
	 * fixes.  Skipping a redundant add when already linked is exactly
	 * as correct as performing it when not -- sb->s_inodes membership,
	 * not list position, is what matters to every walker.
	 */
	if (likely(list_empty(&inode->i_sb_list))) {
		inode_sb_list_add(inode);
	} else {
		static atomic_t p141_n = ATOMIC_INIT(0);
		int n = atomic_inc_return(&p141_n);

		if (n <= 200)
			mxfs_probe("mxfs: P141-SETUP-SKIP-DOUBLE-ADD ino=0x%llx ip=%px pid=%d comm=%s is_meta=%d count=%d nlink=%u mode=0%o -- inode_sb_list_add SKIPPED, i_sb_list already linked (next=%px prev=%px) -- avoided a double-link\n",
				(unsigned long long)ip->i_ino, ip, current->pid,
				current->comm, is_meta,
				atomic_read(&inode->i_count), inode->i_nlink,
				inode->i_mode,
				inode->i_sb_list.next, inode->i_sb_list.prev);
	}
	/* make the inode look hashed for the writeback code */
	inode_fake_hash(inode);

	i_size_write(inode, ip->i_disk_size);
	xfs_diflags_to_iflags(ip, true);

	/*
	 * Mark our metadata files as private so that LSMs and the ACL code
	 * don't try to add their own metadata or reason about these files,
	 * and users cannot ever obtain file handles to them.
	 */
	if (is_meta) {
		inode->i_flags |= S_PRIVATE;
		inode->i_opflags &= ~IOP_XATTR;
	}

	if (S_ISDIR(inode->i_mode)) {
		/*
		 * We set the i_rwsem class here to avoid potential races with
		 * lockdep_annotate_inode_mutex_key() reinitialising the lock
		 * after a filehandle lookup has already found the inode in
		 * cache before it has been unlocked via unlock_new_inode().
		 */
		lockdep_set_class(&inode->i_rwsem,
				  &inode->i_sb->s_type->i_mutex_dir_key);
		lockdep_set_class(&ip->i_lock, &xfs_dir_ilock_class);
	} else {
		lockdep_set_class(&ip->i_lock, &xfs_nondir_ilock_class);
	}

	/*
	 * Ensure all page cache allocations are done from GFP_NOFS context to
	 * prevent direct reclaim recursion back into the filesystem and blowing
	 * stacks or deadlocking.
	 */
	gfp_mask = mapping_gfp_mask(inode->i_mapping);
	mapping_set_gfp_mask(inode->i_mapping, (gfp_mask & ~(__GFP_FS)));

	/*
	 * For real-time inodes update the stable write flags to that of the RT
	 * device instead of the data device.
	 */
	if (S_ISREG(inode->i_mode) && XFS_IS_REALTIME_INODE(ip))
		xfs_update_stable_writes(ip);

	/*
	 * If there is no attribute fork no ACL can exist on this inode,
	 * and it can't have any file capabilities attached to it either.
	 */
	if (!xfs_inode_has_attr_fork(ip)) {
		inode_has_no_xattr(inode);
		cache_no_acl(inode);
	}
}

void
xfs_setup_iops(
	struct xfs_inode	*ip)
{
	struct inode		*inode = &ip->i_vnode;

	switch (inode->i_mode & S_IFMT) {
	case S_IFREG:
		inode->i_op = &xfs_inode_operations;
		inode->i_fop = &xfs_file_operations;
		if (IS_DAX(inode))
			inode->i_mapping->a_ops = &xfs_dax_aops;
		else
			inode->i_mapping->a_ops = &xfs_address_space_operations;
		break;
	case S_IFDIR:
		if (xfs_has_asciici(XFS_M(inode->i_sb)))
			inode->i_op = &xfs_dir_ci_inode_operations;
		else
			inode->i_op = &xfs_dir_inode_operations;
		inode->i_fop = &xfs_dir_file_operations;
		break;
	case S_IFLNK:
		inode->i_op = &xfs_symlink_inode_operations;
		break;
	default:
		inode->i_op = &xfs_inode_operations;
		init_special_inode(inode, inode->i_mode, inode->i_rdev);
		break;
	}
}
