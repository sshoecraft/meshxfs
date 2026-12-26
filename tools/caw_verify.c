/*
 * caw_verify — verify SCSI COMPARE AND WRITE (opcode 0x89) cross-initiator
 * persistence on a multi-initiator iSCSI/LIO stack.
 *
 * Finding: MXFS DLM CAW slot writes succeed locally on the writing
 * initiator (verify-read sees what was written) but the same FUA-read from
 * a peer initiator returns stale or empty content.  This test isolates that
 * behavior from the rest of MXFS.
 *
 * Usage on two nodes T1 and T2 sharing /dev/sda (or another device):
 *
 *   T1: ./caw_verify write /dev/sda <lba> <pattern_byte>
 *        - Reads LBA via SCSI READ(16) FUA.
 *        - Issues SCSI COMPARE AND WRITE (opcode 0x89) with FUA:
 *            compare = current content, write = one block of <pattern_byte>.
 *        - Re-reads LBA via SCSI READ(16) FUA.  Reports whether the disk
 *          content matches what we wrote.
 *
 *   T2: ./caw_verify read  /dev/sda <lba> [expected_byte]
 *        - Reads LBA via SCSI READ(16) FUA.
 *        - If [expected_byte] is given, reports match/mismatch.
 *
 * <lba> is a DEVICE LBA, in the device's own logical blocks (BLKSSZGET): 512
 * bytes on a 512-byte device, 4096 on a 4K-native one (docs/4kn-support.md),
 * and every command moves whole blocks of that size.
 *
 * If CAW works cross-initiator, T2's read after T1's write should see
 * the pattern byte uniformly.  If T2 sees something else, the LIO target
 * is not propagating CAW writes to other initiators despite FUA semantics.
 *
 * Pick an LBA outside any filesystem to avoid corruption.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <linux/fs.h>
#include <scsi/sg.h>

#define TIMEOUT_MS  30000

/* the device's logical block size (BLKSSZGET), set in main before any command */
static uint32_t lbs;
#define UA_MAX_RETRY 6           /* bounded retries on UNIT ATTENTION */

/* --retry-ua: retry a command that returns UNIT ATTENTION (sense key 0x06).
 * A UA (e.g. ASC 0x29 power-on/reset) is a transient "state changed, reissue"
 * condition — the FIRST command down a dm-multipath path after (re)selection
 * gets one.  A correct SG_IO issuer retries; without this, a lone UA looks like
 * a hard CAW failure.  Off by default (single-path behaviour unchanged). */
static int g_retry_ua = 0;
/* --stop-on-conflict: race mode ends a racer at its first RESERVATION CONFLICT.  A racer fenced
 * by PREEMPT AND ABORT otherwise keeps issuing CAWs that all conflict, and the lab target logs one
 * kernel line per conflict (cawrace2: ~41k in 70 s, which halted the rig as a log flood).  One
 * conflict is all the measurement needs: it proves the fence landed inside the race. */
static int g_stop_conflict = 0;
/* SCSI status of the last command do_scsi_io() issued (0x18 = RESERVATION CONFLICT) */
static int g_last_status = 0;

static int do_scsi_io(int fd, unsigned char *cdb, int cdb_len,
                      void *buf, int len, int dxfer_dir, int *miscompare)
{
    sg_io_hdr_t hdr;
    unsigned char sense[64];
    int attempt;

    for (attempt = 0; ; attempt++) {
        memset(&hdr, 0, sizeof(hdr));
        memset(sense, 0, sizeof(sense));
        if (miscompare)
            *miscompare = 0;

        hdr.interface_id = 'S';
        hdr.cmd_len = cdb_len;
        hdr.cmdp = cdb;
        hdr.dxferp = buf;
        hdr.dxfer_len = len;
        hdr.dxfer_direction = dxfer_dir;
        hdr.sbp = sense;
        hdr.mx_sb_len = sizeof(sense);
        hdr.timeout = TIMEOUT_MS;

        if (ioctl(fd, SG_IO, &hdr) < 0) {
            fprintf(stderr, "SG_IO ioctl failed: %s\n", strerror(errno));
            g_last_status = -1;
            return -1;
        }
        g_last_status = hdr.status;
        if (hdr.status != 0 || hdr.host_status != 0 || hdr.driver_status != 0) {
            /* MISCOMPARE sense key = 0x0E */
            if (hdr.sb_len_wr > 2 && (sense[2] & 0x0F) == 0x0E) {
                if (miscompare)
                    *miscompare = 1;
                return 0;
            }
            /* UNIT ATTENTION sense key = 0x06 — transient; retry if enabled */
            if (g_retry_ua && attempt < UA_MAX_RETRY &&
                hdr.sb_len_wr > 2 && (sense[2] & 0x0F) == 0x06) {
                fprintf(stderr, "UNIT ATTENTION (key 0x06) — retry %d/%d\n",
                        attempt + 1, UA_MAX_RETRY);
                usleep(200000);
                continue;
            }
            fprintf(stderr,
                    "SG_IO bad status: scsi=%d host=%d driver=%d sense_len=%d\n",
                    hdr.status, hdr.host_status, hdr.driver_status, hdr.sb_len_wr);
            if (hdr.sb_len_wr > 0) {
                fprintf(stderr, "sense:");
                for (int i = 0; i < hdr.sb_len_wr; i++)
                    fprintf(stderr, " %02x", sense[i]);
                fprintf(stderr, "\n");
            }
            return -1;
        }
        return 0;
    }
}

static int scsi_read16_fua(int fd, uint64_t lba, void *buf, uint32_t blocks)
{
    unsigned char cdb[16] = {0};
    cdb[0]  = 0x88;                  /* READ(16) */
    cdb[1]  = 0x08;                  /* FUA */
    cdb[2]  = (uint8_t)(lba >> 56);
    cdb[3]  = (uint8_t)(lba >> 48);
    cdb[4]  = (uint8_t)(lba >> 40);
    cdb[5]  = (uint8_t)(lba >> 32);
    cdb[6]  = (uint8_t)(lba >> 24);
    cdb[7]  = (uint8_t)(lba >> 16);
    cdb[8]  = (uint8_t)(lba >> 8);
    cdb[9]  = (uint8_t)(lba);
    cdb[10] = (uint8_t)(blocks >> 24);
    cdb[11] = (uint8_t)(blocks >> 16);
    cdb[12] = (uint8_t)(blocks >> 8);
    cdb[13] = (uint8_t)(blocks);
    return do_scsi_io(fd, cdb, sizeof(cdb), buf,
                      blocks * lbs, SG_DXFER_FROM_DEV, NULL);
}

/* Compare buf is blocks[0..n), write buf is blocks[n..2n). */
static int scsi_compare_and_write(int fd, uint64_t lba,
                                  void *cmp_buf, void *write_buf,
                                  int *miscompare)
{
    unsigned char cdb[16] = {0};
    unsigned char *data = malloc(2 * (size_t)lbs);
    int rc;

    if (!data)
        return -1;
    cdb[0]  = 0x89;                  /* COMPARE AND WRITE */
    cdb[1]  = 0x08;                  /* FUA */
    cdb[2]  = (uint8_t)(lba >> 56);
    cdb[3]  = (uint8_t)(lba >> 48);
    cdb[4]  = (uint8_t)(lba >> 40);
    cdb[5]  = (uint8_t)(lba >> 32);
    cdb[6]  = (uint8_t)(lba >> 24);
    cdb[7]  = (uint8_t)(lba >> 16);
    cdb[8]  = (uint8_t)(lba >> 8);
    cdb[9]  = (uint8_t)(lba);
    cdb[13] = 0x01;                  /* number of logical blocks = 1 */
    memcpy(data, cmp_buf, lbs);
    memcpy(data + lbs, write_buf, lbs);
    rc = do_scsi_io(fd, cdb, sizeof(cdb), data, 2 * lbs,
                    SG_DXFER_TO_DEV, miscompare);
    free(data);
    return rc;
}

/*
 * race: is COMPARE AND WRITE one atomic step at the target across initiators and paths?
 *
 * Several racers (processes on different paths of one LU, or on different hosts) each loop: FUA-read
 * the block, then CAW expecting exactly what they read and writing a record of their own.  A record
 * is: bytes 0-7 its stamp ((racer id << 48) | counter), bytes 8-15 the stamp of the record it
 * replaced, bytes 16.. a fill derived from the stamp.  Each success is logged as 'S <from> <to>'.
 *
 * If the target is atomic, the successes of all racers together form ONE chain: no two successes
 * share a <from> (two CAWs that both matched the same image), and every block read is whole (its
 * fill matches its stamp, so no mix of two writes).  tests/caw_race_chain.py merges the racers' logs
 * and checks both.  A block that holds no racer record (first round) is treated as stamp 0.
 */
static uint64_t race_get64(const unsigned char *b)
{
    uint64_t v = 0;

    for (int i = 7; i >= 0; i--)
        v = (v << 8) | b[i];
    return v;
}

static void race_put64(unsigned char *b, uint64_t v)
{
    for (int i = 0; i < 8; i++)
        b[i] = (uint8_t)(v >> (8 * i));
}

static unsigned char race_fill_byte(uint64_t stamp, uint32_t i)
{
    uint64_t x = stamp * 0x9E3779B97F4A7C15ull + i;

    x ^= x >> 29;
    return (unsigned char)(x ^ (x >> 7));
}

/* 1 = a whole racer record, 0 = not a racer record (fresh block), -1 = torn (a mix) */
static int race_classify(const unsigned char *b, uint64_t *stamp)
{
    uint64_t s = race_get64(b);
    uint32_t bad = 0;

    *stamp = s;
    if (s == 0)
        return 0;
    for (uint32_t i = 16; i < lbs; i++)
        if (b[i] != race_fill_byte(s, i))
            bad++;
    if (bad == 0)
        return 1;
    /* foreign bytes match a fill byte 1 time in 256; a mix of two racer records leaves a
     * whole-sector run of the other record's fill, at most 7/8 of a 4K block mismatched */
    return bad > (lbs - 16) / 16 * 15 ? 0 : -1;
}

static int race_mode(int fd, uint64_t lba, long rounds, unsigned int id, const char *logpath)
{
    unsigned char *cur = malloc(lbs), *want = malloc(lbs);
    FILE *log = fopen(logpath, "w");
    long ok = 0, mis = 0, err = 0, torn = 0, fresh = 0;
    uint64_t counter = 0;

    if (!cur || !want || !log) {
        fprintf(stderr, "race: setup failed (%s)\n", log ? "out of memory" : strerror(errno));
        return 1;
    }
    for (long r = 0; r < rounds; r++) {
        uint64_t from, to;
        int miscompare = 0, cls;

        if (scsi_read16_fua(fd, lba, cur, 1) < 0) {
            err++;
            fprintf(log, "E read round=%ld\n", r);
            continue;
        }
        cls = race_classify(cur, &from);
        if (cls < 0) {
            torn++;
            fprintf(log, "T %llu round=%ld\n", (unsigned long long)from, r);
        }
        if (cls == 0) {
            fresh++;
            from = 0;
        }
        to = ((uint64_t)id << 48) | ++counter;
        race_put64(want, to);
        race_put64(want + 8, from);
        for (uint32_t i = 16; i < lbs; i++)
            want[i] = race_fill_byte(to, i);
        if (scsi_compare_and_write(fd, lba, cur, want, &miscompare) < 0) {
            err++;
            fprintf(log, "E caw round=%ld to=%llu status=0x%02x\n", r, (unsigned long long)to,
                    g_last_status & 0xff);
            if (g_stop_conflict && g_last_status == 0x18) {
                fprintf(log, "STOP reservation conflict round=%ld\n", r);
                break;
            }
            continue;
        }
        if (miscompare) {
            mis++;
            continue;
        }
        ok++;
        fprintf(log, "S %llu %llu\n", (unsigned long long)from, (unsigned long long)to);
    }
    fprintf(log, "RACER id=%u rounds=%ld ok=%ld miscompare=%ld err=%ld torn=%ld fresh=%ld lbs=%u\n",
            id, rounds, ok, mis, err, torn, fresh, lbs);
    fclose(log);
    printf("RACER id=%u rounds=%ld ok=%ld miscompare=%ld err=%ld torn=%ld fresh=%ld lbs=%u\n",
           id, rounds, ok, mis, err, torn, fresh, lbs);
    return err || torn ? 1 : 0;
}

static void usage(const char *prog)
{
    fprintf(stderr,
            "Usage:\n"
            "  %s [--retry-ua] write <device> <lba> <pattern_byte_hex>\n"
            "  %s [--retry-ua] read  <device> <lba> [expected_byte_hex]\n"
            "  %s [--retry-ua] [--stop-on-conflict] race  <device> <lba> <rounds> <racer_id 1..65535> <logfile>\n"
            "\n"
            "  lba: a device LBA, in the device's own logical blocks\n"
            "  pattern_byte_hex / expected_byte_hex: 00..ff\n"
            "  race: read + CAW loop; check the merged logs with tests/caw_race_chain.py\n"
            "  --retry-ua: retry on UNIT ATTENTION (needed on dm-multipath)\n"
            "  --stop-on-conflict: race ends at the first RESERVATION CONFLICT\n",
            prog, prog, prog);
    exit(2);
}

int main(int argc, char **argv)
{
    /* pull the optional --retry-ua flag out of argv, keep positional parsing */
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--retry-ua") == 0 || strcmp(argv[i], "--stop-on-conflict") == 0) {
            if (argv[i][2] == 'r')
                g_retry_ua = 1;
            else
                g_stop_conflict = 1;
            for (int j = i; j < argc - 1; j++)
                argv[j] = argv[j + 1];
            argc--;
            i--;
        }
    }

    if (argc < 4)
        usage(argv[0]);

    const char *mode = argv[1];
    const char *path = argv[2];
    uint64_t lba = strtoull(argv[3], NULL, 0);

    int fd = open(path, O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "open %s: %s\n", path, strerror(errno));
        return 1;
    }
    {
        int v = 0;

        if (ioctl(fd, BLKSSZGET, &v) < 0 || v < 512 || v > 4096 || (v & (v - 1))) {
            fprintf(stderr, "%s: cannot get a logical block size (BLKSSZGET: %s, %d)\n",
                    path, strerror(errno), v);
            return 1;
        }
        lbs = (uint32_t)v;
    }

    if (strcmp(mode, "write") == 0) {
        if (argc < 5)
            usage(argv[0]);
        unsigned int pat = strtoul(argv[4], NULL, 16) & 0xff;
        unsigned char *cur = malloc(lbs), *want = malloc(lbs), *got = malloc(lbs);

        if (!cur || !want || !got) {
            fprintf(stderr, "out of memory\n");
            return 1;
        }
        printf("[write] LBA=%llu (%u-byte blocks) pattern=0x%02x\n",
               (unsigned long long)lba, lbs, pat);

        if (scsi_read16_fua(fd, lba, cur, 1) < 0) {
            fprintf(stderr, "pre-read failed\n");
            return 1;
        }
        printf("[write] pre-read first 8 bytes: %02x %02x %02x %02x %02x %02x %02x %02x\n",
               cur[0], cur[1], cur[2], cur[3], cur[4], cur[5], cur[6], cur[7]);

        memset(want, pat, lbs);
        int miscompare = 0;
        if (scsi_compare_and_write(fd, lba, cur, want, &miscompare) < 0) {
            fprintf(stderr, "CAW failed\n");
            return 1;
        }
        if (miscompare) {
            fprintf(stderr, "CAW MISCOMPARE — disk content changed during pre-read+CAW\n");
            return 1;
        }
        printf("[write] CAW success\n");

        if (scsi_read16_fua(fd, lba, got, 1) < 0) {
            fprintf(stderr, "post-read failed\n");
            return 1;
        }
        printf("[write] post-read first 8 bytes: %02x %02x %02x %02x %02x %02x %02x %02x\n",
               got[0], got[1], got[2], got[3], got[4], got[5], got[6], got[7]);

        int match = 1;
        for (uint32_t i = 0; i < lbs; i++) {
            if (got[i] != pat) {
                match = 0;
                break;
            }
        }
        if (match)
            printf("[write] OK: post-read matches written pattern\n");
        else
            printf("[write] LOCAL DIVERGENCE: post-read != written pattern\n");
        return match ? 0 : 1;
    }

    if (strcmp(mode, "race") == 0) {
        if (argc < 7)
            usage(argv[0]);
        long rounds = strtol(argv[4], NULL, 0);
        unsigned long id = strtoul(argv[5], NULL, 0);

        if (rounds <= 0 || id == 0 || id > 0xFFFF)
            usage(argv[0]);
        return race_mode(fd, lba, rounds, (unsigned int)id, argv[6]);
    }

    if (strcmp(mode, "read") == 0) {
        unsigned char *buf = malloc(lbs);

        if (!buf) {
            fprintf(stderr, "out of memory\n");
            return 1;
        }
        if (scsi_read16_fua(fd, lba, buf, 1) < 0) {
            fprintf(stderr, "read failed\n");
            return 1;
        }
        printf("[read] LBA=%llu first 16 bytes:",
               (unsigned long long)lba);
        for (int i = 0; i < 16; i++)
            printf(" %02x", buf[i]);
        printf("\n");

        if (argc >= 5) {
            unsigned int expect = strtoul(argv[4], NULL, 16) & 0xff;
            int match = 1;
            for (uint32_t i = 0; i < lbs; i++) {
                if (buf[i] != expect) {
                    match = 0;
                    break;
                }
            }
            if (match)
                printf("[read] OK: matches expected 0x%02x\n", expect);
            else
                printf("[read] CROSS-INITIATOR DIVERGENCE: expected 0x%02x not found uniformly\n",
                       expect);
            return match ? 0 : 1;
        }
        return 0;
    }

    usage(argv[0]);
    return 2;
}
