/* SPDX-License-Identifier: GPL-3.0-or-later */
/*
 * venc-core: the MSENC H.264 encoder as a small library (used by the
 * milux-venc CLI and the GStreamer element miluxh264enc).
 *
 *   e = venc_new(err, sizeof(err));		open /dev/tegra-msenc, map the work area
 *   venc_configure(e, &params, err, n);		size, rate control, SPS/PPS
 *   for each frame:
 *	venc_tile_i420(e, slot, ...)		CPU tiler into input slot 0 or 1
 *	venc_encode(e, slot, force_idr, &au)	one access unit
 *   venc_free(e);
 *
 * The device has one opener at a time: venc_new() fails with errno EBUSY
 * while another process (e.g. the camera recording) holds it.
 * Not thread safe per handle, except that tiling into one slot may run while
 * venc_encode() works on the other slot.
 */
#ifndef VENC_CORE_H
#define VENC_CORE_H

#include <stddef.h>
#include <stdint.h>

#define VENC_MAX_W	1920
#define VENC_MAX_H	1088

/* work area layout of the input slots (byte offsets) */
#define VENC_OFF_Y	0x0800000
#define VENC_OFF_UV	0x1800000
#define VENC_IN_Y_STEP	0x0800000	/* CPU input: two slots */
#define VENC_IN_UV_STEP	0x0400000

struct venc;

struct venc_params {
	int width, height;	/* even, 64..1920 x 64..1088; width not a multiple of 16 is padded + cropped */
	int fps;		/* >= 1 (frame rate in the SPS and rate control) */
	double bitrate;		/* bits/s, 0: 6 Mb/s up to 720p, 12 Mb/s above */
	int qp;			/* constant QP 1..51, 0: rate control */
	int gop;		/* IDR interval, 0: 2 * fps; at most 127 */
	int flip;		/* turn the picture 180 degrees */
	int verbose;		/* stderr: 1 summary, 2 per frame */
};

struct venc_au {
	const uint8_t *data;	/* slice data (Annex B), valid until the next encode */
	size_t size;
	int idr;		/* IDR: venc_headers() must go in front of it */
	int qp;
	unsigned int hw_us;
};

/* errors: NULL / < 0 (-errno), with a message in err */
struct venc *venc_new(char *err, size_t errlen);
int venc_configure(struct venc *e, const struct venc_params *p, char *err, size_t errlen);
void venc_free(struct venc *e);

/* SPS + PPS (Annex B, 4-byte start codes) */
const uint8_t *venc_headers(const struct venc *e, size_t *len);
/* the H.264 level the SPS announces (31, 40, 51) */
int venc_level(const struct venc *e);
int venc_fd(const struct venc *e);
const struct venc_params *venc_get_params(const struct venc *e);
/* new target bit rate; takes effect with the next frame */
void venc_set_bitrate(struct venc *e, double bitrate);

/* CPU tiler: a frame into input slot 0/1 (strides in bytes) */
void venc_tile_i420(struct venc *e, int slot, const uint8_t *y, int ystride,
		    const uint8_t *u, int ustride, const uint8_t *v, int vstride);
void venc_tile_nv12(struct venc *e, int slot, const uint8_t *y, int ystride,
		    const uint8_t *uv, int uvstride);

/* encode input slot 0/1; force_idr starts a new GOP here */
int venc_encode(struct venc *e, int slot, int force_idr, struct venc_au *au);
/* encode planes at work area offsets; cpu_input: the CPU wrote them (clean the cache) */
int venc_encode_at(struct venc *e, uint32_t in_y, uint32_t in_uv, int cpu_input,
		   int force_idr, struct venc_au *au);
/* advance the frame clock by n frames without encoding (milux-venc -d skipping) */
void venc_skip(struct venc *e, long n);
long venc_frames(const struct venc *e);
/* milliseconds spent in jobs so far */
double venc_hw_ms(const struct venc *e);

#endif
