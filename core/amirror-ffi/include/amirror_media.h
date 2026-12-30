#ifndef AMIRROR_MEDIA_ABI_H
#define AMIRROR_MEDIA_ABI_H

/*
 * Handwritten zero-copy data-plane C11 header for aMirror v2.
 * Intentionally located under core/amirror-ffi/include/ (outside core/include/)
 * so Spina's managed core/include/spina_kernel.h stays clean (INV_SPINA_CLEAN_GEN).
 */

#include <stddef.h>
#include <stdint.h>

#define AMIRROR_MEDIA_ABI_VERSION 1u

#ifdef __cplusplus
extern "C" {
#endif

typedef enum amirror_video_codec_t {
    AMIRROR_CODEC_H264 = 0,
    AMIRROR_CODEC_HEVC = 1,
    AMIRROR_CODEC_JPEG = 2,
} amirror_video_codec_t;

typedef enum amirror_video_flags_t {
    AMIRROR_VIDEO_FLAG_NONE = 0,
    AMIRROR_VIDEO_FLAG_CONFIG = 1u << 0,
    AMIRROR_VIDEO_FLAG_KEYFRAME = 1u << 1,
    AMIRROR_VIDEO_FLAG_CAST_CONTROL = 1u << 2,
} amirror_video_flags_t;

typedef enum amirror_color_matrix_t {
    AMIRROR_COLOR_MATRIX_BT601 = 0,
    AMIRROR_COLOR_MATRIX_BT709 = 1,
    AMIRROR_COLOR_MATRIX_BT2020 = 2,
} amirror_color_matrix_t;

typedef enum amirror_color_range_t {
    AMIRROR_COLOR_RANGE_LIMITED = 0,
    AMIRROR_COLOR_RANGE_FULL = 1,
} amirror_color_range_t;

typedef struct amirror_video_packet_t {
    uint64_t session_id;
    uint64_t pts_us;
    uint64_t frame_seq;
    uint32_t width;
    uint32_t height;
    uint32_t crop_left;
    uint32_t crop_top;
    uint32_t crop_right;
    uint32_t crop_bottom;
    uint8_t codec;
    uint8_t flags;
    uint8_t color_matrix;
    uint8_t color_range;
    const uint8_t *data;
    size_t len;
} amirror_video_packet_t;

typedef enum amirror_input_kind_t {
    AMIRROR_INPUT_TOUCH = 0,
    AMIRROR_INPUT_SCROLL = 1,
    AMIRROR_INPUT_KEYCODE = 2,
    AMIRROR_INPUT_UHID = 3,
    AMIRROR_INPUT_TEXT_COMMIT = 4,
    AMIRROR_INPUT_DISPLAY_ACTION = 5,
} amirror_input_kind_t;

typedef struct amirror_input_event_t {
    uint64_t session_id;
    uint32_t kind;
    uint32_t action;
    int32_t arg0;
    int32_t arg1;
    double x;
    double y;
    const uint8_t *data;
    size_t len;
} amirror_input_event_t;

uint32_t amirror_media_abi_version(void);
uint32_t amirror_audio_read(uint64_t session_id, float *out_interleaved, uint32_t frames);

#ifdef __cplusplus
}
#endif

#endif /* AMIRROR_MEDIA_ABI_H */
