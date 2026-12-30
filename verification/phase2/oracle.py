#!/usr/bin/env python3
"""Independent Python reference oracle for `amirror_p2` (Rev 2, INV_ORACLE_BEFORE_FREEZE).

Models all 4 Phase 2 deterministic kernel contracts independently from the
specification without reading or invoking `main.rt`.

Modes:
  --binary <path>  Validate compiled Rattle binary BEFORE freezing vectors.json.
  --self-check     Evaluate ALL scenarios + distinguishing traces against reference functions.
  --json           Emit JSON report.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess

U32_MAX = 4_294_967_295
U64_MAX = (1 << 64) - 1
BIT63 = 1 << 63  # scrcpy-server 5.0.1 PACKET_FLAG_SESSION
BIT62 = 1 << 62  # scrcpy-server 5.0.1 PACKET_FLAG_CONFIG
BIT61 = 1 << 61  # scrcpy-server 5.0.1 PACKET_FLAG_KEY_FRAME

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
    if msg_type == 0:
        if buf_len < 5:
            return 0
        if len_field > MAX_CLIPBOARD_BYTES:
            return 4
        if buf_len - 5 < len_field:
            return 0
        return 1
    if msg_type == 1:
        return 0 if buf_len < 9 else 2
    if msg_type == 2:
        if buf_len < 5:
            return 0
        if len_field > MAX_UHID_OUTPUT_BYTES:
            return 4
        if buf_len - 5 < len_field:
            return 0
        return 3
    return 5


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
    return 1 if event in (2, 3) and mode == 0 and cached_uhid != 2 else 0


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
# Contract 3: reconnect_and_vui_color (exact scrcpy 5.0.1 Streamer.java flags)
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
        matrix = 1
    elif matrix_coeffs in (5, 6):
        matrix = 0
    elif matrix_coeffs in (9, 10):
        matrix = 2
    else:
        matrix = 1 if height >= 720 else 0
    full_range = 0 if full_range_flag == 0 else 1
    return (matrix << 1) | full_range


def ref_scrcpy_v5_video_hdr_classify(buf_len: int, pts_and_flags: int, pkt_size: int) -> int:
    if buf_len < 12:
        return 0
    if pts_and_flags & BIT63:
        return 1
    if pkt_size == 0 or pkt_size > MAX_VIDEO_PACKET_BYTES:
        return 5
    if buf_len - 12 < pkt_size:
        return 0
    if pts_and_flags & BIT62:
        return 2
    if pts_and_flags & BIT61:
        return 3
    return 4


def ref_first_frame_watchdog(packets_received: int, decoded_frames: int, timed_out: int) -> int:
    if decoded_frames > 0:
        return 0
    if timed_out == 0:
        return 1
    if packets_received == 0:
        return 2
    return 3


# ---------------------------------------------------------------------------
# Contract 4: mp4_recording_verify (including pending_moof at EOF)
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
    pending_moof: int,
    hit_parse_error: int,
) -> int:
    if file_len == 0:
        return 0
    if hit_parse_error == 0 and pending_moof == 0 and has_moov == 1 and has_mdat == 1:
        return 1
    if has_ftyp == 1 and has_moov == 1 and complete_fragments > 0:
        return 2
    return 3


DISPATCH = {
    1: ref_scrcpy_device_msg_status,
    2: ref_scrcpy_device_msg_consumed,
    3: ref_scrcpy_device_msg_action,
    4: ref_kb_next_mode,
    5: ref_kb_next_cached_uhid,
    6: ref_kb_next_cmd_held,
    7: ref_kb_next_held_keys,
    8: ref_kb_release_all,
    9: ref_kb_schedule_uhid_reconnect,
    10: ref_kb_key_emit,
    11: ref_reconnect_backoff_secs,
    12: ref_reconnect_next_attempts,
    13: ref_reconnect_decision,
    14: ref_vui_color_tag,
    15: ref_scrcpy_v5_video_hdr_classify,
    16: ref_first_frame_watchdog,
    17: ref_mp4_box_parse_status,
    18: ref_mp4_box_consumed,
    19: ref_mp4_box_header_len,
    20: ref_mp4_classify_recording,
}


SCENARIOS: list[tuple[str, int, tuple[int, ...], int]] = [
    # Contract 1
    ("msg_empty_buf", 1, (0, 0, 0), 0),
    ("msg_empty_buf_unknown_type", 1, (0, 9, 0), 0),
    ("msg_clip_short_hdr_4", 1, (4, 0, 0), 0),
    ("msg_clip_empty_payload_ok", 1, (5, 0, 0), 1),
    ("msg_clip_short_payload", 1, (14, 0, 10), 0),
    ("msg_clip_max_exact", 1, (262135, 0, 262130), 1),
    ("msg_clip_max_short_by_1", 1, (262134, 0, 262130), 0),
    ("msg_clip_over_max_by_1", 1, (262136, 0, 262131), 4),
    ("msg_clip_over_max_hdr_only", 1, (5, 0, 262131), 4),
    ("msg_clip_u64_max_rejected", 1, (5, 0, U64_MAX), 4),
    ("msg_ack_short_8", 1, (8, 1, 999), 0),
    ("msg_ack_exact_9", 1, (9, 1, 999), 2),
    ("msg_uhid_short_hdr_4", 1, (4, 2, 0), 0),
    ("msg_uhid_max_4096_ok", 1, (4101, 2, 4096), 3),
    ("msg_uhid_over_max_4097", 1, (5, 2, 4097), 4),
    ("msg_unknown_type_3", 1, (1, 3, 0), 5),
    ("msg_unknown_type_255", 1, (100, 255, 0), 5),
    ("msg_consumed_clip_ok", 2, (20, 0, 10), 15),
    ("msg_consumed_clip_max", 2, (262135, 0, 262130), 262135),
    ("msg_consumed_clip_oversized_zero", 2, (300000, 0, 262131), 0),
    ("msg_consumed_ack_ok", 2, (20, 1, 123), 9),
    ("msg_consumed_uhid_ok", 2, (4101, 2, 4096), 4101),
    ("msg_consumed_unknown_zero", 2, (100, 3, 0), 0),
    ("msg_action_wait", 3, (0,), 0),
    ("msg_action_dispatch_clip", 3, (1,), 1),
    ("msg_action_teardown_invalid_len", 3, (4,), 2),
    ("msg_action_teardown_unknown_type", 3, (5,), 2),

    # Contract 2
    ("kb_mode_probe_ok_unknown", 4, (0, 0, 1), 0),
    ("kb_mode_probe_ok_stale_unsupported", 4, (1, 2, 1), 1),
    ("kb_mode_probe_fail", 4, (0, 0, 2), 1),
    ("kb_mode_runtime_err", 4, (0, 1, 3), 1),
    ("kb_mode_reconnect_cached_sdk", 4, (0, 2, 10), 1),
    ("kb_cache_probe_ok_after_unsupported", 5, (2, 1), 2),
    ("kb_cache_runtime_err_from_supported", 5, (1, 3), 2),
    ("kb_cmd_down", 6, (0, 7), 1),
    ("kb_cmd_disconnect_reset", 6, (1, 9), 0),
    ("kb_cmd_focus_loss_reset", 6, (1, 11), 0),
    ("kb_held_keydown_normal", 7, (0, 0, 4), 1),
    ("kb_held_keydown_cmd_synth_no_inc", 7, (2, 1, 4), 2),
    ("kb_held_keydown_saturate", 7, (U32_MAX, 0, 4), U32_MAX),
    ("kb_held_keyup_floor_zero", 7, (0, 0, 5), 0),
    ("kb_held_disconnect_clears", 7, (6, 1, 9), 0),
    ("kb_release_probe_fail", 8, (2,), 1),
    ("kb_release_disconnect", 8, (9,), 1),
    ("kb_release_focus_loss", 8, (11,), 1),
    ("kb_release_keydown_false", 8, (4,), 0),
    ("kb_sched_runtime_err_supported", 9, (0, 1, 3), 1),
    ("kb_sched_already_cached_no_loop", 9, (0, 2, 3), 0),
    ("kb_emit_keydown_normal", 10, (0, 4), 1),
    ("kb_emit_keydown_cmd_synth", 10, (1, 4), 3),
    ("kb_emit_keyup", 10, (0, 5), 2),
    ("kb_emit_capslock_toggle", 10, (0, 6), 4),
    ("kb_emit_disconnect_release", 10, (1, 9), 5),

    # Contract 3: exact scrcpy 5.0.1 Streamer.java video header flags
    ("backoff_0", 11, (0,), 1),
    ("backoff_1", 11, (1,), 2),
    ("backoff_2", 11, (2,), 4),
    ("backoff_3", 11, (3,), 8),
    ("backoff_4_cap15", 11, (4,), 15),
    ("backoff_u64_max_cap15", 11, (U64_MAX,), 15),
    ("next_attempts_fail_0", 12, (0, 0), 1),
    ("next_attempts_fail_sat", 12, (U32_MAX, 0), U32_MAX),
    ("next_attempts_first_frame_resets", 12, (5, 1), 0),
    ("next_attempts_uhid_no_penalty", 12, (2, 2), 2),
    ("rec_dec_first_frame_at_deadline", 13, (600, 1), 2),
    ("rec_dec_fail_599_retries", 13, (599, 0), 1),
    ("rec_dec_fail_600_stops", 13, (600, 0), 0),
    ("rec_dec_uhid_599_retries_no_pen", 13, (599, 2), 3),
    ("rec_dec_uhid_600_stops", 13, (600, 2), 0),
    ("rec_dec_wait_10", 13, (10, 3), 4),
    ("vui_bt709_limited_480p", 14, (1, 480, 0), 2),
    ("vui_bt709_full_1080p", 14, (1, 1080, 1), 3),
    ("vui_bt601_5_limited_1080p", 14, (5, 1080, 0), 0),
    ("vui_bt601_6_full_1440p", 14, (6, 1440, 1), 1),
    ("vui_bt2020_9_limited_1080p", 14, (9, 1080, 0), 4),
    ("vui_bt2020_10_full_2160p", 14, (10, 2160, 1), 5),
    ("vui_unspec_0_719p_bt601", 14, (0, 719, 0), 0),
    ("vui_unspec_0_720p_bt709", 14, (0, 720, 0), 2),
    ("vui_unspec_2_1080p_bt709_full", 14, (2, 1080, 1), 3),
    ("vui_other_255_480p_bt601_full", 14, (255, 480, 1), 1),
    ("v5_hdr_short_11", 15, (11, 0, 100), 0),
    ("v5_hdr_session_meta_exact_12", 15, (12, BIT63, 2400), 1),
    ("v5_hdr_session_meta_ignores_size", 15, (12, BIT63 | 1, 0), 1),
    ("v5_hdr_zero_size_invalid", 15, (12, 0, 0), 5),
    ("v5_hdr_over_4mb_invalid", 15, (5_000_000, 0, 4_000_001), 5),
    ("v5_hdr_4mb_short_by_1", 15, (4_000_011, 0, 4_000_000), 0),
    ("v5_hdr_4mb_delta_ok", 15, (4_000_012, 0, 4_000_000), 4),
    ("v5_hdr_delta_max_pts", 15, (112, BIT61 - 1, 100), 4),
    ("v5_hdr_keyframe_exact_bit61", 15, (112, BIT61, 100), 3),
    ("v5_hdr_keyframe_max_pts", 15, (112, BIT62 - 1, 100), 3),
    ("v5_hdr_config_exact_bit62", 15, (112, BIT62, 100), 2),
    ("v5_hdr_config_and_keyframe", 15, (112, BIT62 | BIT61, 100), 2),
    ("v5_hdr_session_overrides_config", 15, (12, BIT63 | BIT62, 0), 1),
    ("ff_watchdog_decoded_wins_timeout", 16, (5, 1, 1), 0),
    ("ff_watchdog_waiting", 16, (3, 0, 0), 1),
    ("ff_watchdog_nodata_timeout", 16, (0, 0, 1), 2),
    ("ff_watchdog_undecodable_timeout", 16, (1, 0, 1), 3),

    # Contract 4 (7-arg mp4_classify_recording with pending_moof)
    ("mp4_box_rem_7_trunc", 17, (7, 8, 0), 1),
    ("mp4_box_eof_size0_ok", 17, (1024, 0, 0), 0),
    ("mp4_box_ext_trunc_hdr_15", 17, (15, 1, 16), 1),
    ("mp4_box_ext_invalid_size_15", 17, (100, 1, 15), 2),
    ("mp4_box_ext_u64_max_overflow", 17, (100, 1, U64_MAX), 3),
    ("mp4_box_size32_7_invalid", 17, (100, 7, 0), 2),
    ("mp4_box_size32_8_ok", 17, (8, 8, 0), 0),
    ("mp4_box_size32_overflow", 17, (100, 101, 0), 3),
    ("mp4_consumed_eof_size0", 18, (1024, 0, 0), 1024),
    ("mp4_consumed_ext_ok", 18, (500, 1, 256), 256),
    ("mp4_consumed_ext_u64_max_zero", 18, (500, 1, U64_MAX), 0),
    ("mp4_hdrlen_ext_ok", 19, (500, 1, 256), 16),
    ("mp4_hdrlen_size32_ok", 19, (500, 64, 0), 8),
    ("mp4_cls_empty", 20, (0, 1, 1, 1, 1, 0, 0), 0),
    ("mp4_cls_complete_with_ftyp", 20, (1024, 1, 1, 1, 1, 0, 0), 1),
    ("mp4_cls_complete_no_ftyp", 20, (1024, 0, 1, 1, 0, 0, 0), 1),
    ("mp4_cls_pending_moof_clean_eof_partial", 20, (4096, 1, 1, 1, 1, 1, 0), 2),
    ("mp4_cls_pending_moof_no_complete_frag_corrupt", 20, (4096, 1, 1, 0, 0, 1, 0), 3),
    ("mp4_cls_pending_moof_no_ftyp_corrupt", 20, (4096, 0, 1, 1, 1, 1, 0), 3),
    ("mp4_cls_partial_truncated_tail", 20, (4096, 1, 1, 1, 2, 0, 1), 2),
    ("mp4_cls_corrupt_no_moov", 20, (2048, 1, 0, 1, 1, 0, 0), 3),
    ("mp4_cls_corrupt_zero_fragments_err", 20, (2048, 1, 1, 1, 0, 0, 1), 3),
]


def run_distinguishing_traces(eval_batch=None) -> list[str]:
    errors: list[str] = []
    if eval_batch is None:
        def eval_batch(queries: list[tuple[int, tuple[int, ...]]]) -> list[int]:
            return [DISPATCH[tag](*inp) for tag, inp in queries]

    trace_queries: list[tuple[int, tuple[int, ...]]] = [
        # trace 1
        (1, (262135, 0, 262130)),
        (2, (262135, 0, 262130)),
        (1, (262136, 0, 262131)),
        (2, (262136, 0, 262131)),
        (1, (128, 7, 10)),
        (3, (5,)),
        # trace 2
        (10, (1, 4)),
        (7, (2, 1, 4)),
        (9, (0, 1, 3)),
        (4, (0, 1, 3)),
        (5, (1, 3)),
        (9, (1, 2, 3)),
        # trace 3
        (11, (0,)), (11, (1,)), (11, (2,)), (11, (3,)), (11, (4,)), (11, (5,)),
        (12, (2, 2)),
        (13, (600, 0)),
        # trace 4
        (15, (12, BIT63, 2400)),
        (15, (100, BIT62, 64)),
        (15, (100, BIT61, 64)),
        (15, (100, 12345, 64)),
        (15, (5_000_000, BIT61, 4_000_001)),
        (16, (0, 0, 1)),
        (16, (4, 0, 1)),
        # trace 5
        (20, (8192, 1, 1, 1, 1, 1, 0)),
        (20, (8192, 1, 1, 0, 0, 1, 0)),
        (20, (8192, 1, 1, 1, 1, 0, 0)),
    ]
    try:
        vals = eval_batch(trace_queries)
    except Exception as exc:
        return [f"trace1..5 execution error: {exc}"] * 5
    if len(vals) != len(trace_queries):
        return [f"trace count mismatch: expected {len(trace_queries)}, got {len(vals)}"] * 5

    if vals[0:6] != [1, 262135, 4, 0, 5, 2]:
        errors.append("trace1 failed: device msg fail-closed")
    if vals[6:12] != [3, 2, 1, 1, 2, 0]:
        errors.append("trace2 failed: uhid fallback hygiene")
    if vals[12:20] != [1, 2, 4, 8, 15, 15, 2, 0]:
        errors.append("trace3 failed: reconnect backoff/deadline")
    if vals[20:27] != [1, 2, 3, 4, 5, 2, 3]:
        errors.append("trace4 failed: scrcpy v5 video hdr / watchdog")
    if vals[27:30] != [2, 3, 1]:
        errors.append("trace5 failed: pending_moof EOF classification")
    return errors


def run_queries_binary(binary: Path, queries: list[tuple[int, tuple[int, ...]]]) -> list[int]:
    payload = "\n".join(f"{tag} " + " ".join(str(x) for x in inp) for tag, inp in queries) + "\n"
    proc = subprocess.run([str(binary)], input=payload, capture_output=True, text=True, check=True, timeout=60)
    return [int(ln.strip()) for ln in proc.stdout.splitlines() if ln.strip()]


def run_binary(binary: Path) -> list[int]:
    return run_queries_binary(binary, [(tag, inp) for _, tag, inp, _ in SCENARIOS])


def main() -> int:
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--binary", type=Path)
    mode.add_argument("--self-check", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    if args.binary:
        trace_errors = run_distinguishing_traces(lambda qs: run_queries_binary(args.binary, qs))
    else:
        trace_errors = run_distinguishing_traces()
    failures = [{"scenario": "trace", "error": e} for e in trace_errors]
    passed = 0

    if args.binary:
        try:
            got = run_binary(args.binary)
        except Exception as exc:
            got = []
            failures.append({"scenario": "binary_exec", "error": str(exc)})
        if not got and not failures:
            failures.append({"scenario": "count_mismatch", "expected": len(SCENARIOS), "got": 0})
        elif got and len(got) != len(SCENARIOS):
            failures.append({"scenario": "count_mismatch", "expected": len(SCENARIOS), "got": len(got)})
        elif got:
            for (name, tag, inp, exp), actual in zip(SCENARIOS, got):
                if actual == exp:
                    passed += 1
                else:
                    failures.append({"scenario": name, "tag": tag, "inputs": list(inp), "expected": exp, "got": actual})
    else:
        for name, tag, inp, exp in SCENARIOS:
            actual = DISPATCH[tag](*inp)
            if actual == exp:
                passed += 1
            else:
                failures.append({"scenario": name, "tag": tag, "inputs": list(inp), "expected": exp, "got": actual})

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
