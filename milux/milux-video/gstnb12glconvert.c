// SPDX-License-Identifier: LGPL-2.1-or-later
/*
 * nb12glconvert: Tegra VDE NB12 dmabufs -> RGBA GL textures, zero copy.
 *
 * The Tegra124 video decoder (tegra-vde, v4l2slh264dec) writes YUV420 in three
 * planes, NVIDIA block-linear (16Bx2 GOBs of 64 bytes x 8 lines, blocks one
 * GOB high) in the desktop/Xavier sector order (DRM modifier sector layout
 * s=1). GK20A's own block-linear sampler uses the older Tegra sector order
 * (bit 4 of x and bit 1 of y trade places inside every GOB), so the frames
 * cannot be imported as block-linear textures. This element imports each
 * plane as a pitch-linear R8 texture of the raw bytes (no copy) and computes
 * the GOB addresses in the fragment shader, together with YUV -> RGB.
 *
 *   ... ! v4l2slh264dec ! nb12glconvert ! glimagesink
 */
#ifdef HAVE_CONFIG_H
#include "config.h"
#endif
#ifndef PACKAGE
#define PACKAGE "milux-video"
#endif
#ifndef VERSION
#define VERSION "1.0"
#endif

#include <gst/gst.h>
#include <gst/video/video.h>
#include <gst/allocators/gstdmabuf.h>
#include <gst/gl/gl.h>
#include <gst/gl/gstglfuncs.h>
#include <gst/gl/egl/gstegl.h>
#include <gst/gl/egl/gsteglimage.h>

GST_DEBUG_CATEGORY_STATIC (nb12_debug);
#define GST_CAT_DEFAULT nb12_debug

/* DRM_FORMAT_MOD_NVIDIA_BLOCK_LINEAR_2D(0, s, 0, 0xfe, 0): what the patched
 * v4l2codecs announces (s=1 is right; s=0 was its first guess) */
#define NB12_DRM_FORMATS "{ (string)YU12:0x03000000004fe010, " \
    "(string)YU12:0x03000000000fe010 }"

#define GST_TYPE_NB12_GL_CONVERT (gst_nb12_gl_convert_get_type ())
G_DECLARE_FINAL_TYPE (GstNb12GLConvert, gst_nb12_gl_convert, GST,
    NB12_GL_CONVERT, GstGLBaseFilter);

struct _GstNb12GLConvert
{
  GstGLBaseFilter parent;

  GstVideoInfoDmaDrm in_drm;
  GstVideoInfo out_info;

  GstGLShader *shader;
  GstGLShader *cshader;		/* chroma detile pass */
  GstGLFramebuffer *fbo;
  GLuint vao;
  GLuint ctex, cfbo;		/* detiled chroma, RG8, half size */
  gint cw, ch;

  /* per frame, used on the GL thread */
  GstBuffer *inbuf;
  GstGLMemory *outmem;
  GLuint tex[3];
  gint pitch[3];
  gboolean ok;
};

G_DEFINE_TYPE (GstNb12GLConvert, gst_nb12_gl_convert, GST_TYPE_GL_BASE_FILTER);

static GstStaticPadTemplate sink_template = GST_STATIC_PAD_TEMPLATE ("sink",
    GST_PAD_SINK, GST_PAD_ALWAYS,
    GST_STATIC_CAPS ("video/x-raw(memory:DMABuf), format=(string)DMA_DRM, "
        "drm-format=(string)" NB12_DRM_FORMATS ", "
        "width=(int)[1, 8192], height=(int)[1, 8192]"));

static GstStaticPadTemplate src_template = GST_STATIC_PAD_TEMPLATE ("src",
    GST_PAD_SRC, GST_PAD_ALWAYS,
    GST_STATIC_CAPS ("video/x-raw(memory:GLMemory), format=(string)RGBA, "
        "texture-target=(string)2D, "
        "width=(int)[1, 8192], height=(int)[1, 8192]"));

static const gchar *vertex_src =
    "out vec2 v_pos;\n"
    "uniform vec2 size;\n"
    "void main () {\n"
    "  vec2 p = vec2 (float (gl_VertexID & 1), float (gl_VertexID >> 1));\n"
    "  v_pos = p * size;\n"
    "  gl_Position = vec4 (p * 2.0 - 1.0, 0.0, 1.0);\n"
    "}\n";

/* byte (x, y) of a plane: desktop 16Bx2 GOB, block height 1 GOB, read from
 * the raw bytes as a pitch-wide R8 texture */
#define BL_SRC \
    "precision highp float;\n" \
    "precision highp int;\n" \
    "in vec2 v_pos;\n" \
    "float bl (highp sampler2D t, int pitch, ivec2 p) {\n" \
    "  int a = (p.x >> 6) * 512 + ((p.x >> 5) & 1) * 256 +\n" \
    "      ((p.y >> 1) & 3) * 64 + ((p.x >> 4) & 1) * 32 +\n" \
    "      (p.y & 1) * 16 + (p.x & 15);\n" \
    "  return texelFetch (t, ivec2 (a % pitch, (p.y & ~7) + a / pitch), 0).r;\n" \
    "}\n"

/* pass 1, at chroma resolution: detile Cb and Cr into one linear RG8
 * texture, so that pass 2 gets the 4:2:0 interpolation from the texture
 * unit (one filtered fetch instead of eight GOB lookups per pixel) */
static const gchar *chroma_src = BL_SRC
    "out vec4 frag;\n"
    "uniform highp sampler2D tu, tv;\n"
    "uniform int pc;\n"
    "void main () {\n"
    "  ivec2 p = ivec2 (v_pos);\n"
    "  frag = vec4 (bl (tu, pc, p), bl (tv, pc, p), 0.0, 1.0);\n"
    "}\n";

/* pass 2: luma from the GOBs, chroma filtered, YUV -> RGB */
static const gchar *fragment_src = BL_SRC
    "out vec4 frag;\n"
    "uniform highp sampler2D ty, tc;\n"
    "uniform int py;\n"
    "uniform vec2 csize;\n"
    "uniform mat3 m;\n"
    "uniform vec3 off;\n"
    "void main () {\n"
    "  ivec2 p = ivec2 (v_pos);\n"
    "  float y = bl (ty, py, p);\n"
    /* 4:2:0, chroma co-sited left, centred vertically (H.264 default) */
    "  vec2 c = vec2 (float (p.x) * 0.5, float (p.y) * 0.5 - 0.25);\n"
    "  vec2 uv = texture (tc, (c + 0.5) / csize).rg;\n"
    "  vec3 rgb = m * (vec3 (y, uv) - off);\n"
    "  frag = vec4 (clamp (rgb, 0.0, 1.0), 1.0);\n"
    "}\n";

static GstCaps *
gst_nb12_gl_convert_transform_caps (GstBaseTransform * bt,
    GstPadDirection direction, GstCaps * caps, GstCaps * filter)
{
  GstCaps *ret = gst_caps_new_empty ();
  GstCaps *tmpl;

  for (guint i = 0; i < gst_caps_get_size (caps); i++) {
    GstStructure *s = gst_structure_copy (gst_caps_get_structure (caps, i));

    gst_structure_remove_fields (s, "format", "drm-format", "texture-target",
        "colorimetry", "chroma-site", NULL);
    /* any features: the template intersection below sets them */
    ret = gst_caps_merge_structure_full (ret, s, gst_caps_features_new_any ());
  }
  tmpl = gst_pad_get_pad_template_caps (direction == GST_PAD_SINK ?
      GST_BASE_TRANSFORM_SRC_PAD (bt) : GST_BASE_TRANSFORM_SINK_PAD (bt));
  {
    GstCaps *t = gst_caps_intersect_full (tmpl, ret, GST_CAPS_INTERSECT_FIRST);

    /* the intersection keeps the template's features */
    gst_caps_unref (ret);
    ret = t;
  }
  gst_caps_unref (tmpl);
  if (filter) {
    GstCaps *t = gst_caps_intersect_full (filter, ret,
        GST_CAPS_INTERSECT_FIRST);

    gst_caps_unref (ret);
    ret = t;
  }
  GST_DEBUG_OBJECT (bt, "%s %" GST_PTR_FORMAT " -> %" GST_PTR_FORMAT,
      direction == GST_PAD_SINK ? "sink" : "src", caps, ret);
  return ret;
}

static gboolean
gst_nb12_gl_convert_set_caps (GstBaseTransform * bt, GstCaps * incaps,
    GstCaps * outcaps)
{
  GstNb12GLConvert *self = GST_NB12_GL_CONVERT (bt);

  if (!gst_video_info_dma_drm_from_caps (&self->in_drm, incaps) ||
      !gst_video_info_from_caps (&self->out_info, outcaps))
    return FALSE;
  return GST_BASE_TRANSFORM_CLASS (gst_nb12_gl_convert_parent_class)->set_caps
      (bt, incaps, outcaps);
}

static gboolean
gst_nb12_gl_convert_propose_allocation (GstBaseTransform * bt,
    GstQuery * decide_query, GstQuery * query)
{
  GstBufferPool *pool;

  /* the decoder needs GstVideoMeta for its padded planes; a plain pool keeps
   * it from building a GstVideoBufferPool for DMA_DRM caps it can't parse */
  gst_query_add_allocation_meta (query, GST_VIDEO_META_API_TYPE, NULL);
  pool = gst_buffer_pool_new ();
  gst_query_add_allocation_pool (query, pool, 4 << 20, 0, 0);
  gst_object_unref (pool);
  return TRUE;
}

static gboolean
gst_nb12_gl_convert_decide_allocation (GstBaseTransform * bt, GstQuery * query)
{
  GstGLBaseFilter *base = GST_GL_BASE_FILTER (bt);
  GstBufferPool *pool = NULL;
  GstStructure *config;
  GstCaps *caps;
  guint size, min, max;
  gboolean update;
  GstVideoInfo info;

  if (!GST_BASE_TRANSFORM_CLASS (gst_nb12_gl_convert_parent_class)
      ->decide_allocation (bt, query))
    return FALSE;

  gst_query_parse_allocation (query, &caps, NULL);
  if (!caps || !gst_video_info_from_caps (&info, caps))
    return FALSE;
  if (gst_query_get_n_allocation_pools (query) > 0) {
    gst_query_parse_nth_allocation_pool (query, 0, &pool, &size, &min, &max);
    update = TRUE;
  } else {
    size = info.size;
    min = max = 0;
    update = FALSE;
  }
  if (!pool || !GST_IS_GL_BUFFER_POOL (pool)) {
    if (pool)
      gst_object_unref (pool);
    pool = gst_gl_buffer_pool_new (base->context);
  }
  config = gst_buffer_pool_get_config (pool);
  gst_buffer_pool_config_set_params (config, caps, size, min, max);
  gst_buffer_pool_config_add_option (config, GST_BUFFER_POOL_OPTION_VIDEO_META);
  if (gst_query_find_allocation_meta (query, GST_GL_SYNC_META_API_TYPE, NULL))
    gst_buffer_pool_config_add_option (config,
        GST_BUFFER_POOL_OPTION_GL_SYNC_META);
  gst_buffer_pool_set_config (pool, config);
  if (update)
    gst_query_set_nth_allocation_pool (query, 0, pool, size, min, max);
  else
    gst_query_add_allocation_pool (query, pool, size, min, max);
  gst_object_unref (pool);
  return TRUE;
}

static gboolean
gst_nb12_gl_convert_gl_start (GstGLBaseFilter * base)
{
  GstNb12GLConvert *self = GST_NB12_GL_CONVERT (base);
  GstGLContext *ctx = base->context;
  const GstGLFuncs *gl = ctx->gl_vtable;
  gboolean es = gst_gl_context_get_gl_api (ctx) & GST_GL_API_GLES2;
  GstGLSLVersion ver = es ? GST_GLSL_VERSION_300 : GST_GLSL_VERSION_330;
  GstGLSLProfile prof = es ? GST_GLSL_PROFILE_ES : GST_GLSL_PROFILE_CORE;
  GError *err = NULL;

  if (es && !gst_gl_context_check_gl_version (ctx, GST_GL_API_GLES2, 3, 0)) {
    GST_ERROR_OBJECT (self, "needs OpenGL ES 3.0 or OpenGL 3.3");
    return FALSE;
  }
  /* the stage does not add the #version line itself */
  gchar *vs = g_strdup_printf ("#version %s\n%s", es ? "300 es" : "330 core",
      vertex_src);
  gchar *fs = g_strdup_printf ("#version %s\n%s", es ? "300 es" : "330 core",
      fragment_src);
  gchar *vs2 = g_strdup (vs);
  gchar *cs = g_strdup_printf ("#version %s\n%s", es ? "300 es" : "330 core",
      chroma_src);

  self->shader = gst_gl_shader_new_link_with_stages (ctx, &err,
      gst_glsl_stage_new_with_string (ctx, GL_VERTEX_SHADER, ver, prof, vs),
      gst_glsl_stage_new_with_string (ctx, GL_FRAGMENT_SHADER, ver, prof, fs),
      NULL);
  g_free (vs);
  g_free (fs);
  if (self->shader)
    self->cshader = gst_gl_shader_new_link_with_stages (ctx, &err,
        gst_glsl_stage_new_with_string (ctx, GL_VERTEX_SHADER, ver, prof, vs2),
        gst_glsl_stage_new_with_string (ctx, GL_FRAGMENT_SHADER, ver, prof, cs),
        NULL);
  g_free (vs2);
  g_free (cs);
  if (!self->shader || !self->cshader) {
    GST_ERROR_OBJECT (self, "shader: %s", err ? err->message : "?");
    g_clear_error (&err);
    return FALSE;
  }
  if (gl->GenVertexArrays)
    gl->GenVertexArrays (1, &self->vao);
  self->fbo = gst_gl_framebuffer_new (ctx);
  return GST_GL_BASE_FILTER_CLASS (gst_nb12_gl_convert_parent_class)->gl_start
      (base);
}

static void
gst_nb12_gl_convert_gl_stop (GstGLBaseFilter * base)
{
  GstNb12GLConvert *self = GST_NB12_GL_CONVERT (base);
  const GstGLFuncs *gl = base->context->gl_vtable;

  gst_clear_object (&self->shader);
  gst_clear_object (&self->cshader);
  gst_clear_object (&self->fbo);
  if (self->cfbo)
    gl->DeleteFramebuffers (1, &self->cfbo);
  if (self->ctex)
    gl->DeleteTextures (1, &self->ctex);
  self->cfbo = self->ctex = 0;
  self->cw = self->ch = 0;
  if (self->vao)
    gl->DeleteVertexArrays (1, &self->vao);
  self->vao = 0;
  GST_GL_BASE_FILTER_CLASS (gst_nb12_gl_convert_parent_class)->gl_stop (base);
}

static gboolean
draw (gpointer data)
{
  GstNb12GLConvert *self = data;
  GstGLContext *ctx = GST_GL_BASE_FILTER (self)->context;
  const GstGLFuncs *gl = ctx->gl_vtable;
  const gint w = GST_VIDEO_INFO_WIDTH (&self->out_info);
  const gint h = GST_VIDEO_INFO_HEIGHT (&self->out_info);
  /* limited range BT.709 for HD, BT.601 below (no colorimetry in the caps) */
  static const gfloat m709[9] = {
    1.164f, 1.164f, 1.164f, 0.0f, -0.213f, 2.112f, 1.793f, -0.533f, 0.0f
  };
  static const gfloat m601[9] = {
    1.164f, 1.164f, 1.164f, 0.0f, -0.392f, 2.017f, 1.596f, -0.813f, 0.0f
  };

  const gint cw = (w + 1) / 2, ch = (h + 1) / 2;
  GLint fb, vp[4];

  /* pass 1: chroma planes -> linear RG8 at chroma resolution */
  if (self->cw != cw || self->ch != ch) {
    if (!self->ctex)
      gl->GenTextures (1, &self->ctex);
    gl->BindTexture (GL_TEXTURE_2D, self->ctex);
    gl->TexImage2D (GL_TEXTURE_2D, 0, GL_RG8, cw, ch, 0, GL_RG,
        GL_UNSIGNED_BYTE, NULL);
    gl->TexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    gl->TexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    gl->TexParameteri (GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    gl->TexParameteri (GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    if (!self->cfbo)
      gl->GenFramebuffers (1, &self->cfbo);
    gl->GetIntegerv (GL_FRAMEBUFFER_BINDING, &fb);
    gl->BindFramebuffer (GL_FRAMEBUFFER, self->cfbo);
    gl->FramebufferTexture2D (GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
        GL_TEXTURE_2D, self->ctex, 0);
    gl->BindFramebuffer (GL_FRAMEBUFFER, fb);
    self->cw = cw;
    self->ch = ch;
  }
  gl->GetIntegerv (GL_FRAMEBUFFER_BINDING, &fb);
  gl->GetIntegerv (GL_VIEWPORT, vp);
  gl->BindFramebuffer (GL_FRAMEBUFFER, self->cfbo);
  gl->Viewport (0, 0, cw, ch);
  gst_gl_shader_use (self->cshader);
  gl->ActiveTexture (GL_TEXTURE1);
  gl->BindTexture (GL_TEXTURE_2D, self->tex[1]);
  gl->ActiveTexture (GL_TEXTURE2);
  gl->BindTexture (GL_TEXTURE_2D, self->tex[2]);
  gst_gl_shader_set_uniform_1i (self->cshader, "tu", 1);
  gst_gl_shader_set_uniform_1i (self->cshader, "tv", 2);
  gst_gl_shader_set_uniform_1i (self->cshader, "pc", self->pitch[1]);
  gst_gl_shader_set_uniform_2f (self->cshader, "size", cw, ch);
  if (self->vao)
    gl->BindVertexArray (self->vao);
  gl->DrawArrays (GL_TRIANGLE_STRIP, 0, 4);
  gl->BindFramebuffer (GL_FRAMEBUFFER, fb);
  gl->Viewport (vp[0], vp[1], vp[2], vp[3]);

  /* pass 2: luma + filtered chroma -> RGBA */
  gst_gl_shader_use (self->shader);
  gl->ActiveTexture (GL_TEXTURE0);
  gl->BindTexture (GL_TEXTURE_2D, self->tex[0]);
  gl->ActiveTexture (GL_TEXTURE1);
  gl->BindTexture (GL_TEXTURE_2D, self->ctex);
  gst_gl_shader_set_uniform_1i (self->shader, "ty", 0);
  gst_gl_shader_set_uniform_1i (self->shader, "tc", 1);
  gst_gl_shader_set_uniform_1i (self->shader, "py", self->pitch[0]);
  gst_gl_shader_set_uniform_2f (self->shader, "csize", cw, ch);
  gst_gl_shader_set_uniform_2f (self->shader, "size", w, h);
  gst_gl_shader_set_uniform_matrix_3fv (self->shader, "m", 1, FALSE,
      h >= 720 ? m709 : m601);
  gst_gl_shader_set_uniform_3f (self->shader, "off", 16.0f / 255.0f,
      128.0f / 255.0f, 128.0f / 255.0f);
  if (self->vao)
    gl->BindVertexArray (self->vao);
  gl->DrawArrays (GL_TRIANGLE_STRIP, 0, 4);
  if (self->vao)
    gl->BindVertexArray (0);
  gl->ActiveTexture (GL_TEXTURE0);
  return TRUE;
}

static void
convert_gl (GstGLContext * ctx, GstNb12GLConvert * self)
{
  const GstGLFuncs *gl = ctx->gl_vtable;
  GstVideoMeta *meta = gst_buffer_get_video_meta (self->inbuf);
  GstEGLImage *img[3] = { NULL, NULL, NULL };
  const gint h = GST_VIDEO_INFO_HEIGHT (&self->out_info);

  self->ok = FALSE;
  if (!meta || meta->n_planes != 3) {
    GST_ERROR_OBJECT (self, "need a GstVideoMeta with 3 planes");
    return;
  }
  gl->GenTextures (3, self->tex);
  for (int i = 0; i < 3; i++) {
    guint idx, len;
    gsize skip, msize, moff;
    GstMemory *mem;
    GstVideoInfo gray;
    gint rows, need = GST_ROUND_UP_8 (i ? (h + 1) / 2 : h);

    if (!gst_buffer_find_memory (self->inbuf, meta->offset[i], 1, &idx, &len,
            &skip) || !gst_is_dmabuf_memory (mem =
            gst_buffer_peek_memory (self->inbuf, idx))) {
      GST_ERROR_OBJECT (self, "plane %d is not in a dmabuf", i);
      goto out;
    }
    msize = gst_memory_get_sizes (mem, &moff, NULL);
    self->pitch[i] = meta->stride[i];
    rows = (msize - skip) / meta->stride[i];
    if (meta->stride[i] % 64 || rows < need) {
      GST_ERROR_OBJECT (self, "plane %d: pitch %d, %d rows (%d needed)", i,
          meta->stride[i], rows, need);
      goto out;
    }
    /* the raw bytes, pitch wide: one GOB row = 8 texture rows */
    gst_video_info_set_format (&gray, GST_VIDEO_FORMAT_GRAY8, meta->stride[i],
        need);
    img[i] = gst_egl_image_from_dmabuf (ctx, gst_dmabuf_memory_get_fd (mem),
        &gray, 0, moff + skip);
    if (!img[i]) {
      GST_ERROR_OBJECT (self, "plane %d: EGL import failed", i);
      goto out;
    }
    gl->BindTexture (GL_TEXTURE_2D, self->tex[i]);
    gl->EGLImageTargetTexture2D (GL_TEXTURE_2D, gst_egl_image_get_image (img[i]));
    gl->TexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    gl->TexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
  }
  gl->BindTexture (GL_TEXTURE_2D, 0);

  if (!gst_gl_framebuffer_draw_to_texture (self->fbo, self->outmem, draw, self))
    goto out;
  /*
   * No glFinish: the output buffer keeps the decoder buffer alive (parent
   * buffer meta) until the sink has drawn it, and its GstGLSyncMeta orders
   * the GPU work, so decoding, this pass and the display overlap.
   */
  gl->Flush ();
  self->ok = TRUE;
out:
  gl->DeleteTextures (3, self->tex);
  for (int i = 0; i < 3; i++)
    if (img[i])
      gst_egl_image_unref (img[i]);
}

static GstFlowReturn
gst_nb12_gl_convert_transform (GstBaseTransform * bt, GstBuffer * inbuf,
    GstBuffer * outbuf)
{
  GstNb12GLConvert *self = GST_NB12_GL_CONVERT (bt);
  GstGLContext *ctx = GST_GL_BASE_FILTER (bt)->context;
  GstMemory *out = gst_buffer_peek_memory (outbuf, 0);
  GstGLSyncMeta *sync;
  GstMapInfo map;

  if (!ctx || !gst_is_gl_memory (out))
    return GST_FLOW_NOT_NEGOTIATED;
  /* a GL write map marks the texture as the newest copy (for gldownload) */
  if (!gst_memory_map (out, &map, GST_MAP_WRITE | GST_MAP_GL))
    return GST_FLOW_ERROR;
  self->inbuf = inbuf;
  self->outmem = (GstGLMemory *) out;
  gst_gl_context_thread_add (ctx, (GstGLContextThreadFunc) convert_gl, self);
  gst_memory_unmap (out, &map);
  self->inbuf = NULL;
  self->outmem = NULL;
  if (!self->ok)
    return GST_FLOW_ERROR;
  gst_buffer_add_parent_buffer_meta (outbuf, inbuf);
  sync = gst_buffer_get_gl_sync_meta (outbuf);
  if (sync)
    gst_gl_sync_meta_set_sync_point (sync, ctx);
  return GST_FLOW_OK;
}

static void
gst_nb12_gl_convert_class_init (GstNb12GLConvertClass * klass)
{
  GstElementClass *ec = GST_ELEMENT_CLASS (klass);
  GstBaseTransformClass *bt = GST_BASE_TRANSFORM_CLASS (klass);
  GstGLBaseFilterClass *gb = GST_GL_BASE_FILTER_CLASS (klass);

  gst_element_class_add_static_pad_template (ec, &sink_template);
  gst_element_class_add_static_pad_template (ec, &src_template);
  gst_element_class_set_static_metadata (ec, "Tegra NB12 to GL converter",
      "Filter/Converter/Video/Hardware",
      "Samples Tegra VDE block-linear YUV420 dmabufs in place into RGBA "
      "GL textures", "psigod <@psigod:tchncs.de>");

  bt->transform_caps = gst_nb12_gl_convert_transform_caps;
  bt->set_caps = gst_nb12_gl_convert_set_caps;
  bt->propose_allocation = gst_nb12_gl_convert_propose_allocation;
  bt->decide_allocation = gst_nb12_gl_convert_decide_allocation;
  bt->transform = gst_nb12_gl_convert_transform;
  bt->passthrough_on_same_caps = FALSE;

  gb->supported_gl_api = GST_GL_API_GLES2 | GST_GL_API_OPENGL3;
  gb->gl_start = gst_nb12_gl_convert_gl_start;
  gb->gl_stop = gst_nb12_gl_convert_gl_stop;
}

static void
gst_nb12_gl_convert_init (GstNb12GLConvert * self)
{
}

static gboolean
plugin_init (GstPlugin * plugin)
{
  GST_DEBUG_CATEGORY_INIT (nb12_debug, "nb12glconvert", 0,
      "Tegra NB12 to GL converter");
  return gst_element_register (plugin, "nb12glconvert", GST_RANK_NONE,
      GST_TYPE_NB12_GL_CONVERT);
}

GST_PLUGIN_DEFINE (GST_VERSION_MAJOR, GST_VERSION_MINOR, nb12gl,
    "Tegra VDE NB12 frames for GL sinks", plugin_init, VERSION, "LGPL",
    "MiLux", "https://github.com/")
