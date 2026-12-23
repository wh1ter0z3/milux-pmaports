// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * GPU tiler for milux-venc -d: camera YU12 dma-bufs -> the engine's input
 * format (NV12, both planes in 16x16 tiles of 256 contiguous bytes, tiles in
 * raster order), written by the GPU straight into work area ranges that
 * /dev/tegra-msenc exports as dma-bufs. No pixel passes through the CPU.
 *
 * Each output plane is rendered as a linear R8 image k tiles (256 * k bytes)
 * wide, one fragment per output byte; the index math is the one of
 * apps/camera-encode/gpu-tile16.c (checked bit-exactly against a CPU tiler).
 * Padding rows below the picture are black (the SPS crops them).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <gbm.h>

#include "tegra-msenc-uapi.h"
#include "venc-gpu.h"

#ifndef DRM_FORMAT_R8
#define DRM_FORMAT_R8 0x20203852	/* 'R8  ' */
#endif

#define MAX_ROWS 16384			/* GK20A render target limit */
#define MAX_K 32			/* tiles per output row (8192 bytes) */

static const char *vs_src =
	"#version 300 es\n"
	"void main() {\n"
	"	vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2));\n"
	"	gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);\n"
	"}\n";

static const char *fs_src =
	"#version 300 es\n"
	"precision highp float;\n"
	"precision highp int;\n"
	"uniform highp sampler2D t0;	/* Y, or U for the chroma pass */\n"
	"uniform highp sampler2D t1;	/* V for the chroma pass */\n"
	"uniform int plane;		/* 0 luma, 1 chroma (interleaved UV) */\n"
	"uniform int tw;		/* tiles per source row */\n"
	"uniform int k;			/* tiles per output row */\n"
	"uniform int ntiles;\n"
	"uniform ivec2 size;		/* plane size in bytes (w, h) */\n"
	"uniform int flip;\n"
	"out vec4 o;\n"
	"void main() {\n"
	"	ivec2 p = ivec2(gl_FragCoord.xy);\n"
	"	int tile = p.y * k + (p.x >> 8);\n"
	"	int b = p.x & 255;\n"
	"	if (tile >= ntiles) { o = vec4(0.0); return; }\n"
	"	ivec2 s = ivec2((tile % tw) * 16 + (b & 15), (tile / tw) * 16 + (b >> 4));\n"
	"	if (s.y >= size.y) {\n"
	"		o = vec4(plane == 0 ? 16.0 / 255.0 : 128.0 / 255.0);\n"
	"		return;\n"
	"	}\n"
	"	if (plane == 0) {\n"
	"		if (flip == 1) s = size - 1 - s;\n"
	"		o = vec4(texelFetch(t0, s, 0).r);\n"
	"	} else {\n"
	"		ivec2 c = ivec2(s.x >> 1, s.y);\n"
	"		if (flip == 1) c = ivec2((size.x >> 1) - 1 - c.x, size.y - 1 - c.y);\n"
	"		o = vec4((s.x & 1) == 0 ? texelFetch(t0, c, 0).r : texelFetch(t1, c, 0).r);\n"
	"	}\n"
	"}\n";

struct gplane {			/* one tiled output plane of one slot */
	EGLImageKHR img;
	GLuint tex, fbo;
};

struct gsrc {			/* one imported camera buffer */
	int valid;
	EGLImageKHR img[3];
	GLuint tex[3];
};

struct gtile {
	int w, h, flip, nslots;
	int drm;
	struct gbm_device *gbm;
	EGLDisplay dpy;
	EGLContext ctx;
	GLuint prog;
	GLint u_plane, u_tw, u_k, u_ntiles, u_size, u_flip;
	int k[2], rows[2], ntiles[2];		/* luma, chroma */
	struct gplane out[VENC_GPU_MAX_SLOTS][2];
	struct gsrc src[VENC_MAX_BUFS];
};

static PFNEGLCREATEIMAGEKHRPROC create_image;
static PFNEGLDESTROYIMAGEKHRPROC destroy_image;
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC image_target_tex;

static GLuint shader(GLenum type, const char *src)
{
	GLuint s = glCreateShader(type);
	GLint ok;

	glShaderSource(s, 1, &src, NULL);
	glCompileShader(s);
	glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
	if (!ok) {
		char log[1024];

		glGetShaderInfoLog(s, sizeof(log), NULL, log);
		fprintf(stderr, "milux-venc: shader: %s\n", log);
		return 0;
	}
	return s;
}

/* the nouveau render node */
static int open_gpu_node(void)
{
	char path[64], link[256], drv[512];

	for (int i = 128; i < 136; i++) {
		snprintf(link, sizeof(link), "/sys/class/drm/renderD%d/device/driver", i);
		ssize_t n = readlink(link, drv, sizeof(drv) - 1);
		if (n <= 0)
			continue;
		drv[n] = 0;
		if (strstr(drv, "/nouveau")) {
			snprintf(path, sizeof(path), "/dev/dri/renderD%d", i);
			return open(path, O_RDWR | O_CLOEXEC);
		}
	}
	return -1;
}

/* tiles per output row: a power of two dividing the tile count (no spill past the plane) */
static void plane_shape(int ntiles, int *k, int *rows)
{
	int kk = 1;

	while (kk < MAX_K && ntiles % (kk * 2) == 0)
		kk *= 2;
	while ((ntiles + kk - 1) / kk > MAX_ROWS)
		kk *= 2;
	*k = kk;
	*rows = (ntiles + kk - 1) / kk;
}

uint32_t gtile_plane_bytes(int w, int h, int chroma)
{
	int hp = (((chroma ? h / 2 : h) + 15) & ~15), ntiles = (w / 16) * (hp / 16), k, rows;

	plane_shape(ntiles, &k, &rows);
	return ((uint32_t)rows * k * 256 + 4095) & ~4095u;
}

static int render_target(struct gtile *g, struct gplane *po, int msenc_fd, uint32_t off, int c)
{
	struct tegra_msenc_export ex = {
		.offset = off,
		.size = gtile_plane_bytes(g->w, g->h, c),
		.flags = O_CLOEXEC | O_RDWR,
	};

	if (ioctl(msenc_fd, TEGRA_MSENC_IOC_EXPORT, &ex) < 0) {
		fprintf(stderr, "milux-venc: export 0x%x: %s\n", off, strerror(errno));
		return -1;
	}
	EGLint attr[] = {
		EGL_WIDTH, 256 * g->k[c], EGL_HEIGHT, g->rows[c],
		EGL_LINUX_DRM_FOURCC_EXT, DRM_FORMAT_R8,
		EGL_DMA_BUF_PLANE0_FD_EXT, ex.fd,
		EGL_DMA_BUF_PLANE0_OFFSET_EXT, 0,
		EGL_DMA_BUF_PLANE0_PITCH_EXT, 256 * g->k[c],
		EGL_NONE,
	};
	po->img = create_image(g->dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attr);
	close(ex.fd);		/* the image holds the buffer */
	if (po->img == EGL_NO_IMAGE_KHR) {
		fprintf(stderr, "milux-venc: import of the engine's buffer failed: 0x%x\n", eglGetError());
		return -1;
	}
	glGenTextures(1, &po->tex);
	glBindTexture(GL_TEXTURE_2D, po->tex);
	image_target_tex(GL_TEXTURE_2D, po->img);
	glGenFramebuffers(1, &po->fbo);
	glBindFramebuffer(GL_FRAMEBUFFER, po->fbo);
	glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, po->tex, 0);
	if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
		fprintf(stderr, "milux-venc: engine buffer not renderable\n");
		return -1;
	}
	return 0;
}

struct gtile *gtile_new(int w, int h, int flip, int msenc_fd, int nslots,
			const uint32_t *y_off, const uint32_t *uv_off)
{
	struct gtile *g = calloc(1, sizeof(*g));

	if (!g || nslots > VENC_GPU_MAX_SLOTS)
		goto fail;
	g->w = w; g->h = h; g->flip = flip; g->nslots = nslots;

	g->drm = open_gpu_node();
	if (g->drm < 0) {
		fprintf(stderr, "milux-venc: no nouveau render node\n");
		goto fail;
	}
	g->gbm = gbm_create_device(g->drm);
	g->dpy = g->gbm ? eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, g->gbm, NULL) : EGL_NO_DISPLAY;
	if (g->dpy == EGL_NO_DISPLAY || !eglInitialize(g->dpy, NULL, NULL)) {
		fprintf(stderr, "milux-venc: EGL unavailable\n");
		goto fail;
	}
	eglBindAPI(EGL_OPENGL_ES_API);
	EGLint cattr[] = { EGL_CONTEXT_MAJOR_VERSION, 3, EGL_NONE };
	g->ctx = eglCreateContext(g->dpy, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, cattr);
	if (g->ctx == EGL_NO_CONTEXT ||
	    !eglMakeCurrent(g->dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, g->ctx)) {
		fprintf(stderr, "milux-venc: no GLES 3 context: 0x%x\n", eglGetError());
		goto fail;
	}
	create_image = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
	destroy_image = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
	image_target_tex = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)
		eglGetProcAddress("glEGLImageTargetTexture2DOES");
	if (!create_image || !destroy_image || !image_target_tex)
		goto fail;

	GLuint vs = shader(GL_VERTEX_SHADER, vs_src), fs = shader(GL_FRAGMENT_SHADER, fs_src);
	if (!vs || !fs)
		goto fail;
	g->prog = glCreateProgram();
	glAttachShader(g->prog, vs);
	glAttachShader(g->prog, fs);
	glLinkProgram(g->prog);
	glUseProgram(g->prog);
	glUniform1i(glGetUniformLocation(g->prog, "t0"), 0);
	glUniform1i(glGetUniformLocation(g->prog, "t1"), 1);
	g->u_plane = glGetUniformLocation(g->prog, "plane");
	g->u_tw = glGetUniformLocation(g->prog, "tw");
	g->u_k = glGetUniformLocation(g->prog, "k");
	g->u_ntiles = glGetUniformLocation(g->prog, "ntiles");
	g->u_size = glGetUniformLocation(g->prog, "size");
	g->u_flip = glGetUniformLocation(g->prog, "flip");

	for (int c = 0; c < 2; c++) {
		int hp = ((c ? h / 2 : h) + 15) & ~15;

		g->ntiles[c] = (w / 16) * (hp / 16);
		plane_shape(g->ntiles[c], &g->k[c], &g->rows[c]);
	}
	for (int s = 0; s < nslots; s++)
		if (render_target(g, &g->out[s][0], msenc_fd, y_off[s], 0) < 0 ||
		    render_target(g, &g->out[s][1], msenc_fd, uv_off[s], 1) < 0)
			goto fail;
	return g;
fail:
	free(g);		/* the process exits after a failure: no teardown of the rest */
	return NULL;
}

static EGLImageKHR import_r8(struct gtile *g, int fd, int w, int h, uint32_t off, uint32_t pitch)
{
	EGLint attr[] = {
		EGL_WIDTH, w, EGL_HEIGHT, h,
		EGL_LINUX_DRM_FOURCC_EXT, DRM_FORMAT_R8,
		EGL_DMA_BUF_PLANE0_FD_EXT, fd,
		EGL_DMA_BUF_PLANE0_OFFSET_EXT, (EGLint)off,
		EGL_DMA_BUF_PLANE0_PITCH_EXT, (EGLint)pitch,
		EGL_NONE,
	};

	return create_image(g->dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attr);
}

int gtile_import(struct gtile *g, unsigned int idx, int fd, uint32_t stride)
{
	struct gsrc *s;
	uint32_t uoff = stride * g->h, voff = uoff + stride / 2 * (g->h / 2);

	if (idx >= VENC_MAX_BUFS)
		return -1;
	s = &g->src[idx];
	if (s->valid) {
		for (int i = 0; i < 3; i++) {
			glDeleteTextures(1, &s->tex[i]);
			destroy_image(g->dpy, s->img[i]);
		}
		s->valid = 0;
	}
	s->img[0] = import_r8(g, fd, g->w, g->h, 0, stride);
	s->img[1] = import_r8(g, fd, g->w / 2, g->h / 2, uoff, stride / 2);
	s->img[2] = import_r8(g, fd, g->w / 2, g->h / 2, voff, stride / 2);
	for (int i = 0; i < 3; i++) {
		if (s->img[i] == EGL_NO_IMAGE_KHR) {
			fprintf(stderr, "milux-venc: import of camera buffer %u failed: 0x%x\n",
				idx, eglGetError());
			return -1;
		}
		glGenTextures(1, &s->tex[i]);
		glBindTexture(GL_TEXTURE_2D, s->tex[i]);
		image_target_tex(GL_TEXTURE_2D, s->img[i]);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
		glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
	}
	s->valid = 1;
	return 0;
}

static void draw_plane(struct gtile *g, struct gplane *po, int c)
{
	glBindFramebuffer(GL_FRAMEBUFFER, po->fbo);
	glViewport(0, 0, 256 * g->k[c], g->rows[c]);
	glUniform1i(g->u_plane, c);
	glUniform1i(g->u_tw, g->w / 16);
	glUniform1i(g->u_k, g->k[c]);
	glUniform1i(g->u_ntiles, g->ntiles[c]);
	glUniform2i(g->u_size, g->w, c ? g->h / 2 : g->h);
	glUniform1i(g->u_flip, g->flip);
	glDrawArrays(GL_TRIANGLES, 0, 3);
}

/* camera buffer idx -> slot; returns once the GPU has written it (the camera may reuse idx) */
int gtile_draw(struct gtile *g, unsigned int idx, int slot)
{
	struct gsrc *s = idx < VENC_MAX_BUFS ? &g->src[idx] : NULL;

	if (!s || !s->valid || slot < 0 || slot >= g->nslots)
		return -1;
	glActiveTexture(GL_TEXTURE0);
	glBindTexture(GL_TEXTURE_2D, s->tex[0]);
	draw_plane(g, &g->out[slot][0], 0);
	glBindTexture(GL_TEXTURE_2D, s->tex[1]);
	glActiveTexture(GL_TEXTURE1);
	glBindTexture(GL_TEXTURE_2D, s->tex[2]);
	draw_plane(g, &g->out[slot][1], 1);
	glFinish();
	return glGetError() == GL_NO_ERROR ? 0 : -1;
}
