//! Strict `scrcpy-server` 5.0.1 device-message framer (NO 256 KB buffer wipe!)
//! and client control-message encoders.

/// scrcpy clipboard payload maximum matching `SpinaDefaults.maxClipboardBytes`
/// (`(1 << 18) - 14 = 262_130`, leaving headroom for the 14B `SET_CLIPBOARD` header).
pub const MAX_CLIPBOARD_BYTES: u64 = 262_130;

/// Maximum bounded `UHID_OUTPUT` payload size (bytes).
pub const MAX_UHID_OUTPUT_BYTES: u64 = 4_096;

pub const DEVICE_MSG_TYPE_CLIPBOARD: u8 = 0;
pub const DEVICE_MSG_TYPE_ACK_CLIPBOARD: u8 = 1;
pub const DEVICE_MSG_TYPE_UHID_OUTPUT: u8 = 2;

pub const CTRL_TYPE_INJECT_KEYCODE: u8 = 0;
pub const CTRL_TYPE_INJECT_TEXT: u8 = 1;
pub const CTRL_TYPE_INJECT_TOUCH_EVENT: u8 = 2;
pub const CTRL_TYPE_INJECT_SCROLL_EVENT: u8 = 3;
pub const CTRL_TYPE_BACK_OR_SCREEN_ON: u8 = 4;
pub const CTRL_TYPE_EXPAND_NOTIFICATION_PANEL: u8 = 5;
pub const CTRL_TYPE_EXPAND_SETTINGS_PANEL: u8 = 6;
pub const CTRL_TYPE_COLLAPSE_PANELS: u8 = 7;
pub const CTRL_TYPE_GET_CLIPBOARD: u8 = 8;
pub const CTRL_TYPE_SET_CLIPBOARD: u8 = 9;
pub const CTRL_TYPE_SET_DISPLAY_POWER: u8 = 10;
pub const CTRL_TYPE_ROTATE_DEVICE: u8 = 11;
pub const CTRL_TYPE_UHID_CREATE: u8 = 12;
pub const CTRL_TYPE_UHID_INPUT: u8 = 13;
pub const CTRL_TYPE_UHID_DESTROY: u8 = 14;
/// Verified against `scrcpy-server` 5.0.1 `ControlMessage.TYPE_RESET_VIDEO`.
pub const CTRL_TYPE_RESET_VIDEO: u8 = 17;
/// Verified against `scrcpy-server` 5.0.1 `ControlMessage.TYPE_RESIZE_DISPLAY`.
pub const CTRL_TYPE_RESIZE_DISPLAY: u8 = 21;

pub const COPY_KEY_NONE: u8 = 0;
pub const COPY_KEY_COPY: u8 = 1;
pub const COPY_KEY_CUT: u8 = 2;

#[repr(u64)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeviceMsgStatus {
    Incomplete = 0,
    OkClipboard = 1,
    OkAckClipboard = 2,
    OkUhidOutput = 3,
    InvalidLength = 4,
    UnknownType = 5,
}

#[repr(u64)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DeviceMsgAction {
    WaitMore = 0,
    DispatchAndAdvance = 1,
    TeardownFailClosed = 2,
}

/// Pure Stage 1-proved status classifier for `scrcpy-server` 5.0.1 device messages.
pub fn scrcpy_device_msg_status(buf_len: u64, msg_type: u64, len_field: u64) -> u64 {
    let status = if buf_len == 0 {
        DeviceMsgStatus::Incomplete
    } else if msg_type == 0 {
        if buf_len < 5 {
            DeviceMsgStatus::Incomplete
        } else if len_field > 262_130 {
            DeviceMsgStatus::InvalidLength
        } else if buf_len - 5 < len_field {
            DeviceMsgStatus::Incomplete
        } else {
            DeviceMsgStatus::OkClipboard
        }
    } else if msg_type == 1 {
        if buf_len < 9 {
            DeviceMsgStatus::Incomplete
        } else {
            DeviceMsgStatus::OkAckClipboard
        }
    } else if msg_type == 2 {
        if buf_len < 5 {
            DeviceMsgStatus::Incomplete
        } else if len_field > 4_096 {
            DeviceMsgStatus::InvalidLength
        } else if buf_len - 5 < len_field {
            DeviceMsgStatus::Incomplete
        } else {
            DeviceMsgStatus::OkUhidOutput
        }
    } else {
        DeviceMsgStatus::UnknownType
    };
    status as u64
}

/// Exact bytes consumed by a valid framed message (`0` on `Incomplete`, `InvalidLength`, or `UnknownType`).
pub fn scrcpy_device_msg_consumed(buf_len: u64, msg_type: u64, len_field: u64) -> u64 {
    match scrcpy_device_msg_status(buf_len, msg_type, len_field) {
        1 | 3 => 5 + len_field,
        2 => 9,
        _ => 0,
    }
}

/// Control-loop action derived from `scrcpy_device_msg_status`.
pub fn scrcpy_device_msg_action(status: u64) -> u64 {
    let action = if status == 0 {
        DeviceMsgAction::WaitMore
    } else if status <= 3 {
        DeviceMsgAction::DispatchAndAdvance
    } else {
        DeviceMsgAction::TeardownFailClosed
    };
    action as u64
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ScrcpyDeviceMessage {
    Clipboard(String),
    AckClipboard { sequence: u64 },
    UhidOutput { id: u16, data: Vec<u8> },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ParseDeviceMsgOutcome {
    Incomplete,
    Message {
        msg: ScrcpyDeviceMessage,
        consumed: usize,
    },
    InvalidLength {
        msg_type: u8,
        len: u64,
    },
    UnknownType(u8),
    InvalidUtf8,
}

/// Strictly parses one `scrcpy-server` 5.0.1 device message from the front of `buf`.
/// Never clears or skips unknown bytes on error; caller must tear down the stream fail-closed.
pub fn parse_device_message(buf: &[u8]) -> ParseDeviceMsgOutcome {
    if buf.is_empty() {
        return ParseDeviceMsgOutcome::Incomplete;
    }
    let msg_type = buf[0];
    let len_field = match msg_type {
        DEVICE_MSG_TYPE_CLIPBOARD if buf.len() >= 5 => {
            u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as u64
        }
        DEVICE_MSG_TYPE_UHID_OUTPUT if buf.len() >= 5 => {
            u16::from_be_bytes([buf[3], buf[4]]) as u64
        }
        _ => 0,
    };
    let status = scrcpy_device_msg_status(buf.len() as u64, msg_type as u64, len_field);
    match status {
        0 => ParseDeviceMsgOutcome::Incomplete,
        1 => {
            let consumed = scrcpy_device_msg_consumed(buf.len() as u64, msg_type as u64, len_field) as usize;
            match std::str::from_utf8(&buf[5..consumed]) {
                Ok(text) => ParseDeviceMsgOutcome::Message {
                    msg: ScrcpyDeviceMessage::Clipboard(text.to_string()),
                    consumed,
                },
                Err(_) => ParseDeviceMsgOutcome::InvalidUtf8,
            }
        }
        2 => {
            let seq = u64::from_be_bytes([
                buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7], buf[8],
            ]);
            ParseDeviceMsgOutcome::Message {
                msg: ScrcpyDeviceMessage::AckClipboard { sequence: seq },
                consumed: 9,
            }
        }
        3 => {
            let id = u16::from_be_bytes([buf[1], buf[2]]);
            let consumed = scrcpy_device_msg_consumed(buf.len() as u64, msg_type as u64, len_field) as usize;
            ParseDeviceMsgOutcome::Message {
                msg: ScrcpyDeviceMessage::UhidOutput {
                    id,
                    data: buf[5..consumed].to_vec(),
                },
                consumed,
            }
        }
        4 => ParseDeviceMsgOutcome::InvalidLength {
            msg_type,
            len: len_field,
        },
        _ => ParseDeviceMsgOutcome::UnknownType(msg_type),
    }
}

/// Encodes `INJECT_KEYCODE` (type 0, 14 bytes).
pub fn encode_inject_keycode(action: u8, keycode: u32, repeat: u32, meta_state: u32) -> [u8; 14] {
    let mut out = [0u8; 14];
    out[0] = CTRL_TYPE_INJECT_KEYCODE;
    out[1] = action;
    out[2..6].copy_from_slice(&keycode.to_be_bytes());
    out[6..10].copy_from_slice(&repeat.to_be_bytes());
    out[10..14].copy_from_slice(&meta_state.to_be_bytes());
    out
}

/// Encodes `INJECT_TEXT` (type 1, UTF-8 capped at `MAX_CLIPBOARD_BYTES` or rejected).
pub fn encode_inject_text(text: &str) -> Result<Vec<u8>, &'static str> {
    let raw = text.as_bytes();
    if raw.len() as u64 > MAX_CLIPBOARD_BYTES {
        return Err("text exceeds clipboard/text limit");
    }
    let mut out = Vec::with_capacity(5 + raw.len());
    out.push(CTRL_TYPE_INJECT_TEXT);
    out.extend_from_slice(&(raw.len() as u32).to_be_bytes());
    out.extend_from_slice(raw);
    Ok(out)
}

/// Encodes `pressure` in `[0.0, 1.0]` to scrcpy unsigned 16-bit fixed-point.
fn to_u16_fixed_point(value: f32) -> u16 {
    let clamped = if value.is_finite() {
        value.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let scaled = (clamped * 65536.0).round() as u32;
    scaled.min(u16::MAX as u32) as u16
}

/// Encodes scroll delta normalized to `[-1.0, 1.0]` to scrcpy signed 16-bit fixed-point.
fn to_i16_fixed_point(value: f32) -> i16 {
    let clamped = if value.is_finite() {
        value.clamp(-1.0, 1.0)
    } else {
        0.0
    };
    let scaled = (clamped * 32768.0).round() as i32;
    scaled.clamp(i16::MIN as i32, i16::MAX as i32) as i16
}

/// Encodes `INJECT_TOUCH_EVENT` (type 2, 32 bytes).
#[allow(clippy::too_many_arguments)]
pub fn encode_inject_touch(
    action: u8,
    pointer_id: u64,
    x: i32,
    y: i32,
    width: u16,
    height: u16,
    pressure: f32,
    action_button: u32,
    buttons: u32,
) -> [u8; 32] {
    let mut out = [0u8; 32];
    out[0] = CTRL_TYPE_INJECT_TOUCH_EVENT;
    out[1] = action;
    out[2..10].copy_from_slice(&pointer_id.to_be_bytes());
    out[10..14].copy_from_slice(&x.to_be_bytes());
    out[14..18].copy_from_slice(&y.to_be_bytes());
    out[18..20].copy_from_slice(&width.to_be_bytes());
    out[20..22].copy_from_slice(&height.to_be_bytes());
    out[22..24].copy_from_slice(&to_u16_fixed_point(pressure).to_be_bytes());
    out[24..28].copy_from_slice(&action_button.to_be_bytes());
    out[28..32].copy_from_slice(&buttons.to_be_bytes());
    out
}

/// Encodes `INJECT_SCROLL_EVENT` (type 3, 21 bytes).
/// Matches `scrcpy-server` 5.0.1 `ControlMessageReader.java:123-125`:
/// the wire range is `[-16, 16]` mapped onto signed 16-bit fixed-point `[-1, 1]`,
/// so wheel units are divided by `16.0` (`delta = 1.0 -> 0x0800`).
pub fn encode_inject_scroll(
    x: i32,
    y: i32,
    width: u16,
    height: u16,
    h_scroll: f32,
    v_scroll: f32,
    buttons: u32,
) -> [u8; 21] {
    let mut out = [0u8; 21];
    out[0] = CTRL_TYPE_INJECT_SCROLL_EVENT;
    out[1..5].copy_from_slice(&x.to_be_bytes());
    out[5..9].copy_from_slice(&y.to_be_bytes());
    out[9..11].copy_from_slice(&width.to_be_bytes());
    out[11..13].copy_from_slice(&height.to_be_bytes());
    out[13..15].copy_from_slice(&to_i16_fixed_point(h_scroll / 16.0).to_be_bytes());
    out[15..17].copy_from_slice(&to_i16_fixed_point(v_scroll / 16.0).to_be_bytes());
    out[17..21].copy_from_slice(&buttons.to_be_bytes());
    out
}

/// Encodes `BACK_OR_SCREEN_ON` (type 4, 2 bytes).
pub fn encode_back_or_screen_on(action: u8) -> [u8; 2] {
    [CTRL_TYPE_BACK_OR_SCREEN_ON, action]
}

/// Encodes `EXPAND_NOTIFICATION_PANEL` (type 5, 1 byte).
pub fn encode_expand_notification_panel() -> [u8; 1] {
    [CTRL_TYPE_EXPAND_NOTIFICATION_PANEL]
}

/// Encodes `EXPAND_SETTINGS_PANEL` (type 6, 1 byte).
pub fn encode_expand_settings_panel() -> [u8; 1] {
    [CTRL_TYPE_EXPAND_SETTINGS_PANEL]
}

/// Encodes `COLLAPSE_PANELS` (type 7, 1 byte).
pub fn encode_collapse_panels() -> [u8; 1] {
    [CTRL_TYPE_COLLAPSE_PANELS]
}

/// Encodes `GET_CLIPBOARD` (type 8, 2 bytes).
pub fn encode_get_clipboard(copy_key: u8) -> [u8; 2] {
    [CTRL_TYPE_GET_CLIPBOARD, copy_key]
}

/// Encodes `SET_CLIPBOARD` (type 9, 14 + UTF-8 bytes, capped at `MAX_CLIPBOARD_BYTES`).
pub fn encode_set_clipboard(sequence: u64, paste: bool, text: &str) -> Result<Vec<u8>, &'static str> {
    let raw = text.as_bytes();
    if raw.len() as u64 > MAX_CLIPBOARD_BYTES {
        return Err("clipboard text exceeds 262130-byte limit");
    }
    let mut out = Vec::with_capacity(14 + raw.len());
    out.push(CTRL_TYPE_SET_CLIPBOARD);
    out.extend_from_slice(&sequence.to_be_bytes());
    out.push(u8::from(paste));
    out.extend_from_slice(&(raw.len() as u32).to_be_bytes());
    out.extend_from_slice(raw);
    Ok(out)
}

/// Encodes `SET_DISPLAY_POWER` (type 10, 2 bytes).
pub fn encode_set_display_power(on: bool) -> [u8; 2] {
    [CTRL_TYPE_SET_DISPLAY_POWER, u8::from(on)]
}

/// Encodes `ROTATE_DEVICE` (type 11, 1 byte).
pub fn encode_rotate_device() -> [u8; 1] {
    [CTRL_TYPE_ROTATE_DEVICE]
}

/// Encodes `UHID_CREATE` (type 12).
pub fn encode_uhid_create(
    id: u16,
    vendor_id: u16,
    product_id: u16,
    name: &str,
    report_desc: &[u8],
) -> Result<Vec<u8>, &'static str> {
    let name_bytes = name.as_bytes();
    if name_bytes.len() > 127 {
        return Err("UHID name exceeds 127 bytes");
    }
    if report_desc.len() > u16::MAX as usize {
        return Err("UHID descriptor exceeds 65535 bytes");
    }
    let mut out = Vec::with_capacity(10 + name_bytes.len() + report_desc.len());
    out.push(CTRL_TYPE_UHID_CREATE);
    out.extend_from_slice(&id.to_be_bytes());
    out.extend_from_slice(&vendor_id.to_be_bytes());
    out.extend_from_slice(&product_id.to_be_bytes());
    out.push(name_bytes.len() as u8);
    out.extend_from_slice(name_bytes);
    out.extend_from_slice(&(report_desc.len() as u16).to_be_bytes());
    out.extend_from_slice(report_desc);
    Ok(out)
}

/// Encodes `UHID_INPUT` (type 13).
pub fn encode_uhid_input(id: u16, report: &[u8]) -> Result<Vec<u8>, &'static str> {
    if report.len() > MAX_UHID_OUTPUT_BYTES as usize {
        return Err("UHID input report exceeds 4096 bytes");
    }
    let mut out = Vec::with_capacity(5 + report.len());
    out.push(CTRL_TYPE_UHID_INPUT);
    out.extend_from_slice(&id.to_be_bytes());
    out.extend_from_slice(&(report.len() as u16).to_be_bytes());
    out.extend_from_slice(report);
    Ok(out)
}

/// Encodes `UHID_DESTROY` (type 14, 3 bytes).
pub fn encode_uhid_destroy(id: u16) -> [u8; 3] {
    let mut out = [0u8; 3];
    out[0] = CTRL_TYPE_UHID_DESTROY;
    out[1..3].copy_from_slice(&id.to_be_bytes());
    out
}

/// Encodes `RESET_VIDEO` (type 17, 1 byte: `[17]`).
/// Verified via `dexdump` against `scrcpy-server` 5.0.1 `ControlMessageReader` (`createEmpty(17)`).
pub fn encode_reset_video() -> [u8; 1] {
    [CTRL_TYPE_RESET_VIDEO]
}

/// Encodes `RESIZE_DISPLAY` (type 21, 5 bytes: `[21, w_hi, w_lo, h_hi, h_lo]`).
/// Verified against `scrcpy-server` 5.0.1 `ControlMessageReader.parseResizeDisplay()`.
pub fn encode_resize_display(width: u16, height: u16) -> [u8; 5] {
    let mut out = [0u8; 5];
    out[0] = CTRL_TYPE_RESIZE_DISPLAY;
    out[1..3].copy_from_slice(&width.to_be_bytes());
    out[3..5].copy_from_slice(&height.to_be_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_msg_stream_safety_and_roundtrip() {
        let mut frame = vec![DEVICE_MSG_TYPE_CLIPBOARD];
        frame.extend_from_slice(&9u32.to_be_bytes());
        frame.extend_from_slice(b"Hello Mac");
        assert_eq!(
            parse_device_message(&frame),
            ParseDeviceMsgOutcome::Message {
                msg: ScrcpyDeviceMessage::Clipboard("Hello Mac".to_string()),
                consumed: 14,
            }
        );

        let mut ack = vec![DEVICE_MSG_TYPE_ACK_CLIPBOARD];
        ack.extend_from_slice(&0x0102_0304_0506_0708u64.to_be_bytes());
        assert_eq!(
            parse_device_message(&ack),
            ParseDeviceMsgOutcome::Message {
                msg: ScrcpyDeviceMessage::AckClipboard {
                    sequence: 0x0102_0304_0506_0708
                },
                consumed: 9,
            }
        );

        let mut uhid = vec![DEVICE_MSG_TYPE_UHID_OUTPUT];
        uhid.extend_from_slice(&1u16.to_be_bytes());
        uhid.extend_from_slice(&2u16.to_be_bytes());
        uhid.extend_from_slice(&[0x01, 0x02]);
        assert_eq!(
            parse_device_message(&uhid),
            ParseDeviceMsgOutcome::Message {
                msg: ScrcpyDeviceMessage::UhidOutput {
                    id: 1,
                    data: vec![0x01, 0x02],
                },
                consumed: 7,
            }
        );

        assert_eq!(
            parse_device_message(&[7, 0, 0, 0]),
            ParseDeviceMsgOutcome::UnknownType(7)
        );
        let mut oversized = vec![DEVICE_MSG_TYPE_CLIPBOARD];
        oversized.extend_from_slice(&(MAX_CLIPBOARD_BYTES as u32 + 1).to_be_bytes());
        assert_eq!(
            parse_device_message(&oversized),
            ParseDeviceMsgOutcome::InvalidLength {
                msg_type: 0,
                len: MAX_CLIPBOARD_BYTES + 1,
            }
        );
    }

    #[test]
    fn control_encoders_emit_expected_wire_headers() {
        let kc = encode_inject_keycode(0, 29, 0, 0);
        assert_eq!(kc.len(), 14);
        assert_eq!(kc[0], 0);
        let set_clip = encode_set_clipboard(42, true, "hi").expect("encode");
        assert_eq!(set_clip.len(), 16);
        assert_eq!(set_clip[0], 9);
        assert_eq!(set_clip[9], 1);
        assert_eq!(&set_clip[14..], b"hi");
        assert!(encode_set_clipboard(1, false, &"a".repeat(MAX_CLIPBOARD_BYTES as usize + 1)).is_err());
        let get_clip = encode_get_clipboard(COPY_KEY_NONE);
        assert_eq!(get_clip, [8, 0]);
        let touch = encode_inject_touch(0, 1, 10, 20, 1080, 2400, 1.0, 1, 1);
        assert_eq!(touch.len(), 32);
        assert_eq!(touch[0], 2);
        let scroll = encode_inject_scroll(10, 20, 1080, 2400, 0.0, 1.0, 0);
        assert_eq!(scroll.len(), 21);
        assert_eq!(scroll[0], 3);
        // scrcpy 5.0.1 ControlMessageReader: delta 1.0 -> (1/16) * 32768 = 2048 = 0x0800
        assert_eq!(i16::from_be_bytes([scroll[15], scroll[16]]), 0x0800);
        let neg_scroll = encode_inject_scroll(10, 20, 1080, 2400, -1.0, -16.0, 0);
        assert_eq!(i16::from_be_bytes([neg_scroll[13], neg_scroll[14]]), -0x0800);
        assert_eq!(i16::from_be_bytes([neg_scroll[15], neg_scroll[16]]), i16::MIN);
        // scrcpy 5.0.1 ControlMessage.TYPE_RESET_VIDEO == 17, zero payload bytes
        assert_eq!(encode_reset_video(), [17]);
        // scrcpy 5.0.1 ControlMessage.TYPE_RESIZE_DISPLAY == 21, two BE u16 dimensions
        let resize = encode_resize_display(1080, 2400);
        assert_eq!(resize, [21, 0x04, 0x38, 0x09, 0x60]);
    }
}
