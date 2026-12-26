/*
 * MXFS — host and boot identity.  See hostid.h.
 *
 * SPDX-License-Identifier: GPL-2.0
 */
#include "hostid.h"

static struct mxfs_host_identity mxfs_hostid;
/* the first mount's read (hostid.h); a concurrent first mount waits on it */
static mxfs_mutex_t *hostid_lock;
static bool hostid_mount_read;

static int hexval(char c)
{
	if (c >= '0' && c <= '9')
		return c - '0';
	if (c >= 'a' && c <= 'f')
		return c - 'a' + 10;
	if (c >= 'A' && c <= 'F')
		return c - 'A' + 10;
	return -1;
}

int mxfs_uuid_parse(const char *s, size_t len, uint8_t u[16])
{
	size_t i = 0, n = 0;
	int hi = -1;

	if (!s || !u)
		return -EINVAL;
	while (i < len && n < 16) {
		char c = s[i++];
		int v;

		if (c == '-')
			continue;
		v = hexval(c);
		if (v < 0)
			break;
		if (hi < 0) {
			hi = v;
		} else {
			u[n++] = (uint8_t)((hi << 4) | v);
			hi = -1;
		}
	}
	return (n == 16 && hi < 0) ? 0 : -EINVAL;
}

void mxfs_uuid_format(const uint8_t u[16], char out[37])
{
	static const char hx[] = "0123456789abcdef";
	int i, o = 0;

	for (i = 0; i < 16; i++) {
		if (i == 4 || i == 6 || i == 8 || i == 10)
			out[o++] = '-';
		out[o++] = hx[u[i] >> 4];
		out[o++] = hx[u[i] & 0xf];
	}
	out[o] = '\0';
}

/*
 * FNV-1a over the initiator name, folded into 16 bytes with two different
 * offset bases.  The fallback exists for hosts without /etc/machine-id
 * (minimal initramfs, non-systemd); it is a stable HOST identity only as
 * long as the IQN is unique, which iSCSI itself already requires.
 */
static void hostid_hash16(const char *s, size_t len, uint8_t out[16])
{
	uint64_t h1 = 0xcbf29ce484222325ULL, h2 = 0x84222325cbf29ce4ULL;
	size_t i;

	for (i = 0; i < len; i++) {
		h1 = (h1 ^ (uint8_t)s[i]) * 0x100000001b3ULL;
		h2 = (h2 ^ (uint8_t)s[i]) * 0x100000001b3ULL;
	}
	for (i = 0; i < 8; i++) {
		out[i] = (uint8_t)(h1 >> (8 * i));
		out[8 + i] = (uint8_t)(h2 >> (8 * i));
	}
}

static int hostid_read_uuid_file(const char *path, uint8_t u[16])
{
	char buf[128];
	int rc;

	memset(buf, 0, sizeof(buf));
	rc = mxfs_pal_read_file(path, buf, sizeof(buf) - 1);
	if (rc < 0)
		return rc;
	return mxfs_uuid_parse(buf, sizeof(buf) - 1, u);
}

/*
 * The host identity: /etc/machine-id, else a hash of the iSCSI initiator
 * name.  *rc_mid and *rc_ini report each source for the log lines (0 = it
 * served, a negative errno = it did not); *rc_ini stays 1 when machine-id
 * served and the initiator name was not read.
 */
static int hostid_read_host(uint8_t u[16], int *src, int *rc_mid, int *rc_ini)
{
	char buf[256];
	const char *p;
	size_t n;
	int rc;

	*rc_ini = 1;
	*rc_mid = hostid_read_uuid_file("/etc/machine-id", u);
	if (*rc_mid == 0) {
		*src = MXFS_HOSTID_SRC_MACHINE_ID;
		return 0;
	}
	memset(buf, 0, sizeof(buf));
	rc = mxfs_pal_read_file("/etc/iscsi/initiatorname.iscsi", buf,
				sizeof(buf) - 1);
	if (rc <= 0) {
		*rc_ini = rc < 0 ? rc : -ENODATA;
		return -ENOENT;
	}
	p = strstr(buf, "InitiatorName=");
	if (!p) {
		*rc_ini = -EINVAL;
		return -ENOENT;
	}
	p += strlen("InitiatorName=");
	n = 0;
	while (p[n] && p[n] != '\n' && p[n] != '\r')
		n++;
	if (n == 0) {
		*rc_ini = -EINVAL;
		return -ENOENT;
	}
	hostid_hash16(p, n, u);
	*src = MXFS_HOSTID_SRC_INITIATOR;
	*rc_ini = 0;
	return 0;
}

static void hostid_rc_text(int rc, char *out, size_t len)
{
	if (rc == 1)
		snprintf(out, len, "unread");
	else
		snprintf(out, len, "%d", rc);
}

int mxfs_host_identity_init(void)
{
	struct mxfs_host_identity *h = &mxfs_hostid;
	uint8_t probe[16];
	int src = 0, rc_mid, rc_ini;
	char boot[37] = "-", ini[16];

	if (h->initialised)
		return h->boot_valid ? 0 : -ENOENT;
	h->initialised = true;

	if (hostid_read_uuid_file("/proc/sys/kernel/random/boot_id",
				  h->boot_uuid) == 0)
		h->boot_valid = true;
	if (h->boot_valid)
		mxfs_uuid_format(h->boot_uuid, boot);
	hostid_lock = mxfs_pal_mutex_create();

	/*
	 * What the host's identity files look like from where the module
	 * loaded.  Nothing is kept: the first mount reads them (hostid.h).  A
	 * module loaded from an initramfs logs -2 for both, which is the
	 * evidence that a refused mount's module came up before the root
	 * filesystem did.
	 */
	(void)hostid_read_host(probe, &src, &rc_mid, &rc_ini);
	hostid_rc_text(rc_ini, ini, sizeof(ini));
	mxfs_pal_log(MXFS_LOG_INFO,
		     "mxfs: P-HOSTID-LOAD boot=%s machine-id=%d initiator-name=%s "
		     "-- the host identity is read at the first mount",
		     boot, rc_mid, ini);
	if (!hostid_lock) {
		mxfs_pal_log(MXFS_LOG_ERR,
			     "mxfs: P-HOSTID-NOLOCK -- no lock for the first "
			     "mount's identity read, so the host identity stays "
			     "unread and every mount that registers a PR key is "
			     "refused");
		return -ENOMEM;
	}
	return h->boot_valid ? 0 : -ENOENT;
}

int mxfs_host_identity_complete(void)
{
	struct mxfs_host_identity *h = &mxfs_hostid;
	uint8_t u[16];
	int src = 0, rc_mid = 1, rc_ini = 1;
	char boot[37] = "-", host[37] = "-", mid[16], ini[16];
	bool complete;

	if (!hostid_lock)
		return -ENOMEM;         /* P-HOSTID-NOLOCK at load said why */
	mxfs_pal_mutex_lock(hostid_lock);
	if (hostid_mount_read) {
		complete = h->host_valid && h->boot_valid;
		mxfs_pal_mutex_unlock(hostid_lock);
		return complete ? 0 : -ENOENT;
	}
	hostid_mount_read = true;
	if (!h->boot_valid &&
	    hostid_read_uuid_file("/proc/sys/kernel/random/boot_id",
				  h->boot_uuid) == 0)
		h->boot_valid = true;
	if (hostid_read_host(u, &src, &rc_mid, &rc_ini) == 0) {
		memcpy(h->host_uuid, u, 16);
		h->host_src = src;
		h->host_valid = true;
	}
	complete = h->host_valid && h->boot_valid;
	mxfs_pal_mutex_unlock(hostid_lock);

	/* written once, above; nothing changes it after the latch */
	if (h->boot_valid)
		mxfs_uuid_format(h->boot_uuid, boot);
	if (h->host_valid)
		mxfs_uuid_format(h->host_uuid, host);
	hostid_rc_text(rc_mid, mid, sizeof(mid));
	hostid_rc_text(rc_ini, ini, sizeof(ini));
	/* once per module life, so at INFO: a debug line never reaches the
	 * kernel log, and this one is what a later self-succession cites */
	mxfs_pal_log(complete ? MXFS_LOG_INFO : MXFS_LOG_WARN,
		     "mxfs: P-HOSTID host=%s (%s) boot=%s machine-id=%s "
		     "initiator-name=%s -- %s",
		     host,
		     h->host_src == MXFS_HOSTID_SRC_MACHINE_ID ? "machine-id" :
		     h->host_src == MXFS_HOSTID_SRC_INITIATOR ? "initiator-name" :
		     "NONE",
		     boot, mid, ini,
		     complete ?
			 "both identities valid; predecessor-boot self-succession "
			 "is decidable" :
			 "identity INCOMPLETE; automatic self-succession over a "
			 "predecessor PR key stays REFUSED on this host, and so "
			 "does every mount that registers one");
	return complete ? 0 : -ENOENT;
}

void mxfs_host_identity_exit(void)
{
	if (hostid_lock) {
		mxfs_pal_mutex_destroy(hostid_lock);
		hostid_lock = NULL;
	}
}

const struct mxfs_host_identity *mxfs_host_identity(void)
{
	return &mxfs_hostid;
}
