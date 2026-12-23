// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * miluxh264enc: GStreamer H.264 encoder on the Tegra124 MSENC engine
 * (plugin "milux-venc", same encoder core as the milux-venc CLI).
 *
 * I420/NV12 in, H.264 High profile Annex B (byte-stream, au) out, IDR + P
 * frames only (no reordering: DTS = PTS). The CPU tiles frame N into one
 * input slot while the engine encodes frame N-1 from the other on a worker
 * thread, so the element has one frame of latency.
 *
 * /dev/tegra-msenc has one opener at a time: if it is busy (the camera is
 * recording) the NULL->READY state change fails with a resource error.
 * The element is only registered where the device node is accessible, so
 * autopluggers on other machines never see it.
 */
#ifdef HAVE_CONFIG_H
#include "config.h"
#endif
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <string.h>
#include <unistd.h>

#include <gst/gst.h>
#include <gst/video/video.h>
#include <gst/video/gstvideoencoder.h>

#include "venc-core.h"

#ifndef PACKAGE
#define PACKAGE "milux-venc"
#endif
#ifndef VERSION
#define VERSION "0.2"
#endif

#define DEVICE "/dev/tegra-msenc"

GST_DEBUG_CATEGORY_STATIC(milux_enc_debug);
#define GST_CAT_DEFAULT milux_enc_debug

#define GST_TYPE_MILUX_H264_ENC (gst_milux_h264_enc_get_type())
G_DECLARE_FINAL_TYPE(GstMiluxH264Enc, gst_milux_h264_enc, GST, MILUX_H264_ENC, GstVideoEncoder)

struct _GstMiluxH264Enc {
	GstVideoEncoder parent;

	/* properties (object lock) */
	guint bitrate;			/* kbit/s, 0: by size */
	guint qp;
	guint key_int_max;
	gboolean flip;

	struct venc *venc;
	GstVideoCodecState *input_state;
	GstVideoFormat format;
	int slot;			/* input slot the next frame is tiled into */
	gboolean need_idr;
	guint applied_bitrate;

	/* worker: encodes one frame while the streaming thread tiles the next */
	pthread_t thread;
	gboolean thread_running;
	pthread_mutex_t mtx;
	pthread_cond_t cond;
	gboolean job_pending, job_done, quit;
	int job_slot, job_force, job_ret;
	struct venc_au job_au;
	GstVideoCodecFrame *inflight;	/* the frame the worker has (our ref) */
};

enum { PROP_0, PROP_BITRATE, PROP_QP, PROP_KEY_INT_MAX, PROP_FLIP };

#define DEFAULT_BITRATE 0
#define DEFAULT_QP 0
#define DEFAULT_KEY_INT_MAX 0
#define DEFAULT_FLIP FALSE

#define SINK_CAPS "video/x-raw, format = (string) { I420, NV12 }, " \
	"width = (int) [ 64, 1920 ], height = (int) [ 64, 1088 ], " \
	"framerate = (fraction) [ 0/1, MAX ]"
#define SRC_CAPS "video/x-h264, stream-format = (string) byte-stream, " \
	"alignment = (string) au, profile = (string) high, " \
	"width = (int) [ 64, 1920 ], height = (int) [ 64, 1088 ], " \
	"framerate = (fraction) [ 0/1, MAX ]"

static GstStaticPadTemplate sink_template = GST_STATIC_PAD_TEMPLATE("sink", GST_PAD_SINK,
	GST_PAD_ALWAYS, GST_STATIC_CAPS(SINK_CAPS));
static GstStaticPadTemplate src_template = GST_STATIC_PAD_TEMPLATE("src", GST_PAD_SRC,
	GST_PAD_ALWAYS, GST_STATIC_CAPS(SRC_CAPS));

G_DEFINE_TYPE(GstMiluxH264Enc, gst_milux_h264_enc, GST_TYPE_VIDEO_ENCODER)

/* -------------------------------------------------------------- worker -- */

static void *worker(void *arg)
{
	GstMiluxH264Enc *self = arg;

	pthread_mutex_lock(&self->mtx);
	for (;;) {
		while (!self->job_pending && !self->quit)
			pthread_cond_wait(&self->cond, &self->mtx);
		if (self->quit)
			break;
		int slot = self->job_slot, force = self->job_force;
		pthread_mutex_unlock(&self->mtx);
		struct venc_au au;
		int ret = venc_encode(self->venc, slot, force, &au);
		pthread_mutex_lock(&self->mtx);
		self->job_au = au;
		self->job_ret = ret;
		self->job_pending = FALSE;
		self->job_done = TRUE;
		pthread_cond_broadcast(&self->cond);
	}
	pthread_mutex_unlock(&self->mtx);
	return NULL;
}

/* wait for the frame the worker has; push it (or drop it with push = FALSE) */
static GstFlowReturn finish_inflight(GstMiluxH264Enc *self, gboolean push)
{
	GstVideoEncoder *enc = GST_VIDEO_ENCODER(self);
	GstVideoCodecFrame *frame = self->inflight;
	struct venc_au au;
	GstFlowReturn fr;
	size_t hl = 0;
	const guint8 *hdr;
	int ret;

	if (!frame)
		return GST_FLOW_OK;
	pthread_mutex_lock(&self->mtx);
	while (!self->job_done)
		pthread_cond_wait(&self->cond, &self->mtx);
	self->job_done = FALSE;
	au = self->job_au;
	ret = self->job_ret;
	pthread_mutex_unlock(&self->mtx);
	self->inflight = NULL;

	if (!push) {
		gst_video_codec_frame_unref(frame);
		return GST_FLOW_OK;
	}
	if (ret < 0) {
		GST_ELEMENT_ERROR(self, STREAM, ENCODE, ("MSENC encoding failed"),
				  ("frame %u: %s", frame->system_frame_number, g_strerror(-ret)));
		gst_video_encoder_finish_frame(enc, frame);	/* drops it: no output buffer */
		return GST_FLOW_ERROR;
	}
	hdr = au.idr ? venc_headers(self->venc, &hl) : NULL;
	fr = gst_video_encoder_allocate_output_frame(enc, frame, hl + au.size);
	if (fr != GST_FLOW_OK) {
		gst_video_encoder_finish_frame(enc, frame);
		return fr;
	}
	if (hl)
		gst_buffer_fill(frame->output_buffer, 0, hdr, hl);
	gst_buffer_fill(frame->output_buffer, hl, au.data, au.size);
	if (au.idr)
		GST_VIDEO_CODEC_FRAME_SET_SYNC_POINT(frame);
	else
		GST_VIDEO_CODEC_FRAME_UNSET_SYNC_POINT(frame);
	frame->dts = frame->pts;
	GST_LOG_OBJECT(self, "frame %u %s qp %d %zu B, %u us", frame->system_frame_number,
		       au.idr ? "IDR" : "P", au.qp, au.size, au.hw_us);
	return gst_video_encoder_finish_frame(enc, frame);
}

static void stop_worker(GstMiluxH264Enc *self)
{
	if (!self->thread_running)
		return;
	pthread_mutex_lock(&self->mtx);
	self->quit = TRUE;
	pthread_cond_broadcast(&self->cond);
	pthread_mutex_unlock(&self->mtx);
	pthread_join(self->thread, NULL);
	self->thread_running = FALSE;
}

/* ------------------------------------------------------------- vfuncs -- */

static gboolean milux_open(GstVideoEncoder *enc)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(enc);
	char err[256];

	self->venc = venc_new(err, sizeof(err));
	if (!self->venc) {
		if (errno == EBUSY)
			GST_ELEMENT_ERROR(self, RESOURCE, BUSY,
				("The hardware H.264 encoder is in use (e.g. by a camera recording)."),
				("%s", err));
		else
			GST_ELEMENT_ERROR(self, RESOURCE, OPEN_READ_WRITE,
				("Could not open the hardware H.264 encoder " DEVICE "."), ("%s", err));
		return FALSE;
	}
	self->quit = FALSE;
	self->job_pending = self->job_done = FALSE;
	if (pthread_create(&self->thread, NULL, worker, self) != 0) {
		venc_free(self->venc);
		self->venc = NULL;
		GST_ELEMENT_ERROR(self, RESOURCE, FAILED, ("Could not start the encoder thread"), (NULL));
		return FALSE;
	}
	self->thread_running = TRUE;
	return TRUE;
}

static gboolean milux_close(GstVideoEncoder *enc)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(enc);

	finish_inflight(self, FALSE);
	stop_worker(self);
	venc_free(self->venc);
	self->venc = NULL;
	return TRUE;
}

static gboolean milux_stop(GstVideoEncoder *enc)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(enc);

	finish_inflight(self, FALSE);
	g_clear_pointer(&self->input_state, gst_video_codec_state_unref);
	return TRUE;
}

static gboolean milux_set_format(GstVideoEncoder *enc, GstVideoCodecState *state)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(enc);
	GstVideoInfo *info = &state->info;
	struct venc_params p = { 0 };
	GstVideoCodecState *out;
	GstCaps *caps;
	char err[256], level[8];
	int lv, fps_n = GST_VIDEO_INFO_FPS_N(info), fps_d = GST_VIDEO_INFO_FPS_D(info);
	GstClockTime dur;

	finish_inflight(self, TRUE);	/* the previous stream's last frame */

	p.width = GST_VIDEO_INFO_WIDTH(info);
	p.height = GST_VIDEO_INFO_HEIGHT(info);
	p.fps = fps_n > 0 && fps_d > 0 ? (int)lround((double)fps_n / fps_d) : 30;
	if (p.fps < 1)
		p.fps = 1;
	GST_OBJECT_LOCK(self);
	p.bitrate = self->bitrate * 1000.0;
	p.qp = self->qp;
	p.gop = MIN(self->key_int_max, 127);
	p.flip = self->flip;
	self->applied_bitrate = self->bitrate;
	GST_OBJECT_UNLOCK(self);

	if (venc_configure(self->venc, &p, err, sizeof(err)) < 0) {
		GST_ELEMENT_ERROR(self, CORE, NEGOTIATION, ("Unsupported input format"), ("%s", err));
		return FALSE;
	}
	self->format = GST_VIDEO_INFO_FORMAT(info);
	self->slot = 0;
	self->need_idr = FALSE;
	g_clear_pointer(&self->input_state, gst_video_codec_state_unref);
	self->input_state = gst_video_codec_state_ref(state);

	lv = venc_level(self->venc);
	g_snprintf(level, sizeof(level), lv % 10 ? "%d.%d" : "%d", lv / 10, lv % 10);
	caps = gst_caps_new_simple("video/x-h264", "stream-format", G_TYPE_STRING, "byte-stream",
				   "alignment", G_TYPE_STRING, "au", "profile", G_TYPE_STRING, "high",
				   "level", G_TYPE_STRING, level, NULL);
	out = gst_video_encoder_set_output_state(enc, caps, state);
	gst_video_codec_state_unref(out);

	/* one frame in the engine while the next is tiled */
	dur = fps_n > 0 && fps_d > 0 ? gst_util_uint64_scale(GST_SECOND, fps_d, fps_n) : GST_SECOND / 30;
	gst_video_encoder_set_latency(enc, dur, dur);
	GST_INFO_OBJECT(self, "%dx%d %s %d fps, %s %u, gop %d, level %s", p.width, p.height,
			gst_video_format_to_string(self->format), p.fps, p.qp ? "qp" : "kbit/s",
			p.qp ? (guint)p.qp : (guint)(venc_get_params(self->venc)->bitrate / 1000),
			venc_get_params(self->venc)->gop, level);
	return gst_video_encoder_negotiate(enc);
}

static GstFlowReturn milux_handle_frame(GstVideoEncoder *enc, GstVideoCodecFrame *frame)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(enc);
	GstVideoFrame vf;
	GstFlowReturn fr;
	guint br;
	int force;

	if (!self->input_state) {
		gst_video_codec_frame_unref(frame);
		return GST_FLOW_NOT_NEGOTIATED;
	}
	if (!gst_video_frame_map(&vf, &self->input_state->info, frame->input_buffer, GST_MAP_READ)) {
		GST_ELEMENT_ERROR(self, STREAM, FORMAT, ("Could not map the input frame"), (NULL));
		gst_video_codec_frame_unref(frame);
		return GST_FLOW_ERROR;
	}
	/* the worker encodes the other slot meanwhile */
	if (self->format == GST_VIDEO_FORMAT_NV12)
		venc_tile_nv12(self->venc, self->slot,
			       GST_VIDEO_FRAME_PLANE_DATA(&vf, 0), GST_VIDEO_FRAME_PLANE_STRIDE(&vf, 0),
			       GST_VIDEO_FRAME_PLANE_DATA(&vf, 1), GST_VIDEO_FRAME_PLANE_STRIDE(&vf, 1));
	else
		venc_tile_i420(self->venc, self->slot,
			       GST_VIDEO_FRAME_PLANE_DATA(&vf, 0), GST_VIDEO_FRAME_PLANE_STRIDE(&vf, 0),
			       GST_VIDEO_FRAME_PLANE_DATA(&vf, 1), GST_VIDEO_FRAME_PLANE_STRIDE(&vf, 1),
			       GST_VIDEO_FRAME_PLANE_DATA(&vf, 2), GST_VIDEO_FRAME_PLANE_STRIDE(&vf, 2));
	gst_video_frame_unmap(&vf);

	fr = finish_inflight(self, TRUE);
	if (fr != GST_FLOW_OK && fr != GST_FLOW_NOT_LINKED) {
		gst_video_codec_frame_unref(frame);
		return fr;
	}

	GST_OBJECT_LOCK(self);
	br = self->bitrate;
	GST_OBJECT_UNLOCK(self);
	if (br != self->applied_bitrate && br) {
		venc_set_bitrate(self->venc, br * 1000.0);
		self->applied_bitrate = br;
	}
	force = GST_VIDEO_CODEC_FRAME_IS_FORCE_KEYFRAME(frame) || self->need_idr;
	self->need_idr = FALSE;

	pthread_mutex_lock(&self->mtx);
	self->inflight = frame;
	self->job_slot = self->slot;
	self->job_force = force;
	self->job_pending = TRUE;
	pthread_cond_broadcast(&self->cond);
	pthread_mutex_unlock(&self->mtx);
	self->slot ^= 1;
	return fr;
}

static GstFlowReturn milux_finish(GstVideoEncoder *enc)
{
	return finish_inflight(GST_MILUX_H264_ENC(enc), TRUE);
}

static gboolean milux_flush(GstVideoEncoder *enc)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(enc);

	finish_inflight(self, FALSE);
	self->need_idr = TRUE;		/* decoders may start here */
	return TRUE;
}

/* ---------------------------------------------------------- properties -- */

static void milux_set_property(GObject *obj, guint id, const GValue *v, GParamSpec *ps)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(obj);

	GST_OBJECT_LOCK(self);
	switch (id) {
	case PROP_BITRATE: self->bitrate = g_value_get_uint(v); break;
	case PROP_QP: self->qp = g_value_get_uint(v); break;
	case PROP_KEY_INT_MAX: self->key_int_max = g_value_get_uint(v); break;
	case PROP_FLIP: self->flip = g_value_get_boolean(v); break;
	default: G_OBJECT_WARN_INVALID_PROPERTY_ID(obj, id, ps);
	}
	GST_OBJECT_UNLOCK(self);
}

static void milux_get_property(GObject *obj, guint id, GValue *v, GParamSpec *ps)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(obj);

	GST_OBJECT_LOCK(self);
	switch (id) {
	case PROP_BITRATE: g_value_set_uint(v, self->bitrate); break;
	case PROP_QP: g_value_set_uint(v, self->qp); break;
	case PROP_KEY_INT_MAX: g_value_set_uint(v, self->key_int_max); break;
	case PROP_FLIP: g_value_set_boolean(v, self->flip); break;
	default: G_OBJECT_WARN_INVALID_PROPERTY_ID(obj, id, ps);
	}
	GST_OBJECT_UNLOCK(self);
}

static void milux_finalize(GObject *obj)
{
	GstMiluxH264Enc *self = GST_MILUX_H264_ENC(obj);

	pthread_mutex_destroy(&self->mtx);
	pthread_cond_destroy(&self->cond);
	G_OBJECT_CLASS(gst_milux_h264_enc_parent_class)->finalize(obj);
}

static void gst_milux_h264_enc_init(GstMiluxH264Enc *self)
{
	self->bitrate = DEFAULT_BITRATE;
	self->qp = DEFAULT_QP;
	self->key_int_max = DEFAULT_KEY_INT_MAX;
	self->flip = DEFAULT_FLIP;
	pthread_mutex_init(&self->mtx, NULL);
	pthread_cond_init(&self->cond, NULL);
}

static void gst_milux_h264_enc_class_init(GstMiluxH264EncClass *klass)
{
	GObjectClass *oc = G_OBJECT_CLASS(klass);
	GstElementClass *ec = GST_ELEMENT_CLASS(klass);
	GstVideoEncoderClass *vc = GST_VIDEO_ENCODER_CLASS(klass);
	const GParamFlags rw = G_PARAM_READWRITE | G_PARAM_STATIC_STRINGS;

	oc->set_property = milux_set_property;
	oc->get_property = milux_get_property;
	oc->finalize = milux_finalize;

	g_object_class_install_property(oc, PROP_BITRATE,
		g_param_spec_uint("bitrate", "Bitrate", "Target bit rate in kbit/s "
				  "(0: 6000 up to 720p, 12000 above; changes apply at once)",
				  0, 100000, DEFAULT_BITRATE, rw | GST_PARAM_MUTABLE_PLAYING));
	g_object_class_install_property(oc, PROP_QP,
		g_param_spec_uint("qp", "Constant QP", "Constant quantizer 1-51 (0: rate control)",
				  0, 51, DEFAULT_QP, rw | GST_PARAM_MUTABLE_READY));
	g_object_class_install_property(oc, PROP_KEY_INT_MAX,
		g_param_spec_uint("key-int-max", "Max key frame interval",
				  "IDR interval in frames (0: 2 x framerate; the engine allows at most 127)",
				  0, G_MAXINT, DEFAULT_KEY_INT_MAX, rw | GST_PARAM_MUTABLE_READY));
	g_object_class_install_property(oc, PROP_FLIP,
		g_param_spec_boolean("flip", "Flip", "Turn the picture 180 degrees",
				     DEFAULT_FLIP, rw | GST_PARAM_MUTABLE_READY));

	gst_element_class_add_static_pad_template(ec, &sink_template);
	gst_element_class_add_static_pad_template(ec, &src_template);
	gst_element_class_set_static_metadata(ec, "MiLux MSENC H.264 encoder",
		"Codec/Encoder/Video/Hardware",
		"H.264 encoder on the Tegra124 MSENC engine (" DEVICE ")",
		"psigod <@psigod:tchncs.de>");

	vc->open = GST_DEBUG_FUNCPTR(milux_open);
	vc->close = GST_DEBUG_FUNCPTR(milux_close);
	vc->stop = GST_DEBUG_FUNCPTR(milux_stop);
	vc->set_format = GST_DEBUG_FUNCPTR(milux_set_format);
	vc->handle_frame = GST_DEBUG_FUNCPTR(milux_handle_frame);
	vc->finish = GST_DEBUG_FUNCPTR(milux_finish);
	vc->flush = GST_DEBUG_FUNCPTR(milux_flush);
}

/* -------------------------------------------------------------- plugin -- */

static gboolean plugin_init(GstPlugin *plugin)
{
	GST_DEBUG_CATEGORY_INIT(milux_enc_debug, "miluxh264enc", 0, "MiLux MSENC H.264 encoder");
	/* rescan when the device node appears or goes away */
	gst_plugin_add_dependency_simple(plugin, NULL, "/dev", "tegra-msenc",
					 GST_PLUGIN_DEPENDENCY_FLAG_FILE_NAME_IS_PREFIX);
	if (access(DEVICE, R_OK | W_OK) != 0) {
		GST_INFO("%s not usable (%s): miluxh264enc not registered", DEVICE, g_strerror(errno));
		return TRUE;
	}
	/* above x264enc/openh264enc (PRIMARY and below): the hardware encoder wins autoplugging */
	return gst_element_register(plugin, "miluxh264enc", GST_RANK_PRIMARY + 1,
				    GST_TYPE_MILUX_H264_ENC);
}

GST_PLUGIN_DEFINE(GST_VERSION_MAJOR, GST_VERSION_MINOR, miluxvenc,
		  "H.264 encoding on the Tegra124 MSENC engine", plugin_init, VERSION,
		  "GPL", PACKAGE, "https://github.com/wh1ter0z3/milux-pmaports")
