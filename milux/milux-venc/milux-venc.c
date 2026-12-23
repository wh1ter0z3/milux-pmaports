// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * milux-venc: H.264 encoding on the Tegra124 MSENC engine.
 *
 * Reads raw I420 frames on stdin, writes an Annex-B H.264 stream on stdout.
 * The engine is driven through /dev/tegra-msenc (work area mmap + method
 * lists); everything else lives here:
 *  - CPU tiler: I420 -> 16x16-tiled luma + 16x16-tiled interleaved UV, with
 *    an optional 180 degree turn (the rear camera's sensor is mounted flipped)
 *  - drv_pic_setup (B0B70006 layout), recon/reference surface layout, motion
 *    search recipe and the co-located MV chain (notes/msenc.md)
 *  - SPS/PPS (the engine only writes slice data)
 *  - frame-level rate control (the firmware runs in constant-QP mode and the
 *    QP of each frame is chosen here)
 *
 * With -d the frames come as camera dma-bufs on a socket instead
 * (milux-venc-proto.h) and the GPU tiles them straight into the engine's
 * input (venc-gpu.c): no pixel passes through the CPU.
 *
 * Usage: milux-venc -s WxH [-r fps] [-b bitrate] [-q qp] [-g gop] [-f] [-d] [-v]
 */
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "tegra-msenc-uapi.h"
#include "venc-gpu.h"

/* work area layout (byte offsets, all 256-byte aligned) */
#define OFF_SETUP	0x0000000
#define OFF_STAT	0x0001000
#define OFF_RC		0x0002000
#define OFF_COLOC_OUT	0x0010000	/* unused when chaining, kept for IDR */
#define OFF_ME0		0x0080000
#define OFF_ME1		0x00c0000
#define OFF_BS		0x0200000
#define BS_SIZE		0x0600000
#define OFF_Y		0x0800000
#define OFF_UV		0x1800000
#define IN_Y_STEP	0x0800000	/* second input slot (tiled while the first encodes) */
#define IN_UV_STEP	0x0400000	/* 1920x1088: Y 2 MiB, UV 1 MiB per slot */
#define GPU_Y_STEP	0x0200000	/* -d: three input slots the GPU writes */
#define GPU_UV_STEP	0x0100000
#define OFF_REC0	0x2000000	/* recon/ref slots: 32 MiB aligned, and the  */
#define OFF_REC1	0x4000000	/* writer's row -1 lands at slot + 32M - 64K */
#define OFF_COL0	0x5000000
#define OFF_COL1	0x5100000
#define WORK_MIN	0x6000000	/* 96 MiB */

#define ROW		0x10000		/* recon: 64 KiB per MB row */
#define STEP		0x20000

struct venc {
	int fd;
	uint8_t *mem;
	size_t mem_size;
	int w, h, hp;			/* hp = h rounded up to 16 */
	int mbx, mby;
	int fps, gop, flip, verbose;
	uint32_t chroma_off;		/* recon chroma offset inside a slot */
	int idr_id;
	/* rate control */
	double bitrate;
	int fixed_qp;
	double rc_T, rc_buf, rc_vbv, rc_C[2];
	int rc_last[2], rc_have[2];
};

/* ---------------------------------------------------------------- bits -- */

struct bw { uint8_t buf[256]; int bits; };


static void bw_u(struct bw *b, uint32_t v, int n)
{
	while (n--) {
		if ((v >> n) & 1)
			b->buf[b->bits >> 3] |= 0x80 >> (b->bits & 7);
		b->bits++;
	}
}

static void bw_ue(struct bw *b, uint32_t v)
{
	uint32_t x = v + 1;
	int n = 0;

	while ((x >> n) > 1)
		n++;
	bw_u(b, 0, n);
	bw_u(b, x, n + 1);
}

static void bw_se(struct bw *b, int v)
{
	bw_ue(b, v <= 0 ? (uint32_t)(-2 * v) : (uint32_t)(2 * v - 1));
}

/* rbsp trailing bits + emulation prevention, prefixed with a start code */
static size_t bw_nal(struct bw *b, uint8_t nal_hdr, uint8_t *out)
{
	size_t n = 0, len;
	int zeros = 0;

	bw_u(b, 1, 1);
	while (b->bits & 7)
		bw_u(b, 0, 1);
	len = b->bits >> 3;
	out[n++] = 0; out[n++] = 0; out[n++] = 0; out[n++] = 1;
	out[n++] = nal_hdr;
	for (size_t i = 0; i < len; i++) {
		if (zeros == 2 && b->buf[i] <= 3) {
			out[n++] = 3;
			zeros = 0;
		}
		out[n++] = b->buf[i];
		zeros = b->buf[i] ? 0 : zeros + 1;
	}
	return n;
}

static int level_idc(const struct venc *e)
{
	long mbps = (long)e->mbx * e->mby * e->fps;

	if (mbps <= 108000 && e->mbx * e->mby <= 3600)
		return 31;
	if (mbps <= 245760 && e->mbx * e->mby <= 8192)
		return 40;
	return 51;
}

static size_t write_sps_pps(const struct venc *e, uint8_t *out)
{
	struct bw b;
	size_t n;
	int crop = e->hp - e->h;

	memset(&b, 0, sizeof(b));
	bw_u(&b, 100, 8);		/* High */
	bw_u(&b, 0, 8);
	bw_u(&b, level_idc(e), 8);
	bw_ue(&b, 0);			/* sps id */
	bw_ue(&b, 1);			/* 4:2:0 */
	bw_ue(&b, 0); bw_ue(&b, 0);	/* 8 bit */
	bw_u(&b, 0, 1); bw_u(&b, 0, 1);
	bw_ue(&b, 4);			/* log2_max_frame_num - 4 */
	bw_ue(&b, 0);			/* poc type 0 */
	bw_ue(&b, 4);			/* log2_max_poc_lsb - 4 */
	bw_ue(&b, 1);			/* max refs */
	bw_u(&b, 0, 1);
	bw_ue(&b, e->mbx - 1);
	bw_ue(&b, e->mby - 1);
	bw_u(&b, 1, 1);			/* frame_mbs_only */
	bw_u(&b, 1, 1);			/* direct_8x8_inference */
	bw_u(&b, crop ? 1 : 0, 1);
	if (crop) {
		bw_ue(&b, 0); bw_ue(&b, 0); bw_ue(&b, 0);
		bw_ue(&b, crop / 2);
	}
	bw_u(&b, 1, 1);			/* VUI: frame timing only */
	bw_u(&b, 0, 1);			/* aspect_ratio_info */
	bw_u(&b, 0, 1);			/* overscan_info */
	bw_u(&b, 0, 1);			/* video_signal_type */
	bw_u(&b, 0, 1);			/* chroma_loc_info */
	bw_u(&b, 1, 1);			/* timing_info_present */
	bw_u(&b, 1, 32);		/* num_units_in_tick */
	bw_u(&b, 2 * e->fps, 32);	/* time_scale (field rate) */
	bw_u(&b, 1, 1);			/* fixed_frame_rate */
	bw_u(&b, 0, 1); bw_u(&b, 0, 1);	/* no NAL/VCL HRD */
	bw_u(&b, 0, 1);			/* pic_struct_present */
	bw_u(&b, 0, 1);			/* bitstream_restriction */
	n = bw_nal(&b, 0x67, out);

	memset(&b, 0, sizeof(b));
	bw_ue(&b, 0); bw_ue(&b, 0);
	bw_u(&b, 1, 1);			/* CABAC */
	bw_u(&b, 0, 1);
	bw_ue(&b, 0);			/* slice groups */
	bw_ue(&b, 0); bw_ue(&b, 0);	/* num_ref_idx default */
	bw_u(&b, 0, 1); bw_u(&b, 0, 2);
	bw_se(&b, 0); bw_se(&b, 0);	/* init qp/qs 26 */
	bw_se(&b, 0);			/* chroma qp offset */
	bw_u(&b, 1, 1);			/* deblocking control present */
	bw_u(&b, 0, 1); bw_u(&b, 0, 1);
	bw_u(&b, 1, 1);			/* transform_8x8 */
	bw_u(&b, 0, 1);
	bw_se(&b, 0);
	n += bw_nal(&b, 0x68, out + n);
	return n;
}

/* --------------------------------------------------------------- setup -- */

static void put16(uint8_t *p, unsigned int o, uint16_t v) { memcpy(p + o, &v, 2); }
static void put32(uint8_t *p, unsigned int o, uint32_t v) { memcpy(p + o, &v, 4); }
static uint32_t get32(const uint8_t *p, unsigned int o) { uint32_t v; memcpy(&v, p + o, 4); return v; }

static void surface_cfg(uint8_t *p, unsigned int o, int w, int h, int pitch,
			uint32_t luma_top, uint32_t chroma_top)
{
	put16(p, o + 0, w - 1);
	put16(p, o + 2, h - 1);
	put16(p, o + 4, pitch);
	put16(p, o + 6, pitch);
	put32(p, o + 12, luma_top);
	put32(p, o + 20, chroma_top);
	put32(p, o + 28, 1 << 7);	/* tiled_16x16 */
}

static void build_setup(const struct venc *e, uint8_t *s, int idr, int frame, int qp)
{
	int pitch = e->mbx * 16, mbs = e->mbx * e->mby;
	int pic_type = idr ? 3 : 0;

	memset(s, 0, 0x600);
	put32(s, 0x000, 0xB0B70006);
	/* reference reader: chroma offset in 256 B, recon writer: in 512 B */
	surface_cfg(s, 0x004, e->w, e->hp, 4096, 0, e->chroma_off / 256);
	surface_cfg(s, 0x024, e->w, e->hp, pitch, 0, 0);
	surface_cfg(s, 0x044, e->w, e->hp, 4096, 0, e->chroma_off / 512);
	put32(s, 0x064, 100 | 51 << 8 | 1 << 16 | 4 << 20 | 4 << 24 | 1 << 28);
	put32(s, 0x068, 1 << 8);			/* CABAC, init qp 26 */
	put32(s, 0x06c, 1 << 6 | 1 << 7);		/* deblock ctrl, 8x8 */
	for (int i = 1; i < 10; i++)			/* RC struct: unused in */
		s[0x070 + i] = 26;			/* constant-QP mode     */
	put32(s, 0x07c, 256); put32(s, 0x080, 256); put32(s, 0x084, 256);
	/* framerate and HRD sizes: read by the firmware even in constant-QP mode */
	put32(s, 0x088, e->fps);
	put32(s, 0x08c, 1000000); put32(s, 0x090, 1000000); put32(s, 0x094, 2000000);
	put32(s, 0x098, 1000000); put32(s, 0x09c, 2000000);

	/* pic_control */
	put16(s, 0x0c8 + 0xb8, frame & 0xff);		/* frame_num (8 bit) */
	put16(s, 0x0c8 + 0xba, (2 * frame) & 0xff);	/* poc lsb (8 bit) */
	put16(s, 0x0c8 + 0xbc, e->idr_id & 0xffff);
	put32(s, 0x18c, 0x200); put32(s, 0x190, 0x500);
	put32(s, 0x194, 0x300); put32(s, 0x198, 0x400);
	put32(s, 0x1a0, BS_SIZE);
	put32(s, 0x1a8, pic_type << 2 | 1 << 4 | 1 << 6);
	put32(s, 0x1b4, 0x40);				/* 4-byte start codes */

	/* slice_control */
	put32(s, 0x200, (mbs & 0x1ffff) | (qp & 0xff) << 17);
	put32(s, 0x208, 1 << 8 | 51 << 16 | (idr ? 1 << 24 : 0));

	/* md_control */
	put32(s, 0x304, 0x1ff | 0x1ff << 9 | 0xf << 18 | 0xf << 22);
	if (!idr)
		put32(s, 0x308, 0x0f | 1 << 27);

	/* quant_control */
	for (int i = 0; i < 16; i++) {
		put16(s, 0x410 + i * 2, 171); put16(s, 0x430 + i * 2, 85);
		put16(s, 0x454 + i * 2, 171); put16(s, 0x474 + i * 2, 85);
	}
	put16(s, 0x450, 171); put16(s, 0x452, 85);

	/* me_control (B0B7 layout): temporal+coloc+spatial hints, sparse stamp */
	if (!idr) {
		put32(s, 0x500, 1 << 1 | 1 << 4);
		put32(s, 0x50c, 0x3c0 | 0x3c0 << 10 | 0x3c0 << 20);
		put32(s, 0x528, 0x00000091);
		put32(s, 0x52c, 0x91000091);
	}
}

/* --------------------------------------------------------------- tiler -- */

/* I420 (w x h, tight) -> tiled Y (pitch = mbx*16) and tiled NV12 UV */
static void tile_frame(const struct venc *e, const uint8_t *src, uint8_t *ty, uint8_t *tuv)
{
	const int w = e->w, h = e->h, pitch = e->mbx * 16;
	const uint8_t *Y = src, *U = src + (size_t)w * h, *V = U + (size_t)(w / 2) * (h / 2);
	int ch = h / 2, chp = (ch + 15) & ~15;

	for (int y = 0; y < e->hp; y++) {
		int sy = y < h ? y : h - 1;
		const uint8_t *row;
		uint8_t tmp[4096];

		if (e->flip)
			sy = h - 1 - sy;
		row = Y + (size_t)sy * w;
		if (e->flip) {
			for (int x = 0; x < w; x++)
				tmp[x] = row[w - 1 - x];
			row = tmp;
		}
		uint8_t *dst = ty + (size_t)(y >> 4) * pitch * 16 + (y & 15) * 16;
		for (int tx = 0; tx < e->mbx; tx++)
			memcpy(dst + tx * 256, row + tx * 16, 16);
	}
	for (int y = 0; y < chp; y++) {
		int sy = y < ch ? y : ch - 1;
		uint8_t line[4096];

		if (e->flip)
			sy = ch - 1 - sy;
		const uint8_t *u = U + (size_t)sy * (w / 2), *v = V + (size_t)sy * (w / 2);
		for (int x = 0; x < w / 2; x++) {
			int sx = e->flip ? w / 2 - 1 - x : x;
			line[2 * x] = u[sx];
			line[2 * x + 1] = v[sx];
		}
		uint8_t *dst = tuv + (size_t)(y >> 4) * pitch * 16 + (y & 15) * 16;
		for (int tx = 0; tx < e->mbx; tx++)
			memcpy(dst + tx * 256, line + tx * 16, 16);
	}
}

/* ---------------------------------------------------------- rate control -- */

static double qstep(int qp) { return pow(2.0, (qp - 4) / 6.0); }

static int rc_qp(struct venc *e, int idr)
{
	int t = idr ? 1 : 0, g = e->gop;
	double wI = 4.0, c, p, want, q;
	int lo, hi, up;

	if (e->fixed_qp)
		return e->fixed_qp;
	if (!e->rc_have[t]) {
		if (t == 1 || !e->rc_have[1])
			return e->rc_last[t];
		c = e->rc_C[1] / wI;
		lo = 12; hi = 51;
	} else {
		c = e->rc_C[t];
		up = (idr ? 6 : 3) * (e->rc_buf > e->rc_vbv / 4 ? 2 : 1);
		lo = e->rc_last[t] - (idr ? 6 : 3);
		hi = e->rc_last[t] + up;
	}
	p = g > 1 ? e->rc_T * g / (g - 1 + wI) : e->rc_T;
	want = p * (idr ? wI : 1.0);
	want = fmax(want * 0.25, want - e->rc_buf / fmax(4.0, e->rc_vbv / e->rc_T / 4.0));
	q = 4 + 6 * log2(fmax(c / want, 1e-3));
	q = fmin(fmax(q, fmax(lo, 12)), fmin(hi, 51));
	if (idr)
		q = fmax(q, e->rc_last[0] - 4);
	return (int)lround(q);
}

static void rc_update(struct venc *e, int idr, int qp, double bits)
{
	int t = idr ? 1 : 0;
	double c = bits * qstep(qp);

	e->rc_C[t] = e->rc_have[t] ? 0.5 * e->rc_C[t] + 0.5 * c : c;
	e->rc_have[t] = 1;
	e->rc_last[t] = qp;
	e->rc_buf = fmin(fmax(e->rc_buf + bits - e->rc_T, -e->rc_vbv / 2), e->rc_vbv);
}

/* ----------------------------------------------------------------- job -- */

/* in_y/in_uv: the input planes; cpu_input: the CPU wrote them (clean the cache) */
static int run_job(struct venc *e, int frame, int idr, int f, uint32_t in_y, uint32_t in_uv,
		   int cpu_input)
{
	struct tegra_msenc_job job;
	uint32_t rec = (f & 1) ? OFF_REC1 : OFF_REC0;
	uint32_t ref = (f & 1) ? OFF_REC0 : OFF_REC1;
	uint32_t col_out = (f & 1) ? OFF_COL1 : OFF_COL0;
	uint32_t col_in = (f & 1) ? OFF_COL0 : OFF_COL1;
	int n = 0;

	memset(&job, 0, sizeof(job));
#define M(m, v)   do { job.method[n] = (m); job.value[n] = (v); job.offset[n] = TEGRA_MSENC_LITERAL; n++; } while (0)
#define B(m, o)   do { job.method[n] = (m); job.value[n] = 0; job.offset[n] = (o); n++; } while (0)
	M(0x700, 0x1103);		/* H.264, recon out, GPTIMER watchdog, const QP */
	M(0x704, frame);
	M(0x200, 1);
	B(0x710, OFF_SETUP);
	B(0x718, OFF_STAT);
	B(0x724, OFF_RC);
	B(0x71c, OFF_BS);
	B(0x734, in_y);
	B(0x740, in_uv);
	B(0x72c, col_out);
	B(0x730, rec);
	if (!idr) {
		B(0x728, col_in);
		B(0x400, ref);
		B(0x738, OFF_ME0);
	}
	B(0x73c, OFF_ME1);
	M(0x300, 0x100);
#undef M
#undef B
	job.num_methods = n;
	/* cache maintenance only for what the CPU touched */
	/* never the GPU's input: a clean would write stale CPU lines over its picture */
	job.num_to_device = cpu_input ? 4 : 2;
	job.to_device[0] = (struct tegra_msenc_range){ OFF_SETUP, 0x600 };
	job.to_device[1] = (struct tegra_msenc_range){ OFF_STAT, 256 };
	job.to_device[2] = (struct tegra_msenc_range){ in_y, (uint32_t)e->mbx * 16 * e->hp };
	job.to_device[3] = (struct tegra_msenc_range){ in_uv, (uint32_t)e->mbx * 16 * e->hp / 2 };
	job.num_from_device = 1;
	job.from_device[0] = (struct tegra_msenc_range){ OFF_STAT, 256 };
	if (ioctl(e->fd, TEGRA_MSENC_IOC_RUN, &job) < 0)
		return -errno;
	if (job.result < 0)
		return job.result;
	if (e->verbose > 1)
		fprintf(stderr, "frame %d %s: %u us\n", frame, idr ? "IDR" : "P", job.hw_us);
	return 0;
}

static void sync_range(struct venc *e, uint32_t off, uint32_t size, int to_device)
{
	struct tegra_msenc_sync sy = { off, size, to_device, 0 };

	if (ioctl(e->fd, TEGRA_MSENC_IOC_SYNC, &sy) < 0)
		perror("milux-venc: sync");
}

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

/* ------------------------------------------------------------- reader -- */

/*
 * Reading and tiling a frame costs the CPU about as long as the engine takes to encode one (1080p:
 * ~20 ms vs ~11 ms), so a reader thread fills one input slot while the engine encodes the other.
 */
struct reader {
	struct venc *e;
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

	for (;;) {
		pthread_mutex_lock(&rd->mtx);
		while (rd->full[slot] && !rd->quit)
			pthread_cond_wait(&rd->cond, &rd->mtx);
		int quit = rd->quit;
		pthread_mutex_unlock(&rd->mtx);
		if (quit || read_full(0, rd->frame, rd->fsz) != (ssize_t)rd->fsz)
			break;
		tile_frame(rd->e, rd->frame, rd->e->mem + OFF_Y + slot * IN_Y_STEP,
			   rd->e->mem + OFF_UV + slot * IN_UV_STEP);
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

struct enc_state {
	uint8_t hdr[512];
	size_t hdr_len;
	long nframes;
	double t_hw;
};

/* one frame from the input planes to stdout; < 0: stop */
static int encode_one(struct venc *e, struct enc_state *es, uint32_t in_y, uint32_t in_uv,
		      int cpu_input)
{
	int f = (int)(es->nframes % e->gop), idr = f == 0, qp, ret;
	uint32_t nbytes;
	struct timespec t0, t1;

	qp = rc_qp(e, idr);
	build_setup(e, e->mem + OFF_SETUP, idr, f, qp);
	memset(e->mem + OFF_STAT, 0, 256);
	clock_gettime(CLOCK_MONOTONIC, &t0);
	ret = run_job(e, f, idr, (int)es->nframes, in_y, in_uv, cpu_input);
	clock_gettime(CLOCK_MONOTONIC, &t1);
	if (ret < 0) {
		fprintf(stderr, "milux-venc: frame %ld failed: %s\n", es->nframes, strerror(-ret));
		return ret;
	}
	es->t_hw += (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
	nbytes = get32(e->mem, OFF_STAT + 17 * 4);
	if (!nbytes || nbytes > BS_SIZE) {
		fprintf(stderr, "milux-venc: frame %ld: bad size %u\n", es->nframes, nbytes);
		return -EIO;
	}
	sync_range(e, OFF_BS, nbytes, 0);
	if (idr && write_full(1, es->hdr, es->hdr_len) < 0)
		return -EPIPE;
	if (write_full(1, e->mem + OFF_BS, nbytes) < 0)
		return -EPIPE;
	rc_update(e, idr, qp, nbytes * 8.0);
	if (idr)
		e->idr_id++;
	if (e->verbose > 1)
		fprintf(stderr, "frame %ld %s qp %d %u B\n", es->nframes, idr ? "I" : "P", qp, nbytes);
	es->nframes++;
	return 0;
}

/* ------------------------------------------------------- -d: GPU input -- */

#define GPU_SLOTS 3

struct gpu_in {
	struct venc *e;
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
	struct venc *e = gi->e;
	struct gtile *g = gtile_new(e->w, e->h, e->flip, e->fd, GPU_SLOTS, gi->y_off, gi->uv_off);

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
static int run_gpu(struct venc *e, struct enc_state *es)
{
	struct gpu_in gi = { .e = e, .mtx = PTHREAD_MUTEX_INITIALIZER,
			     .cond = PTHREAD_COND_INITIALIZER, .ready = -1, .enc = -1, .last = -1 };
	uint32_t ysz = gtile_plane_bytes(e->w, e->h, 0), uvsz = gtile_plane_bytes(e->w, e->h, 1);
	pthread_t th;
	double t0 = 0, period = 1.0 / e->fps;
	unsigned long dups = 0;
	int ret = 0;

	if (ysz > GPU_Y_STEP || uvsz > GPU_UV_STEP) {
		sock_send(VENC_FAIL, 0);
		return -EINVAL;
	}
	for (int s = 0; s < GPU_SLOTS; s++) {
		gi.y_off[s] = OFF_Y + s * GPU_Y_STEP;
		gi.uv_off[s] = OFF_UV + s * GPU_UV_STEP;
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
		ret = encode_one(e, es, gi.y_off[slot], gi.uv_off[slot], 0);

		pthread_mutex_lock(&gi.mtx);
		gi.last = slot;
		gi.enc = -1;
		pthread_mutex_unlock(&gi.mtx);
		if (ret < 0)
			break;

		/* the next frame's time; far behind (> 0.5 s): skip frames, keep the clock */
		double next = t0 + es->nframes * period, now = mono_s();
		if (now > next + 0.5)
			es->nframes += (long)((now - next) / period);
		else if (next > now) {
			struct timespec ts = { (time_t)(next - now), (long)((next - now - (time_t)(next - now)) * 1e9) };
			nanosleep(&ts, NULL);
		}
	}
	if (e->verbose)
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

int main(int argc, char **argv)
{
	struct venc e = { .fps = 30, .gop = 0 };
	struct tegra_msenc_info info;
	struct enc_state es = { 0 };
	uint8_t *frame;
	size_t fsz;
	int c, ret = 0, dmabuf = 0;

	while ((c = getopt(argc, argv, "s:r:b:q:g:fdv")) != -1) {
		switch (c) {
		case 's': if (sscanf(optarg, "%dx%d", &e.w, &e.h) != 2) usage(); break;
		case 'r': e.fps = atoi(optarg); break;
		case 'b': e.bitrate = atof(optarg); break;
		case 'q': e.fixed_qp = atoi(optarg); break;
		case 'g': e.gop = atoi(optarg); break;
		case 'f': e.flip = 1; break;
		case 'd': dmabuf = 1; break;
		case 'v': e.verbose++; break;
		default: usage();
		}
	}
	if (e.w < 64 || e.h < 64 || e.w > 1920 || e.h > 1088 || e.w % 16 || e.h % 2 || e.fps < 1)
		usage();
	if (!e.gop)
		e.gop = 2 * e.fps;
	if (e.gop > 127)
		e.gop = 127;
	e.hp = (e.h + 15) & ~15;
	e.mbx = e.w / 16;
	e.mby = e.hp / 16;
	if (!e.bitrate)
		e.bitrate = e.w * e.hp > 1280 * 736 ? 12e6 : 6e6;
	{
		uint32_t luma_end = (e.mby + 1) * ROW;

		e.chroma_off = (luma_end + ROW + STEP - 1) / STEP * STEP;
	}
	e.rc_T = e.bitrate / e.fps;
	e.rc_vbv = e.bitrate;
	e.rc_last[0] = 30; e.rc_last[1] = 27;

	e.fd = open("/dev/tegra-msenc", O_RDWR | O_CLOEXEC);
	if (e.fd < 0) {
		perror("milux-venc: /dev/tegra-msenc");
		if (dmabuf)
			sock_send(VENC_FAIL, 0);
		return 1;
	}
	if (ioctl(e.fd, TEGRA_MSENC_IOC_INFO, &info) < 0 || info.work_size < WORK_MIN) {
		fprintf(stderr, "milux-venc: work area too small (%llu, need %u; load with work_size=%u)\n",
			(unsigned long long)info.work_size, WORK_MIN, WORK_MIN);
		return 1;
	}
	e.mem_size = info.work_size;
	e.mem = mmap(NULL, e.mem_size, PROT_READ | PROT_WRITE, MAP_SHARED, e.fd, 0);
	if (e.mem == MAP_FAILED) {
		perror("milux-venc: mmap");
		return 1;
	}
	memset(e.mem + OFF_ME0, 0, OFF_BS - OFF_ME0);
	memset(e.mem + OFF_RC, 0, 0x1000);
	sync_range(&e, OFF_RC, 0x1000, 1);
	sync_range(&e, OFF_ME0, OFF_BS - OFF_ME0, 1);

	es.hdr_len = write_sps_pps(&e, es.hdr);
	if (e.verbose)
		fprintf(stderr, "milux-venc: %dx%d (%dx%d MBs) %d fps, gop %d, %s %.0f, clk %u\n",
			e.w, e.h, e.mbx, e.mby, e.fps, e.gop, e.fixed_qp ? "qp" : "bitrate",
			e.fixed_qp ? (double)e.fixed_qp : e.bitrate, info.clk_rate);

	if (dmabuf) {
		ret = run_gpu(&e, &es);
		if (e.verbose && es.nframes)
			fprintf(stderr, "milux-venc: %ld frames, %.1f ms/frame in the job\n",
				es.nframes, es.t_hw / es.nframes);
		return ret < 0 ? 1 : 0;
	}

	fsz = (size_t)e.w * e.h * 3 / 2;
	frame = malloc(fsz);
	if (!frame)
		return 1;
	struct reader rd = { .e = &e, .frame = frame, .fsz = fsz,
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
		ret = encode_one(&e, &es, OFF_Y + slot * IN_Y_STEP, OFF_UV + slot * IN_UV_STEP, 1);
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
	if (e.verbose && es.nframes)
		fprintf(stderr, "milux-venc: %ld frames, %.1f ms/frame in the job\n", es.nframes,
			es.t_hw / es.nframes);
	if (!rd.eof)		/* stopped early: the reader may still be in read() or tiling; exit takes it down */
		return ret < 0 ? 1 : 0;
	pthread_join(rth, NULL);
	munmap(e.mem, e.mem_size);
	close(e.fd);
	free(frame);
	return ret < 0 ? 1 : 0;
}
