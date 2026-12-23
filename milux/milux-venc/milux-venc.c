// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * milux-venc: H.264 encoding on the Tegra124 MSENC engine.
 *
 * Reads raw I420 frames on stdin, writes an Annex-B H.264 stream on stdout.
 * The encoder itself (engine setup, tiler, SPS/PPS, rate control) lives in
 * venc-core.c; this is the command line front end with a reader thread that
 * tiles the next frame while the engine encodes the current one.
 *
 * With -d the frames come as camera dma-bufs on a socket instead
 * (milux-venc-proto.h) and the GPU tiles them straight into the engine's
 * input (venc-gpu.c): no pixel passes through the CPU.
 *
 * Usage: milux-venc -s WxH [-r fps] [-b bitrate] [-q qp] [-g gop] [-f] [-d] [-v]
 */
#include <errno.h>
#include <getopt.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "venc-core.h"
#include "venc-gpu.h"

#define GPU_Y_STEP	0x0200000	/* -d: three input slots the GPU writes */
#define GPU_UV_STEP	0x0100000

static ssize_t read_full(int fd, uint8_t *p, size_t n)
{
	size_t got = 0;

	while (got < n) {
		ssize_t r = read(fd, p + got, n - got);
		if (r < 0 && errno == EINTR)
			continue;
		if (r <= 0)
			return got ? (ssize_t)got : r;
		got += r;
	}
	return got;
}

static int write_full(int fd, const uint8_t *p, size_t n)
{
	while (n) {
		ssize_t r = write(fd, p, n);
		if (r < 0 && errno == EINTR)
			continue;
		if (r <= 0)
			return -1;
		p += r; n -= r;
	}
	return 0;
}

/* one frame from the input planes to stdout; < 0: stop */
static int encode_one(struct venc *e, uint32_t in_y, uint32_t in_uv, int cpu_input)
{
	struct venc_au au;
	long n = venc_frames(e);
	int ret = venc_encode_at(e, in_y, in_uv, cpu_input, 0, &au);

	if (ret == -EIO) {
		fprintf(stderr, "milux-venc: frame %ld: bad size\n", n);
		return ret;
	}
	if (ret < 0) {
		fprintf(stderr, "milux-venc: frame %ld failed: %s\n", n, strerror(-ret));
		return ret;
	}
	if (au.idr) {
		size_t hl;
		const uint8_t *hdr = venc_headers(e, &hl);

		if (write_full(1, hdr, hl) < 0)
			return -EPIPE;
	}
	if (write_full(1, au.data, au.size) < 0)
		return -EPIPE;
	return 0;
}

/* ------------------------------------------------------------- reader -- */

/*
 * Reading and tiling a frame costs the CPU about as long as the engine takes to encode one (1080p:
 * ~20 ms vs ~11 ms), so a reader thread fills one input slot while the engine encodes the other.
 */
struct reader {
	struct venc *e;
	int w, h;
	uint8_t *frame;
	size_t fsz;
	pthread_mutex_t mtx;
	pthread_cond_t cond;
	int full[2];			/* slot holds a tiled frame not yet encoded */
	int eof, quit;
};

static void *reader_thread(void *arg)
{
	struct reader *rd = arg;
	int slot = 0;
	const uint8_t *Y = rd->frame, *U = Y + (size_t)rd->w * rd->h;
	const uint8_t *V = U + (size_t)(rd->w / 2) * (rd->h / 2);

	for (;;) {
		pthread_mutex_lock(&rd->mtx);
		while (rd->full[slot] && !rd->quit)
			pthread_cond_wait(&rd->cond, &rd->mtx);
		int quit = rd->quit;
		pthread_mutex_unlock(&rd->mtx);
		if (quit || read_full(0, rd->frame, rd->fsz) != (ssize_t)rd->fsz)
			break;
		venc_tile_i420(rd->e, slot, Y, rd->w, U, rd->w / 2, V, rd->w / 2);
		pthread_mutex_lock(&rd->mtx);
		rd->full[slot] = 1;
		pthread_cond_broadcast(&rd->cond);
		pthread_mutex_unlock(&rd->mtx);
		slot ^= 1;
	}
	pthread_mutex_lock(&rd->mtx);
	rd->eof = 1;
	pthread_cond_broadcast(&rd->cond);
	pthread_mutex_unlock(&rd->mtx);
	return NULL;
}

/* ------------------------------------------------------- -d: GPU input -- */

#define GPU_SLOTS 3

struct gpu_in {
	struct venc *e;
	int w, h, flip;
	pthread_mutex_t mtx;
	pthread_cond_t cond;
	int init;			/* 1 ready, -1 failed */
	int ready, enc, last;		/* slots: newest unencoded picture, being encoded, last encoded */
	unsigned long pictures;
	int eof;
	uint32_t y_off[GPU_SLOTS], uv_off[GPU_SLOTS];
};

static int sock_send(int type, unsigned int idx)
{
	struct venc_msg m = { .type = (uint32_t)type, .idx = idx };

	return send(0, &m, sizeof(m), MSG_NOSIGNAL) == sizeof(m) ? 0 : -1;
}

/* one message; *fd: an attached fd or -1. 0 on end of stream */
static ssize_t sock_recv(struct venc_msg *m, int *fd)
{
	char cbuf[CMSG_SPACE(sizeof(int))];
	struct iovec iov = { .iov_base = m, .iov_len = sizeof(*m) };
	struct msghdr mh = { .msg_iov = &iov, .msg_iovlen = 1,
			     .msg_control = cbuf, .msg_controllen = sizeof(cbuf) };
	ssize_t n;

	*fd = -1;
	do
		n = recvmsg(0, &mh, MSG_CMSG_CLOEXEC);
	while (n < 0 && errno == EINTR);
	for (struct cmsghdr *c = CMSG_FIRSTHDR(&mh); c; c = CMSG_NXTHDR(&mh, c))
		if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS)
			memcpy(fd, CMSG_DATA(c), sizeof(int));
	return n;
}

/* the GPU's own thread (EGL context): socket messages, tiling into a free slot */
static void *gpu_thread(void *arg)
{
	struct gpu_in *gi = arg;
	struct gtile *g = gtile_new(gi->w, gi->h, gi->flip, venc_fd(gi->e), GPU_SLOTS,
				    gi->y_off, gi->uv_off);

	pthread_mutex_lock(&gi->mtx);
	gi->init = g ? 1 : -1;
	pthread_cond_broadcast(&gi->cond);
	pthread_mutex_unlock(&gi->mtx);
	sock_send(g ? VENC_READY : VENC_FAIL, 0);

	while (g) {
		struct venc_msg m;
		int fd, slot;
		ssize_t n = sock_recv(&m, &fd);

		if (n != sizeof(m) || m.type == VENC_END) {
			if (fd >= 0)
				close(fd);
			break;
		}
		if (m.type == VENC_BUF) {
			if (fd < 0 || gtile_import(g, m.idx, fd, m.stride) < 0)
				fprintf(stderr, "milux-venc: buffer %u not usable\n", m.idx);
			if (fd >= 0)
				close(fd);
			continue;
		}
		if (fd >= 0)
			close(fd);
		if (m.type != VENC_FRAME)
			continue;

		pthread_mutex_lock(&gi->mtx);
		for (slot = 0; slot < GPU_SLOTS; slot++)
			if (slot != gi->ready && slot != gi->enc && slot != gi->last)
				break;
		pthread_mutex_unlock(&gi->mtx);
		int err = slot < GPU_SLOTS ? gtile_draw(g, m.idx, slot) : -1;
		sock_send(VENC_DONE, m.idx);	/* the GPU is done with the camera buffer */
		if (err < 0)
			continue;
		pthread_mutex_lock(&gi->mtx);
		gi->ready = slot;		/* a newer picture replaces an unencoded one */
		gi->pictures++;
		pthread_cond_broadcast(&gi->cond);
		pthread_mutex_unlock(&gi->mtx);
	}

	pthread_mutex_lock(&gi->mtx);
	gi->eof = 1;
	pthread_cond_broadcast(&gi->cond);
	pthread_mutex_unlock(&gi->mtx);
	return NULL;
}

static double mono_s(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* -d: one frame every 1/fps s, the newest picture or the last one again */
static int run_gpu(struct venc *e, const struct venc_params *p)
{
	struct gpu_in gi = { .e = e, .w = p->width, .h = p->height, .flip = p->flip,
			     .mtx = PTHREAD_MUTEX_INITIALIZER,
			     .cond = PTHREAD_COND_INITIALIZER, .ready = -1, .enc = -1, .last = -1 };
	uint32_t ysz = gtile_plane_bytes(p->width, p->height, 0);
	uint32_t uvsz = gtile_plane_bytes(p->width, p->height, 1);
	pthread_t th;
	double t0 = 0, period = 1.0 / p->fps;
	unsigned long dups = 0;
	int ret = 0;

	if (ysz > GPU_Y_STEP || uvsz > GPU_UV_STEP) {
		sock_send(VENC_FAIL, 0);
		return -EINVAL;
	}
	for (int s = 0; s < GPU_SLOTS; s++) {
		gi.y_off[s] = VENC_OFF_Y + s * GPU_Y_STEP;
		gi.uv_off[s] = VENC_OFF_UV + s * GPU_UV_STEP;
	}
	if (pthread_create(&th, NULL, gpu_thread, &gi) != 0)
		return -ENOMEM;

	for (;;) {
		int slot;

		pthread_mutex_lock(&gi.mtx);
		while (!gi.eof && gi.init >= 0 && gi.ready < 0 && gi.last < 0)
			pthread_cond_wait(&gi.cond, &gi.mtx);
		if (gi.eof || gi.init < 0) {
			pthread_mutex_unlock(&gi.mtx);
			break;
		}
		if (gi.ready >= 0) {
			slot = gi.ready;
			gi.ready = -1;
		} else {
			slot = gi.last;
			dups++;
		}
		gi.enc = slot;
		pthread_mutex_unlock(&gi.mtx);

		if (!t0)
			t0 = mono_s();
		ret = encode_one(e, gi.y_off[slot], gi.uv_off[slot], 0);

		pthread_mutex_lock(&gi.mtx);
		gi.last = slot;
		gi.enc = -1;
		pthread_mutex_unlock(&gi.mtx);
		if (ret < 0)
			break;

		/* the next frame's time; far behind (> 0.5 s): skip frames, keep the clock */
		double next = t0 + venc_frames(e) * period, now = mono_s();
		if (now > next + 0.5)
			venc_skip(e, (long)((now - next) / period));
		else if (next > now) {
			struct timespec ts = { (time_t)(next - now), (long)((next - now - (time_t)(next - now)) * 1e9) };
			nanosleep(&ts, NULL);
		}
	}
	if (p->verbose)
		fprintf(stderr, "milux-venc: %lu pictures from the camera, %lu repeated\n", gi.pictures, dups);
	/* the GPU thread may sit in recvmsg(): exit takes it down */
	return ret;
}

static void usage(void)
{
	fprintf(stderr, "usage: milux-venc -s WxH [-r fps] [-b bitrate] [-q qp] [-g gop] [-f] [-d] [-v]\n"
		"  stdin: raw I420 frames (-d: a socket with dma-bufs), stdout: H.264 Annex B\n"
		"  -b bits/s (default 6000000 for 720p, 12000000 for 1080p), -q constant QP,\n"
		"  -g IDR interval (default 2*fps, max 127), -f turn the picture 180 degrees\n");
	exit(2);
}

static void summary(struct venc *e, const struct venc_params *p)
{
	long n = venc_frames(e);

	if (p->verbose && n)
		fprintf(stderr, "milux-venc: %ld frames, %.1f ms/frame in the job\n", n, venc_hw_ms(e) / n);
}

int main(int argc, char **argv)
{
	struct venc_params p = { .fps = 30 };
	struct venc *e;
	char err[256];
	uint8_t *frame;
	size_t fsz;
	int c, ret = 0, dmabuf = 0;

	while ((c = getopt(argc, argv, "s:r:b:q:g:fdv")) != -1) {
		switch (c) {
		case 's': if (sscanf(optarg, "%dx%d", &p.width, &p.height) != 2) usage(); break;
		case 'r': p.fps = atoi(optarg); break;
		case 'b': p.bitrate = atof(optarg); break;
		case 'q': p.qp = atoi(optarg); break;
		case 'g': p.gop = atoi(optarg); break;
		case 'f': p.flip = 1; break;
		case 'd': dmabuf = 1; break;
		case 'v': p.verbose++; break;
		default: usage();
		}
	}
	if (p.width < 64 || p.height < 64 || p.width > VENC_MAX_W || p.height > VENC_MAX_H ||
	    p.width % 16 || p.height % 2 || p.fps < 1)
		usage();

	e = venc_new(err, sizeof(err));
	if (!e) {
		fprintf(stderr, "milux-venc: %s\n", err);
		if (dmabuf)
			sock_send(VENC_FAIL, 0);
		return 1;
	}
	if (venc_configure(e, &p, err, sizeof(err)) < 0) {
		fprintf(stderr, "milux-venc: %s\n", err);
		if (dmabuf)
			sock_send(VENC_FAIL, 0);
		return 1;
	}
	p = *venc_get_params(e);

	if (dmabuf) {
		ret = run_gpu(e, &p);
		summary(e, &p);
		return ret < 0 ? 1 : 0;
	}

	fsz = (size_t)p.width * p.height * 3 / 2;
	frame = malloc(fsz);
	if (!frame)
		return 1;
	struct reader rd = { .e = e, .w = p.width, .h = p.height, .frame = frame, .fsz = fsz,
			     .mtx = PTHREAD_MUTEX_INITIALIZER, .cond = PTHREAD_COND_INITIALIZER };
	pthread_t rth;
	if (pthread_create(&rth, NULL, reader_thread, &rd) != 0)
		return 1;
	for (int slot = 0;; slot ^= 1) {
		pthread_mutex_lock(&rd.mtx);
		while (!rd.full[slot] && !rd.eof)
			pthread_cond_wait(&rd.cond, &rd.mtx);
		int have = rd.full[slot];
		pthread_mutex_unlock(&rd.mtx);
		if (!have)
			break;
		ret = encode_one(e, VENC_OFF_Y + slot * VENC_IN_Y_STEP,
				 VENC_OFF_UV + slot * VENC_IN_UV_STEP, 1);
		pthread_mutex_lock(&rd.mtx);
		rd.full[slot] = 0;		/* the engine is done with it: the reader may refill it */
		pthread_cond_broadcast(&rd.cond);
		pthread_mutex_unlock(&rd.mtx);
		if (ret < 0)
			break;
	}
	pthread_mutex_lock(&rd.mtx);
	rd.quit = 1;
	pthread_cond_broadcast(&rd.cond);
	pthread_mutex_unlock(&rd.mtx);
	summary(e, &p);
	if (!rd.eof)		/* stopped early: the reader may still be in read() or tiling; exit takes it down */
		return ret < 0 ? 1 : 0;
	pthread_join(rth, NULL);
	venc_free(e);
	free(frame);
	return ret < 0 ? 1 : 0;
}
