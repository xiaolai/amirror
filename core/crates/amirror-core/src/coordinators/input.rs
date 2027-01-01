//! Unified pure `InputEngine`: consolidates window zoom planning, trackpad gesture math,
//! pinch/rotate geometry, normalized pointer/scroll/mouse mapping, and hub navigation state
//! inside `amirror-core` so native shells stay thin OS adapters.

pub use amirror_proto::geometry::{
    aspect_fit_rect, compute_pinch_points, fold_parity_width, map_pointer_to_video,
    normalize_flex_display_size, zoom_clamp_axis_origin, zoom_clamp_content_height,
    zoom_effective_short_floor, zoom_next_step, zoom_step_accepted, FLEX_RESIZE_MAX_SIDE,
    FLEX_RESIZE_MIN_SIDE,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

// ---------------------------------------------------------------------------
// Fixed 9-step mirror window zoom planner (canonical mirror of MirrorWindowZoom)
// ---------------------------------------------------------------------------

pub const ZOOM_STEPS: [f64; 9] = [0.25, 0.33, 0.50, 0.67, 0.75, 1.00, 1.25, 1.50, 2.00];
pub const MINIMUM_SHORT_SIDE: f64 = 180.0;
pub const MINIMUM_STEP_DELTA_POINTS: f64 = 16.0;
pub const BOUNDARY_TOLERANCE_POINTS: f64 = 1.5;

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ZoomAction {
    ZoomIn,
    ZoomOut,
    ActualSize,
    Fit,
    Factor { value: f64 },
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Size2D {
    pub width: f64,
    pub height: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Rect2D {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct ZoomBounds {
    pub min_content: Size2D,
    pub max_content: Size2D,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct ZoomPlan {
    pub frame: Rect2D,
    pub content: Size2D,
    pub remembered_factor: Option<f64>,
}

pub fn zoom_in_step(current: f64) -> f64 {
    ZOOM_STEPS
        .iter()
        .copied()
        .find(|&s| s > current + 0.005)
        .unwrap_or(ZOOM_STEPS[ZOOM_STEPS.len() - 1])
}

pub fn zoom_out_step(current: f64) -> f64 {
    ZOOM_STEPS
        .iter()
        .rev()
        .copied()
        .find(|&s| s < current - 0.005)
        .unwrap_or(ZOOM_STEPS[0])
}

fn snapped(content: Size2D, aspect: f64, limit: Size2D) -> Size2D {
    let mut width = content.width.round().max(1.0);
    let mut height = (width / aspect).round().max(1.0);
    if height > limit.height {
        height = limit.height.floor().max(1.0);
        width = (height * aspect).round().max(1.0);
    }
    if width > limit.width {
        width = limit.width.floor().max(1.0);
        height = (width / aspect).round().max(1.0);
    }
    Size2D { width, height }
}

pub fn window_zoom_bounds(
    native_pixels: Size2D,
    chrome: Size2D,
    visible: Rect2D,
    minimum_content_width: f64,
) -> Option<ZoomBounds> {
    if native_pixels.width <= 1.0
        || native_pixels.height <= 1.0
        || visible.width <= 1.0
        || visible.height <= 1.0
        || !native_pixels.width.is_finite()
        || !native_pixels.height.is_finite()
    {
        return None;
    }
    let aspect = native_pixels.width / native_pixels.height;
    let available = Size2D {
        width: (visible.width - chrome.width.max(0.0)).max(1.0),
        height: (visible.height - chrome.height.max(0.0)).max(1.0),
    };
    let fit_scale = (available.width / native_pixels.width).min(available.height / native_pixels.height);
    let max_content = snapped(
        Size2D {
            width: native_pixels.width * fit_scale,
            height: native_pixels.height * fit_scale,
        },
        aspect,
        available,
    );
    let short_min = if aspect >= 1.0 {
        Size2D {
            width: MINIMUM_SHORT_SIDE * aspect,
            height: MINIMUM_SHORT_SIDE,
        }
    } else {
        Size2D {
            width: MINIMUM_SHORT_SIDE,
            height: MINIMUM_SHORT_SIDE / aspect,
        }
    };
    let floor_w = short_min.width.max(minimum_content_width.max(0.0));
    let raw_min = Size2D {
        width: floor_w,
        height: floor_w / aspect,
    };
    let min_content = if raw_min.width > max_content.width || raw_min.height > max_content.height {
        max_content
    } else {
        snapped(raw_min, aspect, max_content)
    };
    Some(ZoomBounds {
        min_content,
        max_content,
    })
}

pub fn constrain_window_frame_size(
    proposed_frame: Size2D,
    native_pixels: Size2D,
    chrome: Size2D,
    visible: Rect2D,
    minimum_content_width: f64,
) -> Size2D {
    let Some(limits) = window_zoom_bounds(native_pixels, chrome, visible, minimum_content_width)
    else {
        return proposed_frame;
    };
    let chrome_w = chrome.width.max(0.0);
    let chrome_h = chrome.height.max(0.0);
    let aspect = native_pixels.width / native_pixels.height;
    let proposed_w = (proposed_frame.width - chrome_w).max(1.0);
    let proposed_h = (proposed_frame.height - chrome_h).max(1.0);
    let candidate = if aspect >= 1.0 {
        Size2D {
            width: proposed_w,
            height: proposed_w / aspect,
        }
    } else {
        Size2D {
            width: proposed_h * aspect,
            height: proposed_h,
        }
    };
    let enforced = if candidate.width <= limits.min_content.width
        || candidate.height <= limits.min_content.height
    {
        limits.min_content
    } else if candidate.width >= limits.max_content.width
        || candidate.height >= limits.max_content.height
    {
        limits.max_content
    } else {
        snapped(candidate, aspect, limits.max_content)
    };
    Size2D {
        width: enforced.width + chrome_w,
        height: enforced.height + chrome_h,
    }
}

#[allow(clippy::too_many_arguments)]
pub fn plan_window_zoom(
    native_pixels: Size2D,
    backing_scale: f64,
    chrome: Size2D,
    frame: Rect2D,
    visible: Rect2D,
    current_content: Size2D,
    action: ZoomAction,
    minimum_content_width: f64,
) -> Option<ZoomPlan> {
    let limits = window_zoom_bounds(native_pixels, chrome, visible, minimum_content_width)?;
    let scale = if backing_scale.is_finite() && backing_scale > 0.0 {
        backing_scale
    } else {
        1.0
    };
    let aspect = native_pixels.width / native_pixels.height;
    let native_pts = Size2D {
        width: native_pixels.width / scale,
        height: native_pixels.height / scale,
    };
    let current_factor = if current_content.width > 1.0 {
        current_content.width / native_pts.width
    } else {
        1.0
    };
    let max_content = limits.max_content;

    let content_for_factor = |factor: f64, bump_min: bool| -> Size2D {
        let mut c = Size2D {
            width: native_pts.width * factor,
            height: native_pts.height * factor,
        };
        if bump_min && (c.width < limits.min_content.width || c.height < limits.min_content.height) {
            c = limits.min_content;
        }
        let fitted = (max_content.width / c.width)
            .min(max_content.height / c.height)
            .min(1.0);
        c.width *= fitted;
        c.height *= fitted;
        snapped(c, aspect, max_content)
    };

    let current_long = current_content.width.max(current_content.height);
    let (requested, content) = match action {
        ZoomAction::ZoomIn => {
            if current_content.width >= max_content.width - BOUNDARY_TOLERANCE_POINTS
                && current_content.height >= max_content.height - BOUNDARY_TOLERANCE_POINTS
            {
                (Some(max_content.width / native_pts.width), current_content)
            } else {
                let mut chosen_factor = current_factor;
                let mut chosen_content = current_content;
                let mut found = false;
                for &step in &ZOOM_STEPS {
                    if step <= current_factor + 0.005 {
                        continue;
                    }
                    let cand = content_for_factor(step, true);
                    let cand_long = cand.width.max(cand.height);
                    let at_max = cand.width >= max_content.width - BOUNDARY_TOLERANCE_POINTS
                        && cand.height >= max_content.height - BOUNDARY_TOLERANCE_POINTS;
                    if cand_long >= current_long + MINIMUM_STEP_DELTA_POINTS || at_max {
                        chosen_factor = step;
                        chosen_content = cand;
                        found = true;
                        break;
                    }
                }
                if !found
                    && (max_content.width > current_content.width + BOUNDARY_TOLERANCE_POINTS
                        || max_content.height > current_content.height + BOUNDARY_TOLERANCE_POINTS)
                {
                    chosen_content = max_content;
                    chosen_factor = max_content.width / native_pts.width;
                }
                (Some(chosen_factor), chosen_content)
            }
        }
        ZoomAction::ZoomOut => {
            if current_content.width <= limits.min_content.width + BOUNDARY_TOLERANCE_POINTS
                && current_content.height <= limits.min_content.height + BOUNDARY_TOLERANCE_POINTS
            {
                (
                    Some(limits.min_content.width / native_pts.width),
                    current_content,
                )
            } else {
                let mut chosen_factor = current_factor;
                let mut chosen_content = current_content;
                let mut found = false;
                for &step in ZOOM_STEPS.iter().rev() {
                    if step >= current_factor - 0.005 {
                        continue;
                    }
                    let cand = content_for_factor(step, true);
                    let cand_long = cand.width.max(cand.height);
                    let at_min = cand.width <= limits.min_content.width + BOUNDARY_TOLERANCE_POINTS
                        && cand.height <= limits.min_content.height + BOUNDARY_TOLERANCE_POINTS;
                    if cand_long <= current_long - MINIMUM_STEP_DELTA_POINTS || at_min {
                        chosen_factor = step;
                        chosen_content = cand;
                        found = true;
                        break;
                    }
                }
                if !found
                    && (current_content.width > limits.min_content.width + BOUNDARY_TOLERANCE_POINTS
                        || current_content.height
                            > limits.min_content.height + BOUNDARY_TOLERANCE_POINTS)
                {
                    chosen_content = limits.min_content;
                    chosen_factor = limits.min_content.width / native_pts.width;
                }
                if chosen_content.width > current_content.width + BOUNDARY_TOLERANCE_POINTS
                    || chosen_content.height > current_content.height + BOUNDARY_TOLERANCE_POINTS
                {
                    chosen_content = current_content;
                    chosen_factor = current_factor;
                }
                (Some(chosen_factor), chosen_content)
            }
        }
        ZoomAction::ActualSize => (Some(1.0), content_for_factor(1.0, true)),
        ZoomAction::Fit => (None, max_content),
        ZoomAction::Factor { value } => {
            if !value.is_finite() || value <= 0.0 {
                return None;
            }
            (Some(value), content_for_factor(value, true))
        }
    };

    let size = Size2D {
        width: content.width + chrome.width.max(0.0),
        height: content.height + chrome.height.max(0.0),
    };
    let mut ox = frame.x;
    let mut oy = (frame.y + frame.height) - size.height;
    let vis_max_x = visible.x + visible.width;
    let vis_max_y = visible.y + visible.height;
    if ox < visible.x {
        ox = visible.x;
    }
    if oy < visible.y {
        oy = visible.y;
    }
    if ox + size.width > vis_max_x {
        ox = vis_max_x - size.width;
    }
    if oy + size.height > vis_max_y {
        oy = vis_max_y - size.height;
    }
    if ox < visible.x {
        ox = visible.x;
    }
    if oy < visible.y {
        oy = visible.y;
    }

    Some(ZoomPlan {
        frame: Rect2D {
            x: ox,
            y: oy,
            width: size.width,
            height: size.height,
        },
        content,
        remembered_factor: requested,
    })
}

#[allow(clippy::too_many_arguments)]
pub fn can_zoom_in(
    native_pixels: Size2D,
    backing_scale: f64,
    chrome: Size2D,
    visible: Rect2D,
    current_content: Size2D,
    minimum_content_width: f64,
) -> bool {
    let Some(planned) = plan_window_zoom(
        native_pixels,
        backing_scale,
        chrome,
        Rect2D {
            x: visible.x,
            y: visible.y,
            width: current_content.width,
            height: current_content.height,
        },
        visible,
        current_content,
        ZoomAction::ZoomIn,
        minimum_content_width,
    ) else {
        return false;
    };
    planned.content.width > current_content.width + BOUNDARY_TOLERANCE_POINTS
        || planned.content.height > current_content.height + BOUNDARY_TOLERANCE_POINTS
}

#[allow(clippy::too_many_arguments)]
pub fn can_zoom_out(
    native_pixels: Size2D,
    backing_scale: f64,
    chrome: Size2D,
    visible: Rect2D,
    current_content: Size2D,
    minimum_content_width: f64,
) -> bool {
    let Some(planned) = plan_window_zoom(
        native_pixels,
        backing_scale,
        chrome,
        Rect2D {
            x: visible.x,
            y: visible.y,
            width: current_content.width,
            height: current_content.height,
        },
        visible,
        current_content,
        ZoomAction::ZoomOut,
        minimum_content_width,
    ) else {
        return false;
    };
    planned.content.width < current_content.width - BOUNDARY_TOLERANCE_POINTS
        || planned.content.height < current_content.height - BOUNDARY_TOLERANCE_POINTS
}

// ---------------------------------------------------------------------------
// Trackpad gesture math & pointer / scroll normalization
// ---------------------------------------------------------------------------

pub const ACTION_BACK: u32 = 0;
pub const ACTION_HOME: u32 = 1;
pub const ACTION_RECENTS: u32 = 2;
pub const ACTION_EXPAND_NOTIFICATIONS: u32 = 3;

pub const THREE_FINGER_THRESHOLD: f64 = 0.12;
pub const OPTION_SCROLL_THRESHOLD_POINTS: f64 = 48.0;
pub const AXIS_DOMINANCE_RATIO: f64 = 1.5;

pub fn clamp_normalized_point(x: f64, y: f64) -> (f64, f64) {
    let cx = if x.is_finite() { x.clamp(0.0, 1.0) } else { 0.5 };
    let cy = if y.is_finite() { y.clamp(0.0, 1.0) } else { 0.5 };
    (cx, cy)
}

pub fn dominant_swipe_action(
    dx: f64,
    dy: f64,
    threshold: f64,
    dominance_ratio: f64,
) -> Option<u32> {
    if !dx.is_finite() || !dy.is_finite() || !threshold.is_finite() || !dominance_ratio.is_finite()
    {
        return None;
    }
    if dx.hypot(dy) < threshold {
        return None;
    }
    let abs_x = dx.abs();
    let abs_y = dy.abs();
    if abs_x >= abs_y * dominance_ratio {
        return Some(if dx > 0.0 { ACTION_BACK } else { ACTION_RECENTS });
    }
    if abs_y >= abs_x * dominance_ratio {
        return Some(if dy > 0.0 {
            ACTION_HOME
        } else {
            ACTION_EXPAND_NOTIFICATIONS
        });
    }
    None
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MouseButtonAction {
    Touch,
    Home,
    Back,
    Ignore,
}

pub fn map_mouse_button(button: u32) -> MouseButtonAction {
    match button {
        1 => MouseButtonAction::Touch,
        2 => MouseButtonAction::Home,
        3 => MouseButtonAction::Back,
        _ => MouseButtonAction::Ignore,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct NormalizedPointer {
    pub x: f64,
    pub y: f64,
    pub inside_video: bool,
}

/// Normalizes widget-space pointer `(x, y)` inside an aspect-fit viewport into `(0..=1, 0..=1)`.
pub fn normalize_pointer(
    surface_x: f64,
    surface_y: f64,
    surface_w: f64,
    surface_h: f64,
    video_w: u32,
    video_h: u32,
) -> NormalizedPointer {
    if surface_w <= 0.0 || surface_h <= 0.0 || video_w == 0 || video_h == 0 {
        return NormalizedPointer {
            x: 0.0,
            y: 0.0,
            inside_video: false,
        };
    }
    let Some((rx, ry, rw, rh)) = aspect_fit_rect(surface_w, surface_h, video_w, video_h) else {
        return NormalizedPointer {
            x: 0.0,
            y: 0.0,
            inside_video: false,
        };
    };
    if rw <= 0.0 || rh <= 0.0 {
        return NormalizedPointer {
            x: 0.0,
            y: 0.0,
            inside_video: false,
        };
    }
    let rel_x = (surface_x - rx) / rw;
    let rel_y = (surface_y - ry) / rh;
    let inside_video = (0.0..=1.0).contains(&rel_x) && (0.0..=1.0).contains(&rel_y);
    NormalizedPointer {
        x: rel_x.clamp(0.0, 1.0),
        y: rel_y.clamp(0.0, 1.0),
        inside_video,
    }
}

pub fn map_scroll_delta(dx: f64, dy: f64, divisor: f64) -> (f64, f64) {
    let div = if divisor.is_finite() && divisor != 0.0 {
        divisor
    } else {
        1.0
    };
    ((dx / div).clamp(-16.0, 16.0), (dy / div).clamp(-16.0, 16.0))
}

#[derive(Clone, Debug, Default)]
pub struct PinchGestureState {
    pub active: bool,
    pub anchor_x: f64,
    pub anchor_y: f64,
    pub half_span: f64,
    pub angle_rad: f64,
    pub display_w: u32,
    pub display_h: u32,
    sources: BTreeSet<u8>,
}

impl PinchGestureState {
    pub const INITIAL_HALF_SPAN: f64 = 0.12;
    pub const MIN_HALF_SPAN: f64 = 0.02;
    pub const MAX_HALF_SPAN: f64 = 0.48;

    pub fn begin(
        &mut self,
        anchor_x: f64,
        anchor_y: f64,
        source: u8,
        display_w: u32,
        display_h: u32,
    ) -> Option<((f64, f64), (f64, f64))> {
        self.sources.insert(source);
        if self.active {
            return None;
        }
        let (cx, cy) = clamp_normalized_point(anchor_x, anchor_y);
        self.active = true;
        self.anchor_x = cx;
        self.anchor_y = cy;
        self.half_span = Self::INITIAL_HALF_SPAN;
        self.angle_rad = 0.0;
        self.display_w = display_w.max(1);
        self.display_h = display_h.max(1);
        self.pair()
    }

    pub fn change(&mut self, magnification: f64) -> Option<((f64, f64), (f64, f64))> {
        if !self.active || !magnification.is_finite() {
            return None;
        }
        self.sources.insert(1);
        let factor = (1.0 + magnification).max(0.05);
        self.half_span = (self.half_span * factor).clamp(Self::MIN_HALF_SPAN, Self::MAX_HALF_SPAN);
        self.pair()
    }

    pub fn rotate_radians(&mut self, delta_rad: f64) -> Option<((f64, f64), (f64, f64))> {
        if !self.active || !delta_rad.is_finite() {
            return None;
        }
        self.sources.insert(2);
        self.angle_rad += delta_rad;
        self.pair()
    }

    pub fn end(&mut self, source: u8) -> Option<((f64, f64), (f64, f64))> {
        self.sources.remove(&source);
        if !self.active || !self.sources.is_empty() {
            return None;
        }
        let pair = self.pair();
        self.active = false;
        self.angle_rad = 0.0;
        pair
    }

    fn pair(&self) -> Option<((f64, f64), (f64, f64))> {
        let (p1, p2) = compute_pinch_points(
            self.anchor_x,
            self.anchor_y,
            self.half_span,
            self.angle_rad,
            self.display_w,
            self.display_h,
        )?;
        let inv_w = 1.0 / f64::from(self.display_w);
        let inv_h = 1.0 / f64::from(self.display_h);
        Some(((p1.0 * inv_w, p1.1 * inv_h), (p2.0 * inv_w, p2.1 * inv_h)))
    }
}

// ---------------------------------------------------------------------------
// Hub navigation section & CLI launch-option parser (replaces NavigationState.cs math)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NavSection {
    #[default]
    Devices,
    Apps,
    Files,
    Settings,
    Help,
}

pub fn parse_nav_section(raw: Option<&str>) -> NavSection {
    match raw.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
        Some("apps") => NavSection::Apps,
        Some("files") => NavSection::Files,
        Some("settings") => NavSection::Settings,
        Some("help") => NavSection::Help,
        _ => NavSection::Devices,
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct LaunchOptions {
    pub initial_section: NavSection,
    pub open_inspector: bool,
    pub theme_override: Option<String>,
    pub enable_settings_toggles: bool,
    pub window_dip_width: Option<f64>,
    pub window_dip_height: Option<f64>,
    pub screenshot_output_path: Option<String>,
    pub screenshot_delay_ms: i32,
    pub preview_adb_devices_file: Option<String>,
    pub preview_h264_file: Option<String>,
}

pub fn parse_launch_args(args: &[String]) -> LaunchOptions {
    let mut section = NavSection::Devices;
    let mut inspector = false;
    let mut theme = None;
    let mut enable_toggles = false;
    let mut width = None;
    let mut height = None;
    let mut screenshot_path = None;
    let mut delay_ms = 900i32;
    let mut preview_devices_file = None;
    let mut preview_h264_file = None;

    let mut i = 0;
    while i < args.len() {
        let arg = args[i].as_str();
        if arg.eq_ignore_ascii_case("--section") && i + 1 < args.len() {
            i += 1;
            section = parse_nav_section(Some(&args[i]));
        } else if arg.eq_ignore_ascii_case("--inspector") && i + 1 < args.len() {
            i += 1;
            inspector = !args[i].eq_ignore_ascii_case("off");
        } else if arg.eq_ignore_ascii_case("--theme") && i + 1 < args.len() {
            i += 1;
            theme = Some(args[i].clone());
        } else if arg.eq_ignore_ascii_case("--demo-toggles-on") {
            enable_toggles = true;
        } else if arg.eq_ignore_ascii_case("--width") && i + 1 < args.len() {
            i += 1;
            if let Ok(w) = args[i].parse::<f64>() {
                if w >= 640.0 && w.is_finite() {
                    width = Some(w);
                }
            }
        } else if arg.eq_ignore_ascii_case("--height") && i + 1 < args.len() {
            i += 1;
            if let Ok(h) = args[i].parse::<f64>() {
                if h >= 480.0 && h.is_finite() {
                    height = Some(h);
                }
            }
        } else if arg.eq_ignore_ascii_case("--screenshot") && i + 1 < args.len() {
            i += 1;
            screenshot_path = Some(args[i].clone());
        } else if arg.eq_ignore_ascii_case("--screenshot-delay-ms") && i + 1 < args.len() {
            i += 1;
            if let Ok(d) = args[i].parse::<i32>() {
                if d >= 100 {
                    delay_ms = d;
                }
            }
        } else if arg.eq_ignore_ascii_case("--preview-adb-devices-file") && i + 1 < args.len() {
            i += 1;
            preview_devices_file = Some(args[i].clone());
        } else if arg.eq_ignore_ascii_case("--preview-h264-file") && i + 1 < args.len() {
            i += 1;
            preview_h264_file = Some(args[i].clone());
        }
        i += 1;
    }

    LaunchOptions {
        initial_section: section,
        open_inspector: inspector,
        theme_override: theme,
        enable_settings_toggles: enable_toggles,
        window_dip_width: width,
        window_dip_height: height,
        screenshot_output_path: screenshot_path,
        screenshot_delay_ms: delay_ms,
        preview_adb_devices_file: preview_devices_file,
        preview_h264_file,
    }
}

#[derive(Clone, Debug, Default)]
pub struct NavigationHistory {
    current: NavSection,
    back_stack: Vec<NavSection>,
}

impl NavigationHistory {
    pub fn current(&self) -> NavSection {
        self.current
    }

    pub fn can_go_back(&self) -> bool {
        !self.back_stack.is_empty()
    }

    pub fn navigate(&mut self, target: NavSection, record_history: bool) -> bool {
        if target == self.current {
            return false;
        }
        if record_history {
            self.back_stack.push(self.current);
        }
        self.current = target;
        true
    }

    pub fn go_back(&mut self) -> Option<NavSection> {
        let prev = self.back_stack.pop()?;
        self.current = prev;
        Some(prev)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn window_zoom_enforces_16pt_delta_fit_ceiling_and_low_res_growth() {
        let phone = Size2D { width: 1080.0, height: 2400.0 };
        let vis = Rect2D { x: 0.0, y: 0.0, width: 1512.0, height: 900.0 };
        let chrome = Size2D { width: 0.0, height: 38.0 };
        let fit = plan_window_zoom(
            phone, 2.0, chrome,
            Rect2D { x: 100.0, y: 0.0, width: 388.0, height: 900.0 },
            vis, Size2D { width: 388.0, height: 862.0 }, ZoomAction::Fit, 0.0,
        ).unwrap();
        assert!(fit.remembered_factor.is_none());
        assert!(!can_zoom_in(phone, 2.0, chrome, vis, fit.content, 0.0));
        assert!(can_zoom_out(phone, 2.0, chrome, vis, fit.content, 0.0));

        let mut cursor = fit.content;
        let mut frame = fit.frame;
        let mut steps = 0;
        while can_zoom_out(phone, 2.0, chrome, vis, cursor, 0.0) {
            let next = plan_window_zoom(
                phone, 2.0, chrome, frame, vis, cursor, ZoomAction::ZoomOut, 0.0,
            ).unwrap();
            assert!(next.content.height < cursor.height - 15.0);
            cursor = next.content;
            frame = next.frame;
            steps += 1;
            assert!(steps < 12);
        }
        assert!((cursor.width - 180.0).abs() < 0.6);
        assert!((cursor.height - 400.0).abs() < 0.6);

        let low_res = Size2D { width: 460.0, height: 1024.0 };
        let big_vis = Rect2D { x: 0.0, y: 0.0, width: 2560.0, height: 1400.0 };
        assert!(can_zoom_in(low_res, 2.0, chrome, big_vis, low_res, 0.0));
        let grown = plan_window_zoom(
            low_res, 2.0, chrome,
            Rect2D { x: 100.0, y: 100.0, width: 460.0, height: 1062.0 },
            big_vis, low_res, ZoomAction::ZoomIn, 0.0,
        ).unwrap();
        assert!(grown.content.height > low_res.height);
        let constrained = constrain_window_frame_size(
            Size2D { width: 150.0, height: 350.0 }, phone, chrome, vis, 220.0,
        );
        assert!((constrained.width - 220.0).abs() < 0.6);
    }

    #[test]
    fn gestures_pinch_pointer_and_nav_behave_deterministically() {
        assert_eq!(dominant_swipe_action(0.15, 0.0, 0.12, 1.5), Some(ACTION_BACK));
        assert_eq!(dominant_swipe_action(-0.15, 0.0, 0.12, 1.5), Some(ACTION_RECENTS));
        assert_eq!(dominant_swipe_action(0.0, 0.15, 0.12, 1.5), Some(ACTION_HOME));
        assert_eq!(dominant_swipe_action(0.0, -0.15, 0.12, 1.5), Some(ACTION_EXPAND_NOTIFICATIONS));
        assert_eq!(dominant_swipe_action(0.12, 0.12, 0.12, 1.5), None);
        assert_eq!(clamp_normalized_point(f64::NAN, 1.5), (0.5, 1.0));

        let mut pinch = PinchGestureState::default();
        let start = pinch.begin(0.5, 0.5, 1, 1080, 2400).unwrap();
        let d0 = ((start.1 .0 - start.0 .0) * 1080.0).hypot((start.1 .1 - start.0 .1) * 2400.0);
        let rot = pinch.rotate_radians(std::f64::consts::FRAC_PI_2).unwrap();
        let d1 = ((rot.1 .0 - rot.0 .0) * 1080.0).hypot((rot.1 .1 - rot.0 .1) * 2400.0);
        assert!((d0 - d1).abs() < 0.05);
        assert!(pinch.end(1).is_none());
        assert!(pinch.end(2).is_some());

        let ptr = normalize_pointer(500.0, 500.0, 1000.0, 1000.0, 1080, 2400);
        assert!(ptr.inside_video);
        assert!((ptr.x - 0.5).abs() < 0.01);
        assert_eq!(map_mouse_button(2), MouseButtonAction::Home);
        assert_eq!(map_mouse_button(3), MouseButtonAction::Back);

        let args: Vec<String> = [
            "--section", "settings", "--inspector", "off", "--theme", "dark",
            "--demo-toggles-on", "--width", "1440", "--height", "900",
            "--screenshot", "out.png", "--screenshot-delay-ms", "1200",
        ].into_iter().map(String::from).collect();
        let opts = parse_launch_args(&args);
        assert_eq!(opts.initial_section, NavSection::Settings);
        assert!(!opts.open_inspector);
        assert_eq!(opts.theme_override.as_deref(), Some("dark"));
        assert!(opts.enable_settings_toggles);
        assert_eq!(opts.window_dip_width, Some(1440.0));
        assert_eq!(opts.screenshot_delay_ms, 1200);

        let mut nav = NavigationHistory::default();
        assert!(nav.navigate(NavSection::Files, true));
        assert!(!nav.navigate(NavSection::Files, true));
        assert!(nav.navigate(NavSection::Settings, true));
        assert_eq!(nav.go_back(), Some(NavSection::Files));
        assert_eq!(nav.go_back(), Some(NavSection::Devices));
        assert_eq!(nav.go_back(), None);
    }
}
