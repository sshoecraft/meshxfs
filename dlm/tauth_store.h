/* SPDX-License-Identifier: GPL-2.0 */
/*
 * MXFS TCP durable-authority ledger — the SHADOW-PAGE STORE
 * (docs/tcp-authority-ledger.md step 2; layout in include/mxfs/mxfs_tauth.h).
 *
 * Kernel and usermode (pal/linux/user.c) — the only dependencies are the
 * PAL block-device calls, mxfs_pal_crc32c and mxfs_pal_alloc.  No policy
 * lives here: the store knows pages, copies, sequence numbers and crcs; the
 * authority protocol (step 3+) owns the entries.
 *
 * Contract:
 *   read   both copies are read and validated; the highest valid committed
 *          seq wins.  No valid copy => -EUCLEAN: the page is UNKNOWN and the
 *          caller MUST fail closed (never "free").  I/O failure => -EIO.
 *   write  the caller supplies the full page image with its entries; the
 *          store stamps seq = highest valid seq on the platter + 1, writes
 *          the copy that does NOT hold that highest seq (so the only valid
 *          copy is never overwritten), FUA + flush, then re-reads the copy
 *          it wrote and requires it to validate.  Only after that does the
 *          transition count as durable (invariant 1: durable-before-deliver
 *          is the caller's job, built on this return).
 *   Every I/O is one whole 4 KiB page (sector-aligned: the PAL trap).
 */
#ifndef MXFS_TAUTH_STORE_H
#define MXFS_TAUTH_STORE_H

#include "../pal/pal.h"
#include "../include/mxfs/mxfs_tauth.h"

struct mxfs_tauth_store {
    mxfs_bdev_t    *dev;
    uint64_t        base;           /* tauth_offset from the envelope */
    uint64_t        size;
    uint32_t        npages;         /* from the region header (v2 geometry) */
    uint64_t        hash_seed;      /* from the region header */
    uint16_t        hash_version;   /* from the region header: the routing */
    uint32_t        fs_gen;
    uint8_t         fs_uuid[16];
    uint32_t        local_node;     /* stamped into page headers */
    uint64_t        local_inc;
    /* counters (forensic, read by the unit test and P-lines) */
    uint64_t        reads, writes, torn_seen, repairs, unknown,
                    conflicts, lost_races;   /* step 4 */
    /* (D-0347, conditional commit) */
    uint64_t        stale_bases,    /* write refused: the platter moved past
                                     * the image the caller patched */
                    ticket_busy,    /* spare copy under a LIVE ticket */
                    ticket_takeovers, /* abandoned ticket of a fenced writer */
                    ticket_resumes, /* our own abandoned ticket */
                    stolen,         /* publish CAW lost: protocol/fencing fault */
                    superseded,     /* readback shows a later commit: ours landed */
                    span_commits,   /* single commits made in one swap (span_commit) */
                    target_refused; /* a write bounced RESERVATION CONFLICT:
                                     * this initiator's key is off the LUN.  A
                                     * bulk pass stops when this moves, rather
                                     * than send one refused command per page
                                     * until the heartbeat closes the authority */
    /* (D-0349 instrumented): per-phase commit cost in MICROseconds — totals +
     * max (a phase is sub-millisecond: whole milliseconds averaged to 0) */
    uint64_t        ph_ticket_us, ph_ticket_max_us, ph_body_us, ph_body_max_us,
                    ph_publish_us, ph_publish_max_us, ph_flush_us, ph_flush_max_us,
                    ph_read_us, ph_read_max_us, ph_commits,
                    /* the commit's read-back (step 6), timed apart: it was
                     * the untimed remainder of a commit's wall */
                    ph_verify_us, ph_verify_max_us;
    uint64_t        nonce_state;                /* write_nonce generator */
    /*
     * Every swap's target write and every FUA write on this device is durable
     * on every replica when it completes, so a flush after one adds nothing.
     * Set by the mount for a DRBD device (dlm/v5_mount.c): the emulated swap
     * writes its target with FUA (pal/linux/drbd.c), DRBD replicates a FUA
     * write as DP_FUA and completes it once the peer's disk holds it, and an
     * empty flush there completes on the LOCAL flush alone
     * (mxfs_pal_bdev_write_scatter_fua says why), so the commit's three
     * flushes cost a local cache flush each, under guest load up to tens of
     * ms, and made nothing durable that was not already.  Off everywhere
     * else: a SCSI target may drop FUA (the LIO trap), and there the flushes
     * are the durability.
     */
    bool            fua_durable;
    /*
     * Commit a single page in ONE swap that compares the spare copy and
     * writes the whole image (mxfs_pal_bdev_compare_and_write_span), instead
     * of ticket swap, body and publish swap.  The ticket exists for a SCSI
     * target whose COMPARE AND WRITE covers one sector (LIO's default), so
     * the body has to land outside any swap and the copy has to read as
     * invalid meanwhile.  Where every swap is emulated (the DRBD attachment),
     * one swap compares the spare's sector 0 and writes the page; a SCSI
     * target whose Block Limits page allows a page in one COMPARE AND WRITE
     * compares the whole spare copy as step 1 read it.  A copy torn by a
     * crash mid-write fails its CRC, leaving the other copy the truth, as an
     * abandoned ticket does.  Mutual exclusion is a compare that covers the
     * sector the ticket swap compares: whoever changes the spare first wins,
     * and a live ticket of an older writer still answers -EBUSY from step 2.
     * Set by the mount; each commit takes the swap only while the PAL answers
     * that the device can (mxfs_pal_bdev_span_swap_ok: every emulated swap; a
     * SCSI target that allows the length while caw_span is on).  Cleared by a
     * commit answered -EOPNOTSUPP by a device that still answers that it can.
     * A batched commit (page_write_many, the group commit) keeps the ticket
     * protocol, except on a page_swap_only store.
     */
    bool            span_commit;
    /*
     * The device's logical block is larger than the ticket's 512-byte sector
     * (a 4Kn LUN, DRBD over 4Kn disks; set by the mount from the volume's
     * block size).  The ledger is a page region there (docs/4kn-support.md):
     * a page is one block, so the ticket protocol cannot run on it.  Its
     * ticket swap compares [the spare's first 512 bytes][zero tail] against
     * the whole block (the PAL's record rule) and miscompares on every spare
     * whose bytes 512..4095 hold any entry -- answered -ESTALE, the "platter
     * moved" result -- and on a spare whose tail IS zero (a page using only
     * its first entries) the swap lands and the body write of sectors 1..7,
     * part of a block, is refused, leaving this incarnation's ticket on the
     * spare.  Measured on 4, 8 and 16-node TCP boards on a 4096-byte LUN:
     * the recovery completion's batched purge refused every page of its first
     * batch on every attempt (D-4TCP4K-ROOT-PARKED-AFTER-CRASH-AUDIT-UMOUNT-
     * HUNG-90S), so the recovery was never published.  With
     * mxfs_tauth_page_swap_batch on, every commit on such a store is the
     * single commit's one-swap page commit, a batched one included.  A commit
     * that still cannot be one swap (the device cannot write a page in one
     * swap now, or the batch switch is off) is refused -EOPNOTSUPP before the
     * ticket protocol starts, with mxfs_tauth_page_ticket_refuse on.
     */
    bool            page_swap_only;
    /*
     * TEST knob, set only by the usermode ledger tests: the next ticket swap
     * answers ticket_fail_once_rc.  With ticket_fail_landed the swap is
     * issued and only its answer is lost (the ticket stands on the spare);
     * without, it is never issued.  0 = off; its use disarms it.
     */
    int             ticket_fail_once_rc;
    bool            ticket_fail_landed;
    /*
     * TEST knob, set only by the usermode ledger tests: the next commit's
     * base read of copy base_read_fail_copy (0 or 1) answers
     * base_read_fail_once_rc AFTER the read was made, so the buffer holds
     * that copy's real bytes: a READ whose data arrived and whose status was
     * lost.  0 = off; its use disarms it.
     */
    int             base_read_fail_once_rc;
    unsigned        base_read_fail_copy;
    /* may a ticket left by {node, inc} be taken over? Only when
     * that incarnation is durably fenced from the LUN (recovery-purged
     * after the SCSI-PR fence).  Absent = never (writes on such a page
     * return -EBUSY, reads are unaffected). */
    bool            (*fenced_cb)(void *data, uint32_t node, uint64_t inc);
    void           *fenced_data;
    /*
     * tauth_base_cache (tauth_store.c, mxfs_tauth_page_write_entry): per page,
     * both copies' bytes as they stand after this incarnation's own verified
     * entry transition, so the next one can skip its base reads.  An array of
     * npages pointers, NULL until a page is filled; allocated by the ledger's
     * open (absent = the cache is off), freed by mxfs_tauth_store_release.
     * Every entry is read and written only under its page's lock, as every
     * other write of that page is.
     */
    struct tauth_pcache **pcache;
    mxfs_atomic32_t pcache_n;           /* filled entries, against the cap */
};

/* Free the base cache (the ledger's close).  Safe when it was never made. */
void mxfs_tauth_store_release(struct mxfs_tauth_store *s);
/* One P-TAUTH-CACHE-STATS line: the base cache's and the paired read's counters. */
void mxfs_tauth_store_cache_stats(struct mxfs_tauth_store *s, const char *why,
                                  uint32_t node);

/* Open: validates the region header (either copy) against the fs identity.
 * -ENODEV: region absent (base/size 0); -EINVAL: geometry mismatch;
 * -EUCLEAN: no valid region header (unformatted or corrupt); -EIO. */
int  mxfs_tauth_store_open(struct mxfs_tauth_store *s, mxfs_bdev_t *dev,
                           uint64_t base, uint64_t size,
                           const uint8_t fs_uuid[16],
                           uint32_t local_node, uint64_t local_inc);

/* Read page_id into *pg (4 KiB, caller-owned, page-aligned allocation not
 * required).  *copy_out (optional) = which copy won.  0 / -EUCLEAN / -EIO. */
int  mxfs_tauth_page_read(struct mxfs_tauth_store *s, uint32_t page_id,
                          struct mxfs_tauth_page *pg, int *copy_out);

/* Durably commit *pg as the next version of page pg->hdr.page_id — a
 * CONDITIONAL commit (D-0347): pg->hdr.seq / write_nonce name the
 * committed image the caller derived *pg from (0/0 = the page had no valid
 * copy); the commit lands only if the platter still holds exactly that
 * image.  -ESTALE = it moved (re-read, re-derive); -EBUSY = the spare copy
 * is under another live writer's ticket; -EIO = uncertain (poison +
 * reconcile); -EOPNOTSUPP = refused with no swap and no write issued: the
 * store's block is larger than the ticket's sector and the commit could not be
 * made in one swap (mxfs_tauth_page_ticket_refuse); *pg's header is then as the
 * caller gave it.  Concurrent writers get exactly one winner (sector-0 ticket
 * via SCSI COMPARE AND WRITE, body written under it, atomic publish).
 * The store rewrites hdr.seq / writer identity / stamp / crc.  Optional fault
 * knob: when `torn_after_bytes` > 0 only that many bytes of the page are
 * written (then the call returns -EIO WITHOUT the flush/verify) — the
 * usermode test uses it to manufacture a torn copy. */
int  mxfs_tauth_page_write(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
                           uint64_t authority_epoch, uint64_t config_epoch,
                           uint32_t torn_after_bytes);

/*
 * The same commit for an ENTRY TRANSITION by the page's active authority (the
 * ledger's lpage_commit_locked), the one caller allowed to use the base cache
 * (tauth_base_cache): when this incarnation's last transition of the page was
 * its own and read back exactly, and the caller's image derives from it, the
 * base reads are skipped and the whole-page swap compares the cached spare.
 * A miscompare there redoes the commit through the full read path in the same
 * call.  The result means exactly what mxfs_tauth_page_write's does.
 */
int  mxfs_tauth_page_write_entry(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
                                 uint64_t authority_epoch, uint64_t config_epoch);

/*
 * A BATCHED COMMIT: up to MXFS_TAUTH_WRITE_BATCH pages, each committed exactly
 * as mxfs_tauth_page_write commits one (the same conditional commit, the same
 * result in its own w[i].rc), with each step taken for every page before the
 * next step starts: every ticket swap queued together, ONE flush, every body
 * written together, ONE flush, every publish swap queued together, ONE flush,
 * every published copy read back.  A page's own steps keep the single
 * commit's order, so a crash leaves each page exactly as a crash during its
 * own commit would; the pages only share the barriers.  A page that fails a
 * step drops out of the steps after it.  The single commit pays the three
 * flushes and two coordination swaps per page — through DRBD, a replicated
 * round trip each — and a recovery's ledger purge committed its pages one by
 * one.  No test knob: torn writes are the single commit's.
 * Returns 0 with every w[i].rc set; -EINVAL (nothing set: n out of range or no
 * store), -ENOMEM (every rc -ENOMEM, nothing written).
 */
#define MXFS_TAUTH_WRITE_BATCH 32u
/*
 * On a page_swap_only store: 1 = mxfs_tauth_page_write_many commits each page
 * as mxfs_tauth_page_write does (its own base read, one-swap commit and
 * readback; the same per-page result), and the ledger's group commit writes
 * each page alone (the default).  0 = the batch keeps the ticket protocol (the
 * control: on such a store it refuses every page).  No effect on a 512-byte
 * device.
 * Module parameter tauth_page_swap_batch (dlm/tauth_store.c).
 */
extern int mxfs_tauth_page_swap_batch;
/*
 * On a page_swap_only store: 1 = a commit that would start the ticket protocol
 * (mxfs_tauth_page_write when its one-swap commit is not taken or is answered
 * -EOPNOTSUPP; mxfs_tauth_page_write_base, so every batch that keeps the ticket
 * protocol) answers -EOPNOTSUPP with no swap and no write issued (the
 * default).  0 = the ticket protocol runs there (the control: it can leave
 * this incarnation's ticket on a spare whose bytes past the first sector are
 * zero).  No effect on a 512-byte device.
 * Module parameter tauth_page_ticket_refuse (dlm/tauth_store.c).
 */
extern int mxfs_tauth_page_ticket_refuse;
/*
 * 1 = a commit whose base read of EITHER copy of its page failed answers -EIO
 * with nothing issued (the default): the unread copy may hold a transition
 * newer than the one that did read, so there is no safe base.  0 = the commit
 * goes on whenever the other copy validates, taking the unread copy as its
 * spare and the failed read's buffer as the swap's compare value (the
 * same-build control: a read that failed after its data arrived then lets the
 * swap overwrite a newer committed transition).
 * Module parameter tauth_unreadable_copy_refuse (dlm/tauth_store.c).
 */
extern int mxfs_tauth_unreadable_copy_refuse;
struct mxfs_tauth_wreq {
    struct mxfs_tauth_page *pg;         /* in and out, as mxfs_tauth_page_write's */
    uint64_t                authority_epoch;
    int                     rc;         /* out: what mxfs_tauth_page_write returns */
};
int  mxfs_tauth_page_write_many(struct mxfs_tauth_store *s, struct mxfs_tauth_wreq *w,
                                int n, uint64_t config_epoch);

/*
 * THE BATCHED COMMIT IN THREE CALLS, for committers that each hold one page
 * and share only the barriers (the ledger's group commit).  A commit is:
 *
 *   mxfs_tauth_page_write_base      steps 1-2 for one page: both copies read,
 *                                   the caller's base token checked, the spare
 *                                   and its ticket chosen (into *ws)
 *   mxfs_tauth_page_write_barriers  steps 3-5 for every page of the batch
 *                                   whose w[i].rc is 0: the ticket swaps
 *                                   queued together, ONE flush, every body
 *                                   written, ONE flush, the publish swaps
 *                                   queued together, ONE flush
 *   mxfs_tauth_page_write_readback  step 6 for one page
 *
 * which is mxfs_tauth_page_write_many with each page's reads in its own
 * committer's thread, where they run in parallel as single commits' do: in
 * one thread, a batch of N cost 3N reads in series.  `fua_body` writes the
 * bodies FUA, as the single commit does; without it the body is made durable
 * by the flush after it alone (what page_write_many does, except on a
 * fua_durable device, where that flush is local and the bodies go FUA).  Each
 * call returns what mxfs_tauth_page_write would have returned at that point.
 */
struct mxfs_tauth_wslot {
    struct mxfs_tauth_ticket tk;
    uint8_t  spare0[MXFS_TAUTH_TICKET_BYTES];   /* the spare's sector 0 as read:
                                                 * the ticket swap's compare value */
    uint64_t off;                               /* the spare copy */
    uint64_t next;                              /* the seq this commit publishes */
    unsigned target;                            /* which copy is the spare */
};
int  mxfs_tauth_page_write_base(struct mxfs_tauth_store *s, struct mxfs_tauth_page *pg,
                                struct mxfs_tauth_wslot *ws);
void mxfs_tauth_page_write_barriers(struct mxfs_tauth_store *s, struct mxfs_tauth_wreq *w,
                                    struct mxfs_tauth_wslot *const *ws, int n,
                                    uint64_t config_epoch, bool fua_body);
int  mxfs_tauth_page_write_readback(struct mxfs_tauth_store *s,
                                    const struct mxfs_tauth_page *pg,
                                    const struct mxfs_tauth_wslot *ws);

/* Sweep every page: counts pages with 2 / 1 / 0 valid copies.  Returns 0,
 * or -EUCLEAN when any page has no valid copy (the region cannot serve as
 * complete negative authority), or -EIO. */
int  mxfs_tauth_store_verify(struct mxfs_tauth_store *s, uint32_t *two,
                             uint32_t *one, uint32_t *none);

/*
 * Visit every page of [first, first + count) with the SAME selection rule
 * as mxfs_tauth_page_read (both copies; highest valid committed seq wins;
 * two valid divergent images with one seq = conflicted), reading the copies
 * in bulk runs instead of one page per I/O.  This is the fence-time
 * manifest collector's read path: the prover must see every page of the
 * region, including pages served by a dead authority that this node has
 * never loaded, and the region is 0.4 % of the device.
 *
 * cb(data, page_id, pg, rc) per page: rc 0 with the committed image;
 * -EUCLEAN with pg NULL (no valid copy, or conflicted: the page is UNKNOWN);
 * -EIO with pg NULL (a copy unreadable and no valid alternative).  The
 * callback must not call back into the store.  Returns 0 once every page was
 * visited, else -EINVAL / -ENOMEM.
 */
typedef void (*mxfs_tauth_page_cb)(void *data, uint32_t page_id,
                                   const struct mxfs_tauth_page *pg, int rc);
int  mxfs_tauth_store_scan(struct mxfs_tauth_store *s, uint32_t first,
                           uint32_t count, mxfs_tauth_page_cb cb, void *data);

#endif /* MXFS_TAUTH_STORE_H */
