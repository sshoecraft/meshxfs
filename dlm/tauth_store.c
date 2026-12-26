// SPDX-License-Identifier: GPL-2.0
/*
 * MXFS TCP durable-authority ledger — shadow-page store (see tauth_store.h).
 */
#include "tauth_store.h"

#ifdef __KERNEL__
#include <linux/errno.h>
#include <linux/string.h>
#include <linux/moduleparam.h>
#else
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#endif

/*
 * How many of a whole-region scan's reads (mxfs_tauth_store_scan) are in
 * flight at once.  Each read is one synchronous READ(16) FUA of up to 512
 * KiB, and the fence-time manifest scan issues ~166 of them for a 10571-page
 * region, so done one at a time its wall is 166 x the device's command
 * latency: 0.43 s on an idle drive and 7.3 s and 22.4 s on a contended one
 * (lapq_spt2 lap 1; 4/net/mesh/mpath path_fenced_return 2026-11-09T02:13Z),
 * all of it before the fence is sealed and on the survivors' path to
 * recovery.  The pages read, the copy selection and the order of the
 * callbacks are the same whatever the value.
 */
static int mxfs_tauth_scan_inflight = 8;
#ifdef __KERNEL__
module_param_named(tauth_scan_inflight, mxfs_tauth_scan_inflight, int, 0644);
MODULE_PARM_DESC(tauth_scan_inflight,
		 "reads a whole ledger-region scan keeps in flight at once, both "
		 "copies of each run (8, default); 1 reads one copy of one run at a "
		 "time, as before (same-build control)");
#endif

/*
 * TEST ONLY.  Every ledger store commit (one page, mxfs_tauth_page_write, or a
 * batch's barriers, mxfs_tauth_page_write_barriers) sleeps this many ms before
 * its first device command: a stand-in for a shared store whose single
 * commands take seconds, armed at a chosen moment through sysfs.  Built for
 * D-2TCP-SURVIVOR-RX-THREAD-HELD-IN-GOODBYE-DRAIN-UNMOUNT-OVER-30S, whose
 * unmounts ran past 30 s while single COMPARE AND WRITE commands on clyde's
 * contended sda took 5.6-6.7 s.  The sleep holds no lock the store takes, so
 * concurrent commits overlap as concurrent slow commands would.  0 = none.
 */
static int mxfs_dbg_tauth_store_delay_ms;
#ifdef __KERNEL__
module_param_named(dbg_tauth_store_delay_ms, mxfs_dbg_tauth_store_delay_ms, int, 0644);
MODULE_PARM_DESC(dbg_tauth_store_delay_ms,
		 "TEST ONLY: every ledger store commit sleeps this many ms before its "
		 "first device command, to stand in for a slow shared store (0, default = none)");
#endif

/*
 * On a page_swap_only store (a device whose block is larger than the ticket's
 * sector, tauth_store.h): 1 = a batched commit commits each page as the single
 * commit does, in one whole-page swap (the default); 0 = it keeps the ticket
 * protocol, which refuses every page there (the same-build control; with
 * tauth_page_ticket_refuse on, below, that route is refused before its first
 * swap, so the control as it was measured needs both at 0).  No effect
 * on a 512-byte device.  Read at each batched commit.  Measured on
 * 4/net/mesh/direct4k crash_audit, one build (lapq_ca4k1): 0 refused the
 * recovery completion's ledger purge 3,407-3,820 times and never published; 1
 * published in 3 of 3 with every acknowledged file read back.
 */
int mxfs_tauth_page_swap_batch = 1;
#ifdef __KERNEL__
module_param_named(tauth_page_swap_batch, mxfs_tauth_page_swap_batch, int, 0644);
MODULE_PARM_DESC(tauth_page_swap_batch,
		 "on a device of blocks larger than 512 bytes, commit a batched ledger "
		 "commit's pages one whole-page swap each: 1=on (default), 0=ticket "
		 "protocol (the control, which refuses every page there)");
#endif

/*
 * (D-TAUTH-4K-TICKET-FALLBACK-LEAVES-A-LIVE-TICKET-ON-A-ZERO-TAIL-SPARE)
 * On a page_swap_only store the ticket protocol cannot commit a page, and
 * trying leaves damage.  Its ticket swap compares and writes the spare's whole
 * block as [512 bytes][zero tail] (the PAL's record rule), so on a spare whose
 * bytes 512..4095 are zero -- a copy never written since mkfs, or an image that
 * used only its first three entries -- the ticket LANDS, and the body write of
 * sectors 1..7 that follows is part of a block, which the PAL refuses.  The
 * commit fails with this incarnation's ticket on the spare, and a valid ticket
 * of an incarnation that is not fenced answers every other node's commit of
 * that page -EBUSY (tauth_write_prepare): nothing reads the ticket's stamp and
 * nothing expires it.  It goes only when that incarnation is judged fenced
 * (fenced_cb, a takeover) or itself commits the page again in one swap, whose
 * compare is the spare as read, ticket and all; a retry through the ticket
 * protocol only swaps a new ticket over the old one and is refused again.
 *
 * A single commit reaches the ticket protocol there whenever the one-swap page
 * commit is not taken: caw_span off, a target whose Block Limits page could
 * not be read or whose whole-page command was refused, span_commit cleared.  A
 * batched one reaches it whenever tauth_page_swap_batch is off.
 *
 * 1 = on such a store a commit that would start the ticket protocol answers
 * -EOPNOTSUPP instead, with no swap and no write issued (the default).  0 = the
 * ticket protocol runs there as before (the same-build control).  No effect on
 * a 512-byte device.  Read at each commit.
 */
int mxfs_tauth_page_ticket_refuse = 1;
static mxfs_atomic32_t mxfs_tauth_page_ticket_refused_n;
static mxfs_atomic32_t mxfs_tauth_page_ticket_entered_n;
#ifdef __KERNEL__
module_param_named(tauth_page_ticket_refuse, mxfs_tauth_page_ticket_refuse, int, 0644);
MODULE_PARM_DESC(tauth_page_ticket_refuse,
		 "on a device of blocks larger than 512 bytes, a ledger commit that "
		 "would start the ticket protocol answers -EOPNOTSUPP with nothing "
		 "written: 1=on (default), 0=the ticket protocol runs (the control, "
		 "which can leave a live ticket on the page's spare copy)");
module_param_named(tauth_page_ticket_refused_n, mxfs_tauth_page_ticket_refused_n.val.counter,
		   int, 0444);
MODULE_PARM_DESC(tauth_page_ticket_refused_n,
		 "read-only: ledger commits refused before the ticket protocol on a "
		 "device of blocks larger than 512 bytes (tauth_page_ticket_refuse=1)");
module_param_named(tauth_page_ticket_entered_n, mxfs_tauth_page_ticket_entered_n.val.counter,
		   int, 0444);
MODULE_PARM_DESC(tauth_page_ticket_entered_n,
		 "read-only: ledger commits that started the ticket protocol on a "
		 "device of blocks larger than 512 bytes (tauth_page_ticket_refuse=0)");
#endif

/*
 * (D-TAUTH-COMMIT-PROCEEDS-PAST-AN-UNREADABLE-COPY-AND-TARGETS-IT)
 * A commit's base is the higher valid image of its page's two copies.  When
 * the read of one copy FAILS, that copy's content is not known: it may hold a
 * transition newer than the copy that did read.  The commit used to go on
 * whenever the other copy validated: it took the readable copy as the truth,
 * so a caller whose image was derived from that older transition passed the
 * base check; it chose the unread copy as its spare; and it handed the failed
 * read's buffer to the swap as the compare value.  A read that fails after its
 * data arrived (a READ whose data-in completed and whose status was lost with
 * the session) leaves the copy's real bytes in that buffer, so the swap
 * matches and a newer committed transition is overwritten by one derived from
 * the older image: a lost ledger update, a grant or a release another node had
 * made durable.
 *
 * 1 = a commit whose base read of either copy failed answers -EIO with nothing
 * issued (the default).  That is already the answer when no copy can serve as
 * a base: the ledger reconciles the page from the platter and reports the
 * transition not committed, and its caller retries a bounded number of times
 * before it stops granting.  0 = the commit goes on when the other copy
 * validates, as before (the same-build control).  Read at each commit.
 */
int mxfs_tauth_unreadable_copy_refuse = 1;
static mxfs_atomic32_t mxfs_tauth_unreadable_copy_refused_n;
static mxfs_atomic32_t mxfs_tauth_unreadable_copy_passed_n;
#ifdef __KERNEL__
module_param_named(tauth_unreadable_copy_refuse, mxfs_tauth_unreadable_copy_refuse, int, 0644);
MODULE_PARM_DESC(tauth_unreadable_copy_refuse,
		 "a ledger commit whose base read of either copy of its page failed "
		 "answers -EIO with nothing written: 1=on (default), 0=it goes on when "
		 "the other copy validates (the control, which can overwrite a newer "
		 "transition on the copy it could not read)");
module_param_named(tauth_unreadable_copy_refused_n,
		   mxfs_tauth_unreadable_copy_refused_n.val.counter, int, 0444);
MODULE_PARM_DESC(tauth_unreadable_copy_refused_n,
		 "read-only: ledger commits refused because one copy's base read "
		 "failed while the other validated (tauth_unreadable_copy_refuse=1)");
module_param_named(tauth_unreadable_copy_passed_n,
		   mxfs_tauth_unreadable_copy_passed_n.val.counter, int, 0444);
MODULE_PARM_DESC(tauth_unreadable_copy_passed_n,
		 "read-only: ledger commits that went on past one copy's failed base "
		 "read (tauth_unreadable_copy_refuse=0)");
#endif

/*
 * May this commit go on into the ticket protocol?  false: the store's block is
 * larger than the ticket's sector and the refusal is on; the caller answers
 * -EOPNOTSUPP and issues nothing.  `via` names the way the commit got here.
 */
static bool tauth_ticket_allowed(struct mxfs_tauth_store *s, uint32_t page_id,
				 const char *via)
{
	int n;

	if (!s->page_swap_only)
		return true;
	if (!mxfs_pal_flag_get(&mxfs_tauth_page_ticket_refuse)) {
		n = mxfs_atomic32_inc(&mxfs_tauth_page_ticket_entered_n);
		if (n <= 10)
			mxfs_pal_log(MXFS_LOG_WARN,
				     "tauth: P-TAUTH-TICKET-ENTERED page=%u via=%s span_commit=%d n=%d "
				     "-- tauth_page_ticket_refuse=0 (the control): the ticket "
				     "protocol on a block larger than its sector",
				     page_id, via, s->span_commit ? 1 : 0, n);
		return true;
	}
	n = mxfs_atomic32_inc(&mxfs_tauth_page_ticket_refused_n);
	if (n <= 40 || (n % 1000) == 0)
		mxfs_pal_log(MXFS_LOG_WARN,
			     "tauth: P-TAUTH-TICKET-REFUSED page=%u via=%s span_commit=%d n=%d "
			     "-- the ticket protocol cannot run on a block larger than its "
			     "sector; nothing issued, the commit answers -EOPNOTSUPP",
			     page_id, via, s->span_commit ? 1 : 0, n);
	return false;
}

static void tauth_dbg_store_delay(void)
{
	int d = *(volatile int *)&mxfs_dbg_tauth_store_delay_ms;

	if (d > 0)
		mxfs_pal_sleep_ms((uint32_t)d);
}

static uint32_t tauth_crc(uint32_t seed, const void *data, size_t len)
{
	return mxfs_pal_crc32c(seed, data, len);
}

static int tauth_read_block(struct mxfs_tauth_store *s, uint64_t off, void *buf)
{
	s->reads++;
	return mxfs_pal_bdev_read_prio(s->dev, s->base + off, buf,
				       MXFS_TAUTH_PAGE_BYTES);
}

/*
 * (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR)
 * A transition's first step reads the page's two copies one after the other:
 * two synchronous READ(16) FUA commands back to back.  On a drive whose
 * commands take 100-300 ms (clyde's sda under a host write storm) that step
 * was 277-312 ms of a 746-852 ms transition, and a shared-directory file
 * operation makes about nine transitions (lapq_nxm1, lapq_pol1).  1 = copy 1 is
 * read by a deferred call (mxfs_pal_defer) while this thread reads copy 0, so
 * both commands are in flight together; the bytes read, the copy selection and
 * every check after it are unchanged.  If the deferred call cannot be queued
 * the reads are made one after the other, as with 0.  0 = one after the other,
 * as before (the same-build control).
 */
static int mxfs_tauth_base_read_pair;
static mxfs_atomic32_t mxfs_tauth_base_read_pair_n;
#ifdef __KERNEL__
module_param_named(tauth_base_read_pair, mxfs_tauth_base_read_pair, int, 0644);
MODULE_PARM_DESC(tauth_base_read_pair,
		 "a ledger transition reads its page's two copies concurrently: 1=on, "
		 "0=one after the other (default, the same-build control)");
module_param_named(tauth_base_read_pair_n, mxfs_tauth_base_read_pair_n.val.counter, int, 0444);
MODULE_PARM_DESC(tauth_base_read_pair_n,
		 "read-only: ledger transitions whose two base reads were in flight together");
#endif

/* the deferred half of a paired read; freed by whichever side drops it last
 * (the waiter must not free a mutex the signaller may still be unlocking) */
struct tauth_pair_read {
	struct mxfs_tauth_store	*s;
	uint64_t		off;
	void			*buf;
	int			rc;
	int			done;
	mxfs_atomic32_t		refs;
	mxfs_mutex_t		*m;
	mxfs_cond_t		*c;
};

static void tauth_pair_read_put(struct tauth_pair_read *pr)
{
	if (mxfs_atomic32_dec(&pr->refs) != 0)
		return;
	mxfs_pal_cond_destroy(pr->c);
	mxfs_pal_mutex_destroy(pr->m);
	mxfs_pal_free(pr);
}

static void tauth_pair_read_fn(void *arg)
{
	struct tauth_pair_read *pr = arg;
	int rc = mxfs_pal_bdev_read_prio(pr->s->dev, pr->s->base + pr->off, pr->buf,
					 MXFS_TAUTH_PAGE_BYTES);

	mxfs_pal_mutex_lock(pr->m);
	pr->rc = rc;
	pr->done = 1;
	mxfs_pal_cond_signal(pr->c);
	mxfs_pal_mutex_unlock(pr->m);
	tauth_pair_read_put(pr);
}

/* both copies of one page into b0 / b1, their results in *r0 / *r1 */
static void tauth_read_copies(struct mxfs_tauth_store *s, uint64_t off0, void *b0,
			      uint64_t off1, void *b1, int *r0, int *r1)
{
	struct tauth_pair_read *pr = NULL;

#ifndef __KERNEL__
	{
		/* the usermode tests' switch: MXFS_TAUTH_BASE_READ_PAIR=1 */
		static int env = -1;

		if (env < 0) {
			const char *v = getenv("MXFS_TAUTH_BASE_READ_PAIR");

			env = (v && v[0] == '1') ? 1 : 0;
			if (env)
				mxfs_tauth_base_read_pair = 1;
		}
	}
#endif
	if (*(volatile int *)&mxfs_tauth_base_read_pair) {
		pr = mxfs_pal_alloc(sizeof(*pr));
		if (pr) {
			memset(pr, 0, sizeof(*pr));
			pr->m = mxfs_pal_mutex_create();
			pr->c = mxfs_pal_cond_create();
			if (!pr->m || !pr->c) {
				if (pr->c)
					mxfs_pal_cond_destroy(pr->c);
				if (pr->m)
					mxfs_pal_mutex_destroy(pr->m);
				mxfs_pal_free(pr);
				pr = NULL;
			}
		}
	}
	if (pr) {
		pr->s = s;
		pr->off = off1;
		pr->buf = b1;
		mxfs_atomic32_set(&pr->refs, 2);
		if (mxfs_pal_defer(tauth_pair_read_fn, pr) == 0) {
			s->reads += 2;
			mxfs_atomic32_inc(&mxfs_tauth_base_read_pair_n);
			*r0 = mxfs_pal_bdev_read_prio(s->dev, s->base + off0, b0,
						      MXFS_TAUTH_PAGE_BYTES);
			mxfs_pal_mutex_lock(pr->m);
			while (!pr->done)
				mxfs_pal_cond_wait(pr->c, pr->m);
			*r1 = pr->rc;
			mxfs_pal_mutex_unlock(pr->m);
			tauth_pair_read_put(pr);
			return;
		}
		/* not queued: the deferred side never runs, so drop both refs */
		mxfs_atomic32_set(&pr->refs, 1);
		tauth_pair_read_put(pr);
	}
	*r0 = tauth_read_block(s, off0, b0);
	*r1 = tauth_read_block(s, off1, b1);
}

int mxfs_tauth_store_open(struct mxfs_tauth_store *s, mxfs_bdev_t *dev,
			  uint64_t base, uint64_t size,
			  const uint8_t fs_uuid[16],
			  uint32_t local_node, uint64_t local_inc)
{
	struct mxfs_tauth_region_hdr *rh;
	int rc = -EUCLEAN, c;
	int io_fail = 0;

	if (!s || !dev || !fs_uuid)
		return -EINVAL;
	memset(s, 0, sizeof(*s));
	if (!base || !size)
		return -ENODEV;
	if (size < MXFS_TAUTH_REGION_BYTES)
		return -EINVAL;
	s->dev = dev;
	s->base = base;
	s->size = size;
	s->npages = 0;      /* (D-0348 step 2): read from the region header */
	memcpy(s->fs_uuid, fs_uuid, 16);
	s->fs_gen = mxfs_tauth_fs_gen(fs_uuid);
	s->local_node = local_node;
	s->local_inc = local_inc;
	mxfs_pal_get_random_bytes(&s->nonce_state, sizeof(s->nonce_state));
	if (s->nonce_state == 0)
		s->nonce_state = 0x9E3779B97F4A7C15ULL ^ local_inc ^ local_node;

	rh = mxfs_pal_alloc(sizeof(*rh));
	if (!rh)
		return -ENOMEM;
	for (c = 0; c < (int)MXFS_TAUTH_HDR_COPIES; c++) {
		int r = tauth_read_block(s, mxfs_tauth_hdr_off(c), rh);

		if (r) {
			io_fail = 1;
			continue;
		}
		if (mxfs_tauth_region_valid(rh, s->fs_gen, tauth_crc) &&
		    memcmp(rh->fs_uuid, fs_uuid, 16) == 0) {
			/* the geometry the region was formatted with; the envelope
			 * super's tauth_size must cover it (never trust the header
			 * alone to address past the region) */
			if (MXFS_TAUTH_REGION_BYTES_FOR(rh->npages) > size) {
				mxfs_pal_log(MXFS_LOG_ERR,
					     "tauth: P-TAUTH-OPEN-FAIL base=%llu size=%llu "
					     "npages=%u needs %llu -- region header geometry "
					     "exceeds the envelope region",
					     (unsigned long long)base, (unsigned long long)size,
					     rh->npages,
					     (unsigned long long)MXFS_TAUTH_REGION_BYTES_FOR(rh->npages));
				rc = -EINVAL;
				break;
			}
			s->npages = rh->npages;
			s->hash_seed = rh->hash_seed;
			s->hash_version = rh->hash_version;
			/* which routing every grant of this mount follows; an
			 * A/B of the two versions reads its arm from here */
			mxfs_pal_log(MXFS_LOG_INFO,
				     "tauth: P-TAUTH-OPEN npages=%u hash_version=%u -- "
				     "ledger region opened",
				     rh->npages, (unsigned)rh->hash_version);
			rc = 0;
			break;
		}
	}
	mxfs_pal_free(rh);
	if (rc == -EUCLEAN && io_fail)
		rc = -EIO;
	if (rc == -EUCLEAN || rc == -EIO)
		mxfs_pal_log(MXFS_LOG_ERR,
			     "tauth: P-TAUTH-OPEN-FAIL base=%llu size=%llu rc=%d -- "
			     "no valid region header for this filesystem (v%u, "
			     "seeded geometry)",
			     (unsigned long long)base, (unsigned long long)size, rc,
			     MXFS_TAUTH_VERSION);
	return rc;
}

/*
 * Read both copies; return the winner in *pg.  seq_a / seq_b (optional)
 * carry each copy's valid seq (0 = not valid) so the writer can pick the
 * copy to overwrite without a second read.
 */
static int tauth_page_read_both(struct mxfs_tauth_store *s, uint32_t page_id,
				struct mxfs_tauth_page *pg,
				struct mxfs_tauth_page *scratch,
				uint64_t *seq_a, uint64_t *seq_b, int *copy_out)
{
	uint64_t sa = 0, sb = 0;
	int ra, rb;

	ra = tauth_read_block(s, mxfs_tauth_page_off(s->npages, page_id, 0), pg);
	if (ra == 0 && mxfs_tauth_page_valid(pg, page_id, s->fs_gen, tauth_crc))
		sa = pg->hdr.seq;
	rb = tauth_read_block(s, mxfs_tauth_page_off(s->npages, page_id, 1), scratch);
	if (rb == 0 && mxfs_tauth_page_valid(scratch, page_id, s->fs_gen, tauth_crc))
		sb = scratch->hdr.seq;

	if (seq_a)
		*seq_a = sa;
	if (seq_b)
		*seq_b = sb;
	if (!sa && !sb) {
		if (ra || rb)
			return -EIO;
		s->unknown++;
		return -EUCLEAN;
	}
	if ((sa || sb) && !(sa && sb))
		s->torn_seen++;     /* one copy is not a committed image */
	if (sa && sa == sb && memcmp(pg, scratch, sizeof(*pg)) != 0) {
		/* (step 4): two VALID images with the same seq and
		 * different content = two writers raced this page.  Neither is
		 * the truth; picking one would silently choose a grant.  The
		 * page is conflicted: UNKNOWN until an authority reconciles it
		 * (fail closed). */
		s->conflicts++;
		mxfs_pal_log(MXFS_LOG_ERR,
			     "tauth: P-TAUTH-CONFLICT page=%u seq=%llu writers=%u/%llu vs %u/%llu "
			     "-- two valid divergent images (concurrent writers); page UNKNOWN",
			     page_id, (unsigned long long)sa, pg->hdr.writer_node,
			     (unsigned long long)pg->hdr.writer_inc, scratch->hdr.writer_node,
			     (unsigned long long)scratch->hdr.writer_inc);
		return -EUCLEAN;
	}
	if (sb > sa) {
		memcpy(pg, scratch, sizeof(*pg));
		if (copy_out)
			*copy_out = 1;
	} else if (copy_out) {
		*copy_out = 0;
	}
	return 0;
}

int mxfs_tauth_page_read(struct mxfs_tauth_store *s, uint32_t page_id,
			 struct mxfs_tauth_page *pg, int *copy_out)
{
	struct mxfs_tauth_page *scratch;
	int rc;

	if (!s || !s->dev || !pg || page_id >= s->npages)
		return -EINVAL;
	scratch = mxfs_pal_alloc(sizeof(*scratch));
	if (!scratch)
		return -ENOMEM;
	rc = tauth_page_read_both(s, page_id, pg, scratch, NULL, NULL, copy_out);
	mxfs_pal_free(scratch);
	if (rc == -EUCLEAN)
		mxfs_pal_log(MXFS_LOG_ERR,
			     "tauth: P-TAUTH-PAGE-UNKNOWN page=%u -- no valid copy; "
			     "every resource on it is UNKNOWN (fail closed)", page_id);
	return rc;
}

static inline void ph_add(uint64_t *tot, uint64_t *mx, uint64_t t0)
{
	uint64_t dt = mxfs_pal_time_us() - t0;

	*tot += dt;
	if (dt > *mx)
		*mx = dt;
}

static void tauth_next_nonce(struct mxfs_tauth_store *s, uint32_t *out)
{
	/* xorshift64 seeded from the PAL RNG at open: unique per write without
	 * a /dev/urandom round trip per commit */
	s->nonce_state ^= s->nonce_state << 13;
	s->nonce_state ^= s->nonce_state >> 7;
	s->nonce_state ^= s->nonce_state << 17;
	*out = (uint32_t)(s->nonce_state ^ (s->nonce_state >> 32));
	if (*out == 0)
		*out = 1;
}

/*
 * (D-0347): the conditional commit.
 *
 *   1. read both copies raw; the unique highest VALID image is the truth
 *      and must match the caller's base token (pg->hdr.seq, write_nonce)
 *      exactly, else -ESTALE — a writer whose image is stale never lands.
 *   2. the spare copy's sector 0, exactly as read, is the CAW compare
 *      value; a live ticket there (another writer mid-commit) is -EBUSY
 *      unless that writer's incarnation is fenced (fenced_cb) or it is our
 *      own abandoned ticket (resume).
 *   3. CAW(spare sector 0 -> ticket): one winner per spare; miscompare =
 *      -ESTALE.  The ticket makes the copy an invalid image, so readers
 *      keep the committed copy.  Flushed before any body byte.
 *   4. body sectors 1..7 with FUA.
 *   5. CAW(ticket -> final sector 0) publishes atomically; a miscompare
 *      here means our ticket was taken over without fencing: -EIO (the
 *      caller poisons and reconciles; P-TAUTH-TICKET-STOLEN).
 *   6. flush; readback.  A later valid seq (or a ticket citing ours as
 *      base) on our copy is a SUPERSEDED commit, not a failure: the CAW
 *      publish was the durable event.
 */
/* One commit in flight — what steps 1-2 decide and the ticket built for it —
 * is a struct mxfs_tauth_wslot (tauth_store.h). */

static void tauth_pcache_drop(struct mxfs_tauth_store *s, uint32_t page_id);

/*
 * Steps 1-2: read both copies raw (into ca/cb), find the truth, require the
 * caller's base token, pick the spare, refuse a live ticket on it, and build
 * this commit's ticket in *ws.  0, or the commit's result.
 */
static int tauth_write_prepare(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
			       struct mxfs_tauth_page *ca, struct mxfs_tauth_page *cb,
			       struct mxfs_tauth_wslot *ws)
{
	const struct mxfs_tauth_page *spare;
	struct mxfs_tauth_ticket *tk = &ws->tk;
	uint64_t sa = 0, sb = 0, cur_seq, next, t0;
	uint32_t cur_nonce = 0, page_id = pg->hdr.page_id;
	unsigned target;
	int ra, rb;

	/* every commit that reads ends this page's base-cache entry: only an
	 * exact entry transition refills it (tauth_page_write_impl) */
	tauth_pcache_drop(s, page_id);

	/* 1. raw copies + the truth */
	t0 = mxfs_pal_time_us();
	tauth_read_copies(s, mxfs_tauth_page_off(s->npages, page_id, 0), ca,
			  mxfs_tauth_page_off(s->npages, page_id, 1), cb, &ra, &rb);
	if (s->base_read_fail_once_rc) {
		/* TEST knob (tauth_store.h): the read was made, its answer is an
		 * error, and the buffer keeps the copy's real bytes */
		if (s->base_read_fail_copy)
			rb = s->base_read_fail_once_rc;
		else
			ra = s->base_read_fail_once_rc;
		s->base_read_fail_once_rc = 0;
	}
	if (ra == 0 && mxfs_tauth_page_valid(ca, page_id, s->fs_gen, tauth_crc))
		sa = ca->hdr.seq;
	if (rb == 0 && mxfs_tauth_page_valid(cb, page_id, s->fs_gen, tauth_crc))
		sb = cb->hdr.seq;
	ph_add(&s->ph_read_us, &s->ph_read_max_us, t0);
	if ((ra && !sb) || (rb && !sa))
		return -EIO;    /* an unreadable copy that might hold the truth: no safe base */
	if (ra || rb) {
		/* one copy unread, the other valid: the unread one may hold a
		 * NEWER transition, and its buffer is not a compare value (the
		 * comment above mxfs_tauth_unreadable_copy_refuse) */
		int refuse = mxfs_pal_flag_get(&mxfs_tauth_unreadable_copy_refuse);
		int n = mxfs_atomic32_inc(refuse ? &mxfs_tauth_unreadable_copy_refused_n :
					  &mxfs_tauth_unreadable_copy_passed_n);

		if (n <= 40 || (n % 1000) == 0)
			mxfs_pal_log(MXFS_LOG_WARN,
				     "tauth: P-TAUTH-UNREADABLE-COPY page=%u copy=%u read_rc=%d "
				     "other_seq=%llu base=%llu n=%d -- %s",
				     page_id, ra ? 0u : 1u, ra ? ra : rb,
				     (unsigned long long)(ra ? sb : sa),
				     (unsigned long long)pg->hdr.seq, n,
				     refuse ? "the unread copy may hold a newer transition; "
					      "nothing issued, the commit answers -EIO"
					    : "tauth_unreadable_copy_refuse=0 (the control): the "
					      "commit goes on with the unread copy as its spare");
		if (refuse)
			return -EIO;
	}
	if (!sa && !sb) {
		/* no valid copy: the repair path — the CALLER decided the content
		 * (e.g. every entry UNKNOWN); the store never invents FREE.  Only
		 * an image derived from "nothing" (base 0/0) may repair. */
		s->repairs++;
		cur_seq = 0;
	} else if (sa && sb && sa == sb && memcmp(ca, cb, sizeof(*ca)) != 0) {
		/* pre-ticket era conflict: two writers raced the same seq.  The
		 * page is UNKNOWN; only a repair image (base 0/0) may overwrite. */
		s->conflicts++;
		cur_seq = 0;
	} else {
		cur_seq = sa > sb ? sa : sb;
		cur_nonce = (sa > sb ? ca : cb)->hdr.write_nonce;
	}
	if (pg->hdr.seq != cur_seq || (cur_seq && pg->hdr.write_nonce != cur_nonce)) {
		s->stale_bases++;
		mxfs_pal_log(MXFS_LOG_WARN,
			     "tauth: P-TAUTH-STALE-BASE page=%u base=%llu/%#x platter=%llu/%#x "
			     "-- the image was derived from a superseded commit; refused",
			     page_id, (unsigned long long)pg->hdr.seq, pg->hdr.write_nonce,
			     (unsigned long long)cur_seq, cur_nonce);
		return -ESTALE;
	}
	next = cur_seq + 1;
	if (next == 0 || next == ~0ULL)
		return -EOVERFLOW;
	/* write the copy that does NOT hold the truth */
	target = (sa > sb) ? 1 : 0;
	if (sa == sb && sa != 0)
		target = 1;     /* identical committed images: B is the spare */
	spare = target ? cb : ca;
	ws->target = target;
	ws->next = next;
	ws->off = s->base + mxfs_tauth_page_off(s->npages, page_id, target);

	/* 2. a live ticket on the spare? */
	{
		const struct mxfs_tauth_ticket *lt = (const struct mxfs_tauth_ticket *)spare;

		if (mxfs_tauth_ticket_valid(lt, page_id, s->fs_gen, tauth_crc)) {
			if (lt->writer_node == s->local_node && lt->writer_inc == s->local_inc) {
				s->ticket_resumes++;
			} else if (s->fenced_cb &&
				   s->fenced_cb(s->fenced_data, lt->writer_node, lt->writer_inc)) {
				s->ticket_takeovers++;
				mxfs_pal_log(MXFS_LOG_WARN,
					     "tauth: P-TAUTH-TICKET-TAKEOVER page=%u copy=%u writer=%u/%llu "
					     "seq=%llu -- abandoned by a fenced incarnation",
					     page_id, target, lt->writer_node,
					     (unsigned long long)lt->writer_inc,
					     (unsigned long long)lt->proposed_seq);
			} else {
				/* the refusal was counted and never said: which
				 * incarnation's ticket holds which page is what a
				 * stalled page's reader needs (the first 40) */
				static int tbusy_n;

				s->ticket_busy++;
				if (tbusy_n++ < 40)
					mxfs_pal_log(MXFS_LOG_WARN,
						     "tauth: P-TAUTH-TICKET-BUSY page=%u copy=%u writer=%u/%llu "
						     "seq=%llu -- a ticket of an incarnation that is not fenced "
						     "holds the spare; the commit answers -EBUSY",
						     page_id, target, lt->writer_node,
						     (unsigned long long)lt->writer_inc,
						     (unsigned long long)lt->proposed_seq);
				return -EBUSY;
			}
		}
	}
	memcpy(ws->spare0, spare, MXFS_TAUTH_TICKET_BYTES);

	/* the ticket that acquires the spare (3.) */
	memset(tk, 0, sizeof(*tk));
	tk->magic = MXFS_TAUTH_TICKET_MAGIC;
	tk->version = MXFS_TAUTH_VERSION;
	tk->page_id = page_id;
	tk->fs_gen = s->fs_gen;
	tk->proposed_seq = next;
	tk->base_seq = cur_seq;
	tk->base_nonce = cur_nonce;
	tauth_next_nonce(s, &tk->ticket_nonce);
	tk->writer_node = s->local_node;
	tk->writer_inc = s->local_inc;
	tk->stamp_ms = mxfs_pal_time_ms();
	tk->crc32c = mxfs_tauth_ticket_crc(tk, tauth_crc);
	return 0;
}

/* 3. the ticket swap, through the store's test knob (ticket_fail_once_rc) */
static int tauth_ticket_swap(struct mxfs_tauth_store *s, const struct mxfs_tauth_wslot *ws)
{
	int knob = s->ticket_fail_once_rc;
	int rc = 0;

	if (!knob || s->ticket_fail_landed)
		rc = mxfs_pal_bdev_compare_and_write(s->dev, ws->off, ws->spare0, &ws->tk);
	if (knob) {
		s->ticket_fail_once_rc = 0;
		rc = knob;
	}
	return rc;
}

/* 3. what the ticket swap's outcome means for the commit */
static int tauth_ticket_result(struct mxfs_tauth_store *s, uint32_t page_id,
			       const struct mxfs_tauth_wslot *ws, int rc)
{
	if (rc == -EAGAIN) {
		s->stale_bases++;
		if (s->page_swap_only) {
			/* (D-4TCP4K-ROOT-PARKED-AFTER-CRASH-AUDIT-UMOUNT-HUNG-90S)
			 * on a block larger than the ticket's sector the swap
			 * compares the spare's whole block against its first 512
			 * bytes over a zero tail: a miscompare here is the
			 * protocol, not a racing writer, and was answered
			 * silently as -ESTALE on every retry */
			static int tmis_n;

			if (tmis_n++ < 40)
				mxfs_pal_log(MXFS_LOG_WARN,
					     "tauth: P-TAUTH-TICKET-MISCOMPARE page=%u copy=%u seq=%llu "
					     "page_swap_batch=%d -- a ticket swap on a block larger than "
					     "its sector; refused as -ESTALE",
					     page_id, ws->target, (unsigned long long)ws->next,
					     mxfs_tauth_page_swap_batch);
		}
		return -ESTALE;     /* another writer took the spare first */
	}
	if (rc) {
		if (rc == -EBADE)
			s->target_refused++;
		mxfs_pal_log(MXFS_LOG_ERR,
			     "tauth: P-TAUTH-TICKET-FAIL page=%u copy=%u seq=%llu rc=%d",
			     page_id, ws->target, (unsigned long long)ws->next, rc);
	}
	return rc;
}

/* 4. the image under the ticket: its header, stamped for this commit */
static void tauth_write_stamp(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
			      uint64_t next, uint64_t authority_epoch,
			      uint64_t config_epoch)
{
	pg->hdr.magic       = MXFS_TAUTH_PAGE_MAGIC;
	pg->hdr.version     = MXFS_TAUTH_VERSION;
	pg->hdr.nentries    = MXFS_TAUTH_ENTRIES_PER_PAGE;
	pg->hdr.fs_gen      = s->fs_gen;
	pg->hdr.seq         = next;
	pg->hdr.authority_epoch = authority_epoch;
	pg->hdr.config_epoch = config_epoch;
	pg->hdr.writer_node = s->local_node;
	pg->hdr.writer_inc  = s->local_inc;
	pg->hdr.stamp_ms    = mxfs_pal_time_ms();
	tauth_next_nonce(s, &pg->hdr.write_nonce);
	memcpy(pg->hdr.fs_uuid, s->fs_uuid, 16);
	pg->hdr.crc32c      = mxfs_tauth_page_crc(pg, tauth_crc);
}

static int tauth_body_result(struct mxfs_tauth_store *s, uint32_t page_id,
			     const struct mxfs_tauth_wslot *ws, int rc)
{
	if (rc == -EBADE)
		s->target_refused++;
	mxfs_pal_log(MXFS_LOG_ERR,
		     "tauth: P-TAUTH-WRITE-FAIL page=%u copy=%u seq=%llu rc=%d",
		     page_id, ws->target, (unsigned long long)ws->next, rc);
	return rc;
}

/* 5. what the publish swap's outcome means for the commit */
static int tauth_publish_result(struct mxfs_tauth_store *s, uint32_t page_id,
				const struct mxfs_tauth_wslot *ws, int rc)
{
	if (rc == -EAGAIN) {
		s->stolen++;
		mxfs_pal_log(MXFS_LOG_ERR,
			     "tauth: P-TAUTH-TICKET-STOLEN page=%u copy=%u seq=%llu -- our commit "
			     "ticket was taken over while we were live (fencing fault); NOT durable",
			     page_id, ws->target, (unsigned long long)ws->next);
		return -EIO;
	}
	if (rc) {
		if (rc == -EBADE)
			s->target_refused++;
		mxfs_pal_log(MXFS_LOG_ERR,
			     "tauth: P-TAUTH-PUBLISH-FAIL page=%u copy=%u seq=%llu rc=%d -- uncertain",
			     page_id, ws->target, (unsigned long long)ws->next, rc);
		return -EIO;
	}
	return 0;
}

/* 6. read back the copy we published (into scratch): durable means
 * "validates from the platter", not "the write returned" */
static int tauth_write_verify_x(struct mxfs_tauth_store *s, const struct mxfs_tauth_page *pg,
				const struct mxfs_tauth_wslot *ws, struct mxfs_tauth_page *scratch,
				bool *exact);

static int tauth_write_verify(struct mxfs_tauth_store *s, const struct mxfs_tauth_page *pg,
			      const struct mxfs_tauth_wslot *ws, struct mxfs_tauth_page *scratch)
{
	return tauth_write_verify_x(s, pg, ws, scratch, NULL);
}

/* *exact (optional): the copy read back IS what we wrote, not a later commit's
 * ("superseded" also returns 0, but our image is no longer on the platter) */
static int tauth_write_verify_x(struct mxfs_tauth_store *s, const struct mxfs_tauth_page *pg,
				const struct mxfs_tauth_wslot *ws, struct mxfs_tauth_page *scratch,
				bool *exact)
{
	uint32_t page_id = pg->hdr.page_id;
	int rc;

	if (exact)
		*exact = false;
	rc = tauth_read_block(s, mxfs_tauth_page_off(s->npages, page_id, ws->target), scratch);
	if (rc == 0 && mxfs_tauth_page_valid(scratch, page_id, s->fs_gen, tauth_crc) &&
	    scratch->hdr.seq == ws->next && memcmp(scratch, pg, sizeof(*pg)) == 0) {
		if (exact)
			*exact = true;
		return 0;
	}
	if (rc == 0) {
		const struct mxfs_tauth_ticket *lt = (const struct mxfs_tauth_ticket *)scratch;

		if ((mxfs_tauth_page_valid(scratch, page_id, s->fs_gen, tauth_crc) &&
		     scratch->hdr.seq > ws->next) ||
			(mxfs_tauth_ticket_valid(lt, page_id, s->fs_gen, tauth_crc) &&
			 lt->base_seq >= ws->next)) {
			/* a later commit already reused our copy: ours was published */
			s->superseded++;
			return 0;
		}
		rc = -EIO;
	}
	mxfs_pal_log(MXFS_LOG_ERR,
		     "tauth: P-TAUTH-VERIFY-FAIL page=%u copy=%u seq=%llu rc=%d "
		     "-- the published copy does not validate; transition NOT durable",
		     page_id, ws->target, (unsigned long long)ws->next, rc);
	return rc;
}

/*
 * (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR)
 * THE BASE CACHE.  Every transition reads both copies of its page before its
 * swap (steps 1-2).  Under a drive whose commands take 100-300 ms that is
 * 277-312 ms of a 746-852 ms transition, about nine transitions a shared-
 * directory file operation (lapq_nxm1, lapq_pol1; lapq_brp1 measured the
 * reads overlapped, tauth_base_read_pair, at 175-217 ms and too little).
 *
 * After an entry transition that read back EXACTLY what it wrote, this
 * incarnation knows both copies' bytes: the copy it wrote (its image) and the
 * other (the truth it based on, as it read it or as it cached it).  The next
 * entry transition of the page, if the caller's image derives from that very
 * commit (seq and nonce) under the same authority epoch, needs neither read:
 * the truth is known, the spare is the other copy, and the whole-page swap
 * compares the spare's cached bytes.  Any other writer's transition of the
 * page since then wrote the spare it found -- ours (our compare fails) or,
 * after its second transition, both copies (our compare fails) -- because
 * every writer targets the copy that does not hold the truth and stamps a
 * higher seq with a fresh nonce.  A miscompare (and a device that stopped
 * taking one-swap page commits) redoes the commit through the full read path
 * in the same call, where the stale-base check decides as before.
 *
 * What the cache never covers (the fresh-context review of this cut,
 * /mxfs/evidence/review_tauth_base_read_elision_20261120.txt, answered on the
 * record): an entry is filled only from an exact readback (never a
 * "superseded" one), only when the other copy is a valid page whose seq is the
 * written seq less one (never after a repair or a conflict, whose new copy is
 * not the truth), and only by mxfs_tauth_page_write_entry (the ledger's
 * lpage_commit_locked: entry transitions, the recovery purge's included); every
 * commit that reads (tauth_write_prepare: prepare, activate, takeover, batches,
 * the ticket protocol, any other caller) drops the page's entry first, as does
 * any failure; the ticket path and torn-write tests never use it.  A device that
 * silently reverts a copy we read back is detected only by a read, so every
 * tauth_base_cache_refresh-th cached transition of a page takes the full path.
 *
 * 1 = on (default since lapq_dfc1, with preacq_hold_ms=6000 and
 * dialloc_unanswered_retries=4: see xfs/xfs_mxfs_ag_unlock.c).  0 = every
 * transition reads, as before (the same-build control).
 */
static int mxfs_tauth_base_cache = 1;
static int mxfs_tauth_base_cache_refresh = 16;
static int mxfs_tauth_base_cache_pages = 1024;
static mxfs_atomic32_t mxfs_tauth_base_cache_hits_n;
static mxfs_atomic32_t mxfs_tauth_base_cache_redo_n;
static mxfs_atomic32_t mxfs_tauth_base_cache_refresh_n;
#ifdef __KERNEL__
module_param_named(tauth_base_cache, mxfs_tauth_base_cache, int, 0644);
MODULE_PARM_DESC(tauth_base_cache,
		 "an entry transition after this incarnation's own exactly-read-back one skips "
		 "its base reads and compares the cached spare: 1=on (default), 0=always read "
		 "(the same-build control)");
module_param_named(tauth_base_cache_refresh, mxfs_tauth_base_cache_refresh, int, 0644);
MODULE_PARM_DESC(tauth_base_cache_refresh,
		 "with tauth_base_cache, every Nth cached transition of a page reads the "
		 "platter anyway (16, default; a revert by the device is seen only by a read)");
module_param_named(tauth_base_cache_pages, mxfs_tauth_base_cache_pages, int, 0644);
MODULE_PARM_DESC(tauth_base_cache_pages,
		 "most pages cached at once, 8 KiB each (1024, default: 8 MiB)");
module_param_named(tauth_base_cache_hits_n, mxfs_tauth_base_cache_hits_n.val.counter, int, 0444);
MODULE_PARM_DESC(tauth_base_cache_hits_n, "read-only: entry transitions made without base reads");
module_param_named(tauth_base_cache_redo_n, mxfs_tauth_base_cache_redo_n.val.counter, int, 0444);
MODULE_PARM_DESC(tauth_base_cache_redo_n,
		 "read-only: cached transitions whose swap miscompared (or found no one-swap "
		 "commit) and were redone through the full read path");
module_param_named(tauth_base_cache_refresh_n, mxfs_tauth_base_cache_refresh_n.val.counter, int, 0444);
MODULE_PARM_DESC(tauth_base_cache_refresh_n,
		 "read-only: transitions that read the platter for tauth_base_cache_refresh");
#endif

/* the switch; in the usermode ledger tests MXFS_TAUTH_BASE_CACHE=1 turns it on
 * (there is no module parameter there), so the whole tests/tauth suite can run
 * with the cache serving every entry transition */
static int tauth_base_cache_on(void)
{
#ifndef __KERNEL__
	static int env = -1;

	if (env < 0) {
		const char *v = getenv("MXFS_TAUTH_BASE_CACHE");

		env = (v && v[0] == '1') ? 1 : 0;
		if (env)
			mxfs_tauth_base_cache = 1;
	}
#endif
	return *(volatile int *)&mxfs_tauth_base_cache;
}

struct tauth_pcache {
	uint64_t		seq;		/* the truth's: our own last transition */
	uint64_t		auth_epoch;	/* the authority epoch it was written under */
	uint32_t		nonce;
	uint32_t		uses;		/* cached transitions since the last read */
	uint8_t			truth;		/* which copy holds it */
	struct mxfs_tauth_page	copy[2];	/* both copies' bytes as they stand */
};

void mxfs_tauth_store_cache_stats(struct mxfs_tauth_store *s, const char *why,
				  uint32_t node)
{
	if (!s)
		return;
	mxfs_pal_log(MXFS_LOG_DEBUG,
		     "tauth: P-TAUTH-CACHE-STATS why=%s node=%u on=%d hits=%d redo=%d "
		     "refresh=%d pages=%d pair_reads=%d -- entry transitions made without "
		     "base reads (module-wide counters) and the pages cached now",
		     why, node, *(volatile int *)&mxfs_tauth_base_cache,
		     mxfs_atomic32_get(&mxfs_tauth_base_cache_hits_n),
		     mxfs_atomic32_get(&mxfs_tauth_base_cache_redo_n),
		     mxfs_atomic32_get(&mxfs_tauth_base_cache_refresh_n),
		     mxfs_atomic32_get(&s->pcache_n),
		     mxfs_atomic32_get(&mxfs_tauth_base_read_pair_n));
}

void mxfs_tauth_store_release(struct mxfs_tauth_store *s)
{
	uint32_t p;

	if (!s || !s->pcache)
		return;
	for (p = 0; p < s->npages; p++)
		if (s->pcache[p])
			mxfs_pal_free(s->pcache[p]);
	mxfs_pal_free(s->pcache);
	s->pcache = NULL;
	mxfs_atomic32_set(&s->pcache_n, 0);
}

/* caller holds the page's lock */
static void tauth_pcache_drop(struct mxfs_tauth_store *s, uint32_t page_id)
{
	if (!s->pcache || page_id >= s->npages || !s->pcache[page_id])
		return;
	mxfs_pal_free(s->pcache[page_id]);
	s->pcache[page_id] = NULL;
	mxfs_atomic32_dec(&s->pcache_n);
}

/* caller holds the page's lock: the entry the next transition of *pg may use,
 * or NULL (and a refresh-due entry dropped) */
static struct tauth_pcache *tauth_pcache_usable(struct mxfs_tauth_store *s,
						const struct mxfs_tauth_page *pg,
						uint32_t page_id, uint64_t authority_epoch)
{
	struct tauth_pcache *e;

	if (!tauth_base_cache_on() || !s->pcache || !s->pcache[page_id])
		return NULL;
	e = s->pcache[page_id];
	if (!s->span_commit || !mxfs_pal_bdev_span_swap_ok(s->dev, MXFS_TAUTH_PAGE_BYTES) ||
	    e->auth_epoch != authority_epoch || pg->hdr.seq != e->seq ||
	    pg->hdr.write_nonce != e->nonce || e->seq + 1 == ~0ULL)
		return NULL;
	if ((int)e->uses >= *(volatile int *)&mxfs_tauth_base_cache_refresh) {
		mxfs_atomic32_inc(&mxfs_tauth_base_cache_refresh_n);
		return NULL;
	}
	return e;
}

/* caller holds the page's lock: copy `written` (just read back exactly) went to
 * `target` as seq `seq`; `other` is the other copy's bytes as they stand */
static void tauth_pcache_fill(struct mxfs_tauth_store *s, uint32_t page_id,
			      const struct mxfs_tauth_page *written,
			      const struct mxfs_tauth_page *other, unsigned target,
			      uint64_t seq, uint64_t authority_epoch, uint32_t uses)
{
	struct tauth_pcache *e;

	if (!tauth_base_cache_on() || !s->pcache)
		return;
	if (!mxfs_tauth_page_valid(other, page_id, s->fs_gen, tauth_crc) ||
	    other->hdr.seq + 1 != seq) {
		tauth_pcache_drop(s, page_id);
		return;
	}
	e = s->pcache[page_id];
	if (!e) {
		if (mxfs_atomic32_get(&s->pcache_n) >=
		    *(volatile int *)&mxfs_tauth_base_cache_pages)
			return;
		e = mxfs_pal_alloc(sizeof(*e));
		if (!e)
			return;
		s->pcache[page_id] = e;
		mxfs_atomic32_inc(&s->pcache_n);
	}
	memcpy(&e->copy[target], written, sizeof(*written));
	memcpy(&e->copy[target ? 0 : 1], other, sizeof(*other));
	e->truth = (uint8_t)target;
	e->seq = seq;
	e->nonce = written->hdr.write_nonce;
	e->auth_epoch = authority_epoch;
	e->uses = uses;
}

static int tauth_page_write_impl(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
				 uint64_t authority_epoch, uint64_t config_epoch,
				 uint32_t torn_after_bytes, bool entry);

int mxfs_tauth_page_write(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
			  uint64_t authority_epoch, uint64_t config_epoch,
			  uint32_t torn_after_bytes)
{
	return tauth_page_write_impl(s, pg, authority_epoch, config_epoch,
				     torn_after_bytes, false);
}

int mxfs_tauth_page_write_entry(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
				uint64_t authority_epoch, uint64_t config_epoch)
{
	return tauth_page_write_impl(s, pg, authority_epoch, config_epoch, 0, true);
}

static int tauth_page_write_impl(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
				 uint64_t authority_epoch, uint64_t config_epoch,
				 uint32_t torn_after_bytes, bool entry)
{
	struct mxfs_tauth_page *ca, *cb, *other = NULL;
	struct mxfs_tauth_wslot *ws;
	struct mxfs_tauth_page_hdr hsave;
	struct tauth_pcache *e = NULL;
	uint32_t page_id, uses = 0;
	bool cached = false, exact = false, filled = false, span_tried = false;
	uint64_t t0;
	int rc;

	if (!s || !s->dev || !pg)
		return -EINVAL;
	page_id = pg->hdr.page_id;
	if (page_id >= s->npages)
		return -EINVAL;
	ca = mxfs_pal_alloc(sizeof(*ca));
	cb = mxfs_pal_alloc(sizeof(*cb));
	ws = mxfs_pal_alloc(sizeof(*ws));
	if (!ca || !cb || !ws) {
		rc = -ENOMEM;
		goto out;
	}
	if (entry && s->pcache) {
		other = mxfs_pal_alloc(sizeof(*other));
		if (!other)
			entry = false;
	} else {
		entry = false;
	}
	if (entry)
		e = tauth_pcache_usable(s, pg, page_id, authority_epoch);
	if (e) {
		/* 1-2 from the cache: the truth is our own last transition, the
		 * spare the other copy, its bytes the swap's compare */
		cached = true;
		uses = e->uses + 1;
		ws->target = e->truth ? 0 : 1;
		ws->next = e->seq + 1;
		ws->off = s->base + mxfs_tauth_page_off(s->npages, page_id, ws->target);
		memcpy(ws->target ? cb : ca, &e->copy[ws->target], sizeof(*ca));
		memcpy(other, &e->copy[e->truth], sizeof(*other));
		hsave = pg->hdr;
		mxfs_atomic32_inc(&mxfs_tauth_base_cache_hits_n);
	} else {
		/* 1-2.  (drops this page's cache entry) */
		rc = tauth_write_prepare(s, pg, ca, cb, ws);
		if (rc)
			goto out;
		if (entry)
			memcpy(other, ws->target ? ca : cb, sizeof(*other));
	}
swap:
	if (cached && (!s->span_commit || torn_after_bytes ||
		       !mxfs_pal_bdev_span_swap_ok(s->dev, MXFS_TAUTH_PAGE_BYTES))) {
		/* the ticket protocol needs what only the read path builds */
		cached = false;
		uses = 0;
		tauth_pcache_drop(s, page_id);
		rc = tauth_write_prepare(s, pg, ca, cb, ws);
		if (rc)
			goto out;
		memcpy(other, ws->target ? ca : cb, sizeof(*other));
	}
	tauth_dbg_store_delay();
	/* 3-5 as one swap where one swap can write the page (span_commit, and the
	 * device answers that it can now); a torn-write test commit keeps the
	 * ticket protocol it models */
	if (s->span_commit && !torn_after_bytes &&
	    mxfs_pal_bdev_span_swap_ok(s->dev, MXFS_TAUTH_PAGE_BYTES)) {
		s->writes++;
		/* the caller's header as given: restored when this attempt ends
		 * with nothing written and the commit is redone or refused */
		hsave = pg->hdr;
		tauth_write_stamp(s, pg, ws->next, authority_epoch, config_epoch);
		t0 = mxfs_pal_time_us();
		/* the spare copy exactly as step 1 read it (or as the cache holds
		 * it): a SCSI swap compares all of it, an emulated one its sector 0 */
		rc = mxfs_pal_bdev_compare_and_write_span(s->dev, ws->off,
							   ws->target ? cb : ca, pg,
							   MXFS_TAUTH_PAGE_BYTES);
		ph_add(&s->ph_publish_us, &s->ph_publish_max_us, t0);
		if (cached && (rc == -EAGAIN || rc == -EOPNOTSUPP)) {
			/* nothing written: the spare is not what we cached (or no
			 * one-swap commit now).  Forget the entry and commit the
			 * caller's image through the full read path. */
			cached = false;
			uses = 0;
			pg->hdr = hsave;
			tauth_pcache_drop(s, page_id);
			mxfs_atomic32_inc(&mxfs_tauth_base_cache_redo_n);
			rc = tauth_write_prepare(s, pg, ca, cb, ws);
			if (rc)
				goto out;
			memcpy(other, ws->target ? ca : cb, sizeof(*other));
			goto swap;
		}
		if (rc == -EOPNOTSUPP) {
			/* nothing issued.  A device that still answers that it can
			 * (an emulator that is not attached) never will: ticket
			 * commits from here.  One that no longer can (the caw_span
			 * knob, a target that refused the length) is asked again at
			 * the next commit. */
			span_tried = true;
			if (mxfs_pal_bdev_span_swap_ok(s->dev, MXFS_TAUTH_PAGE_BYTES)) {
				s->span_commit = false;
				mxfs_pal_log(MXFS_LOG_WARN,
					     "tauth: P-TAUTH-SPAN-UNSUPPORTED page=%u -- the device "
					     "cannot write a page in one swap; ticket commits from here",
					     page_id);
			}
		} else {
			if (rc == -EAGAIN) {
				/* nothing written: another writer changed the spare first */
				s->stale_bases++;
				rc = -ESTALE;
				goto out;
			}
			/* any other failure: the copy is the new image, torn, or the
			 * old one, as after a failed publish */
			rc = tauth_publish_result(s, page_id, ws, rc);
			if (rc)
				goto out;
			if (!s->fua_durable) {
				t0 = mxfs_pal_time_us();
				rc = mxfs_pal_bdev_flush(s->dev);
				ph_add(&s->ph_flush_us, &s->ph_flush_max_us, t0);
				if (rc) {
					rc = -EIO;
					goto out;
				}
			}
			s->ph_commits++;
			s->span_commits++;
			t0 = mxfs_pal_time_us();
			rc = tauth_write_verify_x(s, pg, ws, ca, &exact);
			ph_add(&s->ph_verify_us, &s->ph_verify_max_us, t0);
			if (entry && rc == 0 && exact) {
				tauth_pcache_fill(s, page_id, pg, other, ws->target, ws->next,
						  authority_epoch, uses);
				filled = true;
			}
			goto out;
		}
	}
	/* 3. acquire the spare */
	if (cached) {
		/* the one-swap test above can answer differently from the one at
		 * swap: (another commit cleared span_commit, the device dropped
		 * its swap length): the ticket protocol needs the spare0 and
		 * ticket only the read path builds, so read and decide again
		 * (the second implementation review, 2026-11-20) */
		cached = false;
		uses = 0;
		tauth_pcache_drop(s, page_id);
		mxfs_atomic32_inc(&mxfs_tauth_base_cache_redo_n);
		rc = tauth_write_prepare(s, pg, ca, cb, ws);
		if (rc)
			goto out;
		memcpy(other, ws->target ? ca : cb, sizeof(*other));
		goto swap;
	}
	/* every way into the ticket protocol from a single commit ends here: the
	 * one-swap commit was not taken (no span_commit, the device cannot now, a
	 * torn-write test) or was answered -EOPNOTSUPP.  On a block larger than
	 * the ticket's sector the swap below would land on a zero-tailed spare
	 * and stay there, so the commit is refused before it */
	if (!tauth_ticket_allowed(s, page_id, span_tried ? "span-unsupported" : "no-span")) {
		/* the one-swap attempt stamped the image (the next seq, a fresh
		 * nonce) for a commit that wrote nothing: the caller gets its
		 * header back, so no seq it reads from the image names a
		 * transition that never reached the platter */
		if (span_tried)
			pg->hdr = hsave;
		rc = -EOPNOTSUPP;
		goto out;
	}
	s->writes++;
	t0 = mxfs_pal_time_us();
	rc = tauth_ticket_swap(s, ws);
	ph_add(&s->ph_ticket_us, &s->ph_ticket_max_us, t0);
	rc = tauth_ticket_result(s, page_id, ws, rc);
	if (rc)
		goto out;
	if (!s->fua_durable) {
		t0 = mxfs_pal_time_us();
		rc = mxfs_pal_bdev_flush(s->dev);
		ph_add(&s->ph_flush_us, &s->ph_flush_max_us, t0);
		if (rc)
			goto out;
	}

	/* 4. the image + its body */
	tauth_write_stamp(s, pg, ws->next, authority_epoch, config_epoch);
	if (torn_after_bytes) {
		/* TEST: a partial body, no publish, no verify — the ticket stays
		 * (a crashed writer).  Sector-aligned so the PAL never sees a
		 * sub-sector bio (the trap). */
		uint32_t n = torn_after_bytes & ~511u;

		if (n > MXFS_TAUTH_PAGE_BYTES - MXFS_TAUTH_TICKET_BYTES)
			n = MXFS_TAUTH_PAGE_BYTES - MXFS_TAUTH_TICKET_BYTES;
		if (n)
			(void)mxfs_pal_bdev_write(s->dev, ws->off + MXFS_TAUTH_TICKET_BYTES,
						  (const uint8_t *)pg + MXFS_TAUTH_TICKET_BYTES, n);
		rc = -EIO;
		goto out;
	}
	t0 = mxfs_pal_time_us();
	rc = mxfs_pal_bdev_write_fua(s->dev, ws->off + MXFS_TAUTH_TICKET_BYTES,
				     (const uint8_t *)pg + MXFS_TAUTH_TICKET_BYTES,
				     MXFS_TAUTH_PAGE_BYTES - MXFS_TAUTH_TICKET_BYTES);
	ph_add(&s->ph_body_us, &s->ph_body_max_us, t0);
	if (rc == 0 && !s->fua_durable) {
		t0 = mxfs_pal_time_us();
		rc = mxfs_pal_bdev_flush(s->dev);
		ph_add(&s->ph_flush_us, &s->ph_flush_max_us, t0);
	}
	if (rc) {
		rc = tauth_body_result(s, page_id, ws, rc);
		goto out;
	}
	/* 5. publish */
	t0 = mxfs_pal_time_us();
	rc = mxfs_pal_bdev_compare_and_write(s->dev, ws->off, &ws->tk, pg);
	ph_add(&s->ph_publish_us, &s->ph_publish_max_us, t0);
	rc = tauth_publish_result(s, page_id, ws, rc);
	if (rc)
		goto out;
	if (!s->fua_durable) {
		t0 = mxfs_pal_time_us();
		rc = mxfs_pal_bdev_flush(s->dev);
		ph_add(&s->ph_flush_us, &s->ph_flush_max_us, t0);
	}
	s->ph_commits++;
	if (rc) {
		rc = -EIO;
		goto out;
	}
	/* 6. */
	t0 = mxfs_pal_time_us();
	rc = tauth_write_verify(s, pg, ws, ca);
	ph_add(&s->ph_verify_us, &s->ph_verify_max_us, t0);
out:
	/* an entry transition that did not end in an exact readback leaves the
	 * page uncached: the next one reads */
	if (entry && !filled)
		tauth_pcache_drop(s, page_id);
	mxfs_pal_free(other);
	mxfs_pal_free(ca);
	mxfs_pal_free(cb);
	mxfs_pal_free(ws);
	return rc;
}

/* The PAL vectors for one phase of a batched commit, one entry per page. */
struct tauth_wvec {
	uint64_t     off[MXFS_TAUTH_WRITE_BATCH];
	const void  *cmp[MXFS_TAUTH_WRITE_BATCH];
	const void  *wr[MXFS_TAUTH_WRITE_BATCH];
	void        *buf[MXFS_TAUTH_WRITE_BATCH];
	uint32_t     len[MXFS_TAUTH_WRITE_BATCH];
	int          rc[MXFS_TAUTH_WRITE_BATCH];
	int          idx[MXFS_TAUTH_WRITE_BATCH];
};

/* Steps 1-2 for one page of a batch: see tauth_store.h. */
int mxfs_tauth_page_write_base(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
			       struct mxfs_tauth_wslot *ws)
{
	struct mxfs_tauth_page *ca, *cb;
	int rc;

	if (!s || !s->dev || !pg || !ws || pg->hdr.page_id >= s->npages)
		return -EINVAL;
	/* a base is read only for the ticket protocol's barriers, which cannot
	 * run on a block larger than the ticket's sector: refused before a read */
	if (!tauth_ticket_allowed(s, pg->hdr.page_id, "batch"))
		return -EOPNOTSUPP;
	ca = mxfs_pal_alloc(sizeof(*ca));
	cb = mxfs_pal_alloc(sizeof(*cb));
	if (!ca || !cb)
		rc = -ENOMEM;
	else
		rc = tauth_write_prepare(s, pg, ca, cb, ws);
	mxfs_pal_free(ca);
	mxfs_pal_free(cb);
	return rc;
}

/* Step 6 for one page of a batch whose barriers left its rc 0. */
int mxfs_tauth_page_write_readback(struct mxfs_tauth_store *s,
				   const struct mxfs_tauth_page *pg,
				   const struct mxfs_tauth_wslot *ws)
{
	struct mxfs_tauth_page *scratch;
	int rc;

	if (!s || !s->dev || !pg || !ws)
		return -EINVAL;
	scratch = mxfs_pal_alloc(sizeof(*scratch));
	if (!scratch)
		return -EIO;    /* published, and not proven: the uncertain outcome */
	rc = tauth_write_verify(s, pg, ws, scratch);
	mxfs_pal_free(scratch);
	return rc;
}

/* Steps 3-5 for every page of a batch whose w[i].rc is 0: see tauth_store.h. */
void mxfs_tauth_page_write_barriers(struct mxfs_tauth_store *s, struct mxfs_tauth_wreq *w,
				    struct mxfs_tauth_wslot *const *ws, int n,
				    uint64_t config_epoch, bool fua_body)
{
	struct tauth_wvec *v;
	uint64_t t0;
	int i, k, m, knob;

	if (!s || !s->dev || !w || !ws || n <= 0 || n > (int)MXFS_TAUTH_WRITE_BATCH)
		return;
	v = mxfs_pal_alloc(sizeof(*v));
	if (!v) {
		/* nothing issued: no ticket, so nothing written */
		for (i = 0; i < n; i++)
			if (!w[i].rc)
				w[i].rc = -ENOMEM;
		return;
	}
	tauth_dbg_store_delay();

	/* 3. every spare acquired: the ticket swaps queued together.  The test
	 * knob takes the first page's swap, by tauth_ticket_swap's rule. */
	knob = s->ticket_fail_once_rc;
	s->ticket_fail_once_rc = 0;
	for (m = 0, i = 0; i < n; i++) {
		if (w[i].rc)
			continue;
		if (knob && !s->ticket_fail_landed) {
			w[i].rc = tauth_ticket_result(s, w[i].pg->hdr.page_id, ws[i], knob);
			knob = 0;
			continue;
		}
		v->off[m] = ws[i]->off;
		v->cmp[m] = ws[i]->spare0;
		v->wr[m] = &ws[i]->tk;
		v->idx[m++] = i;
	}
	if (!m)
		goto out;
	s->writes += (uint64_t)m;
	t0 = mxfs_pal_time_us();
	k = mxfs_pal_bdev_compare_and_write_many(s->dev, m, v->off, v->cmp, v->wr, v->rc);
	ph_add(&s->ph_ticket_us, &s->ph_ticket_max_us, t0);
	if (knob)
		v->rc[0] = knob;        /* issued, and its answer lost */
	for (i = 0; i < m; i++)
		w[v->idx[i]].rc = tauth_ticket_result(s, w[v->idx[i]].pg->hdr.page_id,
						      ws[v->idx[i]], k ? k : v->rc[i]);
	/* ... and ONE flush orders every ticket before any body byte (none when
	 * the swaps' writes are durable as they complete: fua_durable) */
	for (m = 0, i = 0; i < n; i++)
		if (!w[i].rc)
			v->idx[m++] = i;
	if (!m)
		goto out;
	t0 = mxfs_pal_time_us();
	k = s->fua_durable ? 0 : mxfs_pal_bdev_flush(s->dev);
	ph_add(&s->ph_flush_us, &s->ph_flush_max_us, t0);
	if (k) {
		for (i = 0; i < m; i++)
			w[v->idx[i]].rc = k;
		goto out;
	}

	/* 4. every image stamped and its body written, then ONE flush */
	for (i = 0; i < m; i++) {
		int p = v->idx[i];

		tauth_write_stamp(s, w[p].pg, ws[p]->next, w[p].authority_epoch, config_epoch);
		v->off[i] = ws[p]->off + MXFS_TAUTH_TICKET_BYTES;
		v->buf[i] = (uint8_t *)w[p].pg + MXFS_TAUTH_TICKET_BYTES;
		v->len[i] = MXFS_TAUTH_PAGE_BYTES - MXFS_TAUTH_TICKET_BYTES;
	}
	t0 = mxfs_pal_time_us();
	if (fua_body)
		k = mxfs_pal_bdev_write_scatter_fua(s->dev, v->off, v->buf, v->len, m);
	else
		k = mxfs_pal_bdev_write_scatter_prio(s->dev, v->off, v->buf, v->len, m);
	ph_add(&s->ph_body_us, &s->ph_body_max_us, t0);
	t0 = mxfs_pal_time_us();
	/* a FUA body on a fua_durable device is durable already; a body written
	 * without FUA is made durable by this flush alone */
	if (k == 0 && !(fua_body && s->fua_durable))
		k = mxfs_pal_bdev_flush(s->dev);
	ph_add(&s->ph_flush_us, &s->ph_flush_max_us, t0);
	if (k) {
		/* the scatter reports one result for all of them: every body
		 * is in doubt, and no publish follows */
		for (i = 0; i < m; i++)
			w[v->idx[i]].rc = tauth_body_result(s, w[v->idx[i]].pg->hdr.page_id,
							    ws[v->idx[i]], k);
		goto out;
	}

	/* 5. every publish queued together, then ONE flush */
	for (i = 0; i < m; i++) {
		int p = v->idx[i];

		v->off[i] = ws[p]->off;
		v->cmp[i] = &ws[p]->tk;
		v->wr[i] = w[p].pg;
	}
	t0 = mxfs_pal_time_us();
	k = mxfs_pal_bdev_compare_and_write_many(s->dev, m, v->off, v->cmp, v->wr, v->rc);
	ph_add(&s->ph_publish_us, &s->ph_publish_max_us, t0);
	for (i = 0; i < m; i++)
		w[v->idx[i]].rc = tauth_publish_result(s, w[v->idx[i]].pg->hdr.page_id,
						       ws[v->idx[i]], k ? k : v->rc[i]);
	for (m = 0, i = 0; i < n; i++)
		if (!w[i].rc)
			v->idx[m++] = i;
	if (!m)
		goto out;
	t0 = mxfs_pal_time_us();
	k = s->fua_durable ? 0 : mxfs_pal_bdev_flush(s->dev);
	ph_add(&s->ph_flush_us, &s->ph_flush_max_us, t0);
	s->ph_commits += (uint64_t)m;
	if (k)
		for (i = 0; i < m; i++)
			w[v->idx[i]].rc = -EIO;
out:
	mxfs_pal_free(v);
}

int mxfs_tauth_page_write_many(struct mxfs_tauth_store *s, struct mxfs_tauth_wreq *w,
			       int n, uint64_t config_epoch)
{
	struct mxfs_tauth_wslot *ws, *wsp[MXFS_TAUTH_WRITE_BATCH];
	int i;

	if (!s || !s->dev || !w || n <= 0 || n > (int)MXFS_TAUTH_WRITE_BATCH)
		return -EINVAL;
	if (s->page_swap_only && mxfs_pal_flag_get(&mxfs_tauth_page_swap_batch)) {
		/* the ticket protocol cannot run on this device's blocks: each
		 * page is the single commit's, one whole-page swap with its own
		 * base read and readback, and its own result */
		for (i = 0; i < n; i++)
			w[i].rc = mxfs_tauth_page_write(s, w[i].pg, w[i].authority_epoch,
							config_epoch, 0);
		return 0;
	}
	ws = mxfs_pal_alloc(sizeof(*ws) * (size_t)n);
	if (!ws) {
		for (i = 0; i < n; i++)
			w[i].rc = -ENOMEM;
		return -ENOMEM;
	}

	/* 1-2. each page's base, its spare and its ticket */
	for (i = 0; i < n; i++) {
		wsp[i] = &ws[i];
		w[i].rc = mxfs_tauth_page_write_base(s, w[i].pg, &ws[i]);
	}
	/* 3-5.  On a fua_durable device the bodies are written FUA: there the
	 * flush after a plain write completes on the local disk alone, which
	 * would leave the peer's copy of each body in its volatile cache when
	 * the publish lands */
	mxfs_tauth_page_write_barriers(s, w, wsp, n, config_epoch, s->fua_durable);
	/* 6. every published copy read back */
	for (i = 0; i < n; i++)
		if (!w[i].rc)
			w[i].rc = mxfs_tauth_page_write_readback(s, w[i].pg, &ws[i]);
	mxfs_pal_free(ws);
	return 0;
}

int mxfs_tauth_store_verify(struct mxfs_tauth_store *s, uint32_t *two,
			    uint32_t *one, uint32_t *none)
{
	struct mxfs_tauth_page *a, *b;
	uint32_t n2 = 0, n1 = 0, n0 = 0, p;
	int rc = 0;

	if (!s || !s->dev)
		return -EINVAL;
	a = mxfs_pal_alloc(sizeof(*a));
	b = mxfs_pal_alloc(sizeof(*b));
	if (!a || !b) {
		rc = -ENOMEM;
		goto out;
	}
	for (p = 0; p < s->npages; p++) {
		uint64_t sa = 0, sb = 0;
		int r;

		r = tauth_page_read_both(s, p, a, b, &sa, &sb, NULL);
		if (r == -EIO) {
			rc = -EIO;
			break;
		}
		if (sa && sb)
			n2++;
		else if (sa || sb)
			n1++;
		else
			n0++;
	}
	if (two)
		*two = n2;
	if (one)
		*one = n1;
	if (none)
		*none = n0;
	if (rc == 0 && n0)
		rc = -EUCLEAN;
out:
	mxfs_pal_free(a);
	mxfs_pal_free(b);
	return rc;
}

/*
 * Bulk read of `n` consecutive pages of one copy into buf.  A failed run is
 * re-read one page at a time so a single bad sector does not hide the other
 * pages of the run; rcs[i] is each page's read outcome.  The reads are
 * counted into *reads, not s->reads, so runs can be read in parallel threads
 * (mxfs_tauth_store_scan adds the counts once they are joined).
 */
static void tauth_read_run(struct mxfs_tauth_store *s, uint32_t first,
			   uint32_t n, unsigned copy,
			   struct mxfs_tauth_page *buf, int *rcs, uint64_t *reads)
{
	uint32_t i;
	int rc;

	rc = mxfs_pal_bdev_read_prio(s->dev,
				     s->base + mxfs_tauth_page_off(s->npages, first, copy),
				     buf, n * MXFS_TAUTH_PAGE_BYTES);
	(*reads)++;
	if (rc == 0) {
		for (i = 0; i < n; i++)
			rcs[i] = 0;
		return;
	}
	for (i = 0; i < n; i++) {
		(*reads)++;
		rcs[i] = mxfs_pal_bdev_read_prio(s->dev, s->base +
						 mxfs_tauth_page_off(s->npages, first + i, copy),
						 &buf[i], MXFS_TAUTH_PAGE_BYTES);
	}
}

/* one copy of one run of a scan wave, read in its own thread */
struct tauth_run_job {
	struct mxfs_tauth_store *s;
	uint32_t                first, n;
	unsigned                copy;
	struct mxfs_tauth_page  *buf;
	int                     *rcs;
	uint64_t                reads;
};

static void tauth_run_job_fn(void *arg)
{
	struct tauth_run_job *j = arg;

	tauth_read_run(j->s, j->first, j->n, j->copy, j->buf, j->rcs, &j->reads);
}

/*
 * 0.75.65 (D-0925): 512 KiB per copy per run — the largest single transfer
 * the rig's iSCSI LUN accepts (max_sectors_kb 512; a larger READ(16) is
 * refused and would drop the run to single-page reads).  Measured before
 * this with 64 KiB runs on the 2-node TCP rig (QNAP LUN, 26426 pages): a
 * whole-region scan took 3975..4371 ms (about 50 MiB/s) for every takeover.
 * Contiguous memory that large can be short, so the run size steps down
 * 128 -> 32 -> 16 pages before the one-page fallback.
 */
#define TAUTH_SCAN_RUN_PAGES    128u
/* runs per wave at most: tauth_scan_inflight / 2, both copies of each run */
#define TAUTH_SCAN_MAX_WAVE     16u

/* a scan's buffers: w runs of `run` pages, each copy's pages and per-page
 * read outcomes (b[2k] / rc[2k] copy 0 of run k, b[2k+1] / rc[2k+1] copy 1) */
struct tauth_scan_bufs {
	uint32_t                w, run;
	bool                    io_buf;
	struct mxfs_tauth_page  *b[2 * TAUTH_SCAN_MAX_WAVE];
	int                     *rc[2 * TAUTH_SCAN_MAX_WAVE];
};

static void tauth_scan_bufs_free(struct tauth_scan_bufs *sb)
{
	uint32_t i;

	for (i = 0; i < 2 * sb->w; i++) {
		if (sb->io_buf)
			mxfs_pal_free_io(sb->b[i]);
		else
			mxfs_pal_free(sb->b[i]);
		mxfs_pal_free(sb->rc[i]);
		sb->b[i] = NULL;
		sb->rc[i] = NULL;
	}
}

/* io_buf: runs of `run` pages in I/O memory; otherwise one page per run */
static int tauth_scan_bufs_alloc(struct tauth_scan_bufs *sb, uint32_t w,
				 uint32_t run, bool io_buf)
{
	uint32_t i;

	memset(sb, 0, sizeof(*sb));
	sb->w = w;
	sb->run = io_buf ? run : 1;
	sb->io_buf = io_buf;
	for (i = 0; i < 2 * w; i++) {
		sb->b[i] = io_buf ? mxfs_pal_alloc_io((size_t)run * MXFS_TAUTH_PAGE_BYTES) :
				    mxfs_pal_alloc(sizeof(struct mxfs_tauth_page));
		sb->rc[i] = mxfs_pal_alloc((size_t)sb->run * sizeof(int));
		if (!sb->b[i] || !sb->rc[i]) {
			tauth_scan_bufs_free(sb);
			return -ENOMEM;
		}
	}
	return 0;
}

/*
 * The scan goes in waves of up to tauth_scan_inflight / 2 consecutive runs.
 * Both copies of every run of a wave are read at once, each in a thread of its
 * own, and once all of them are back the wave's pages are judged and handed to
 * cb in page order, exactly as when the copies were read one after the other.
 * The waves' buffers step down like the single pair's did (runs of 128 -> 32
 * -> 16 pages), then to one run per wave, then to one page per transfer.
 */
int mxfs_tauth_store_scan(struct mxfs_tauth_store *s, uint32_t first,
			  uint32_t count, mxfs_tauth_page_cb cb, void *data)
{
	struct tauth_scan_bufs *sb;
	struct tauth_run_job *jobs;
	mxfs_thread_t **th;
	uint32_t want, w, run, p, end;
	bool par = mxfs_tauth_scan_inflight > 1;
	int rc = -ENOMEM;

	if (!s || !s->dev || !cb || first > s->npages || count > s->npages - first)
		return -EINVAL;
	want = par ? (uint32_t)mxfs_tauth_scan_inflight / 2 : 1;
	if (want > TAUTH_SCAN_MAX_WAVE)
		want = TAUTH_SCAN_MAX_WAVE;
	sb = mxfs_pal_alloc(sizeof(*sb));
	jobs = mxfs_pal_alloc(2 * TAUTH_SCAN_MAX_WAVE * sizeof(*jobs));
	th = mxfs_pal_alloc(2 * TAUTH_SCAN_MAX_WAVE * sizeof(*th));
	if (!sb || !jobs || !th)
		goto out_free;
	for (w = want; ; w = 1) {
		for (run = TAUTH_SCAN_RUN_PAGES; run >= 16; run /= 4)
			if (tauth_scan_bufs_alloc(sb, w, run, true) == 0) {
				rc = 0;
				break;
			}
		if (rc == 0 || w == 1)
			break;
	}
	if (rc)
		rc = tauth_scan_bufs_alloc(sb, 1, 1, false);
	if (rc)
		goto out_free;
	run = sb->run;
	end = first + count;
	for (p = first; p < end; ) {
		uint32_t nw, j, k, q = p;

		for (nw = 0; nw < sb->w && q < end; nw++) {
			uint32_t n = end - q < run ? end - q : run;

			for (k = 0; k < 2; k++) {
				struct tauth_run_job *jb = &jobs[2 * nw + k];

				jb->s = s;
				jb->first = q;
				jb->n = n;
				jb->copy = k;
				jb->buf = sb->b[2 * nw + k];
				jb->rcs = sb->rc[2 * nw + k];
				jb->reads = 0;
			}
			q += n;
		}
		/* the first read here, each other in a thread of its own; one whose
		 * thread could not be made runs here after the first */
		for (j = 1; j < 2 * nw; j++)
			th[j] = par ? mxfs_pal_thread_create(tauth_run_job_fn, &jobs[j]) : NULL;
		tauth_run_job_fn(&jobs[0]);
		for (j = 1; j < 2 * nw; j++) {
			if (th[j])
				mxfs_pal_thread_join(th[j]);
			else
				tauth_run_job_fn(&jobs[j]);
		}
		for (j = 0; j < 2 * nw; j++)
			s->reads += jobs[j].reads;
		for (k = 0; k < nw; k++) {
			const struct mxfs_tauth_page *ba = sb->b[2 * k], *bb = sb->b[2 * k + 1];
			const int *rca = sb->rc[2 * k], *rcb = sb->rc[2 * k + 1];
			uint32_t i, n = jobs[2 * k].n;

			for (i = 0; i < n; i++) {
				const struct mxfs_tauth_page *a = &ba[i], *b = &bb[i];
				uint32_t page_id = jobs[2 * k].first + i;
				uint64_t sa = 0, sbq = 0;

				if (rca[i] == 0 && mxfs_tauth_page_valid(a, page_id, s->fs_gen, tauth_crc))
					sa = a->hdr.seq;
				if (rcb[i] == 0 && mxfs_tauth_page_valid(b, page_id, s->fs_gen, tauth_crc))
					sbq = b->hdr.seq;
				if (!sa && !sbq) {
					if (rca[i] || rcb[i]) {
						cb(data, page_id, NULL, -EIO);
					} else {
						s->unknown++;
						cb(data, page_id, NULL, -EUCLEAN);
					}
					continue;
				}
				if (!(sa && sbq))
					s->torn_seen++;
				if (sa && sa == sbq && memcmp(a, b, sizeof(*a)) != 0) {
					s->conflicts++;
					mxfs_pal_log(MXFS_LOG_ERR,
						     "tauth: P-TAUTH-CONFLICT page=%u seq=%llu writers=%u/%llu vs %u/%llu "
						     "-- two valid divergent images (concurrent writers); page UNKNOWN",
						     page_id, (unsigned long long)sa, a->hdr.writer_node,
						     (unsigned long long)a->hdr.writer_inc, b->hdr.writer_node,
						     (unsigned long long)b->hdr.writer_inc);
					cb(data, page_id, NULL, -EUCLEAN);
					continue;
				}
				cb(data, page_id, sbq > sa ? b : a, 0);
			}
		}
		p = q;
		mxfs_pal_cond_resched();
	}
	tauth_scan_bufs_free(sb);
	rc = 0;
out_free:
	mxfs_pal_free(th);
	mxfs_pal_free(jobs);
	mxfs_pal_free(sb);
	return rc;
}
