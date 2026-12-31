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

typedef enum amirror_status_event_t {
    AMIRROR_STATUS_CONNECTING = 0,
    AMIRROR_STATUS_CONNECTED = 1,
    AMIRROR_STATUS_CLIPBOARD = 2,
    AMIRROR_STATUS_NO_DATA = 3,
    AMIRROR_STATUS_UNDECODABLE = 4,
    AMIRROR_STATUS_TEARDOWN_ERROR = 5,
    AMIRROR_STATUS_AUDIO_UNSUPPORTED = 6,
    AMIRROR_STATUS_DISCONNECTED = 7,
    AMIRROR_STATUS_RECORDING_SAVED = 8,
    AMIRROR_STATUS_RECORDING_PARTIAL = 9,
    AMIRROR_STATUS_RECORDING_CORRUPT = 10,
    AMIRROR_STATUS_RECONNECTING = 11,
} amirror_status_event_t;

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

typedef void (*amirror_video_callback_t)(const amirror_video_packet_t *pkt, void *user_data);
typedef void (*amirror_status_callback_t)(
    uint64_t session_id,
    uint32_t event_kind,
    int32_t code,
    const uint8_t *msg_utf8,
    size_t msg_len,
    void *user_data
);
typedef void (*amirror_effect_wakeup_t)(uint64_t state_rev, uint64_t dirty_mask, void *user_data);

uint32_t amirror_media_abi_version(void);
uint32_t amirror_audio_read(uint64_t session_id, float *out_interleaved, uint32_t frames);
int32_t amirror_audio_set_gain(uint64_t session_id, float gain);
int32_t amirror_audio_set_muted(uint64_t session_id, uint8_t muted);

int32_t amirror_set_video_callback(uint64_t session_id, amirror_video_callback_t cb, void *user_data);
int32_t amirror_set_status_callback(uint64_t session_id, amirror_status_callback_t cb, void *user_data);
int32_t amirror_set_effect_wakeup(uint64_t session_id, amirror_effect_wakeup_t cb, void *user_data);
int32_t amirror_send_input(const amirror_input_event_t *evt);
int32_t amirror_session_start(uint64_t session_id, const uint8_t *cfg_json, size_t cfg_len);
int32_t amirror_session_stop(uint64_t session_id);
int32_t amirror_session_set_screen_power(uint64_t session_id, uint8_t on);
int32_t amirror_session_start_recording(uint64_t session_id, const uint8_t *path_utf8, size_t path_len);
int32_t amirror_session_stop_recording(uint64_t session_id);
int32_t amirror_session_set_clipboard(uint64_t session_id, uint64_t seq, uint8_t paste, const uint8_t *utf8, size_t len);
int32_t amirror_session_set_clipboard_privacy(uint64_t session_id, uint32_t sync_mode, uint8_t screen_locked);
int32_t amirror_session_get_clipboard(uint64_t session_id, uint8_t copy_key);
int32_t amirror_session_inject_text(uint64_t session_id, const uint8_t *utf8, size_t len);
int32_t amirror_session_keyboard_mode(uint64_t session_id);
int32_t amirror_session_notify_frame_decoded(uint64_t session_id);
uint64_t amirror_session_alloc(uint64_t parent_session_id);
int32_t amirror_session_release(uint64_t session_id);
int32_t amirror_parse_active_display(const uint8_t *utf8, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* AMIRROR_MEDIA_ABI_H */
