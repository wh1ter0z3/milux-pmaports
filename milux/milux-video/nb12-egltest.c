// SPDX-License-Identifier: MIT
/*
 * nb12-egltest: decode an H.264 clip with v4l2slh264dec (Tegra VDE, NB12 =
 * 3-plane YUV420 in NVIDIA block-linear layout), import every frame into
 * EGL as dmabufs with the block-linear modifier and check what the GPU
 * samples against a reference I420 file (ffmpeg -pix_fmt yuv420p output).
 *
 *   mode "planes": each plane as an R8 EGLImage (GL_TEXTURE_2D), texelFetch
 *                  into an RGBA8 FBO, read back, compare bit-exact.
 *   mode "yuv":    the whole frame as one DRM_FORMAT_YUV420 EGLImage
 *                  (GL_TEXTURE_EXTERNAL_OES, driver YUV->RGB), compare the
 *                  luma recomputed from RGB against the reference (tolerance).
 *
 * usage: nb12-egltest clip.h264 ref.yuv [planes|yuv] [/dev/dri/cardN|renderDN]
 * env:   NB12_MOD=hex  override the modifier passed to EGL
 */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <gst/gst.h>
#include <gst/app/gstappsink.h>
#include <gst/video/video.h>
#include <gst/allocators/gstdmabuf.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

struct gbm_device;
struct gbm_device *gbm_create_device(int fd);

#define FOURCC(a, b, c, d) ((a) | ((b) << 8) | ((c) << 16) | ((uint32_t)(d) << 24))
#define DRM_FORMAT_R8 FOURCC('R', '8', ' ', ' ')
#define DRM_FORMAT_YUV420 FOURCC('Y', 'U', '1', '2')

static PFNEGLCREATEIMAGEKHRPROC create_image;
static PFNEGLDESTROYIMAGEKHRPROC destroy_image;
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC image_target;
static EGLDisplay dpy;
static uint64_t modifier = 0x03000000000fe010ull;

static GstPadProbeReturn
alloc_probe (GstPad * pad, GstPadProbeInfo * info, gpointer data)
{
  GstQuery *q = GST_PAD_PROBE_INFO_QUERY (info);

  if (GST_QUERY_TYPE (q) == GST_QUERY_ALLOCATION) {
    GstBufferPool *pool = gst_buffer_pool_new ();

    gst_query_add_allocation_meta (q, GST_VIDEO_META_API_TYPE, NULL);
    gst_query_add_allocation_pool (q, pool, 4 << 20, 0, 0);
    gst_object_unref (pool);
  }
  return GST_PAD_PROBE_OK;
}

static GLuint
shader (const char *vs, const char *fs)
{
  GLuint p = glCreateProgram ();
  const char *src[2] = { vs, fs };
  GLenum type[2] = { GL_VERTEX_SHADER, GL_FRAGMENT_SHADER };

  for (int i = 0; i < 2; i++) {
    GLuint s = glCreateShader (type[i]);
    GLint ok;
    char log[1024];

    glShaderSource (s, 1, &src[i], NULL);
    glCompileShader (s);
    glGetShaderiv (s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
      glGetShaderInfoLog (s, sizeof log, NULL, log);
      fprintf (stderr, "shader: %s\n", log);
      exit (1);
    }
    glAttachShader (p, s);
  }
  glLinkProgram (p);
  return p;
}

static const char *vs_src =
    "#version 300 es\n"
    "out vec2 uv;\n"
    "void main() {\n"
    "  vec2 p = vec2(gl_VertexID & 1, gl_VertexID >> 1);\n"
    "  uv = p;\n"
    "  gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);\n" "}\n";

static const char *fs_plane =
    "#version 300 es\n"
    "precision highp float;\n"
    "uniform highp sampler2D t;\n"
    "out vec4 c;\n"
    "void main() { c = vec4(texelFetch(t, ivec2(gl_FragCoord.xy), 0).r, 0, 0, 1); }\n";

static const char *fs_ext =
    "#version 300 es\n"
    "#extension GL_OES_EGL_image_external_essl3 : require\n"
    "precision highp float;\n"
    "uniform samplerExternalOES t;\n"
    "in vec2 uv;\n"
    "out vec4 c;\n"
    "void main() { c = texture(t, uv); }\n";

static EGLImageKHR
import (int fd, uint32_t fourcc, int w, int h, int nplanes, const int *fds,
    const gsize * offs, const gint * strides)
{
  EGLint a[64];
  int n = 0;
  static const EGLint fdk[] = { EGL_DMA_BUF_PLANE0_FD_EXT,
    EGL_DMA_BUF_PLANE1_FD_EXT, EGL_DMA_BUF_PLANE2_FD_EXT
  };
  static const EGLint ofk[] = { EGL_DMA_BUF_PLANE0_OFFSET_EXT,
    EGL_DMA_BUF_PLANE1_OFFSET_EXT, EGL_DMA_BUF_PLANE2_OFFSET_EXT
  };
  static const EGLint pk[] = { EGL_DMA_BUF_PLANE0_PITCH_EXT,
    EGL_DMA_BUF_PLANE1_PITCH_EXT, EGL_DMA_BUF_PLANE2_PITCH_EXT
  };
  static const EGLint ml[] = { EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT,
    EGL_DMA_BUF_PLANE1_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE2_MODIFIER_LO_EXT
  };
  static const EGLint mh[] = { EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT,
    EGL_DMA_BUF_PLANE1_MODIFIER_HI_EXT, EGL_DMA_BUF_PLANE2_MODIFIER_HI_EXT
  };

  (void) fd;
  a[n++] = EGL_WIDTH;
  a[n++] = w;
  a[n++] = EGL_HEIGHT;
  a[n++] = h;
  a[n++] = EGL_LINUX_DRM_FOURCC_EXT;
  a[n++] = fourcc;
  for (int i = 0; i < nplanes; i++) {
    a[n++] = fdk[i];
    a[n++] = fds[i];
    a[n++] = ofk[i];
    a[n++] = offs[i];
    a[n++] = pk[i];
    a[n++] = strides[i];
    a[n++] = ml[i];
    a[n++] = (EGLint) (modifier & 0xffffffff);
    a[n++] = mh[i];
    a[n++] = (EGLint) (modifier >> 32);
  }
  a[n++] = EGL_NONE;
  return create_image (dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, a);
}

static void
list_modifiers (uint32_t fourcc, const char *name)
{
  PFNEGLQUERYDMABUFMODIFIERSEXTPROC q = (void *)
      eglGetProcAddress ("eglQueryDmaBufModifiersEXT");
  EGLuint64KHR mods[32];
  EGLBoolean ext[32];
  EGLint n = 0;

  if (!q || !q (dpy, fourcc, 32, mods, ext, &n)) {
    printf ("%s: query failed\n", name);
    return;
  }
  printf ("%s modifiers:", name);
  for (int i = 0; i < n; i++)
    printf (" %016llx%s", (unsigned long long) mods[i], ext[i] ? "(ext)" : "");
  printf ("\n");
}

int
main (int argc, char **argv)
{
  const char *dev = argc > 4 ? argv[4] : "/dev/dri/card0";
  int yuv = argc > 3 && !strcmp (argv[3], "yuv");
  GstElement *pipe, *sink;
  GstSample *s;
  GError *err = NULL;
  FILE *ref;
  int drm, n = 0, bad_frames = 0, imported = 0;
  long long bad_total = 0;
  double maxdiff_sum = 0;
  uint8_t *refbuf = NULL, *rb = NULL;
  GLuint prog, fbo, rbo, tex[3];
  int W = 0, H = 0;
  EGLContext ctx;
  EGLConfig cfg;
  EGLint ncfg;
  struct timespec t0, t1;
  double import_ms = 0;

  gst_init (&argc, &argv);
  if (argc < 3) {
    fprintf (stderr, "usage: %s clip.h264 ref.yuv [planes|yuv] [drmdev]\n",
        argv[0]);
    return 1;
  }
  if (getenv ("NB12_MOD"))
    modifier = strtoull (getenv ("NB12_MOD"), NULL, 16);
  ref = fopen (argv[2], "rb");

  drm = open (dev, O_RDWR | O_CLOEXEC);
  if (drm < 0) {
    perror (dev);
    return 1;
  }
  dpy = eglGetPlatformDisplay (EGL_PLATFORM_GBM_KHR, gbm_create_device (drm),
      NULL);
  if (!eglInitialize (dpy, NULL, NULL)) {
    fprintf (stderr, "eglInitialize failed\n");
    return 1;
  }
  eglBindAPI (EGL_OPENGL_ES_API);
  {
    EGLint ca[] = { EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_NONE };
    EGLint cx[] = { EGL_CONTEXT_MAJOR_VERSION, 3, EGL_NONE };
    eglChooseConfig (dpy, ca, &cfg, 1, &ncfg);
    ctx = eglCreateContext (dpy, cfg, EGL_NO_CONTEXT, cx);
    eglMakeCurrent (dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx);
  }
  printf ("GL_RENDERER: %s\n", glGetString (GL_RENDERER));
  create_image = (void *) eglGetProcAddress ("eglCreateImageKHR");
  destroy_image = (void *) eglGetProcAddress ("eglDestroyImageKHR");
  image_target = (void *) eglGetProcAddress ("glEGLImageTargetTexture2DOES");
  list_modifiers (DRM_FORMAT_YUV420, "YU12");
  list_modifiers (DRM_FORMAT_R8, "R8");

  prog = shader (vs_src, yuv ? fs_ext : fs_plane);
  glUseProgram (prog);
  glGenTextures (3, tex);
  glGenFramebuffers (1, &fbo);
  glGenRenderbuffers (1, &rbo);

  pipe = gst_parse_launch (g_strdup_printf ("filesrc location=\"%s\" ! "
          "h264parse ! v4l2slh264dec ! "
          "video/x-raw(memory:DMABuf),format=DMA_DRM ! "
          "appsink name=sink sync=false max-buffers=2", argv[1]), &err);
  if (!pipe) {
    fprintf (stderr, "parse: %s\n", err->message);
    return 1;
  }
  sink = gst_bin_get_by_name (GST_BIN (pipe), "sink");
  gst_pad_add_probe (gst_element_get_static_pad (sink, "sink"),
      GST_PAD_PROBE_TYPE_QUERY_DOWNSTREAM, alloc_probe, NULL, NULL);
  gst_element_set_state (pipe, GST_STATE_PLAYING);

  while ((s = gst_app_sink_pull_sample (GST_APP_SINK (sink)))) {
    GstBuffer *b = gst_sample_get_buffer (s);
    GstVideoMeta *m = gst_buffer_get_video_meta (b);
    int fds[3];
    gsize offs[3];
    int pw[3], ph[3];
    long bad = 0;

    if (!m) {
      fprintf (stderr, "no video meta\n");
      return 1;
    }
    if (n == 0) {
      gchar *cs = gst_caps_to_string (gst_sample_get_caps (s));
      W = m->width;
      H = m->height;
      fprintf (stderr, "caps: %s\n%u memories, %ux%u, planes %u, "
          "strides %d/%d/%d offsets %zu/%zu/%zu\n", cs,
          gst_buffer_n_memory (b), W, H, m->n_planes, m->stride[0],
          m->stride[1], m->stride[2], m->offset[0], m->offset[1],
          m->offset[2]);
      g_free (cs);
      refbuf = malloc ((size_t) W * H * 3 / 2);
      rb = malloc ((size_t) W * H * 4);
      glBindRenderbuffer (GL_RENDERBUFFER, rbo);
      glRenderbufferStorage (GL_RENDERBUFFER, GL_RGBA8, W, H);
      glBindFramebuffer (GL_FRAMEBUFFER, fbo);
      glFramebufferRenderbuffer (GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0,
          GL_RENDERBUFFER, rbo);
    }
    pw[0] = W;
    ph[0] = H;
    pw[1] = pw[2] = (W + 1) / 2;
    ph[1] = ph[2] = (H + 1) / 2;
    for (guint i = 0; i < m->n_planes; i++) {
      guint idx, len;
      gsize skip;

      if (!gst_buffer_find_memory (b, m->offset[i], 1, &idx, &len, &skip)) {
        fprintf (stderr, "plane %u: no memory\n", i);
        return 1;
      }
      fds[i] = gst_dmabuf_memory_get_fd (gst_buffer_peek_memory (b, idx));
      offs[i] = skip + gst_buffer_peek_memory (b, idx)->offset;
    }
    if (ref && fread (refbuf, 1, (size_t) W * H * 3 / 2, ref) !=
        (size_t) W * H * 3 / 2) {
      fclose (ref);
      ref = NULL;
    }

    clock_gettime (CLOCK_MONOTONIC, &t0);
    if (!yuv) {
      size_t refoff = 0;

      for (int i = 0; i < 3; i++) {
        EGLImageKHR img = import (drm, DRM_FORMAT_R8, pw[i], ph[i], 1,
            &fds[i], &offs[i], &m->stride[i]);

        if (img == EGL_NO_IMAGE_KHR) {
          fprintf (stderr, "frame %d plane %d: import failed 0x%x\n", n, i,
              eglGetError ());
          return 1;
        }
        imported++;
        glBindTexture (GL_TEXTURE_2D, tex[i]);
        image_target (GL_TEXTURE_2D, img);
        /* single level: the default mipmap filter would make it incomplete */
        glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri (GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glViewport (0, 0, pw[i], ph[i]);
        glDrawArrays (GL_TRIANGLE_STRIP, 0, 4);
        glReadPixels (0, 0, pw[i], ph[i], GL_RGBA, GL_UNSIGNED_BYTE, rb);
        destroy_image (dpy, img);
        if (n == 0 && getenv ("NB12_DUMP")) {
          /* plane i of the first frame as the GPU sampled it (R channel) */
          FILE *f = fopen (getenv ("NB12_DUMP"), i ? "ab" : "wb");

          for (size_t k = 0; f && k < (size_t) pw[i] * ph[i]; k++)
            fputc (rb[k * 4], f);
          if (f)
            fclose (f);
        }
        if (ref) {
          for (int y = 0; y < ph[i]; y++)
            for (int x = 0; x < pw[i]; x++)
              if (rb[((size_t) y * pw[i] + x) * 4] !=
                  refbuf[refoff + (size_t) y * pw[i] + x]) {
                if (!bad && n < 3)
                  fprintf (stderr, "frame %d plane %d first diff at %d,%d: "
                      "got %u want %u\n", n, i, x, y,
                      rb[((size_t) y * pw[i] + x) * 4],
                      refbuf[refoff + (size_t) y * pw[i] + x]);
                bad++;
              }
        }
        refoff += (size_t) pw[i] * ph[i];
      }
    } else {
      EGLImageKHR img = import (drm, DRM_FORMAT_YUV420, W, H, 3, fds, offs,
          m->stride);
      double md = 0;

      if (img == EGL_NO_IMAGE_KHR) {
        fprintf (stderr, "frame %d: YUV420 import failed 0x%x\n", n,
            eglGetError ());
        return 1;
      }
      imported++;
      glBindTexture (GL_TEXTURE_EXTERNAL_OES, tex[0]);
      image_target (GL_TEXTURE_EXTERNAL_OES, img);
      glTexParameteri (GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER,
          GL_NEAREST);
      glTexParameteri (GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER,
          GL_NEAREST);
      glViewport (0, 0, W, H);
      glDrawArrays (GL_TRIANGLE_STRIP, 0, 4);
      glReadPixels (0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, rb);
      destroy_image (dpy, img);
      if (ref) {
        /* recompute limited-range BT.601 luma from RGB; texture() with
         * uv in [0,1] and an FBO of the same size samples texel centres */
        for (int y = 0; y < H; y++)
          for (int x = 0; x < W; x++) {
            const uint8_t *p = rb + ((size_t) y * W + x) * 4;
            double yy = 16 + (65.481 * p[0] + 128.553 * p[1] +
                24.966 * p[2]) / 255.0;
            double d = yy - refbuf[(size_t) y * W + x];

            if (d < 0)
              d = -d;
            if (d > md)
              md = d;
            if (d > 6)
              bad++;
          }
        maxdiff_sum += md;
        if (bad && n < 3)
          fprintf (stderr, "frame %d: %ld luma samples off by > 6 (max %.1f)\n",
              n, bad, md);
      }
    }
    clock_gettime (CLOCK_MONOTONIC, &t1);
    import_ms += (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
    if (bad)
      bad_frames++;
    bad_total += bad;
    gst_sample_unref (s);
    n++;
  }
  printf ("%d frames, %d imports, %d frames with differences (%lld samples)%s,"
      " %.2f ms/frame import+draw+readback\n", n, imported, bad_frames,
      bad_total, ref ? "" : " [ref ran out]", n ? import_ms / n : 0);
  if (yuv && n)
    printf ("mean max |dY| per frame %.2f\n", maxdiff_sum / n);
  gst_element_set_state (pipe, GST_STATE_NULL);
  return bad_frames ? 2 : 0;
}
