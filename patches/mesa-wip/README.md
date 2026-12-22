# Parked Mesa patches

## 0017-nvc0-reject-wrapped-offsets-in-buffer-bounds-checks.patch (v2, index clamp)

Fixes the GPU fault (channel kill) when a shader indexes a buffer/atomic-counter array with a negative or huge
index: "offset + size > length" wraps in 32 bits (piglit arb_shader_atomic_counter_ops
atomic-counter-array-out-of-bounds-access faulted at 0x1_0024b000).

Parked because both versions (v1: second compare OR-ed into the predicate; v2: min(index, length)) make
piglit arb_compute_shader-local-id fail at local size 8x4x16 (counter 0 reads 0..78 of 392), while:
- Mesa r64 without it passes local-id every time;
- the byte-identical 8x4x16 binary passes standalone (shader_runner, bench/gpu/atomrace.c);
- bench/gpu/atomrace.c "seq" (local-id's size order, 4 counters, ES 3.1) passes all 2108 sizes;
- no code-segment eviction/resize happens during local-id; kernel L2 cache, big pages, compression make no difference.
Something order-dependent in local-id (8 counters, GL compat) interacts with any change to the atomic bounds
check. Find it before shipping this.

## 0019-nvc0-import-block-linear-dmabufs-from-other-devices.patch

Built as Mesa r68 (2026-12-13) for VDE video and never installed. It was numbered 0018 there; 0018 in the aport is now the tegra fence-hook fix. It does two things:
- lets planar YUV fourccs list the block-linear modifiers (it takes the kind from the R8 plane format);
- makes `resource_from_handle` take the kind and block height of a foreign dmabuf from its modifier.

Tested with `apps/video/nb12-egltest` and `LD_LIBRARY_PATH=<r68 libgallium>`. Block-linear R8 and YUV420 imports of
VDE frames now succeed. They are still not bit-exact: 8.6 % of the samples differ. GK20A's block-linear sampler reads
GOBs in the Tegra K1 sector order: x bit 4 and y bit 1 trade places inside each GOB. That happens even though the
imported buffer keeps a pitch kind in the GPU page tables. VDE writes the desktop 16Bx2 order (modifier s=1), which
the CPU detiler in `apps/vde-test` also uses. Mesa on GK20A only handles s=0, so it is right to refuse the VDE frames.
The fix for video was `apps/video/gstnb12glconvert.c`, which imports the planes as linear R8 and detiles them in a
shader.

The patch stays parked until something really produces s=0 (Tegra layout) dmabufs that nouveau has to sample, such
as host1x VIC or the display. Before shipping it, check its import path against such a buffer.
