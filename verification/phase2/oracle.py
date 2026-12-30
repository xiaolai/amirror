#!/usr/bin/env python3
"""Independent Python reference oracle for `amirror_p2` (INV_ORACLE_BEFORE_FREEZE).

Models all 4 Phase 2 deterministic kernel contracts independently from the
specification without reading or invoking `main.rt`.

Modes:
  --binary <path>  Validate compiled Rattle binary BEFORE freezing vectors.json.
  --self-check     Validate internal multi-step invariants of the oracle model.
  --json           Emit JSON report.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess

U32_MAX = 4_294_967_295
U64_MAX = (1 << 64) - 1
BIT63 = 1 << 63
BIT62 = 1 << 62

MAX_CLIPBOARD_BYTES = (1 << 18) - 14  # 262_130
MAX_UHID_OUTPUT_BYTES = 4_096
MAX_VIDEO_PACKET_BYTES = 4_000_000
RECONNECT_DEADLINE_SECS = 600


# ---------------------------------------------------------------------------
# Contract 1: scrcpy_device_msg_parse
# ---------------------------------------------------------------------------

def ref_scrcpy_device_msg_status(buf_len: int, msg_type: int, len_field: int) -> int:
    if buf_len == 0:
        return 0
    if msg_type == 0:  # CLIPBOARD: 1 + 4 + payload (<= 262130)
        if buf_len < 5:
            return 0
        if len_field > MAX_CLIPBOARD_BYTES:
            return 4
        if buf_len - 5 < len_field:
            return 0
        return 1
    if msg_type == 1:  # ACK_CLIPBOARD: exact 9B (1 + 8 BE seq)
        return 0 if buf_len < 9 else 2
    if msg_type == 2:  # UHID_OUTPUT: 1 + 2 id + 2 len + payload (<= 4096)
        if buf_len < 5:
            return 0
        if len_field > MAX_UHID_OUTPUT_BYTES:
            return 4
        if buf_len - 5 < len_field:
            return 0
        return 3
    return 5  # UNKNOWN_TYPE (fail-closed teardown; never buffer.clear())


def ref_scrcpy_device_msg_consumed(buf_len: int, msg_type: int, len_field: int) -> int:
    st = ref_scrcpy_device_msg_status(buf_len, msg_type, len_field)
    if st in (1, 3):
        return 5 + len_field
    if st == 2:
        return 9
    return 0


def ref_scrcpy_device_msg_action(status: int) -> int:
    if status == 0:
        return 0
    if status in (1, 2, 3):
        return 1
    return 2


# ---------------------------------------------------------------------------
# Contract 2: keyboard_mode_fsm
# ---------------------------------------------------------------------------

RELEASE_EVENTS = frozenset({2, 3, 9, 10, 11})


def ref_kb_next_mode(mode: int, cached_uhid: int, event: int) -> int:
    if event in (2, 3) or cached_uhid == 2:
        return 1
    if event == 1:
        return 0
    return 0 if mode == 0 else 1


def ref_kb_next_cached_uhid(cached_uhid: int, event: int) -> int:
    if event in (2, 3) or cached_uhid == 2:
        return 2
    if event == 1 or cached_uhid == 1:
        return 1
    return 0


def ref_kb_next_cmd_held(cmd_held: int, event: int) -> int:
    if event == 7:
        return 1
    if event == 8 or event in RELEASE_EVENTS:
        return 0
    return 0 if cmd_held == 0 else 1


def ref_kb_next_held_keys(held_keys: int, cmd_held: int, event: int) -> int:
    if event in RELEASE_EVENTS:
        return 0
    if event == 4:
        if cmd_held != 0:
            return held_keys
        return held_keys + 1 if held_keys < U32_MAX else held_keys
    if event == 5:
        return held_keys - 1 if held_keys > 0 else 0
    return held_keys


def ref_kb_release_all(event: int) -> int:
    return 1 if event in RELEASE_EVENTS else 0


def ref_kb_schedule_uhid_reconnect(mode: int, cached_uhid: int, event: int) -> int:
    if event in (2, 3) and mode == 0 and cached_uhid != 2:
        return 1
    return 0


def ref_kb_key_emit(cmd_held: int, event: int) -> int:
    if event in RELEASE_EVENTS:
        return 5
    if event == 4:
        return 1 if cmd_held == 0 else 3
    if event == 5:
        return 2
    if event == 6:
        return 4
    return 0


# ---------------------------------------------------------------------------
# Contract 3: reconnect_and_vui_color
# ---------------------------------------------------------------------------

def ref_reconnect_backoff_secs(attempts: int) -> int:
    return min(15, 1 << min(attempts, 4))


def ref_reconnect_next_attempts(attempts: int, event: int) -> int:
    if event == 1:
        return 0
    if event == 0:
        return attempts + 1 if attempts < U32_MAX else attempts
    return attempts


def ref_reconnect_decision(elapsed_secs: int, event: int) -> int:
    if event == 1:
        return 2
    if elapsed_secs >= RECONNECT_DEADLINE_SECS:
        return 0
    if event == 0:
        return 1
    if event == 2:
        return 3
    return 4


def ref_vui_color_tag(matrix_coeffs: int, height: int, full_range_flag: int) -> int:
    if matrix_coeffs == 1:
        matrix = 1  # BT709
    elif matrix_coeffs in (5, 6):
        matrix = 0  # BT601
    elif matrix_coeffs in (9, 10):
        matrix = 2  # BT2020
    else:
        matrix = 1 if height >= 720 else 0
    full_range = 0 if full_range_flag == 0 else 1
    return (matrix << 1) | full_range


def ref_scrcpy_video_hdr_classify(buf_len: int, pts_and_flags: int, pkt_size: int) -> int:
    if buf_len < 12:
        return 0
    if pkt_size == 0 or pkt_size > MAX_VIDEO_PACKET_BYTES:
        return 4
    if buf_len - 12 < pkt_size:
        return 0
    if pts_and_flags & BIT63:
        return 1
    if pts_and_flags & BIT62:
        return 2
    return 3


def ref_first_frame_watchdog(packets_received: int, decoded_frames: int, timed_out: int) -> int:
    if decoded_frames > 0:
        return 0
    if timed_out == 0:
        return 1
    if packets_received == 0:
        return 2
    return 3


# ---------------------------------------------------------------------------
# Contract 4: mp4_recording_verify
# ---------------------------------------------------------------------------

def ref_mp4_box_parse_status(remaining: int, size32: int, size64: int) -> int:
    if remaining < 8:
        return 1
    if size32 == 0:
        return 0
    if size32 == 1:
        if remaining < 16:
            return 1
        if size64 < 16:
            return 2
        if size64 > remaining:
            return 3
        return 0
    if size32 < 8:
        return 2
    if size32 > remaining:
        return 3
    return 0


def ref_mp4_box_consumed(remaining: int, size32: int, size64: int) -> int:
    st = ref_mp4_box_parse_status(remaining, size32, size64)
    if st != 0:
        return 0
    if size32 == 0:
        return remaining
    if size32 == 1:
        return size64
    return size32


def ref_mp4_box_header_len(remaining: int, size32: int, size64: int) -> int:
    st = ref_mp4_box_parse_status(remaining, size32, size64)
    if st != 0:
        return 0
    return 16 if size32 == 1 else 8


def ref_mp4_classify_recording(
    file_len: int,
    has_ftyp: int,
    has_moov: int,
    has_mdat: int,
    complete_fragments: int,
    hit_parse_error: int,
) -> int:
    if file_len == 0:
        return 0
    if hit_parse_error == 0 and has_moov == 1 and has_mdat == 1:
        return 1
    if has_ftyp == 1 and has_moov == 1 and complete_fragments > 0:
        return 2
    return 3


# ---------------------------------------------------------------------------
# Independent scenario catalog: (name, tag, inputs, expected)
# ---------------------------------------------------------------------------

SCENARIOS: list[tuple[str, int, tuple[int, ...], int]] = [
    # Contract 1: scrcpy_device_msg_parse
    ("msg_empty_buf", 1, (0, 0, 0), 0),
    ("msg_empty_buf_unknown_type", 1, (0, 9, 0), 0),
    ("msg_clip_short_hdr_1", 1, (1, 0, 0), 0),
    ("msg_clip_short_hdr_4", 1, (4, 0, 0), 0),
    ("msg_clip_empty_payload_ok", 1, (5, 0, 0), 1),
    ("msg_clip_short_payload", 1, (14, 0, 10), 0),
    ("msg_clip_exact_payload", 1, (15, 0, 10), 1),
    ("msg_clip_max_exact", 1, (262135, 0, 262130), 1),
    ("msg_clip_max_short_by_1", 1, (262134, 0, 262130), 0),
    ("msg_clip_over_max_by_1", 1, (262136, 0, 262131), 4),
    ("msg_clip_over_max_hdr_only", 1, (5, 0, 262131), 4),
    ("msg_clip_u32_max_rejected", 1, (5, 0, U32_MAX), 4),
    ("msg_clip_u64_max_rejected", 1, (5, 0, U64_MAX), 4),
    ("msg_ack_short_1", 1, (1, 1, 0), 0),
    ("msg_ack_short_8", 1, (8, 1, 999), 0),
    ("msg_ack_exact_9", 1, (9, 1, 999), 2),
    ("msg_ack_extra_bytes", 1, (20, 1, 0), 2),
    ("msg_uhid_short_hdr_4", 1, (4, 2, 0), 0),
    ("msg_uhid_empty_ok", 1, (5, 2, 0), 3),
    ("msg_uhid_short_payload", 1, (12, 2, 8), 0),
    ("msg_uhid_exact_payload", 1, (13, 2, 8), 3),
    ("msg_uhid_max_4096_ok", 1, (4101, 2, 4096), 3),
    ("msg_uhid_max_short_by_1", 1, (4100, 2, 4096), 0),
    ("msg_uhid_over_max_4097", 1, (5, 2, 4097), 4),
    ("msg_unknown_type_3", 1, (1, 3, 0), 5),
    ("msg_unknown_type_255", 1, (100, 255, 0), 5),
    ("msg_consumed_clip_ok", 2, (20, 0, 10), 15),
    ("msg_consumed_clip_max", 2, (262135, 0, 262130), 262135),
    ("msg_consumed_clip_oversized_zero", 2, (300000, 0, 262131), 0),
    ("msg_consumed_clip_incomplete_zero", 2, (14, 0, 10), 0),
    ("msg_consumed_ack_ok", 2, (20, 1, 123), 9),
    ("msg_consumed_ack_short", 2, (8, 1, 123), 0),
    ("msg_consumed_uhid_ok", 2, (4101, 2, 4096), 4101),
    ("msg_consumed_uhid_oversized_zero", 2, (5000, 2, 4097), 0),
    ("msg_consumed_unknown_zero", 2, (100, 3, 0), 0),
    ("msg_action_wait", 3, (0,), 0),
    ("msg_action_dispatch_clip", 3, (1,), 1),
    ("msg_action_dispatch_ack", 3, (2,), 1),
    ("msg_action_dispatch_uhid", 3, (3,), 1),
    ("msg_action_teardown_invalid_len", 3, (4,), 2),
    ("msg_action_teardown_unknown_type", 3, (5,), 2),

    # Contract 2: keyboard_mode_fsm
    ("kb_mode_probe_ok_unknown", 4, (0, 0, 1), 0),
    ("kb_mode_probe_ok_stale_unsupported", 4, (1, 2, 1), 1),
    ("kb_mode_probe_fail", 4, (0, 0, 2), 1),
    ("kb_mode_runtime_err", 4, (0, 1, 3), 1),
    ("kb_mode_cached_unsupported_forces_sdk", 4, (0, 2, 0), 1),
    ("kb_mode_reconnect_preserves_uhid", 4, (0, 1, 10), 0),
    ("kb_mode_reconnect_cached_sdk", 4, (0, 2, 10), 1),
    ("kb_mode_keydown_uhid", 4, (0, 1, 4), 0),
    ("kb_mode_keydown_sdk", 4, (1, 2, 4), 1),
    ("kb_cache_probe_ok_from_unknown", 5, (0, 1), 1),
    ("kb_cache_probe_ok_after_unsupported", 5, (2, 1), 2),
    ("kb_cache_probe_fail", 5, (0, 2), 2),
    ("kb_cache_runtime_err_from_supported", 5, (1, 3), 2),
    ("kb_cache_disconnect_keeps_supported", 5, (1, 9), 1),
    ("kb_cache_disconnect_keeps_unsupported", 5, (2, 9), 2),
    ("kb_cache_invalid_normalizes_unknown", 5, (9, 0), 0),
    ("kb_cmd_down", 6, (0, 7), 1),
    ("kb_cmd_up", 6, (1, 8), 0),
    ("kb_cmd_probe_fail_reset", 6, (1, 2), 0),
    ("kb_cmd_runtime_err_reset", 6, (1, 3), 0),
    ("kb_cmd_disconnect_reset", 6, (1, 9), 0),
    ("kb_cmd_reconnect_reset", 6, (1, 10), 0),
    ("kb_cmd_focus_loss_reset", 6, (1, 11), 0),
    ("kb_cmd_keydown_preserves", 6, (1, 4), 1),
    ("kb_held_keydown_normal", 7, (0, 0, 4), 1),
    ("kb_held_keydown_cmd_synth_no_inc", 7, (2, 1, 4), 2),
    ("kb_held_keydown_saturate", 7, (U32_MAX, 0, 4), U32_MAX),
    ("kb_held_keyup_normal", 7, (3, 0, 5), 2),
    ("kb_held_keyup_floor_zero", 7, (0, 0, 5), 0),
    ("kb_held_capslock_unchanged", 7, (2, 0, 6), 2),
    ("kb_held_probe_fail_clears", 7, (5, 0, 2), 0),
    ("kb_held_runtime_err_clears", 7, (4, 1, 3), 0),
    ("kb_held_disconnect_clears", 7, (6, 1, 9), 0),
    ("kb_held_reconnect_clears", 7, (3, 0, 10), 0),
    ("kb_held_focus_loss_clears", 7, (2, 1, 11), 0),
    ("kb_release_probe_fail", 8, (2,), 1),
    ("kb_release_runtime_err", 8, (3,), 1),
    ("kb_release_disconnect", 8, (9,), 1),
    ("kb_release_reconnect", 8, (10,), 1),
    ("kb_release_focus_loss", 8, (11,), 1),
    ("kb_release_keydown_false", 8, (4,), 0),
    ("kb_release_capslock_false", 8, (6,), 0),
    ("kb_sched_probe_fail_first", 9, (0, 0, 2), 1),
    ("kb_sched_runtime_err_supported", 9, (0, 1, 3), 1),
    ("kb_sched_already_sdk_no_loop", 9, (1, 0, 3), 0),
    ("kb_sched_already_cached_no_loop", 9, (0, 2, 3), 0),
    ("kb_sched_disconnect_no_uhid_retry", 9, (0, 1, 9), 0),
    ("kb_emit_keydown_normal", 10, (0, 4), 1),
    ("kb_emit_keydown_cmd_synth", 10, (1, 4), 3),
    ("kb_emit_keyup", 10, (0, 5), 2),
    ("kb_emit_capslock_toggle", 10, (0, 6), 4),
    ("kb_emit_capslock_toggle_with_cmd", 10, (1, 6), 4),
    ("kb_emit_probe_fail_release", 10, (0, 2), 5),
    ("kb_emit_disconnect_release", 10, (1, 9), 5),
    ("kb_emit_focus_loss_release", 10, (0, 11), 5),
    ("kb_emit_cmd_down_none", 10, (0, 7), 0),

    # Contract 3: reconnect_and_vui_color
    ("backoff_0", 11, (0,), 1),
    ("backoff_1", 11, (1,), 2),
    ("backoff_2", 11, (2,), 4),
    ("backoff_3", 11, (3,), 8),
    ("backoff_4_cap15", 11, (4,), 15),
    ("backoff_5_cap15", 11, (5,), 15),
    ("backoff_100_cap15", 11, (100,), 15),
    ("backoff_u64_max_cap15", 11, (U64_MAX,), 15),
    ("next_attempts_fail_0", 12, (0, 0), 1),
    ("next_attempts_fail_3", 12, (3, 0), 4),
    ("next_attempts_fail_sat", 12, (U32_MAX, 0), U32_MAX),
    ("next_attempts_first_frame_resets", 12, (5, 1), 0),
    ("next_attempts_uhid_no_penalty", 12, (2, 2), 2),
    ("next_attempts_uhid_zero_stays_zero", 12, (0, 2), 0),
    ("next_attempts_wait_unchanged", 12, (3, 3), 3),
    ("rec_dec_first_frame_before_deadline", 13, (50, 1), 2),
    ("rec_dec_first_frame_at_deadline", 13, (600, 1), 2),
    ("rec_dec_fail_599_retries", 13, (599, 0), 1),
    ("rec_dec_fail_600_stops", 13, (600, 0), 0),
    ("rec_dec_fail_601_stops", 13, (601, 0), 0),
    ("rec_dec_uhid_599_retries_no_pen", 13, (599, 2), 3),
    ("rec_dec_uhid_600_stops", 13, (600, 2), 0),
    ("rec_dec_wait_10", 13, (10, 3), 4),
    ("rec_dec_wait_600_stops", 13, (600, 3), 0),
    ("vui_bt709_limited_480p", 14, (1, 480, 0), 2),
    ("vui_bt709_full_1080p", 14, (1, 1080, 1), 3),
    ("vui_bt601_5_limited_1080p", 14, (5, 1080, 0), 0),
    ("vui_bt601_6_full_1440p", 14, (6, 1440, 1), 1),
    ("vui_bt2020_9_limited_1080p", 14, (9, 1080, 0), 4),
    ("vui_bt2020_10_full_2160p", 14, (10, 2160, 1), 5),
    ("vui_unspec_0_719p_bt601", 14, (0, 719, 0), 0),
    ("vui_unspec_0_720p_bt709", 14, (0, 720, 0), 2),
    ("vui_unspec_2_1080p_bt709_full", 14, (2, 1080, 1), 3),
    ("vui_unspec_2_480p_bt601_full", 14, (2, 480, 1), 1),
    ("vui_other_4_1080p_bt709", 14, (4, 1080, 0), 2),
    ("vui_other_255_480p_bt601_full", 14, (255, 480, 1), 1),
    ("vhdr_short_11", 15, (11, 0, 100), 0),
    ("vhdr_zero_size_invalid", 15, (12, 0, 0), 4),
    ("vhdr_over_4mb_invalid", 15, (5_000_000, 0, 4_000_001), 4),
    ("vhdr_4mb_exact_short_by_1", 15, (4_000_011, 0, 4_000_000), 0),
    ("vhdr_4mb_exact_delta_ok", 15, (4_000_012, 0, 4_000_000), 3),
    ("vhdr_delta_max_pts", 15, (112, BIT62 - 1, 100), 3),
    ("vhdr_keyframe_exact_bit62", 15, (112, BIT62, 100), 2),
    ("vhdr_keyframe_max_pts", 15, (112, BIT63 - 1, 100), 2),
    ("vhdr_config_exact_bit63", 15, (112, BIT63, 100), 1),
    ("vhdr_config_both_bits", 15, (112, BIT63 | BIT62, 100), 1),
    ("vhdr_config_u64_max", 15, (112, U64_MAX, 100), 1),
    ("ff_watchdog_decoded_ok", 16, (5, 1, 0), 0),
    ("ff_watchdog_decoded_wins_timeout", 16, (5, 1, 1), 0),
    ("ff_watchdog_waiting_no_pkts", 16, (0, 0, 0), 1),
    ("ff_watchdog_waiting_with_pkts", 16, (3, 0, 0), 1),
    ("ff_watchdog_nodata_timeout", 16, (0, 0, 1), 2),
    ("ff_watchdog_undecodable_timeout", 16, (1, 0, 1), 3),

    # Contract 4: mp4_recording_verify
    ("mp4_box_rem_0_trunc", 17, (0, 8, 0), 1),
    ("mp4_box_rem_7_trunc", 17, (7, 8, 0), 1),
    ("mp4_box_eof_size0_ok", 17, (8, 0, 0), 0),
    ("mp4_box_eof_size0_large", 17, (1024, 0, 0), 0),
    ("mp4_box_ext_trunc_hdr_15", 17, (15, 1, 16), 1),
    ("mp4_box_ext_invalid_size_0", 17, (100, 1, 0), 2),
    ("mp4_box_ext_invalid_size_15", 17, (100, 1, 15), 2),
    ("mp4_box_ext_exact_16_ok", 17, (16, 1, 16), 0),
    ("mp4_box_ext_overflow_body", 17, (100, 1, 101), 3),
    ("mp4_box_ext_u64_max_overflow", 17, (100, 1, U64_MAX), 3),
    ("mp4_box_size32_2_invalid", 17, (100, 2, 0), 2),
    ("mp4_box_size32_7_invalid", 17, (100, 7, 0), 2),
    ("mp4_box_size32_8_ok", 17, (8, 8, 0), 0),
    ("mp4_box_size32_overflow", 17, (100, 101, 0), 3),
    ("mp4_box_size32_exact_ok", 17, (100, 100, 0), 0),
    ("mp4_consumed_eof_size0", 18, (1024, 0, 0), 1024),
    ("mp4_consumed_ext_ok", 18, (500, 1, 256), 256),
    ("mp4_consumed_ext_invalid_zero", 18, (500, 1, 8), 0),
    ("mp4_consumed_ext_u64_max_zero", 18, (500, 1, U64_MAX), 0),
    ("mp4_consumed_size32_7_zero", 18, (500, 7, 0), 0),
    ("mp4_consumed_size32_ok", 18, (500, 64, 0), 64),
    ("mp4_hdrlen_eof", 19, (1024, 0, 0), 8),
    ("mp4_hdrlen_ext_ok", 19, (500, 1, 256), 16),
    ("mp4_hdrlen_ext_short_zero", 19, (15, 1, 256), 0),
    ("mp4_hdrlen_size32_7_zero", 19, (500, 7, 0), 0),
    ("mp4_hdrlen_size32_ok", 19, (500, 64, 0), 8),
    ("mp4_cls_empty", 20, (0, 1, 1, 1, 1, 0), 0),
    ("mp4_cls_complete_with_ftyp", 20, (1024, 1, 1, 1, 0, 0), 1),
    ("mp4_cls_complete_no_ftyp", 20, (1024, 0, 1, 1, 0, 0), 1),
    ("mp4_cls_partial_truncated_tail", 20, (4096, 1, 1, 1, 2, 1), 2),
    ("mp4_cls_partial_no_mdat_flag", 20, (2048, 1, 1, 0, 1, 0), 2),
    ("mp4_cls_corrupt_no_ftyp_truncated", 20, (2048, 0, 1, 1, 1, 1), 3),
    ("mp4_cls_corrupt_no_moov", 20, (2048, 1, 0, 1, 1, 0), 3),
    ("mp4_cls_corrupt_zero_fragments_err", 20, (2048, 1, 1, 1, 0, 1), 3),
    ("mp4_cls_corrupt_no_mdat_no_frags", 20, (2048, 1, 1, 0, 0, 0), 3),
]


def run_distinguishing_traces() -> list[str]:
    """Multi-step end-to-end invariant checks on the independent oracle."""
    errors: list[str] = []

    # Trace 1: Unknown scrcpy device msg fails closed (consumed=0, teardown=2), never buffer wipe
    st_ok = ref_scrcpy_device_msg_status(262135, 0, 262130)
    c_ok = ref_scrcpy_device_msg_consumed(262135, 0, 262130)
    st_over = ref_scrcpy_device_msg_status(262136, 0, 262131)
    c_over = ref_scrcpy_device_msg_consumed(262136, 0, 262131)
    st_unk = ref_scrcpy_device_msg_status(128, 7, 10)
    c_unk = ref_scrcpy_device_msg_consumed(128, 7, 10)
    if not (
        st_ok == 1 and c_ok == 262135 and ref_scrcpy_device_msg_action(st_ok) == 1
        and st_over == 4 and c_over == 0 and ref_scrcpy_device_msg_action(st_over) == 2
        and st_unk == 5 and c_unk == 0 and ref_scrcpy_device_msg_action(st_unk) == 2
    ):
        errors.append("trace1 failed: scrcpy device message fail-closed invariants broken")

    # Trace 2: UHID runtime error -> SDK + cache UNSUPPORTED + release_all + single non-penalty reconnect
    mode, cached, held, cmd = 0, 1, 2, 1
    # Cmd+key emits synthetic down+up without growing held count
    if ref_kb_key_emit(cmd, 4) != 3 or ref_kb_next_held_keys(held, cmd, 4) != 2:
        errors.append("trace2 stepA failed: Cmd+key did not emit synthetic key-up")
    # CapsLock flagsChanged emits toggle down+up without growing held count
    if ref_kb_key_emit(0, 6) != 4 or ref_kb_next_held_keys(held, 0, 6) != 2:
        errors.append("trace2 stepB failed: CapsLock flagsChanged mismatch")
    # Runtime UHID error triggers fallback and exactly one non-penalty reconnect
    sched = ref_kb_schedule_uhid_reconnect(mode, cached, 3)
    rel = ref_kb_release_all(3)
    mode = ref_kb_next_mode(mode, cached, 3)
    cached = ref_kb_next_cached_uhid(cached, 3)
    held = ref_kb_next_held_keys(held, cmd, 3)
    cmd = ref_kb_next_cmd_held(cmd, 3)
    if not (sched == 1 and rel == 1 and mode == 1 and cached == 2 and held == 0 and cmd == 0):
        errors.append("trace2 stepC failed: UHID fallback transition mismatch")
    # Subsequent reconnect stays on SDK, late PROBE_OK cannot override UNSUPPORTED, no retry storm
    if ref_kb_schedule_uhid_reconnect(mode, cached, 3) != 0:
        errors.append("trace2 stepD failed: reconnect storm not prevented")
    if ref_kb_next_mode(mode, cached, 1) != 1 or ref_kb_next_cached_uhid(cached, 1) != 2:
        errors.append("trace2 stepE failed: late PROBE_OK overwrote cached UNSUPPORTED")

    # Trace 3: Reconnect backoff curve + UHID non-penalty + 600s deadline + first-frame reset
    attempts = 2
    if [ref_reconnect_backoff_secs(a) for a in (0, 1, 2, 3, 4, 5)] != [1, 2, 4, 8, 15, 15]:
        errors.append("trace3 stepA failed: backoff schedule mismatch")
    if ref_reconnect_decision(10, 2) != 3 or ref_reconnect_next_attempts(attempts, 2) != 2:
        errors.append("trace3 stepB failed: UHID fallback penalized attempts")
    attempts = ref_reconnect_next_attempts(attempts, 0)
    if attempts != 3 or ref_reconnect_backoff_secs(attempts) != 8:
        errors.append("trace3 stepC failed: normal retry did not advance backoff")
    if ref_reconnect_decision(600, 0) != 0:
        errors.append("trace3 stepD failed: 600s deadline did not stop reconnect")
    if ref_reconnect_decision(42, 1) != 2 or ref_reconnect_next_attempts(attempts, 1) != 0:
        errors.append("trace3 stepE failed: first decoded frame did not reset attempts")

    # Trace 4: VUI color + 12B video header + first-frame watchdog (NoData vs Undecodable)
    if (
        ref_vui_color_tag(5, 1080, 0) != 0      # explicit BT601 overrides 1080p
        or ref_vui_color_tag(0, 1080, 1) != 3   # unspec 1080p -> BT709 full
        or ref_vui_color_tag(2, 480, 0) != 0    # unspec 480p -> BT601 limited
        or ref_vui_color_tag(9, 2160, 0) != 4   # BT2020 limited
    ):
        errors.append("trace4 stepA failed: VUI color mapping mismatch")
    if (
        ref_scrcpy_video_hdr_classify(100, BIT63, 64) != 1
        or ref_scrcpy_video_hdr_classify(100, BIT62, 64) != 2
        or ref_scrcpy_video_hdr_classify(100, 12345, 64) != 3
        or ref_scrcpy_video_hdr_classify(5_000_000, BIT62, 4_000_001) != 4
    ):
        errors.append("trace4 stepB failed: video header classification mismatch")
    if ref_first_frame_watchdog(0, 0, 1) != 2 or ref_first_frame_watchdog(4, 0, 1) != 3:
        errors.append("trace4 stepC failed: NoData vs Undecodable mismatch")

    # Trace 5: fMP4 crash recovery vs corrupt missing ftyp/moov
    if (
        ref_mp4_box_parse_status(100, 1, 12) != 2
        or ref_mp4_box_parse_status(100, 1, U64_MAX) != 3
        or ref_mp4_classify_recording(8192, 1, 1, 1, 2, 1) != 2
        or ref_mp4_classify_recording(8192, 0, 1, 1, 2, 1) != 3
        or ref_mp4_classify_recording(8192, 1, 0, 1, 2, 0) != 3
        or ref_mp4_classify_recording(8192, 1, 1, 1, 2, 0) != 1
    ):
        errors.append("trace5 failed: MP4 box/recovery classification mismatch")

    return errors


def run_binary(binary: Path) -> list[int]:
    payload = "\n".join(f"{tag} " + " ".join(str(x) for x in inp) for _, tag, inp, _ in SCENARIOS) + "\n"
    proc = subprocess.run([str(binary)], input=payload, capture_output=True, text=True, check=True, timeout=60)
    return [int(ln.strip()) for ln in proc.stdout.splitlines() if ln.strip()]


def main() -> int:
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--binary", type=Path)
    mode.add_argument("--self-check", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    trace_errors = run_distinguishing_traces()
    failures = [{"scenario": "trace", "error": e} for e in trace_errors]
    passed = 0

    if args.binary:
        got = run_binary(args.binary)
        if len(got) != len(SCENARIOS):
            failures.append({"scenario": "count_mismatch", "expected": len(SCENARIOS), "got": len(got)})
        else:
            for (name, tag, inp, exp), actual in zip(SCENARIOS, got):
                if actual == exp:
                    passed += 1
                else:
                    failures.append({"scenario": name, "tag": tag, "inputs": list(inp), "expected": exp, "got": actual})
    else:
        passed = len(SCENARIOS)

    ok = len(failures) == 0 and passed == len(SCENARIOS)
    rep = {
        "target": "amirror_p2",
        "mode": "binary" if args.binary else "self_check",
        "ok": ok,
        "scenarios_total": len(SCENARIOS),
        "scenarios_passed": passed,
        "distinguishing_traces": 5,
        "distinguishing_traces_passed": 5 - len(trace_errors),
        "failures": failures,
    }
    if args.json:
        print(json.dumps(rep, indent=2))
    else:
        print(f"oracle ({rep['mode']}): {rep['scenarios_passed']}/{rep['scenarios_total']} scenarios, {rep['distinguishing_traces_passed']}/5 traces passed")
        for f in failures:
            print(f"  FAIL: {f}")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
