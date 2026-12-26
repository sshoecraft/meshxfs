/*
 * prledger_crc_test — the PR registrant ledger's entry CRC, computed by
 * dlm/prledger.c's mxfs_prledger_entry_crc, against the computation every
 * ledger on disk was sealed with: the whole 512-byte entry copied, its crc32c
 * field zeroed, the CRC taken over the copy and then over the index.
 *
 * Why it exists: the CRC must stay bit-identical whatever way the code
 * computes it, or every ledger entry already on a LUN reads as invalid
 * (mxfs_prledger_entry_valid) and its registrant's key becomes unattributed.
 * D-617-BUILD-WARNS-FOUR-STACK-FRAMES-OVER-THE-KERNELS-1024-BYTE-LIMIT moves
 * the computation off a stack copy of the entry; this is what proves the
 * value did not move with it.
 *
 * Checks, over N random entries (random bytes everywhere, the crc32c field
 * included) and random indices:
 *   SAME     mxfs_prledger_entry_crc == the reference computation
 *   FIELD    the crc32c field's own contents do not change the CRC
 *   FLIP     one flipped bit outside the field always changes it (the check
 *            can see a difference: the sensitivity control)
 *   INDEX    the index is covered: idx+1 changes it
 *   VALID    an entry sealed with mxfs_prledger_entry_crc is valid at its
 *            own index and invalid at the next
 * Exit 0 only when every count of a failure is 0.
 *
 * Build and run: tests/prledger_crc_test.sh [N]
 *
 * SPDX-License-Identifier: GPL-2.0
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#include "dlm/prledger.h"

/* The pre-change computation, verbatim (dlm/prledger.c before 0.90.138's
 * frame fix). */
static uint32_t ref_crc(const struct mxfs_prledger_entry *e, uint32_t idx)
{
	struct mxfs_prledger_entry t = *e;
	uint32_t c;

	t.crc32c = 0;
	c = mxfs_pal_crc32c(~0U, &t, sizeof(t));
	return mxfs_pal_crc32c(c, &idx, sizeof(idx));
}

static uint64_t rng = 0x9E3779B97F4A7C15ULL;

static uint64_t next64(void)
{
	/* xorshift64*: deterministic, so a failure reproduces from N alone */
	rng ^= rng >> 12;
	rng ^= rng << 25;
	rng ^= rng >> 27;
	return rng * 0x2545F4914F6CDD1DULL;
}

static void fill(struct mxfs_prledger_entry *e)
{
	uint8_t *p = (uint8_t *)e;
	size_t i;

	for (i = 0; i < sizeof(*e); i++)
		p[i] = (uint8_t)next64();
}

int main(int argc, char **argv)
{
	unsigned long n = argc > 1 ? strtoul(argv[1], NULL, 0) : 200000;
	const size_t at = offsetof(struct mxfs_prledger_entry, crc32c);
	const size_t past = at + sizeof(uint32_t);
	unsigned long same_bad = 0, field_bad = 0, flip_bad = 0;
	unsigned long index_bad = 0, valid_bad = 0, i;
	struct mxfs_prledger_entry e, f;

	for (i = 0; i < n; i++) {
		uint32_t idx = (uint32_t)next64() % MXFS_PRLEDGER_ENTRIES;
		uint32_t want, got, bit;
		size_t byte;

		fill(&e);
		want = ref_crc(&e, idx);
		got = mxfs_prledger_entry_crc(&e, idx);
		if (got != want) {
			if (same_bad++ < 5)
				fprintf(stderr, "SAME mismatch sample=%lu idx=%u got=0x%08x want=0x%08x\n",
					i, idx, got, want);
		}

		f = e;
		f.crc32c ^= (uint32_t)next64() | 1u;
		if (mxfs_prledger_entry_crc(&f, idx) != got)
			field_bad++;

		f = e;
		do {
			byte = (size_t)(next64() % sizeof(f));
		} while (byte >= at && byte < past);
		bit = (uint32_t)(next64() % 8);
		((uint8_t *)&f)[byte] ^= (uint8_t)(1u << bit);
		if (mxfs_prledger_entry_crc(&f, idx) == got)
			flip_bad++;

		if (mxfs_prledger_entry_crc(&e, idx + 1) == got)
			index_bad++;

		f = e;
		f.magic = MXFS_PRLEDGER_MAGIC;
		f.ver = MXFS_PRLEDGER_VERSION;
		f.state = MXFS_PRLEDGER_REGISTERED;
		f.crc32c = mxfs_prledger_entry_crc(&f, idx);
		if (!mxfs_prledger_entry_valid(&f, idx) ||
		    mxfs_prledger_entry_valid(&f, idx + 1))
			valid_bad++;
	}

	printf("RESULT: %s samples=%lu same_bad=%lu field_bad=%lu flip_bad=%lu index_bad=%lu valid_bad=%lu (crc32c field at %zu..%zu of %zu)\n",
	       (same_bad | field_bad | flip_bad | index_bad | valid_bad) ? "FAIL" : "PASS",
	       n, same_bad, field_bad, flip_bad, index_bad, valid_bad,
	       at, past, sizeof(e));
	return (same_bad | field_bad | flip_bad | index_bad | valid_bad) ? 1 : 0;
}
