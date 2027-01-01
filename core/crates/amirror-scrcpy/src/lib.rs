//! Direct `scrcpy-server` 5.0.1 engine for `aMirror` v2 (`amirror-scrcpy`).
//!
//! Replaces `scrcpy-hosted` (SDL3/dav1d/FFmpeg GPU->CPU readback) and `send-text.pl`.

pub mod audio;
pub mod config;
pub mod session;
pub mod sha256;

pub use audio::{
    active_audio_codec, audio_support_status, opus_support_status, push_raw_pcm_i16le,
    push_raw_pcm_i16le_with, AudioCodecKind, AudioStatus, OpusRingDecoder, CODEC_ID_OPUS,
    CODEC_ID_RAW,
};
pub use config::{
    build_am_start_args, build_am_start_args_with_category, build_am_start_package_args,
    build_kill_remote_scrcpy_script, build_resolve_activity_args, is_valid_android_component,
    is_valid_android_package, is_valid_camera_size, is_valid_scid_hex,
    parse_active_builtin_display, parse_launcher_component, parse_phone_posture,
    parse_virtual_display_id, shell_single_quote, CameraFacingArg, LiveScidGuard, LiveScidSet,
    PhonePosture, ServerLaunchConfig, VideoCodecArg, VideoSourceArg, VirtualDisplaySpec,
    MAX_CAMERA_SIZE, MAX_SCRCPY_BITRATE, MAX_SCRCPY_FPS, MAX_SCRCPY_SIZE, MIN_SCRCPY_BITRATE,
    PINNED_SCRCPY_SERVER_SHA256, PINNED_SCRCPY_SERVER_VERSION, WATCHDOG_HEARTBEAT_INTERVAL_SECS,
    WATCHDOG_HEARTBEAT_PAYLOAD, WATCHDOG_TIMEOUT_SECS,
};
pub use session::{
    encode_text_commit_frames, is_direct_inject_text_safe, run_device_msg_reader, run_video_reader,
    run_video_reader_with_watchdog, split_control_stream, ControlReaderHalf, ControlWriterHandle,
    DeviceReaderExit, RecordingEvent, RecordingSink, StreamCodec, VideoFrameMeta, VideoReaderExit,
    CODEC_ID_H264, CODEC_ID_H265, MAX_DIRECT_INJECT_TEXT_BYTES, VIDEO_FLAG_CONFIG,
    VIDEO_FLAG_KEYFRAME,
};
pub use sha256::{file_sha256_hex, sha256_hex, verify_file_sha256, Sha256};
