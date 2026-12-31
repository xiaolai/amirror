//! Android Helper Wi-Fi Cast (`rustls` P-256 TLS, exact `Pairing.java` QR contract,
//! `CastTrustStore`, `AMS`/`AMC`/`AMV`/JPEG wire codecs, JPEG-25fps control lock,
//! real TLS listener registry, and Helper<->ADB atomic handoff coordinator).

pub mod server;
pub mod tls;

pub use server::{
    CastEventWakeup, CastListenerSnapshot, CastMediaPacket, CastMediaSink, CastServerEvent,
    CastSessionRegistry,
};
pub use tls::{random_token_32, to_lower_hex, CastTlsIdentity};

use amirror_proto::phase3::{
    cast_control_allowed, cast_frame_classify, cast_trust_check, handoff_active_sessions,
    handoff_keep_helper_live, handoff_next_owner, handoff_reset_mods, CAST_MAGIC_AMC_IMAGE,
    CAST_MAGIC_AMC_TEXT, CAST_MAGIC_AMS, CAST_MAGIC_AMV, CAST_MAGIC_JPEG_CTRL,
    CAST_MODE_AMV_H264_VIEW_ONLY, CAST_MODE_JPEG_25FPS_CONTROL, CAST_TRUST_ALLOWED,
    CAST_TRUST_BOUND_OTHER_TARGET, CAST_TRUST_EMPTY_ID, CAST_TRUST_HIJACK_OTHER_OWNS,
    HANDOFF_EVENT_ADB_BEGIN_PROBE, HANDOFF_EVENT_ADB_FAILED, HANDOFF_EVENT_ADB_FIRST_FRAME,
    HANDOFF_EVENT_ADB_LOST, HANDOFF_EVENT_HELPER_CONNECTED, HANDOFF_EVENT_HELPER_LOST,
    HANDOFF_EVENT_USER_CLOSE, HANDOFF_OWNER_ADB, HANDOFF_OWNER_HELPER, HANDOFF_OWNER_NONE,
    HANDOFF_OWNER_PROBING,
};
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use std::collections::BTreeMap;
use std::net::Ipv4Addr;
use subtle::ConstantTimeEq;

type HmacSha256 = Hmac<Sha256>;

pub const MAGIC_AMS: [u8; 4] = [0x41, 0x4D, 0x53, 0x01]; // "AMS\x01"
pub const MAGIC_AMC: [u8; 4] = [0x41, 0x4D, 0x43, 0x01]; // "AMC\x01"
pub const MAGIC_AMV: [u8; 4] = [0x41, 0x4D, 0x56, 0x01]; // "AMV\x01"

pub const AMC_KIND_TEXT: u8 = 1;
pub const AMC_KIND_IMAGE_PNG: u8 = 2;

pub const AMV_HEADER_BYTES: usize = 9;
pub const AMV_FLAG_CONFIG: u8 = 0x01;
pub const AMV_FLAG_KEYFRAME: u8 = 0x02;
pub const AMV_MAX_DIMENSION: u16 = 4096;

pub const ACTION_CLIPBOARD_TEXT: u8 = 6;
pub const MAX_PAIRING_QR_LEN: usize = 200;
pub const MAX_CONTROL_COORD: u32 = 10_000;
pub const DEFAULT_PAIRING_TTL_SECS: u64 = 120;

const TOKEN_HMAC_DOMAIN: &[u8] = b"amirror-helper-v1";

pub fn is_lower_hex_n(s: &str, expected_len: usize) -> bool {
    s.len() == expected_len
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Strictly matches `android/cast/src/app/amirror/helper/Pairing.java:63-67`.
/// Rejects `127.0.0.1`, `0.0.0.0`, multicast, and public IPv4 addresses.
pub fn is_private_pairing_ipv4(ip: Ipv4Addr) -> bool {
    let [a, b, _, _] = ip.octets();
    a == 10
        || (a == 172 && (16..=31).contains(&b))
        || (a == 192 && b == 168)
        || (a == 169 && b == 254)
        || (a == 100 && (64..=127).contains(&b))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedPairing {
    pub host: Ipv4Addr,
    pub port: u16,
    pub pin_hex: String,
    pub token_hex: String,
    pub token_bytes: [u8; 32],
}

fn unhex_32(s: &str) -> Result<[u8; 32], String> {
    if !is_lower_hex_n(s, 64) {
        return Err("expected 64 lowercase hex characters".to_string());
    }
    let mut out = [0u8; 32];
    for (i, slot) in out.iter_mut().enumerate() {
        *slot = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16)
            .map_err(|_| "invalid hex byte".to_string())?;
    }
    Ok(out)
}

/// Generates an Android `Pairing.java`-compatible QR URL:
/// `amirror://pair?v=1&host=<private_ipv4>&port=<1..65535>&pin=<64hex>&token=<64hex>`.
pub fn build_pairing_url(
    host: Ipv4Addr,
    port: u16,
    pin_hex: &str,
    token_hex: &str,
) -> Result<String, String> {
    if !is_private_pairing_ipv4(host) {
        return Err("pairing host must be a non-loopback private LAN IPv4 address".to_string());
    }
    if port == 0 {
        return Err("pairing port must be in 1..=65535".to_string());
    }
    if !is_lower_hex_n(pin_hex, 64) {
        return Err("pairing pin must be 64 lowercase hex chars".to_string());
    }
    if !is_lower_hex_n(token_hex, 64) {
        return Err("pairing token must be 64 lowercase hex chars".to_string());
    }
    let url = format!("amirror://pair?v=1&host={host}&port={port}&pin={pin_hex}&token={token_hex}");
    if url.len() > MAX_PAIRING_QR_LEN {
        return Err("pairing URL exceeds 200-char limit".to_string());
    }
    Ok(url)
}

/// Parses and validates a QR URL using the exact rules of `Pairing.java:43-76`.
pub fn parse_pairing_url(qr: &str) -> Result<ParsedPairing, String> {
    if qr.len() > MAX_PAIRING_QR_LEN {
        return Err("pairing URL exceeds 200-char limit".to_string());
    }
    let rest = qr
        .strip_prefix("amirror://pair?v=1&")
        .ok_or_else(|| "unsupported pairing prefix".to_string())?;
    let mut parts = rest.split('&');
    let host_kv = parts.next().ok_or_else(|| "missing host".to_string())?;
    let port_kv = parts.next().ok_or_else(|| "missing port".to_string())?;
    let pin_kv = parts.next().ok_or_else(|| "missing pin".to_string())?;
    let token_kv = parts.next().ok_or_else(|| "missing token".to_string())?;
    if parts.next().is_some() {
        return Err("unexpected extra query parameter".to_string());
    }
    let host_str = host_kv
        .strip_prefix("host=")
        .ok_or_else(|| "expected host parameter".to_string())?;
    let port_str = port_kv
        .strip_prefix("port=")
        .ok_or_else(|| "expected port parameter".to_string())?;
    let pin_hex = pin_kv
        .strip_prefix("pin=")
        .ok_or_else(|| "expected pin parameter".to_string())?;
    let token_hex = token_kv
        .strip_prefix("token=")
        .ok_or_else(|| "expected token parameter".to_string())?;

    let octets: Vec<&str> = host_str.split('.').collect();
    if octets.len() != 4 {
        return Err("invalid IPv4 address".to_string());
    }
    let mut raw = [0u8; 4];
    for (i, seg) in octets.iter().enumerate() {
        if seg.is_empty() || seg.len() > 3 || !seg.bytes().all(|b| b.is_ascii_digit()) {
            return Err("invalid IPv4 octet".to_string());
        }
        let val: u8 = seg.parse().map_err(|_| "IPv4 octet out of range".to_string())?;
        if val.to_string() != *seg {
            return Err("leading zeros forbidden in IPv4 octet".to_string());
        }
        raw[i] = val;
    }
    let host = Ipv4Addr::from(raw);
    if !is_private_pairing_ipv4(host) {
        return Err("IPv4 host is not a private LAN address".to_string());
    }
    if port_str.is_empty() || port_str.len() > 5 || !port_str.bytes().all(|b| b.is_ascii_digit()) {
        return Err("invalid port".to_string());
    }
    let port: u16 = port_str.parse().map_err(|_| "port out of range".to_string())?;
    if port == 0 {
        return Err("port 0 forbidden".to_string());
    }
    if !is_lower_hex_n(pin_hex, 64) {
        return Err("pin must be 64 lowercase hex chars".to_string());
    }
    let token_bytes = unhex_32(token_hex)?;
    Ok(ParsedPairing {
        host,
        port,
        pin_hex: pin_hex.to_string(),
        token_hex: token_hex.to_string(),
        token_bytes,
    })
}

/// Constant-time HMAC-SHA256 verification matching `CastListener.swift:267`.
pub fn verify_token_constant_time(received: &[u8], expected: &[u8]) -> bool {
    if received.len() != 32 || expected.len() != 32 {
        return false;
    }
    let Ok(mut recv_mac) = HmacSha256::new_from_slice(received) else {
        return false;
    };
    recv_mac.update(TOKEN_HMAC_DOMAIN);
    let recv_tag = recv_mac.finalize().into_bytes();

    let Ok(mut exp_mac) = HmacSha256::new_from_slice(expected) else {
        return false;
    };
    exp_mac.update(TOKEN_HMAC_DOMAIN);
    let exp_tag = exp_mac.finalize().into_bytes();

    recv_tag.ct_eq(&exp_tag).into()
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct CastStatusPacket {
    #[serde(rename = "controlsActive")]
    pub controls_active: bool,
    #[serde(rename = "blockedReason", default)]
    pub blocked_reason: String,
    #[serde(rename = "deviceId", default)]
    pub device_id: String,
    #[serde(rename = "deviceName", default)]
    pub device_name: String,
    #[serde(rename = "frameSeq", default)]
    pub frame_seq: u64,
    #[serde(rename = "screenLocked", default)]
    pub screen_locked: bool,
    #[serde(rename = "videoCodec", default, skip_serializing_if = "Option::is_none")]
    pub video_codec: Option<String>,
}

impl CastStatusPacket {
    pub fn encode(&self) -> Result<Vec<u8>, String> {
        let body = serde_json::to_vec(self).map_err(|e| e.to_string())?;
        if cast_frame_classify(CAST_MAGIC_AMS, body.len() as u64) == 0 {
            return Err("AMS status packet size out of range".to_string());
        }
        let mut out = Vec::with_capacity(MAGIC_AMS.len() + body.len());
        out.extend_from_slice(&MAGIC_AMS);
        out.extend_from_slice(&body);
        Ok(out)
    }

    pub fn decode(packet: &[u8]) -> Result<Self, String> {
        Self::decode_with_prior(packet, false)
    }

    /// Decodes an `AMS\x01` packet, preserving `prior_screen_locked` when a partial
    /// status update omits the `"screenLocked"` field.
    pub fn decode_with_prior(packet: &[u8], prior_screen_locked: bool) -> Result<Self, String> {
        if packet.len() < MAGIC_AMS.len() || packet[..4] != MAGIC_AMS {
            return Err("invalid AMS magic".to_string());
        }
        let body = &packet[4..];
        if cast_frame_classify(CAST_MAGIC_AMS, body.len() as u64) == 0 {
            return Err("AMS status packet size out of range".to_string());
        }
        let val: serde_json::Value = serde_json::from_slice(body).map_err(|e| e.to_string())?;
        let has_locked = val.get("screenLocked").is_some();
        let mut parsed: Self = serde_json::from_value(val).map_err(|e| e.to_string())?;
        if !has_locked {
            parsed.screen_locked = prior_screen_locked;
        }
        Ok(parsed)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CastClipboardPacket {
    pub kind: u8,
    pub payload: Vec<u8>,
}

impl CastClipboardPacket {
    pub fn for_text(text: &str, is_sensitive: bool) -> Result<Self, String> {
        if is_sensitive || text.is_empty() {
            return Err("sensitive or empty text blocked".to_string());
        }
        let bytes = text.as_bytes();
        if cast_frame_classify(CAST_MAGIC_AMC_TEXT, bytes.len() as u64) == 0 {
            return Err("AMC text payload out of range".to_string());
        }
        Ok(Self {
            kind: AMC_KIND_TEXT,
            payload: bytes.to_vec(),
        })
    }

    pub fn for_image_png(bytes: &[u8], is_sensitive: bool) -> Result<Self, String> {
        if is_sensitive || cast_frame_classify(CAST_MAGIC_AMC_IMAGE, bytes.len() as u64) == 0 {
            return Err("sensitive or invalid AMC image payload".to_string());
        }
        Ok(Self {
            kind: AMC_KIND_IMAGE_PNG,
            payload: bytes.to_vec(),
        })
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(5 + self.payload.len());
        out.extend_from_slice(&MAGIC_AMC);
        out.push(self.kind);
        out.extend_from_slice(&self.payload);
        out
    }

    pub fn decode(packet: &[u8]) -> Result<Self, String> {
        if packet.len() < 6 || packet[..4] != MAGIC_AMC {
            return Err("invalid AMC packet".to_string());
        }
        let kind = packet[4];
        let payload = &packet[5..];
        let magic_kind = match kind {
            AMC_KIND_TEXT => CAST_MAGIC_AMC_TEXT,
            AMC_KIND_IMAGE_PNG => CAST_MAGIC_AMC_IMAGE,
            _ => return Err("unknown AMC kind".to_string()),
        };
        if cast_frame_classify(magic_kind, payload.len() as u64) == 0 {
            return Err("AMC payload size out of range".to_string());
        }
        Ok(Self {
            kind,
            payload: payload.to_vec(),
        })
    }

    /// Encodes Mac -> Android Helper clipboard text (`action=6 + i32be len + UTF-8`).
    pub fn encode_outgoing_text(text: &str) -> Result<Vec<u8>, String> {
        let bytes = text.as_bytes();
        if cast_frame_classify(CAST_MAGIC_AMC_TEXT, bytes.len() as u64) == 0 {
            return Err("outgoing clipboard text out of range".to_string());
        }
        let mut out = Vec::with_capacity(5 + bytes.len());
        out.push(ACTION_CLIPBOARD_TEXT);
        out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
        out.extend_from_slice(bytes);
        Ok(out)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CastVideoPacket {
    pub flags: u8,
    pub width: u16,
    pub height: u16,
    pub annex_b: Vec<u8>,
}

impl CastVideoPacket {
    pub fn is_config(&self) -> bool {
        (self.flags & AMV_FLAG_CONFIG) != 0
    }

    pub fn is_keyframe(&self) -> bool {
        (self.flags & AMV_FLAG_KEYFRAME) != 0
    }

    pub fn encode(&self) -> Result<Vec<u8>, String> {
        if self.width == 0
            || self.width > AMV_MAX_DIMENSION
            || self.height == 0
            || self.height > AMV_MAX_DIMENSION
            || (self.width as u64) * (self.height as u64) > 8 * 1024 * 1024
        {
            return Err("AMV dimensions out of range".to_string());
        }
        if cast_frame_classify(CAST_MAGIC_AMV, self.annex_b.len() as u64) == 0 {
            return Err("AMV payload size out of range".to_string());
        }
        let mut out = Vec::with_capacity(AMV_HEADER_BYTES + self.annex_b.len());
        out.extend_from_slice(&MAGIC_AMV);
        out.push(self.flags);
        out.extend_from_slice(&self.width.to_be_bytes());
        out.extend_from_slice(&self.height.to_be_bytes());
        out.extend_from_slice(&self.annex_b);
        Ok(out)
    }

    pub fn decode(packet: &[u8]) -> Result<Self, String> {
        if packet.len() <= AMV_HEADER_BYTES || packet[..4] != MAGIC_AMV {
            return Err("invalid AMV header".to_string());
        }
        let flags = packet[4];
        let width = u16::from_be_bytes([packet[5], packet[6]]);
        let height = u16::from_be_bytes([packet[7], packet[8]]);
        if width == 0
            || width > AMV_MAX_DIMENSION
            || height == 0
            || height > AMV_MAX_DIMENSION
            || (width as u64) * (height as u64) > 8 * 1024 * 1024
        {
            return Err("AMV dimensions out of range".to_string());
        }
        let annex_b = &packet[AMV_HEADER_BYTES..];
        if cast_frame_classify(CAST_MAGIC_AMV, annex_b.len() as u64) == 0 {
            return Err("AMV payload size out of range".to_string());
        }
        Ok(Self {
            flags,
            width,
            height,
            annex_b: annex_b.to_vec(),
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum CastGesture {
    Tap = 1,
    Drag = 2,
    Back = 3,
    Home = 4,
    Overview = 5,
}

impl CastGesture {
    pub fn from_u8(v: u8) -> Result<Self, String> {
        match v {
            1 => Ok(Self::Tap),
            2 => Ok(Self::Drag),
            3 => Ok(Self::Back),
            4 => Ok(Self::Home),
            5 => Ok(Self::Overview),
            _ => Err(format!("invalid gesture action: {v}")),
        }
    }

    pub fn encode(self, x0: u32, y0: u32, x1: u32, y1: u32) -> Result<Vec<u8>, String> {
        if x0 > MAX_CONTROL_COORD
            || y0 > MAX_CONTROL_COORD
            || x1 > MAX_CONTROL_COORD
            || y1 > MAX_CONTROL_COORD
        {
            return Err("gesture coordinates must be in 0..=10000".to_string());
        }
        if (self as u8) >= 3 && (x0 != 0 || y0 != 0 || x1 != 0 || y1 != 0) {
            return Err("nav gestures require zero coordinates".to_string());
        }
        let mut out = Vec::with_capacity(17);
        out.push(self as u8);
        for c in [x0, y0, x1, y1] {
            out.extend_from_slice(&c.to_be_bytes());
        }
        Ok(out)
    }
}

pub fn is_valid_jpeg_frame(bytes: &[u8]) -> bool {
    cast_frame_classify(CAST_MAGIC_JPEG_CTRL, bytes.len() as u64) == CAST_MAGIC_JPEG_CTRL
        && bytes.len() >= 12
        && bytes[0] == 0xFF
        && bytes[1] == 0xD8
        && bytes[2] == 0xFF
        && bytes[bytes.len() - 2] == 0xFF
        && bytes[bytes.len() - 1] == 0xD9
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CastTrustOutcome {
    Allowed,
    RejectedEmptyId,
    RejectedHijackOtherOwns,
    RejectedBoundOtherTarget,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct CastTrustStore {
    bindings: BTreeMap<String, String>,
}

impl CastTrustStore {
    pub fn validate_and_trust(
        &mut self,
        device_id: &str,
        expected_target: Option<&str>,
    ) -> CastTrustOutcome {
        let id = device_id.trim();
        let target = expected_target.map(str::trim).filter(|s| !s.is_empty());
        let (has_target, bound_matches, other_owns) = match target {
            None => (0u64, 1u64, 0u64),
            Some(tgt) => {
                let bound_matches = self
                    .bindings
                    .get(id)
                    .map(|b| b == tgt)
                    .unwrap_or(true);
                let other_owns = self
                    .bindings
                    .iter()
                    .any(|(other_id, b)| other_id != id && b == tgt);
                (1u64, u64::from(bound_matches), u64::from(other_owns))
            }
        };
        match cast_trust_check(
            bound_matches,
            other_owns,
            u64::from(!id.is_empty()),
            has_target,
        ) {
            CAST_TRUST_ALLOWED => {
                if let Some(tgt) = target {
                    self.bindings.insert(id.to_string(), tgt.to_string());
                }
                CastTrustOutcome::Allowed
            }
            CAST_TRUST_EMPTY_ID => CastTrustOutcome::RejectedEmptyId,
            CAST_TRUST_HIJACK_OTHER_OWNS => CastTrustOutcome::RejectedHijackOtherOwns,
            CAST_TRUST_BOUND_OTHER_TARGET => CastTrustOutcome::RejectedBoundOtherTarget,
            _ => CastTrustOutcome::RejectedEmptyId,
        }
    }

    pub fn forget(&mut self, device_id: &str) -> bool {
        self.bindings.remove(device_id.trim()).is_some()
    }

    pub fn seed_bindings(&mut self, entries: Vec<(String, String)>) {
        self.bindings.clear();
        for (id, tgt) in entries {
            let k = id.trim();
            let v = tgt.trim();
            if !k.is_empty() && !v.is_empty() {
                self.bindings.insert(k.to_string(), v.to_string());
            }
        }
    }

    pub fn list_bindings(&self) -> Vec<(String, String)> {
        self.bindings
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect()
    }

    pub fn bound_target(&self, device_id: &str) -> Option<&str> {
        self.bindings.get(device_id.trim()).map(String::as_str)
    }
}

pub fn control_allowed_for_mode(
    is_jpeg_mode: bool,
    hmac_ok: bool,
    tls_pinned: bool,
    controls_active: bool,
    screen_locked: bool,
) -> bool {
    let mode = if is_jpeg_mode {
        CAST_MODE_JPEG_25FPS_CONTROL
    } else {
        CAST_MODE_AMV_H264_VIEW_ONLY
    };
    cast_control_allowed(
        mode,
        u64::from(hmac_ok),
        u64::from(tls_pinned),
        u64::from(controls_active),
        u64::from(screen_locked),
    ) == 1
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HandoffTransition {
    pub next_owner: u64,
    pub active_sessions: u64,
    pub keep_helper_live: bool,
    pub reset_modifiers: bool,
}

#[derive(Clone, Debug, Default)]
pub struct HandoffCoordinator {
    pub owner: u64,
}

impl HandoffCoordinator {
    pub fn apply(&mut self, adb_ready: bool, helper_live: bool, event: u64) -> HandoffTransition {
        let prev = self.owner;
        let next = handoff_next_owner(prev, u64::from(adb_ready), u64::from(helper_live), event);
        self.owner = next;
        // Enforce atomic-swap invariant: never drop Helper or reset modifiers when
        // ADB_FIRST_FRAME arrives with adb_ready == false (ownership stays PROBING).
        let unready_probe_frame =
            prev == HANDOFF_OWNER_PROBING && event == HANDOFF_EVENT_ADB_FIRST_FRAME && !adb_ready;
        let keep_helper_live = if unready_probe_frame {
            helper_live
        } else {
            handoff_keep_helper_live(prev, event) == 1
        };
        let reset_modifiers = if unready_probe_frame {
            false
        } else {
            handoff_reset_mods(prev, event) == 1
        };
        HandoffTransition {
            next_owner: next,
            active_sessions: handoff_active_sessions(next),
            keep_helper_live,
            reset_modifiers,
        }
    }

    pub fn is_helper_or_probing(&self) -> bool {
        self.owner == HANDOFF_OWNER_HELPER || self.owner == HANDOFF_OWNER_PROBING
    }

    pub fn is_adb(&self) -> bool {
        self.owner == HANDOFF_OWNER_ADB
    }

    pub fn is_none(&self) -> bool {
        self.owner == HANDOFF_OWNER_NONE
    }
}

pub fn event_name_to_code(event: &str) -> Result<u64, String> {
    match event {
        "noop" => Ok(0),
        "helper_connected" => Ok(HANDOFF_EVENT_HELPER_CONNECTED),
        "adb_begin_probe" => Ok(HANDOFF_EVENT_ADB_BEGIN_PROBE),
        "adb_first_frame" => Ok(HANDOFF_EVENT_ADB_FIRST_FRAME),
        "adb_failed" => Ok(HANDOFF_EVENT_ADB_FAILED),
        "helper_lost" => Ok(HANDOFF_EVENT_HELPER_LOST),
        "user_close" => Ok(HANDOFF_EVENT_USER_CLOSE),
        "adb_lost" => Ok(HANDOFF_EVENT_ADB_LOST),
        other => Err(format!("unknown handoff event: {other}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pairing_url_matches_android_pairing_java_contract() {
        let pin = "a".repeat(64);
        let tok = "b".repeat(64);
        let ip = Ipv4Addr::new(192, 168, 1, 42);
        let url = build_pairing_url(ip, 54321, &pin, &tok).expect("valid url");
        assert_eq!(
            url,
            format!("amirror://pair?v=1&host={ip}&port=54321&pin={pin}&token={tok}")
        );
        assert!(url.len() <= MAX_PAIRING_QR_LEN);
        let parsed = parse_pairing_url(&url).expect("parse roundtrip");
        assert_eq!(parsed.host, ip);
        assert_eq!(parsed.port, 54321);
        assert_eq!(parsed.pin_hex, pin);
        assert_eq!(parsed.token_hex, tok);
        assert_eq!(parsed.token_bytes, [0xbb; 32]);

        // Reject loopback, public, leading zero, short token, extra params, wrong keys.
        assert!(build_pairing_url(Ipv4Addr::LOCALHOST, 54321, &pin, &tok).is_err());
        assert!(parse_pairing_url(&format!(
            "amirror://pair?v=1&host={}&port=54321&pin={pin}&token={tok}",
            Ipv4Addr::LOCALHOST
        ))
        .is_err());
        assert!(parse_pairing_url(&format!(
            "amirror://pair?v=1&host=8.8.8.8&port=54321&pin={pin}&token={tok}"
        ))
        .is_err());
        assert!(parse_pairing_url(&format!(
            "amirror://pair?v=1&host={}.{}.01.42&port=54321&pin={pin}&token={tok}",
            192, 168
        ))
        .is_err());
        assert!(parse_pairing_url(&format!(
            "amirror://pair?v=1&host={ip}&port=54321&pin={pin}&token={}",
            "b".repeat(32)
        ))
        .is_err());
        assert!(parse_pairing_url(&format!(
            "amirror://pair?v=1&host={ip}&port=54321&fp={pin}&tok={tok}&ttl=120"
        ))
        .is_err());
        assert!(parse_pairing_url(&format!("{url}&ttl=120")).is_err());
        assert!(build_pairing_url(Ipv4Addr::new(100, 64, 0, 9), 9000, &pin, &tok).is_ok());
        assert!(build_pairing_url(Ipv4Addr::new(172, 16, 0, 1), 9000, &pin, &tok).is_ok());
        assert!(build_pairing_url(Ipv4Addr::new(10, 0, 0, 5), 9000, &pin, &tok).is_ok());
    }

    #[test]
    fn trust_store_trims_on_forget_and_seeds_persisted_bindings() {
        let mut store = CastTrustStore::default();
        store.seed_bindings(vec![(" dev-a ".to_string(), " SER1 ".to_string())]);
        assert_eq!(
            store.validate_and_trust("dev-b", Some("SER1")),
            CastTrustOutcome::RejectedHijackOtherOwns
        );
        assert!(store.forget("  dev-a  "));
        assert_eq!(
            store.validate_and_trust("dev-b", Some("SER1")),
            CastTrustOutcome::Allowed
        );
        assert_eq!(store.list_bindings(), vec![("dev-b".to_string(), "SER1".to_string())]);
    }

    #[test]
    fn handoff_unready_first_frame_keeps_helper_and_skips_mod_reset() {
        let mut h = HandoffCoordinator::default();
        h.apply(false, true, HANDOFF_EVENT_HELPER_CONNECTED);
        h.apply(false, true, HANDOFF_EVENT_ADB_BEGIN_PROBE);
        assert_eq!(h.owner, HANDOFF_OWNER_PROBING);
        let t = h.apply(false, true, HANDOFF_EVENT_ADB_FIRST_FRAME);
        assert_eq!(t.next_owner, HANDOFF_OWNER_PROBING);
        assert!(t.keep_helper_live);
        assert!(!t.reset_modifiers);
        let swap = h.apply(true, true, HANDOFF_EVENT_ADB_FIRST_FRAME);
        assert_eq!(swap.next_owner, HANDOFF_OWNER_ADB);
        assert!(!swap.keep_helper_live);
        assert!(swap.reset_modifiers);
    }

    #[test]
    fn codecs_and_constant_time_token_auth() {
        let status = CastStatusPacket {
            controls_active: false,
            blocked_reason: "view_only".to_string(),
            device_id: "d1".to_string(),
            device_name: "Pixel".to_string(),
            frame_seq: 7,
            screen_locked: false,
            video_codec: Some("h264".to_string()),
        };
        assert_eq!(CastStatusPacket::decode(&status.encode().unwrap()).unwrap(), status);

        // Partial AMS packet omitting screenLocked preserves prior true lock; explicit false clears it.
        let mut partial = MAGIC_AMS.to_vec();
        partial.extend_from_slice(br#"{"controlsActive":false,"deviceId":"d1"}"#);
        assert!(CastStatusPacket::decode_with_prior(&partial, true).unwrap().screen_locked);
        let mut unlocked = MAGIC_AMS.to_vec();
        unlocked.extend_from_slice(br#"{"controlsActive":false,"screenLocked":false}"#);
        assert!(!CastStatusPacket::decode_with_prior(&unlocked, true).unwrap().screen_locked);

        let clip = CastClipboardPacket::for_text("hello", false).unwrap();
        assert_eq!(CastClipboardPacket::decode(&clip.encode()).unwrap(), clip);
        assert!(CastClipboardPacket::for_text("secret", true).is_err());
        let out_clip = CastClipboardPacket::encode_outgoing_text("hi").unwrap();
        assert_eq!(&out_clip, &[6, 0, 0, 0, 2, b'h', b'i']);

        let vid = CastVideoPacket {
            flags: AMV_FLAG_CONFIG | AMV_FLAG_KEYFRAME,
            width: 1080,
            height: 2400,
            annex_b: vec![0, 0, 0, 1, 0x67, 0x42],
        };
        assert_eq!(CastVideoPacket::decode(&vid.encode().unwrap()).unwrap(), vid);
        assert!(CastGesture::Tap.encode(100, 200, 100, 200).is_ok());
        assert!(CastGesture::Home.encode(1, 0, 0, 0).is_err());
        assert!(CastGesture::Home.encode(0, 0, 0, 0).is_ok());
        assert!(verify_token_constant_time(&[0x42; 32], &[0x42; 32]));
        assert!(!verify_token_constant_time(&[0x42; 32], &[0x43; 32]));
    }
}
