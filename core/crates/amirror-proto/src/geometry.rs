//! `MirrorWindowZoom` and `FoldMirrorGeometry` deterministic integer geometry math.

pub const ZOOM_STEPS_PM: [u64; 9] = [250, 330, 500, 670, 750, 1000, 1250, 1500, 2000];
pub const ZOOM_MIN_SHORT_SIDE: u64 = 180;
pub const ZOOM_MIN_STEP_DELTA: u64 = 16;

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

#[cfg(test)]
mod tests {
    use super::*;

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
}
