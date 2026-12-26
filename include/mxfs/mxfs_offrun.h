/* SPDX-License-Identifier: GPL-2.0 */
/*
 * The offline run's owner record, as the module reads it.
 *
 * An offline writer (chk_mxfs, mxfs_admin, mkfs_mxfs, resize_mxfs) marks the volume by setting
 * sb_inprogress in the primary XFS superblock and, in the same sector, writes a record naming
 * itself: tools/mxfs_offline.h struct mxfs_off_owner is the writer and the full layout, and
 * docs/run-exclusion-format.md describes it.  The module never writes the record and decides
 * nothing from it.  It reads it only to say, in a refused mount's message, which tool on which
 * host holds the volume, instead of naming one tool whatever owns the mark.
 *
 * The fields are written in the writing host's byte order; every offline tool runs on
 * little-endian hosts, which tools/mxfs_offline.h asserts at build time against these offsets.
 * A mark with no record is an older resize_mxfs's: it wrote none.
 */
#ifndef MXFS_OFFRUN_H
#define MXFS_OFFRUN_H

#define MXFS_OFFRUN_OWNER_OFF   384             /* byte offset of the record in the sector */
#define MXFS_OFFRUN_OWNER_MAGIC "MXOFFRUN"      /* 8 bytes, no terminator on disk */
#define MXFS_OFFRUN_MAGIC_LEN   8
#define MXFS_OFFRUN_TOOL_OFF    8               /* u32: the low byte is the tool code */
#define MXFS_OFFRUN_PID_OFF     12              /* u32 */
#define MXFS_OFFRUN_HOST_OFF    24              /* the hostname, cut at 40 bytes */
#define MXFS_OFFRUN_HOST_LEN    40
#define MXFS_OFFRUN_TOOL_MASK   0xffu

/*
 * The mark itself, for the one decision the DLM takes from the sector: a run key holding Write
 * Exclusive - Registrants Only over a superblock that is NOT marked (dlm/v5_mount.c
 * v5_tool_reservation_refuses).  The superblock's magic (xfs/libxfs/xfs_format.h MXFS_SB_MAGIC,
 * big-endian at byte 0) and sb_inprogress's byte offset in struct xfs_dsb (tools/mxfs_offline.h
 * MXFS_OFF_SB_INPROGRESS); the DLM builds user-mode too and cannot include the XFS format header.
 */
#define MXFS_OFFRUN_SB_MAGIC_BE 0x4d585342u     /* 'MXSB' */
#define MXFS_OFFRUN_INPROGRESS_OFF 126

enum {
	MXFS_OFFRUN_TOOL_RESIZE = 1,
	MXFS_OFFRUN_TOOL_CHK = 2,
	MXFS_OFFRUN_TOOL_ADMIN = 3,
	MXFS_OFFRUN_TOOL_MKFS = 4,
};

static inline const char *mxfs_offrun_tool_name(unsigned int code)
{
	switch (code & MXFS_OFFRUN_TOOL_MASK) {
	case MXFS_OFFRUN_TOOL_RESIZE:
		return "resize_mxfs";
	case MXFS_OFFRUN_TOOL_CHK:
		return "chk_mxfs";
	case MXFS_OFFRUN_TOOL_ADMIN:
		return "mxfs_admin";
	case MXFS_OFFRUN_TOOL_MKFS:
		return "mkfs_mxfs";
	default:
		return "an unknown offline tool";
	}
}

#endif /* MXFS_OFFRUN_H */
