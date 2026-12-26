// SPDX-License-Identifier: GPL-2.0
/*
 * memb_cb_view_test — what a membership callback can know about "this mount
 * has had a peer" when a join and a leave are installed by two threads
 * (D-TCP-MEMBERSHIP-CB-JOIN-LEAVE-RACE-LEAVES-EVER-MULTI-UNSET).
 *
 * mxfs_dlm_update_active_nodes (dlm/dlm.c) installs a view under the view
 * lock, drops the lock, and only then calls the context's membership callback.
 * The mount's callback (dlm/v5_mount.c v5_membership_cb_tcp) marks the mount
 * "ever multi" from what it can read when it runs.  Read as the member count
 * alone (!mxfs_dlm_is_single_node, the code as it was), a peer that joined and
 * left before the join's callback ran is never seen: both callbacks read one
 * member.  The lock manager now records under the view lock that a view of two
 * or more was installed (mxfs_dlm_view_was_multi), and the callback honours
 * that as well.
 *
 * The callback registered here computes both, exactly as the mount would:
 *   ever_multi_control  = !mxfs_dlm_is_single_node(ctx)
 *   ever_multi_fix      = !mxfs_dlm_is_single_node(ctx) || mxfs_dlm_view_was_multi(ctx)
 * on real engine contexts driven through the engine's own
 * mxfs_dlm_update_active_nodes.  Nothing of the engine is copied here.
 *
 *   A  FORCED ORDER.  The engine's test-only hold (mxfs_dl_dbg_memb_cb_delay_ms)
 *      parks thread T1 between installing {local, peer} and its callback; the
 *      main thread then installs {local}, whose callback runs at once; T1's
 *      callback runs when the hold ends.  Both read one member.  The control
 *      stays false (the defect), the fix is true, and the engine's record
 *      stays true after the peer left.  If T1's callback read two members the
 *      order was not forced: VACUOUS, exit non-zero.
 *   B  NEVER MULTI.  A context that only ever installs one-member views: the
 *      engine's record stays false and neither boolean is set (the fix does
 *      not mark a mount that never had a peer).
 *   C  NATURAL ORDER.  Hold off, two members then one from one thread: the
 *      join's callback reads two members and both booleans are true.
 *
 * Exit 0 every check passed, 1 a check failed, 3 VACUOUS.
 */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "dlm/dlm.h"

/* dlm/dlm.c defines it (a module parameter in the kernel build); no header
 * declares it because nothing but a test sets it */
extern unsigned int mxfs_dl_dbg_memb_cb_delay_ms;

/* Long enough that the main thread's whole leave update (an empty lock table:
 * microseconds) lands inside it with a wide margin; short enough that the run
 * is well under a second. */
#define HOLD_MS 300u

/* two of lapq_rrc3w2's node identities, and a third for the never-multi case */
#define LOCAL 3724466644u
#define PEER  3927357639u
#define OTHER 1296284410u

#define MAXCALLS 8

struct cb_call {
	pthread_t who;
	uint64_t  at_ms;
	bool      single;       /* mxfs_dlm_is_single_node when the callback ran */
	bool      was_multi;    /* mxfs_dlm_view_was_multi when the callback ran */
};

/* what a mount keeps: the sticky bit, computed both ways, and what each
 * callback read */
struct mount_view {
	pthread_mutex_t lock;
	int             calls;
	struct cb_call  call[MAXCALLS];
	bool            ever_multi_control;
	bool            ever_multi_fix;
};

static int fails;
static int vacuous;
static uint64_t t0_ms;

#define CHECK(cond, ...) do { \
	if (cond) { printf("  PASS "); printf(__VA_ARGS__); printf("\n"); } \
	else { printf("  FAIL "); printf(__VA_ARGS__); printf("\n"); fails++; } \
} while (0)

static uint64_t now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
}

static void memb_cb(struct mxfs_dlm_ctx *ctx)
{
	struct mount_view *mv = ctx->cb_data;
	bool single = mxfs_dlm_is_single_node(ctx);
	bool was_multi = mxfs_dlm_view_was_multi(ctx);

	pthread_mutex_lock(&mv->lock);
	if (!single)
		mv->ever_multi_control = true;
	if (!single || was_multi)
		mv->ever_multi_fix = true;
	if (mv->calls < MAXCALLS) {
		struct cb_call *c = &mv->call[mv->calls];

		c->who = pthread_self();
		c->at_ms = now_ms();
		c->single = single;
		c->was_multi = was_multi;
	}
	mv->calls++;
	pthread_mutex_unlock(&mv->lock);
}

static int calls_of(struct mount_view *mv)
{
	int n;

	pthread_mutex_lock(&mv->lock);
	n = mv->calls;
	pthread_mutex_unlock(&mv->lock);
	return n;
}

static struct mxfs_dlm_ctx *ctx_new(struct mount_view *mv)
{
	struct mxfs_dlm_ctx *c = mxfs_dlm_create(LOCAL);

	if (!c) {
		printf("  FAIL mxfs_dlm_create\n");
		exit(2);
	}
	memset(mv, 0, sizeof(*mv));
	pthread_mutex_init(&mv->lock, NULL);
	c->cb_data = mv;
	c->membership_cb = memb_cb;
	return c;
}

static void show_calls(const char *tag, struct mount_view *mv, pthread_t main_thread)
{
	int i;

	for (i = 0; i < mv->calls && i < MAXCALLS; i++)
		printf("  INFO %s callback %d: thread=%s t=+%llums single_node=%d (%s) view_was_multi=%d\n",
		       tag, i, pthread_equal(mv->call[i].who, main_thread) ? "main" : "T1",
		       (unsigned long long)(mv->call[i].at_ms - t0_ms), mv->call[i].single,
		       mv->call[i].single ? "ONE member" : "two or more members",
		       mv->call[i].was_multi);
}

struct join_job {
	struct mxfs_dlm_ctx *ctx;
	int                  rc;
};

static void *join_fn(void *arg)
{
	static const mxfs_node_id_t two[2] = { LOCAL, PEER };
	struct join_job *j = arg;

	j->rc = mxfs_dlm_update_active_nodes(j->ctx, two, 2);
	return NULL;
}

static void forced_order(void)
{
	static const mxfs_node_id_t one[1] = { LOCAL };
	struct mount_view mv;
	struct mxfs_dlm_ctx *ctx = ctx_new(&mv);
	struct join_job job = { ctx, -1 };
	pthread_t main_thread = pthread_self(), t1;
	mxfs_epoch_t epoch0 = mxfs_dlm_get_epoch(ctx);
	uint64_t wait_start, waited, deadline;
	int in_hold, calls_in_hold, leave_rc, calls_after_leave, join_idx = -1, i;

	printf("--- A forced order: join {%u,%u} held %u ms before its callback, leave {%u} installed inside the hold\n",
	       LOCAL, PEER, HOLD_MS, LOCAL);
	mxfs_dl_dbg_memb_cb_delay_ms = HOLD_MS;
	t0_ms = wait_start = now_ms();
	if (pthread_create(&t1, NULL, join_fn, &job)) {
		printf("  FAIL pthread_create\n");
		exit(2);
	}
	/*
	 * T1 is in the hold once the two-member view is installed (the count
	 * reads above one) AND the epoch has moved: advancing the epoch is the
	 * last thing the update does before the hold.  It gets there in
	 * microseconds (sort, an empty lock table to purge); the wait is bounded
	 * at half the hold so that a leave started when the bound expires would
	 * still land inside it.
	 */
	deadline = wait_start + HOLD_MS / 2;
	for (;;) {
		in_hold = !mxfs_dlm_is_single_node(ctx) && mxfs_dlm_get_epoch(ctx) != epoch0;
		if (in_hold || now_ms() >= deadline)
			break;
		usleep(200);
	}
	waited = now_ms() - wait_start;
	calls_in_hold = calls_of(&mv);
	printf("  INFO T1 in the hold: %s after %llu ms (single_node=%d epoch %llu -> %llu), callbacks run so far %d\n",
	       in_hold ? "yes" : "NO", (unsigned long long)waited, mxfs_dlm_is_single_node(ctx),
	       (unsigned long long)epoch0, (unsigned long long)mxfs_dlm_get_epoch(ctx), calls_in_hold);

	leave_rc = mxfs_dlm_update_active_nodes(ctx, one, 1);
	calls_after_leave = calls_of(&mv);
	pthread_join(t1, NULL);
	mxfs_dl_dbg_memb_cb_delay_ms = 0;

	show_calls("A", &mv, main_thread);
	for (i = 0; i < mv.calls && i < MAXCALLS; i++)
		if (pthread_equal(mv.call[i].who, t1))
			join_idx = i;

	CHECK(job.rc == 1 && leave_rc == 1,
	      "A1 both updates installed a changed view (join rc=%d leave rc=%d)", job.rc, leave_rc);
	CHECK(mv.calls == 2, "A2 both callbacks ran (calls=%d)", mv.calls);
	CHECK(in_hold && calls_in_hold == 0 && calls_after_leave == 1 && join_idx == 1 &&
	      pthread_equal(mv.call[0].who, main_thread) && mv.call[0].single,
	      "A3 the leave's callback ran first, inside the hold, and read one member "
	      "(T1 in hold=%d, callbacks before the leave=%d, after it and before T1's=%d, "
	      "T1's callback index=%d, leave callback single_node=%d)",
	      in_hold, calls_in_hold, calls_after_leave, join_idx,
	      mv.calls > 0 ? mv.call[0].single : -1);
	if (join_idx >= 0)
		CHECK(mv.call[join_idx].at_ms - t0_ms >= HOLD_MS,
		      "A4 the join's callback ran after the whole hold (t=+%llu ms, hold %u ms)",
		      (unsigned long long)(mv.call[join_idx].at_ms - t0_ms), HOLD_MS);

	/* the exposure: without it nothing below says anything about the race */
	if (join_idx < 0 || !in_hold) {
		printf("  VACUOUS the join's callback was not observed after a leave installed inside "
		       "the hold (T1 in hold=%d, T1's callback index=%d)\n", in_hold, join_idx);
		vacuous = 1;
	} else if (!mv.call[join_idx].single) {
		printf("  VACUOUS the join view's callback read two or more members (single_node=%d): "
		       "the leave was not installed before it ran, the order was not forced\n",
		       mv.call[join_idx].single);
		vacuous = 1;
	} else {
		CHECK(mv.call[join_idx].single,
		      "A5 EXPOSURE the join view's callback read ONE member (single_node=%d, "
		      "view_was_multi=%d at that moment)", mv.call[join_idx].single,
		      mv.call[join_idx].was_multi);
		CHECK(!mv.ever_multi_control,
		      "A6 the count read alone never marks the mount: ever_multi_control=%d after a "
		      "peer was a member (the defect, as the code was)", mv.ever_multi_control);
		CHECK(mv.ever_multi_fix,
		      "A7 the count read or the engine's record marks it: ever_multi_fix=%d",
		      mv.ever_multi_fix);
	}
	CHECK(mxfs_dlm_view_was_multi(ctx) && mxfs_dlm_is_single_node(ctx),
	      "A8 the engine's record stays set after the peer left (view_was_multi=%d, single_node=%d now)",
	      mxfs_dlm_view_was_multi(ctx), mxfs_dlm_is_single_node(ctx));
	mxfs_dlm_destroy(ctx);
}

static void never_multi(void)
{
	static const mxfs_node_id_t local[1] = { LOCAL }, other[1] = { OTHER };
	struct mount_view mv;
	struct mxfs_dlm_ctx *ctx = ctx_new(&mv);
	int rc_same, rc_other, rc_back, i, singles = 0;

	/*
	 * A context starts with the one-member view {local}, so installing it
	 * again changes nothing and calls nothing.  The only one-member views
	 * that DO run the callback name a different single member; {other} then
	 * {local} are two such changes, neither with a second member.
	 */
	printf("--- B never multi: one-member views only, {%u} (unchanged), {%u}, {%u}\n",
	       LOCAL, OTHER, LOCAL);
	t0_ms = now_ms();
	rc_same = mxfs_dlm_update_active_nodes(ctx, local, 1);
	rc_other = mxfs_dlm_update_active_nodes(ctx, other, 1);
	rc_back = mxfs_dlm_update_active_nodes(ctx, local, 1);
	show_calls("B", &mv, pthread_self());
	for (i = 0; i < mv.calls && i < MAXCALLS; i++)
		if (mv.call[i].single && !mv.call[i].was_multi)
			singles++;
	CHECK(rc_same == 0 && rc_other == 1 && rc_back == 1 && mv.calls == 2 && singles == 2,
	      "B1 two one-member changes ran two callbacks, each reading one member and no record "
	      "(rc=%d/%d/%d calls=%d such callbacks=%d)", rc_same, rc_other, rc_back, mv.calls, singles);
	CHECK(!mxfs_dlm_view_was_multi(ctx),
	      "B2 the engine's record is not set: view_was_multi=%d", mxfs_dlm_view_was_multi(ctx));
	CHECK(!mv.ever_multi_fix && !mv.ever_multi_control,
	      "B3 a mount that never had a peer is not marked: ever_multi_fix=%d ever_multi_control=%d",
	      mv.ever_multi_fix, mv.ever_multi_control);
	mxfs_dlm_destroy(ctx);
}

static void natural_order(void)
{
	static const mxfs_node_id_t two[2] = { LOCAL, PEER }, one[1] = { LOCAL };
	struct mount_view mv;
	struct mxfs_dlm_ctx *ctx = ctx_new(&mv);
	int rc_join, rc_leave;

	printf("--- C natural order: hold off, {%u,%u} then {%u} from one thread\n", LOCAL, PEER, LOCAL);
	mxfs_dl_dbg_memb_cb_delay_ms = 0;
	t0_ms = now_ms();
	rc_join = mxfs_dlm_update_active_nodes(ctx, two, 2);
	rc_leave = mxfs_dlm_update_active_nodes(ctx, one, 1);
	show_calls("C", &mv, pthread_self());
	CHECK(rc_join == 1 && rc_leave == 1 && mv.calls == 2,
	      "C1 both updates installed a changed view and ran a callback (rc=%d/%d calls=%d)",
	      rc_join, rc_leave, mv.calls);
	CHECK(mv.calls == 2 && !mv.call[0].single && mv.call[0].was_multi && mv.call[1].single,
	      "C2 the join's callback read two members, the leave's one (single_node=%d then %d, "
	      "view_was_multi=%d at the join)", mv.calls > 0 ? mv.call[0].single : -1,
	      mv.calls > 1 ? mv.call[1].single : -1, mv.calls > 0 ? mv.call[0].was_multi : -1);
	CHECK(mv.ever_multi_control && mv.ever_multi_fix,
	      "C3 both ways mark the mount: ever_multi_control=%d ever_multi_fix=%d",
	      mv.ever_multi_control, mv.ever_multi_fix);
	CHECK(mxfs_dlm_view_was_multi(ctx) && mxfs_dlm_is_single_node(ctx),
	      "C4 the engine's record stays set after the peer left (view_was_multi=%d, single_node=%d now)",
	      mxfs_dlm_view_was_multi(ctx), mxfs_dlm_is_single_node(ctx));
	mxfs_dlm_destroy(ctx);
}

int main(void)
{
	/* the engine logs on both streams; line-buffer ours so a redirected run
	 * keeps the lines in the order they happened */
	setvbuf(stdout, NULL, _IOLBF, 0);
	printf("=== memb_cb_view_test hold=%u ms ===\n", HOLD_MS);
	forced_order();
	never_multi();
	natural_order();
	if (vacuous)
		printf("  VACUOUS the forced order was not reached; the checks say nothing about the race\n");
	printf("=== memb_cb_view_test: fails=%d ===\n", fails);
	if (vacuous)
		return 3;
	return fails ? 1 : 0;
}
