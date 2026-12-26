// SPDX-License-Identifier: GPL-2.0
/*
 * Copyright (c) 2019 Christoph Hellwig.
 */
#include "xfs_platform.h"
#include "../pal.h"	/* mxfs_pal_mp_sync_wait (mp_abandoned_fence) */

static inline unsigned int bio_max_vecs(unsigned int count)
{
	return bio_max_segs(howmany(count, PAGE_SIZE));
}

int
xfs_rw_bdev(
	struct block_device	*bdev,
	sector_t		sector,
	unsigned int		count,
	char			*data,
	enum req_op		op)

{
	unsigned int		done = 0, added;
	int			error;
	struct bio		*bio;

	op |= REQ_META | REQ_SYNC;
	if (!is_vmalloc_addr(data)) {
		error = bdev_rw_virt(bdev, sector, data, count, op);
		/* a write here (log recovery, including a survivor replaying a dead
		 * peer's log) waits out the abandoned-write fence like the module's
		 * other synchronous writes (mp_abandoned_fence, pal/linux/kern.c) */
		if (op_is_write(op)) {
			int fw = mxfs_pal_mp_sync_wait(bdev);

			if (!error)
				error = fw;
		}
		return error;
	}

	bio = bio_alloc(bdev, bio_max_vecs(count), op, GFP_KERNEL);
	bio->bi_iter.bi_sector = sector;

	do {
		added = bio_add_vmalloc_chunk(bio, data + done, count - done);
		if (!added) {
			struct bio	*prev = bio;

			bio = bio_alloc(prev->bi_bdev,
					bio_max_vecs(count - done),
					prev->bi_opf, GFP_KERNEL);
			bio->bi_iter.bi_sector = bio_end_sector(prev);
			bio_chain(prev, bio);
			submit_bio(prev);
		}
		done += added;
	} while (done < count);

	error = submit_bio_wait(bio);
	bio_put(bio);
	if (op_is_write(op)) {
		int fw = mxfs_pal_mp_sync_wait(bdev);	/* (as above) */

		if (!error)
			error = fw;
	}

	if (op == REQ_OP_READ)
		invalidate_kernel_vmap_range(data, count);
	return error;
}
