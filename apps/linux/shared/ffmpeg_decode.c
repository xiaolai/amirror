/*
 * Shared FFmpeg 9 H.264 / H.265 Annex-B decode shim for amirror Linux GNOME & KDE shells.
 * Prefers VA-API hardware decoding via /dev/dri/renderD* with DRM-PRIME DMABuf export and
 * automatically falls back to CPU software decoding + libswscale BGRA conversion on any error
 * or headless environment without usable VA-API support.
 */

#include "ffmpeg_decode.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef AMIRROR_HAVE_FFMPEG
#define AMIRROR_HAVE_FFMPEG 0
#endif

#if AMIRROR_HAVE_FFMPEG

#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/error.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_drm.h>
#include <libavutil/imgutils.h>
#include <libavutil/pixfmt.h>
#include <libswscale/swscale.h>
#include <unistd.h>

#define MAX_CONFIG_BYTES (1024u * 1024u)
#define MAX_ERROR_LEN 256
#define MAX_BACKEND_LEN 64

struct amirror_ff_decoder {
    amirror_ff_codec_t codec;
    int prefer_vaapi;
    int hw_accel_active;
    int hw_failed_once;
    int got_frame_on_hw;
    enum AVPixelFormat hw_pix_fmt;
    AVBufferRef *hw_device_ctx;
    AVCodecContext *ctx;
    AVPacket *pkt;
    AVFrame *last_frame;
    AVFrame *sw_frame;
    AVFrame *drm_frame;
    struct SwsContext *sws_ctx;
    int sws_w;
    int sws_h;
    int sws_fmt;

    uint8_t *config_buf;
    size_t config_len;
    int config_pending;

    uint8_t *scratch_pkt;
    size_t scratch_cap;

    uint8_t *bgra_buf;
    size_t bgra_cap;
    size_t bgra_len;
    uint32_t bgra_w;
    uint32_t bgra_h;
    uint32_t bgra_stride;

    int has_valid_last_frame;
    char backend_name[MAX_BACKEND_LEN];
    char last_error[MAX_ERROR_LEN];
};

static void set_error(amirror_ff_decoder_t *dec, const char *msg) {
    if (!dec) {
        return;
    }
    if (!msg) {
        dec->last_error[0] = '\0';
        return;
    }
    snprintf(dec->last_error, sizeof(dec->last_error), "%s", msg);
}

static void set_av_error(amirror_ff_decoder_t *dec, const char *prefix, int errnum) {
    if (!dec) {
        return;
    }
    char avbuf[128];
    av_strerror(errnum, avbuf, sizeof(avbuf));
    snprintf(dec->last_error, sizeof(dec->last_error), "%s: %s", prefix, avbuf);
}

static enum AVCodecID to_av_codec_id(amirror_ff_codec_t codec) {
    return (codec == AMIRROR_FF_CODEC_HEVC) ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264;
}

static enum AVPixelFormat select_vaapi_format(AVCodecContext *ctx, const enum AVPixelFormat *pix_fmts) {
    const amirror_ff_decoder_t *dec = (const amirror_ff_decoder_t *)ctx->opaque;
    if (dec && dec->hw_pix_fmt != AV_PIX_FMT_NONE) {
        for (const enum AVPixelFormat *p = pix_fmts; *p != AV_PIX_FMT_NONE; ++p) {
            if (*p == dec->hw_pix_fmt) {
                return *p;
            }
        }
    }
    return pix_fmts[0];
}

static int codec_supports_vaapi(const AVCodec *codec, enum AVPixelFormat *out_fmt) {
    for (int i = 0;; ++i) {
        const AVCodecHWConfig *cfg = avcodec_get_hw_config(codec, i);
        if (!cfg) {
            break;
        }
        if ((cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
            cfg->device_type == AV_HWDEVICE_TYPE_VAAPI) {
            *out_fmt = cfg->pix_fmt;
            return 1;
        }
    }
    return 0;
}

static int force_sw_env_set(void) {
    const char *env = getenv("AMIRROR_FORCE_SW_DECODE");
    return (env && strcmp(env, "1") == 0);
}

static int try_open_vaapi_device(amirror_ff_decoder_t *dec, char *node_out, size_t node_cap) {
    static const char *const kNodes[] = {
        "/dev/dri/renderD128",
        "/dev/dri/renderD129",
        "/dev/dri/renderD130",
        "/dev/dri/renderD131",
    };
    for (size_t i = 0; i < sizeof(kNodes) / sizeof(kNodes[0]); ++i) {
        if (access(kNodes[i], R_OK | W_OK) != 0) {
            continue;
        }
        AVBufferRef *hw = NULL;
        int rc = av_hwdevice_ctx_create(&hw, AV_HWDEVICE_TYPE_VAAPI, kNodes[i], NULL, 0);
        if (rc == 0 && hw) {
            dec->hw_device_ctx = hw;
            snprintf(node_out, node_cap, "%s", kNodes[i]);
            return 1;
        }
        if (hw) {
            av_buffer_unref(&hw);
        }
    }
    return 0;
}

static void close_codec_state(amirror_ff_decoder_t *dec) {
    dec->has_valid_last_frame = 0;
    if (dec->ctx) {
        avcodec_free_context(&dec->ctx);
    }
    if (dec->hw_device_ctx) {
        av_buffer_unref(&dec->hw_device_ctx);
    }
    if (dec->last_frame) {
        av_frame_unref(dec->last_frame);
    }
    if (dec->sw_frame) {
        av_frame_unref(dec->sw_frame);
    }
    if (dec->drm_frame) {
        av_frame_unref(dec->drm_frame);
    }
    dec->hw_accel_active = 0;
    dec->hw_pix_fmt = AV_PIX_FMT_NONE;
    dec->got_frame_on_hw = 0;
    snprintf(dec->backend_name, sizeof(dec->backend_name), "sw-cpu");
}

static int open_codec_state(amirror_ff_decoder_t *dec, amirror_ff_codec_t codec, int allow_vaapi) {
    close_codec_state(dec);
    dec->codec = codec;
    set_error(dec, NULL);

    const AVCodec *avcodec = avcodec_find_decoder(to_av_codec_id(codec));
    if (!avcodec) {
        set_error(dec, (codec == AMIRROR_FF_CODEC_HEVC)
            ? "FFmpeg HEVC decoder not available"
            : "FFmpeg H.264 decoder not available");
        return -1;
    }

    int use_vaapi = allow_vaapi && dec->prefer_vaapi && !dec->hw_failed_once && !force_sw_env_set();
    char node_path[32] = {0};
    enum AVPixelFormat hw_fmt = AV_PIX_FMT_NONE;
    if (use_vaapi && codec_supports_vaapi(avcodec, &hw_fmt)) {
        if (!try_open_vaapi_device(dec, node_path, sizeof(node_path))) {
            use_vaapi = 0;
        }
    } else {
        use_vaapi = 0;
    }

    dec->ctx = avcodec_alloc_context3(avcodec);
    if (!dec->ctx) {
        close_codec_state(dec);
        set_error(dec, "avcodec_alloc_context3 failed");
        return -2;
    }

    dec->ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    dec->ctx->flags2 |= AV_CODEC_FLAG2_FAST;
    dec->ctx->thread_count = 1;
    dec->ctx->opaque = dec;

    if (use_vaapi && dec->hw_device_ctx) {
        dec->hw_pix_fmt = hw_fmt;
        dec->ctx->hw_device_ctx = av_buffer_ref(dec->hw_device_ctx);
        dec->ctx->get_format = select_vaapi_format;
        dec->hw_accel_active = 1;
        snprintf(dec->backend_name, sizeof(dec->backend_name), "vaapi:%s", node_path);
    } else {
        dec->hw_accel_active = 0;
        snprintf(dec->backend_name, sizeof(dec->backend_name), "sw-cpu");
    }

    int rc = avcodec_open2(dec->ctx, avcodec, NULL);
    if (rc < 0) {
        if (use_vaapi) {
            dec->hw_failed_once = 1;
            close_codec_state(dec);
            return open_codec_state(dec, codec, 0);
        }
        set_av_error(dec, "avcodec_open2 failed", rc);
        close_codec_state(dec);
        return -3;
    }

    if (dec->config_len > 0) {
        dec->config_pending = 1;
    }
    return 0;
}

static enum AVPixelFormat normalize_pix_fmt(enum AVPixelFormat fmt, int *is_full_range) {
    switch (fmt) {
        case AV_PIX_FMT_YUVJ420P:
            if (is_full_range) *is_full_range = 1;
            return AV_PIX_FMT_YUV420P;
        case AV_PIX_FMT_YUVJ422P:
            if (is_full_range) *is_full_range = 1;
            return AV_PIX_FMT_YUV422P;
        case AV_PIX_FMT_YUVJ444P:
            if (is_full_range) *is_full_range = 1;
            return AV_PIX_FMT_YUV444P;
        default:
            return fmt;
    }
}

static int convert_frame_to_bgra(amirror_ff_decoder_t *dec, const AVFrame *src_in) {
    const AVFrame *src = src_in;
    if (src->format == AV_PIX_FMT_VAAPI) {
        av_frame_unref(dec->sw_frame);
        int trc = av_hwframe_transfer_data(dec->sw_frame, src, 0);
        if (trc < 0) {
            set_av_error(dec, "av_hwframe_transfer_data failed", trc);
            return -1;
        }
        dec->sw_frame->pts = src->pts;
        dec->sw_frame->color_range = src->color_range;
        dec->sw_frame->colorspace = src->colorspace;
        src = dec->sw_frame;
    }

    if (src->width <= 0 || src->height <= 0) {
        set_error(dec, "decoded frame has zero dimensions");
        return -2;
    }

    int is_full = (src->color_range == AVCOL_RANGE_JPEG);
    enum AVPixelFormat src_fmt = normalize_pix_fmt((enum AVPixelFormat)src->format, &is_full);
    if (src_fmt == AV_PIX_FMT_NONE) {
        set_error(dec, "decoded frame has unknown pixel format");
        return -3;
    }

    const uint32_t w = (uint32_t)src->width;
    const uint32_t h = (uint32_t)src->height;
    const uint32_t stride = w * 4u;
    const size_t need = (size_t)stride * (size_t)h;
    if (need > dec->bgra_cap) {
        uint8_t *next = (uint8_t *)realloc(dec->bgra_buf, need);
        if (!next) {
            set_error(dec, "BGRA buffer allocation failed");
            return -4;
        }
        dec->bgra_buf = next;
        dec->bgra_cap = need;
    }

    if (!dec->sws_ctx || dec->sws_w != src->width || dec->sws_h != src->height ||
        dec->sws_fmt != (int)src_fmt) {
        dec->sws_ctx = sws_getCachedContext(
            dec->sws_ctx,
            src->width,
            src->height,
            src_fmt,
            src->width,
            src->height,
            AV_PIX_FMT_BGRA,
            SWS_BILINEAR,
            NULL,
            NULL,
            NULL
        );
        if (!dec->sws_ctx) {
            set_error(dec, "sws_getCachedContext failed");
            return -5;
        }
        dec->sws_w = src->width;
        dec->sws_h = src->height;
        dec->sws_fmt = (int)src_fmt;
    }

    int cs = SWS_CS_ITU709;
    if (src->colorspace == AVCOL_SPC_BT470BG || src->colorspace == AVCOL_SPC_SMPTE170M) {
        cs = SWS_CS_ITU601;
    } else if (src->colorspace == AVCOL_SPC_BT2020_NCL || src->colorspace == AVCOL_SPC_BT2020_CL) {
        cs = SWS_CS_BT2020;
    }
    const int *coeffs = sws_getCoefficients(cs);
    int brightness = 0;
    int contrast = 1 << 16;
    int saturation = 1 << 16;
    (void)sws_setColorspaceDetails(
        dec->sws_ctx,
        coeffs,
        is_full ? 1 : 0,
        coeffs,
        1,
        brightness,
        contrast,
        saturation
    );

    uint8_t *dst_data[4] = { dec->bgra_buf, NULL, NULL, NULL };
    int dst_linesize[4] = { (int)stride, 0, 0, 0 };
    int rows = sws_scale(
        dec->sws_ctx,
        (const uint8_t *const *)src->data,
        src->linesize,
        0,
        src->height,
        dst_data,
        dst_linesize
    );
    if (rows <= 0) {
        set_error(dec, "sws_scale returned 0 rows");
        return -6;
    }

    dec->bgra_w = w;
    dec->bgra_h = h;
    dec->bgra_stride = stride;
    dec->bgra_len = need;
    return 0;
}

static void export_dmabuf_if_possible(amirror_ff_decoder_t *dec, const AVFrame *hw_frame, amirror_ff_frame_t *out) {
    out->has_dmabuf = 0;
    out->drm_fourcc = 0;
    out->drm_modifier = 0;
    out->num_planes = 0;
    for (int i = 0; i < 4; ++i) {
        out->planes[i].fd = -1;
        out->planes[i].offset = 0;
        out->planes[i].stride = 0;
    }
    if (!hw_frame || hw_frame->format != AV_PIX_FMT_VAAPI) {
        return;
    }

    av_frame_unref(dec->drm_frame);
    dec->drm_frame->format = AV_PIX_FMT_DRM_PRIME;
    if (av_hwframe_map(dec->drm_frame, hw_frame, AV_HWFRAME_MAP_READ) < 0) {
        return;
    }
    const AVDRMFrameDescriptor *desc = (const AVDRMFrameDescriptor *)dec->drm_frame->data[0];
    if (!desc || desc->nb_objects <= 0 || desc->nb_layers <= 0) {
        return;
    }

    int plane_idx = 0;
    uint32_t fourcc = desc->layers[0].format;
    uint64_t mod = desc->objects[0].format_modifier;
    for (int li = 0; li < desc->nb_layers && plane_idx < 4; ++li) {
        const AVDRMLayerDescriptor *layer = &desc->layers[li];
        for (int pi = 0; pi < layer->nb_planes && plane_idx < 4; ++pi) {
            int obj_idx = layer->planes[pi].object_index;
            if (obj_idx < 0 || obj_idx >= desc->nb_objects) {
                continue;
            }
            int dup_fd = dup(desc->objects[obj_idx].fd);
            if (dup_fd < 0) {
                amirror_ff_frame_release_dmabuf(out);
                return;
            }
            out->planes[plane_idx].fd = dup_fd;
            out->planes[plane_idx].offset = (uint32_t)layer->planes[pi].offset;
            out->planes[plane_idx].stride = (uint32_t)layer->planes[pi].pitch;
            if (plane_idx == 0) {
                mod = desc->objects[obj_idx].format_modifier;
            }
            plane_idx++;
        }
    }
    if (plane_idx > 0) {
        out->has_dmabuf = 1;
        out->drm_fourcc = fourcc;
        out->drm_modifier = mod;
        out->num_planes = plane_idx;
    }
}

static int populate_output_frame(amirror_ff_decoder_t *dec, int want_bgra, amirror_ff_frame_t *out) {
    memset(out, 0, sizeof(*out));
    for (int i = 0; i < 4; ++i) {
        out->planes[i].fd = -1;
    }
    out->width = (uint32_t)dec->last_frame->width;
    out->height = (uint32_t)dec->last_frame->height;
    out->pts_us = dec->last_frame->pts;
    out->hw_accel_active = dec->hw_accel_active && (dec->last_frame->format == AV_PIX_FMT_VAAPI);

    if (out->hw_accel_active) {
        export_dmabuf_if_possible(dec, dec->last_frame, out);
    }

    if (want_bgra || !out->has_dmabuf) {
        if (convert_frame_to_bgra(dec, dec->last_frame) < 0) {
            amirror_ff_frame_release_dmabuf(out);
            return -1;
        }
        out->bgra_data = dec->bgra_buf;
        out->bgra_stride = dec->bgra_stride;
        out->bgra_len = dec->bgra_len;
    }
    return 1;
}

int32_t amirror_ff_available(void) {
    return 1;
}

amirror_ff_decoder_t *amirror_ff_decoder_create(amirror_ff_codec_t codec, int prefer_vaapi) {
    amirror_ff_decoder_t *dec = (amirror_ff_decoder_t *)calloc(1, sizeof(*dec));
    if (!dec) {
        return NULL;
    }
    dec->prefer_vaapi = prefer_vaapi ? 1 : 0;
    dec->hw_pix_fmt = AV_PIX_FMT_NONE;
    dec->pkt = av_packet_alloc();
    dec->last_frame = av_frame_alloc();
    dec->sw_frame = av_frame_alloc();
    dec->drm_frame = av_frame_alloc();
    if (!dec->pkt || !dec->last_frame || !dec->sw_frame || !dec->drm_frame) {
        amirror_ff_decoder_destroy(dec);
        return NULL;
    }
    if (open_codec_state(dec, codec, dec->prefer_vaapi) < 0) {
        amirror_ff_decoder_destroy(dec);
        return NULL;
    }
    return dec;
}

void amirror_ff_decoder_destroy(amirror_ff_decoder_t *dec) {
    if (!dec) {
        return;
    }
    close_codec_state(dec);
    if (dec->sws_ctx) {
        sws_freeContext(dec->sws_ctx);
    }
    if (dec->pkt) {
        av_packet_free(&dec->pkt);
    }
    if (dec->last_frame) {
        av_frame_free(&dec->last_frame);
    }
    if (dec->sw_frame) {
        av_frame_free(&dec->sw_frame);
    }
    if (dec->drm_frame) {
        av_frame_free(&dec->drm_frame);
    }
    free(dec->config_buf);
    free(dec->scratch_pkt);
    free(dec->bgra_buf);
    free(dec);
}

int32_t amirror_ff_decoder_reset(amirror_ff_decoder_t *dec, amirror_ff_codec_t codec) {
    if (!dec) {
        return -1;
    }
    if (dec->codec != codec) {
        free(dec->config_buf);
        dec->config_buf = NULL;
        dec->config_len = 0;
        dec->config_pending = 0;
    }
    return open_codec_state(dec, codec, dec->prefer_vaapi);
}

static int send_and_receive(
    amirror_ff_decoder_t *dec,
    const uint8_t *payload,
    size_t len,
    int64_t pts_us,
    int want_bgra,
    amirror_ff_frame_t *out_frame
) {
    av_packet_unref(dec->pkt);
    int rc = av_new_packet(dec->pkt, (int)len);
    if (rc < 0) {
        set_av_error(dec, "av_new_packet failed", rc);
        return -2;
    }
    memcpy(dec->pkt->data, payload, len);
    dec->pkt->pts = pts_us;

    rc = avcodec_send_packet(dec->ctx, dec->pkt);
    av_packet_unref(dec->pkt);
    if (rc < 0 && rc != AVERROR(EAGAIN)) {
        set_av_error(dec, "avcodec_send_packet failed", rc);
        return -3;
    }

    av_frame_unref(dec->last_frame);
    rc = avcodec_receive_frame(dec->ctx, dec->last_frame);
    if (rc == AVERROR(EAGAIN) || rc == AVERROR_EOF) {
        dec->has_valid_last_frame = 0;
        return 0;
    }
    if (rc < 0) {
        dec->has_valid_last_frame = 0;
        set_av_error(dec, "avcodec_receive_frame failed", rc);
        return -4;
    }

    if (dec->hw_accel_active) {
        dec->got_frame_on_hw = 1;
    }
    dec->has_valid_last_frame = 1;
    return populate_output_frame(dec, want_bgra, out_frame);
}

int32_t amirror_ff_decoder_decode(
    amirror_ff_decoder_t *dec,
    amirror_ff_codec_t codec,
    const uint8_t *data,
    size_t len,
    int64_t pts_us,
    int is_config,
    int want_bgra,
    amirror_ff_frame_t *out_frame
) {
    if (!dec || !out_frame) {
        return -1;
    }
    memset(out_frame, 0, sizeof(*out_frame));
    for (int i = 0; i < 4; ++i) {
        out_frame->planes[i].fd = -1;
    }
    if (!data || len == 0) {
        return 0;
    }

    if (codec != dec->codec || !dec->ctx) {
        if (amirror_ff_decoder_reset(dec, codec) < 0) {
            return -1;
        }
    }

    if (is_config) {
        if (len > MAX_CONFIG_BYTES) {
            set_error(dec, "codec config packet exceeds limit");
            return -1;
        }
        int changed = (dec->config_len != len) ||
                      (dec->config_buf && memcmp(dec->config_buf, data, len) != 0);
        uint8_t *copy = (uint8_t *)malloc(len);
        if (!copy) {
            set_error(dec, "config buffer allocation failed");
            return -1;
        }
        memcpy(copy, data, len);
        free(dec->config_buf);
        dec->config_buf = copy;
        dec->config_len = len;
        dec->config_pending = 1;
        if (changed && dec->has_valid_last_frame) {
            if (open_codec_state(dec, codec, dec->prefer_vaapi) < 0) {
                return -1;
            }
            dec->config_pending = 1;
        }
        return 0;
    }

    const uint8_t *payload = data;
    size_t payload_len = len;
    if (dec->config_pending && dec->config_buf && dec->config_len > 0) {
        size_t total = dec->config_len + len;
        if (total > dec->scratch_cap) {
            uint8_t *next = (uint8_t *)realloc(dec->scratch_pkt, total);
            if (!next) {
                set_error(dec, "packet scratch allocation failed");
                return -1;
            }
            dec->scratch_pkt = next;
            dec->scratch_cap = total;
        }
        memcpy(dec->scratch_pkt, dec->config_buf, dec->config_len);
        memcpy(dec->scratch_pkt + dec->config_len, data, len);
        payload = dec->scratch_pkt;
        payload_len = total;
    }

    int32_t res = send_and_receive(dec, payload, payload_len, pts_us, want_bgra, out_frame);
    if (res < 0 && dec->hw_accel_active && !dec->got_frame_on_hw) {
        /* VA-API opened a render node that cannot decode this profile/surface; fall back cleanly. */
        dec->hw_failed_once = 1;
        if (open_codec_state(dec, codec, 0) == 0) {
            if (dec->config_buf && dec->config_len > 0 && payload == data) {
                size_t total = dec->config_len + len;
                if (total > dec->scratch_cap) {
                    uint8_t *next = (uint8_t *)realloc(dec->scratch_pkt, total);
                    if (next) {
                        dec->scratch_pkt = next;
                        dec->scratch_cap = total;
                    }
                }
                if (dec->scratch_cap >= total) {
                    memcpy(dec->scratch_pkt, dec->config_buf, dec->config_len);
                    memcpy(dec->scratch_pkt + dec->config_len, data, len);
                    payload = dec->scratch_pkt;
                    payload_len = total;
                }
            }
            res = send_and_receive(dec, payload, payload_len, pts_us, want_bgra, out_frame);
        }
    }
    if (res >= 0 && dec->config_pending) {
        dec->config_pending = 0;
    }
    return res;
}

int32_t amirror_ff_decoder_flush(
    amirror_ff_decoder_t *dec,
    int want_bgra,
    amirror_ff_frame_t *out_frame
) {
    if (!dec || !dec->ctx || !out_frame) {
        return -1;
    }
    memset(out_frame, 0, sizeof(*out_frame));
    for (int i = 0; i < 4; ++i) {
        out_frame->planes[i].fd = -1;
    }
    int rc = avcodec_send_packet(dec->ctx, NULL);
    if (rc < 0 && rc != AVERROR_EOF) {
        set_av_error(dec, "flush send_packet failed", rc);
        return -1;
    }
    av_frame_unref(dec->last_frame);
    rc = avcodec_receive_frame(dec->ctx, dec->last_frame);
    if (rc == AVERROR(EAGAIN) || rc == AVERROR_EOF) {
        dec->has_valid_last_frame = 0;
        return 0;
    }
    if (rc < 0) {
        dec->has_valid_last_frame = 0;
        set_av_error(dec, "flush receive_frame failed", rc);
        return -2;
    }
    dec->has_valid_last_frame = 1;
    return populate_output_frame(dec, want_bgra, out_frame);
}

int32_t amirror_ff_decoder_ensure_bgra(
    amirror_ff_decoder_t *dec,
    amirror_ff_frame_t *frame
) {
    if (!dec || !frame || !dec->has_valid_last_frame) {
        return -1;
    }
    if (frame->bgra_data && frame->bgra_len > 0) {
        return 0;
    }
    if (convert_frame_to_bgra(dec, dec->last_frame) < 0) {
        return -1;
    }
    frame->bgra_data = dec->bgra_buf;
    frame->bgra_stride = dec->bgra_stride;
    frame->bgra_len = dec->bgra_len;
    return 0;
}

void amirror_ff_frame_release_dmabuf(amirror_ff_frame_t *frame) {
    if (!frame) {
        return;
    }
    for (int i = 0; i < 4; ++i) {
        if (frame->planes[i].fd >= 0) {
            close(frame->planes[i].fd);
            frame->planes[i].fd = -1;
        }
    }
    frame->has_dmabuf = 0;
    frame->num_planes = 0;
}

int32_t amirror_ff_decoder_hw_accel(const amirror_ff_decoder_t *dec) {
    return (dec && dec->hw_accel_active) ? 1 : 0;
}

const char *amirror_ff_decoder_backend_name(const amirror_ff_decoder_t *dec) {
    return dec ? dec->backend_name : "unavailable";
}

const char *amirror_ff_decoder_last_error(const amirror_ff_decoder_t *dec) {
    return dec ? dec->last_error : "FFmpeg decoder unavailable";
}

#else

int32_t amirror_ff_available(void) { return 0; }
amirror_ff_decoder_t *amirror_ff_decoder_create(amirror_ff_codec_t codec, int prefer_vaapi) {
    (void)codec; (void)prefer_vaapi;
    return NULL;
}
void amirror_ff_decoder_destroy(amirror_ff_decoder_t *dec) { (void)dec; }
int32_t amirror_ff_decoder_reset(amirror_ff_decoder_t *dec, amirror_ff_codec_t codec) {
    (void)dec; (void)codec;
    return -1;
}
int32_t amirror_ff_decoder_decode(
    amirror_ff_decoder_t *dec,
    amirror_ff_codec_t codec,
    const uint8_t *data,
    size_t len,
    int64_t pts_us,
    int is_config,
    int want_bgra,
    amirror_ff_frame_t *out_frame
) {
    (void)dec; (void)codec; (void)data; (void)len; (void)pts_us; (void)is_config; (void)want_bgra; (void)out_frame;
    return -1;
}
int32_t amirror_ff_decoder_flush(amirror_ff_decoder_t *dec, int want_bgra, amirror_ff_frame_t *out_frame) {
    (void)dec; (void)want_bgra; (void)out_frame;
    return -1;
}
int32_t amirror_ff_decoder_ensure_bgra(amirror_ff_decoder_t *dec, amirror_ff_frame_t *frame) {
    (void)dec; (void)frame;
    return -1;
}
void amirror_ff_frame_release_dmabuf(amirror_ff_frame_t *frame) { (void)frame; }
int32_t amirror_ff_decoder_hw_accel(const amirror_ff_decoder_t *dec) { (void)dec; return 0; }
const char *amirror_ff_decoder_backend_name(const amirror_ff_decoder_t *dec) { (void)dec; return "unavailable"; }
const char *amirror_ff_decoder_last_error(const amirror_ff_decoder_t *dec) { (void)dec; return "FFmpeg not compiled"; }

#endif
