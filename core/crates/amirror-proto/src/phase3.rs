//! Pure deterministic Phase 3 contracts matching `verification/phase3/rattle/amirror_p3/src/main.rt`.
//! Zero OS I/O, zero external dependencies.

pub const HANDOFF_OWNER_NONE: u64 = 0;
pub const HANDOFF_OWNER_HELPER: u64 = 1;
pub const HANDOFF_OWNER_ADB: u64 = 2;
pub const HANDOFF_OWNER_PROBING: u64 = 3;

pub const HANDOFF_EVENT_NOOP: u64 = 0;
pub const HANDOFF_EVENT_HELPER_CONNECTED: u64 = 1;
pub const HANDOFF_EVENT_ADB_BEGIN_PROBE: u64 = 2;
pub const HANDOFF_EVENT_ADB_FIRST_FRAME: u64 = 3;
pub const HANDOFF_EVENT_ADB_FAILED: u64 = 4;
pub const HANDOFF_EVENT_HELPER_LOST: u64 = 5;
pub const HANDOFF_EVENT_USER_CLOSE: u64 = 6;
pub const HANDOFF_EVENT_ADB_LOST: u64 = 7;

pub const CAST_TRUST_ALLOWED: u64 = 0;
pub const CAST_TRUST_EMPTY_ID: u64 = 1;
pub const CAST_TRUST_HIJACK_OTHER_OWNS: u64 = 2;
pub const CAST_TRUST_BOUND_OTHER_TARGET: u64 = 3;

pub const CAST_MAGIC_UNKNOWN: u64 = 0;
pub const CAST_MAGIC_AMS: u64 = 1;
pub const CAST_MAGIC_AMC_TEXT: u64 = 2;
pub const CAST_MAGIC_AMC_IMAGE: u64 = 3;
pub const CAST_MAGIC_AMV: u64 = 4;
pub const CAST_MAGIC_JPEG_CTRL: u64 = 5;

pub const CAST_MODE_NONE: u64 = 0;
pub const CAST_MODE_AMV_H264_VIEW_ONLY: u64 = 1;
pub const CAST_MODE_JPEG_25FPS_CONTROL: u64 = 2;

pub const CAST_MAX_AMS_BYTES: u64 = 65_536;
pub const CAST_MAX_TEXT_BYTES: u64 = 262_130;
pub const CAST_MAX_MEDIA_BYTES: u64 = 8 * 1024 * 1024;

pub const CLIP_SYNC_OFF: u64 = 0;
pub const CLIP_SYNC_TEXT_ONLY: u64 = 1;
pub const CLIP_SYNC_TEXT_AND_IMAGES: u64 = 2;

pub const CLIP_ARB_ACCEPT: u64 = 0;
pub const CLIP_ARB_DROP_SUPPRESSED: u64 = 1;
pub const CLIP_ARB_DROP_ECHO: u64 = 2;
pub const CLIP_ARB_DROP_SENSITIVE: u64 = 3;

pub const PROVIDER_TRUST_OK: u64 = 0;
pub const PROVIDER_TRUST_MISMATCH_EXIT: u64 = 77;

pub const NOTIFY_LEASE_SECS: u64 = 15;
pub const NOTIFY_REPLY_TTL_SECS: u64 = 120;
pub const NOTIFY_MAX_REPLY_BYTES: u64 = 4_096;

pub fn handoff_next_owner(owner: u64, adb_ready: u64, helper_live: u64, event: u64) -> u64 {
    if event == 6 {
        return 0;
    }
    match owner {
        0 => {
            if event == 1 {
                1
            } else if event == 3 && adb_ready == 1 {
                2
            } else {
                0
            }
        }
        1 => {
            if event == 5 {
                0
            } else if event == 2 && helper_live == 1 {
                3
            } else {
                1
            }
        }
        2 => {
            if event == 7 {
                0
            } else {
                2
            }
        }
        3 => match event {
            3 if adb_ready == 1 => 2,
            4 => u64::from(helper_live == 1),
            5 => 0,
            _ => 3,
        },
        _ => 0,
    }
}

pub fn handoff_active_sessions(next_owner: u64) -> u64 {
    if (1..=3).contains(&next_owner) {
        1
    } else {
        0
    }
}

pub fn handoff_keep_helper_live(prev_owner: u64, event: u64) -> u64 {
    if event == 6 {
        return 0;
    }
    u64::from((prev_owner == 1 && event == 2) || (prev_owner == 3 && event == 4))
}

pub fn handoff_reset_mods(prev_owner: u64, event: u64) -> u64 {
    if matches!(event, 5..=7) || (prev_owner == 3 && event == 3) {
        1
    } else {
        0
    }
}

pub fn cast_trust_check(
    bound_matches_target: u64,
    other_owns_target: u64,
    device_id_nonempty: u64,
    has_target: u64,
) -> u64 {
    if has_target == 0 {
        return 0;
    }
    if device_id_nonempty == 0 {
        return 1;
    }
    if other_owns_target == 1 {
        return 2;
    }
    if bound_matches_target == 0 {
        return 3;
    }
    0
}

pub fn cast_frame_classify(magic_kind: u64, payload_len: u64) -> u64 {
    if payload_len == 0 {
        return 0;
    }
    match magic_kind {
        1 if payload_len <= CAST_MAX_AMS_BYTES => 1,
        2 if payload_len <= CAST_MAX_TEXT_BYTES => 2,
        3 if payload_len <= CAST_MAX_MEDIA_BYTES => 3,
        4 if payload_len <= CAST_MAX_MEDIA_BYTES => 4,
        5 if payload_len <= CAST_MAX_MEDIA_BYTES => 5,
        _ => 0,
    }
}

pub fn cast_control_allowed(
    transport_mode: u64,
    hmac_ok: u64,
    tls_pinned: u64,
    controls_active: u64,
    screen_locked: u64,
) -> u64 {
    u64::from(
        transport_mode == 2 && hmac_ok == 1 && tls_pinned == 1 && controls_active == 1 && screen_locked == 0,
    )
}

pub fn clip_privacy_allow_read(
    sync_mode: u64,
    is_screen_locked: u64,
    is_concealed: u64,
    is_sensitive: u64,
    sensitive_source: u64,
    is_image: u64,
) -> u64 {
    if is_screen_locked != 0 || is_concealed != 0 || is_sensitive != 0 || sensitive_source != 0 {
        return 0;
    }
    match sync_mode {
        0 => 0,
        1 => u64::from(is_image == 0),
        2 => 1,
        _ => 0,
    }
}

pub fn clip_arbitrate_incoming(
    suppressed: u64,
    already_sent: u64,
    originated_here: u64,
    is_sensitive: u64,
) -> u64 {
    if is_sensitive != 0 {
        3
    } else if suppressed != 0 {
        1
    } else if already_sent != 0 || originated_here != 0 {
        2
    } else {
        0
    }
}

pub fn clip_api37_device_id(_requested_device_id: u64, _is_api37_plus: u64) -> u64 {
    // Android 17 (API 37) IClipboard requires DEFAULT_DEVICE_ID = 0, never -1.
    0
}

pub fn clip_provider_trust_check(
    serial_ok: u64,
    user_ok: u64,
    sha_ok: u64,
    authority_ok: u64,
    monolithic_base: u64,
) -> u64 {
    if serial_ok == 1 && user_ok == 1 && sha_ok == 1 && authority_ok == 1 && monolithic_base == 1 {
        0
    } else {
        77
    }
}

pub fn file_name_valid(
    is_empty: u64,
    is_dot_or_dotdot: u64,
    has_slash: u64,
    has_nul: u64,
    is_staging_prefix: u64,
) -> u64 {
    u64::from(
        is_empty == 0 && is_dot_or_dotdot == 0 && has_slash == 0 && has_nul == 0 && is_staging_prefix == 0,
    )
}

pub fn file_path_contained(
    resolved_under_root: u64,
    is_symlink: u64,
    has_traversal: u64,
    component_valid: u64,
) -> u64 {
    u64::from(
        resolved_under_root == 1 && is_symlink == 0 && has_traversal == 0 && component_valid == 1,
    )
}

pub fn file_commit_allowed(contained: u64, dest_collision: u64, quit_locked: u64) -> u64 {
    u64::from(contained == 1 && dest_collision == 0 && quit_locked == 0)
}

pub fn notify_should_poll(
    enabled: u64,
    mirror_open: u64,
    adb_connected: u64,
    lease_age_secs: u64,
) -> u64 {
    u64::from(enabled == 1 && mirror_open == 0 && adb_connected == 1 && lease_age_secs < 15)
}

pub fn notify_reply_allowed(
    replies_enabled: u64,
    title_valid: u64,
    token_age_secs: u64,
    byte_len: u64,
) -> u64 {
    u64::from(
        replies_enabled == 1 && title_valid == 1 && token_age_secs < 120 && (1..=4096).contains(&byte_len),
    )
}
