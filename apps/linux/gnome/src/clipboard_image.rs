//! Clipboard image validation, safe ADB path/serial guards, FIPS 180-4 SHA-256,
//! and `UploadProvider` request builders matching `apps/apple` & `core/amirror-ffi`.

use std::path::{Path, PathBuf};

pub const PNG_SIGNATURE: [u8; 8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
pub const MAX_IMAGE_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_IMAGE_DIMENSION: u32 = 4096;
pub const MAX_IMAGE_PIXELS: u64 = 12_000_000;

/// Checks MIME type strings for password-manager or concealed-content markers.
pub fn is_sensitive_mime_types(mime_types: &[String]) -> bool {
    mime_types.iter().any(|t| {
        let low = t.to_ascii_lowercase();
        low.contains("passwordmanager")
            || low.contains("concealed")
            || low.contains("sensitive")
            || low.contains("password")
    })
}

/// Validates that an ADB target serial contains no shell metacharacters or flag prefixes.
pub fn is_safe_adb_serial(serial: &str) -> bool {
    if serial.is_empty() || serial.len() > 256 || serial.starts_with('-') {
        return false;
    }
    if serial.contains("..") {
        return false;
    }
    serial
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'-'))
}

/// Validates a lowercase 64-character SHA-256 hex digest.
pub fn is_valid_sha256_hex(hex: &str) -> bool {
    hex.len() == 64
        && hex
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Validates that a helper APK path is a non-empty regular file without control characters.
pub fn is_safe_helper_apk_path(path: &Path) -> bool {
    let Some(s) = path.to_str() else {
        return false;
    };
    if s.is_empty() || s.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return false;
    }
    path.is_absolute() && path.is_file()
}

/// Performs fast client-side PNG header/bounds validation before invoking `clip_image_validate`.
/// Full CRC-32 and chunk validation is also enforced by `libamirror_core.so`.
pub fn validate_png_payload(bytes: &[u8]) -> Result<(u32, u32), String> {
    if bytes.is_empty() {
        return Err("Clipboard image is empty.".to_string());
    }
    if bytes.len() > MAX_IMAGE_BYTES {
        return Err("Clipboard image exceeds 8 MiB UploadProvider limit.".to_string());
    }
    if bytes.len() < 33 || bytes[..8] != PNG_SIGNATURE {
        return Err("Clipboard payload is not a valid PNG image.".to_string());
    }
    let ihdr_len = u32::from_be_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
    if ihdr_len != 13 || &bytes[12..16] != b"IHDR" {
        return Err("Invalid PNG header (missing 13-byte IHDR).".to_string());
    }
    let width = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
    let height = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
    if width == 0 || height == 0 {
        return Err("PNG image dimensions must be non-zero.".to_string());
    }
    if width > MAX_IMAGE_DIMENSION || height > MAX_IMAGE_DIMENSION {
        return Err("PNG image dimensions exceed 4096 px limit.".to_string());
    }
    if (width as u64) * (height as u64) > MAX_IMAGE_PIXELS {
        return Err("PNG image pixel count exceeds 12 MP limit.".to_string());
    }
    Ok((width, height))
}

/// Locates `adb` strictly via `$PATH` and standard SDK/system locations (zero shell invocation).
pub fn locate_adb_path() -> Option<PathBuf> {
    if let Some(path_var) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path_var) {
            let candidate = dir.join("adb");
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    for fixed in ["/usr/bin/adb", "/usr/local/bin/adb"] {
        let p = PathBuf::from(fixed);
        if p.is_file() {
            return Some(p);
        }
    }
    for env_key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
        if let Some(root) = std::env::var_os(env_key) {
            let p = PathBuf::from(root).join("platform-tools").join("adb");
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

/// Discovers `ImageClipboardHelper.apk` on disk without fabricating or downloading one.
pub fn find_image_clipboard_helper_apk() -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var("AMIRROR_IMAGE_CLIPBOARD_HELPER_PATH") {
        let p = PathBuf::from(explicit);
        if is_safe_helper_apk_path(&p) {
            return Some(p);
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            for rel in [
                "ImageClipboardHelper.apk",
                "../share/amirror/ImageClipboardHelper.apk",
            ] {
                let p = dir.join(rel);
                if is_safe_helper_apk_path(&p) {
                    return Some(p);
                }
            }
        }
    }
    for fixed in [
        "/usr/share/amirror/ImageClipboardHelper.apk",
        "/usr/local/share/amirror/ImageClipboardHelper.apk",
    ] {
        let p = PathBuf::from(fixed);
        if is_safe_helper_apk_path(&p) {
            return Some(p);
        }
    }
    None
}

pub fn build_clip_image_validate_request(png_b64: &str) -> serde_json::Value {
    serde_json::json!({
        "op": "clip_image_validate",
        "png_b64": png_b64,
    })
}

pub fn build_clip_push_image_request(
    adb_path: &Path,
    serial: &str,
    hw_serial: Option<&str>,
    apk_sha256: &str,
    png_b64: &str,
) -> Result<serde_json::Value, String> {
    let adb_str = adb_path
        .to_str()
        .filter(|s| !s.is_empty() && !s.bytes().any(|b| b < 0x20 || b == 0x7f))
        .ok_or_else(|| "Invalid adb path.".to_string())?;
    if !is_safe_adb_serial(serial) {
        return Err("Refusing unsafe ADB serial.".to_string());
    }
    if !is_valid_sha256_hex(apk_sha256) {
        return Err("Invalid ImageClipboardHelper.apk SHA-256 digest.".to_string());
    }
    if png_b64.is_empty() {
        return Err("Empty base64 PNG payload.".to_string());
    }
    let mut req = serde_json::json!({
        "op": "clip_push_image",
        "adb_path": adb_str,
        "port": 5037,
        "serial": serial,
        "apk_sha256": apk_sha256,
        "png_b64": png_b64,
    });
    if let Some(hw) = hw_serial.filter(|s| is_safe_adb_serial(s)) {
        req["hw_serial"] = serde_json::json!(hw);
    }
    Ok(req)
}

/// Standard RFC 4648 base64 encoder (no line wraps).
pub fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((triple >> 6) & 0x3f) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(triple & 0x3f) as usize] as char
        } else {
            '='
        });
    }
    out
}

/// Pure FIPS 180-4 SHA-256 digest returned as 64 lowercase hex characters.
pub fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity((data.len() + 9).div_ceil(64) * 64);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for block in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            let j = i * 4;
            w[i] = u32::from_be_bytes([block[j], block[j + 1], block[j + 2], block[j + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut out, "{word:08x}");
    }
    out
}
