//! `MirrorWindowZoom` and `FoldMirrorGeometry` deterministic integer geometry math.

pub const ZOOM_STEPS_PM: [u64; 9] = [250, 330, 500, 670, 750, 1000, 1250, 1500, 2000];
pub const ZOOM_MIN_SHORT_SIDE: u64 = 180;
pub const ZOOM_MIN_STEP_DELTA: u64 = 16;
pub const FLEX_RESIZE_MIN_SIDE: u32 = 320;
pub const FLEX_RESIZE_MAX_SIDE: u32 = 4096;

/// Next zoom step in permille (`1000 = 1.00x`). `direction == 1` zooms in; else out.
pub fn zoom_next_step(direction: u64, current_pm: u64) -> u64 {
    if direction == 1 {
        for &step in &ZOOM_STEPS_PM {
            if step > current_pm.saturating_add(5) {
                return step;
            }
        }
        ZOOM_STEPS_PM[ZOOM_STEPS_PM.len() - 1]
    } else {
        for &step in ZOOM_STEPS_PM.iter().rev() {
            if step.saturating_add(5) < current_pm {
                return step;
            }
        }
        ZOOM_STEPS_PM[0]
    }
}

/// Validates a zoom candidate against bounds and the 16pt minimum long-side delta.
pub fn zoom_step_accepted(
    direction: u64,
    candidate_long: u64,
    current_long: u64,
    min_long: u64,
    max_long: u64,
) -> u64 {
    if max_long < min_long || candidate_long < min_long || candidate_long > max_long {
        return 0;
    }
    if direction == 1 {
        if candidate_long <= current_long {
            return 0;
        }
        u64::from(candidate_long - current_long >= 16 || candidate_long == max_long)
    } else {
        if current_long <= candidate_long {
            return 0;
        }
        u64::from(current_long - candidate_long >= 16 || candidate_long == min_long)
    }
}

/// Enforces the 180pt minimum short side (unless screen or toolbar dictates otherwise).
pub fn zoom_effective_short_floor(avail_short: u64, toolbar_min_short: u64) -> u64 {
    let floor = toolbar_min_short.max(180);
    avail_short.min(floor)
}

/// Clamps a 1D window origin to `[vis_min, vis_min + vis_len]` without `u64` overflow.
pub fn zoom_clamp_axis_origin(
    desired_origin: u64,
    win_size: u64,
    vis_min: u64,
    vis_len: u64,
) -> u64 {
    if vis_len <= win_size || desired_origin < vis_min {
        return vis_min;
    }
    let slack = vis_len - win_size;
    if desired_origin - vis_min > slack {
        if slack > u64::MAX - vis_min {
            return vis_min;
        }
        return vis_min + slack;
    }
    desired_origin
}

/// Clamps content height so `content + chrome_h <= vis_h` on portrait rotation.
pub fn zoom_clamp_content_height(proposed_h: u64, chrome_h: u64, vis_h: u64) -> u64 {
    if vis_h <= chrome_h {
        0
    } else {
        proposed_h.min(vis_h - chrome_h)
    }
}

/// `FoldMirrorGeometry` physical-inch parity width clamping (integer milli-inches & milli-scale).
/// Returns `0` (`None`) on invalid/out-of-range inputs; otherwise clamped width in `[1, 65535]`.
#[allow(clippy::too_many_arguments)]
pub fn fold_parity_width(
    avail_w: u64,
    avail_h: u64,
    inner_px_w: u64,
    inner_px_h: u64,
    inner_in_w_milli: u64,
    cur_px_w: u64,
    cur_px_h: u64,
    cur_in_w_milli: u64,
    saved_scale_milli: u64,
) -> u64 {
    if avail_w == 0
        || avail_h == 0
        || inner_px_w == 0
        || inner_px_h == 0
        || inner_in_w_milli == 0
        || cur_px_w == 0
        || cur_px_h == 0
        || cur_in_w_milli == 0
        || avail_w > 65_535
        || avail_h > 65_535
        || inner_px_w > 65_535
        || inner_px_h > 65_535
        || inner_in_w_milli > 65_535
        || cur_px_w > 65_535
        || cur_px_h > 65_535
        || cur_in_w_milli > 65_535
        || saved_scale_milli > 65_535_000
    {
        return 0;
    }
    let inner_cap_h = (avail_h * inner_px_w) / inner_px_h;
    let inner_fit_w = inner_px_w.min(avail_w).min(inner_cap_h);
    let target_w = if saved_scale_milli > 0 {
        (saved_scale_milli * cur_in_w_milli) / 1_000_000
    } else {
        (inner_fit_w * cur_in_w_milli) / inner_in_w_milli
    };
    let cur_cap_h = (avail_h * cur_px_w) / cur_px_h;
    let clamped = target_w.min(avail_w).min(cur_cap_h);
    clamped.clamp(1, 65_535)
}

/// Computes the centered aspect-fit rectangle `(x, y, w, h)` for a video frame inside a container.
/// Returns `None` on non-positive or non-finite inputs.
pub fn aspect_fit_rect(
    container_w: f64,
    container_h: f64,
    video_w: u32,
    video_h: u32,
) -> Option<(f64, f64, f64, f64)> {
    if !container_w.is_finite()
        || !container_h.is_finite()
        || container_w <= 0.0
        || container_h <= 0.0
        || video_w == 0
        || video_h == 0
    {
        return None;
    }
    let vw = video_w as f64;
    let vh = video_h as f64;
    let scale = (container_w / vw).min(container_h / vh);
    if !scale.is_finite() || scale <= 0.0 {
        return None;
    }
    let w = (vw * scale).min(container_w);
    let h = (vh * scale).min(container_h);
    if !w.is_finite() || !h.is_finite() || w <= 0.0 || h <= 0.0 {
        return None;
    }
    let x = (container_w - w) * 0.5;
    let y = (container_h - h) * 0.5;
    Some((x, y, w, h))
}

/// Maps a container-space pointer `(px, py)` into normalized video coordinates `(nx, ny)` in `[0.0, 1.0]`.
/// When `clamp == false`, points falling outside the aspect-fit letterbox return `None`.
pub fn map_pointer_to_video(
    px: f64,
    py: f64,
    container_w: f64,
    container_h: f64,
    video_w: u32,
    video_h: u32,
    clamp: bool,
) -> Option<(f64, f64)> {
    if !px.is_finite() || !py.is_finite() {
        return None;
    }
    let (rx, ry, rw, rh) = aspect_fit_rect(container_w, container_h, video_w, video_h)?;
    let nx = (px - rx) / rw;
    let ny = (py - ry) / rh;
    if !nx.is_finite() || !ny.is_finite() {
        return None;
    }
    if clamp {
        Some((nx.clamp(0.0, 1.0), ny.clamp(0.0, 1.0)))
    } else if (0.0..=1.0).contains(&nx) && (0.0..=1.0).contains(&ny) {
        Some((nx, ny))
    } else {
        None
    }
}

/// Converts logical display dimensions and backing scale into even-rounded pixel dimensions
/// clamped to `[FLEX_RESIZE_MIN_SIDE, FLEX_RESIZE_MAX_SIDE]` (`320..=4096`), matching Swift `PinchGestureHelper`.
pub fn normalize_flex_display_size(width_pt: f64, height_pt: f64, scale: f64) -> Option<(u32, u32)> {
    if !width_pt.is_finite()
        || !height_pt.is_finite()
        || !scale.is_finite()
        || width_pt <= 0.0
        || height_pt <= 0.0
        || scale <= 0.0
    {
        return None;
    }
    let raw_w = (width_pt * scale).round();
    let raw_h = (height_pt * scale).round();
    if !raw_w.is_finite() || !raw_h.is_finite() {
        return None;
    }
    let min_f = FLEX_RESIZE_MIN_SIDE as f64;
    let max_f = FLEX_RESIZE_MAX_SIDE as f64;
    let w = (raw_w.clamp(min_f, max_f) as u32) & !1;
    let h = (raw_h.clamp(min_f, max_f) as u32) & !1;
    Some((w, h))
}

/// Computes aspect-ratio-safe pixel-space 2-finger pinch points clamped to `[0, video_w]` / `[0, video_h]`.
///
/// `cx`/`cy` are normalized anchor coordinates (clamped to `[0.0, 1.0]`), and `half_span` is a
/// non-negative fraction of `min(video_w, video_h)`.
pub fn compute_pinch_points(
    cx: f64,
    cy: f64,
    half_span: f64,
    angle_rad: f64,
    video_w: u32,
    video_h: u32,
) -> Option<((f64, f64), (f64, f64))> {
    if !cx.is_finite()
        || !cy.is_finite()
        || !half_span.is_finite()
        || !angle_rad.is_finite()
        || half_span < 0.0
        || video_w == 0
        || video_h == 0
    {
        return None;
    }
    let vw = video_w as f64;
    let vh = video_h as f64;
    let center_x = cx.clamp(0.0, 1.0) * vw;
    let center_y = cy.clamp(0.0, 1.0) * vh;
    let radius_px = half_span * vw.min(vh);
    let dx = radius_px * angle_rad.cos();
    let dy = radius_px * angle_rad.sin();
    if !dx.is_finite() || !dy.is_finite() {
        return None;
    }
    let p1 = (
        (center_x - dx).clamp(0.0, vw),
        (center_y - dy).clamp(0.0, vh),
    );
    let p2 = (
        (center_x + dx).clamp(0.0, vw),
        (center_y + dy).clamp(0.0, vh),
    );
    Some((p1, p2))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f64::consts::FRAC_PI_2;

    #[test]
    fn fold_parity_clamps_saved_scale_to_available_width() {
        // saved_scale=200.0 pt/in * 2.59 in = 518pt exact (milli * milli / 1_000_000)
        assert_eq!(
            fold_parity_width(1512, 900, 1080, 2640, 2650, 1056, 1066, 2590, 200_000),
            518
        );
        // On a narrow 400pt display, 518pt clamps down to 400pt (cur_cap_h=891pt)
        assert_eq!(
            fold_parity_width(400, 900, 1080, 2640, 2650, 1056, 1066, 2590, 200_000),
            400
        );
    }

    #[test]
    fn aspect_fit_and_pointer_mapping_handle_letterbox_and_invalid_inputs() {
        // Portrait 1080x2400 inside 1000x1000 -> width 450, x=275, y=0, h=1000
        let (x, y, w, h) = aspect_fit_rect(1000.0, 1000.0, 1080, 2400).unwrap();
        assert!((x - 275.0).abs() < 1e-9);
        assert!(y.abs() < 1e-9);
        assert!((w - 450.0).abs() < 1e-9);
        assert!((h - 1000.0).abs() < 1e-9);

        // Landscape 1920x1080 inside 960x1000 -> height 540, x=0, y=230, w=960
        let (lx, ly, lw, lh) = aspect_fit_rect(960.0, 1000.0, 1920, 1080).unwrap();
        assert!(lx.abs() < 1e-9);
        assert!((ly - 230.0).abs() < 1e-9);
        assert!((lw - 960.0).abs() < 1e-9);
        assert!((lh - 540.0).abs() < 1e-9);

        // Letterbox click rejected when clamp=false, clamped when clamp=true
        assert_eq!(
            map_pointer_to_video(100.0, 500.0, 1000.0, 1000.0, 1080, 2400, false),
            None
        );
        assert_eq!(
            map_pointer_to_video(100.0, 500.0, 1000.0, 1000.0, 1080, 2400, true),
            Some((0.0, 0.5))
        );
        let (nx, ny) =
            map_pointer_to_video(500.0, 250.0, 1000.0, 1000.0, 1080, 2400, false).unwrap();
        assert!((nx - 0.5).abs() < 1e-9);
        assert!((ny - 0.25).abs() < 1e-9);

        // Invalid dimensions and non-finite coordinates
        assert_eq!(aspect_fit_rect(0.0, 100.0, 1080, 2400), None);
        assert_eq!(aspect_fit_rect(100.0, f64::NAN, 1080, 2400), None);
        assert_eq!(aspect_fit_rect(100.0, f64::INFINITY, 1080, 2400), None);
        assert_eq!(aspect_fit_rect(100.0, 100.0, 0, 2400), None);
        assert_eq!(
            map_pointer_to_video(f64::NAN, 10.0, 100.0, 100.0, 100, 100, true),
            None
        );
    }

    #[test]
    fn normalize_flex_display_size_rounds_even_and_clamps() {
        assert_eq!(normalize_flex_display_size(540.5, 901.0, 2.0), Some((1080, 1802)));
        assert_eq!(normalize_flex_display_size(100.0, 100.0, 1.0), Some((320, 320)));
        assert_eq!(normalize_flex_display_size(5000.0, 3000.0, 2.0), Some((4096, 4096)));
        assert_eq!(normalize_flex_display_size(0.0, 500.0, 2.0), None);
        assert_eq!(normalize_flex_display_size(500.0, -1.0, 2.0), None);
        assert_eq!(normalize_flex_display_size(f64::INFINITY, 500.0, 2.0), None);
        assert_eq!(normalize_flex_display_size(f64::MAX, 500.0, 2.0), None);
    }

    #[test]
    fn compute_pinch_points_preserves_pixel_span_and_clamps() {
        let (p1, p2) = compute_pinch_points(0.5, 0.5, 0.25, 0.0, 1080, 2400).unwrap();
        assert!((p1.0 - 270.0).abs() < 1e-9 && (p1.1 - 1200.0).abs() < 1e-9);
        assert!((p2.0 - 810.0).abs() < 1e-9 && (p2.1 - 1200.0).abs() < 1e-9);

        let (r1, r2) = compute_pinch_points(0.5, 0.5, 0.25, FRAC_PI_2, 1080, 2400).unwrap();
        assert!((r1.0 - 540.0).abs() < 1e-9 && (r1.1 - 930.0).abs() < 1e-9);
        assert!((r2.0 - 540.0).abs() < 1e-9 && (r2.1 - 1470.0).abs() < 1e-9);
        let d_horiz = ((p2.0 - p1.0).powi(2) + (p2.1 - p1.1).powi(2)).sqrt();
        let d_vert = ((r2.0 - r1.0).powi(2) + (r2.1 - r1.1).powi(2)).sqrt();
        assert!((d_horiz - d_vert).abs() < 1e-6);

        let (c1, c2) = compute_pinch_points(0.0, 1.0, 1.0, 0.0, 1080, 2400).unwrap();
        assert_eq!(c1, (0.0, 2400.0));
        assert_eq!(c2, (1080.0, 2400.0));

        assert_eq!(compute_pinch_points(0.5, 0.5, -0.1, 0.0, 1080, 2400), None);
        assert_eq!(compute_pinch_points(f64::NAN, 0.5, 0.2, 0.0, 1080, 2400), None);
        assert_eq!(compute_pinch_points(0.5, 0.5, 0.2, 0.0, 0, 2400), None);
    }
}
