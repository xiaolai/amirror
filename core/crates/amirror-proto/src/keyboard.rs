//! UHID 6KRO boot-keyboard descriptor, per-`ro.serialno` support cache,
//! and SDK `INJECT_KEYCODE` fallback FSM with modifier/key hygiene.

use std::collections::BTreeMap;

pub const KB_MODE_UHID: u64 = 0;
pub const KB_MODE_SDK: u64 = 1;

pub const UHID_CACHE_UNKNOWN: u64 = 0;
pub const UHID_CACHE_SUPPORTED: u64 = 1;
pub const UHID_CACHE_UNSUPPORTED: u64 = 2;

pub const KB_EVENT_NOOP: u64 = 0;
pub const KB_EVENT_PROBE_OK: u64 = 1;
pub const KB_EVENT_PROBE_FAIL: u64 = 2;
pub const KB_EVENT_RUNTIME_UHID_ERR: u64 = 3;
pub const KB_EVENT_KEY_DOWN: u64 = 4;
pub const KB_EVENT_KEY_UP: u64 = 5;
pub const KB_EVENT_CAPSLOCK_FLAGS_CHANGED: u64 = 6;
pub const KB_EVENT_CMD_DOWN: u64 = 7;
pub const KB_EVENT_CMD_UP: u64 = 8;
pub const KB_EVENT_DISCONNECT: u64 = 9;
pub const KB_EVENT_RECONNECT: u64 = 10;
pub const KB_EVENT_FOCUS_LOSS: u64 = 11;

pub const KB_EMIT_NONE: u64 = 0;
pub const KB_EMIT_KEY_DOWN_ONLY: u64 = 1;
pub const KB_EMIT_KEY_UP_ONLY: u64 = 2;
pub const KB_EMIT_SYNTH_KEY_DOWN_THEN_UP: u64 = 3;
pub const KB_EMIT_CAPSLOCK_TOGGLE_DOWN_UP: u64 = 4;
pub const KB_EMIT_RELEASE_ALL_RESET_MODS: u64 = 5;

/// Standard USB HID keyboard report descriptor matching scrcpy `SC_HID_KEYBOARD_REPORT_DESC`
/// (63 bytes: 8-bit modifier input, 8-bit reserved, 5-bit LED output + 3-bit padding, 6-byte key array).
pub const BOOT_KEYBOARD_REPORT_DESC: &[u8] = &[
    0x05, 0x01, // Usage Page (Generic Desktop)
    0x09, 0x06, // Usage (Keyboard)
    0xA1, 0x01, // Collection (Application)
    0x05, 0x07, // Usage Page (Key Codes)
    0x19, 0xE0, // Usage Minimum (224)
    0x29, 0xE7, // Usage Maximum (231)
    0x15, 0x00, // Logical Minimum (0)
    0x25, 0x01, // Logical Maximum (1)
    0x75, 0x01, // Report Size (1)
    0x95, 0x08, // Report Count (8)
    0x81, 0x02, // Input (Data, Variable, Absolute): Modifier byte
    0x75, 0x08, // Report Size (8)
    0x95, 0x01, // Report Count (1)
    0x81, 0x01, // Input (Constant): Reserved byte
    0x05, 0x08, // Usage Page (LEDs)
    0x19, 0x01, // Usage Minimum (1)
    0x29, 0x05, // Usage Maximum (5)
    0x75, 0x01, // Report Size (1)
    0x95, 0x05, // Report Count (5)
    0x91, 0x02, // Output (Data, Variable, Absolute): LED report
    0x75, 0x03, // Report Size (3)
    0x95, 0x01, // Report Count (1)
    0x91, 0x01, // Output (Constant): LED padding
    0x05, 0x07, // Usage Page (Key Codes)
    0x19, 0x00, // Usage Minimum (0)
    0x29, 0x65, // Usage Maximum (101)
    0x15, 0x00, // Logical Minimum (0)
    0x25, 0x65, // Logical Maximum (101)
    0x75, 0x08, // Report Size (8)
    0x95, 0x06, // Report Count (6)
    0x81, 0x00, // Input (Data, Array): Keys
    0xC0, // End Collection
];

pub const DEFAULT_UHID_KEYBOARD_ID: u16 = 1;

pub fn kb_next_mode(mode: u64, cached_uhid: u64, event: u64) -> u64 {
    if event == 2 || event == 3 || cached_uhid == 2 {
        KB_MODE_SDK
    } else if event == 1 || mode == 0 {
        KB_MODE_UHID
    } else {
        KB_MODE_SDK
    }
}

pub fn kb_next_cached_uhid(cached_uhid: u64, event: u64) -> u64 {
    if event == 2 || event == 3 {
        return UHID_CACHE_UNSUPPORTED;
    }
    if cached_uhid == 2 { return 2; }
    if event == 1 || cached_uhid == 1 {
        UHID_CACHE_SUPPORTED
    } else {
        UHID_CACHE_UNKNOWN
    }
}

pub fn kb_next_cmd_held(cmd_held: u64, event: u64) -> u64 {
    if event == 7 {
        1
    } else if matches!(event, 2 | 3 | 8 | 9 | 10 | 11) || cmd_held == 0 {
        0
    } else {
        1
    }
}

pub fn kb_next_held_keys(held_keys: u64, cmd_held: u64, event: u64) -> u64 {
    if kb_release_all(event) != 0 {
        0
    } else if event == 4 {
        if cmd_held != 0 {
            held_keys
        } else if held_keys < u32::MAX as u64 {
            held_keys + 1
        } else {
            held_keys
        }
    } else if event == 5 {
        held_keys.saturating_sub(1)
    } else {
        held_keys
    }
}

pub fn kb_release_all(event: u64) -> u64 {
    u64::from(matches!(event, 2 | 3 | 9 | 10 | 11))
}

pub fn kb_schedule_uhid_reconnect(mode: u64, cached_uhid: u64, event: u64) -> u64 {
    u64::from((event == 2 || event == 3) && mode == 0 && cached_uhid != 2)
}

pub fn kb_key_emit(cmd_held: u64, event: u64) -> u64 {
    if kb_release_all(event) != 0 {
        KB_EMIT_RELEASE_ALL_RESET_MODS
    } else if event == 4 {
        if cmd_held == 0 { 1 } else { 3 }
    } else if event == 5 {
        KB_EMIT_KEY_UP_ONLY
    } else if event == 6 {
        KB_EMIT_CAPSLOCK_TOGGLE_DOWN_UP
    } else {
        KB_EMIT_NONE
    }
}

/// 8-byte USB HID Boot Keyboard input report (`[modifiers, 0, key0..key5]`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct HidKeyboardReport {
    pub modifiers: u8,
    pub keys: [u8; 6],
}

impl HidKeyboardReport {
    pub fn to_bytes(self) -> [u8; 8] {
        [
            self.modifiers,
            0,
            self.keys[0],
            self.keys[1],
            self.keys[2],
            self.keys[3],
            self.keys[4],
            self.keys[5],
        ]
    }

    pub fn press(&mut self, hid_usage: u8) -> bool {
        if self.keys.contains(&hid_usage) {
            return true;
        }
        if let Some(slot) = self.keys.iter_mut().find(|k| **k == 0) {
            *slot = hid_usage;
            return true;
        }
        false
    }

    pub fn release(&mut self, hid_usage: u8) {
        for slot in &mut self.keys {
            if *slot == hid_usage {
                *slot = 0;
            }
        }
    }

    pub fn clear(&mut self) {
        self.modifiers = 0;
        self.keys = [0; 6];
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KeyboardTransition {
    pub mode: u64,
    pub cached_uhid: u64,
    pub held_keys: u64,
    pub cmd_held: u64,
    pub release_all: bool,
    pub schedule_uhid_reconnect: bool,
    pub emit: u64,
}

#[derive(Clone, Debug, Default)]
pub struct KeyboardModeFsm {
    pub mode: u64,
    pub cached_uhid: u64,
    pub held_keys: u64,
    pub cmd_held: u64,
    pub report: HidKeyboardReport,
}

impl KeyboardModeFsm {
    pub fn from_cached(cached_uhid: u64) -> Self {
        let mode = if cached_uhid == UHID_CACHE_UNSUPPORTED {
            KB_MODE_SDK
        } else {
            KB_MODE_UHID
        };
        Self {
            mode,
            cached_uhid,
            held_keys: 0,
            cmd_held: 0,
            report: HidKeyboardReport::default(),
        }
    }

    pub fn apply(&mut self, event: u64) -> KeyboardTransition {
        let release_all = kb_release_all(event) != 0;
        let schedule_uhid_reconnect =
            kb_schedule_uhid_reconnect(self.mode, self.cached_uhid, event) != 0;
        let emit = kb_key_emit(self.cmd_held, event);
        self.mode = kb_next_mode(self.mode, self.cached_uhid, event);
        self.cached_uhid = kb_next_cached_uhid(self.cached_uhid, event);
        self.held_keys = kb_next_held_keys(self.held_keys, self.cmd_held, event);
        self.cmd_held = kb_next_cmd_held(self.cmd_held, event);
        if release_all {
            self.report.clear();
        }
        KeyboardTransition {
            mode: self.mode,
            cached_uhid: self.cached_uhid,
            held_keys: self.held_keys,
            cmd_held: self.cmd_held,
            release_all,
            schedule_uhid_reconnect,
            emit,
        }
    }
}

/// Per-`ro.serialno` sticky UHID capability cache.
#[derive(Clone, Debug, Default)]
pub struct UhidSupportCache {
    by_serial: BTreeMap<String, u64>,
}

impl UhidSupportCache {
    pub fn get(&self, serial: &str) -> u64 {
        self.by_serial
            .get(serial)
            .copied()
            .unwrap_or(UHID_CACHE_UNKNOWN)
    }

    pub fn record_event(&mut self, serial: &str, event: u64) -> u64 {
        let prev = self.get(serial);
        let next = kb_next_cached_uhid(prev, event);
        self.by_serial.insert(serial.to_string(), next);
        next
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn boot_keyboard_report_desc_matches_scrcpy_63_byte_spec() {
        const EXPECTED: [u8; 63] = [
            0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
            0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7,
            0x15, 0x00, 0x25, 0x01, 0x75, 0x01,
            0x95, 0x08, 0x81, 0x02,
            0x75, 0x08, 0x95, 0x01, 0x81, 0x01,
            0x05, 0x08, 0x19, 0x01, 0x29, 0x05,
            0x75, 0x01, 0x95, 0x05, 0x91, 0x02,
            0x75, 0x03, 0x95, 0x01, 0x91, 0x01,
            0x05, 0x07, 0x19, 0x00, 0x29, 0x65,
            0x15, 0x00, 0x25, 0x65, 0x75, 0x08,
            0x95, 0x06, 0x81, 0x00,
            0xC0,
        ];
        assert_eq!(BOOT_KEYBOARD_REPORT_DESC.len(), 63);
        assert_eq!(BOOT_KEYBOARD_REPORT_DESC, EXPECTED);
    }

    #[test]
    fn uhid_fallback_is_sticky_and_schedules_once() {
        let mut fsm = KeyboardModeFsm::from_cached(UHID_CACHE_UNKNOWN);
        assert_eq!(fsm.apply(KB_EVENT_PROBE_OK).cached_uhid, UHID_CACHE_SUPPORTED);
        assert_eq!(fsm.apply(KB_EVENT_CMD_DOWN).cmd_held, 1);
        let cmd_key = fsm.apply(KB_EVENT_KEY_DOWN);
        assert_eq!(cmd_key.emit, KB_EMIT_SYNTH_KEY_DOWN_THEN_UP);
        assert_eq!(cmd_key.held_keys, 0);
        let caps = fsm.apply(KB_EVENT_CAPSLOCK_FLAGS_CHANGED);
        assert_eq!(caps.emit, KB_EMIT_CAPSLOCK_TOGGLE_DOWN_UP);

        let err1 = fsm.apply(KB_EVENT_RUNTIME_UHID_ERR);
        assert_eq!(err1.mode, KB_MODE_SDK);
        assert_eq!(err1.cached_uhid, UHID_CACHE_UNSUPPORTED);
        assert!(err1.release_all);
        assert!(err1.schedule_uhid_reconnect);
        assert_eq!(err1.cmd_held, 0);

        let err2 = fsm.apply(KB_EVENT_RUNTIME_UHID_ERR);
        assert!(!err2.schedule_uhid_reconnect);
        let late_ok = fsm.apply(KB_EVENT_PROBE_OK);
        assert_eq!(late_ok.mode, KB_MODE_SDK);
        assert_eq!(late_ok.cached_uhid, UHID_CACHE_UNSUPPORTED);
    }
}
