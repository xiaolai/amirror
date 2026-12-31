//! Pure deterministic Phase 1 & Phase 2 protocol and geometry contracts (`amirror-proto`).
//!
//! Zero OS I/O and zero external dependencies. Every contract function corresponds 1:1
//! to the formally proved Rattle/AnTT specs in `verification/phase1/` and `verification/phase2/`.

pub mod dedup;
pub mod geometry;
pub mod keyboard;
pub mod mp4;
pub mod phase3;
pub mod reconnect;
pub mod reverse;
pub mod route;
pub mod scrcpy_msg;
pub mod track;
pub mod vui;

pub mod scrcpy_wire {
    pub use crate::reconnect::{
        parse_scrcpy_v5_video_header, scrcpy_v5_video_hdr_classify, ScrcpyV5VideoHeader,
        MAX_VIDEO_PACKET_BYTES, SCRCPY_V5_FLAG_CONFIG_BIT62, SCRCPY_V5_FLAG_KEYFRAME_BIT61,
        SCRCPY_V5_FLAG_SESSION_BIT63, VIDEO_HDR_CONFIG_PACKET, VIDEO_HDR_DELTA_FRAME_PACKET,
        VIDEO_HDR_INCOMPLETE, VIDEO_HDR_INVALID_SIZE, VIDEO_HDR_KEYFRAME_PACKET,
        VIDEO_HDR_SESSION_META,
    };
    pub use crate::scrcpy_msg::*;
}

pub use dedup::{
    dedup_select_transport, DEDUP_KEEP_BOTH, DEDUP_SELECT_A, DEDUP_SELECT_B, DEDUP_SELECT_NONE,
};
pub use geometry::{
    aspect_fit_rect, compute_pinch_points, fold_parity_width, map_pointer_to_video,
    normalize_flex_display_size, zoom_clamp_axis_origin, zoom_clamp_content_height,
    zoom_effective_short_floor, zoom_next_step, zoom_step_accepted, FLEX_RESIZE_MAX_SIDE,
    FLEX_RESIZE_MIN_SIDE, ZOOM_STEPS_PM,
};
pub use keyboard::{
    kb_key_emit, kb_next_cached_uhid, kb_next_cmd_held, kb_next_held_keys, kb_next_mode,
    kb_release_all, kb_schedule_uhid_reconnect, HidKeyboardReport, KeyboardModeFsm,
    KeyboardTransition, UhidSupportCache, BOOT_KEYBOARD_REPORT_DESC, DEFAULT_UHID_KEYBOARD_ID,
    KB_EMIT_CAPSLOCK_TOGGLE_DOWN_UP, KB_EMIT_KEY_DOWN_ONLY, KB_EMIT_KEY_UP_ONLY, KB_EMIT_NONE,
    KB_EMIT_RELEASE_ALL_RESET_MODS, KB_EMIT_SYNTH_KEY_DOWN_THEN_UP, KB_EVENT_CAPSLOCK_FLAGS_CHANGED,
    KB_EVENT_CMD_DOWN, KB_EVENT_CMD_UP, KB_EVENT_DISCONNECT, KB_EVENT_FOCUS_LOSS,
    KB_EVENT_KEY_DOWN, KB_EVENT_KEY_UP, KB_EVENT_NOOP, KB_EVENT_PROBE_FAIL, KB_EVENT_PROBE_OK,
    KB_EVENT_RECONNECT, KB_EVENT_RUNTIME_UHID_ERR, KB_MODE_SDK, KB_MODE_UHID,
    UHID_CACHE_SUPPORTED, UHID_CACHE_UNKNOWN, UHID_CACHE_UNSUPPORTED,
};
pub use mp4::{
    annexb_to_length_prefixed, mp4_box_consumed, mp4_box_header_len, mp4_box_parse_status,
    mp4_classify_recording, verify_mp4_bytes, verify_mp4_reader, Fmp4Muxer, Mp4VerificationReport,
    MuxVideoCodec, RecordingClass, MP4_BOX_INVALID_SIZE, MP4_BOX_OK,
    MP4_BOX_OVERFLOW_OR_TRUNCATED_BODY, MP4_BOX_TRUNCATED_HEADER, MP4_REC_COMPLETE,
    MP4_REC_CORRUPT, MP4_REC_EMPTY, MP4_REC_PARTIAL_RECOVERABLE,
};
pub use reconnect::{
    first_frame_watchdog, parse_scrcpy_v5_video_header, reconnect_backoff_secs,
    reconnect_decision, reconnect_next_attempts, scrcpy_v5_video_hdr_classify, ScrcpyV5VideoHeader,
    MAX_VIDEO_PACKET_BYTES, RECONNECT_CONNECTED_RESET, RECONNECT_DEADLINE_SECS,
    RECONNECT_EVENT_FIRST_DECODED_FRAME, RECONNECT_EVENT_RETRY_FAILED,
    RECONNECT_EVENT_UHID_FALLBACK_RETRY, RECONNECT_EVENT_WAIT_TICK, RECONNECT_RETRY_UHID_FALLBACK,
    RECONNECT_RETRY_WITH_BACKOFF, RECONNECT_STOP_DEADLINE_EXCEEDED, RECONNECT_WAIT,
    VIDEO_HDR_CONFIG_PACKET, VIDEO_HDR_DELTA_FRAME_PACKET, VIDEO_HDR_INCOMPLETE,
    VIDEO_HDR_INVALID_SIZE, VIDEO_HDR_KEYFRAME_PACKET, VIDEO_HDR_SESSION_META, WATCHDOG_DECODED_OK,
    WATCHDOG_NO_DATA, WATCHDOG_UNDECODABLE, WATCHDOG_WAITING,
};
pub use reverse::{
    reverse_cleanup_decision, stale_am_reverses, REV_DELETE_STALE_OWN, REV_KEEP_EXTERNAL_SCRCPY,
    REV_KEEP_LIVE_OWN, REV_KEEP_MALFORMED, REV_KEEP_NON_SCRCPY, REV_KEEP_OTHER_DEVICE,
};
pub use route::{
    classify_iface, classify_ipv4, route_select_pair, select_wlan_route_ip, IFACE_AP_HOTSPOT,
    IFACE_LOOPBACK, IFACE_OTHER, IFACE_RMNET_CELL, IFACE_TUN_VPN, IFACE_WLAN, IP_CGNAT,
    IP_INVALID, IP_LINK_LOCAL, IP_LOOPBACK, IP_MULTICAST_OR_BROADCAST, IP_PUBLIC,
    IP_RFC1918_PRIVATE, ROUTE_REJECT_BOTH, ROUTE_SELECT_A, ROUTE_SELECT_B,
};
pub use scrcpy_msg::{
    parse_device_message, scrcpy_device_msg_action, scrcpy_device_msg_consumed,
    scrcpy_device_msg_status, DeviceMsgAction, DeviceMsgStatus, ParseDeviceMsgOutcome,
    ScrcpyDeviceMessage, COPY_KEY_COPY, COPY_KEY_CUT, COPY_KEY_NONE, MAX_CLIPBOARD_BYTES,
    MAX_UHID_OUTPUT_BYTES,
};
pub use track::{
    track_allow_auto_mirror, track_frame_status, track_next_epoch, track_next_suppress,
    TrackFrameEvent, TrackFrameParser, MAX_TRACK_PAYLOAD, TRACK_INCOMPLETE, TRACK_INVALID_HEX,
    TRACK_RESTART_EOF, TRACK_VALID_FRAME,
};
pub use vui::{
    parse_h264_sps_from_annexb, parse_hevc_profile_info, parse_hevc_sps_from_annexb,
    split_annexb_nalus, strip_emulation_prevention, vui_color_tag, ColorMatrix, ColorSpaceTag,
    HevcProfileInfo, VideoSpsInfo,
};
