//! Strict PNG validation matching `UploadProvider.java:106-112` (signature, IHDR bounds,
//! CRC-32 integrity, non-empty IDAT, and terminal IEND).

use serde::Serialize;

pub const PNG_SIGNATURE: [u8; 8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
pub const MAX_IMAGE_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_IMAGE_DIMENSION: u32 = 4096;
pub const MAX_IMAGE_PIXELS: u64 = 12_000_000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct PngInfo {
    pub width: u32,
    pub height: u32,
    pub bit_depth: u8,
    pub color_type: u8,
    pub byte_len: usize,
}

fn crc32_ieee(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

/// Validates a complete PNG stream and returns its real IHDR dimensions.
/// Rejects truncated buffers, invalid CRCs, missing IDAT/IEND, and oversized dimensions.
pub fn validate_png_bytes(bytes: &[u8]) -> Result<PngInfo, String> {
    if bytes.is_empty() || bytes.len() > MAX_IMAGE_BYTES {
        return Err("PNG byte length must be in 1..=8388608".to_string());
    }
    if bytes.len() < 8 || bytes[..8] != PNG_SIGNATURE {
        return Err("invalid PNG signature".to_string());
    }

    let mut pos = 8usize;
    let mut ihdr: Option<(u32, u32, u8, u8)> = None;
    let mut saw_idat = false;
    let mut idat_nonempty = false;
    let mut saw_iend = false;

    while pos < bytes.len() {
        if pos + 12 > bytes.len() {
            return Err("truncated PNG chunk".to_string());
        }
        let len = u32::from_be_bytes(bytes[pos..pos + 4].try_into().unwrap()) as usize;
        let chunk_type = &bytes[pos + 4..pos + 8];
        let data_start = pos + 8;
        let data_end = data_start
            .checked_add(len)
            .ok_or_else(|| "PNG chunk length overflow".to_string())?;
        let crc_end = data_end
            .checked_add(4)
            .ok_or_else(|| "PNG chunk CRC overflow".to_string())?;
        if crc_end > bytes.len() {
            return Err("truncated PNG chunk payload".to_string());
        }
        let stored_crc = u32::from_be_bytes(bytes[data_end..crc_end].try_into().unwrap());
        let computed_crc = crc32_ieee(&bytes[pos + 4..data_end]);
        if stored_crc != computed_crc {
            return Err(format!(
                "PNG CRC mismatch in chunk {:?}",
                std::str::from_utf8(chunk_type).unwrap_or("????")
            ));
        }

        let data = &bytes[data_start..data_end];
        if ihdr.is_none() {
            if chunk_type != b"IHDR" || len != 13 {
                return Err("first PNG chunk must be 13-byte IHDR".to_string());
            }
            let width = u32::from_be_bytes(data[0..4].try_into().unwrap());
            let height = u32::from_be_bytes(data[4..8].try_into().unwrap());
            let bit_depth = data[8];
            let color_type = data[9];
            if width == 0
                || height == 0
                || width > MAX_IMAGE_DIMENSION
                || height > MAX_IMAGE_DIMENSION
                || (width as u64) * (height as u64) > MAX_IMAGE_PIXELS
            {
                return Err("PNG dimensions exceed UploadProvider bounds".to_string());
            }
            ihdr = Some((width, height, bit_depth, color_type));
        } else if chunk_type == b"IHDR" {
            return Err("duplicate IHDR chunk".to_string());
        } else if chunk_type == b"IDAT" {
            saw_idat = true;
            if !data.is_empty() {
                idat_nonempty = true;
            }
        } else if chunk_type == b"IEND" {
            if len != 0 {
                return Err("IEND chunk must be empty".to_string());
            }
            saw_iend = true;
            pos = crc_end;
            break;
        }
        pos = crc_end;
    }

    let Some((width, height, bit_depth, color_type)) = ihdr else {
        return Err("missing IHDR chunk".to_string());
    };
    if !saw_idat || !idat_nonempty {
        return Err("missing non-empty IDAT chunk".to_string());
    }
    if !saw_iend || pos != bytes.len() {
        return Err("missing terminal IEND chunk".to_string());
    }
    Ok(PngInfo {
        width,
        height,
        bit_depth,
        color_type,
        byte_len: bytes.len(),
    })
}

/// Builds a minimal valid PNG chunk (used by tests and fixture builders).
#[cfg(test)]
pub fn make_test_png(width: u32, height: u32) -> Vec<u8> {
    fn push_chunk(out: &mut Vec<u8>, tag: &[u8; 4], data: &[u8]) {
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        let start = out.len();
        out.extend_from_slice(tag);
        out.extend_from_slice(data);
        let crc = crc32_ieee(&out[start..]);
        out.extend_from_slice(&crc.to_be_bytes());
    }
    let mut out = PNG_SIGNATURE.to_vec();
    let mut ihdr = Vec::with_capacity(13);
    ihdr.extend_from_slice(&width.to_be_bytes());
    ihdr.extend_from_slice(&height.to_be_bytes());
    ihdr.extend_from_slice(&[8, 2, 0, 0, 0]);
    push_chunk(&mut out, b"IHDR", &ihdr);
    // Valid zlib stream for a single zero RGB scanline (minimal IDAT).
    push_chunk(&mut out, b"IDAT", &[0x78, 0x9C, 0x63, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01]);
    push_chunk(&mut out, b"IEND", &[]);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn png_validator_accepts_real_png_and_rejects_truncated_or_bad_crc() {
        let valid = make_test_png(16, 12);
        let info = validate_png_bytes(&valid).expect("valid png");
        assert_eq!(info.width, 16);
        assert_eq!(info.height, 12);
        assert_eq!(info.byte_len, valid.len());

        // Reject truncated 10-byte PNG header.
        let mut trunc = PNG_SIGNATURE.to_vec();
        trunc.extend_from_slice(&[0, 0]);
        assert!(validate_png_bytes(&trunc).is_err());

        // Reject corrupted CRC.
        let mut bad_crc = valid.clone();
        let last = bad_crc.len() - 1;
        bad_crc[last] ^= 0xFF;
        assert!(validate_png_bytes(&bad_crc).is_err());

        // Reject oversized dimensions (>4096 or >12MP).
        assert!(validate_png_bytes(&make_test_png(4097, 1)).is_err());
        assert!(validate_png_bytes(&make_test_png(4000, 4000)).is_err());
    }
}
