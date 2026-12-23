/* SPDX-License-Identifier: GPL-3.0-or-later */
#ifndef VENC_GPU_H
#define VENC_GPU_H

#include <stdint.h>

#include "milux-venc-proto.h"

#define VENC_GPU_MAX_SLOTS 3

struct gtile;

/* bytes of one tiled plane in the GPU's output shape (page aligned) */
uint32_t gtile_plane_bytes(int w, int h, int chroma);
/* EGL on the GPU, the slots' work area ranges exported from msenc_fd as render targets */
struct gtile *gtile_new(int w, int h, int flip, int msenc_fd, int nslots,
			const uint32_t *y_off, const uint32_t *uv_off);
int gtile_import(struct gtile *g, unsigned int idx, int fd, uint32_t stride);
int gtile_draw(struct gtile *g, unsigned int idx, int slot);

#endif
