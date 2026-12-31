#ifndef AMIRROR_LINUX_FFMPEG_DECODE_H
#define AMIRROR_LINUX_FFMPEG_DECODE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct amirror_ff_decoder amirror_ff_decoder_t;

typedef enum amirror_ff_codec {
    AMIRROR_FF_CODEC_H264 = 0,
    AMIRROR_FF_CODEC_HEVC = 1,
} amirror_ff_codec_t;

typedef struct amirror_ff_dmabuf_plane {
    int fd;
    uint32_t offset;
    uint32_t stride;
} amirror_ff_dmabuf_plane_t;

typedef struct amirror_ff_frame {
    uint32_t width;
    uint32_t height;
    uint32_t bgra_stride;
    const uint8_t *bgra_data;
    size_t bgra_len;
    int hw_accel_active;        /* 1 iff actual decoded AVFrame->format == AV_PIX_FMT_VAAPI */
    int has_dmabuf;             /* 0 until retained NV12/DRM-PRIME import is enabled */
    uint32_t drm_fourcc;
    uint64_t drm_modifier;
    int num_planes;
    amirror_ff_dmabuf_plane_t planes[4];
    int64_t pts_us;
} amirror_ff_frame_t;

int32_t amirror_ff_available(void);

/* Creates an FFmpeg H.264/HEVC Annex-B decoder. Prefers VA-API when prefer_vaapi != 0
 * and a /dev/dri/renderD* device opens cleanly; automatically falls back to CPU SW decode. */
amirror_ff_decoder_t *amirror_ff_decoder_create(amirror_ff_codec_t codec, int prefer_vaapi);

void amirror_ff_decoder_destroy(amirror_ff_decoder_t *dec);

/* Flushes/recreates the decoder context for the given codec (handles H.264 <-> H.265 switches). */
int32_t amirror_ff_decoder_reset(amirror_ff_decoder_t *dec, amirror_ff_codec_t codec);

/* Decodes an Annex-B video packet.
 * Returns: 1 = frame decoded into *out_frame, 0 = packet accepted/config/empty (no frame yet),
 *          <0 = decode error (check amirror_ff_decoder_last_error).
 * hw_accel_active and backend_name reflect the actual received AVFrame format. */
int32_t amirror_ff_decoder_decode(
    amirror_ff_decoder_t *dec,
    amirror_ff_codec_t codec,
    const uint8_t *data,
    size_t len,
    int64_t pts_us,
    int is_config,
    int want_bgra,
    amirror_ff_frame_t *out_frame
);

/* Drains any buffered frame from the decoder after stream EOF or single-frame tests. */
int32_t amirror_ff_decoder_flush(
    amirror_ff_decoder_t *dec,
    int want_bgra,
    amirror_ff_frame_t *out_frame
);

/* Ensures CPU BGRA pixels are populated for the most recently decoded frame. */
int32_t amirror_ff_decoder_ensure_bgra(
    amirror_ff_decoder_t *dec,
    amirror_ff_frame_t *frame
);

/* Closes any duplicated DMABuf file descriptors carried in frame->planes[]. */
void amirror_ff_frame_release_dmabuf(amirror_ff_frame_t *frame);

/* Returns 1 if the most recently decoded frame used VA-API hardware decoding, else 0. */
int32_t amirror_ff_decoder_hw_accel(const amirror_ff_decoder_t *dec);

/* Returns backend description reflecting actual decoded frames ("vaapi:/dev/dri/..." or "sw-cpu"). */
const char *amirror_ff_decoder_backend_name(const amirror_ff_decoder_t *dec);

/* Returns the last error string (empty string when healthy). */
const char *amirror_ff_decoder_last_error(const amirror_ff_decoder_t *dec);

#ifdef __cplusplus
}
#endif

#endif /* AMIRROR_LINUX_FFMPEG_DECODE_H */
