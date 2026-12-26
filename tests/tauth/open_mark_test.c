// SPDX-License-Identifier: GPL-2.0
/*
 * open_mark_test.c -- what a node said of an open file reaches the next holder, and a wait keeps its lock.
 *
 * A node that gives a file's lock up while it has the file open says so in the release (the open mark).  The next
 * holder reads the marks with its grant and does not free the inode of a file that is open elsewhere.  A, N, X (and D,
 * which joins) share one ledger; A masters the resource.  Laps:
 *   unheld   N's release is on its way out when a second recall arrives, which N answers with "not held"
 *   cancel   N's release is held up; another task of N gives up its wait for the same file and tells A so
 *   view     A's view changes while it handles the release
 *   own      A gives up a lock it masters itself, and its view changes before the ledger write
 *   leftover as own with a shared lock, and A stays the master: it finds its own record when X asks, with no task behind
 *            it, and gives it back before the mark is sent again
 *   batch    the same for a run of N's releases: X must be able to lock the files afterwards
 *   nak      N answers for a lock it does not hold while the grant of a waiting task arrives
 *   many     100 tasks of N wait at once: none may lose its place (control: dl_acq_slots=64)
 *   idle     a grant kept for a try of N that gave up goes back although N asks for nothing more
 *   newer    as cancel, but the wait that is given up is older than the tenure whose release is held up
 *   flag     N gives up a wait whose grant A is writing, and asks again before A has taken that grant back: what was
 *            noted for the old wait must not end the new lock later
 *   ownlate  R's page has moved to N, which carries its own old "closed" release out while a task of N takes R, opens
 *            the file and gives R up
 *   oldclear the same with A as the master and the first send of the old release late
 *   depart   the master is dead and not recovered; N keeps a mark for its successor, and leaves
 *   behind   the same with many marks: the release a live node waits for is sent in the next pass all the same
 *   slow     A answers 1.5 s late.  N gives R up and asks again; a grant for the first request comes in between and is
 *            refused, and the second one must still be taken
 *   older    the same delay.  Two tasks of N wait; the one that asked last is served first and gives R up at once, while
 *            the older request is sent again
 *   attached a task of N waits for a grant N is writing itself when another node's refusal of an older request arrives
 *
 * open_mark_test LAP fix|control.  The control is linked with a dlm.c in which the one correction is taken out
 * (without.py); the check marked [fault] must fail there and no other.  open_mark_test.sh runs all.
 */
#define NNODES 4
#include "dlm_mesh.h"

extern unsigned int mxfs_dl_inject_rel_gap_ms, mxfs_dl_inject_rrel_gap_ms, mxfs_dl_inject_nak_gap_ms, mxfs_dl_acq_slots;
extern unsigned long long mxfs_dl_drop_lockreq_ino;

extern unsigned int mxfs_dl_inject_txn_gap_ms, mxfs_dl_inject_residue_delay_ms;

static mxfs_node_id_t v3[3] = { 1000, 2000, 3000 }, v4[4] = { 1000, 2000, 3000, 4000 };
static struct vnode *A, *N, *X;

static mxfs_node_id_t master_under(const mxfs_node_id_t *ids, int n, const struct mxfs_resource_id *r)
{
    static struct mxfs_dlm_ctx *c[2];

    if (!c[n - 3]) {
        c[n - 3] = mxfs_dlm_create(4242);
        mxfs_dlm_set_ledger_geometry(c[n - 3], MXFS_TAUTH_NPAGES, TL_SEED, MXFS_TAUTH_HASH_VERSION);
        mxfs_dlm_update_active_nodes(c[n - 3], ids, n);
    }
    return mxfs_dlm_resource_master(c[n - 3], r);
}

/* the next inode from `from` that `three` masters without D and `four` with it; on the page of *on if given */
static struct mxfs_resource_id pick(mxfs_node_id_t three, mxfs_node_id_t four, uint64_t from,
                                    const struct mxfs_resource_id *on)
{
    struct mxfs_resource_id r;

    memset(&r, 0, sizeof(r));
    r.type = MXFS_LTYPE_INODE;
    for (r.ino = from; master_under(v3, 3, &r) != three || master_under(v4, 4, &r) != four ||
         (on && tl_page(&r) != tl_page(on)); r.ino++)
        ;
    return r;
}

static uint64_t open_seen(struct vnode *n, const struct mxfs_resource_id *R)
{
    struct mxfs_lock *lk;
    uint64_t mask = 0;

    mxfs_pal_rwlock_rdlock(n->dlm->table_rwlock);
    for (uint32_t b = 0; b < n->dlm->bucket_count; b++)
        for (lk = n->dlm->buckets[b]; lk; lk = lk->next)
            if (lk->owner == n->id && !memcmp(&lk->resource, R, sizeof(*R)))
                mask |= lk->open_holders;
    mxfs_pal_rwlock_unlock(n->dlm->table_rwlock);
    return mask;
}

enum { DO_UNLOCK_OPEN, DO_BATCH, DO_ANSWER_ORPHAN, DO_UNLOCK_CLOSED };
struct job { struct vnode *n; struct mxfs_resource_id r; int what; volatile int done; int rc; mxfs_thread_t *t; };

static void job_fn(void *arg)
{
    struct job *j = arg;

    j->rc = j->what == DO_UNLOCK_OPEN ? mxfs_dlm_unlock_open(j->n->dlm, &j->r, 0, MXFS_TAUTH_OPEN_SET) :
            j->what == DO_UNLOCK_CLOSED ? mxfs_dlm_unlock_open(j->n->dlm, &j->r, 0, MXFS_TAUTH_OPEN_CLEAR) :
            j->what == DO_BATCH ? release_held_releases_batch(j->n, NULL, NULL) :
            mxfs_dlm_release_orphan_if_unheld(j->n->dlm, &j->r);
    j->done = 1;
}

/* start it with the one-shot gap armed, and come back when it is in the gap */
static struct job *start_in_gap(struct vnode *n, const struct mxfs_resource_id *R, int what, unsigned int *gap,
                                unsigned int ms, const char *lap)
{
    struct job *j = calloc(1, sizeof(*j));
    uint64_t t0 = mxfs_pal_time_ms();

    j->n = n; j->r = *R; j->what = what;
    *gap = ms;
    j->t = mxfs_pal_thread_create(job_fn, j);
    while (*(volatile unsigned int *)gap && mxfs_pal_time_ms() - t0 < 3000)
        mxfs_pal_sleep_ms(1);
    CHECK(!*gap, "%s the gap is reached", lap);
    return j;
}

static void finish(struct job *j) { mxfs_pal_thread_join(j->t); free(j); }

static void take(struct vnode *n, const struct mxfs_resource_id *R, const char *lap)
{
    uint8_t granted = 0;
    /* a shared record found with no task behind it is given back at once, an exclusive one when it is asked for */
    int rc = lock_sync(n, R, !strcmp(lap, "leftover") ? MXFS_LOCK_PR : MXFS_LOCK_EX, &granted);

    CHECK(rc == 0, "%s node %u holds ino %llu rc=%d", lap, n->id, (unsigned long long)R->ino, rc);
}

static struct lock_job *ask(struct vnode *from, const struct mxfs_resource_id *R, struct vnode *holder, const char *lap)
{
    int basts = holder->basts;
    struct lock_job *j = lock_async(from, R, MXFS_LOCK_EX, 25);
    uint64_t t0 = mxfs_pal_time_ms();

    while (holder->basts == basts && mxfs_pal_time_ms() - t0 < 3000)
        mxfs_pal_sleep_ms(2);
    CHECK(holder->basts > basts, "%s node %u asks and node %u is recalled", lap, from->id, holder->id);
    return j;
}

static void told(struct lock_job *j, const struct mxfs_resource_id *R, struct vnode *opener, const char *lap)
{
    CHECK(lock_wait(j, 6000) && j->rc == 0, "%s X has R rc=%d", lap, j->done ? j->rc : -1);
    CHECK(open_seen(X, R) >> opener->slot & 1, "[fault] %s X is told that node %u has the file open (0x%llx)", lap,
          opener->id, (unsigned long long)open_seen(X, R));
    lock_finish(j);
}

static void lap_unheld(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    struct lock_job *k;
    struct job *u;
    int rc;

    take(N, &R, lap);
    k = ask(X, &R, N, lap);
    u = start_in_gap(N, &R, DO_UNLOCK_OPEN, &mxfs_dl_inject_rel_gap_ms, 500, lap);
    rc = mxfs_dlm_answer_unheld(N->dlm, &R, A->id);
    CHECK(rc == 0, "%s N answers a second recall meanwhile rc=%d", lap, rc);
    told(k, &R, N, lap);
    finish(u);
}

static void lap_cancel(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    struct lock_job *k;
    uint8_t granted = 0;
    int rc;

    take(N, &R, lap);
    k = ask(X, &R, N, lap);
    tick_hold(N, 1);
    A->hold_releases = 1;
    rc = mxfs_dlm_unlock_open(N->dlm, &R, 0, MXFS_TAUTH_OPEN_SET);
    CHECK(rc == 0 && wait_until(&A->hold_releases, 0, 1000), "%s N gives R up, the message is held up rc=%d", lap, rc);
    mxfs_dl_drop_lockreq_ino = R.ino;
    rc = mxfs_dlm_lock_retries(N->dlm, &R, MXFS_LOCK_PR, 0, &granted, 1);
    CHECK(rc != 0, "%s another task's wait ends without it rc=%d", lap, rc);
    mxfs_dlm_acq_abandon(N->dlm, &R, MXFS_LOCK_PR);
    mxfs_dl_drop_lockreq_ino = 0;
    mxfs_pal_sleep_ms(200);
    release_held_releases_batch(A, NULL, NULL);
    tick_hold(N, 0);
    told(k, &R, N, lap);
}

static void lap_view(const char *lap, int own, int stays)
{
    struct mxfs_resource_id R = pick(A->id, own && !stays ? 4000 : A->id, 1000, NULL);
    struct vnode *D = node_up(3, 4000, 5004, 4, 1), *H = own ? A : N;
    struct job *u;

    N->answer_unheld = A->answer_unheld = 1;
    take(H, &R, lap);
    if (own) {
        u = start_in_gap(A, &R, DO_UNLOCK_OPEN, &mxfs_dl_inject_rel_gap_ms, 500, lap);
    } else {
        mxfs_dl_inject_rrel_gap_ms = 500;
        u = start_in_gap(N, &R, DO_UNLOCK_OPEN, &mxfs_dl_inject_rrel_gap_ms, 500, lap);
    }
    membership(v4, 4);
    finish(u);
    if (!stays) {
        mxfs_pal_sleep_ms(700);
        settle(H);
    }
    told(lock_async(X, &R, MXFS_LOCK_EX, 25), &R, H, lap);
    node_down(D);
}

static void lap_batch(const char *lap)
{
    struct mxfs_resource_id R[3];
    struct vnode *D = node_up(3, 4000, 5004, 4, 1);
    uint8_t granted = 0;
    struct job *u;
    int i, rc;

    for (i = 0; i < 3; i++)
        R[i] = pick(A->id, A->id, i ? R[i - 1].ino + 1 : 1000, i ? &R[0] : NULL);
    N->answer_unheld = 1;
    take(N, &R[0], lap);
    take(N, &R[1], lap);
    tick_hold(N, 1);
    A->hold_releases = 2;
    mxfs_dlm_unlock(N->dlm, &R[0]);
    mxfs_dlm_unlock(N->dlm, &R[1]);
    CHECK(wait_until(&A->hold_releases, 0, 1000), "%s N gives both up", lap);
    u = start_in_gap(A, &R[0], DO_BATCH, &mxfs_dl_inject_rrel_gap_ms, 700, lap);
    membership(v4, 4);
    rc = lock_sync(A, &R[2], MXFS_LOCK_PR, &granted);
    CHECK(rc == 0 && !u->done, "%s A reads the page again meanwhile rc=%d", lap, rc);
    finish(u);
    tick_hold(N, 0);
    mxfs_pal_sleep_ms(300);
    settle(N);
    for (i = 0; i < 2; i++) {
        rc = lock_sync(X, &R[i], MXFS_LOCK_EX, &granted);
        CHECK(rc == 0, "[fault] %s X can lock file %d rc=%d", lap, i, rc);
    }
    node_down(D);
}

static void lap_nak(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    struct lock_job *n, *k;
    struct job *u;

    take(X, &R, lap);
    n = ask(N, &R, X, lap);
    u = start_in_gap(N, &R, DO_ANSWER_ORPHAN, &mxfs_dl_inject_nak_gap_ms, 400, lap);
    mxfs_dlm_unlock(X->dlm, &R);
    finish(u);
    CHECK(lock_wait(n, 5000) && n->rc == 0, "%s N's task has R rc=%d", lap, n->done ? n->rc : -1);
    mxfs_pal_sleep_ms(200);
    k = lock_async(X, &R, MXFS_LOCK_EX, 25);
    (void)lock_wait(k, 700);
    CHECK(!k->done, "[fault] %s X waits while N holds R (done=%d rc=%d, N holds mode %u)", lap, k->done, k->rc,
          mxfs_dlm_held_mode(N->dlm, &R));
    mxfs_dlm_unlock(N->dlm, &R);
    CHECK(lock_wait(k, 5000) && k->rc == 0, "%s X has R after N", lap);
    lock_finish(k);
    lock_finish(n);
}

static void lap_many(const char *lap, int control)
{
    enum { MANY = 100 };
    static struct mxfs_resource_id R[MANY];
    struct lock_job *j[MANY];
    uint64_t t0, slow = 0, refused = N->dlm->nak_grants_refused, evicted = N->dlm->acq_evict_live;
    int i, bad = 0;

    if (control)
        mxfs_dl_acq_slots = 64;
    for (i = 0; i < MANY; i++) {
        uint8_t granted = 0;

        R[i] = pick(A->id, A->id, i ? R[i - 1].ino + 1 : 1000, NULL);
        bad += lock_sync(X, &R[i], MXFS_LOCK_EX, &granted) != 0;
    }
    CHECK(!bad, "%s X holds %d files", lap, MANY);
    for (i = 0; i < MANY; i++)
        j[i] = lock_async(N, &R[i], MXFS_LOCK_EX, 25);
    mxfs_pal_sleep_ms(2500);
    t0 = mxfs_pal_time_ms();
    for (i = 0; i < MANY; i++)
        mxfs_dlm_unlock(X->dlm, &R[i]);
    for (i = 0; i < MANY; i++) {
        bad += !lock_wait(j[i], 9000) || j[i]->rc != 0;
        if (j[i]->done && j[i]->t1 > t0 && j[i]->t1 - t0 > slow)
            slow = j[i]->t1 - t0;
    }
    CHECK(!bad, "[fault] %s N has them all", lap);
    evicted = N->dlm->acq_evict_live - evicted;
    refused = N->dlm->nak_grants_refused - refused;
    CHECK(!evicted && !refused, "[fault] %s no wait lost its place (records taken away %llu, grants refused %llu, "
          "slowest %llu ms)", lap, (unsigned long long)evicted, (unsigned long long)refused, (unsigned long long)slow);
    for (i = 0; i < MANY; i++)
        lock_finish(j[i]);
}

static void lap_idle(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    uint8_t granted = 0;
    struct lock_job *k;
    int rc;

    N->answer_unheld = 1;
    N->hold_grants = 1;
    rc = mxfs_dlm_lock_retries(N->dlm, &R, MXFS_LOCK_EX, MXFS_LKF_NOQUEUE, &granted, 1);
    CHECK(rc != 0 && release_held_grants(N) == 1, "%s N's try gives up and its grant arrives later rc=%d", lap, rc);
    k = lock_async(X, &R, MXFS_LOCK_EX, 25);
    CHECK(lock_wait(k, 19000) && k->rc == 0, "[fault] %s X has R rc=%d after %llu ms", lap, k->done ? k->rc : -1,
          (unsigned long long)(k->done ? k->t1 - k->t0 : 0));
    mxfs_dlm_unlock(N->dlm, &R);
    lock_finish(k);
}

/* N asks once for R and does not get it; the wait stands until it is given up */
static void ask_once(const struct mxfs_resource_id *R, uint8_t mode, const char *lap)
{
    uint8_t granted = 0;
    int rc = mxfs_dlm_lock_retries(N->dlm, R, mode, 0, &granted, 1);

    CHECK(rc != 0, "%s N asks once and goes on waiting rc=%d", lap, rc);
}

/* a task of N has R again, opens the file and gives R up */
static void open_and_give_up(const struct mxfs_resource_id *R, const char *lap)
{
    uint8_t granted = 0;
    int rc = lock_sync(N, R, MXFS_LOCK_PR, &granted);

    CHECK(rc == 0, "%s another task of N has R rc=%d", lap, rc);
    rc = mxfs_dlm_unlock_open(N->dlm, R, 0, MXFS_TAUTH_OPEN_SET);
    CHECK(rc == 0, "%s and gives it up with the file open rc=%d", lap, rc);
}

static void lap_newer(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    struct lock_job *k;
    uint8_t granted = 0;
    int rc;

    mxfs_dl_drop_lockreq_ino = R.ino;
    ask_once(&R, MXFS_LOCK_EX, lap);
    mxfs_dl_drop_lockreq_ino = 0;
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0, "%s another task of N has R shared rc=%d", lap, rc);
    k = ask(X, &R, N, lap);
    tick_hold(N, 1);
    A->hold_releases = 1;
    rc = mxfs_dlm_unlock_open(N->dlm, &R, 0, MXFS_TAUTH_OPEN_SET);
    CHECK(rc == 0 && wait_until(&A->hold_releases, 0, 1000), "%s N gives R up, the message is held up rc=%d", lap, rc);
    mxfs_dlm_acq_abandon(N->dlm, &R, MXFS_LOCK_EX);
    mxfs_pal_sleep_ms(200);
    release_held_releases_batch(A, NULL, NULL);
    tick_hold(N, 0);
    told(k, &R, N, lap);
}

static void lap_flag(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    uint64_t t0 = mxfs_pal_time_ms();
    struct lock_job *k;
    uint8_t granted = 0;
    struct job *u;
    int rc;

    take(A, &R, lap);
    ask_once(&R, MXFS_LOCK_PR, lap);
    u = start_in_gap(A, &R, DO_UNLOCK_CLOSED, &mxfs_dl_inject_txn_gap_ms, 500, lap);
    mxfs_dlm_acq_abandon(N->dlm, &R, MXFS_LOCK_PR);
    mxfs_dl_inject_txn_gap_ms = 700;
    while (*(volatile unsigned int *)&mxfs_dl_inject_txn_gap_ms && mxfs_pal_time_ms() - t0 < 5000)
        mxfs_pal_sleep_ms(1);
    CHECK(!mxfs_dl_inject_txn_gap_ms, "%s A is about to take the abandoned grant back", lap);
    rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);
    CHECK(rc == 0 && !u->done, "%s N has asked again and has R shared rc=%d", lap, rc);
    finish(u);
    (void)mxfs_dlm_lock_retries(N->dlm, &R, MXFS_LOCK_EX, 0, &granted, 1);
    CHECK(mxfs_dlm_held_mode(N->dlm, &R) != MXFS_LOCK_NL, "%s N holds R (mode %u)", lap,
          mxfs_dlm_held_mode(N->dlm, &R));
    k = lock_async(X, &R, MXFS_LOCK_EX, 25);
    (void)lock_wait(k, 700);
    CHECK(!k->done, "[fault] %s X waits while N holds R (done=%d rc=%d)", lap, k->done, k->rc);
    mxfs_dlm_unlock(N->dlm, &R);
    CHECK(lock_wait(k, 6000) && k->rc == 0, "%s X has R after N", lap);
    lock_finish(k);
}

static void lap_ownlate(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, N->id, 1000, NULL);
    struct vnode *D = node_up(3, 4000, 5004, 4, 1);
    uint8_t granted = 0;
    uint64_t t0;
    int rc = lock_sync(N, &R, MXFS_LOCK_PR, &granted);

    CHECK(rc == 0, "%s N holds R rc=%d", lap, rc);
    tick_hold(N, 1);
    A->hold_releases = 1;
    rc = mxfs_dlm_unlock_open(N->dlm, &R, 0, MXFS_TAUTH_OPEN_CLEAR);
    CHECK(rc == 0 && wait_until(&A->hold_releases, 0, 1000), "%s N's release, file closed, is lost rc=%d", lap, rc);
    membership(v4, 4);
    mxfs_pal_sleep_ms(1100);            /* it is due again */
    mxfs_dl_inject_residue_delay_ms = 3000;
    tick_hold(N, 0);
    mxfs_pal_sleep_ms(400);             /* N reads the page for it, and finds its own old record there */
    t0 = mxfs_pal_time_ms();
    open_and_give_up(&R, lap);
    mxfs_dl_inject_residue_delay_ms = 0;
    CHECK(mxfs_pal_time_ms() - t0 < 2500, "%s while the old release is still being carried out (%llu ms)", lap,
          (unsigned long long)(mxfs_pal_time_ms() - t0));
    mxfs_pal_sleep_ms(3200);
    settle(N);
    told(lock_async(X, &R, MXFS_LOCK_EX, 25), &R, N, lap);
    node_down(D);
}

static void lap_oldclear(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    struct job *u;

    take(N, &R, lap);
    tick_hold(N, 1);
    u = start_in_gap(N, &R, DO_UNLOCK_CLOSED, &mxfs_dl_inject_rel_gap_ms, 1500, lap);
    open_and_give_up(&R, lap);
    CHECK(!u->done, "%s before the old release is sent for the first time", lap);
    finish(u);
    mxfs_pal_sleep_ms(200);
    tick_hold(N, 0);
    told(lock_async(X, &R, MXFS_LOCK_EX, 25), &R, N, lap);
}

static int a_is_blocked(void *data, mxfs_node_id_t node) { (void)data; return node == A->id; }

/* N holds n files A masters and has them open; A dies and is not recovered; N gives them up */
static void marks_for_a_dead_node(struct mxfs_resource_id *R, int n, const char *lap)
{
    int i, rc = 0;

    for (i = 0; i < n; i++) {
        R[i] = pick(A->id, A->id, i ? R[i - 1].ino + 1 : 1000, NULL);
        take(N, &R[i], lap);
    }
    tick_hold(N, 1);
    node_halt(A);
    N->dlm->recovery_blocked_cb = a_is_blocked;
    for (i = 0; i < n; i++)
        rc |= mxfs_dlm_unlock_open(N->dlm, &R[i], 0, MXFS_TAUTH_OPEN_SET);
    CHECK(rc == 0 && rel_pending_count(N) == n, "%s N keeps %d marks for the dead master's successor (%d) rc=%d", lap, n,
          rel_pending_count(N), rc);
}

static void lap_depart(const char *lap)
{
    struct mxfs_resource_id R[1];
    uint64_t t0;

    marks_for_a_dead_node(R, 1, lap);
    tick_hold(N, 0);
    t0 = mxfs_pal_time_ms();
    mxfs_dlm_release_all(N->dlm);
    CHECK(!mxfs_dlm_relall_unclean(N->dlm), "[fault] %s N leaves cleanly (%llu ms)", lap,
          (unsigned long long)(mxfs_pal_time_ms() - t0));
}

static void lap_behind(const char *lap)
{
    enum { MARKS = 40 };
    struct mxfs_resource_id M[MARKS], R = pick(X->id, X->id, 1000, NULL);
    int rc;

    take(N, &R, lap);
    marks_for_a_dead_node(M, MARKS, lap);
    X->hold_releases = 1;
    rc = mxfs_dlm_unlock(N->dlm, &R);
    CHECK(rc == 0 && wait_until(&X->hold_releases, 0, 1000), "%s N's release of X's file is lost rc=%d", lap, rc);
    X->held_rel = X->held_rel_tail = NULL;
    mxfs_pal_sleep_ms(1200);            /* every one of them is due */
    mxfs_dlm_release_retry_tick(N->dlm);
    mxfs_pal_sleep_ms(300);
    CHECK(rel_pending_count(N) == MARKS, "[fault] %s one pass sends the release X waits for (%d left, %d marks)", lap,
          rel_pending_count(N), MARKS);
}

static void lap_slow(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    struct lock_job *one, *two;
    int asked;

    A->rx_delay_ms = 1500;
    one = lock_async(N, &R, MXFS_LOCK_EX, 9);
    CHECK(lock_wait(one, 6000) && one->rc == 0, "%s N has R rc=%d", lap, one->done ? one->rc : -1);
    lock_finish(one);
    mxfs_dlm_unlock(N->dlm, &R);
    mxfs_pal_sleep_ms(20);
    asked = A->lockreq_rx;
    two = lock_async(N, &R, MXFS_LOCK_EX, 60);
    lock_wait(two, 10000);
    CHECK(two->done && two->rc == 0, "[fault] %s N has R again within 10 s (%s, A handled %d more requests)",
          lap, two->done ? "yes" : "no", A->lockreq_rx - asked);
}

static void lap_older(const char *lap)
{
    struct mxfs_resource_id R = pick(A->id, A->id, 1000, NULL);
    struct lock_job *first, *last, *k;
    uint64_t t0;
    int asked;

    take(X, &R, lap);
    A->rx_delay_ms = 1500;
    first = lock_async(N, &R, MXFS_LOCK_PR, 60);
    mxfs_pal_sleep_ms(100);
    last = lock_async(N, &R, MXFS_LOCK_EX, 60);
    mxfs_pal_sleep_ms(2500);
    mxfs_dlm_unlock(X->dlm, &R);
    CHECK(lock_wait(last, 9000) && last->rc == 0, "%s the request made last is served rc=%d first=%d", lap,
          last->done ? last->rc : -1, first->done);
    mxfs_dlm_unlock(N->dlm, &R);
    asked = A->lockreq_rx;
    t0 = mxfs_pal_time_ms();
    k = lock_async(X, &R, MXFS_LOCK_EX, 60);
    lock_wait(k, 14000);
    CHECK(k->done && k->rc == 0, "[fault] %s X has R again within 14 s (%s after %llu ms, first=%d, A handled %d more requests)",
          lap, k->done ? "yes" : "no", (unsigned long long)(mxfs_pal_time_ms() - t0), first->done, A->lockreq_rx - asked);
    if (!k->done)
        return;
    mxfs_dlm_unlock(X->dlm, &R);        /* the wait that took a new name is served as well */
    CHECK(lock_wait(first, 12000) && first->rc == 0, "%s N's older request has R after that rc=%d", lap,
          first->done ? first->rc : -1);
}

static void lap_attached(const char *lap)
{
    struct mxfs_resource_id R = pick(N->id, N->id, 1000, NULL);
    struct mxfs_dlm_lock_resp no;
    struct lock_job *one, *two;
    uint64_t t0;
    int i;

    take(X, &R, lap);
    one = ask(N, &R, X, lap);           /* granted when X gives R up, and written by another thread than its own */
    mxfs_dl_inject_txn_gap_ms = 600;
    t0 = mxfs_pal_time_ms();
    mxfs_dlm_unlock(X->dlm, &R);
    while (*(volatile unsigned int *)&mxfs_dl_inject_txn_gap_ms && mxfs_pal_time_ms() - t0 < 3000)
        mxfs_pal_sleep_ms(1);
    two = lock_async(N, &R, MXFS_LOCK_EX, 9);
    mxfs_pal_sleep_ms(200);
    CHECK(!one->done && !two->done, "%s both tasks wait for the grant N is writing", lap);
    memset(&no, 0, sizeof(no));
    no.hdr.magic = MXFS_DLM_MAGIC;
    no.hdr.version = MXFS_DLM_VERSION;
    no.hdr.type = MXFS_MSG_LOCK_DENY;
    no.hdr.length = sizeof(no);
    no.hdr.sender = A->id;
    no.hdr.target = N->id;
    no.resource = R;
    no.mode = MXFS_LOCK_NL;
    no.status = MXFS_ERR_REMASTER;
    for (i = 0; i < 2; i++)             /* each answer ends one wait: the first task's too */
        mxfs_dlm_process_remote_grant(N->dlm, &no);
    CHECK(lock_wait(one, 3000) && one->rc == 0, "%s the first task has R rc=%d", lap, one->done ? one->rc : -1);
    CHECK(lock_wait(two, 3000) && two->rc == 0, "[fault] %s the second one has it too rc=%d", lap,
          two->done ? two->rc : -1);
}

int main(int argc, char **argv)
{
    const char *lap;
    int rc;

    if (argc != 3)
        return 2;
    lap = argv[1];
    tl_mktemp("open_mark_test");
    printf("=== open_mark_test %s %s file=%s ===\n", lap, argv[2], tl_path);
    format_region(base, uuid);
    dev = mxfs_pal_bdev_open(tl_path);
    if (!dev) { perror("bdev_open"); return 2; }
    rc = mxfs_tauth_ledger_open(&probe, dev, base, MXFS_TAUTH_REGION_BYTES, uuid, 99, 9999, 63);
    if (rc) { printf("probe open rc=%d\n", rc); return 2; }
    A = node_up(0, 1000, 5001, 1, 1);
    N = node_up(1, 2000, 5002, 2, 1);
    X = node_up(2, 3000, 5003, 3, 1);
    membership(v3, 3);
    mxfs_pal_sleep_ms(50);
    if (!strcmp(lap, "unheld")) lap_unheld(lap);
    else if (!strcmp(lap, "cancel")) lap_cancel(lap);
    else if (!strcmp(lap, "view")) lap_view(lap, 0, 0);
    else if (!strcmp(lap, "own")) lap_view(lap, 1, 0);
    else if (!strcmp(lap, "leftover")) lap_view(lap, 1, 1);
    else if (!strcmp(lap, "batch")) lap_batch(lap);
    else if (!strcmp(lap, "nak")) lap_nak(lap);
    else if (!strcmp(lap, "many")) lap_many(lap, !strcmp(argv[2], "control"));
    else if (!strcmp(lap, "idle")) lap_idle(lap);
    else if (!strcmp(lap, "newer")) lap_newer(lap);
    else if (!strcmp(lap, "flag")) lap_flag(lap);
    else if (!strcmp(lap, "ownlate")) lap_ownlate(lap);
    else if (!strcmp(lap, "oldclear")) lap_oldclear(lap);
    else if (!strcmp(lap, "depart")) lap_depart(lap);
    else if (!strcmp(lap, "behind")) lap_behind(lap);
    else if (!strcmp(lap, "slow")) lap_slow(lap);
    else if (!strcmp(lap, "attached")) lap_attached(lap);
    else if (!strcmp(lap, "older")) lap_older(lap);
    else CHECK(0, "no lap is called %s", lap);
    fflush(stdout);
    unlink(tl_path);
    printf("RESULT %s: %d checks failed\n", tl_fails ? "FAIL" : "PASS", tl_fails);
    fflush(stdout);
    _exit(tl_fails ? 1 : 0);        /* no teardown: the laps end with locks held */
}
