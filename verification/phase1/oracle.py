#!/usr/bin/env python3
"""Independent Python reference oracle for `amirror_p1` (INV_ORACLE_BEFORE_FREEZE).

Models all 4 Phase 1 deterministic kernel contracts independently from the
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
import sys

U32_MAX = 4_294_967_295
U64_MAX = (1 << 64) - 1
MAX_TRACK_PAYLOAD = 65_535
ZOOM_STEPS_PM = (250, 330, 500, 670, 750, 1000, 1250, 1500, 2000)


# ---------------------------------------------------------------------------
# Contract 1: track_frame_and_epoch
# ---------------------------------------------------------------------------

def ref_track_frame_status(buf_len: int, header_valid: int, payload_len: int, eof_or_restart: int) -> int:
    if eof_or_restart != 0:
        return 3
    if buf_len < 4:
        return 0
    if header_valid != 1 or payload_len > MAX_TRACK_PAYLOAD:
        return 2
    if buf_len - 4 < payload_len:
        return 0
    return 1


def ref_track_next_epoch(status: int, prev_dev: int, frame_dev: int, epoch: int) -> int:
    if status == 0:
        return epoch
    if status == 1:
        if prev_dev > 0 and frame_dev == 0:
            return min(U32_MAX, epoch + 1) if epoch < U32_MAX else epoch
        return epoch
    return min(U32_MAX, epoch + 1) if epoch < U32_MAX else epoch


def ref_track_next_suppress(status: int, prev_dev: int, frame_dev: int, prev_suppress: int) -> int:
    if status == 0:
        return 1 if prev_suppress != 0 else 0
    if status == 1:
        if prev_dev > 0 and frame_dev == 0:
            return 1
        if prev_suppress != 0:
            return 0 if frame_dev > 0 else 1
        return 0
    return 1


def ref_track_allow_auto_mirror(status: int, prev_dev: int, frame_dev: int, prev_suppress: int) -> int:
    if status != 1 or prev_suppress != 0:
        return 0
    return 1 if frame_dev > prev_dev else 0


# ---------------------------------------------------------------------------
# Contract 2: dedup_and_route
# ---------------------------------------------------------------------------

def ref_dedup_select_transport(
    same_serial: int,
    a_online: int,
    a_is_usb: int,
    a_active: int,
    a_pinned: int,
    b_online: int,
    b_is_usb: int,
    b_active: int,
    b_pinned: int,
) -> int:
    if same_serial != 1:
        return 0
    if a_online != 1 and b_online != 1:
        return 3
    if a_online != 1:
        return 2
    if b_online != 1:
        return 1
    if (a_active == 1) != (b_active == 1):
        return 1 if a_active == 1 else 2
    if (a_pinned == 1) != (b_pinned == 1):
        return 1 if a_pinned == 1 else 2
    if (a_is_usb == 1) != (b_is_usb == 1):
        return 1 if a_is_usb == 1 else 2
    return 1


def ref_route_select_pair(iface_a: int, ip_a: int, iface_b: int, ip_b: int) -> int:
    a_ok = iface_a == 1 and ip_a == 1
    b_ok = iface_b == 1 and ip_b == 1
    if a_ok:
        return 1
    if b_ok:
        return 2
    return 0


# ---------------------------------------------------------------------------
# Contract 3: reverse_cleanup_decision
# ---------------------------------------------------------------------------

def ref_reverse_cleanup_decision(
    is_scrcpy: int,
    has_am_prefix: int,
    valid_suffix: int,
    same_scope: int,
    in_live: int,
) -> int:
    if is_scrcpy != 1:
        return 0
    if has_am_prefix != 1:
        return 1
    if valid_suffix != 1:
        return 2
    if same_scope != 1:
        return 3
    if in_live != 0:
        return 4
    return 5


# ---------------------------------------------------------------------------
# Contract 4: zoom_step_and_clamp + fold_parity_width
# ---------------------------------------------------------------------------

def ref_zoom_next_step(direction: int, current_pm: int) -> int:
    if direction == 1:
        for s in ZOOM_STEPS_PM:
            if s > current_pm + 5:
                return s
        return ZOOM_STEPS_PM[-1]
    for s in reversed(ZOOM_STEPS_PM):
        if s + 5 < current_pm:
            return s
    return ZOOM_STEPS_PM[0]


def ref_zoom_step_accepted(
    direction: int,
    cand_long: int,
    cur_long: int,
    min_long: int,
    max_long: int,
) -> int:
    if max_long < min_long or cand_long < min_long or cand_long > max_long:
        return 0
    if direction == 1:
        if cand_long <= cur_long:
            return 0
        return 1 if (cand_long - cur_long >= 16 or cand_long == max_long) else 0
    if cand_long >= cur_long:
        return 0
    return 1 if (cur_long - cand_long >= 16 or cand_long == min_long) else 0


def ref_zoom_effective_short_floor(avail_short: int, toolbar_min_short: int) -> int:
    return min(avail_short, max(180, toolbar_min_short))


def ref_zoom_clamp_axis_origin(desired: int, win_size: int, vis_min: int, vis_len: int) -> int:
    if vis_len <= win_size or desired < vis_min:
        return vis_min
    slack = vis_len - win_size
    if desired - vis_min > slack:
        if slack > U64_MAX - vis_min:
            return vis_min
        return vis_min + slack
    return desired


def ref_zoom_clamp_content_height(proposed_h: int, chrome_h: int, vis_h: int) -> int:
    if vis_h <= chrome_h:
        return 0
    return min(proposed_h, vis_h - chrome_h)


def ref_fold_parity_width(
    avail_w: int,
    avail_h: int,
    inner_px_w: int,
    inner_px_h: int,
    inner_in_w_milli: int,
    cur_px_w: int,
    cur_px_h: int,
    cur_in_w_milli: int,
    saved_scale_milli: int,
) -> int:
    vals = (avail_w, avail_h, inner_px_w, inner_px_h, inner_in_w_milli, cur_px_w, cur_px_h, cur_in_w_milli)
    if any(v == 0 or v > 65_535 for v in vals) or saved_scale_milli > 65_535_000:
        return 0
    inner_fit = min(inner_px_w, avail_w, (avail_h * inner_px_w) // inner_px_h)
    target = (
        (saved_scale_milli * cur_in_w_milli) // 1_000_000
        if saved_scale_milli > 0
        else (inner_fit * cur_in_w_milli) // inner_in_w_milli
    )
    clamped = min(target, avail_w, (avail_h * cur_px_w) // cur_px_h)
    return max(1, min(65_535, clamped))


SCENARIOS: list[tuple[str, int, list[int], int]] = [
    # Tag 1: track_frame_status
    ("tf_incomplete_empty_buf", 1, [0, 1, 0, 0], ref_track_frame_status(0, 1, 0, 0)),
    ("tf_incomplete_3b_header", 1, [3, 0, 0, 0], ref_track_frame_status(3, 0, 0, 0)),
    ("tf_valid_zero_len", 1, [4, 1, 0, 0], ref_track_frame_status(4, 1, 0, 0)),
    ("tf_incomplete_payload_short", 1, [19, 1, 16, 0], ref_track_frame_status(19, 1, 16, 0)),
    ("tf_valid_exact_payload", 1, [20, 1, 16, 0], ref_track_frame_status(20, 1, 16, 0)),
    ("tf_valid_extra_bytes_buffered", 1, [64, 1, 16, 0], ref_track_frame_status(64, 1, 16, 0)),
    ("tf_valid_max_4hex_65535", 1, [65539, 1, 65535, 0], ref_track_frame_status(65539, 1, 65535, 0)),
    ("tf_invalid_hex_header", 1, [10, 0, 0, 0], ref_track_frame_status(10, 0, 0, 0)),
    ("tf_invalid_len_over_ffff", 1, [70000, 1, 65536, 0], ref_track_frame_status(70000, 1, 65536, 0)),
    ("tf_eof_overrides_valid_buf", 1, [20, 1, 16, 1], ref_track_frame_status(20, 1, 16, 1)),
    ("tf_eof_on_empty_buf", 1, [0, 0, 0, 1], ref_track_frame_status(0, 0, 0, 1)),

    # Tag 2: track_next_epoch
    ("te_incomplete_keeps_epoch", 2, [0, 1, 0, 7], ref_track_next_epoch(0, 1, 0, 7)),
    ("te_valid_steady_keeps_epoch", 2, [1, 1, 2, 7], ref_track_next_epoch(1, 1, 2, 7)),
    ("te_valid_empty_idle_keeps_epoch", 2, [1, 0, 0, 7], ref_track_next_epoch(1, 0, 0, 7)),
    ("te_valid_collapse_bumps_epoch", 2, [1, 2, 0, 7], ref_track_next_epoch(1, 2, 0, 7)),
    ("te_valid_collapse_saturates_u32", 2, [1, 1, 0, U32_MAX], ref_track_next_epoch(1, 1, 0, U32_MAX)),
    ("te_invalid_hex_bumps_epoch", 2, [2, 0, 0, 3], ref_track_next_epoch(2, 0, 0, 3)),
    ("te_restart_eof_bumps_epoch", 2, [3, 1, 0, 3], ref_track_next_epoch(3, 1, 0, 3)),
    ("te_restart_eof_saturates_u32", 2, [3, 1, 0, U32_MAX], ref_track_next_epoch(3, 1, 0, U32_MAX)),

    # Tag 3: track_next_suppress
    ("ts_incomplete_preserves_0", 3, [0, 1, 0, 0], ref_track_next_suppress(0, 1, 0, 0)),
    ("ts_incomplete_preserves_1", 3, [0, 1, 0, 1], ref_track_next_suppress(0, 1, 0, 1)),
    ("ts_collapse_sets_suppress", 3, [1, 1, 0, 0], ref_track_next_suppress(1, 1, 0, 0)),
    ("ts_restart_sets_suppress", 3, [3, 1, 0, 0], ref_track_next_suppress(3, 1, 0, 0)),
    ("ts_invalid_hex_sets_suppress", 3, [2, 0, 0, 0], ref_track_next_suppress(2, 0, 0, 0)),
    ("ts_empty_after_restart_stays_suppressed", 3, [1, 0, 0, 1], ref_track_next_suppress(1, 0, 0, 1)),
    ("ts_first_nonempty_reestablishes_baseline", 3, [1, 0, 1, 1], ref_track_next_suppress(1, 0, 1, 1)),
    ("ts_steady_empty_stays_clear", 3, [1, 0, 0, 0], ref_track_next_suppress(1, 0, 0, 0)),
    ("ts_steady_hotplug_stays_clear", 3, [1, 1, 2, 0], ref_track_next_suppress(1, 1, 2, 0)),

    # Tag 4: track_allow_auto_mirror
    ("am_incomplete_denied", 4, [0, 0, 1, 0], ref_track_allow_auto_mirror(0, 0, 1, 0)),
    ("am_restart_denied", 4, [3, 0, 1, 0], ref_track_allow_auto_mirror(3, 0, 1, 0)),
    ("am_invalid_hex_denied", 4, [2, 0, 1, 0], ref_track_allow_auto_mirror(2, 0, 1, 0)),
    ("am_baseline_after_restart_denied", 4, [1, 0, 1, 1], ref_track_allow_auto_mirror(1, 0, 1, 1)),
    ("am_same_count_denied", 4, [1, 1, 1, 0], ref_track_allow_auto_mirror(1, 1, 1, 0)),
    ("am_shrink_denied", 4, [1, 2, 1, 0], ref_track_allow_auto_mirror(1, 2, 1, 0)),
    ("am_genuine_hotplug_allowed", 4, [1, 0, 1, 0], ref_track_allow_auto_mirror(1, 0, 1, 0)),
    ("am_second_phone_hotplug_allowed", 4, [1, 1, 2, 0], ref_track_allow_auto_mirror(1, 1, 2, 0)),

    # Tag 5: dedup_select_transport (same, a_on, a_usb, a_act, a_pin, b_on, b_usb, b_act, b_pin)
    ("dd_diff_serial_keep_both", 5, [0, 1, 1, 0, 0, 1, 0, 0, 0], ref_dedup_select_transport(0, 1, 1, 0, 0, 1, 0, 0, 0)),
    ("dd_both_offline_none", 5, [1, 0, 1, 0, 0, 0, 0, 0, 0], ref_dedup_select_transport(1, 0, 1, 0, 0, 0, 0, 0, 0)),
    ("dd_usb_online_beats_wifi_offline", 5, [1, 0, 0, 1, 1, 1, 1, 0, 0], ref_dedup_select_transport(1, 0, 0, 1, 1, 1, 1, 0, 0)),
    ("dd_wifi_online_beats_usb_offline", 5, [1, 1, 0, 0, 0, 0, 1, 0, 0], ref_dedup_select_transport(1, 1, 0, 0, 0, 0, 1, 0, 0)),
    ("dd_idle_prefers_usb_over_wifi_b", 5, [1, 1, 0, 0, 0, 1, 1, 0, 0], ref_dedup_select_transport(1, 1, 0, 0, 0, 1, 1, 0, 0)),
    ("dd_idle_prefers_usb_over_wifi_a", 5, [1, 1, 1, 0, 0, 1, 0, 0, 0], ref_dedup_select_transport(1, 1, 1, 0, 0, 1, 0, 0, 0)),
    ("dd_active_wifi_kept_over_idle_usb", 5, [1, 1, 0, 1, 0, 1, 1, 0, 0], ref_dedup_select_transport(1, 1, 0, 1, 0, 1, 1, 0, 0)),
    ("dd_active_wifi_b_kept_over_idle_usb_a", 5, [1, 1, 1, 0, 0, 1, 0, 1, 0], ref_dedup_select_transport(1, 1, 1, 0, 0, 1, 0, 1, 0)),
    ("dd_pinned_wifi_kept_over_idle_usb", 5, [1, 1, 0, 0, 1, 1, 1, 0, 0], ref_dedup_select_transport(1, 1, 0, 0, 1, 1, 1, 0, 0)),
    ("dd_active_beats_pinned", 5, [1, 1, 1, 0, 1, 1, 0, 1, 0], ref_dedup_select_transport(1, 1, 1, 0, 1, 1, 0, 1, 0)),
    ("dd_both_active_pinned_prefers_usb", 5, [1, 1, 0, 1, 1, 1, 1, 1, 1], ref_dedup_select_transport(1, 1, 0, 1, 1, 1, 1, 1, 1)),
    ("dd_both_usb_active_tie_a", 5, [1, 1, 1, 1, 0, 1, 1, 1, 0], ref_dedup_select_transport(1, 1, 1, 1, 0, 1, 1, 1, 0)),

    # Tag 6: route_select_pair (iface_a, ip_a, iface_b, ip_b)
    ("rt_wlan_rfc1918_first", 6, [1, 1, 2, 1], ref_route_select_pair(1, 1, 2, 1)),
    ("rt_vpn_tun_first_skipped_for_wlan", 6, [2, 1, 1, 1], ref_route_select_pair(2, 1, 1, 1)),
    ("rt_rmnet_cell_first_skipped_for_wlan", 6, [3, 5, 1, 1], ref_route_select_pair(3, 5, 1, 1)),
    ("rt_ap_hotspot_first_skipped_for_wlan", 6, [4, 1, 1, 1], ref_route_select_pair(4, 1, 1, 1)),
    ("rt_loopback_first_skipped_for_wlan", 6, [5, 2, 1, 1], ref_route_select_pair(5, 2, 1, 1)),
    ("rt_wlan_cgnat_rejected_for_wlan_rfc1918", 6, [1, 4, 1, 1], ref_route_select_pair(1, 4, 1, 1)),
    ("rt_wlan_linklocal_rejected", 6, [1, 3, 2, 1], ref_route_select_pair(1, 3, 2, 1)),
    ("rt_wlan_public_rejected", 6, [1, 5, 3, 1], ref_route_select_pair(1, 5, 3, 1)),
    ("rt_wlan_loopback_ip_rejected", 6, [1, 2, 5, 2], ref_route_select_pair(1, 2, 5, 2)),
    ("rt_wlan_multicast_rejected", 6, [1, 6, 4, 1], ref_route_select_pair(1, 6, 4, 1)),
    ("rt_only_vpn_rejected", 6, [2, 1, 3, 1], ref_route_select_pair(2, 1, 3, 1)),

    # Tag 7: reverse_cleanup_decision (is_scrcpy, has_am, valid_suffix, same_scope, in_live)
    ("rc_non_scrcpy_keep", 7, [0, 0, 0, 1, 0], ref_reverse_cleanup_decision(0, 0, 0, 1, 0)),
    ("rc_external_scrcpy_no_am_keep", 7, [1, 0, 1, 1, 0], ref_reverse_cleanup_decision(1, 0, 1, 1, 0)),
    ("rc_malformed_am_empty_suffix_keep", 7, [1, 1, 0, 1, 0], ref_reverse_cleanup_decision(1, 1, 0, 1, 0)),
    ("rc_other_device_scope_keep", 7, [1, 1, 1, 0, 0], ref_reverse_cleanup_decision(1, 1, 1, 0, 0)),
    ("rc_live_am_tunnel_keep", 7, [1, 1, 1, 1, 1], ref_reverse_cleanup_decision(1, 1, 1, 1, 1)),
    ("rc_stale_am_tunnel_delete", 7, [1, 1, 1, 1, 0], ref_reverse_cleanup_decision(1, 1, 1, 1, 0)),

    # Tag 8: zoom_next_step (direction, current_pm)
    ("zs_in_from_100_to_125", 8, [1, 1000], ref_zoom_next_step(1, 1000)),
    ("zs_out_from_100_to_75", 8, [0, 1000], ref_zoom_next_step(0, 1000)),
    ("zs_in_at_max_stays_200", 8, [1, 2000], ref_zoom_next_step(1, 2000)),
    ("zs_out_at_min_stays_25", 8, [0, 250], ref_zoom_next_step(0, 250)),
    ("zs_in_from_110_to_125", 8, [1, 1100], ref_zoom_next_step(1, 1100)),
    ("zs_out_from_110_to_100", 8, [0, 1100], ref_zoom_next_step(0, 1100)),
    ("zs_in_from_33_to_50", 8, [1, 330], ref_zoom_next_step(1, 330)),
    ("zs_out_from_67_to_50", 8, [0, 670], ref_zoom_next_step(0, 670)),
    ("zs_in_boundary_1245_skips_1250", 8, [1, 1245], ref_zoom_next_step(1, 1245)),
    ("zs_out_boundary_1005_skips_1000", 8, [0, 1005], ref_zoom_next_step(0, 1005)),
    ("zs_in_below_min_to_25", 8, [1, 100], ref_zoom_next_step(1, 100)),
    ("zs_out_above_max_to_200", 8, [0, 2500], ref_zoom_next_step(0, 2500)),

    # Tag 9: zoom_step_accepted (dir, cand_long, cur_long, min_long, max_long)
    ("za_in_16pt_exact_ok", 9, [1, 416, 400, 400, 862], ref_zoom_step_accepted(1, 416, 400, 400, 862)),
    ("za_in_15pt_below_max_reject", 9, [1, 415, 400, 400, 862], ref_zoom_step_accepted(1, 415, 400, 400, 862)),
    ("za_in_small_delta_hits_exact_max_ok", 9, [1, 862, 855, 400, 862], ref_zoom_step_accepted(1, 862, 855, 400, 862)),
    ("za_in_over_max_reject", 9, [1, 863, 855, 400, 862], ref_zoom_step_accepted(1, 863, 855, 400, 862)),
    ("za_out_16pt_exact_ok", 9, [0, 484, 500, 400, 862], ref_zoom_step_accepted(0, 484, 500, 400, 862)),
    ("za_out_15pt_above_min_reject", 9, [0, 485, 500, 400, 862], ref_zoom_step_accepted(0, 485, 500, 400, 862)),
    ("za_out_small_delta_hits_exact_min_ok", 9, [0, 400, 408, 400, 862], ref_zoom_step_accepted(0, 400, 408, 400, 862)),
    ("za_out_below_min_reject", 9, [0, 399, 408, 400, 862], ref_zoom_step_accepted(0, 399, 408, 400, 862)),
    ("za_inverted_bounds_reject", 9, [1, 500, 400, 600, 500], ref_zoom_step_accepted(1, 500, 400, 600, 500)),

    # Tag 10: zoom_effective_short_floor (avail_short, toolbar_min_short)
    ("zf_default_180", 10, [800, 0], ref_zoom_effective_short_floor(800, 0)),
    ("zf_screen_smaller_than_180_wins", 10, [150, 0], ref_zoom_effective_short_floor(150, 0)),
    ("zf_toolbar_220_wins", 10, [800, 220], ref_zoom_effective_short_floor(800, 220)),
    ("zf_screen_smaller_than_toolbar_wins", 10, [200, 220], ref_zoom_effective_short_floor(200, 220)),

    # Tag 11: zoom_clamp_axis_origin (desired, win_size, vis_min, vis_len)
    ("zo_inside_unchanged", 11, [120, 400, 0, 1512], ref_zoom_clamp_axis_origin(120, 400, 0, 1512)),
    ("zo_left_edge_clamped", 11, [5, 400, 10, 800], ref_zoom_clamp_axis_origin(5, 400, 10, 800)),
    ("zo_right_edge_clamped", 11, [700, 200, 10, 800], ref_zoom_clamp_axis_origin(700, 200, 10, 800)),
    ("zo_wider_than_screen_pins_min", 11, [100, 900, 10, 800], ref_zoom_clamp_axis_origin(100, 900, 10, 800)),
    ("zo_portrait_rotate_tall_clamped", 11, [400, 862, 20, 900], ref_zoom_clamp_axis_origin(400, 862, 20, 900)),
    ("zo_u64_max_vis_min_no_overflow", 11, [U64_MAX, 100, U64_MAX - 10, 200], ref_zoom_clamp_axis_origin(U64_MAX, 100, U64_MAX - 10, 200)),

    # Tag 12: fold_parity_width (avail_w, avail_h, in_w, in_h, in_in_m, cur_w, cur_h, cur_in_m, saved_scale_m)
    ("fp_razr_cover_parity_mbp", 12, [1512, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0], ref_fold_parity_width(1512, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0)),
    ("fp_razr_inner_parity_mbp", 12, [1512, 900, 1080, 2640, 2650, 1080, 2640, 2650, 0], ref_fold_parity_width(1512, 900, 1080, 2640, 2650, 1080, 2640, 2650, 0)),
    ("fp_narrow_screen_clamps_avail_w", 12, [300, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0], ref_fold_parity_width(300, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0)),
    ("fp_saved_scale_override", 12, [1512, 900, 1080, 2640, 2650, 1056, 1066, 2590, 200_000], ref_fold_parity_width(1512, 900, 1080, 2640, 2650, 1056, 1066, 2590, 200_000)),
    ("fp_saved_scale_clamps_avail_w", 12, [400, 900, 1080, 2640, 2650, 1056, 1066, 2590, 200_000], ref_fold_parity_width(400, 900, 1080, 2640, 2650, 1056, 1066, 2590, 200_000)),
    ("fp_zero_avail_returns_none", 12, [0, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0], ref_fold_parity_width(0, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0)),
    ("fp_zero_inner_dpi_returns_none", 12, [1512, 900, 1080, 2640, 0, 1056, 1066, 2590, 0], ref_fold_parity_width(1512, 900, 1080, 2640, 0, 1056, 1066, 2590, 0)),
    ("fp_overflow_dim_returns_none", 12, [65536, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0], ref_fold_parity_width(65536, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0)),
    ("fp_short_height_aspect_clamps", 12, [1512, 200, 1080, 2640, 2650, 2640, 1080, 6480, 0], ref_fold_parity_width(1512, 200, 1080, 2640, 2650, 2640, 1080, 6480, 0)),

    # Tag 13: zoom_clamp_content_height (proposed_h, chrome_h, vis_h)
    ("zh_fits_unchanged", 13, [400, 38, 900], ref_zoom_clamp_content_height(400, 38, 900)),
    ("zh_portrait_rotate_clamped", 13, [1200, 38, 900], ref_zoom_clamp_content_height(1200, 38, 900)),
    ("zh_exact_fit_kept", 13, [862, 38, 900], ref_zoom_clamp_content_height(862, 38, 900)),
    ("zh_chrome_exceeds_screen_zero", 13, [400, 100, 80], ref_zoom_clamp_content_height(400, 100, 80)),
]


def run_distinguishing_traces() -> list[str]:
    """Multi-step end-to-end invariant checks on the independent oracle."""
    errors: list[str] = []

    # Trace 1: adbd restart collapse -> empty frame -> baseline phone -> genuine second phone
    epoch, suppress, prev_cnt = 1, 0, 1
    # Step A: valid empty frame collapses snapshot from 1 -> 0
    st = ref_track_frame_status(4, 1, 0, 0)
    assert st == 1
    epoch = ref_track_next_epoch(st, prev_cnt, 0, epoch)
    suppress = ref_track_next_suppress(st, prev_cnt, 0, suppress)
    allow = ref_track_allow_auto_mirror(st, prev_cnt, 0, suppress)
    prev_cnt = 0
    if not (epoch == 2 and suppress == 1 and allow == 0):
        errors.append(f"trace1 stepA failed: epoch={epoch} suppress={suppress} allow={allow}")
    # Step B: daemon still enumerating -> 0000 arrives again; must stay suppressed!
    suppress_b = ref_track_next_suppress(1, prev_cnt, 0, suppress)
    allow_b = ref_track_allow_auto_mirror(1, prev_cnt, 0, suppress)
    if not (suppress_b == 1 and allow_b == 0):
        errors.append(f"trace1 stepB failed: suppress={suppress_b} allow={allow_b}")
    # Step C: already-plugged phone reappears (0 -> 1); baseline re-establishes, NO auto-mirror!
    allow_c = ref_track_allow_auto_mirror(1, prev_cnt, 1, suppress_b)
    suppress_c = ref_track_next_suppress(1, prev_cnt, 1, suppress_b)
    prev_cnt = 1
    if not (allow_c == 0 and suppress_c == 0):
        errors.append(f"trace1 stepC failed: allow={allow_c} suppress={suppress_c}")
    # Step D: genuine new phone plugged in (1 -> 2) while steady; auto-mirror allowed!
    allow_d = ref_track_allow_auto_mirror(1, prev_cnt, 2, suppress_c)
    if allow_d != 1:
        errors.append(f"trace1 stepD failed: allow={allow_d}")

    # Trace 2: Active Wi-Fi survives USB plug-in, then USB wins once Wi-Fi goes idle
    if ref_dedup_select_transport(1, 1, 0, 1, 0, 1, 1, 0, 0) != 1:
        errors.append("trace2 failed: active Wi-Fi dropped on USB plug-in")
    if ref_dedup_select_transport(1, 1, 0, 0, 0, 1, 1, 0, 0) != 2:
        errors.append("trace2 failed: idle Wi-Fi beat idle USB")

    # Trace 3: Reverse sweep across mixed entries deletes ONLY stale am_ tunnel on same device
    entries = [
        (0, 0, 0, 1, 0),  # tcp:8080
        (1, 0, 1, 1, 0),  # external CLI scrcpy_deadbeef
        (1, 1, 0, 1, 0),  # malformed scrcpy_am_
        (1, 1, 1, 0, 0),  # other device scrcpy_am_1234
        (1, 1, 1, 1, 1),  # live scrcpy_am_abcd
        (1, 1, 1, 1, 0),  # stale scrcpy_am_9999 -> ONLY delete!
    ]
    deleted = [i for i, e in enumerate(entries) if ref_reverse_cleanup_decision(*e) == 5]
    if deleted != [5]:
        errors.append(f"trace3 failed: expected only [5] deleted, got {deleted}")

    # Trace 4: Fold parity keeps cover screen proportional instead of filling desktop height
    cover_w = ref_fold_parity_width(1512, 900, 1080, 2640, 2650, 1056, 1066, 2590, 0)
    inner_w = ref_fold_parity_width(1512, 900, 1080, 2640, 2650, 1080, 2640, 2650, 0)
    if not (cover_w < inner_w and cover_w == 359 and inner_w == 368):
        errors.append(f"trace4 failed: cover_w={cover_w} inner_w={inner_w}")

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
                    failures.append({"scenario": name, "tag": tag, "inputs": inp, "expected": exp, "got": actual})
    else:
        passed = len(SCENARIOS)

    ok = len(failures) == 0 and passed == len(SCENARIOS)
    rep = {
        "target": "amirror_p1",
        "mode": "binary" if args.binary else "self_check",
        "ok": ok,
        "scenarios_total": len(SCENARIOS),
        "scenarios_passed": passed,
        "distinguishing_traces": 4,
        "distinguishing_traces_passed": 4 - len(trace_errors),
        "failures": failures,
    }
    if args.json:
        print(json.dumps(rep, indent=2))
    else:
        print(f"oracle ({rep['mode']}): {rep['scenarios_passed']}/{rep['scenarios_total']} scenarios, {rep['distinguishing_traces_passed']}/4 traces passed")
        for f in failures:
            print(f"  FAIL: {f}")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
