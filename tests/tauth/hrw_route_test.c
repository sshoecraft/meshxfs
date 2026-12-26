// SPDX-License-Identifier: GPL-2.0
/*
 * hrw_route_test — what dl_page_master_hrw changes about which member masters
 * a resource (dlm/dlm.c dlm_pick_master), read through the engine's own
 * routing call (mxfs_dlm_resource_master) on real engine contexts.
 *
 * D-3PLUS-NODE-SURVIVOR-STALL-OVER-30S-WHEN-THE-REPLAYERS-STORAGE-IS-SLOW: at
 * four nodes, one death re-homed most of the SURVIVORS' pages (page % n over
 * the sorted view), and each re-homed page in use was a durable hand-off its
 * requests parked behind.  Rendezvous choice must move only the dead member's.
 *
 * For a fixed set of NRES inode resources, with the switch on (ctx field
 * page_master_hrw, which mxfs_dlm_create reads from the parameter):
 *   1  dropping any one of four members re-homes no resource another member
 *      mastered, and every resource the dropped member mastered lands on a
 *      member still in the view;
 *   2  the dropped member's pages spread over all three survivors (each takes
 *      27-40% of them; one third is about 176 of ~529, sd ~11);
 *   3  adding a fifth member re-homes resources only to the newcomer, and it
 *      takes 12-28% of them (1/5 = 20%);
 *   4  every member's context routes every resource identically whatever the
 *      order the view list was given in and whichever node it is;
 *   5  each of four members masters 22-28% of the distinct pages the
 *      resources route to (a quarter of ~2115 is ~529, sd ~20);
 *   6  the view signature differs from the modulo one over the same list, so
 *      members that choose differently never confirm each other's view.
 * The modulo control (switch off) is measured on the same resources and its
 * re-homed share is printed: it must re-home some survivors' resources
 *   7  (more than 30% of the non-dropped members' resources), or this test is
 *      not exercising what the switch changes.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dlm/dlm.h"
#include "mxfs/mxfs_tauth.h"

#define NRES 20000

/* the ledger page a resource routes to under a context's default geometry
 * (no ledger attached: MXFS_TAUTH_NPAGES pages, seed 0, routing version 1);
 * balance is judged over distinct pages, the unit a master owns */
static uint32_t page_of(const struct mxfs_resource_id *r)
{
	return mxfs_tauth_home_page(mxfs_tauth_route_hash(r, 0, 0), MXFS_TAUTH_NPAGES);
}

static unsigned char seen[MXFS_TAUTH_NPAGES];

static int fails;

#define CHECK(cond, ...) do { \
	if (cond) { printf("  PASS "); printf(__VA_ARGS__); printf("\n"); } \
	else { printf("  FAIL "); printf(__VA_ARGS__); printf("\n"); fails++; } \
} while (0)

static struct mxfs_resource_id res_of(int i)
{
	struct mxfs_resource_id r;

	memset(&r, 0, sizeof(r));
	r.volume = 0x5eed;
	r.ino = 128 + (uint64_t)i * 64;
	r.type = MXFS_LTYPE_INODE;
	return r;
}

static struct mxfs_dlm_ctx *ctx_with(mxfs_node_id_t local, bool hrw,
				     const mxfs_node_id_t *view, int n)
{
	struct mxfs_dlm_ctx *c = mxfs_dlm_create(local);

	if (!c) {
		printf("  FAIL mxfs_dlm_create\n");
		exit(2);
	}
	c->page_master_hrw = hrw;
	mxfs_dlm_update_active_nodes(c, view, n);
	return c;
}

static void masters(struct mxfs_dlm_ctx *c, mxfs_node_id_t *out)
{
	int i;

	for (i = 0; i < NRES; i++) {
		struct mxfs_resource_id r = res_of(i);

		out[i] = mxfs_dlm_resource_master(c, &r);
	}
}

static int idx_of(const mxfs_node_id_t *v, int n, mxfs_node_id_t id)
{
	int i;

	for (i = 0; i < n; i++)
		if (v[i] == id)
			return i;
	return -1;
}

int main(void)
{
	/* the identities of lapq_rrc3w2's four nodes, and a fifth */
	static const mxfs_node_id_t four[4] = { 3724466644u, 3927357639u, 1296284410u, 63097201u };
	static const mxfs_node_id_t five[5] = { 3724466644u, 3927357639u, 1296284410u, 63097201u,
						 2210987321u };
	static mxfs_node_id_t m4[NRES], m3[NRES], m5[NRES], other[NRES];
	struct mxfs_dlm_ctx *c4, *c3, *c5;
	int d, i, k;

	printf("=== hrw_route_test nres=%d ===\n", NRES);

	for (int hrw = 1; hrw >= 0; hrw--) {
		double worst_live_moved = 0, min_live_moved = 1;

		c4 = ctx_with(four[0], hrw, four, 4);
		masters(c4, m4);
		if (hrw) {
			int per[4] = { 0 }, pages = 0;

			memset(seen, 0, sizeof(seen));
			for (i = 0; i < NRES; i++) {
				struct mxfs_resource_id r = res_of(i);
				uint32_t p = page_of(&r);

				if (seen[p])
					continue;
				seen[p] = 1;
				pages++;
				k = idx_of(four, 4, m4[i]);
				if (k >= 0)
					per[k]++;
			}
			for (k = 0; k < 4; k++)
				CHECK(per[k] * 100 >= pages * 22 && per[k] * 100 <= pages * 28,
				      "5 member %u masters %d of %d distinct pages (%.1f%%)", four[k],
				      per[k], pages, 100.0 * per[k] / pages);
		}
		for (d = 0; d < 4; d++) {
			mxfs_node_id_t three[3];
			int n3 = 0, live_moved = 0, live_total = 0, dead_total = 0, dead_lost = 0;
			int got[4] = { 0 }, gotp[4] = { 0 }, dead_pages = 0;

			for (k = 0; k < 4; k++)
				if (k != d)
					three[n3++] = four[k];
			c3 = ctx_with(three[0], hrw, three, 3);
			masters(c3, m3);
			memset(seen, 0, sizeof(seen));
			for (i = 0; i < NRES; i++) {
				if (m4[i] == four[d]) {
					struct mxfs_resource_id r = res_of(i);
					uint32_t p = page_of(&r);

					dead_total++;
					k = idx_of(four, 4, m3[i]);
					if (k < 0 || k == d) {
						dead_lost++;
					} else {
						got[k]++;
						if (!seen[p]) {
							seen[p] = 1;
							gotp[k]++;
							dead_pages++;
						}
					}
				} else {
					live_total++;
					if (m3[i] != m4[i])
						live_moved++;
				}
			}
			printf("  INFO hrw=%d drop %u: survivors' resources re-homed %d of %d (%.1f%%); "
			       "dropped member's %d -> %d/%d/%d/%d\n", hrw, four[d], live_moved, live_total,
			       100.0 * live_moved / (live_total ? live_total : 1), dead_total,
			       got[0], got[1], got[2], got[3]);
			if (live_total) {
				double f = (double)live_moved / live_total;

				if (f > worst_live_moved)
					worst_live_moved = f;
				if (f < min_live_moved)
					min_live_moved = f;
			}
			if (hrw) {
				CHECK(live_moved == 0 && dead_lost == 0,
				      "1 drop %u: no survivor's resource re-homed (%d), none of the dropped "
				      "member's left unmastered (%d)", four[d], live_moved, dead_lost);
				for (k = 0; k < 4; k++)
					if (k != d)
						CHECK(gotp[k] * 100 >= dead_pages * 27 &&
						      gotp[k] * 100 <= dead_pages * 40,
						      "2 drop %u: survivor %u takes %d of the dropped member's %d "
						      "pages (%d of its %d resources)", four[d], four[k], gotp[k],
						      dead_pages, got[k], dead_total);
			}
			mxfs_dlm_destroy(c3);
		}
		if (hrw) {
			int moved = 0, to_new = 0;
			mxfs_node_id_t shuffled[4] = { four[2], four[0], four[3], four[1] };
			int diff = 0;

			c5 = ctx_with(five[4], hrw, five, 5);
			masters(c5, m5);
			for (i = 0; i < NRES; i++)
				if (m5[i] != m4[i]) {
					moved++;
					if (m5[i] == five[4])
						to_new++;
				}
			CHECK(moved == to_new && moved >= NRES * 12 / 100 && moved <= NRES * 28 / 100,
			      "3 add %u: %d re-homed, %d of them to the newcomer (%.1f%%)", five[4], moved,
			      to_new, 100.0 * moved / NRES);
			mxfs_dlm_destroy(c5);

			for (k = 1; k < 4; k++) {
				struct mxfs_dlm_ctx *ck = ctx_with(four[k], hrw, shuffled, 4);

				masters(ck, other);
				for (i = 0; i < NRES; i++)
					if (other[i] != m4[i])
						diff++;
				mxfs_dlm_destroy(ck);
			}
			CHECK(diff == 0, "4 three other members, view given in another order: %d "
			      "resources routed differently", diff);
			{
				struct mxfs_dlm_ctx *cm = ctx_with(four[0], false, four, 4);

				CHECK(cm->my_view_hash != c4->my_view_hash &&
				      cm->my_view_count == c4->my_view_count,
				      "6 view signature hrw=%#llx modulo=%#llx over the same list",
				      (unsigned long long)c4->my_view_hash,
				      (unsigned long long)cm->my_view_hash);
				mxfs_dlm_destroy(cm);
			}
		} else {
			printf("  INFO modulo control: survivors' resources re-homed %.1f%%..%.1f%% "
			       "across the four drops\n", 100.0 * min_live_moved, 100.0 * worst_live_moved);
			CHECK(min_live_moved > 0.30,
			      "7 the modulo control re-homes survivors' resources (min %.1f%%)",
			      100.0 * min_live_moved);
		}
		mxfs_dlm_destroy(c4);
	}
	printf("=== hrw_route_test RESULT %s fails=%d ===\n", fails ? "FAIL" : "PASS", fails);
	return fails ? 1 : 0;
}
