//! Clean-room H.264/HEVC Annex-B SPS/VPS parser extracting VUI `ColorSpaceTag`
//! (`BT.601 | BT.709 | BT.2020`, `full_range`) and cropping offsets.

#[repr(u8)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ColorMatrix {
    Bt601 = 0,
    Bt709 = 1,
    Bt2020 = 2,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ColorSpaceTag {
    pub matrix: ColorMatrix,
    pub full_range: bool,
}

impl Default for ColorSpaceTag {
    fn default() -> Self {
        Self {
            matrix: ColorMatrix::Bt709,
            full_range: false,
        }
    }
}

impl ColorSpaceTag {
    pub fn from_tag(tag: u64) -> Self {
        let matrix = match tag / 2 {
            1 => ColorMatrix::Bt709,
            2 => ColorMatrix::Bt2020,
            _ => ColorMatrix::Bt601,
        };
        Self {
            matrix,
            full_range: (tag & 1) != 0,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VideoSpsInfo {
    pub width: u32,
    pub height: u32,
    pub crop_left: u32,
    pub crop_top: u32,
    pub crop_right: u32,
    pub crop_bottom: u32,
    pub color_space: ColorSpaceTag,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HevcProfileInfo {
    pub profile_space: u8,
    pub tier_flag: u8,
    pub profile_idc: u8,
    pub compat_flags: u32,
    pub constraint_flags: [u8; 6],
    pub level_idc: u8,
    pub chroma_format_idc: u8,
    pub bit_depth_luma_minus8: u8,
    pub bit_depth_chroma_minus8: u8,
}

/// Parses HEVC `profile_tier_level`, `chroma_format_idc`, and bit depths from a single SPS NALU
/// (starting at the 2-byte HEVC NAL header) for building a spec-compliant `hvcC` box.
pub fn parse_hevc_profile_info(sps_nalu: &[u8]) -> Option<HevcProfileInfo> {
    if sps_nalu.len() < 15 || ((sps_nalu[0] >> 1) & 0x3F) != 33 {
        return None;
    }
    let rbsp = strip_emulation_prevention(&sps_nalu[2..]);
    let mut r = BitReader::new(&rbsp);
    let _vps_id = r.read_bits(4)?;
    let max_sub_layers_minus1 = r.read_bits(3)?;
    let _temporal_id_nesting = r.read_bit()?;

    let profile_space = r.read_bits(2)? as u8;
    let tier_flag = r.read_bit()? as u8;
    let profile_idc = r.read_bits(5)? as u8;
    let compat_flags = r.read_bits(32)?;
    let mut constraint_flags = [0u8; 6];
    for slot in &mut constraint_flags {
        *slot = r.read_bits(8)? as u8;
    }
    let level_idc = r.read_bits(8)? as u8;

    let mut sub_profile = [0u32; 8];
    let mut sub_level = [0u32; 8];
    for i in 0..(max_sub_layers_minus1 as usize).min(7) {
        sub_profile[i] = r.read_bit()?;
        sub_level[i] = r.read_bit()?;
    }
    if max_sub_layers_minus1 > 0 {
        for _ in max_sub_layers_minus1..8 {
            r.skip_bits(2)?;
        }
    }
    for i in 0..(max_sub_layers_minus1 as usize).min(7) {
        if sub_profile[i] != 0 {
            r.skip_bits(88)?;
        }
        if sub_level[i] != 0 {
            r.skip_bits(8)?;
        }
    }

    let _sps_id = r.read_ue()?;
    let chroma_format_idc = r.read_ue()?.min(3) as u8;
    if chroma_format_idc == 3 {
        let _ = r.read_bit()?;
    }
    let _pic_w = r.read_ue()?;
    let _pic_h = r.read_ue()?;
    if r.read_bit()? != 0 {
        let _ = r.read_ue()?;
        let _ = r.read_ue()?;
        let _ = r.read_ue()?;
        let _ = r.read_ue()?;
    }
    let bit_depth_luma_minus8 = r.read_ue()?.min(7) as u8;
    let bit_depth_chroma_minus8 = r.read_ue()?.min(7) as u8;

    Some(HevcProfileInfo {
        profile_space,
        tier_flag,
        profile_idc,
        compat_flags,
        constraint_flags,
        level_idc,
        chroma_format_idc,
        bit_depth_luma_minus8,
        bit_depth_chroma_minus8,
    })
}

/// Formally proved VUI `matrix_coefficients` + height heuristic + `full_range` tag (`0..=5`).
pub fn vui_color_tag(matrix_coeffs: u64, height: u64, full_range_flag: u64) -> u64 {
    let matrix = if matrix_coeffs == 1 {
        1
    } else if matrix_coeffs == 5 || matrix_coeffs == 6 {
        0
    } else if matrix_coeffs == 9 || matrix_coeffs == 10 {
        2
    } else {
        if height >= 720 { 1 } else { 0 }
    };
    let range = u64::from(full_range_flag != 0);
    matrix * 2 + range
}

/// Splits an Annex-B byte stream into NALU slices (without start codes).
pub fn split_annexb_nalus(data: &[u8]) -> Vec<&[u8]> {
    let mut starts: Vec<(usize, usize)> = Vec::new();
    let mut i = 0;
    while i + 3 <= data.len() {
        if i + 4 <= data.len() && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1 {
            starts.push((i, i + 4));
            i += 4;
        } else if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            starts.push((i, i + 3));
            i += 3;
        } else {
            i += 1;
        }
    }
    let mut out = Vec::with_capacity(starts.len());
    for idx in 0..starts.len() {
        let payload_start = starts[idx].1;
        let payload_end = if idx + 1 < starts.len() {
            starts[idx + 1].0
        } else {
            data.len()
        };
        if payload_start < payload_end {
            out.push(&data[payload_start..payload_end]);
        }
    }
    out
}

/// Strips H.264/HEVC `00 00 03` emulation prevention bytes to yield RBSP bytes.
pub fn strip_emulation_prevention(nalu: &[u8]) -> Vec<u8> {
    let mut rbsp = Vec::with_capacity(nalu.len());
    let mut zeros = 0usize;
    for &b in nalu {
        if zeros >= 2 && b == 3 {
            zeros = 0;
            continue;
        }
        rbsp.push(b);
        if b == 0 {
            zeros += 1;
        } else {
            zeros = 0;
        }
    }
    rbsp
}

struct BitReader<'a> {
    bytes: &'a [u8],
    bit_pos: usize,
}

impl<'a> BitReader<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, bit_pos: 0 }
    }

    fn read_bit(&mut self) -> Option<u32> {
        let byte_idx = self.bit_pos / 8;
        let bit_off = 7 - (self.bit_pos % 8);
        let b = *self.bytes.get(byte_idx)?;
        self.bit_pos += 1;
        Some(((b >> bit_off) & 1) as u32)
    }

    fn read_bits(&mut self, n: usize) -> Option<u32> {
        if n > 32 {
            return None;
        }
        let mut val = 0u32;
        for _ in 0..n {
            val = (val << 1) | self.read_bit()?;
        }
        Some(val)
    }

    fn skip_bits(&mut self, n: usize) -> Option<()> {
        if self.bit_pos.checked_add(n)? > self.bytes.len().saturating_mul(8) {
            return None;
        }
        self.bit_pos += n;
        Some(())
    }

    fn read_ue(&mut self) -> Option<u32> {
        let mut zeros = 0usize;
        while self.read_bit()? == 0 {
            zeros += 1;
            if zeros > 31 {
                return None;
            }
        }
        if zeros == 0 {
            return Some(0);
        }
        let suffix = self.read_bits(zeros)?;
        ((1u32).checked_shl(zeros as u32)?).checked_sub(1)?.checked_add(suffix)
    }

    fn read_se(&mut self) -> Option<i32> {
        let code = self.read_ue()? as i64;
        let mag = (code + 1) / 2;
        if (code & 1) == 1 {
            Some(mag as i32)
        } else {
            Some((-mag) as i32)
        }
    }
}

fn skip_h264_scaling_list(r: &mut BitReader<'_>, size: usize) -> Option<()> {
    let mut last_scale = 8i32;
    let mut next_scale = 8i32;
    for _ in 0..size {
        if next_scale != 0 {
            let delta = r.read_se()?;
            next_scale = (last_scale + delta + 256) % 256;
        }
        last_scale = if next_scale == 0 { last_scale } else { next_scale };
    }
    Some(())
}

/// Parses an H.264 Annex-B config/packet buffer and extracts SPS dimensions, crop rect, and VUI color space.
pub fn parse_h264_sps_from_annexb(data: &[u8]) -> Option<VideoSpsInfo> {
    for nalu in split_annexb_nalus(data) {
        if let Some(&hdr) = nalu.first() {
            if (hdr & 0x1F) == 7 {
                if let Some(info) = parse_h264_sps_nalu(&nalu[1..]) {
                    return Some(info);
                }
            }
        }
    }
    None
}

fn parse_h264_sps_nalu(payload: &[u8]) -> Option<VideoSpsInfo> {
    let rbsp = strip_emulation_prevention(payload);
    let mut r = BitReader::new(&rbsp);
    let profile_idc = r.read_bits(8)?;
    let _constraints = r.read_bits(8)?;
    let _level_idc = r.read_bits(8)?;
    let _sps_id = r.read_ue()?;

    let mut chroma_format_idc = 1u32;
    let mut separate_colour_plane_flag = 0u32;
    if matches!(
        profile_idc,
        100 | 110 | 122 | 244 | 44 | 83 | 86 | 118 | 128 | 138 | 139 | 134 | 135
    ) {
        chroma_format_idc = r.read_ue()?;
        if chroma_format_idc == 3 {
            separate_colour_plane_flag = r.read_bit()?;
        }
        let _bit_depth_luma = r.read_ue()?;
        let _bit_depth_chroma = r.read_ue()?;
        let _qpprime_zero = r.read_bit()?;
        if r.read_bit()? != 0 {
            let count = if chroma_format_idc != 3 { 8 } else { 12 };
            for i in 0..count {
                if r.read_bit()? != 0 {
                    skip_h264_scaling_list(&mut r, if i < 6 { 16 } else { 64 })?;
                }
            }
        }
    }

    let _log2_max_frame_num = r.read_ue()?;
    let pic_order_cnt_type = r.read_ue()?;
    if pic_order_cnt_type == 0 {
        let _log2_max_poc = r.read_ue()?;
    } else if pic_order_cnt_type == 1 {
        let _delta_always_zero = r.read_bit()?;
        let _offset_non_ref = r.read_se()?;
        let _offset_t2b = r.read_se()?;
        let cycle = r.read_ue()?;
        for _ in 0..cycle {
            let _ = r.read_se()?;
        }
    }
    let _max_num_ref = r.read_ue()?;
    let _gaps = r.read_bit()?;
    let pic_width_in_mbs_minus1 = r.read_ue()?;
    let pic_height_in_map_units_minus1 = r.read_ue()?;
    let frame_mbs_only_flag = r.read_bit()?;
    if frame_mbs_only_flag == 0 {
        let _mb_adaptive = r.read_bit()?;
    }
    let _direct_8x8 = r.read_bit()?;

    let (mut cl, mut cr, mut ct, mut cb) = (0u32, 0u32, 0u32, 0u32);
    if r.read_bit()? != 0 {
        let raw_cl = r.read_ue()?;
        let raw_cr = r.read_ue()?;
        let raw_ct = r.read_ue()?;
        let raw_cb = r.read_ue()?;
        let (sub_w, sub_h) = if separate_colour_plane_flag == 1 {
            (1u32, 1u32)
        } else {
            match chroma_format_idc {
                0 => (1, 1),
                1 => (2, 2),
                2 => (2, 1),
                _ => (1, 1),
            }
        };
        let crop_unit_x = sub_w;
        let crop_unit_y = sub_h * (2 - frame_mbs_only_flag);
        cl = raw_cl.saturating_mul(crop_unit_x);
        cr = raw_cr.saturating_mul(crop_unit_x);
        ct = raw_ct.saturating_mul(crop_unit_y);
        cb = raw_cb.saturating_mul(crop_unit_y);
    }

    let coded_w = pic_width_in_mbs_minus1.checked_add(1)?.checked_mul(16)?;
    let coded_h = pic_height_in_map_units_minus1
        .checked_add(1)?
        .checked_mul(16)?
        .checked_mul(2 - frame_mbs_only_flag)?;
    let visible_h = coded_h.saturating_sub(ct.saturating_add(cb));

    let mut matrix_coeffs = 2u64;
    let mut full_range = 0u64;
    if r.read_bit().unwrap_or(0) != 0 {
        if r.read_bit().unwrap_or(0) != 0 {
            let aspect = r.read_bits(8).unwrap_or(0);
            if aspect == 255 {
                let _ = r.skip_bits(32);
            }
        }
        if r.read_bit().unwrap_or(0) != 0 {
            let _ = r.skip_bits(1);
        }
        if r.read_bit().unwrap_or(0) != 0 {
            let _video_format = r.read_bits(3);
            full_range = r.read_bit().unwrap_or(0) as u64;
            if r.read_bit().unwrap_or(0) != 0 {
                let _colour_primaries = r.read_bits(8);
                let _transfer = r.read_bits(8);
                matrix_coeffs = r.read_bits(8).unwrap_or(2) as u64;
            }
        }
    }

    Some(VideoSpsInfo {
        width: coded_w.saturating_sub(cl.saturating_add(cr)),
        height: visible_h,
        crop_left: cl,
        crop_top: ct,
        crop_right: cr,
        crop_bottom: cb,
        color_space: ColorSpaceTag::from_tag(vui_color_tag(matrix_coeffs, visible_h as u64, full_range)),
    })
}

/// Parses an HEVC Annex-B config/packet buffer and extracts SPS dimensions, conformance crop, and VUI color space.
pub fn parse_hevc_sps_from_annexb(data: &[u8]) -> Option<VideoSpsInfo> {
    for nalu in split_annexb_nalus(data) {
        if nalu.len() >= 2 {
            let nal_type = (nalu[0] >> 1) & 0x3F;
            if nal_type == 33 {
                if let Some(info) = parse_hevc_sps_nalu(&nalu[2..]) {
                    return Some(info);
                }
            }
        }
    }
    None
}

fn parse_hevc_sps_nalu(payload: &[u8]) -> Option<VideoSpsInfo> {
    let rbsp = strip_emulation_prevention(payload);
    let mut r = BitReader::new(&rbsp);
    let _vps_id = r.read_bits(4)?;
    let max_sub_layers_minus1 = r.read_bits(3)?;
    let _temporal_id_nesting = r.read_bit()?;

    // profile_tier_level(1, max_sub_layers_minus1)
    r.skip_bits(8 + 32 + 48 + 8)?; // general profile/flags/constraints/level
    let mut sub_profile = [0u32; 8];
    let mut sub_level = [0u32; 8];
    for i in 0..(max_sub_layers_minus1 as usize).min(7) {
        sub_profile[i] = r.read_bit()?;
        sub_level[i] = r.read_bit()?;
    }
    if max_sub_layers_minus1 > 0 {
        for _ in max_sub_layers_minus1..8 {
            r.skip_bits(2)?;
        }
    }
    for i in 0..(max_sub_layers_minus1 as usize).min(7) {
        if sub_profile[i] != 0 {
            r.skip_bits(88)?;
        }
        if sub_level[i] != 0 {
            r.skip_bits(8)?;
        }
    }

    let _sps_id = r.read_ue()?;
    let chroma_format_idc = r.read_ue()?;
    let mut separate_colour_plane = 0u32;
    if chroma_format_idc == 3 {
        separate_colour_plane = r.read_bit()?;
    }
    let pic_w = r.read_ue()?;
    let pic_h = r.read_ue()?;
    let (mut cl, mut cr, mut ct, mut cb) = (0u32, 0u32, 0u32, 0u32);
    if r.read_bit()? != 0 {
        let raw_cl = r.read_ue()?;
        let raw_cr = r.read_ue()?;
        let raw_ct = r.read_ue()?;
        let raw_cb = r.read_ue()?;
        let (sub_w, sub_h) = if separate_colour_plane == 1 {
            (1u32, 1u32)
        } else {
            match chroma_format_idc {
                1 => (2, 2),
                2 => (2, 1),
                _ => (1, 1),
            }
        };
        cl = raw_cl.saturating_mul(sub_w);
        cr = raw_cr.saturating_mul(sub_w);
        ct = raw_ct.saturating_mul(sub_h);
        cb = raw_cb.saturating_mul(sub_h);
    }
    let visible_h = pic_h.saturating_sub(ct.saturating_add(cb));
    let _bd_luma = r.read_ue()?;
    let _bd_chroma = r.read_ue()?;
    let log2_max_poc = r.read_ue()?;
    let sub_layer_ordering = r.read_bit()?;
    let start_i = if sub_layer_ordering != 0 {
        0
    } else {
        max_sub_layers_minus1
    };
    for _ in start_i..=max_sub_layers_minus1 {
        let _ = r.read_ue()?;
        let _ = r.read_ue()?;
        let _ = r.read_ue()?;
    }
    let _ = r.read_ue()?; // log2_min_luma_coding_block_size_minus3
    let _ = r.read_ue()?; // log2_diff_max_min_luma_coding_block_size
    let _ = r.read_ue()?; // log2_min_luma_transform_block_size_minus2
    let _ = r.read_ue()?; // log2_diff_max_min_luma_transform_block_size
    let _ = r.read_ue()?; // max_transform_hierarchy_depth_inter
    let _ = r.read_ue()?; // max_transform_hierarchy_depth_intra
    if r.read_bit()? != 0 && r.read_bit()? != 0 {
        for size_id in 0..4 {
            let count = if size_id == 3 { 2 } else { 6 };
            for _ in 0..count {
                if r.read_bit()? == 0 {
                    let _ = r.read_ue()?;
                } else {
                    let coef_num = 64usize.min(1usize << (4 + (size_id << 1)));
                    if size_id > 1 {
                        let _ = r.read_se()?;
                    }
                    for _ in 0..coef_num {
                        let _ = r.read_se()?;
                    }
                }
            }
        }
    }
    let _amp = r.read_bit()?;
    let _sao = r.read_bit()?;
    if r.read_bit()? != 0 {
        r.skip_bits(8)?;
        let _ = r.read_ue()?;
        let _ = r.read_ue()?;
        let _ = r.read_bit()?;
    }
    let num_st_rps = r.read_ue()?;
    let mut prev_num_delta_pocs = 0u32;
    for idx in 0..num_st_rps {
        let inter_ref = if idx != 0 { r.read_bit()? } else { 0 };
        if inter_ref != 0 {
            if idx == num_st_rps {
                let _ = r.read_ue()?;
            }
            let _ = r.read_bit()?;
            let _ = r.read_ue()?;
            let mut next_delta = 0u32;
            for _ in 0..=prev_num_delta_pocs {
                let used = r.read_bit()?;
                if used != 0 || r.read_bit()? != 0 {
                    next_delta += 1;
                }
            }
            prev_num_delta_pocs = next_delta;
        } else {
            let neg = r.read_ue()?;
            let pos = r.read_ue()?;
            for _ in 0..neg {
                let _ = r.read_ue()?;
                let _ = r.read_bit()?;
            }
            for _ in 0..pos {
                let _ = r.read_ue()?;
                let _ = r.read_bit()?;
            }
            prev_num_delta_pocs = neg.saturating_add(pos);
        }
    }
    if r.read_bit()? != 0 {
        let num_lt = r.read_ue()?;
        for _ in 0..num_lt {
            r.skip_bits((log2_max_poc + 4) as usize)?;
            let _ = r.read_bit()?;
        }
    }
    let _tmvp = r.read_bit()?;
    let _strong_intra = r.read_bit()?;

    let mut matrix_coeffs = 2u64;
    let mut full_range = 0u64;
    if r.read_bit().unwrap_or(0) != 0 {
        if r.read_bit().unwrap_or(0) != 0 {
            let aspect = r.read_bits(8).unwrap_or(0);
            if aspect == 255 {
                let _ = r.skip_bits(32);
            }
        }
        if r.read_bit().unwrap_or(0) != 0 {
            let _ = r.skip_bits(1);
        }
        if r.read_bit().unwrap_or(0) != 0 {
            let _ = r.read_bits(3);
            full_range = r.read_bit().unwrap_or(0) as u64;
            if r.read_bit().unwrap_or(0) != 0 {
                let _prim = r.read_bits(8);
                let _xfer = r.read_bits(8);
                matrix_coeffs = r.read_bits(8).unwrap_or(2) as u64;
            }
        }
    }

    Some(VideoSpsInfo {
        width: pic_w.saturating_sub(cl.saturating_add(cr)),
        height: visible_h,
        crop_left: cl,
        crop_top: ct,
        crop_right: cr,
        crop_bottom: cb,
        color_space: ColorSpaceTag::from_tag(vui_color_tag(matrix_coeffs, visible_h as u64, full_range)),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct BitWriter {
        bits: Vec<u8>,
    }
    impl BitWriter {
        fn bit(&mut self, b: u8) {
            self.bits.push(b & 1);
        }
        fn bits_u(&mut self, val: u32, n: usize) {
            for i in (0..n).rev() {
                self.bit(((val >> i) & 1) as u8);
            }
        }
        fn ue(&mut self, val: u32) {
            let code = val + 1;
            let len = 32 - code.leading_zeros() as usize;
            for _ in 0..(len - 1) {
                self.bit(0);
            }
            self.bits_u(code, len);
        }
        fn into_bytes(self) -> Vec<u8> {
            let mut out = Vec::new();
            for chunk in self.bits.chunks(8) {
                let mut b = 0u8;
                for (i, &bit) in chunk.iter().enumerate() {
                    b |= bit << (7 - i);
                }
                out.push(b);
            }
            out
        }
    }

    #[test]
    fn h264_sps_extracts_crop_and_vui_color() {
        let mut w = BitWriter::default();
        w.bits_u(66, 8); // Baseline
        w.bits_u(0, 8);
        w.bits_u(40, 8);
        w.ue(0); // sps_id
        w.ue(0); // log2_max_frame_num_minus4
        w.ue(0); // pic_order_cnt_type
        w.ue(0); // log2_max_pic_order_cnt_lsb_minus4
        w.ue(1); // max_num_ref_frames
        w.bit(0); // gaps
        w.ue(119); // 120 * 16 = 1920
        w.ue(67); // 68 * 16 = 1088
        w.bit(1); // frame_mbs_only_flag
        w.bit(1); // direct_8x8_inference
        w.bit(1); // frame_cropping_flag
        w.ue(0);
        w.ue(0);
        w.ue(0);
        w.ue(4); // crop_bottom = 4 * 2 = 8 -> 1080
        w.bit(1); // vui_parameters_present
        w.bit(0); // aspect_ratio
        w.bit(0); // overscan
        w.bit(1); // video_signal_type_present
        w.bits_u(5, 3);
        w.bit(1); // full_range = 1
        w.bit(1); // colour_description_present
        w.bits_u(1, 8);
        w.bits_u(1, 8);
        w.bits_u(1, 8); // BT.709

        let mut annexb = vec![0, 0, 0, 1, 0x67];
        annexb.extend_from_slice(&w.into_bytes());
        let info = parse_h264_sps_from_annexb(&annexb).expect("parsed SPS");
        assert_eq!(info.width, 1920);
        assert_eq!(info.height, 1080);
        assert_eq!(info.crop_bottom, 8);
        assert_eq!(info.color_space.matrix, ColorMatrix::Bt709);
        assert!(info.color_space.full_range);
    }

    #[test]
    fn h264_sps_explicit_bt601_matrix_5_overrides_1080p_default() {
        let mut w = BitWriter::default();
        w.bits_u(100, 8); // High profile
        w.bits_u(0, 8);
        w.bits_u(40, 8);
        w.ue(0); // sps_id
        w.ue(1); // chroma_format_idc = 4:2:0
        w.ue(0); // bit_depth_luma_minus8
        w.ue(0); // bit_depth_chroma_minus8
        w.bit(0); // qpprime_y_zero_transform_bypass_flag
        w.bit(0); // seq_scaling_matrix_present_flag
        w.ue(0); // log2_max_frame_num_minus4
        w.ue(0); // pic_order_cnt_type
        w.ue(0); // log2_max_pic_order_cnt_lsb_minus4
        w.ue(1); // max_num_ref_frames
        w.bit(0); // gaps
        w.ue(119); // 1920
        w.ue(67); // 1088
        w.bit(1); // frame_mbs_only_flag
        w.bit(1); // direct_8x8_inference
        w.bit(1); // frame_cropping_flag
        w.ue(0);
        w.ue(0);
        w.ue(0);
        w.ue(4); // 1080 visible height
        w.bit(1); // vui_parameters_present
        w.bit(0); // aspect_ratio
        w.bit(0); // overscan
        w.bit(1); // video_signal_type_present
        w.bits_u(5, 3);
        w.bit(0); // limited range
        w.bit(1); // colour_description_present
        w.bits_u(5, 8);
        w.bits_u(5, 8);
        w.bits_u(5, 8); // BT.601 explicit

        let mut annexb = vec![0, 0, 0, 1, 0x67];
        annexb.extend_from_slice(&w.into_bytes());
        let info = parse_h264_sps_from_annexb(&annexb).expect("parsed H.264 SPS");
        assert_eq!(info.width, 1920);
        assert_eq!(info.height, 1080);
        assert_eq!(info.color_space.matrix, ColorMatrix::Bt601);
        assert!(!info.color_space.full_range);
    }

    #[test]
    fn hevc_sps_explicit_bt601_matrix_5_overrides_1080p_default() {
        let mut w = BitWriter::default();
        w.bits_u(0, 4); // vps_id
        w.bits_u(0, 3); // max_sub_layers_minus1
        w.bit(1); // temporal_id_nesting
        // profile_tier_level(1, 0)
        w.bits_u(0, 2); // profile_space
        w.bit(0); // tier_flag
        w.bits_u(1, 5); // profile_idc = Main
        w.bits_u(0x6000_0000, 32); // compat_flags
        for _ in 0..6 {
            w.bits_u(0, 8); // constraint_indicator_flags
        }
        w.bits_u(120, 8); // level_idc
        w.ue(0); // sps_id
        w.ue(1); // chroma_format_idc = 4:2:0
        w.ue(1920); // pic_width
        w.ue(1080); // pic_height
        w.bit(0); // conformance_window_flag
        w.ue(0); // bit_depth_luma_minus8
        w.ue(0); // bit_depth_chroma_minus8
        w.ue(4); // log2_max_pic_order_cnt_lsb_minus4
        w.bit(1); // sub_layer_ordering_info_present_flag
        w.ue(1); // max_dec_pic_buffering
        w.ue(0); // max_num_reorder_pics
        w.ue(0); // max_latency_increase
        w.ue(0); // log2_min_luma_cb_size_minus3
        w.ue(3); // log2_diff_max_min_luma_cb_size
        w.ue(0); // log2_min_luma_tb_size_minus2
        w.ue(3); // log2_diff_max_min_luma_tb_size
        w.ue(0); // max_transform_hierarchy_depth_inter
        w.ue(0); // max_transform_hierarchy_depth_intra
        w.bit(0); // scaling_list_enabled
        w.bit(0); // amp_enabled
        w.bit(0); // sample_adaptive_offset_enabled
        w.bit(0); // pcm_enabled
        w.ue(0); // num_short_term_ref_pic_sets
        w.bit(0); // long_term_ref_pics_present
        w.bit(0); // sps_temporal_mvp_enabled
        w.bit(0); // strong_intra_smoothing_enabled
        w.bit(1); // vui_parameters_present
        w.bit(0); // aspect_ratio
        w.bit(0); // overscan
        w.bit(1); // video_signal_type_present
        w.bits_u(5, 3);
        w.bit(0); // limited range
        w.bit(1); // colour_description_present
        w.bits_u(5, 8);
        w.bits_u(5, 8);
        w.bits_u(5, 8); // BT.601 explicit

        let mut annexb = vec![0, 0, 0, 1, 0x42, 0x01]; // HEVC SPS NAL header (type 33)
        annexb.extend_from_slice(&w.into_bytes());
        let info = parse_hevc_sps_from_annexb(&annexb).expect("parsed HEVC SPS");
        assert_eq!(info.width, 1920);
        assert_eq!(info.height, 1080);
        assert_eq!(info.color_space.matrix, ColorMatrix::Bt601);
        assert!(!info.color_space.full_range);
    }
}
