// SPDX-License-Identifier: GPL-2.0
/*
 * rel_list_test.c -- the list of a node's unacknowledged releases (dlm_rel_newest, dlm_rel_pending_add).
 *
 * A release takes its order as the tenure's entry leaves the table and goes on the list a moment later, so releases of
 * one resource can be listed out of their order by tasks that were held up in between.  Whatever the order they come
 * in, the list must keep the newest statement and the newest open mark: an older "closed" behind a newer "open" lets
 * another node free the inode of an open file.
 *
 * The functions are static, so the lock manager's source is compiled into this test (rel_list_test.sh).  Each case
 * lists releases by hand and reads the list.  Exit 0: every check passed.
 *
 * With the argument `departure` it runs a clean departure's wait for its acknowledgements (dlm_relall_wait_acks) over
 * such a list instead, against a stand-in for the master that answers every release at once: refused while its ledger
 * page has not come, else acknowledged.  What the re-sends cost with many releases, and with many pages late, is timed
 * there (dl_relall_refused_by_page); depart_ask_view_test.c has the real master, and few releases.
 */
#include "dlm/dlm.c"
#include <stdio.h>

enum { NONE = MXFS_TAUTH_OPEN_NONE, SET = MXFS_TAUTH_OPEN_SET, CLEAR = MXFS_TAUTH_OPEN_CLEAR, ZERO = MXFS_TAUTH_OPEN_ZERO };

static int fails;
static struct mxfs_dlm_ctx *ctx;
static struct mxfs_resource_id R;

#define CHECK(ok, ...) do { bool good = (ok); fails += !good; printf("  %s ", good ? "ok  " : "FAIL"); \
    printf(__VA_ARGS__); printf("\n"); } while (0)

static void begin(const char *what)
{
    static uint64_t ino = 1000;

    printf("-- %s\n", what);
    memset(&R, 0, sizeof(R));
    R.type = MXFS_LTYPE_INODE;
    R.ino = ino++;
    mxfs_atomic32_set(&ctx->rel_id_next, 100);
}

/* list one release: is it to be sent, and which mark does it carry then (*op)? */
static bool list(uint32_t order, uint64_t name, uint64_t upto, bool tenure, int *op)
{
    return dlm_rel_pending_add(ctx, 2, &R, order, order, 0, 0, 0, MXFS_LOCK_EX, op, tenure, name, upto, NULL);
}

static struct mxfs_dlm_pending_release *listed(uint32_t order)
{
    struct mxfs_dlm_pending_release *pr;

    for (pr = ctx->rel_pending; pr; pr = pr->next)
        if (resource_equal(&pr->resource, &R) && pr->grant_gen == order)    /* list() gives each its order as generation */
            return pr;
    return NULL;
}

static int count(void)
{
    struct mxfs_dlm_pending_release *pr;
    int n = 0;

    for (pr = ctx->rel_pending; pr; pr = pr->next)
        n += resource_equal(&pr->resource, &R);
    return n;
}

#define PAGES 8192
static uint64_t come_ms[PAGES];         /* when the stand-in has the page; 0: no release is on it */
static bool early[PAGES];               /* pages whose last acknowledgement early_ms notes */
static uint64_t early_ms, t_begin, acks_ms;
static int sends, refusals, listed_n;

static void answer(const struct mxfs_resource_id *res, uint32_t rel_id, int status)
{
    struct mxfs_dlm_release_ack a;

    memset(&a, 0, sizeof(a));
    a.hdr.sender = 2;
    a.resource = *res;
    a.rel_id = rel_id;
    a.status = status;
    mxfs_dlm_process_release_ack(ctx, &a);
}

static int stand_in(struct mxfs_dlm_ctx *c, mxfs_node_id_t to, const void *msg, size_t len)
{
    const struct mxfs_dlm_lock_release *rel = msg;
    uint32_t p = dlm_res_page(c, &rel->resource);
    uint64_t now = mxfs_pal_time_ms();
    bool here = now >= come_ms[p];

    (void)to;
    (void)len;
    sends++;
    refusals += !here;
    if (here && early[p])
        early_ms = now;
    answer(&rel->resource, rel->rel_id, here ? MXFS_OK : MXFS_ERR_REMASTER);
    return 0;
}

/* n releases, as sent, on a page that has none yet; the master has it from `ms` on.  refuse: they have been answered
 * with a refusal.  *ino: where to look for the page's inodes, and for the next one's afterwards.  Returns the page. */
static uint32_t put_page(uint64_t *ino, uint64_t ms, int n, bool refuse, bool kept)
{
    struct mxfs_dlm_pending_release *mine;
    struct mxfs_resource_id r;
    uint32_t p;
    int i, op;

    memset(&r, 0, sizeof(r));
    r.type = MXFS_LTYPE_INODE;
    for (r.ino = *ino; come_ms[p = dlm_res_page(ctx, &r)]; r.ino += MXFS_TAUTH_INO_SHARD)
        ;
    *ino = r.ino + MXFS_TAUTH_INO_SHARD;
    come_ms[p] = ms;
    for (i = 0; i < n; i++, r.ino++) {
        uint32_t id = dlm_next_id(&ctx->rel_id_next);

        op = NONE;
        ctx->relall_active = !kept;     /* as release-all lists them: without a look at older ones */
        dlm_rel_pending_add(ctx, 2, &r, id, id, 0, 0, 0, MXFS_LOCK_EX, &op, true, 0, 0, &mine);
        ctx->relall_active = false;
        if (kept)
            dlm_rel_mark_kept(ctx, mine);
        else
            dlm_rel_let_go(ctx, mine);
        if (refuse)
            answer(&r, id, MXFS_ERR_REMASTER);
        listed_n++;
    }
    return p;
}

static void fresh(const char *what)
{
    printf("-- departure: %s\n", what);
    while (ctx->rel_pending)
        dlm_rel_pending_free(dlm_rel_pending_drop(ctx, &ctx->rel_pending));
    memset(come_ms, 0, sizeof(come_ms));
    memset(early, 0, sizeof(early));
    early_ms = 0;
    sends = refusals = listed_n = 0;
    t_begin = mxfs_pal_time_ms();
}

/* the receive thread: everything on the list is acknowledged, in its order */
static void ack_all(void *arg)
{
    struct mxfs_resource_id *res = malloc(sizeof(*res) * listed_n);
    uint32_t *id = malloc(sizeof(*id) * listed_n);
    struct mxfs_dlm_pending_release *pr;
    uint64_t t0;
    int n = 0, i;

    (void)arg;
    mxfs_pal_mutex_lock(ctx->rel_lock);
    for (pr = ctx->rel_pending; pr; pr = pr->next, n++) {
        res[n] = pr->resource;
        id[n] = pr->rel_id;
    }
    mxfs_pal_mutex_unlock(ctx->rel_lock);
    mxfs_pal_sleep_ms(50);
    t0 = mxfs_pal_time_ms();
    for (i = 0; i < n; i++)
        answer(&res[i], id[i], MXFS_OK);
    acks_ms = mxfs_pal_time_ms() - t0;
    free(res);
    free(id);
}

/* releases kept for a dead master's successor come on the list while the wait runs, and are refused */
static void kept_later(void *arg)
{
    uint64_t ino = 1 << 24;
    int i;

    (void)arg;
    mxfs_pal_sleep_ms(200);
    for (i = 0; i < 64; i++)
        put_page(&ino, t_begin + 700, 1, true, true);
}

static void departure(void)
{
    mxfs_node_id_t view[1] = { 2 };
    mxfs_thread_t *t;
    uint64_t ino, ms;
    int i, left;

    mxfs_dlm_set_ledger_geometry(ctx, PAGES, 7, MXFS_TAUTH_HASH_VERSION);
    mxfs_dlm_update_active_nodes(ctx, view, 1);
    ctx->send_cb = stand_in;

    fresh("many releases, none refused: what an acknowledgement costs");
    for (ino = 8, i = 0; i < 6000; i++)
        put_page(&ino, 1, 8, false, false);
    t = mxfs_pal_thread_create(ack_all, NULL);
    left = dlm_relall_wait_acks(ctx, "test");
    mxfs_pal_thread_join(t);
    CHECK(left == 0 && sends == 0 && acks_ms < 1000, "%d are acknowledged in %llu ms, %d left, %d sent again", listed_n,
          (unsigned long long)acks_ms, left, sends);

    fresh("once a page has come its releases go at once");
    for (ino = 8, i = 0; i < 200; i++)
        put_page(&ino, t_begin + 500, 8, true, false);
    left = dlm_relall_wait_acks(ctx, "test");
    ms = mxfs_pal_time_ms() - t_begin;
    CHECK(left == 0 && ms >= 500 && ms < 1400, "%d releases of 200 pages that come at 500 ms: the wait ends at %llu ms",
          listed_n, (unsigned long long)ms);
    CHECK(sends <= listed_n + 1000 && refusals <= 1000, "%d are sent again, %d of them refused", sends, refusals);

    fresh("400 late pages at the head of the list, and 50 behind them that are there");
    for (ino = 8, i = 0; i < 400; i++)
        put_page(&ino, t_begin + 3000, 1, true, false);
    for (i = 0; i < 50; i++)
        early[put_page(&ino, t_begin, 1, true, false)] = true;
    left = dlm_relall_wait_acks(ctx, "test");
    CHECK(left == 0 && early_ms && early_ms - t_begin < 1500,
          "the 50 are done after %lld ms, the wait after %llu ms, %d left", early_ms ? (long long)(early_ms - t_begin) : -1LL,
          (unsigned long long)(mxfs_pal_time_ms() - t_begin), left);

    fresh("64 kept releases that are refused while the wait runs");
    for (ino = 8, i = 0; i < 40; i++)
        put_page(&ino, t_begin + 700, 1, true, false);
    t = mxfs_pal_thread_create(kept_later, NULL);
    left = dlm_relall_wait_acks(ctx, "test");
    mxfs_pal_thread_join(t);
    CHECK(left == 0 && listed_n == 104 && !ctx->rel_pending, "all %d are acknowledged after %llu ms, %d left", listed_n,
          (unsigned long long)(mxfs_pal_time_ms() - t_begin), left);
}

int main(int argc, char **argv)
{
    struct mxfs_dlm_pending_release *pr;
    int op;

    ctx = mxfs_dlm_create(1);
    if (!ctx)
        return 2;
    if (argc > 1 && !strcmp(argv[1], "departure")) {
        departure();
        printf("RESULT %s: %d checks failed\n", fails ? "FAIL" : "PASS", fails);
        return fails != 0;
    }

    begin("the next tenure's release takes the older one off the list, and its mark with it");
    op = SET;   CHECK(list(10, 5, 5, true, &op) && op == SET, "tenure 5 states: open");
    op = NONE;  CHECK(list(12, 6, 6, true, &op) && op == SET, "tenure 6 states nothing and carries 5's mark (%d)", op);
    CHECK(count() == 1 && (pr = listed(12)) && pr->open_op == SET, "one release is left, with the mark");

    begin("a mark the newer release states itself stands");
    op = SET;   list(10, 5, 5, true, &op);
    op = CLEAR; CHECK(list(12, 6, 6, true, &op) && op == CLEAR && count() == 1, "tenure 6 states: closed (%d)", op);

    begin("'freed' is handed on as 'closed here'");
    op = ZERO;  list(10, 5, 5, true, &op);
    op = NONE;  CHECK(list(12, 6, 6, true, &op) && op == CLEAR, "tenure 6 carries mark %d", op);

    begin("of two older marks the newer counts, whatever their place in the list");
    op = CLEAR; list(10, 5, 5, false, &op);
    op = SET;   list(9, 4, 4, false, &op);
    op = NONE;  CHECK(list(12, 6, 6, true, &op) && op == CLEAR, "tenure 6 carries tenure 5's mark (%d)", op);

    begin("an older release that comes late is not sent behind a newer one");
    op = SET;   list(12, 6, 6, true, &op);
    op = CLEAR; CHECK(!list(10, 5, 5, true, &op), "tenure 5 (closed) is refused beside tenure 6 (open)");
    CHECK(count() == 1 && (pr = listed(12)) && pr->open_op == SET && pr->rel_id == 12, "and 6 is untouched");

    begin("its mark goes to the newer one if that states none");
    op = NONE;  list(12, 6, 6, true, &op);
    op = SET;   CHECK(!list(10, 5, 5, true, &op), "tenure 5 (open) is refused beside tenure 6 (no mark)");
    CHECK(count() == 1 && (pr = listed(12)) && pr->open_op == SET && pr->rel_id != 12 && pr->sent_ms == 0,
          "6 carries the mark now and is sent again under a new number");

    begin("three tasks: 5 closed, a refused grant without a mark, 6 open; listed 6, refused, 5");
    op = SET;   list(12, 6, 6, true, &op);
    op = NONE;  list(11, 0, 5, false, &op);
    op = CLEAR; CHECK(!list(10, 5, 5, true, &op), "tenure 5 is not sent");
    for (pr = ctx->rel_pending; pr; pr = pr->next)
        if (resource_equal(&pr->resource, &R))
            CHECK(pr->open_op != CLEAR, "release %u on the list does not say closed (%d)", pr->grant_gen, pr->open_op);
    CHECK((pr = listed(12)) && pr->open_op == SET, "tenure 6's says open");

    begin("a release its sender still has in hand is taken off the list by a later tenure's");
    {
        struct mxfs_dlm_pending_release *mine = NULL;

        op = CLEAR;
        CHECK(dlm_rel_pending_add(ctx, 2, &R, 10, 10, 0, 0, 0, MXFS_LOCK_EX, &op, true, 5, 5, &mine) && mine &&
              mine->held && !mine->gone, "tenure 5 (closed) is listed and in hand");
        op = SET;   CHECK(list(12, 6, 6, true, &op) && op == SET, "tenure 6 states: open (%d)", op);
        CHECK(mine->gone && count() == 1 && listed(12), "5 is off the list, and its sender knows");
        CHECK(dlm_rel_first_send(ctx, 2, mine) == 0 && !mine->sending, "and does not send it");
        dlm_rel_let_go(ctx, mine);
    }

    begin("a tenure without a name is covered as well");
    op = SET;   list(12, 6, 6, true, &op);
    op = CLEAR; CHECK(!list(10, 0, 5, true, &op), "it is not sent behind tenure 6");
    CHECK(count() == 1, "one release is left (%d)", count());

    begin("a grant given back unused does not end a tenure above its statement, but carries its mark");
    op = SET;   list(10, 5, 5, true, &op);
    op = NONE;  CHECK(list(11, 0, 4, false, &op) && op == SET, "it goes out and says open (%d)", op);
    CHECK((pr = listed(10)) && pr->open_op == SET, "tenure 5's release stays on the list with its mark");

    begin("a grant for a tenure that has ended does not answer an older wait");
    {
        uint64_t old = dlm_acq_begin(ctx, &R, MXFS_LOCK_PR, NULL, NULL, false);
        uint64_t mine = dlm_acq_begin(ctx, &R, MXFS_LOCK_EX, NULL, NULL, false);

        dlm_acq_name_ended(ctx, &R, mine);
        CHECK(old < mine && dlm_grant_wanted(ctx, &R, mine), "wanted while the wait of that name stands");
        dlm_acq_end(ctx, &R, MXFS_LOCK_EX, 1);
        dlm_acq_name_ended(ctx, &R, mine);
        CHECK(!dlm_grant_wanted(ctx, &R, mine), "not by the older wait once the tenure is over");
        CHECK(dlm_grant_wanted(ctx, &R, old), "which takes one of its own");
        dlm_acq_end(ctx, &R, MXFS_LOCK_PR, 1);
    }

    printf("RESULT %s: %d checks failed\n", fails ? "FAIL" : "PASS", fails);
    return fails != 0;
}
