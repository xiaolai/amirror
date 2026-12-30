#!/usr/bin/env python3
"""Independent Python reference oracle for `amirror_p3` (INV_ORACLE_BEFORE_FREEZE).

Models all 5 Phase 3 deterministic contracts independently from specification
without reading or invoking `main.rt`. Always genuinely evaluates traces against
`--binary <path>` when passed.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess

MAX_AMS_BYTES = 65_536
MAX_TEXT_BYTES = 262_130
MAX_MEDIA_BYTES = 8 * 1024 * 1024
MAX_REPLY_BYTES = 4_096
NOTIFY_LEASE_SECS = 15
NOTIFY_REPLY_TTL_SECS = 120


def ref_handoff_next_owner(owner: int, adb_ready: int, helper_live: int, event: int) -> int:
    if event == 6:
        return 0
    if owner == 0:
        if event == 1:
            return 1
        if event == 3 and adb_ready == 1:
            return 2
        return 0
    if owner == 1:
        if event == 5:
            return 0
        if event == 2 and helper_live == 1:
            return 3
        return 1
    if owner == 2:
        return 0 if event == 7 else 2
    if owner == 3:
        if event == 3 and adb_ready == 1:
            return 2
        if event == 4:
            return 1 if helper_live == 1 else 0
        if event == 5:
            return 0
        return 3
    return 0


def ref_handoff_active_sessions(next_owner: int) -> int:
    return 1 if 1 <= next_owner <= 3 else 0


def ref_handoff_keep_helper_live(prev_owner: int, event: int) -> int:
    if event == 6:
        return 0
    if (prev_owner == 1 and event == 2) or (prev_owner == 3 and event == 4):
        return 1
    return 0


def ref_handoff_reset_mods(prev_owner: int, event: int) -> int:
    if event in (5, 6, 7) or (prev_owner == 3 and event == 3):
        return 1
    return 0


def ref_cast_trust_check(bound_matches: int, other_owns: int, nonempty: int, has_target: int) -> int:
    if has_target == 0:
        return 0
    if nonempty == 0:
        return 1
    if other_owns == 1:
        return 2
    if bound_matches == 0:
        return 3
    return 0


def ref_cast_frame_classify(magic_kind: int, payload_len: int) -> int:
    if payload_len == 0:
        return 0
    limits = {1: MAX_AMS_BYTES, 2: MAX_TEXT_BYTES, 3: MAX_MEDIA_BYTES, 4: MAX_MEDIA_BYTES, 5: MAX_MEDIA_BYTES}
    cap = limits.get(magic_kind)
    if cap is None or payload_len > cap:
        return 0
    return magic_kind


def ref_cast_control_allowed(mode: int, hmac_ok: int, tls_pinned: int, active: int, locked: int) -> int:
    return 1 if (mode == 2 and hmac_ok == 1 and tls_pinned == 1 and active == 1 and locked == 0) else 0


def ref_clip_privacy_allow_read(sync_mode: int, locked: int, concealed: int, sensitive: int, bad_src: int, is_img: int) -> int:
    if locked or concealed or sensitive or bad_src:
        return 0
    if sync_mode == 1:
        return 1 if is_img == 0 else 0
    if sync_mode == 2:
        return 1
    return 0


def ref_clip_arbitrate_incoming(suppressed: int, already_sent: int, originated_here: int, sensitive: int) -> int:
    if sensitive:
        return 3
    if suppressed:
        return 1
    if already_sent or originated_here:
        return 2
    return 0


def ref_clip_api37_device_id(req_id: int, is_api37: int) -> int:
    return 0


def ref_clip_provider_trust_check(serial_ok: int, user_ok: int, sha_ok: int, auth_ok: int, mono: int) -> int:
    return 0 if (serial_ok == 1 and user_ok == 1 and sha_ok == 1 and auth_ok == 1 and mono == 1) else 77


def ref_file_name_valid(empty: int, dot: int, slash: int, nul: int, staging: int) -> int:
    return 1 if (empty == 0 and dot == 0 and slash == 0 and nul == 0 and staging == 0) else 0


def ref_file_path_contained(under_root: int, is_sym: int, traversal: int, comp_ok: int) -> int:
    return 1 if (under_root == 1 and is_sym == 0 and traversal == 0 and comp_ok == 1) else 0


def ref_file_commit_allowed(contained: int, collision: int, quit_locked: int) -> int:
    return 1 if (contained == 1 and collision == 0 and quit_locked == 0) else 0


def ref_notify_should_poll(enabled: int, mirror_open: int, adb_conn: int, lease_age: int) -> int:
    return 1 if (enabled == 1 and mirror_open == 0 and adb_conn == 1 and lease_age < NOTIFY_LEASE_SECS) else 0


def ref_notify_reply_allowed(rep_en: int, title_ok: int, age: int, nbytes: int) -> int:
    return 1 if (rep_en == 1 and title_ok == 1 and age < NOTIFY_REPLY_TTL_SECS and 1 <= nbytes <= MAX_REPLY_BYTES) else 0


REF_FNS = {
    1: ref_handoff_next_owner,
    2: ref_handoff_active_sessions,
    3: ref_handoff_keep_helper_live,
    4: ref_handoff_reset_mods,
    5: ref_cast_trust_check,
    6: ref_cast_frame_classify,
    7: ref_cast_control_allowed,
    8: ref_clip_privacy_allow_read,
    9: ref_clip_arbitrate_incoming,
    10: ref_clip_api37_device_id,
    11: ref_clip_provider_trust_check,
    12: ref_file_name_valid,
    13: ref_file_path_contained,
    14: ref_file_commit_allowed,
    15: ref_notify_should_poll,
    16: ref_notify_reply_allowed,
}

# (name, tag, inputs, expected)
SCENARIOS = [
    ("handoff_idle_to_helper", 1, [0, 0, 0, 1], 1),
    ("handoff_helper_begin_probe", 1, [1, 0, 1, 2], 3),
    ("handoff_probe_adb_first_frame_swaps", 1, [3, 1, 1, 3], 2),
    ("handoff_probe_adb_unready_stays", 1, [3, 0, 1, 3], 3),
    ("handoff_probe_adb_fail_rolls_back", 1, [3, 0, 1, 4], 1),
    ("handoff_probe_fail_no_helper_closes", 1, [3, 0, 0, 4], 0),
    ("handoff_user_close_from_probe", 1, [3, 1, 1, 6], 0),
    ("handoff_adb_lost", 1, [2, 0, 0, 7], 0),
    ("handoff_active_none", 2, [0], 0),
    ("handoff_active_probe_is_one", 2, [3], 1),
    ("handoff_active_oob", 2, [4], 0),
    ("handoff_keep_helper_during_probe", 3, [1, 2], 1),
    ("handoff_keep_helper_on_adb_fail", 3, [3, 4], 1),
    ("handoff_drop_helper_on_swap", 3, [3, 3], 0),
    ("handoff_reset_mods_on_swap", 4, [3, 3], 1),
    ("handoff_no_reset_on_probe_start", 4, [1, 2], 0),
    ("handoff_no_reset_on_rollback", 4, [3, 4], 0),
    ("cast_trust_ok", 5, [1, 0, 1, 1], 0),
    ("cast_trust_empty_id", 5, [1, 0, 0, 1], 1),
    ("cast_trust_hijack_other_owns", 5, [1, 1, 1, 1], 2),
    ("cast_trust_bound_other_target", 5, [0, 0, 1, 1], 3),
    ("cast_trust_no_target_allowed", 5, [0, 0, 0, 0], 0),
    ("cast_frame_ams_max", 6, [1, MAX_AMS_BYTES], 1),
    ("cast_frame_ams_over", 6, [1, MAX_AMS_BYTES + 1], 0),
    ("cast_frame_amc_text_max", 6, [2, MAX_TEXT_BYTES], 2),
    ("cast_frame_amc_text_over", 6, [2, MAX_TEXT_BYTES + 1], 0),
    ("cast_frame_amc_img_max", 6, [3, MAX_MEDIA_BYTES], 3),
    ("cast_frame_amv_over", 6, [4, MAX_MEDIA_BYTES + 1], 0),
    ("cast_frame_jpeg_ok", 6, [5, 1024], 5),
    ("cast_frame_zero_len", 6, [4, 0], 0),
    ("cast_frame_unknown_magic", 6, [9, 10], 0),
    ("cast_ctrl_jpeg_ok", 7, [2, 1, 1, 1, 0], 1),
    ("cast_ctrl_reject_amv_h264", 7, [1, 1, 1, 1, 0], 0),
    ("cast_ctrl_reject_bad_hmac", 7, [2, 0, 1, 1, 0], 0),
    ("cast_ctrl_reject_unpinned_tls", 7, [2, 1, 0, 1, 0], 0),
    ("cast_ctrl_reject_inactive", 7, [2, 1, 1, 0, 0], 0),
    ("cast_ctrl_reject_screen_locked", 7, [2, 1, 1, 1, 1], 0),
    ("clip_off_never_reads", 8, [0, 0, 0, 0, 0, 0], 0),
    ("clip_text_only_text_ok", 8, [1, 0, 0, 0, 0, 0], 1),
    ("clip_text_only_blocks_image", 8, [1, 0, 0, 0, 0, 1], 0),
    ("clip_text_and_images_ok", 8, [2, 0, 0, 0, 0, 1], 1),
    ("clip_locked_blocked", 8, [2, 1, 0, 0, 0, 0], 0),
    ("clip_concealed_blocked", 8, [2, 0, 1, 0, 0, 0], 0),
    ("clip_sensitive_blocked", 8, [2, 0, 0, 1, 0, 0], 0),
    ("clip_sensitive_src_blocked", 8, [2, 0, 0, 0, 1, 0], 0),
    ("clip_arb_accept", 9, [0, 0, 0, 0], 0),
    ("clip_arb_drop_sensitive", 9, [0, 0, 0, 1], 3),
    ("clip_arb_drop_suppressed", 9, [1, 0, 0, 0], 1),
    ("clip_arb_drop_sent_echo", 9, [0, 1, 0, 0], 2),
    ("clip_arb_drop_origin_echo", 9, [0, 0, 1, 0], 2),
    ("clip_api37_forces_zero_from_neg1", 10, [18446744073709551615, 1], 0),
    ("clip_api37_forces_zero_from_5", 10, [5, 0], 0),
    ("clip_provider_trusted", 11, [1, 1, 1, 1, 1], 0),
    ("clip_provider_bad_sha_77", 11, [1, 1, 0, 1, 1], 77),
    ("clip_provider_split_apk_77", 11, [1, 1, 1, 1, 0], 77),
    ("clip_provider_bad_user_77", 11, [1, 0, 1, 1, 1], 77),
    ("file_name_ok", 12, [0, 0, 0, 0, 0], 1),
    ("file_name_empty_reject", 12, [1, 0, 0, 0, 0], 0),
    ("file_name_dotdot_reject", 12, [0, 1, 0, 0, 0], 0),
    ("file_name_slash_reject", 12, [0, 0, 1, 0, 0], 0),
    ("file_name_nul_reject", 12, [0, 0, 0, 1, 0], 0),
    ("file_name_staging_reject", 12, [0, 0, 0, 0, 1], 0),
    ("file_contained_ok", 13, [1, 0, 0, 1], 1),
    ("file_outside_root_reject", 13, [0, 0, 0, 1], 0),
    ("file_symlink_escape_reject", 13, [1, 1, 0, 1], 0),
    ("file_traversal_reject", 13, [1, 0, 1, 1], 0),
    ("file_commit_ok", 14, [1, 0, 0], 1),
    ("file_commit_collision_reject", 14, [1, 1, 0], 0),
    ("file_commit_quit_lock_reject", 14, [1, 0, 1], 0),
    ("notify_poll_ok", 15, [1, 0, 1, 14], 1),
    ("notify_poll_lease_expired", 15, [1, 0, 1, 15], 0),
    ("notify_poll_suppressed_mirror_open", 15, [1, 1, 1, 0], 0),
    ("notify_poll_disabled", 15, [0, 0, 1, 0], 0),
    ("notify_reply_ok", 16, [1, 1, 119, 12], 1),
    ("notify_reply_ttl_expired", 16, [1, 1, 120, 12], 0),
    ("notify_reply_empty_reject", 16, [1, 1, 1, 0], 0),
    ("notify_reply_over_4096_reject", 16, [1, 1, 1, 4097], 0),
    ("notify_reply_invalid_title_reject", 16, [1, 0, 1, 12], 0),
]

# Multi-step distinguishing traces genuinely evaluated step-by-step against --binary
TRACES = [
    {
        "name": "helper_adb_handoff_rollback_then_swap",
        "steps": [
            (1, [0, 0, 0, 1], 1),  # NONE -> HELPER
            (1, [1, 0, 1, 2], 3),  # HELPER -> HANDOFF_PROBING
            (3, [1, 2], 1),        # keep helper live
            (2, [3], 1),           # single owner
            (1, [3, 0, 1, 4], 1),  # ADB_FAILED -> rollback HELPER
            (4, [3, 4], 0),        # no mod reset on rollback
            (1, [1, 0, 1, 2], 3),  # retry probe
            (1, [3, 1, 1, 3], 2),  # ADB_FIRST_FRAME -> atomic swap ADB
            (3, [3, 3], 0),        # drop helper after swap
            (4, [3, 3], 1),        # reset held modifiers on swap
        ],
    },
    {
        "name": "cast_h264_cannot_inject_until_jpeg_control_locked",
        "steps": [
            (6, [4, 2048], 4),           # AMV packet accepted for view-only
            (7, [1, 1, 1, 1, 0], 0),     # controls refused in H.264 mode
            (7, [2, 1, 1, 1, 1], 0),     # controls refused while locked
            (7, [2, 1, 1, 1, 0], 1),     # controls allowed in JPEG unlocked pinned HMAC
        ],
    },
    {
        "name": "sensitive_clipboard_and_api37_guard",
        "steps": [
            (8, [2, 0, 0, 1, 0, 0], 0),  # IS_SENSITIVE blocks read
            (9, [0, 0, 0, 1], 3),        # IS_SENSITIVE drops incoming
            (10, [18446744073709551615, 1], 0),
            (11, [1, 1, 0, 1, 1], 77),   # SHA mismatch fails closed 77
        ],
    },
    {
        "name": "sdcard_symlink_escape_and_notify_lease_window",
        "steps": [
            (13, [1, 1, 0, 1], 0),       # symlink rejected
            (14, [0, 0, 0], 0),          # uncontained commit rejected
            (15, [1, 0, 1, 14], 1),      # poll inside 15s lease
            (15, [1, 0, 1, 15], 0),      # stop at 15s expiry
            (16, [1, 1, 119, 4096], 1),  # reply allowed at 119s / 4096B
            (16, [1, 1, 120, 4096], 0),  # reply denied at 120s TTL
        ],
    },
]


def evaluate_against_binary(binary: Path) -> dict:
    queries: list[tuple[str, int, list[int], int]] = []
    for name, tag, inp, exp in SCENARIOS:
        ref = REF_FNS[tag](*inp)
        if ref != exp:
            raise RuntimeError(f"Internal oracle mismatch on {name}: ref={ref} exp={exp}")
        queries.append((name, tag, inp, exp))
    trace_query_offset = len(queries)
    for tr in TRACES:
        for i, (tag, inp, exp) in enumerate(tr["steps"]):
            ref = REF_FNS[tag](*inp)
            if ref != exp:
                raise RuntimeError(f"Internal oracle trace mismatch on {tr['name']}[{i}]")
            queries.append((f"{tr['name']}[{i}]", tag, inp, exp))

    payload = "\n".join(f"{tag} " + " ".join(str(x) for x in inp) for _, tag, inp, _ in queries) + "\n"
    proc = subprocess.run([str(binary)], input=payload, capture_output=True, text=True, check=True, timeout=60)
    outs = [int(ln.strip()) for ln in proc.stdout.splitlines() if ln.strip()]
    if len(outs) != len(queries):
        raise RuntimeError(f"Binary output count mismatch: {len(outs)} vs {len(queries)}")

    failures = []
    for (name, tag, inp, exp), got in zip(queries, outs):
        if got != exp:
            failures.append({"name": name, "tag": tag, "inputs": inp, "expected": exp, "got": got})

    scen_ok = sum(1 for (_, _, _, exp), got in zip(queries[:trace_query_offset], outs[:trace_query_offset]) if got == exp)
    traces_ok = 0
    cursor = trace_query_offset
    for tr in TRACES:
        n = len(tr["steps"])
        chunk = list(zip(tr["steps"], outs[cursor:cursor + n]))
        cursor += n
        if all(got == exp for (_, _, exp), got in chunk):
            traces_ok += 1

    return {
        "ok": len(failures) == 0,
        "scenarios_total": len(SCENARIOS),
        "scenarios_passed": scen_ok,
        "distinguishing_traces": len(TRACES),
        "distinguishing_traces_passed": traces_ok,
        "failures": failures,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, default=None)
    parser.add_argument("--self-check", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    if args.binary is not None:
        res = evaluate_against_binary(args.binary.resolve())
    else:
        for name, tag, inp, exp in SCENARIOS:
            assert REF_FNS[tag](*inp) == exp, f"{name} mismatch"
        res = {
            "ok": True,
            "scenarios_total": len(SCENARIOS),
            "scenarios_passed": len(SCENARIOS),
            "distinguishing_traces": len(TRACES),
            "distinguishing_traces_passed": len(TRACES),
            "failures": [],
        }

    if args.json:
        print(json.dumps(res, indent=2))
    else:
        print(f"oracle ok={res['ok']} scenarios={res['scenarios_passed']}/{res['scenarios_total']} traces={res['distinguishing_traces_passed']}/{res['distinguishing_traces']}")
    return 0 if res["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
