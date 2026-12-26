/*
 * MXFS — Multinode XFS
 * Platform Abstraction Layer — Linux userspace implementation
 *
 * Uses pthreads for threading, POSIX sockets for networking,
 * O_DIRECT file I/O for block device access, and standard C
 * library functions for memory and time.
 *
 * Copyright (c) 2026
 * SPDX-License-Identifier: GPL-2.0
 */

#define _GNU_SOURCE

#include "pal.h"

#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>
#include <sched.h>
#include <pthread.h>
#include <sys/types.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <dirent.h>
#include <sys/socket.h>
#include <sys/ioctl.h>
#include <linux/fs.h>
#include <linux/sockios.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <scsi/sg.h>
#include <scsi/scsi.h>

/* ─── Block device ─── */

struct mxfs_bdev {
	int fd;
	uint64_t base_offset;
	bool is_clone;
	char path[4096];
};

mxfs_bdev_t *mxfs_pal_bdev_open(const char *path)
{
	mxfs_bdev_t *dev;
	int fd;

	if (!path)
		return NULL;

	fd = open(path, O_RDWR | O_DIRECT | O_SYNC);
	if (fd < 0) {
		/* Fall back to non-O_DIRECT if device doesn't support it */
		fd = open(path, O_RDWR | O_SYNC);
		if (fd < 0)
			return NULL;
	}

	dev = calloc(1, sizeof(*dev));
	if (!dev) {
		close(fd);
		return NULL;
	}

	dev->fd = fd;
	strncpy(dev->path, path, sizeof(dev->path) - 1);
	dev->path[sizeof(dev->path) - 1] = '\0';

	return dev;
}

void mxfs_pal_bdev_close(mxfs_bdev_t *dev)
{
	if (!dev)
		return;
	if (dev->fd >= 0 && !dev->is_clone)
		close(dev->fd);
	free(dev);
}

mxfs_bdev_t *mxfs_pal_bdev_clone_with_offset(mxfs_bdev_t *dev,
					       uint64_t base_offset)
{
	mxfs_bdev_t *clone;

	if (!dev)
		return NULL;

	clone = calloc(1, sizeof(*clone));
	if (!clone)
		return NULL;

	clone->fd = dev->fd;
	clone->base_offset = base_offset;
	clone->is_clone = true;
	/* do NOT copy path — clone doesn't own the fd */

	return clone;
}

void mxfs_pal_bdev_close_clone(mxfs_bdev_t *dev)
{
	if (!dev)
		return;
	/* Don't close the fd — the original owns it */
	free(dev);
}

void mxfs_pal_bdev_get_write_stats(mxfs_bdev_t *dev,
				    uint64_t *writes, uint64_t *write_bytes,
				    uint64_t *writes_fua, uint64_t *write_fua_bytes,
				    uint64_t *flushes)
{
	(void)dev;
	if (writes) *writes = 0;
	if (write_bytes) *write_bytes = 0;
	if (writes_fua) *writes_fua = 0;
	if (write_fua_bytes) *write_fua_bytes = 0;
	if (flushes) *flushes = 0;
}

int mxfs_pal_bdev_read(mxfs_bdev_t *dev, uint64_t offset,
		       void *buf, uint32_t len)
{
	ssize_t total = 0;
	ssize_t n;

	if (!dev || dev->fd < 0 || !buf)
		return -EINVAL;

	while ((uint32_t)total < len) {
		n = pread(dev->fd, (char *)buf + total, len - total,
			  (off_t)(offset + dev->base_offset + total));
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -errno;
		}
		if (n == 0)
			return -EIO; /* unexpected EOF */
		total += n;
	}
	return 0;
}

int mxfs_pal_bdev_read_prio(mxfs_bdev_t *dev, uint64_t offset,
			     void *buf, uint32_t len)
{
	/* Userspace has no I/O priority concept — same as regular read */
	return mxfs_pal_bdev_read(dev, offset, buf, len);
}

int mxfs_pal_bdev_write(mxfs_bdev_t *dev, uint64_t offset,
			const void *buf, uint32_t len)
{
	ssize_t total = 0;
	ssize_t n;

	if (!dev || dev->fd < 0 || !buf)
		return -EINVAL;

	while ((uint32_t)total < len) {
		n = pwrite(dev->fd, (const char *)buf + total, len - total,
			   (off_t)(offset + dev->base_offset + total));
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -errno;
		}
		if (n == 0)
			return -EIO;
		total += n;
	}
	return 0;
}

int mxfs_pal_bdev_write_fua(mxfs_bdev_t *dev, uint64_t offset,
			     const void *buf, uint32_t len)
{
	int ret = mxfs_pal_bdev_write(dev, offset, buf, len);
	if (ret)
		return ret;
	return mxfs_pal_bdev_flush(dev);
}

int mxfs_pal_bdev_write_async(mxfs_bdev_t *dev, uint64_t offset,
			       const void *buf, uint32_t len)
{
	/* Userspace: no bio pipelining, delegate to sync write */
	return mxfs_pal_bdev_write(dev, offset, buf, len);
}

int mxfs_pal_bdev_write_scatter(mxfs_bdev_t *dev,
				 const uint64_t *offsets,
				 void * const *bufs,
				 const uint32_t *lens,
				 int count)
{
	int i, ret = 0;
	for (i = 0; i < count; i++) {
		int r = mxfs_pal_bdev_write(dev, offsets[i], bufs[i], lens[i]);
		if (r && !ret) ret = r;
	}
	return ret;
}

/* User mode has no I/O priority to give: the plain scatter write. */
int mxfs_pal_bdev_write_scatter_prio(mxfs_bdev_t *dev,
				      const uint64_t *offsets,
				      void * const *bufs,
				      const uint32_t *lens,
				      int count)
{
	return mxfs_pal_bdev_write_scatter(dev, offsets, bufs, lens, count);
}

/* Each write durable when the call returns, as mxfs_pal_bdev_write_fua's. */
int mxfs_pal_bdev_write_scatter_fua(mxfs_bdev_t *dev,
				     const uint64_t *offsets,
				     void * const *bufs,
				     const uint32_t *lens,
				     int count)
{
	int ret = mxfs_pal_bdev_write_scatter(dev, offsets, bufs, lens, count);

	if (ret)
		return ret;
	return mxfs_pal_bdev_flush(dev);
}

int mxfs_pal_bdev_read_async(mxfs_bdev_t *dev, uint64_t offset,
			      void *buf, uint32_t len)
{
	/* Userspace: no bio pipelining, delegate to sync read */
	return mxfs_pal_bdev_read(dev, offset, buf, len);
}

int mxfs_pal_bdev_write_gather_fua(mxfs_bdev_t *dev, uint64_t offset,
				    void **bufs, int nbufs,
				    uint32_t blocksize)
{
	int i, ret;

	for (i = 0; i < nbufs; i++) {
		ret = mxfs_pal_bdev_write(dev, offset + (uint64_t)i * blocksize,
					   bufs[i], blocksize);
		if (ret)
			return ret;
	}
	return mxfs_pal_bdev_flush(dev);
}

int mxfs_pal_bdev_flush(mxfs_bdev_t *dev)
{
	if (!dev || dev->fd < 0)
		return -EINVAL;

	if (fsync(dev->fd) < 0)
		return -errno;
	return 0;
}

int mxfs_pal_bdev_size(mxfs_bdev_t *dev, uint64_t *size_out)
{
	struct stat st;

	if (!dev || dev->fd < 0 || !size_out)
		return -EINVAL;

	if (fstat(dev->fd, &st) < 0)
		return -errno;

	if (S_ISBLK(st.st_mode)) {
		if (ioctl(dev->fd, BLKGETSIZE64, size_out) < 0)
			return -errno;
		return 0;
	}

	/* Regular file (for testing with loop devices) */
	*size_out = (uint64_t)st.st_size;
	return 0;
}

/* ─── Memory ─── */

void *mxfs_pal_alloc(size_t size)
{
	if (size == 0)
		return NULL;
	return calloc(1, size);
}

void mxfs_pal_free(void *ptr)
{
	free(ptr);
}

void *mxfs_pal_alloc_io(size_t size)
{
	if (size == 0)
		return NULL;
	return calloc(1, size);
}

void mxfs_pal_free_io(void *ptr)
{
	free(ptr);
}

void *mxfs_pal_realloc(void *ptr, size_t new_size)
{
	return realloc(ptr, new_size);
}

/* ─── Threading ─── */

struct mxfs_thread {
	pthread_t tid;
	void (*fn)(void *);
	void *arg;
	/* mxfs_pal_thread_wake: the thread's interruptible sleeps wait on
	 * wake_cond, and a wake is kept in wake_pending until a sleep takes it */
	pthread_mutex_t wake_lock;
	pthread_cond_t wake_cond;
	int wake_pending;
};

/* the PAL thread this code runs on; NULL on any thread not created here */
static __thread struct mxfs_thread *mxfs_thread_self;

static void *thread_wrapper(void *arg)
{
	struct mxfs_thread *t = arg;

	mxfs_thread_self = t;
	t->fn(t->arg);
	return NULL;
}

static void mxfs_thread_free(struct mxfs_thread *t)
{
	pthread_cond_destroy(&t->wake_cond);
	pthread_mutex_destroy(&t->wake_lock);
	free(t);
}

void mxfs_pal_thread_wake(mxfs_thread_t *t)
{
	if (!t)
		return;
	pthread_mutex_lock(&t->wake_lock);
	t->wake_pending = 1;
	pthread_cond_signal(&t->wake_cond);
	pthread_mutex_unlock(&t->wake_lock);
}

/* user mode: the thread's I/O priority is not this layer's to change */
int mxfs_pal_io_prio_raise(void)
{
	return 0;
}

void mxfs_pal_io_prio_restore(int token)
{
	(void)token;
}

mxfs_thread_t *mxfs_pal_thread_create(void (*fn)(void *), void *arg)
{
	mxfs_thread_t *t;
	int ret;

	if (!fn)
		return NULL;

	t = calloc(1, sizeof(*t));
	if (!t)
		return NULL;

	t->fn = fn;
	t->arg = arg;
	{
		pthread_condattr_t ca;

		/* the sleep's deadline is on the monotonic clock: a wall-clock
		 * step must not stretch or cut a worker's idle slice */
		pthread_mutex_init(&t->wake_lock, NULL);
		pthread_condattr_init(&ca);
		pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
		pthread_cond_init(&t->wake_cond, &ca);
		pthread_condattr_destroy(&ca);
	}

	ret = pthread_create(&t->tid, NULL, thread_wrapper, t);
	if (ret != 0) {
		mxfs_thread_free(t);
		return NULL;
	}

	return t;
}

/*
 * RT-priority thread creation for userspace.
 * Userspace threads are preemptible by default, so RT priority is
 * less critical.  Attempt SCHED_FIFO at lowest priority; fall back
 * silently to normal scheduling if we lack CAP_SYS_NICE.
 */
mxfs_thread_t *mxfs_pal_thread_create_rt(void (*fn)(void *), void *arg)
{
	mxfs_thread_t *t;
	struct sched_param sp;

	t = mxfs_pal_thread_create(fn, arg);
	if (!t)
		return NULL;

	memset(&sp, 0, sizeof(sp));
	sp.sched_priority = sched_get_priority_min(SCHED_FIFO);
	/* Best-effort: don't fail if unprivileged */
	pthread_setschedparam(t->tid, SCHED_FIFO, &sp);

	return t;
}

void mxfs_pal_thread_join(mxfs_thread_t *t)
{
	if (!t)
		return;
	pthread_join(t->tid, NULL);
	mxfs_thread_free(t);
}

int mxfs_pal_thread_join_timeout(mxfs_thread_t *t, uint32_t timeout_ms)
{
	struct timespec ts;
	int ret;

	if (!t)
		return 0;

	clock_gettime(CLOCK_REALTIME, &ts);
	ts.tv_sec += timeout_ms / 1000;
	ts.tv_nsec += (timeout_ms % 1000) * 1000000;
	if (ts.tv_nsec >= 1000000000) {
		ts.tv_sec++;
		ts.tv_nsec -= 1000000000;
	}

	ret = pthread_timedjoin_np(t->tid, NULL, &ts);
	if (ret == ETIMEDOUT)
		return -ETIMEDOUT;

	mxfs_thread_free(t);
	return 0;
}

/* No stable task id for a pthread; callers treat 0 as "unavailable". */
int mxfs_pal_thread_pid(mxfs_thread_t *t)
{
	(void)t;
	return 0;
}

void mxfs_pal_dump_task_stack(int pid)
{
	(void)pid;
}

/* the DLM engine builds in usermode (tests/tauth); a stack dump
 * is a kernel diagnostic — no-op here. */
void mxfs_pal_dump_stack(void)
{
}

bool mxfs_pal_stall_stacks(void)
{
	return false;
}

/* ─── Mutex ─── */

struct mxfs_mutex {
	pthread_mutex_t mtx;
};

mxfs_mutex_t *mxfs_pal_mutex_create(void)
{
	mxfs_mutex_t *m = calloc(1, sizeof(*m));

	if (!m)
		return NULL;

	if (pthread_mutex_init(&m->mtx, NULL) != 0) {
		free(m);
		return NULL;
	}

	return m;
}

void mxfs_pal_mutex_destroy(mxfs_mutex_t *m)
{
	if (!m)
		return;
	pthread_mutex_destroy(&m->mtx);
	free(m);
}

void mxfs_pal_mutex_lock(mxfs_mutex_t *m)
{
	if (m)
		pthread_mutex_lock(&m->mtx);
}

void mxfs_pal_mutex_unlock(mxfs_mutex_t *m)
{
	if (m)
		pthread_mutex_unlock(&m->mtx);
}

/* (0.61.0, D1/D8) */
int mxfs_pal_mutex_trylock(mxfs_mutex_t *m)
{
	if (!m)
		return 1;
	return pthread_mutex_trylock(&m->mtx) == 0 ? 1 : 0;
}

int mxfs_pal_current_pid(void)
{
	return (int)syscall(SYS_gettid);
}

int mxfs_pal_fatal_signal_pending(void)
{
	return 0;
}

bool mxfs_pal_module_pin(void)
{
	return true;
}

void mxfs_pal_module_unpin(void)
{
}

int mxfs_pal_flag_get(const int *p)
{
	return __atomic_load_n(p, __ATOMIC_RELAXED);
}

void mxfs_pal_flag_set(int *p, int v)
{
	__atomic_store_n(p, v, __ATOMIC_RELAXED);
}

/* ─── Spinlock — user-mode has no atomic-context restriction, a plain
 * mutex gives the same mutual-exclusion contract as the kernel spinlock_t
 * without needing pthread_spin_t's stricter (no-recursion-tolerant, busy
 * looping) semantics. ─── */

struct mxfs_spinlock {
	pthread_mutex_t mtx;
};

mxfs_spinlock_t *mxfs_pal_spinlock_create(void)
{
	mxfs_spinlock_t *s = calloc(1, sizeof(*s));

	if (!s)
		return NULL;

	if (pthread_mutex_init(&s->mtx, NULL) != 0) {
		free(s);
		return NULL;
	}

	return s;
}

void mxfs_pal_spinlock_destroy(mxfs_spinlock_t *s)
{
	if (!s)
		return;
	pthread_mutex_destroy(&s->mtx);
	free(s);
}

void mxfs_pal_spinlock_lock(mxfs_spinlock_t *s)
{
	if (s)
		pthread_mutex_lock(&s->mtx);
}

void mxfs_pal_spinlock_unlock(mxfs_spinlock_t *s)
{
	if (s)
		pthread_mutex_unlock(&s->mtx);
}

/* ─── Read-Write Lock ─── */

struct mxfs_rwlock {
	pthread_rwlock_t rwl;
};

mxfs_rwlock_t *mxfs_pal_rwlock_create(void)
{
	mxfs_rwlock_t *rw = calloc(1, sizeof(*rw));

	if (!rw)
		return NULL;

	if (pthread_rwlock_init(&rw->rwl, NULL) != 0) {
		free(rw);
		return NULL;
	}

	return rw;
}

void mxfs_pal_rwlock_destroy(mxfs_rwlock_t *rw)
{
	if (!rw)
		return;
	pthread_rwlock_destroy(&rw->rwl);
	free(rw);
}

/*
 * A failed acquire must stop the process, never return as if it had locked.
 * glibc answers a recursive acquisition by the thread that already holds the
 * write lock with EDEADLK and takes nothing; the caller then runs its critical
 * section unlocked and its unlock releases the OUTER holder's lock.  The
 * kernel rwsem has no such answer: the same recursion waits on itself forever.
 * Aborting here makes user mode fail where the kernel would hang.
 */
static void rwlock_failed(const char *fn, const char *op, int rc)
{
	fprintf(stderr, "%s: %s failed: %s%s\n", fn, op, strerror(rc),
		rc == EDEADLK ? " -- a recursive acquisition; the kernel rwsem would wait on itself forever" : "");
	abort();
}

void mxfs_pal_rwlock_rdlock(mxfs_rwlock_t *rw)
{
	int rc;

	if (rw && (rc = pthread_rwlock_rdlock(&rw->rwl)) != 0)
		rwlock_failed(__func__, "pthread_rwlock_rdlock", rc);
}

/*  — user mode can always sleep (see pal.h). */
int mxfs_pal_may_sleep(void)
{
	return 1;
}

/*  — non-sleeping read acquire (see pal.h). */
int mxfs_pal_rwlock_tryrdlock(mxfs_rwlock_t *rw)
{
	if (!rw)
		return 0;
	return pthread_rwlock_tryrdlock(&rw->rwl) == 0 ? 1 : 0;
}

void mxfs_pal_rwlock_wrlock(mxfs_rwlock_t *rw)
{
	int rc;

	if (rw && (rc = pthread_rwlock_wrlock(&rw->rwl)) != 0)
		rwlock_failed(__func__, "pthread_rwlock_wrlock", rc);
}

void mxfs_pal_rwlock_unlock(mxfs_rwlock_t *rw)
{
	if (rw)
		pthread_rwlock_unlock(&rw->rwl);
}

/* ─── Condition Variable ─── */

struct mxfs_cond {
	pthread_cond_t cv;
};

mxfs_cond_t *mxfs_pal_cond_create(void)
{
	mxfs_cond_t *c = calloc(1, sizeof(*c));

	if (!c)
		return NULL;

	if (pthread_cond_init(&c->cv, NULL) != 0) {
		free(c);
		return NULL;
	}

	return c;
}

void mxfs_pal_cond_destroy(mxfs_cond_t *c)
{
	if (!c)
		return;
	pthread_cond_destroy(&c->cv);
	free(c);
}

void mxfs_pal_cond_wait(mxfs_cond_t *c, mxfs_mutex_t *m)
{
	if (c && m)
		pthread_cond_wait(&c->cv, &m->mtx);
}

int mxfs_pal_cond_timedwait(mxfs_cond_t *c, mxfs_mutex_t *m,
			    uint64_t timeout_ms)
{
	struct timespec ts;
	int ret;

	if (!c || !m)
		return -EINVAL;

	clock_gettime(CLOCK_REALTIME, &ts);
	ts.tv_sec += (time_t)(timeout_ms / 1000);
	ts.tv_nsec += (long)((timeout_ms % 1000) * 1000000);
	if (ts.tv_nsec >= 1000000000L) {
		ts.tv_sec++;
		ts.tv_nsec -= 1000000000L;
	}

	ret = pthread_cond_timedwait(&c->cv, &m->mtx, &ts);
	if (ret == ETIMEDOUT)
		return -ETIMEDOUT;
	if (ret != 0)
		return -ret;
	return 0;
}

void mxfs_pal_cond_signal(mxfs_cond_t *c)
{
	if (c)
		pthread_cond_signal(&c->cv);
}

void mxfs_pal_cond_broadcast(mxfs_cond_t *c)
{
	if (c)
		pthread_cond_broadcast(&c->cv);
}

/* ─── TCP Networking ─── */

struct mxfs_sock {
	int fd;
	int is_udp;
	/* mxfs_pal_tcp_inject_partial: bytes the next send puts in the socket
	 * before it takes the full socket's EAGAIN (0 = off) */
	uint32_t inject_partial;
	/* mxfs_pal_tcp_inject_partial_hard: one EIO after those bytes instead */
	int inject_hard;
};

mxfs_sock_t *mxfs_pal_tcp_connect(const char *host, uint16_t port)
{
	mxfs_sock_t *s;
	struct sockaddr_in addr;
	int fd;
	int ret;

	if (!host)
		return NULL;

	fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
	if (fd < 0)
		return NULL;

	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_port = htons(port);

	ret = inet_pton(AF_INET, host, &addr.sin_addr);
	if (ret != 1) {
		close(fd);
		return NULL;
	}

	ret = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
	if (ret < 0) {
		close(fd);
		return NULL;
	}

	s = calloc(1, sizeof(*s));
	if (!s) {
		close(fd);
		return NULL;
	}

	s->fd = fd;
	s->is_udp = 0;
	return s;
}

mxfs_sock_t *mxfs_pal_tcp_listen(uint16_t port)
{
	mxfs_sock_t *s;
	struct sockaddr_in addr;
	int fd;
	int opt = 1;
	int ret;

	fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
	if (fd < 0)
		return NULL;

	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
#ifdef SO_REUSEPORT
	setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &opt, sizeof(opt));
#endif

	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_addr.s_addr = htonl(INADDR_ANY);
	addr.sin_port = htons(port);

	ret = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
	if (ret < 0) {
		close(fd);
		return NULL;
	}

	ret = listen(fd, 16);
	if (ret < 0) {
		close(fd);
		return NULL;
	}

	s = calloc(1, sizeof(*s));
	if (!s) {
		close(fd);
		return NULL;
	}

	s->fd = fd;
	s->is_udp = 0;
	return s;
}

/*
 * A user-mode process mounts no filesystem, so no two filesystems ever share
 * a port here; the key routes nothing and every listener gets its own socket.
 */
mxfs_sock_t *mxfs_pal_tcp_listen_keyed(uint16_t port, const void *key,
				       uint32_t key_off, uint32_t key_len)
{
	(void)key;
	(void)key_off;
	(void)key_len;
	return mxfs_pal_tcp_listen(port);
}

mxfs_sock_t *mxfs_pal_tcp_accept(mxfs_sock_t *listener)
{
	mxfs_sock_t *s;
	struct sockaddr_in addr;
	socklen_t addrlen = sizeof(addr);
	int fd;

	if (!listener)
		return NULL;

	fd = accept(listener->fd, (struct sockaddr *)&addr, &addrlen);
	if (fd < 0)
		return NULL;

	s = calloc(1, sizeof(*s));
	if (!s) {
		close(fd);
		return NULL;
	}

	s->fd = fd;
	s->is_udp = 0;
	return s;
}

/*
 * D-TCP-SEND-RETURNS-MID-MESSAGE-SO-THE-RETRY-MISFRAMES-THE-LOCK-STREAM, the
 * kernel PAL's tcp_send_whole_msg as a plain global (user mode has no module
 * parameters).  Once part of a message is in the socket, returning from the
 * middle of it leaves a fragment the peer reads as the start of a message, and
 * a caller that resends the whole message puts it behind that fragment.  1 =
 * once done > 0 an EAGAIN send keeps going (a dead peer's connection ends with
 * a hard error from the socket itself) and any other error returns -EPROTO, a
 * broken stream, which TCP's own send never returns, so the caller can tear
 * the connection down instead of resending (the default, as the kernel PAL's);
 * 0 = the control.
 */
static int mxfs_tcp_send_whole_msg = 1;

/* the next send on s puts `bytes` of its message in the socket and then takes
 * the EAGAIN of a full socket seven times in a row, as seven send timeouts
 * would; it sends nothing more meanwhile (the kernel PAL's injector, the same
 * here so the DLM's peer layer builds and behaves alike in both) */
void mxfs_pal_tcp_inject_partial(mxfs_sock_t *s, uint32_t bytes)
{
	if (s) {
		s->inject_hard = 0;
		s->inject_partial = bytes;
	}
}

void mxfs_pal_tcp_inject_partial_hard(mxfs_sock_t *s, uint32_t bytes)
{
	if (s) {
		s->inject_hard = 1;
		s->inject_partial = bytes;
	}
}

int mxfs_pal_tcp_send(mxfs_sock_t *s, const void *buf, uint32_t len)
{
	size_t done = 0;
	ssize_t n;
	uint32_t cut;
	int injected_eagain = 0;
	int eagain_n = 0;
	int hard;

	if (!s || !buf)
		return -EINVAL;
	cut = s->inject_partial;
	hard = s->inject_hard;
	s->inject_partial = 0;
	s->inject_hard = 0;
	if (cut >= len)
		cut = 0;
	if (!cut)
		hard = 0;

	while (done < len) {
		if (cut && done > 0 && hard) {
			/* one shot: a hard error mid-message (either arm returns) */
			hard = 0;
			n = -1;
			errno = EIO;
		} else if (cut && done > 0 && injected_eagain < 7) {
			injected_eagain++;
			n = -1;
			errno = EAGAIN;
		} else {
			n = send(s->fd, (const char *)buf + done,
				 cut && done == 0 ? cut : len - done,
				 MSG_NOSIGNAL);
		}
		if (n < 0) {
			if (errno == EINTR)
				continue;
			if (done > 0 && mxfs_tcp_send_whole_msg > 0) {
				if (errno == EAGAIN || errno == EWOULDBLOCK)
					continue;
				return -EPROTO;
			}
			/* the control: an injected full socket gives up as the
			 * kernel PAL does after its seventh send timeout */
			if (injected_eagain && ++eagain_n >= 7)
				return -ETIMEDOUT;
			if (injected_eagain)
				continue;
			return -errno;
		}
		if (n == 0)
			return done > 0 && mxfs_tcp_send_whole_msg > 0 ?
			       -EPROTO : -ECONNRESET;
		done += (size_t)n;
	}
	return 0;
}

/* TCP_INFO's tcpi_unacked, tcpi_retransmits and tcpi_last_ack_recv: the kernel
 * PAL reads the same three fields from the socket directly. */
int mxfs_pal_tcp_ack_state(mxfs_sock_t *s, uint32_t *unacked,
			   uint32_t *retransmits, uint32_t *last_ack_ms,
			   uint32_t *probes)
{
	struct tcp_info ti;
	socklen_t tl = sizeof(ti);

	if (!s || s->is_udp || s->fd < 0 || !unacked || !retransmits ||
	    !last_ack_ms || !probes)
		return -EINVAL;
	memset(&ti, 0, sizeof(ti));
	if (getsockopt(s->fd, IPPROTO_TCP, TCP_INFO, &ti, &tl) < 0)
		return -errno;
	*unacked = ti.tcpi_unacked;
	*retransmits = ti.tcpi_retransmits;
	*last_ack_ms = ti.tcpi_last_ack_recv;
	*probes = ti.tcpi_probes;
	return 0;
}

int mxfs_pal_tcp_recv(mxfs_sock_t *s, void *buf, uint32_t len)
{
	size_t done = 0;
	ssize_t n;

	if (!s || !buf)
		return -EINVAL;

	while (done < len) {
		n = recv(s->fd, (char *)buf + done, len - done, MSG_WAITALL);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -errno;
		}
		if (n == 0)
			return -ECONNRESET;
		done += (size_t)n;
	}
	return 0;
}

/*
 * User mode keeps the fixed liveness values it always set, whatever the
 * profile: aggressive keepalive that detects a dead peer in ~25 seconds (10 s
 * idle + 3 probes x 5 s) instead of the Linux default of ~2+ hours, and a
 * TCP_USER_TIMEOUT of 120 s for a hard-powered-off peer (no RST/FIN).  The
 * two-node profile is the kernel's (pal/linux/kern.c).
 */
#define MXFS_USER_TCP_KEEPIDLE_S	10
#define MXFS_USER_TCP_KEEPINTVL_S	5
#define MXFS_USER_TCP_KEEPCNT		3
#define MXFS_USER_TCP_USER_TIMEOUT_MS	120000

void mxfs_pal_tcp_liveness_values(bool two_node, int *keepidle_s, int *keepintvl_s,
				  int *keepcnt, int *user_timeout_ms)
{
	(void)two_node;
	*keepidle_s = MXFS_USER_TCP_KEEPIDLE_S;
	*keepintvl_s = MXFS_USER_TCP_KEEPINTVL_S;
	*keepcnt = MXFS_USER_TCP_KEEPCNT;
	*user_timeout_ms = MXFS_USER_TCP_USER_TIMEOUT_MS;
}

void mxfs_pal_tcp_set_liveness(mxfs_sock_t *s, bool two_node)
{
	int keepidle, keepintvl, keepcnt, user_timeout;
	unsigned int timeout;

	if (!s)
		return;
	mxfs_pal_tcp_liveness_values(two_node, &keepidle, &keepintvl, &keepcnt,
				     &user_timeout);
	setsockopt(s->fd, IPPROTO_TCP, TCP_KEEPIDLE, &keepidle, sizeof(keepidle));
	setsockopt(s->fd, IPPROTO_TCP, TCP_KEEPINTVL, &keepintvl, sizeof(keepintvl));
	setsockopt(s->fd, IPPROTO_TCP, TCP_KEEPCNT, &keepcnt, sizeof(keepcnt));
	timeout = (unsigned int)user_timeout;
	setsockopt(s->fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &timeout, sizeof(timeout));
}

void mxfs_pal_tcp_set_opts(mxfs_sock_t *s, bool two_node)
{
	int opt = 1;

	if (!s)
		return;

	/* Increase socket buffers for DLM traffic headroom */
	{
		int bufsize = 4 * 1024 * 1024;
		setsockopt(s->fd, SOL_SOCKET, SO_RCVBUF, &bufsize, sizeof(bufsize));
		setsockopt(s->fd, SOL_SOCKET, SO_SNDBUF, &bufsize, sizeof(bufsize));
	}

	setsockopt(s->fd, IPPROTO_TCP, TCP_NODELAY, &opt, sizeof(opt));
	setsockopt(s->fd, SOL_SOCKET, SO_KEEPALIVE, &opt, sizeof(opt));
	mxfs_pal_tcp_set_liveness(s, two_node);
}

void mxfs_pal_tcp_shutdown(mxfs_sock_t *s)
{
	if (!s)
		return;
	shutdown(s->fd, SHUT_RDWR);
}

void mxfs_pal_tcp_close(mxfs_sock_t *s)
{
	if (!s)
		return;
	shutdown(s->fd, SHUT_RDWR);
	close(s->fd);
	free(s);
}

int mxfs_pal_tcp_queued(mxfs_sock_t *s, uint32_t *inq, uint32_t *outq, uint32_t *unsent)
{
	int v;

	*inq = *outq = *unsent = 0;
	if (!s || s->is_udp || s->fd < 0)
		return -EINVAL;
	if (ioctl(s->fd, SIOCINQ, &v) == 0 && v > 0)
		*inq = (uint32_t)v;
	if (ioctl(s->fd, SIOCOUTQ, &v) == 0 && v > 0)
		*outq = (uint32_t)v;
	if (ioctl(s->fd, SIOCOUTQNSD, &v) == 0 && v > 0)
		*unsent = (uint32_t)v;
	return 0;
}

int mxfs_pal_tcp_getpeername(mxfs_sock_t *s, char *buf, size_t buf_len)
{
	struct sockaddr_in addr;
	socklen_t addrlen = sizeof(addr);

	if (!s || !buf || buf_len < 16)
		return -EINVAL;

	if (getpeername(s->fd, (struct sockaddr *)&addr, &addrlen) < 0)
		return -errno;

	if (!inet_ntop(AF_INET, &addr.sin_addr, buf, (socklen_t)buf_len))
		return -errno;

	return 0;
}

/* ─── UDP Networking ─── */

mxfs_sock_t *mxfs_pal_udp_open(uint16_t port)
{
	mxfs_sock_t *s;
	struct sockaddr_in addr;
	int fd;
	int opt = 1;
	int ret;

	fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
	if (fd < 0)
		return NULL;

	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_addr.s_addr = htonl(INADDR_ANY);
	addr.sin_port = htons(port);

	ret = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
	if (ret < 0) {
		close(fd);
		return NULL;
	}

	s = calloc(1, sizeof(*s));
	if (!s) {
		close(fd);
		return NULL;
	}

	s->fd = fd;
	s->is_udp = 1;
	return s;
}

void mxfs_pal_udp_shutdown(mxfs_sock_t *s)
{
	if (!s)
		return;
	shutdown(s->fd, SHUT_RDWR);
}

void mxfs_pal_udp_close(mxfs_sock_t *s)
{
	if (!s)
		return;
	close(s->fd);
	free(s);
}

int mxfs_pal_udp_sendto(mxfs_sock_t *s, const void *buf, uint32_t len,
			const char *host, uint16_t port)
{
	struct sockaddr_in dest;
	ssize_t n;

	if (!s || !buf || !host)
		return -EINVAL;

	memset(&dest, 0, sizeof(dest));
	dest.sin_family = AF_INET;
	dest.sin_port = htons(port);
	if (inet_pton(AF_INET, host, &dest.sin_addr) != 1)
		return -EINVAL;

	n = sendto(s->fd, buf, len, 0, (struct sockaddr *)&dest, sizeof(dest));
	if (n < 0)
		return -errno;
	return 0;
}

int mxfs_pal_udp_recvfrom(mxfs_sock_t *s, void *buf, uint32_t len,
			  char *from_host, size_t host_len,
			  uint16_t *from_port)
{
	struct sockaddr_in sender;
	socklen_t slen = sizeof(sender);
	ssize_t n;

	if (!s || !buf)
		return -EINVAL;

	n = recvfrom(s->fd, buf, len, 0, (struct sockaddr *)&sender, &slen);
	if (n < 0) {
		if (errno == EAGAIN || errno == EWOULDBLOCK)
			return -ETIMEDOUT;
		return -errno;
	}

	if (from_host && host_len > 0) {
		inet_ntop(AF_INET, &sender.sin_addr, from_host, (socklen_t)host_len);
	}
	if (from_port)
		*from_port = ntohs(sender.sin_port);

	return (int)n;
}

int mxfs_pal_udp_join_multicast(mxfs_sock_t *s, const char *group)
{
	struct ip_mreq mreq;
	uint8_t ttl = 1;
	uint8_t loop = 1;
	int ret;

	if (!s || !group)
		return -EINVAL;

	memset(&mreq, 0, sizeof(mreq));
	if (inet_pton(AF_INET, group, &mreq.imr_multiaddr) != 1)
		return -EINVAL;
	mreq.imr_interface.s_addr = htonl(INADDR_ANY);

	ret = setsockopt(s->fd, IPPROTO_IP, IP_ADD_MEMBERSHIP,
			 &mreq, sizeof(mreq));
	if (ret < 0)
		return -errno;

	setsockopt(s->fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof(ttl));
	setsockopt(s->fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, sizeof(loop));

	return 0;
}

int mxfs_pal_udp_set_broadcast(mxfs_sock_t *s)
{
	int opt = 1;

	if (!s)
		return -EINVAL;

	if (setsockopt(s->fd, SOL_SOCKET, SO_BROADCAST, &opt, sizeof(opt)) < 0)
		return -errno;
	return 0;
}

int mxfs_pal_udp_set_recv_timeout(mxfs_sock_t *s, uint32_t timeout_ms)
{
	struct timeval tv;

	if (!s)
		return -EINVAL;

	tv.tv_sec = timeout_ms / 1000;
	tv.tv_usec = (timeout_ms % 1000) * 1000;

	if (setsockopt(s->fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) < 0)
		return -errno;
	return 0;
}

/* ─── Time ─── */

uint64_t mxfs_pal_time_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

uint64_t mxfs_pal_time_us(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)ts.tv_nsec / 1000ULL;
}

uint64_t mxfs_pal_time_real_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_REALTIME, &ts);
	return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

void mxfs_pal_sleep_ms(uint32_t ms)
{
	struct timespec ts;

	ts.tv_sec = ms / 1000;
	ts.tv_nsec = (long)(ms % 1000) * 1000000L;

	while (nanosleep(&ts, &ts) < 0 && errno == EINTR)
		; /* retry on signal */
}

void mxfs_pal_sleep_us(uint32_t us)
{
	struct timespec ts;

	ts.tv_sec = us / 1000000;
	ts.tv_nsec = (long)(us % 1000000) * 1000L;

	while (nanosleep(&ts, &ts) < 0 && errno == EINTR)
		; /* retry on signal */
}

/* User-mode has no TASK_UNINTERRUPTIBLE distinction; the kernel backend's
 * D-state hazard (see pal.h) does not exist here.  What is kept is the wake:
 * on a PAL thread the sleep waits on the thread's own condition, so
 * mxfs_pal_thread_wake ends it early as wake_up_process does in the kernel;
 * on any other thread it is the plain sleep. */
void mxfs_pal_sleep_ms_interruptible(uint32_t ms)
{
	struct mxfs_thread *t = mxfs_thread_self;
	struct timespec ts;

	if (!t) {
		mxfs_pal_sleep_ms(ms);
		return;
	}
	clock_gettime(CLOCK_MONOTONIC, &ts);
	ts.tv_sec += ms / 1000;
	ts.tv_nsec += (long)(ms % 1000) * 1000000L;
	if (ts.tv_nsec >= 1000000000L) {
		ts.tv_sec++;
		ts.tv_nsec -= 1000000000L;
	}
	pthread_mutex_lock(&t->wake_lock);
	while (!t->wake_pending) {
		if (pthread_cond_timedwait(&t->wake_cond, &t->wake_lock, &ts) == ETIMEDOUT)
			break;
	}
	t->wake_pending = 0;
	pthread_mutex_unlock(&t->wake_lock);
}

void mxfs_pal_cond_resched(void)
{
	/* Userspace threads are preemptible — no-op */
}

/* ─── Logging ─── */

void mxfs_pal_log(int level, const char *fmt, ...)
{
	va_list ap;
	const char *prefix;
	FILE *out;

	switch (level) {
	case MXFS_LOG_DEBUG: prefix = "DEBUG"; out = stdout; break;
	case MXFS_LOG_INFO:  prefix = "INFO";  out = stdout; break;
	case MXFS_LOG_WARN:  prefix = "WARN";  out = stderr; break;
	case MXFS_LOG_ERR:   prefix = "ERROR"; out = stderr; break;
	default:             prefix = "???";   out = stderr; break;
	}

	/* MXFS_LOG_MS set: each line carries the PAL clock, to time a race
	 * between threads from the log alone */
	{
		static int stamp = -1;

		if (stamp < 0)
			stamp = getenv("MXFS_LOG_MS") != NULL;
		if (stamp)
			fprintf(out, "%llu ", (unsigned long long)mxfs_pal_time_ms());
	}
	fprintf(out, "mxfs [%s]: ", prefix);
	va_start(ap, fmt);
	vfprintf(out, fmt, ap);
	va_end(ap);

	/* Ensure newline */
	if (fmt[0] != '\0' && fmt[strlen(fmt) - 1] != '\n')
		fprintf(out, "\n");
	fflush(out);
}

/* A tool's run is short and its output is read whole: every line prints. */
void mxfs_pal_log_repeating(int level, const char *fmt, ...)
{
	va_list ap;
	char line[1024];

	va_start(ap, fmt);
	vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	mxfs_pal_log(level, "%s", line);
}

/* A tool prints its refusal on its own terminal: nothing to hand on. */
void mxfs_pal_log_capture_begin(char *buf, size_t len)
{
	if (buf && len)
		buf[0] = '\0';
}

void mxfs_pal_log_capture_end(void)
{
}

/* ─── Fail-stop ─── */

/*
 * the user-build half of the fail-stop contract (see pal.h).  A tool
 * has no shared-storage state to protect the way a mounted node does, but it
 * must not continue past an invariant it just proved it cannot uphold either —
 * so it aborts, which also leaves a core for the operator.
 */
void mxfs_pal_failstop_fn(const char *fmt, ...)
{
	va_list ap;

	fprintf(stderr, "mxfs FAIL-STOP: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fprintf(stderr, "\n");
	fflush(stderr);
	abort();
}

/* ─── Deferred one-shot call ─── */

struct mxfs_defer_arg {
	void (*fn)(void *);
	void *arg;
};

static void *mxfs_defer_thread(void *p)
{
	struct mxfs_defer_arg *d = p;
	void (*fn)(void *) = d->fn;
	void *arg = d->arg;

	free(d);
	fn(arg);
	return NULL;
}

int mxfs_pal_defer(void (*fn)(void *), void *arg)
{
	struct mxfs_defer_arg *d;
	pthread_attr_t attr;
	pthread_t tid;
	int ret;

	if (!fn)
		return -EINVAL;

	d = calloc(1, sizeof(*d));
	if (!d)
		return -ENOMEM;
	d->fn = fn;
	d->arg = arg;

	/* Detached: nothing joins this, and the caller is told only whether the
	 * call was queued — exactly the kernel workqueue semantics. */
	pthread_attr_init(&attr);
	pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	ret = pthread_create(&tid, &attr, mxfs_defer_thread, d);
	pthread_attr_destroy(&attr);
	if (ret != 0) {
		free(d);
		return -ret;
	}
	return 0;
}

/* ─── Sorting ─── */

void mxfs_pal_sort(void *base, size_t nmemb, size_t size,
		   int (*comp)(const void *, const void *))
{
	qsort(base, nmemb, size, comp);
}

/* ─── SCSI PR ───
 *
 * Linux userspace SCSI PR uses SG_IO ioctl to send SCSI persistent
 * reservation commands directly to the device.
 *
 * PR Service Actions (for PERSISTENT RESERVE OUT, opcode 0x5F):
 *   0x00 = REGISTER
 *   0x01 = RESERVE
 *   0x04 = PREEMPT
 *   0x06 = REGISTER AND IGNORE EXISTING KEY
 *
 * PR Type for RESERVE/PREEMPT:
 *   0x05 = WRITE EXCLUSIVE - REGISTRANTS ONLY
 *
 * PERSISTENT RESERVE IN (opcode 0x5E):
 *   0x00 = READ KEYS
 */

#define PR_OUT_CMD       0x5F
#define PR_IN_CMD        0x5E
#define PR_SA_REGISTER   0x00
#define PR_SA_RESERVE    0x01
#define PR_SA_PREEMPT    0x04
#define PR_SA_PREEMPT_ABORT 0x05
#define PR_SA_REG_IGNORE 0x06
#define PR_SA_READ_KEYS  0x00
#define PR_SA_READ_RESV  0x01
#define PR_SA_READ_FULL_STATUS 0x03
#define PR_TYPE_WR_EX_RO 0x05
#define PR_TYPE_WR_EX_AR 0x07

static int scsi_pr_out(int fd, uint8_t sa, uint64_t key,
		       uint64_t sa_key, uint8_t type)
{
	uint8_t cdb[10];
	uint8_t param[24];
	struct sg_io_hdr io;
	uint8_t sense[32];
	int ret;

	memset(cdb, 0, sizeof(cdb));
	cdb[0] = PR_OUT_CMD;
	cdb[1] = sa;
	/* SPC PROUT CDB byte 2 = SCOPE (bits 7-4) | TYPE (bits 3-0).  LU_SCOPE
	 * is 0, so the type belongs in the LOW nibble.  this backend
	 * shifted it into the SCOPE field, which sent scope=<type>, type=0 on
	 * every PROUT — the kernel backend and upstream sd_pr_out_command()
	 * (`cmd[2] = type`) both put it low. */
	cdb[2] = type & 0x0F;
	/* Parameter list length = 24 */
	cdb[7] = 0;
	cdb[8] = 24;

	memset(param, 0, sizeof(param));
	/* Reservation key (current) at offset 0, big-endian */
	param[0] = (uint8_t)(key >> 56);
	param[1] = (uint8_t)(key >> 48);
	param[2] = (uint8_t)(key >> 40);
	param[3] = (uint8_t)(key >> 32);
	param[4] = (uint8_t)(key >> 24);
	param[5] = (uint8_t)(key >> 16);
	param[6] = (uint8_t)(key >> 8);
	param[7] = (uint8_t)(key);
	/* Service action reservation key at offset 8 */
	param[8]  = (uint8_t)(sa_key >> 56);
	param[9]  = (uint8_t)(sa_key >> 48);
	param[10] = (uint8_t)(sa_key >> 40);
	param[11] = (uint8_t)(sa_key >> 32);
	param[12] = (uint8_t)(sa_key >> 24);
	param[13] = (uint8_t)(sa_key >> 16);
	param[14] = (uint8_t)(sa_key >> 8);
	param[15] = (uint8_t)(sa_key);

	memset(&io, 0, sizeof(io));
	io.interface_id = 'S';
	io.dxfer_direction = SG_DXFER_TO_DEV;
	io.cmd_len = sizeof(cdb);
	io.cmdp = cdb;
	io.dxfer_len = sizeof(param);
	io.dxferp = param;
	io.sbp = sense;
	io.mx_sb_len = sizeof(sense);
	io.timeout = 30000; /* 30 seconds */

	ret = ioctl(fd, SG_IO, &io);
	if (ret < 0)
		return -errno;

	if (io.status != 0) {
		/* Check for RESERVATION CONFLICT (status 0x18) */
		if (io.status == 0x18 || io.masked_status == 0x0C)
			return -EBUSY;
		return -EIO;
	}

	return 0;
}

static int scsi_pr_in_read_keys(int fd, uint64_t *keys, int max_keys,
				int *count, uint32_t *generation, int *total)
{
	uint8_t cdb[10];
	uint8_t *resp;
	struct sg_io_hdr io;
	uint8_t sense[32];
	uint32_t resp_len;
	uint32_t addl_len;
	int nkeys;
	int i;
	int ret;

	resp_len = 8 + (uint32_t)max_keys * 8;
	resp = calloc(1, resp_len);
	if (!resp)
		return -ENOMEM;

	memset(cdb, 0, sizeof(cdb));
	cdb[0] = PR_IN_CMD;
	cdb[1] = PR_SA_READ_KEYS;
	cdb[7] = (uint8_t)((resp_len >> 8) & 0xFF);
	cdb[8] = (uint8_t)(resp_len & 0xFF);

	memset(&io, 0, sizeof(io));
	io.interface_id = 'S';
	io.dxfer_direction = SG_DXFER_FROM_DEV;
	io.cmd_len = sizeof(cdb);
	io.cmdp = cdb;
	io.dxfer_len = resp_len;
	io.dxferp = resp;
	io.sbp = sense;
	io.mx_sb_len = sizeof(sense);
	io.timeout = 30000;

	ret = ioctl(fd, SG_IO, &io);
	if (ret < 0) {
		free(resp);
		return -errno;
	}

	if (io.status != 0) {
		free(resp);
		return -EIO;
	}

	/* Parse response: 4-byte generation, 4-byte additional length, then keys */
	if (generation)
		*generation = ((uint32_t)resp[0] << 24) | ((uint32_t)resp[1] << 16) |
			      ((uint32_t)resp[2] << 8) | (uint32_t)resp[3];

	addl_len = ((uint32_t)resp[4] << 24) | ((uint32_t)resp[5] << 16) |
		   ((uint32_t)resp[6] << 8) | (uint32_t)resp[7];

	/* ADDITIONAL LENGTH counts every descriptor the TARGET holds, not the
	 * number that fit in our allocation.  Report it so the caller can tell
	 * a complete view from a truncated one — see the contract in pal.h. */
	if (total)
		*total = (int)(addl_len / 8);

	nkeys = (int)(addl_len / 8);
	if (nkeys > max_keys)
		nkeys = max_keys;

	for (i = 0; i < nkeys; i++) {
		int off = 8 + i * 8;

		keys[i] = ((uint64_t)resp[off] << 56) |
			  ((uint64_t)resp[off + 1] << 48) |
			  ((uint64_t)resp[off + 2] << 40) |
			  ((uint64_t)resp[off + 3] << 32) |
			  ((uint64_t)resp[off + 4] << 24) |
			  ((uint64_t)resp[off + 5] << 16) |
			  ((uint64_t)resp[off + 6] << 8) |
			  (uint64_t)resp[off + 7];
	}

	*count = nkeys;
	free(resp);
	return 0;
}

int mxfs_pal_scsi_pr_register(mxfs_bdev_t *dev, uint64_t key)
{
	if (!dev)
		return -EINVAL;
	/* PLAIN REGISTER (SA 0x00), reservation key 0.  A nexus that
	 * already holds a registration answers RESERVATION CONFLICT (-EBUSY
	 * from scsi_pr_out) and nothing changes — that is a predecessor
	 * incarnation's retained fence target; see pal.h. */
	int ret = scsi_pr_out(dev->fd, PR_SA_REGISTER, 0, key, 0);

	if (ret == -EBUSY)
		return -EEXIST;
	return ret;
}

/* One file descriptor is one path: there is never a late path to fill. */
int mxfs_pal_scsi_pr_fill_paths(mxfs_bdev_t *dev, uint64_t key,
				uint64_t fence_ms, int *added)
{
	(void)dev; (void)key; (void)fence_ms;
	if (added)
		*added = 0;
	return 0;
}

/* user mode issues no commands that a reset could strand */
void mxfs_pal_scsi_reset_watch(mxfs_bdev_t *dev, bool on)
{
	(void)dev; (void)on;
}

/* One file descriptor is one path: never a multipath map. */
int mxfs_pal_scsi_pr_own_nexuses(mxfs_bdev_t *dev, uint64_t key, uint32_t type,
				 int *good, int *paths)
{
	(void)dev; (void)key; (void)type;
	if (good)
		*good = 0;
	if (paths)
		*paths = 0;
	return 1;
}

/* One file descriptor is one path: no per-path registrations to ask. */
int mxfs_pal_scsi_pr_known_paths_preempted(mxfs_bdev_t *dev, uint64_t key,
					   int *known, int *preempted,
					   int *unanswered)
{
	(void)dev; (void)key;
	*known = *preempted = *unanswered = 0;
	return 1;
}

int mxfs_pal_scsi_pr_collapse_to_one_nexus(mxfs_bdev_t *dev, uint64_t key,
					   uint32_t type)
{
	(void)dev; (void)key; (void)type;
	return 1;
}

int mxfs_pal_scsi_pr_register_replace(mxfs_bdev_t *dev, uint64_t key)
{
	if (!dev)
		return -EINVAL;
	/* REGISTER AND IGNORE EXISTING KEY: old_key=0, new_key=key */
	return scsi_pr_out(dev->fd, PR_SA_REG_IGNORE, 0, key, 0);
}

int mxfs_pal_scsi_pr_register_swap(mxfs_bdev_t *dev, uint64_t old_key,
				   uint64_t new_key)
{
	int ret;

	if (!dev || !old_key)
		return -EINVAL;
	/* REGISTER rk=old_key sark=new_key — executed only if this
	 * nexus holds old_key; RESERVATION CONFLICT (-EBUSY from scsi_pr_out)
	 * means it does not and nothing changed. */
	ret = scsi_pr_out(dev->fd, PR_SA_REGISTER, old_key, new_key, 0);
	return ret == -EBUSY ? -ENOKEY : ret;
}

int mxfs_pal_scsi_pr_register_rest(mxfs_bdev_t *dev, uint64_t key)
{
	/* one nexus per descriptor: the swap covered it */
	return (!dev || !key) ? -EINVAL : 0;
}

int mxfs_pal_scsi_pr_unregister_key(mxfs_bdev_t *dev, uint64_t key)
{
	int ret;

	if (!dev || !key)
		return -EINVAL;
	/* REGISTER rk=key sark=0: executed only if this nexus holds key */
	ret = scsi_pr_out(dev->fd, PR_SA_REGISTER, key, 0, 0);
	return ret == -EBUSY ? -ENOKEY : ret;
}

int mxfs_pal_scsi_pr_reserve(mxfs_bdev_t *dev, uint64_t key, uint32_t type)
{
	if (!dev)
		return -EINVAL;
	if (type != PR_TYPE_WR_EX_RO && type != PR_TYPE_WR_EX_AR)
		return -EINVAL;

	/* RESERVATION CONFLICT is returned VERBATIM as -EBUSY, not
	 * folded into 0.  See the contract in pal.h — under an all-registrants
	 * type a conflict from a registered requester is abnormal and means the
	 * reservation in force has the wrong type/scope, or our registration is
	 * gone.  Only the caller can read back and classify that. */
	return scsi_pr_out(dev->fd, PR_SA_RESERVE, key, 0, (uint8_t)type);
}

int mxfs_pal_scsi_pr_report_capabilities(mxfs_bdev_t *dev,
					 struct mxfs_pal_pr_caps *out)
{
	uint8_t cdb[10];
	uint8_t resp[8];
	struct sg_io_hdr io;
	uint8_t sense[32];
	int ret;

	if (!dev || !out)
		return -EINVAL;

	memset(out, 0, sizeof(*out));
	/* User-mode talks to the device node directly, so if we can issue the
	 * CDB at all we can issue PREEMPT AND ABORT too. */
	out->abort_capable = true;

	memset(cdb, 0, sizeof(cdb));
	memset(resp, 0, sizeof(resp));
	cdb[0] = PR_IN_CMD;
	cdb[1] = 0x02;                      /* REPORT CAPABILITIES */
	cdb[7] = (uint8_t)((sizeof(resp) >> 8) & 0xFF);
	cdb[8] = (uint8_t)(sizeof(resp) & 0xFF);

	memset(&io, 0, sizeof(io));
	memset(sense, 0, sizeof(sense));
	io.interface_id = 'S';
	io.dxfer_direction = SG_DXFER_FROM_DEV;
	io.cmd_len = sizeof(cdb);
	io.cmdp = cdb;
	io.dxfer_len = sizeof(resp);
	io.dxferp = resp;
	io.sbp = sense;
	io.mx_sb_len = sizeof(sense);
	io.timeout = 30000;

	if (ioctl(dev->fd, SG_IO, &io) < 0)
		return -errno;
	if (io.status == 0x02 /* CHECK CONDITION */) {
		/* ILLEGAL REQUEST -> the target does not implement SA 0x02. */
		if (io.sb_len_wr > 2 && (sense[2] & 0x0F) == 0x05)
			return -EOPNOTSUPP;
		return -EIO;
	}
	if (io.status != 0)
		return -EIO;

	out->ptpl_c    = !!(resp[2] & 0x01);
	out->atp_c     = !!(resp[2] & 0x04);
	out->sip_c     = !!(resp[2] & 0x08);
	out->crh       = !!(resp[2] & 0x10);
	out->ptpl_a    = !!(resp[3] & 0x01);
	out->tmv       = !!(resp[3] & 0x80);
	out->type_mask = ((uint16_t)resp[4] << 8) | (uint16_t)resp[5];
	out->we_ro     = out->tmv && !!(resp[4] & 0x20);
	/* WR_EX_AR is type 7h == byte 4 bit 7. */
	out->we_ar     = out->tmv && !!(resp[4] & 0x80);
	(void)ret;
	return 0;
}

/*
 * 0.89.13 — the LUN's identity (pal.h mxfs_pal_scsi_target_id).
 *
 * The kernel build reads this out of the scan-time INQUIRY data and the
 * cached device-identification VPD page; user mode has neither, so it issues
 * the two INQUIRYs itself.  The designator preference and the string form
 * below deliberately MIRROR the kernel's scsi_vpd_lun_id(), because a
 * deployment's contract is written once and must resolve to the same
 * identity whichever build reads the LUN.
 */
static uint8_t inquiry_designator_prio(const uint8_t *d)
{
	if (d[1] & 0x30)            /* not associated with the logical unit */
		return 0;
	if (d[3] == 0)              /* invalid length */
		return 0;

	switch (d[1] & 0x0f) {
	case 8:                                     /* SCSI name string       */
		return 9;
	case 3:                                     /* NAA                    */
		switch (d[4] >> 4) {
		case 6: return 8;                       /* registered extended    */
		case 5: return 5;                       /* registered             */
		case 4: return 4;                       /* extended               */
		case 3: return 1;                       /* locally assigned       */
		default: break;
		}
		break;
	case 2:                                     /* EUI-64                 */
		switch (d[3]) {
		case 16: return 7;
		case 12: return 6;
		case 8:  return 3;
		default: break;
		}
		break;
	case 1:                                     /* T10 vendor ID          */
		return 1;
	default:
		break;
	}
	return 0;
}

static int inquiry_hexcat(char *out, size_t outsz, const char *prefix,
			  const uint8_t *src, size_t len)
{
	size_t need = strlen(prefix) + len * 2 + 1;
	size_t i;

	if (need > outsz)
		return -ENAMETOOLONG;
	strcpy(out, prefix);
	for (i = 0; i < len; i++)
		sprintf(out + strlen(prefix) + i * 2, "%02x", src[i]);
	return 0;
}

static int scsi_inquiry(int fd, int evpd, uint8_t page, uint8_t *resp,
			uint32_t resp_len)
{
	uint8_t cdb[6];
	struct sg_io_hdr io;
	uint8_t sense[32];

	memset(cdb, 0, sizeof(cdb));
	cdb[0] = 0x12;                      /* INQUIRY */
	cdb[1] = evpd ? 0x01 : 0x00;
	cdb[2] = evpd ? page : 0x00;
	cdb[3] = (uint8_t)(resp_len >> 8);
	cdb[4] = (uint8_t)resp_len;

	memset(resp, 0, resp_len);
	memset(&io, 0, sizeof(io));
	io.interface_id = 'S';
	io.dxfer_direction = SG_DXFER_FROM_DEV;
	io.cmd_len = sizeof(cdb);
	io.cmdp = cdb;
	io.dxfer_len = resp_len;
	io.dxferp = resp;
	io.sbp = sense;
	io.mx_sb_len = sizeof(sense);
	io.timeout = 30000;

	if (ioctl(fd, SG_IO, &io) < 0)
		return -errno;
	if (io.status != 0)
		return -EIO;
	return 0;
}

static void inquiry_field(char *out, size_t outsz, const uint8_t *src,
			  size_t srclen)
{
	size_t n;

	if (!out || outsz == 0)
		return;
	out[0] = '\0';
	if (srclen > outsz - 1)
		srclen = outsz - 1;
	memcpy(out, src, srclen);
	out[srclen] = '\0';
	n = srclen;
	while (n > 0 && (out[n - 1] == ' ' || out[n - 1] == '\t'))
		out[--n] = '\0';
}

/*
 * THE WITNESSED LOGICAL UNIT RESET IS NOT AVAILABLE IN USER MODE.
 *
 * The kernel build performs it by executing a node-local helper and checking
 * its report against a nonce it generated; a user-mode build of this code IS
 * the userspace side and has no such separation to offer -- there would be
 * nobody to bind the answer to.  So this reports that the platform does not
 * provide the operation, and reports it as NOT_RUN, which is the one verdict
 * that says nothing was issued.  A caller that receives it refuses, which is
 * exactly what a build with no way to retire a dead nexus's work must do.
 */
const char *mxfs_pal_lu_reset_verdict_name(int v)
{
	switch (v) {
	case MXFS_PAL_LURESET_REFUSED:       return "REFUSED";
	case MXFS_PAL_LURESET_WITNESSED:     return "WITNESSED";
	case MXFS_PAL_LURESET_INDETERMINATE: return "INDETERMINATE";
	default:                             return "NOT_RUN";
	}
}

/* 0.89.33 — see pal.h.  The buffer is static and written once: callers hold
 * the pointer and compare against it, and no user-mode caller can free it. */
const char *mxfs_pal_kernel_release(void)
{
	static char rel[68];
	struct utsname u;

	if (rel[0])
		return rel;
	if (uname(&u) == 0)
		snprintf(rel, sizeof(rel), "%s", u.release);
	else
		snprintf(rel, sizeof(rel), "unknown");
	return rel;
}

/* 0.89.80 — see pal.h.  A user-mode build has no build kernel and no libiscsi
 * headers of its own, so nothing here can be admitted by fingerprint. */
const char *mxfs_pal_kernel_build_release(void)
{
	return "";
}

const char *mxfs_pal_libiscsi_fingerprint(void)
{
	return "absent:user-mode";
}

int mxfs_pal_lu_reset_witness(const struct mxfs_pal_lu_reset_req *req,
			      struct mxfs_pal_lu_reset_result *out)
{
	(void)req;
	if (!out)
		return -EINVAL;
	memset(out, 0, sizeof(*out));
	out->verdict = MXFS_PAL_LURESET_NOT_RUN;
	snprintf(out->reason, sizeof(out->reason), "no-user-mode-lu-reset-witness");
	return -EOPNOTSUPP;
}

int mxfs_pal_lu_reset_init(void)
{
	return 0;
}

void mxfs_pal_lu_reset_exit(void)
{
}

/* The DRBD attachment is a kernel attachment: user mode has no DRBD device to
 * admit, fence or emulate a swap on. */
int mxfs_pal_bdev_drbd_minor(mxfs_bdev_t *dev)
{
	(void)dev;
	return -ENODEV;
}

int mxfs_pal_drbd_witness(mxfs_bdev_t *dev, int mode,
			  struct mxfs_pal_drbd_report *out)
{
	(void)dev;
	(void)mode;
	if (!out)
		return -EINVAL;
	memset(out, 0, sizeof(*out));
	snprintf(out->reason, sizeof(out->reason), "no-user-mode-drbd-witness");
	return -EOPNOTSUPP;
}

int mxfs_pal_drbd_init(void)
{
	return 0;
}

void mxfs_pal_drbd_exit(void)
{
}

int mxfs_pal_drbd_cas_attach(mxfs_bdev_t *dev, uint64_t region_off,
			     unsigned int index, const uint8_t fs_uuid[16],
			     const char *endpoint, const char *peer_endpoint)
{
	(void)dev; (void)region_off; (void)index; (void)fs_uuid;
	(void)endpoint; (void)peer_endpoint;
	return -EOPNOTSUPP;
}

void mxfs_pal_drbd_cas_detach(mxfs_bdev_t *dev)
{
	(void)dev;
}

void mxfs_pal_drbd_cas_peer_fenced(mxfs_bdev_t *dev)
{
	(void)dev;
}

/* The shared attachment's swap is the kernel's; user mode attaches none. */
int mxfs_pal_shared_cas_attach(mxfs_bdev_t *dev, uint64_t region_off,
			       unsigned int index, const uint8_t fs_uuid[16],
			       const char *endpoint, const char *peer_endpoint,
			       const uint8_t host[16], const uint8_t boot[16])
{
	(void)dev; (void)region_off; (void)index; (void)fs_uuid;
	(void)endpoint; (void)peer_endpoint; (void)host; (void)boot;
	return -EOPNOTSUPP;
}

/* The shared attachment's fence channels are the kernel's; user mode has
 * neither, so nothing it asks is ever evidence. */
int mxfs_pal_fence_helper(int mode, const uint8_t host[16], const uint8_t boot[16],
			  struct mxfs_pal_fenceh_report *out)
{
	(void)mode; (void)host; (void)boot;
	if (out)
		memset(out, 0, sizeof(*out));
	return -EOPNOTSUPP;
}

int mxfs_pal_fence_req_post(const struct mxfs_pal_fence_req *r)
{
	(void)r;
	return -EOPNOTSUPP;
}

int mxfs_pal_fence_req_boot_confirmed(const uint8_t fs_uuid[16],
				      const uint8_t host[16], const uint8_t boot[16])
{
	(void)fs_uuid; (void)host; (void)boot;
	return 0;
}

uint64_t mxfs_pal_fence_req_id_for_boot(const uint8_t fs_uuid[16],
					const uint8_t host[16], const uint8_t boot[16])
{
	(void)fs_uuid; (void)host; (void)boot;
	return 0;
}

bool mxfs_pal_fence_confirm_channel(void)
{
	return false;
}

bool mxfs_pal_shared_cas_on(mxfs_bdev_t *dev)
{
	(void)dev;
	return false;
}

void mxfs_pal_shared_cas_set_fenced(mxfs_bdev_t *dev,
				    int (*fenced)(void *data, const uint8_t *host,
						  const uint8_t *boot, int act),
				    void *data)
{
	(void)dev;
	(void)fenced;
	(void)data;
}

int mxfs_pal_shared_cas_peer_boot(mxfs_bdev_t *dev, uint8_t host[16],
				  uint8_t boot[16])
{
	(void)dev; (void)host; (void)boot;
	return -ENODEV;
}

/* The quorum lease is the kernel's: user mode never holds the vote, so it can
 * arm nothing and nothing it reports is evidence. */
int mxfs_pal_quorum_arm(const char *peer, char *why, size_t whylen)
{
	(void)peer;
	snprintf(why, whylen, "user mode has no quorum channel");
	return -EOPNOTSUPP;
}

void mxfs_pal_quorum_disarm(void)
{
}

int mxfs_pal_quorum_peer_gone(const char *peer, uint64_t alive_ms,
			      uint64_t *gone_ms, char *why, size_t whylen)
{
	(void)peer; (void)alive_ms;
	*gone_ms = 0;
	snprintf(why, whylen, "user mode has no quorum channel");
	return 0;
}

void mxfs_pal_quorum_gate(const char *site)
{
	(void)site;
}

int mxfs_pal_quorum_host_absent(const uint8_t host[16], uint64_t *absent_ms)
{
	(void)host;
	*absent_ms = 0;
	return 0;
}

int mxfs_pal_quorum_peer_boot(const char *peer, uint8_t host[16], uint8_t boot[16])
{
	(void)peer; (void)host; (void)boot;
	return 0;
}

uint64_t mxfs_pal_quorum_takeover_ms(void)
{
	return 0;
}

void mxfs_pal_quorum_close_ask(uint32_t node, uint64_t incarnation)
{
	(void)node; (void)incarnation;
}

int mxfs_pal_quorum_close_asked(uint32_t node, uint64_t incarnation)
{
	(void)node; (void)incarnation;
	return 0;
}

void mxfs_pal_quorum_closed_post(uint32_t node, uint64_t incarnation)
{
	(void)node; (void)incarnation;
}

int mxfs_pal_quorum_peer_closed(uint32_t node, uint64_t incarnation)
{
	(void)node; (void)incarnation;
	return 0;
}

int mxfs_pal_bdev_lu_ident(mxfs_bdev_t *dev, uint8_t *out, int max)
{
	(void)dev; (void)out; (void)max;
	return 0;
}

int mxfs_pal_lu_paths_offline(const uint8_t *ident, int len, int *npaths)
{
	(void)ident; (void)len;
	*npaths = 0;
	return 0;
}

/* user mode: one file or device, no paths to choose between */
int mxfs_pal_bdev_path_unanswered(mxfs_bdev_t *dev, unsigned long issued)
{
	(void)dev;
	(void)issued;
	return 0;
}

/* user mode: no path cache */
unsigned long mxfs_pal_bdev_cached_path(mxfs_bdev_t *dev)
{
	(void)dev;
	return 0;
}

bool mxfs_pal_ipv4_is_local(const char *addr)
{
	struct ifaddrs *ifa, *i;
	struct in_addr want;
	bool hit = false;

	if (!addr || inet_pton(AF_INET, addr, &want) != 1 || getifaddrs(&ifa))
		return false;
	for (i = ifa; i && !hit; i = i->ifa_next)
		hit = i->ifa_addr && i->ifa_addr->sa_family == AF_INET &&
		      ((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr == want.s_addr;
	freeifaddrs(ifa);
	return hit;
}

void mxfs_pal_drbd_cas_set_judge(mxfs_bdev_t *dev,
				 int (*excluded)(const struct mxfs_pal_drbd_report *r,
						 char *why, size_t whylen),
				 int (*quiescent)(const struct mxfs_pal_drbd_report *r,
						  char *why, size_t whylen))
{
	(void)dev;
	(void)excluded;
	(void)quiescent;
}

/* No DRBD device is ever attached in user mode, so no notice can name one. */
int mxfs_pal_drbd_exclusion_watch(mxfs_bdev_t *dev, void (*fn)(void *data),
				  void *data)
{
	(void)dev;
	(void)fn;
	(void)data;
	return 0;
}

void mxfs_pal_bdev_set_drbd_cas(mxfs_bdev_t *dev, bool on)
{
	(void)dev;
	(void)on;
}

/* The user-mode PAL addresses a file or a 512-byte device directly: it has no
 * record-region translation, so it takes only the 512-byte layout. */
int mxfs_pal_bdev_set_record_regions(mxfs_bdev_t *dev, uint32_t lbs, int n,
				     const uint64_t *start, const uint64_t *units)
{
	(void)dev;
	(void)n;
	(void)start;
	(void)units;
	return lbs == 512 ? 0 : -EOPNOTSUPP;
}

/*
 * 0.90.138 — the target's retirement class (pal.h mxfs_pal_scsi_retire_class).
 * User mode holds one descriptor and cannot enumerate a multipath map's paths:
 * SG_IO on a map goes down whichever path the map picks.  So a device-mapper
 * device reads as unread (never proven), and a plain SCSI disk is read as the
 * kernel reads one path.  Each INQUIRY is bounded by timeout_ms with no retry.
 */
/* one data-in command; the bytes transferred, or a negative errno with
 * *illegal set when the target answered ILLEGAL REQUEST */
static int retire_sg_in(int fd, uint8_t *cdb, uint8_t cdb_len, uint8_t *resp,
			uint32_t resp_len, unsigned int timeout_ms, bool *illegal)
{
	struct sg_io_hdr io;
	uint8_t sense[32];

	*illegal = false;
	memset(resp, 0, resp_len);
	memset(sense, 0, sizeof(sense));
	memset(&io, 0, sizeof(io));
	io.interface_id = 'S';
	io.dxfer_direction = SG_DXFER_FROM_DEV;
	io.cmd_len = cdb_len;
	io.cmdp = cdb;
	io.dxfer_len = resp_len;
	io.dxferp = resp;
	io.sbp = sense;
	io.mx_sb_len = sizeof(sense);
	io.timeout = timeout_ms ? timeout_ms : 3000;
	if (ioctl(fd, SG_IO, &io) < 0)
		return -errno;
	if (io.status == 0x02 && io.sb_len_wr > 2) {
		/* fixed (0x70/0x71) or descriptor (0x72/0x73) sense */
		uint8_t key = (sense[0] & 0x7f) >= 0x72 ? (sense[1] & 0x0f) :
			      (sense[2] & 0x0f);

		*illegal = key == 0x05;
	}
	if (io.status != 0 || io.host_status != 0 || io.driver_status != 0)
		return -EIO;
	if (io.resid < 0 || (uint32_t)io.resid > resp_len)
		return -EIO;
	return (int)(resp_len - (uint32_t)io.resid);
}

static int retire_inquiry(int fd, uint8_t page, uint8_t *resp, uint32_t resp_len,
			  unsigned int timeout_ms, bool *illegal)
{
	uint8_t cdb[6] = { 0x12, 0x01, page, (uint8_t)(resp_len >> 8),
			   (uint8_t)resp_len, 0 };

	return retire_sg_in(fd, cdb, sizeof(cdb), resp, resp_len, timeout_ms,
			    illegal);
}

/* PERSISTENT RESERVE IN / REPORT CAPABILITIES, bytes 0-5 into b[], with the
 * kernel PAL's return codes (kern.c mxfs_retire_prcap_read) */
static int retire_prcap(int fd, unsigned int timeout_ms, uint8_t *b)
{
	uint8_t cdb[10] = { 0x5e, 0x02, 0, 0, 0, 0, 0, 0,
			    MXFS_RETIRE_LIO_PRCAP_LEN, 0 };
	uint8_t buf[MXFS_RETIRE_LIO_PRCAP_LEN];
	bool illegal;
	int got;

	memset(b, 0, 6);
	got = retire_sg_in(fd, cdb, sizeof(cdb), buf, sizeof(buf), timeout_ms,
			   &illegal);
	if (got < 0)
		return illegal ? -EOPNOTSUPP : got;
	if (got < 6)
		return -EIO;
	memcpy(b, buf, 6);
	return 0;
}

int mxfs_pal_scsi_retire_class(mxfs_bdev_t *dev, unsigned int timeout_ms,
			       struct mxfs_pal_retire_class *out)
{
	struct mxfs_pal_retire_path *pp;
	uint8_t std[96], vpd[512], page[MXFS_RETIRE_VPD_LEN];
	char sysdm[64];
	struct stat st;
	uint32_t page_len, off;
	bool illegal;
	int got;

	if (!out)
		return -EINVAL;
	memset(out, 0, sizeof(*out));
	if (!dev)
		return -EINVAL;
	if (fstat(dev->fd, &st) < 0)
		return -errno;
	if (!S_ISBLK(st.st_mode))
		return -EOPNOTSUPP;
	out->npaths = 1;
	pp = &out->p[0];
	snprintf(pp->name, sizeof(pp->name), "%u:%u", major(st.st_rdev),
		 minor(st.st_rdev));
	snprintf(sysdm, sizeof(sysdm), "/sys/dev/block/%u:%u/dm", major(st.st_rdev),
		 minor(st.st_rdev));
	if (access(sysdm, F_OK) == 0) {
		pp->page_rc = -EOPNOTSUPP;
		pp->caps_rc = -EOPNOTSUPP;
		out->unread = true;
		out->caps_unread = true;
		return 0;
	}

	if (scsi_inquiry(dev->fd, 0, 0x00, std, sizeof(std)) != 0)
		return -EIO;
	inquiry_field(pp->vendor, sizeof(pp->vendor), std + 8, 8);
	inquiry_field(pp->model, sizeof(pp->model), std + 16, 16);
	if (!strcmp(pp->vendor, "LIO-ORG") || !strcmp(pp->model, "IBLOCK") ||
	    !strcmp(pp->model, "FILEIO") || !strncmp(pp->model, "RAMDISK", 7))
		pp->lio = true;
	pp->ctl = mxfs_retire_ident_is_ctl(pp->vendor, pp->model);

	if (retire_inquiry(dev->fd, 0x83, vpd, sizeof(vpd), timeout_ms, &illegal) >= 4) {
		page_len = ((uint32_t)vpd[2] << 8) | vpd[3];
		if (page_len + 4 > sizeof(vpd))
			page_len = sizeof(vpd) - 4;
		for (off = 4; off + 4 <= page_len + 4; ) {
			const uint8_t *d = vpd + off;

			if (off + 4 + d[3] > page_len + 4)
				break;
			if ((d[1] & 0x30) == 0) {
				pp->same_lu = true;
				if ((d[1] & 0x0f) == 3 && d[3] >= 4 &&
				    ((d[4] >> 4) == 5 || (d[4] >> 4) == 6) &&
				    ((((uint32_t)(d[4] & 0x0f)) << 20) | ((uint32_t)d[5] << 12) |
				     ((uint32_t)d[6] << 4) | (d[7] >> 4)) == 0x001405)
					pp->lio = true;
			}
			off += 4 + d[3];
		}
	}
	if (!pp->same_lu)
		out->mismatch = true;
	/* LIO's and CTL's PR emulations by their compiled-in answers (pal.h) */
	pp->caps_rc = retire_prcap(dev->fd, timeout_ms, pp->prcap);
	if (pp->caps_rc == 0 && mxfs_retire_prcap_is_lio(pp->prcap)) {
		pp->lio_pr = true;
		pp->lio = true;
	} else if (pp->caps_rc == 0 && mxfs_retire_prcap_is_ctl(pp->prcap)) {
		pp->ctl_pr = true;
		pp->ctl = true;
	} else if (pp->caps_rc != 0 && pp->caps_rc != -EOPNOTSUPP) {
		out->caps_unread = true;
	}
	out->lio = pp->lio;
	out->ctl = pp->ctl;

	got = retire_inquiry(dev->fd, MXFS_RETIRE_VPD_PAGE, page, sizeof(page),
			     timeout_ms, &illegal);
	if (got < 0) {
		pp->page_rc = illegal ? -EOPNOTSUPP : got;
		if (!illegal)
			out->unread = true;
	} else if (got < 21 || page[1] != MXFS_RETIRE_VPD_PAGE ||
		   (((uint32_t)page[2] << 8) | page[3]) < 17 ||
		   memcmp(&page[4], MXFS_RETIRE_VPD_TOKEN, sizeof(MXFS_RETIRE_VPD_TOKEN))) {
		pp->page_rc = -EOPNOTSUPP;
	} else {
		pp->page_rc = 0;
		pp->caps = page[20];
		memcpy(pp->build, &page[21], sizeof(pp->build) - 1);
		pp->build[sizeof(pp->build) - 1] = '\0';
	}
	out->caps = pp->caps;
	if (out->lio || out->ctl || out->unread || out->mismatch)
		out->caps = 0;
	return 0;
}

int mxfs_pal_scsi_target_id(mxfs_bdev_t *dev, struct mxfs_pal_target_id *out)
{
	uint8_t std[96];
	uint8_t vpd[512];
	uint32_t page_len;
	uint32_t off;
	uint8_t best = 0;
	int rc;

	if (!dev || !out)
		return -EINVAL;

	memset(out, 0, sizeof(*out));

	rc = scsi_inquiry(dev->fd, 0, 0x00, std, sizeof(std));
	if (rc)
		return rc;
	inquiry_field(out->vendor, sizeof(out->vendor), std + 8, 8);
	inquiry_field(out->model, sizeof(out->model), std + 16, 16);
	inquiry_field(out->rev, sizeof(out->rev), std + 32, 4);

	rc = scsi_inquiry(dev->fd, 1, 0x83, vpd, sizeof(vpd));
	if (rc) {
		memset(out, 0, sizeof(*out));
		return rc;
	}
	page_len = ((uint32_t)vpd[2] << 8) | (uint32_t)vpd[3];
	if (page_len + 4 > sizeof(vpd))
		page_len = sizeof(vpd) - 4;

	for (off = 4; off + 4 <= page_len + 4; ) {
		const uint8_t *d = vpd + off;
		uint8_t dlen = d[3];
		uint8_t prio;

		if (off + 4 + dlen > page_len + 4)
			break;
		prio = inquiry_designator_prio(d);
		if (prio == 0 || prio < best) {
			off += dlen + 4;
			continue;
		}
		switch (d[1] & 0x0f) {
		case 0x1:
			if (inquiry_hexcat(out->lun_id, sizeof(out->lun_id), "t10.",
					   d + 4, dlen) == 0)
				best = prio;
			break;
		case 0x2:
			if ((dlen == 8 || dlen == 12 || dlen == 16) &&
			    inquiry_hexcat(out->lun_id, sizeof(out->lun_id), "eui.",
					   d + 4, dlen) == 0)
				best = prio;
			break;
		case 0x3:
			if ((dlen == 8 || dlen == 16) &&
			    inquiry_hexcat(out->lun_id, sizeof(out->lun_id), "naa.",
					   d + 4, dlen) == 0)
				best = prio;
			break;
		case 0x8:
			if (dlen < sizeof(out->lun_id)) {
				memcpy(out->lun_id, d + 4, dlen);
				out->lun_id[dlen] = '\0';
				best = prio;
			}
			break;
		default:
			break;
		}
		off += dlen + 4;
	}

	if (out->lun_id[0] == '\0') {
		memset(out, 0, sizeof(*out));
		return -ENXIO;
	}
	return 0;
}

int mxfs_pal_scsi_pr_preempt(mxfs_bdev_t *dev, uint64_t my_key,
			     uint64_t victim_key, bool abort, uint32_t type)
{
	if (!dev)
		return -EINVAL;
	/* Same contract as the kernel PAL: the single-holder WRITE EXCLUSIVE is
	 * accepted only as PREEMPT AND ABORT with a zero service-action key (the
	 * sole-survivor gate); see pal/linux/kern.c. */
	if (type == MXFS_PAL_PR_TYPE_WR_EX) {
		if (!abort || victim_key != 0)
			return -EINVAL;
	} else if (type != PR_TYPE_WR_EX_RO && type != PR_TYPE_WR_EX_AR) {
		return -EINVAL;
	}

	/*
	 * RESERVATION CONFLICT comes back as -EBUSY and is returned VERBATIM:
	 * our command performed nothing, so it is not a fence.  See the
	 * contract in pal.h — collapsing it to 0 was the defect.
	 */
	return scsi_pr_out(dev->fd, abort ? PR_SA_PREEMPT_ABORT : PR_SA_PREEMPT,
			   my_key, victim_key, (uint8_t)type);
}

int mxfs_pal_scsi_pr_unregister(mxfs_bdev_t *dev, uint64_t key)
{
	int ret;

	if (!dev)
		return -EINVAL;

	/* Unregister: old_key=key, new_key=0 */
	ret = scsi_pr_out(dev->fd, PR_SA_REGISTER, key, 0, 0);

	/* RESERVATION CONFLICT: key already gone (preempted or
	 * previously unregistered). Desired outcome. */
	if (ret == -EBUSY)
		return 0;

	return ret;
}

int mxfs_pal_scsi_pr_read_keys(mxfs_bdev_t *dev, uint64_t *keys,
			       int max_keys, int *count, uint32_t *generation,
			       int *total)
{
	if (!dev || !keys || !count)
		return -EINVAL;
	return scsi_pr_in_read_keys(dev->fd, keys, max_keys, count, generation,
				    total);
}

/*
 * PERSISTENT RESERVE IN / READ RESERVATION (service action 0x01).
 *
 * Response: 4-byte PR GENERATION, 4-byte ADDITIONAL LENGTH, then — only
 * when a reservation is held — a 16-byte descriptor whose bytes 0..7 are
 * the holder key and whose byte 13 low nibble is the SCSI TYPE.  An
 * ADDITIONAL LENGTH of 0 means the LUN is NOT reserved, which is a
 * successful read reporting "none held", not an error.
 */
/* debug bracket failure is a kernel module param; never in user mode. */
bool mxfs_pal_dbg_pr_bracket_fail_take(void)
{
	return false;
}

uint32_t mxfs_pal_dbg_pr_own_proof_brackets(void)
{
	return 4;
}

/* settle/probe injectors are kernel module params only. */
uint32_t mxfs_pal_dbg_settle_pause_ms(void)
{
	return 0;
}

bool mxfs_pal_dbg_settle_inval_after_mint_take(void)
{
	return false;
}

bool mxfs_pal_dbg_settle_double_consume_take(void)
{
	return false;
}

uint32_t mxfs_pal_dbg_probe_hang_take(void)
{
	return 0;
}

uint32_t mxfs_pal_dbg_depart_late_token_take(void)
{
	return 0;
}

int mxfs_pal_dbg_depart_inject_take(void)
{
	return 0;
}

/* crash-cut / worker-hang / CAS-nocaw injectors are kernel-only. */
int mxfs_pal_dbg_depart_crash_cut_take(void)
{
	return 0;
}

uint32_t mxfs_pal_dbg_depart_crash_hold_ms(void)
{
	return 0;
}

uint32_t mxfs_pal_dbg_retire_hang_take(void)
{
	return 0;
}

bool mxfs_pal_dbg_cas_nocaw(unsigned int opbit, const char *what)
{
	(void)opbit;
	(void)what;
	return false;
}

int mxfs_pal_scsi_pr_read_reservation(mxfs_bdev_t *dev,
				      struct mxfs_pal_pr_reservation *out)
{
	uint8_t cdb[10];
	uint8_t resp[24];
	struct sg_io_hdr io;
	uint8_t sense[32];
	uint32_t addl_len;
	int ret;

	if (!dev || !out)
		return -EINVAL;

	memset(out, 0, sizeof(*out));
	memset(resp, 0, sizeof(resp));

	memset(cdb, 0, sizeof(cdb));
	cdb[0] = PR_IN_CMD;
	cdb[1] = PR_SA_READ_RESV;
	cdb[7] = (uint8_t)((sizeof(resp) >> 8) & 0xFF);
	cdb[8] = (uint8_t)(sizeof(resp) & 0xFF);

	memset(&io, 0, sizeof(io));
	io.interface_id = 'S';
	io.dxfer_direction = SG_DXFER_FROM_DEV;
	io.cmd_len = sizeof(cdb);
	io.cmdp = cdb;
	io.dxfer_len = sizeof(resp);
	io.dxferp = resp;
	io.sbp = sense;
	io.mx_sb_len = sizeof(sense);
	io.timeout = 30000;

	ret = ioctl(dev->fd, SG_IO, &io);
	if (ret < 0)
		return -errno;
	if (io.status != 0)
		return -EIO;

	out->generation = ((uint32_t)resp[0] << 24) | ((uint32_t)resp[1] << 16) |
			  ((uint32_t)resp[2] << 8) | (uint32_t)resp[3];

	addl_len = ((uint32_t)resp[4] << 24) | ((uint32_t)resp[5] << 16) |
		   ((uint32_t)resp[6] << 8) | (uint32_t)resp[7];
	if (addl_len < 16)
		return 0;                       /* no reservation held */

	out->key = ((uint64_t)resp[8] << 56) | ((uint64_t)resp[9] << 48) |
		   ((uint64_t)resp[10] << 40) | ((uint64_t)resp[11] << 32) |
		   ((uint64_t)resp[12] << 24) | ((uint64_t)resp[13] << 16) |
		   ((uint64_t)resp[14] << 8) | (uint64_t)resp[15];
	/* Response byte 21 low nibble is TYPE — already the SCSI WIRE value,
	 * which is the space the PAL contract exposes.  (The kernel backend
	 * has to translate; this one does not.) */
	out->type = (uint32_t)(resp[21] & 0x0F);
	out->held = true;

	return 0;
}

/* See the contract in pal.h.  Sense in fixed (0x70/0x71: key byte 2, ASC
 * byte 12) or descriptor (0x72/0x73: key byte 1, ASC byte 2) format. */
int mxfs_pal_scsi_pr_implemented(mxfs_bdev_t *dev)
{
	uint8_t cdb[10], resp[512], sense[32];
	struct sg_io_hdr io;
	int key, asc, ua;

	if (!dev || dev->fd < 0)
		return -EINVAL;
	for (ua = 0; ua < 5; ua++) {		/* the kernel PAL's MXFS_PR_UA_RETRIES */
		memset(cdb, 0, sizeof(cdb));
		cdb[0] = PR_IN_CMD;			/* READ KEYS: service action 0 */
		cdb[7] = (uint8_t)(sizeof(resp) >> 8);
		cdb[8] = (uint8_t)sizeof(resp);
		memset(&io, 0, sizeof(io));
		memset(sense, 0, sizeof(sense));
		io.interface_id = 'S';
		io.dxfer_direction = SG_DXFER_FROM_DEV;
		io.cmd_len = sizeof(cdb);
		io.cmdp = cdb;
		io.dxfer_len = sizeof(resp);
		io.dxferp = resp;
		io.sbp = sense;
		io.mx_sb_len = sizeof(sense);
		io.timeout = 30000;
		if (ioctl(dev->fd, SG_IO, &io) < 0)
			return -errno;
		if (io.status == 0)
			return 1;
		if (io.status != 0x02 || io.sb_len_wr < 3)
			return -EIO;
		if ((sense[0] & 0x7F) >= 0x72) {
			key = sense[1] & 0x0F;
			asc = sense[2];
		} else {
			key = sense[2] & 0x0F;
			asc = io.sb_len_wr > 12 ? sense[12] : -1;
		}
		if (key == 0x06)			/* UNIT ATTENTION: ask again */
			continue;
		return (key == 0x05 && asc == 0x20) ? 0 : -EIO;
	}
	return -EIO;
}

/* The first line of a sysfs file, without its newline; "" when unreadable. */
static void sysfs_line(const char *path, char *buf, size_t len)
{
	FILE *f = fopen(path, "r");

	buf[0] = '\0';
	if (!f)
		return;
	if (!fgets(buf, (int)len, f))
		buf[0] = '\0';
	fclose(f);
	buf[strcspn(buf, "\n")] = '\0';
}

/* See the contract in pal.h.  The kernel PAL asks the scsi_device; here the
 * same facts come from sysfs: the disk's (or, for a device-mapper device, its
 * first slave's) SCSI host, that host's proc_name, and the DMI vendor. */
int mxfs_pal_scsi_hypervisor_adapter(mxfs_bdev_t *dev, char *name, size_t len)
{
	static const struct { const char *proc; bool only_vmware; } virt[] = {
		{ "vmw_pvscsi", false },
		{ "mptspi", true },
		{ "mptsas", true },
		{ "BusLogic", true },
	};
	char path[512], link[4096], proc[64], vendor[128], slave[256];
	const char *host;
	struct dirent *de;
	struct stat st;
	unsigned int hostno;
	ssize_t n;
	DIR *d;
	size_t i;

	if (name && len)
		name[0] = '\0';
	if (!dev || dev->fd < 0)
		return -EINVAL;
	if (fstat(dev->fd, &st) || !S_ISBLK(st.st_mode))
		return 0;
	slave[0] = '\0';
	snprintf(path, sizeof(path), "/sys/dev/block/%u:%u/slaves",
		 major(st.st_rdev), minor(st.st_rdev));
	d = opendir(path);
	if (d) {
		while ((de = readdir(d)) != NULL)
			if (de->d_name[0] != '.') {
				snprintf(slave, sizeof(slave), "%s", de->d_name);
				break;
			}
		closedir(d);
	}
	if (slave[0])
		snprintf(path, sizeof(path), "/sys/class/block/%s/device", slave);
	else
		snprintf(path, sizeof(path), "/sys/dev/block/%u:%u/device",
			 major(st.st_rdev), minor(st.st_rdev));
	n = readlink(path, link, sizeof(link) - 1);
	if (n <= 0)
		return 0;
	link[n] = '\0';
	host = strstr(link, "/host");
	if (!host || sscanf(host, "/host%u/", &hostno) != 1)
		return 0;
	snprintf(path, sizeof(path), "/sys/class/scsi_host/host%u/proc_name", hostno);
	sysfs_line(path, proc, sizeof(proc));
	sysfs_line("/sys/class/dmi/id/sys_vendor", vendor, sizeof(vendor));
	for (i = 0; i < sizeof(virt) / sizeof(virt[0]); i++) {
		if (strcmp(proc, virt[i].proc) ||
		    (virt[i].only_vmware && strncmp(vendor, "VMware", 6)))
			continue;
		if (name && len)
			snprintf(name, len, "%s (host%u)", proc, hostno);
		return 1;
	}
	return 0;
}

/*
 * PERSISTENT RESERVE IN / READ FULL STATUS (service action 0x03).
 * See the contract in pal.h.  Response: 4-byte PR GENERATION, 4-byte
 * ADDITIONAL LENGTH, then full-status descriptors of 24 fixed bytes +
 * ADDITIONAL DESCRIPTOR LENGTH (bytes 20-23) of TransportID each.
 */
int mxfs_pal_scsi_pr_read_full_status(mxfs_bdev_t *dev, uint64_t key,
				      int *present, uint32_t *generation)
{
	uint8_t cdb[10];
	uint8_t *resp;
	size_t resp_len = 4096;
	struct sg_io_hdr io;
	uint8_t sense[32];
	uint32_t addl_len;
	size_t off, end;
	int resized = 0;
	int ret;

	if (!dev || dev->fd < 0 || !present)
		return -EINVAL;

	*present = 0;
	if (generation)
		*generation = 0;

resize:
	resp = calloc(1, resp_len);
	if (!resp)
		return -ENOMEM;

	memset(cdb, 0, sizeof(cdb));
	cdb[0] = PR_IN_CMD;
	cdb[1] = PR_SA_READ_FULL_STATUS;
	cdb[7] = (uint8_t)((resp_len >> 8) & 0xFF);
	cdb[8] = (uint8_t)(resp_len & 0xFF);

	memset(&io, 0, sizeof(io));
	io.interface_id = 'S';
	io.dxfer_direction = SG_DXFER_FROM_DEV;
	io.cmd_len = sizeof(cdb);
	io.cmdp = cdb;
	io.dxfer_len = (unsigned int)resp_len;
	io.dxferp = resp;
	io.sbp = sense;
	io.mx_sb_len = sizeof(sense);
	io.timeout = 30000;

	ret = ioctl(dev->fd, SG_IO, &io);
	if (ret < 0) {
		free(resp);
		return -errno;
	}
	if (io.status != 0) {
		/* ILLEGAL REQUEST sense → target lacks SA 0x03; caller falls
		 * back to READ KEYS. */
		free(resp);
		if (io.status == 0x02 && (sense[2] & 0x0F) == 0x05)
			return -EOPNOTSUPP;
		return -EIO;
	}

	if (generation)
		*generation = ((uint32_t)resp[0] << 24) | ((uint32_t)resp[1] << 16) |
			      ((uint32_t)resp[2] << 8) | (uint32_t)resp[3];
	addl_len = ((uint32_t)resp[4] << 24) | ((uint32_t)resp[5] << 16) |
		   ((uint32_t)resp[6] << 8) | (uint32_t)resp[7];

	/* Truncated view proves nothing about absence — resize once to the
	 * reported length and reissue. */
	if (8 + (size_t)addl_len > resp_len) {
		free(resp);
		if (resized++ || addl_len > (1u << 20))
			return -EPROTO;
		resp_len = ((8 + (size_t)addl_len) + 511) & ~(size_t)511;
		goto resize;
	}

	off = 8;
	end = 8 + (size_t)addl_len;
	while (off + 24 <= end) {
		uint64_t dkey =
		    ((uint64_t)resp[off]     << 56) | ((uint64_t)resp[off + 1] << 48) |
		    ((uint64_t)resp[off + 2] << 40) | ((uint64_t)resp[off + 3] << 32) |
		    ((uint64_t)resp[off + 4] << 24) | ((uint64_t)resp[off + 5] << 16) |
		    ((uint64_t)resp[off + 6] << 8)  |  (uint64_t)resp[off + 7];
		uint32_t tid_len =
		    ((uint32_t)resp[off + 20] << 24) | ((uint32_t)resp[off + 21] << 16) |
		    ((uint32_t)resp[off + 22] << 8)  |  (uint32_t)resp[off + 23];

		if (dkey == key) {
			*present = 1;
			break;
		}
		if (off + 24 + (size_t)tid_len > end) {
			free(resp);
			return -EPROTO;         /* descriptor overruns payload */
		}
		off += 24 + tid_len;
	}

	free(resp);
	return 0;
}

/* ─── SCSI COMPARE AND WRITE ───
 *
 * Atomic compare-and-swap at sector granularity using SG_IO.
 * CDB: 16 bytes, opcode 0x89.
 * Data-out buffer: 1024 bytes (512 compare + 512 write).
 * MISCOMPARE sense key (0x0E) → -EAGAIN for caller retry.
 */

/* User mode issues SG_IO through the device node (the kernel forwards a
 * dm ioctl to an underlying path itself) — nothing cached, nothing to drop. */
void mxfs_pal_sdev_cache_release(void)
{
}

/*
 * (D-0347): a REGULAR FILE backs the usermode tests — emulate the sector CAW
 * under one process-wide lock (atomic for every thread of the harness; the
 * kernel PAL issues the real SCSI command).  The span swap takes the same
 * lock, so the two exclude each other as the DRBD emulator's do.  1 = not a
 * regular file.
 */
static pthread_mutex_t user_caw_lock = PTHREAD_MUTEX_INITIALIZER;

static int user_file_swap(mxfs_bdev_t *dev, uint64_t offset, const void *compare_buf,
			  const void *write_buf, uint32_t write_len)
{
	struct stat st;
	uint8_t cur[512];
	off_t o = (off_t)(offset + dev->base_offset);
	ssize_t n;
	int rc = 0;

	if (fstat(dev->fd, &st) != 0 || !S_ISREG(st.st_mode))
		return 1;
	pthread_mutex_lock(&user_caw_lock);
	n = pread(dev->fd, cur, 512, o);
	if (n != 512)
		rc = n < 0 ? -errno : -EIO;
	else if (memcmp(cur, compare_buf, 512) != 0)
		rc = -EAGAIN;
	else if (pwrite(dev->fd, write_buf, write_len, o) != (ssize_t)write_len)
		rc = -EIO;
	else if (fdatasync(dev->fd) != 0)
		rc = -errno;
	pthread_mutex_unlock(&user_caw_lock);
	return rc;
}

int mxfs_pal_bdev_compare_and_write_span(mxfs_bdev_t *dev, uint64_t offset,
					 const void *compare_buf,
					 const void *write_buf,
					 uint32_t write_len)
{
	int rc;

	if (!dev || dev->fd < 0 || !compare_buf || !write_buf ||
	    write_len < 512 || write_len > 4096 || (write_len & 511))
		return -EINVAL;
	rc = user_file_swap(dev, offset, compare_buf, write_buf, write_len);
	return rc == 1 ? -EOPNOTSUPP : rc;     /* a device: SCSI covers one sector */
}

/* a user-mode device is addressed in 512-byte blocks: its block swap is the
 * sector swap */
int mxfs_pal_bdev_compare_and_write_block(mxfs_bdev_t *dev, uint64_t offset,
                                          const void *compare_buf,
                                          const void *write_buf)
{
	return mxfs_pal_bdev_compare_and_write(dev, offset, compare_buf, write_buf);
}

/* the regular file the span swap emulates; a device is SG_IO, one sector */
bool mxfs_pal_bdev_span_swap_ok(mxfs_bdev_t *dev, uint32_t len)
{
	struct stat st;

	return dev && dev->fd >= 0 && len >= 512 && len <= 4096 && !(len & 511) &&
	       fstat(dev->fd, &st) == 0 && S_ISREG(st.st_mode);
}

int mxfs_pal_bdev_compare_and_write(mxfs_bdev_t *dev, uint64_t offset,
				     const void *compare_buf,
				     const void *write_buf)
{
	uint8_t cdb[16];
	uint8_t data[1024];
	struct sg_io_hdr io;
	uint8_t sense[32];
	uint64_t lba;
	int ret;

	if (!dev || dev->fd < 0 || !compare_buf || !write_buf)
		return -EINVAL;

	ret = user_file_swap(dev, offset, compare_buf, write_buf, 512);
	if (ret != 1)
		return ret;

	lba = (offset + dev->base_offset) / 512;

	/* Build COMPARE AND WRITE CDB (16 bytes) */
	memset(cdb, 0, sizeof(cdb));
	cdb[0]  = 0x89;                     /* COMPARE AND WRITE opcode */
	cdb[1]  = 0x08;                     /* FUA bit set */
	cdb[2]  = (uint8_t)(lba >> 56);     /* LBA bytes 2-9 (big-endian) */
	cdb[3]  = (uint8_t)(lba >> 48);
	cdb[4]  = (uint8_t)(lba >> 40);
	cdb[5]  = (uint8_t)(lba >> 32);
	cdb[6]  = (uint8_t)(lba >> 24);
	cdb[7]  = (uint8_t)(lba >> 16);
	cdb[8]  = (uint8_t)(lba >> 8);
	cdb[9]  = (uint8_t)(lba);
	cdb[13] = 0x01;                     /* number of logical blocks = 1 */

	/* Data buffer: compare_buf (512) followed by write_buf (512) */
	memcpy(data, compare_buf, 512);
	memcpy(data + 512, write_buf, 512);

	memset(&io, 0, sizeof(io));
	io.interface_id = 'S';
	io.dxfer_direction = SG_DXFER_TO_DEV;
	io.cmd_len = sizeof(cdb);
	io.cmdp = cdb;
	io.dxfer_len = sizeof(data);
	io.dxferp = data;
	io.sbp = sense;
	io.mx_sb_len = sizeof(sense);
	io.timeout = 30000; /* 30 seconds */

	ret = ioctl(dev->fd, SG_IO, &io);
	if (ret < 0)
		return -errno;

	if (io.status != 0) {
		/* Parse sense data for MISCOMPARE */
		if (io.sb_len_wr > 0) {
			uint8_t sense_key = 0;

			if ((sense[0] & 0x7F) == 0x70 || (sense[0] & 0x7F) == 0x71) {
				/* Fixed format sense data */
				sense_key = sense[2] & 0x0F;
			} else if ((sense[0] & 0x7F) == 0x72 ||
				   (sense[0] & 0x7F) == 0x73) {
				/* Descriptor format sense data */
				sense_key = sense[1] & 0x0F;
			}

			if (sense_key == 0x0E) /* MISCOMPARE */
				return -EAGAIN;
		}
		return -EIO;
	}

	return 0;
}

/* User mode has no DRBD attachment: the swaps run one after the other. */
int mxfs_pal_bdev_compare_and_write_many(mxfs_bdev_t *dev, int n,
					 const uint64_t *offsets,
					 const void *const *compare_bufs,
					 const void *const *write_bufs,
					 int *rcs)
{
	int i;

	if (!dev || n <= 0 || !offsets || !compare_bufs || !write_bufs || !rcs)
		return -EINVAL;
	for (i = 0; i < n; i++)
		rcs[i] = mxfs_pal_bdev_compare_and_write(dev, offsets[i],
							 compare_bufs[i],
							 write_bufs[i]);
	return 0;
}

/* ─── Hostname ─── */

int mxfs_pal_get_hostname(char *buf, size_t len)
{
	if (!buf || len == 0)
		return -EINVAL;
	if (gethostname(buf, len) < 0)
		return -errno;
	buf[len - 1] = '\0';
	return 0;
}

int mxfs_pal_read_file(const char *path, void *buf, size_t buf_size)
{
	FILE *f;
	size_t nread;

	if (!path || !buf || buf_size == 0)
		return -EINVAL;

	f = fopen(path, "rb");
	if (!f)
		return -errno;

	nread = fread(buf, 1, buf_size, f);
	fclose(f);

	if (nread == 0)
		return -EIO;

	return (int)nread;
}

/* ─── Random bytes ─── */

void mxfs_pal_get_random_bytes(void *buf, size_t len)
{
	int fd;
	size_t done = 0;
	ssize_t n;

	if (!buf || len == 0)
		return;

	fd = open("/dev/urandom", O_RDONLY);
	if (fd < 0) {
		/* Last resort: zero-fill (should never happen on Linux) */
		memset(buf, 0, len);
		return;
	}

	while (done < len) {
		n = read(fd, (char *)buf + done, len - done);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			break;
		}
		if (n == 0)
			break;
		done += (size_t)n;
	}

	close(fd);
}

/* ─── CRC32C (Castagnoli) ─── */

/*
 * Must match the kernel PAL exactly: linux crc32c() is the raw
 * reflected-table CRC with poly 0x82F63B78, seed passed as-is, no
 * pre/post inversion (lib/crc/crc32-main.c::crc32c_base).
 */
static uint32_t crc32c_table[256];
static pthread_once_t crc32c_once = PTHREAD_ONCE_INIT;

static void crc32c_table_init(void)
{
	uint32_t i, j, c;

	for (i = 0; i < 256; i++) {
		c = i;
		for (j = 0; j < 8; j++)
			c = (c & 1) ? (c >> 1) ^ 0x82F63B78u : c >> 1;
		crc32c_table[i] = c;
	}
}

uint32_t mxfs_pal_crc32c(uint32_t crc, const void *data, size_t len)
{
	const uint8_t *p = data;

	pthread_once(&crc32c_once, crc32c_table_init);
	while (len--)
		crc = (crc >> 8) ^ crc32c_table[(crc & 0xFF) ^ *p++];
	return crc;
}
