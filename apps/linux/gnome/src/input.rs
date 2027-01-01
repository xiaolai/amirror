//! Pure input coordinate clamping, mouse-button mapping, scroll scaling, and GDK->Android keymap.

use gtk4::gdk::Key;
use gtk4::glib::translate::FromGlib;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MouseButtonAction {
    Touch,
    Home,
    Back,
    Ignore,
}

pub fn map_mouse_button_action(button: u32) -> MouseButtonAction {
    match button {
        1 => MouseButtonAction::Touch,
        2 => MouseButtonAction::Home,
        3 => MouseButtonAction::Back,
        _ => MouseButtonAction::Ignore,
    }
}

/// Computes the aspect-fit rectangle `(left, top, width, height)` of a decoded video frame
/// centered inside a widget of size `(view_w, view_h)`.
pub fn aspect_fit_rect(view_w: f64, view_h: f64, frame_w: u32, frame_h: u32) -> (f64, f64, f64, f64) {
    if view_w <= 0.0 || view_h <= 0.0 {
        return (0.0, 0.0, 0.0, 0.0);
    }
    if frame_w == 0 || frame_h == 0 {
        return (0.0, 0.0, view_w, view_h);
    }
    let scale = (view_w / f64::from(frame_w)).min(view_h / f64::from(frame_h));
    let rw = (f64::from(frame_w) * scale).max(1.0);
    let rh = (f64::from(frame_h) * scale).max(1.0);
    ((view_w - rw) * 0.5, (view_h - rh) * 0.5, rw, rh)
}

/// Maps widget-space coordinates `(x, y)` inside an aspect-fit viewport to clamped normalized
/// device coordinates `(0.0..=1.0, 0.0..=1.0)`. Returns `None` if the viewport is degenerate.
pub fn map_pointer_to_normalized(
    x: f64,
    y: f64,
    view_w: f64,
    view_h: f64,
    frame_w: u32,
    frame_h: u32,
) -> Option<(f64, f64)> {
    let (rx, ry, rw, rh) = aspect_fit_rect(view_w, view_h, frame_w, frame_h);
    if rw <= 0.0 || rh <= 0.0 {
        return None;
    }
    let nx = ((x - rx) / rw).clamp(0.0, 1.0);
    let ny = ((y - ry) / rh).clamp(0.0, 1.0);
    Some((nx, ny))
}

/// Normalizes GTK scroll deltas into scrcpy scroll units (`-16.0..=16.0`).
pub fn map_scroll_delta(dx: f64, dy: f64) -> (f64, f64) {
    let sx = (-dx).clamp(-16.0, 16.0);
    let sy = (-dy).clamp(-16.0, 16.0);
    (sx, sy)
}

/// Maps common GDK4 keyvals to Android `KeyEvent.KEYCODE_*` constants.
pub fn map_gdk_keyval_to_android_keycode(keyval: u32) -> Option<i32> {
    let kv = unsafe { Key::from_glib(keyval) };
    let code = match kv {
        Key::Return | Key::KP_Enter => 66,
        Key::BackSpace => 67,
        Key::Delete | Key::KP_Delete => 112,
        Key::Tab | Key::ISO_Left_Tab => 61,
        Key::Escape => 111,
        Key::space => 62,
        Key::Up | Key::KP_Up => 19,
        Key::Down | Key::KP_Down => 20,
        Key::Left | Key::KP_Left => 21,
        Key::Right | Key::KP_Right => 22,
        Key::Home | Key::KP_Home => 122,
        Key::End | Key::KP_End => 123,
        Key::Page_Up | Key::KP_Page_Up => 92,
        Key::Page_Down | Key::KP_Page_Down => 93,
        Key::minus | Key::underscore => 69,
        Key::equal | Key::plus => 70,
        Key::bracketleft | Key::braceleft => 71,
        Key::bracketright | Key::braceright => 72,
        Key::backslash | Key::bar => 73,
        Key::semicolon | Key::colon => 74,
        Key::apostrophe | Key::quotedbl => 75,
        Key::slash | Key::question => 76,
        Key::comma | Key::less => 55,
        Key::period | Key::greater => 56,
        Key::grave | Key::asciitilde => 68,
        _ => {
            if let Some(ch) = kv.to_unicode() {
                let lower = ch.to_ascii_lowercase();
                if lower.is_ascii_lowercase() {
                    return Some(29 + (lower as u8 - b'a') as i32);
                }
                if ch.is_ascii_digit() {
                    return Some(7 + (ch as u8 - b'0') as i32);
                }
            }
            return None;
        }
    };
    Some(code)
}

/// Converts GDK modifier masks to Android `KeyEvent.META_*` flags (Ctrl/Shift/Alt/Super).
pub fn map_gdk_modifiers_to_android_meta(state: gtk4::gdk::ModifierType) -> i32 {
    let mut meta = 0i32;
    if state.contains(gtk4::gdk::ModifierType::SHIFT_MASK) {
        meta |= 0x01; // META_SHIFT_ON
    }
    if state.contains(gtk4::gdk::ModifierType::ALT_MASK) {
        meta |= 0x02; // META_ALT_ON
    }
    if state.contains(gtk4::gdk::ModifierType::CONTROL_MASK) {
        meta |= 0x1000; // META_CTRL_ON
    }
    if state.contains(gtk4::gdk::ModifierType::SUPER_MASK) {
        meta |= 0x10000; // META_META_ON
    }
    meta
}

pub const PINCH_PTR_FIRST: u64 = 1;
pub const PINCH_PTR_SECOND: u64 = 2;
pub const DISPLAY_ACTION_RESIZE: u32 = 6;
pub const DISPLAY_ACTION_RESET_VIDEO: u32 = 7;

#[derive(Clone, Copy, Debug)]
pub struct PinchPoint { pub pointer_id: u64, pub action: u32, pub nx: f64, pub ny: f64 }

#[derive(Default)]
pub struct PinchTracker { active: bool, cx: f64, cy: f64, half_span: f64, vw: u32, vh: u32 }

impl PinchTracker {
    fn pair<F: FnOnce(f64, f64, f64, f64, u32, u32) -> Option<((f64, f64), (f64, f64))>>(&self, action: u32, solver: F) -> Vec<PinchPoint> {
        let Some(((x1, y1), (x2, y2))) = solver(self.cx, self.cy, self.half_span, 0.0, self.vw, self.vh) else { return Vec::new(); };
        let (a, b) = (PinchPoint { pointer_id: PINCH_PTR_FIRST, action, nx: x1 / f64::from(self.vw), ny: y1 / f64::from(self.vh) },
                      PinchPoint { pointer_id: PINCH_PTR_SECOND, action, nx: x2 / f64::from(self.vw), ny: y2 / f64::from(self.vh) });
        if action == 1 { vec![b, a] } else { vec![a, b] }
    }
    pub fn begin<F: FnOnce(f64, f64, f64, f64, u32, u32) -> Option<((f64, f64), (f64, f64))>>(&mut self, cx: f64, cy: f64, vw: u32, vh: u32, s: F) -> Vec<PinchPoint> {
        self.active = true; self.cx = cx.clamp(0.0, 1.0); self.cy = cy.clamp(0.0, 1.0);
        self.half_span = 0.12; self.vw = vw.max(1); self.vh = vh.max(1); self.pair(0, s)
    }
    pub fn scale<F: FnOnce(f64, f64, f64, f64, u32, u32) -> Option<((f64, f64), (f64, f64))>>(&mut self, f: f64, s: F) -> Vec<PinchPoint> {
        if !self.active || !f.is_finite() { return Vec::new(); }
        self.half_span = (self.half_span * f.max(0.05)).clamp(0.02, 0.48); self.pair(2, s)
    }
    pub fn end<F: FnOnce(f64, f64, f64, f64, u32, u32) -> Option<((f64, f64), (f64, f64))>>(&mut self, s: F) -> Vec<PinchPoint> {
        if !self.active { return Vec::new(); }
        let out = self.pair(1, s); self.active = false; out
    }
}

pub fn should_skip_flex_resize(last_frame: u64, pending: u64, tw: u32, th: u32, force: bool) -> bool {
    if force { return false; }
    if pending != 0 {
        return ((pending >> 32) as u32).abs_diff(tw) <= 2 && (pending as u32).abs_diff(th) <= 2;
    }
    ((last_frame >> 32) as u32).abs_diff(tw) <= 2 && (last_frame as u32).abs_diff(th) <= 2
}
