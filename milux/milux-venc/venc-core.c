// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * venc-core: H.264 encoding on the Tegra124 MSENC engine (see venc-core.h).
 *
 * The engine is driven through /dev/tegra-msenc (work area mmap + method
 * lists); everything else lives here:
 *  - CPU tiler: I420/NV12 -> 16x16-tiled luma + 16x16-tiled interleaved UV,
 *    with an optional 180 degree turn (the rear camera's sensor is mounted
 *    flipped) and edge padding to whole macroblocks
 *  - drv_pic_setup (B0B70006 layout), recon/reference surface layout, motion
 *    search recipe and the co-located MV chain (notes/msenc.md)
 *  - SPS/PPS (the engine only writes slice data)
 *  - frame-level rate control (the firmware runs in constant-QP mode and the
 *    QP of each frame is chosen here)
 */
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "tegra-msenc-uapi.h"
#include "venc-core.h"

/* work area layout (byte offsets, all 256-byte aligned) */
#define OFF_SETUP	0x0000000
#define OFF_STAT	0x0001000
#define OFF_RC		0x0002000
#define OFF_COLOC_OUT	0x0010000	/* unused when chaining, kept for IDR */
#define OFF_ME0		0x0080000
#define OFF_ME1		0x00c0000
#define OFF_BS		0x0200000
#define BS_SIZE		0x0600000
#define OFF_Y		VENC_OFF_Y
#define OFF_UV		VENC_OFF_UV
#define IN_Y_STEP	VENC_IN_Y_STEP	/* second input slot (tiled while the first encodes) */
#define IN_UV_STEP	VENC_IN_UV_STEP	/* 1920x1088: Y 2 MiB, UV 1 MiB per slot */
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
	unsigned int clk_rate;
	struct venc_params p;
	int w, h, cw, hp;		/* picture size; cw/hp = coded (whole MBs) */
	int mbx, mby;
	int fps, gop, flip, verbose;
	uint32_t chroma_off;		/* recon chroma offset inside a slot */
	int idr_id;
	long nframes, gop_start;	/* frame clock; frame number of the last IDR */
	double t_hw;
	uint8_t hdr[512];
	size_t hdr_len;
	/* rate control */
	double bitrate;
	int fixed_qp;
	double rc_T, rc_buf, rc_vbv, rc_C[2];
	int rc_last[2], rc_have[2];
};

static void seterr(char *err, size_t n, const char *fmt, ...)
{
	va_list ap;

	if (!err || !n)
		return;
	va_start(ap, fmt);
	vsnprintf(err, n, fmt, ap);
	va_end(ap);
}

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
	int crop_b = e->hp - e->h, crop_r = e->cw - e->w;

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
	bw_u(&b, crop_b || crop_r ? 1 : 0, 1);
	if (crop_b || crop_r) {		/* units of 2 pixels (4:2:0) */
		bw_ue(&b, 0); bw_ue(&b, crop_r / 2); bw_ue(&b, 0);
		bw_ue(&b, crop_b / 2);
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
	surface_cfg(s, 0x004, e->cw, e->hp, 4096, 0, e->chroma_off / 256);
	surface_cfg(s, 0x024, e->cw, e->hp, pitch, 0, 0);
	surface_cfg(s, 0x044, e->cw, e->hp, 4096, 0, e->chroma_off / 512);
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

/* one row of cw bytes (16-byte columns) into the tiled plane at row y */
static inline void tile_row(const struct venc *e, uint8_t *plane, int y, const uint8_t *row)
{
	const int pitch = e->mbx * 16;
	uint8_t *dst = plane + (size_t)(y >> 4) * pitch * 16 + (y & 15) * 16;

	for (int tx = 0; tx < e->mbx; tx++)
		memcpy(dst + tx * 256, row + tx * 16, 16);
}

/* luma: rows past the bottom repeat the last row, columns past w the last column */
static void tile_luma(const struct venc *e, const uint8_t *Y, int ys, uint8_t *ty)
{
	const int w = e->w, h = e->h;

	for (int y = 0; y < e->hp; y++) {
		int sy = y < h ? y : h - 1;
		const uint8_t *row;
		uint8_t tmp[VENC_MAX_W];

		if (e->flip)
			sy = h - 1 - sy;
		row = Y + (size_t)sy * ys;
		if (e->flip) {
			for (int x = 0; x < w; x++)
				tmp[x] = row[w - 1 - x];
			row = tmp;
		}
		if (e->cw > w) {
			if (row != tmp)
				memcpy(tmp, row, w);
			memset(tmp + w, tmp[w - 1], e->cw - w);
			row = tmp;
		}
		tile_row(e, ty, y, row);
	}
}

/* I420 (strided) -> tiled Y (pitch = mbx*16) and tiled NV12 UV */
static void tile_frame(const struct venc *e, const uint8_t *Y, int ys, const uint8_t *U, int us,
		       const uint8_t *V, int vs, uint8_t *ty, uint8_t *tuv)
{
	const int cw2 = e->w / 2;
	int ch = e->h / 2, chp = (ch + 15) & ~15;

	tile_luma(e, Y, ys, ty);
	for (int y = 0; y < chp; y++) {
		int sy = y < ch ? y : ch - 1;
		uint8_t line[VENC_MAX_W];

		if (e->flip)
			sy = ch - 1 - sy;
		const uint8_t *u = U + (size_t)sy * us, *v = V + (size_t)sy * vs;
		for (int x = 0; x < cw2; x++) {
			int sx = e->flip ? cw2 - 1 - x : x;
			line[2 * x] = u[sx];
			line[2 * x + 1] = v[sx];
		}
		for (int x = 2 * cw2; x < e->cw; x += 2) {
			line[x] = line[2 * cw2 - 2];
			line[x + 1] = line[2 * cw2 - 1];
		}
		tile_row(e, tuv, y, line);
	}
}

static void tile_frame_nv12(const struct venc *e, const uint8_t *Y, int ys, const uint8_t *UV,
			    int uvs, uint8_t *ty, uint8_t *tuv)
{
	const int cw2 = e->w / 2;
	int ch = e->h / 2, chp = (ch + 15) & ~15;

	tile_luma(e, Y, ys, ty);
	for (int y = 0; y < chp; y++) {
		int sy = y < ch ? y : ch - 1;
		uint8_t line[VENC_MAX_W];
		const uint8_t *row;

		if (e->flip)
			sy = ch - 1 - sy;
		row = UV + (size_t)sy * uvs;
		if (e->flip) {
			for (int x = 0; x < cw2; x++) {
				line[2 * x] = row[2 * (cw2 - 1 - x)];
				line[2 * x + 1] = row[2 * (cw2 - 1 - x) + 1];
			}
		} else {
			memcpy(line, row, 2 * cw2);
		}
		for (int x = 2 * cw2; x < e->cw; x += 2) {
			line[x] = line[2 * cw2 - 2];
			line[x + 1] = line[2 * cw2 - 1];
		}
		tile_row(e, tuv, y, line);
	}
}

void venc_tile_i420(struct venc *e, int slot, const uint8_t *y, int ystride,
		    const uint8_t *u, int ustride, const uint8_t *v, int vstride)
{
	tile_frame(e, y, ystride, u, ustride, v, vstride, e->mem + OFF_Y + slot * IN_Y_STEP,
		   e->mem + OFF_UV + slot * IN_UV_STEP);
}

void venc_tile_nv12(struct venc *e, int slot, const uint8_t *y, int ystride,
		    const uint8_t *uv, int uvstride)
{
	tile_frame_nv12(e, y, ystride, uv, uvstride, e->mem + OFF_Y + slot * IN_Y_STEP,
			e->mem + OFF_UV + slot * IN_UV_STEP);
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

void venc_set_bitrate(struct venc *e, double bitrate)
{
	if (bitrate <= 0)
		return;
	e->bitrate = bitrate;
	e->rc_T = e->bitrate / e->fps;
	e->rc_vbv = e->bitrate;
	e->rc_buf = fmin(fmax(e->rc_buf, -e->rc_vbv / 2), e->rc_vbv);
}

/* ----------------------------------------------------------------- job -- */

/* in_y/in_uv: the input planes; cpu_input: the CPU wrote them (clean the cache) */
static int run_job(struct venc *e, int frame, int idr, int f, uint32_t in_y, uint32_t in_uv,
		   int cpu_input, unsigned int *hw_us)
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
	/*
	 * Chroma is hp/2 rows, but in whole 16-row tiles: with hp/2 not a multiple of 16 (720p: 360) the
	 * last tile row's right part was left out of the clean and the engine read stale DRAM there
	 * (run-to-run differences in the bottom chroma rows before 0.2).
	 */
	job.to_device[3] = (struct tegra_msenc_range){ in_uv, (uint32_t)e->mbx * 16 * ((e->hp / 2 + 15) & ~15) };
	job.num_from_device = 1;
	job.from_device[0] = (struct tegra_msenc_range){ OFF_STAT, 256 };
	if (ioctl(e->fd, TEGRA_MSENC_IOC_RUN, &job) < 0)
		return -errno;
	if (job.result < 0)
		return job.result;
	*hw_us = job.hw_us;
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

int venc_encode_at(struct venc *e, uint32_t in_y, uint32_t in_uv, int cpu_input,
		   int force_idr, struct venc_au *au)
{
	int f, idr, qp, ret;
	unsigned int hw_us = 0;
	uint32_t nbytes;
	struct timespec t0, t1;

	if (!e->mbx)
		return -EINVAL;
	if (force_idr)
		e->gop_start = e->nframes;
	f = (int)((e->nframes - e->gop_start) % e->gop);
	idr = f == 0;
	qp = rc_qp(e, idr);
	build_setup(e, e->mem + OFF_SETUP, idr, f, qp);
	memset(e->mem + OFF_STAT, 0, 256);
	clock_gettime(CLOCK_MONOTONIC, &t0);
	ret = run_job(e, f, idr, (int)e->nframes, in_y, in_uv, cpu_input, &hw_us);
	clock_gettime(CLOCK_MONOTONIC, &t1);
	if (ret < 0) {
		if (e->verbose)
			fprintf(stderr, "milux-venc: frame %ld failed: %s\n", e->nframes, strerror(-ret));
		return ret;
	}
	e->t_hw += (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
	nbytes = get32(e->mem, OFF_STAT + 17 * 4);
	if (!nbytes || nbytes > BS_SIZE) {
		if (e->verbose)
			fprintf(stderr, "milux-venc: frame %ld: bad size %u\n", e->nframes, nbytes);
		return -EIO;
	}
	sync_range(e, OFF_BS, nbytes, 0);
	rc_update(e, idr, qp, nbytes * 8.0);
	if (idr)
		e->idr_id++;
	if (e->verbose > 1)
		fprintf(stderr, "frame %ld %s qp %d %u B\n", e->nframes, idr ? "I" : "P", qp, nbytes);
	e->nframes++;
	au->data = e->mem + OFF_BS;
	au->size = nbytes;
	au->idr = idr;
	au->qp = qp;
	au->hw_us = hw_us;
	return 0;
}

int venc_encode(struct venc *e, int slot, int force_idr, struct venc_au *au)
{
	return venc_encode_at(e, OFF_Y + slot * IN_Y_STEP, OFF_UV + slot * IN_UV_STEP, 1,
			      force_idr, au);
}

void venc_skip(struct venc *e, long n) { e->nframes += n; }
long venc_frames(const struct venc *e) { return e->nframes; }
double venc_hw_ms(const struct venc *e) { return e->t_hw; }
int venc_fd(const struct venc *e) { return e->fd; }
int venc_level(const struct venc *e) { return level_idc(e); }
const struct venc_params *venc_get_params(const struct venc *e) { return &e->p; }

const uint8_t *venc_headers(const struct venc *e, size_t *len)
{
	*len = e->hdr_len;
	return e->hdr;
}

/* ------------------------------------------------------------ open/close -- */

struct venc *venc_new(char *err, size_t errlen)
{
	struct tegra_msenc_info info;
	struct venc *e = calloc(1, sizeof(*e));
	int saved;

	if (!e) {
		seterr(err, errlen, "out of memory");
		errno = ENOMEM;
		return NULL;
	}
	e->fd = open("/dev/tegra-msenc", O_RDWR | O_CLOEXEC);
	if (e->fd < 0) {
		saved = errno;
		if (saved == EBUSY)
			seterr(err, errlen, "/dev/tegra-msenc: busy (another encoder, e.g. a camera recording, has it open)");
		else
			seterr(err, errlen, "/dev/tegra-msenc: %s", strerror(saved));
		free(e);
		errno = saved;
		return NULL;
	}
	if (ioctl(e->fd, TEGRA_MSENC_IOC_INFO, &info) < 0 || info.work_size < WORK_MIN) {
		seterr(err, errlen, "work area too small (%llu, need %u; load with work_size=%u)",
		       (unsigned long long)info.work_size, WORK_MIN, WORK_MIN);
		close(e->fd);
		free(e);
		errno = ENOSPC;
		return NULL;
	}
	e->clk_rate = info.clk_rate;
	e->mem_size = info.work_size;
	e->mem = mmap(NULL, e->mem_size, PROT_READ | PROT_WRITE, MAP_SHARED, e->fd, 0);
	if (e->mem == MAP_FAILED) {
		saved = errno;
		seterr(err, errlen, "mmap: %s", strerror(saved));
		close(e->fd);
		free(e);
		errno = saved;
		return NULL;
	}
	return e;
}

int venc_configure(struct venc *e, const struct venc_params *p, char *err, size_t errlen)
{
	if (p->width < 64 || p->height < 64 || p->width > VENC_MAX_W || p->height > VENC_MAX_H ||
	    p->width % 2 || p->height % 2 || p->fps < 1 || p->qp < 0 || p->qp > 51) {
		seterr(err, errlen, "unsupported parameters %dx%d @ %d fps qp %d (even sizes 64x64..%dx%d)",
		       p->width, p->height, p->fps, p->qp, VENC_MAX_W, VENC_MAX_H);
		return -EINVAL;
	}
	e->p = *p;
	e->w = p->width;
	e->h = p->height;
	e->fps = p->fps;
	e->gop = p->gop;
	e->flip = p->flip;
	e->verbose = p->verbose;
	e->fixed_qp = p->qp;
	e->bitrate = p->bitrate;
	if (e->gop <= 0)
		e->gop = 2 * e->fps;
	if (e->gop > 127)
		e->gop = 127;
	e->p.gop = e->gop;
	e->cw = (e->w + 15) & ~15;
	e->hp = (e->h + 15) & ~15;
	e->mbx = e->cw / 16;
	e->mby = e->hp / 16;
	if (!e->bitrate)
		e->bitrate = e->w * e->hp > 1280 * 736 ? 12e6 : 6e6;
	e->p.bitrate = e->bitrate;
	{
		uint32_t luma_end = (e->mby + 1) * ROW;

		e->chroma_off = (luma_end + ROW + STEP - 1) / STEP * STEP;
	}
	e->rc_T = e->bitrate / e->fps;
	e->rc_vbv = e->bitrate;
	e->rc_buf = 0;
	e->rc_have[0] = e->rc_have[1] = 0;
	e->rc_C[0] = e->rc_C[1] = 0;
	e->rc_last[0] = 30; e->rc_last[1] = 27;
	e->idr_id = 0;
	e->nframes = e->gop_start = 0;
	e->t_hw = 0;

	memset(e->mem + OFF_ME0, 0, OFF_BS - OFF_ME0);
	memset(e->mem + OFF_RC, 0, 0x1000);
	sync_range(e, OFF_RC, 0x1000, 1);
	sync_range(e, OFF_ME0, OFF_BS - OFF_ME0, 1);

	e->hdr_len = write_sps_pps(e, e->hdr);
	if (e->verbose)
		fprintf(stderr, "milux-venc: %dx%d (%dx%d MBs) %d fps, gop %d, %s %.0f, clk %u\n",
			e->w, e->h, e->mbx, e->mby, e->fps, e->gop, e->fixed_qp ? "qp" : "bitrate",
			e->fixed_qp ? (double)e->fixed_qp : e->bitrate, e->clk_rate);
	return 0;
}

void venc_free(struct venc *e)
{
	if (!e)
		return;
	if (e->mem && e->mem != MAP_FAILED)
		munmap(e->mem, e->mem_size);
	if (e->fd >= 0)
		close(e->fd);
	free(e);
}
