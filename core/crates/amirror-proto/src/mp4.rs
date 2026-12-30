//! ISO BMFF / fMP4 box integrity validator, partial-recording classifier,
//! and minimal zero-FFmpeg streaming fMP4 muxer (`ftyp` + `moov` + `moof`/`mdat`).

use crate::vui::{parse_hevc_profile_info, split_annexb_nalus};
use std::io::{self, Read, Seek, SeekFrom};

pub const MP4_BOX_OK: u64 = 0;
pub const MP4_BOX_TRUNCATED_HEADER: u64 = 1;
pub const MP4_BOX_INVALID_SIZE: u64 = 2;
pub const MP4_BOX_OVERFLOW_OR_TRUNCATED_BODY: u64 = 3;

pub const MP4_REC_EMPTY: u64 = 0;
pub const MP4_REC_COMPLETE: u64 = 1;
pub const MP4_REC_PARTIAL_RECOVERABLE: u64 = 2;
pub const MP4_REC_CORRUPT: u64 = 3;

pub fn mp4_box_parse_status(remaining: u64, size32: u64, size64: u64) -> u64 {
    if remaining < 8 {
        MP4_BOX_TRUNCATED_HEADER
    } else if size32 == 0 {
        MP4_BOX_OK
    } else if size32 == 1 {
        if remaining < 16 {
            MP4_BOX_TRUNCATED_HEADER
        } else if size64 < 16 {
            MP4_BOX_INVALID_SIZE
        } else if remaining < size64 {
            MP4_BOX_OVERFLOW_OR_TRUNCATED_BODY
        } else {
            MP4_BOX_OK
        }
    } else if size32 < 8 {
        MP4_BOX_INVALID_SIZE
    } else if remaining < size32 {
        MP4_BOX_OVERFLOW_OR_TRUNCATED_BODY
    } else {
        MP4_BOX_OK
    }
}

pub fn mp4_box_consumed(remaining: u64, size32: u64, size64: u64) -> u64 {
    if mp4_box_parse_status(remaining, size32, size64) != MP4_BOX_OK {
        return 0;
    }
    if size32 == 0 {
        remaining
    } else if size32 == 1 {
        size64
    } else {
        size32
    }
}

pub fn mp4_box_header_len(remaining: u64, size32: u64, size64: u64) -> u64 {
    if mp4_box_parse_status(remaining, size32, size64) != MP4_BOX_OK {
        return 0;
    }
    if size32 == 1 {
        16
    } else {
        8
    }
}

pub fn mp4_classify_recording(
    file_len: u64,
    has_ftyp: u64,
    has_moov: u64,
    has_mdat: u64,
    complete_fragments: u64,
    pending_moof: u64,
    hit_parse_error: u64,
) -> u64 {
    if file_len == 0 {
        MP4_REC_EMPTY
    } else if hit_parse_error == 0 && pending_moof == 0 && has_moov == 1 && has_mdat == 1 {
        MP4_REC_COMPLETE
    } else if has_ftyp == 1 && has_moov == 1 && complete_fragments > 0 {
        MP4_REC_PARTIAL_RECOVERABLE
    } else {
        MP4_REC_CORRUPT
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecordingClass {
    Empty,
    Complete,
    PartialRecoverable,
    Corrupt,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Mp4VerificationReport {
    pub class: RecordingClass,
    pub file_len: u64,
    pub has_ftyp: bool,
    pub has_moov: bool,
    pub has_mdat: bool,
    pub complete_fragments: u64,
    pub pending_moof: bool,
    pub hit_parse_error: bool,
}

pub fn verify_mp4_bytes(bytes: &[u8]) -> Mp4VerificationReport {
    let mut cursor = io::Cursor::new(bytes);
    verify_mp4_reader(&mut cursor).unwrap_or(Mp4VerificationReport {
        class: RecordingClass::Corrupt,
        file_len: bytes.len() as u64,
        has_ftyp: false,
        has_moov: false,
        has_mdat: false,
        complete_fragments: 0,
        pending_moof: false,
        hit_parse_error: true,
    })
}

pub fn verify_mp4_reader<R: Read + Seek>(reader: &mut R) -> io::Result<Mp4VerificationReport> {
    let file_len = reader.seek(SeekFrom::End(0))?;
    let mut offset = 0u64;
    let mut has_ftyp = false;
    let mut has_moov = false;
    let mut has_mdat = false;
    let mut pending_moof = false;
    let mut complete_fragments = 0u64;
    let mut hit_parse_error = false;

    while offset < file_len {
        let remaining = file_len - offset;
        if remaining < 8 {
            hit_parse_error = true;
            break;
        }
        reader.seek(SeekFrom::Start(offset))?;
        let mut hdr = [0u8; 8];
        match reader.read_exact(&mut hdr) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => {
                hit_parse_error = true;
                break;
            }
            Err(e) => return Err(e),
        }
        let size32 = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
        let box_type = [hdr[4], hdr[5], hdr[6], hdr[7]];
        let size64 = if size32 == 1 {
            if remaining < 16 {
                hit_parse_error = true;
                break;
            }
            let mut ext = [0u8; 8];
            match reader.read_exact(&mut ext) {
                Ok(()) => {}
                Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => {
                    hit_parse_error = true;
                    break;
                }
                Err(e) => return Err(e),
            }
            u64::from_be_bytes(ext)
        } else {
            0
        };
        let status = mp4_box_parse_status(remaining, size32, size64);
        if status != MP4_BOX_OK {
            hit_parse_error = true;
            break;
        }
        let box_size = mp4_box_consumed(remaining, size32, size64);
        let hdr_len = mp4_box_header_len(remaining, size32, size64);
        if box_size > hdr_len {
            match &box_type {
                b"ftyp" => has_ftyp = true,
                b"moov" => has_moov = true,
                b"moof" => pending_moof = true,
                b"mdat" => {
                    has_mdat = true;
                    if pending_moof {
                        complete_fragments = complete_fragments.saturating_add(1);
                        pending_moof = false;
                    }
                }
                _ => {}
            }
        }
        offset += box_size;
    }

    let cls = match mp4_classify_recording(
        file_len,
        u64::from(has_ftyp),
        u64::from(has_moov),
        u64::from(has_mdat),
        complete_fragments,
        u64::from(pending_moof),
        u64::from(hit_parse_error),
    ) {
        MP4_REC_EMPTY => RecordingClass::Empty,
        MP4_REC_COMPLETE => RecordingClass::Complete,
        MP4_REC_PARTIAL_RECOVERABLE => RecordingClass::PartialRecoverable,
        _ => RecordingClass::Corrupt,
    };
    Ok(Mp4VerificationReport {
        class: cls,
        file_len,
        has_ftyp,
        has_moov,
        has_mdat,
        complete_fragments,
        pending_moof,
        hit_parse_error,
    })
}

fn mp4_box(fourcc: [u8; 4], payload: &[u8]) -> Vec<u8> {
    let total = (8usize + payload.len()) as u32;
    let mut out = Vec::with_capacity(total as usize);
    out.extend_from_slice(&total.to_be_bytes());
    out.extend_from_slice(&fourcc);
    out.extend_from_slice(payload);
    out
}

fn mp4_fullbox(fourcc: [u8; 4], version: u8, flags: u32, payload: &[u8]) -> Vec<u8> {
    let mut body = Vec::with_capacity(4 + payload.len());
    body.push(version);
    body.extend_from_slice(&flags.to_be_bytes()[1..4]);
    body.extend_from_slice(payload);
    mp4_box(fourcc, &body)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MuxVideoCodec {
    H264,
    Hevc,
}

/// Converts an Annex-B buffer into 4-byte BE length-prefixed samples (AVCC/HVCC).
pub fn annexb_to_length_prefixed(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    for nalu in split_annexb_nalus(data) {
        if nalu.len() <= u32::MAX as usize {
            out.extend_from_slice(&(nalu.len() as u32).to_be_bytes());
            out.extend_from_slice(nalu);
        }
    }
    out
}

struct FragmentSample {
    duration: u32,
    is_sync: bool,
    data: Vec<u8>,
}

/// Minimal clean-room streaming fragmented MP4 muxer (zero FFmpeg dependency).
/// Flushed `moof` + `mdat` chunks remain playable even if recording stops abruptly.
pub struct Fmp4Muxer {
    codec: MuxVideoCodec,
    width: u16,
    height: u16,
    timescale: u32,
    sequence_number: u32,
    base_decode_time: u64,
    pending: Vec<FragmentSample>,
}

impl Fmp4Muxer {
    pub fn new(codec: MuxVideoCodec, width: u16, height: u16, timescale: u32) -> Self {
        Self {
            codec,
            width,
            height,
            timescale: timescale.max(1),
            sequence_number: 1,
            base_decode_time: 0,
            pending: Vec::new(),
        }
    }

    /// Emits `ftyp` + `moov` initialization segment bytes.
    pub fn init_segment(&self, sps: &[u8], pps: &[u8], vps: Option<&[u8]>) -> Vec<u8> {
        let mut ftyp_body = Vec::new();
        ftyp_body.extend_from_slice(b"iso5");
        ftyp_body.extend_from_slice(&512u32.to_be_bytes());
        ftyp_body.extend_from_slice(b"iso5iso6mp41");
        let ftyp = mp4_box(*b"ftyp", &ftyp_body);

        let mut mvhd_body = [0u8; 96];
        mvhd_body[8..12].copy_from_slice(&self.timescale.to_be_bytes());
        mvhd_body[16..20].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        mvhd_body[20..22].copy_from_slice(&0x0100u16.to_be_bytes());
        mvhd_body[32..36].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        mvhd_body[48..52].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        mvhd_body[64..68].copy_from_slice(&0x4000_0000u32.to_be_bytes());
        mvhd_body[92..96].copy_from_slice(&2u32.to_be_bytes()); // next_track_ID
        let mvhd = mp4_fullbox(*b"mvhd", 0, 0, &mvhd_body);

        let mut tkhd_body = [0u8; 80];
        tkhd_body[8..12].copy_from_slice(&1u32.to_be_bytes()); // track_ID
        tkhd_body[36..40].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        tkhd_body[52..56].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        tkhd_body[68..72].copy_from_slice(&0x4000_0000u32.to_be_bytes());
        tkhd_body[72..76].copy_from_slice(&((self.width as u32) << 16).to_be_bytes());
        tkhd_body[76..80].copy_from_slice(&((self.height as u32) << 16).to_be_bytes());
        let tkhd = mp4_fullbox(*b"tkhd", 0, 3, &tkhd_body);

        let mut mdhd_body = [0u8; 20];
        mdhd_body[8..12].copy_from_slice(&self.timescale.to_be_bytes());
        mdhd_body[16..18].copy_from_slice(&0x55C4u16.to_be_bytes()); // und
        let mdhd = mp4_fullbox(*b"mdhd", 0, 0, &mdhd_body);

        let mut hdlr_body = Vec::new();
        hdlr_body.extend_from_slice(&0u32.to_be_bytes());
        hdlr_body.extend_from_slice(b"vide");
        hdlr_body.extend_from_slice(&[0u8; 12]);
        hdlr_body.extend_from_slice(b"VideoHandler\0");
        let hdlr = mp4_fullbox(*b"hdlr", 0, 0, &hdlr_body);

        let vmhd = mp4_fullbox(*b"vmhd", 0, 1, &[0u8; 8]);
        let url_box = mp4_fullbox(*b"url ", 0, 1, &[]);
        let mut dref_body = 1u32.to_be_bytes().to_vec();
        dref_body.extend_from_slice(&url_box);
        let dinf = mp4_box(*b"dinf", &mp4_fullbox(*b"dref", 0, 0, &dref_body));

        let sample_entry = match self.codec {
            MuxVideoCodec::H264 => {
                let mut avcc = vec![
                    1,
                    *sps.get(1).unwrap_or(&0x42),
                    *sps.get(2).unwrap_or(&0xC0),
                    *sps.get(3).unwrap_or(&0x28),
                    0xFF, // 4-byte NALU lengths
                    0xE1, // 1 SPS
                ];
                avcc.extend_from_slice(&(sps.len() as u16).to_be_bytes());
                avcc.extend_from_slice(sps);
                avcc.push(1); // 1 PPS
                avcc.extend_from_slice(&(pps.len() as u16).to_be_bytes());
                avcc.extend_from_slice(pps);
                self.build_visual_sample_entry(*b"avc1", mp4_box(*b"avcC", &avcc))
            }
            MuxVideoCodec::Hevc => {
                // ISO/IEC 14496-15 HEVCDecoderConfigurationRecord with real SPS profile/tier/level/chroma
                // and mandatory reserved `1`-bits.
                let mut hvcc = vec![0u8; 22];
                hvcc[0] = 1; // configurationVersion
                if let Some(info) = parse_hevc_profile_info(sps) {
                    hvcc[1] = (info.profile_space << 6)
                        | (info.tier_flag << 5)
                        | (info.profile_idc & 0x1F);
                    hvcc[2..6].copy_from_slice(&info.compat_flags.to_be_bytes());
                    hvcc[6..12].copy_from_slice(&info.constraint_flags);
                    hvcc[12] = info.level_idc;
                    hvcc[13] = 0xF0; // reserved 1111 + min_spatial_segmentation_idc[11:8]
                    hvcc[14] = 0x00;
                    hvcc[15] = 0xFC; // reserved 111111 + parallelismType=0
                    hvcc[16] = 0xFC | (info.chroma_format_idc & 0x03);
                    hvcc[17] = 0xF8 | (info.bit_depth_luma_minus8 & 0x07);
                    hvcc[18] = 0xF8 | (info.bit_depth_chroma_minus8 & 0x07);
                } else {
                    hvcc[1] = 0x01; // Main profile fallback if short synthetic SPS
                    hvcc[2] = 0x60;
                    hvcc[6] = 0xB0;
                    hvcc[12] = 120; // level 4.0
                    hvcc[13] = 0xF0;
                    hvcc[14] = 0x00;
                    hvcc[15] = 0xFC;
                    hvcc[16] = 0xFC | 1; // 4:2:0
                    hvcc[17] = 0xF8; // 8-bit luma
                    hvcc[18] = 0xF8; // 8-bit chroma
                }
                hvcc[21] = 0x03; // 4-byte NALU lengthSizeMinusOne
                let mut arrays = 0u8;
                let mut array_bytes = Vec::new();
                if let Some(v) = vps {
                    arrays += 1;
                    array_bytes.push(0xA0 | 32);
                    array_bytes.extend_from_slice(&1u16.to_be_bytes());
                    array_bytes.extend_from_slice(&(v.len() as u16).to_be_bytes());
                    array_bytes.extend_from_slice(v);
                }
                arrays += 1;
                array_bytes.push(0xA0 | 33);
                array_bytes.extend_from_slice(&1u16.to_be_bytes());
                array_bytes.extend_from_slice(&(sps.len() as u16).to_be_bytes());
                array_bytes.extend_from_slice(sps);
                arrays += 1;
                array_bytes.push(0xA0 | 34);
                array_bytes.extend_from_slice(&1u16.to_be_bytes());
                array_bytes.extend_from_slice(&(pps.len() as u16).to_be_bytes());
                array_bytes.extend_from_slice(pps);
                hvcc.push(arrays);
                hvcc.extend_from_slice(&array_bytes);
                self.build_visual_sample_entry(*b"hvc1", mp4_box(*b"hvcC", &hvcc))
            }
        };

        let mut stsd_body = 1u32.to_be_bytes().to_vec();
        stsd_body.extend_from_slice(&sample_entry);
        let stbl = mp4_box(
            *b"stbl",
            &[
                mp4_fullbox(*b"stsd", 0, 0, &stsd_body),
                mp4_fullbox(*b"stts", 0, 0, &0u32.to_be_bytes()),
                mp4_fullbox(*b"stsc", 0, 0, &0u32.to_be_bytes()),
                mp4_fullbox(*b"stsz", 0, 0, &[0u8; 8]),
                mp4_fullbox(*b"stco", 0, 0, &0u32.to_be_bytes()),
            ]
            .concat(),
        );
        let minf = mp4_box(*b"minf", &[vmhd, dinf, stbl].concat());
        let mdia = mp4_box(*b"mdia", &[mdhd, hdlr, minf].concat());
        let trak = mp4_box(*b"trak", &[tkhd, mdia].concat());

        let mut trex_body = [0u8; 20];
        trex_body[0..4].copy_from_slice(&1u32.to_be_bytes());
        trex_body[4..8].copy_from_slice(&1u32.to_be_bytes());
        let mvex = mp4_box(*b"mvex", &mp4_fullbox(*b"trex", 0, 0, &trex_body));
        let moov = mp4_box(*b"moov", &[mvhd, trak, mvex].concat());

        [ftyp, moov].concat()
    }

    fn build_visual_sample_entry(&self, fourcc: [u8; 4], codec_box: Vec<u8>) -> Vec<u8> {
        let mut body = vec![0u8; 78];
        body[6..8].copy_from_slice(&1u16.to_be_bytes()); // data_ref_index
        body[24..26].copy_from_slice(&self.width.to_be_bytes());
        body[26..28].copy_from_slice(&self.height.to_be_bytes());
        body[28..32].copy_from_slice(&0x0048_0000u32.to_be_bytes());
        body[32..36].copy_from_slice(&0x0048_0000u32.to_be_bytes());
        body[40..42].copy_from_slice(&1u16.to_be_bytes());
        body[74..76].copy_from_slice(&0x0018u16.to_be_bytes());
        body[76..78].copy_from_slice(&0xFFFFu16.to_be_bytes());
        body.extend_from_slice(&codec_box);
        mp4_box(fourcc, &body)
    }

    pub fn push_annexb_sample(&mut self, annexb: &[u8], duration: u32, is_sync: bool) {
        let data = annexb_to_length_prefixed(annexb);
        if !data.is_empty() {
            self.pending.push(FragmentSample {
                duration: duration.max(1),
                is_sync,
                data,
            });
        }
    }

    /// Flushes queued samples into a self-contained `moof` + `mdat` fragment pair.
    pub fn flush_fragment(&mut self) -> Option<Vec<u8>> {
        if self.pending.is_empty() {
            return None;
        }
        let samples = std::mem::take(&mut self.pending);
        let mfhd = mp4_fullbox(*b"mfhd", 0, 0, &self.sequence_number.to_be_bytes());
        self.sequence_number = self.sequence_number.wrapping_add(1);

        let tfhd = mp4_fullbox(*b"tfhd", 0, 0x02_0000, &1u32.to_be_bytes()); // default-base-is-moof
        let tfdt = mp4_fullbox(*b"tfdt", 1, 0, &self.base_decode_time.to_be_bytes());

        // trun flags: data-offset-present (0x01) | duration (0x100) | size (0x200) | flags (0x400)
        let trun_flags = 0x00_0701u32;
        let sample_count = samples.len() as u32;
        let trun_payload_len = 8 + samples.len() * 12;
        let trun_total = 12 + trun_payload_len;
        let traf_total = 8 + tfhd.len() + tfdt.len() + trun_total;
        let moof_total = 8 + mfhd.len() + traf_total;
        let data_offset = (moof_total + 8) as i32;

        let mut trun_body = Vec::with_capacity(trun_payload_len);
        trun_body.extend_from_slice(&sample_count.to_be_bytes());
        trun_body.extend_from_slice(&data_offset.to_be_bytes());
        let mut mdat_payload = Vec::new();
        for s in &samples {
            trun_body.extend_from_slice(&s.duration.to_be_bytes());
            trun_body.extend_from_slice(&(s.data.len() as u32).to_be_bytes());
            let sflags = if s.is_sync { 0x0200_0000u32 } else { 0x0101_0000u32 };
            trun_body.extend_from_slice(&sflags.to_be_bytes());
            self.base_decode_time = self.base_decode_time.saturating_add(s.duration as u64);
            mdat_payload.extend_from_slice(&s.data);
        }
        let trun = mp4_fullbox(*b"trun", 0, trun_flags, &trun_body);
        let traf = mp4_box(*b"traf", &[tfhd, tfdt, trun].concat());
        let moof = mp4_box(*b"moof", &[mfhd, traf].concat());
        let mdat = mp4_box(*b"mdat", &mdat_payload);
        Some([moof, mdat].concat())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fmp4_muxer_roundtrips_complete_and_partial_recovery() {
        let mut mux = Fmp4Muxer::new(MuxVideoCodec::H264, 1280, 720, 90_000);
        let init = mux.init_segment(&[0x67, 0x42, 0xC0, 0x1F], &[0x68, 0xCE], None);
        let f1_s0 = [0, 0, 0, 1, 0x65, 0x88, 0x84];
        let f1_s1 = [0, 0, 0, 1, 0x41, 0x9A];
        mux.push_annexb_sample(&f1_s0, 1500, true);
        mux.push_annexb_sample(&f1_s1, 1500, false);
        let frag1 = mux.flush_fragment().expect("frag1");

        let f2_s0 = [0, 0, 0, 1, 0x65, 0x77, 0x11, 0x22];
        let f2_s1 = [0, 0, 0, 1, 0x41, 0xBC, 0xDE];
        mux.push_annexb_sample(&f2_s0, 3000, true);
        mux.push_annexb_sample(&f2_s1, 1500, false);
        let frag2 = mux.flush_fragment().expect("frag2");

        let mut stream = init;
        stream.extend_from_slice(&frag1);
        stream.extend_from_slice(&frag2);

        let complete = verify_mp4_bytes(&stream);
        assert_eq!(complete.class, RecordingClass::Complete);
        assert_eq!(complete.complete_fragments, 2);

        // Independently parse top-level boxes and validate `trun` `data_offset` + sample sizes
        // against actual emitted `mdat` payloads across BOTH fragments.
        let expected_frags: Vec<(Vec<u32>, Vec<Vec<u8>>)> = vec![
            (
                vec![1500, 1500],
                vec![
                    annexb_to_length_prefixed(&f1_s0),
                    annexb_to_length_prefixed(&f1_s1),
                ],
            ),
            (
                vec![3000, 1500],
                vec![
                    annexb_to_length_prefixed(&f2_s0),
                    annexb_to_length_prefixed(&f2_s1),
                ],
            ),
        ];
        let mut cursor = 0usize;
        let mut frag_idx = 0usize;
        let mut last_moof_offset: Option<usize> = None;
        let mut parsed_trun: Option<(i32, Vec<(u32, u32)>)> = None;
        while cursor + 8 <= stream.len() {
            let sz = u32::from_be_bytes(stream[cursor..cursor + 4].try_into().unwrap()) as usize;
            let ty = &stream[cursor + 4..cursor + 8];
            let body = &stream[cursor + 8..cursor + sz];
            if ty == b"moof" {
                last_moof_offset = Some(cursor);
                let mut mcur = 0usize;
                while mcur + 8 <= body.len() {
                    let msz = u32::from_be_bytes(body[mcur..mcur + 4].try_into().unwrap()) as usize;
                    if &body[mcur + 4..mcur + 8] == b"traf" {
                        let t_body = &body[mcur + 8..mcur + msz];
                        let mut tcur = 0usize;
                        while tcur + 8 <= t_body.len() {
                            let tsz =
                                u32::from_be_bytes(t_body[tcur..tcur + 4].try_into().unwrap())
                                    as usize;
                            if &t_body[tcur + 4..tcur + 8] == b"trun" {
                                let trun = &t_body[tcur + 8..tcur + tsz];
                                let count = u32::from_be_bytes(trun[4..8].try_into().unwrap())
                                    as usize;
                                let data_off =
                                    i32::from_be_bytes(trun[8..12].try_into().unwrap());
                                let mut entries = Vec::with_capacity(count);
                                for i in 0..count {
                                    let e = &trun[12 + i * 12..12 + (i + 1) * 12];
                                    let dur = u32::from_be_bytes(e[0..4].try_into().unwrap());
                                    let len = u32::from_be_bytes(e[4..8].try_into().unwrap());
                                    entries.push((dur, len));
                                }
                                parsed_trun = Some((data_off, entries));
                            }
                            tcur += tsz;
                        }
                    }
                    mcur += msz;
                }
            } else if ty == b"mdat" {
                let moof_off = last_moof_offset.take().expect("mdat after moof");
                let (data_off, entries) = parsed_trun.take().expect("trun before mdat");
                let payload_start = (moof_off as isize + data_off as isize) as usize;
                assert_eq!(payload_start, cursor + 8, "data_offset must point to mdat payload");
                let (exp_durs, exp_samples) = &expected_frags[frag_idx];
                assert_eq!(entries.len(), exp_samples.len());
                let mut pcur = payload_start;
                for (si, ((dur, len), exp_bytes)) in
                    entries.iter().zip(exp_samples.iter()).enumerate()
                {
                    assert_eq!(*dur, exp_durs[si]);
                    assert_eq!(*len as usize, exp_bytes.len());
                    assert_eq!(&stream[pcur..pcur + exp_bytes.len()], exp_bytes.as_slice());
                    pcur += exp_bytes.len();
                }
                assert_eq!(pcur, cursor + sz);
                frag_idx += 1;
            }
            cursor += sz;
        }
        assert_eq!(frag_idx, 2);

        // Append truncated third fragment header -> PARTIAL_RECOVERABLE
        let mut partial = stream.clone();
        partial.extend_from_slice(&[0, 0, 0, 64, b'm', b'o', b'o', b'f', 1, 2]);
        let rep = verify_mp4_bytes(&partial);
        assert_eq!(rep.class, RecordingClass::PartialRecoverable);
        assert!(rep.hit_parse_error);
        assert_eq!(rep.complete_fragments, 2);

        // Strip ftyp -> CORRUPT on truncated recording
        let ftyp_size =
            u32::from_be_bytes([partial[0], partial[1], partial[2], partial[3]]) as usize;
        assert_eq!(verify_mp4_bytes(&partial[ftyp_size..]).class, RecordingClass::Corrupt);

        // Slice real muxer output exactly at the end of a third `moof` box (no `mdat`, clean box EOF).
        mux.push_annexb_sample(&[0, 0, 0, 1, 0x65, 0x77], 1500, true);
        let frag3 = mux.flush_fragment().expect("frag3");
        let moof3_len = u32::from_be_bytes([frag3[0], frag3[1], frag3[2], frag3[3]]) as usize;
        let mut moof_eof = stream.clone();
        moof_eof.extend_from_slice(&frag3[..moof3_len]);
        let moof_rep = verify_mp4_bytes(&moof_eof);
        assert!(!moof_rep.hit_parse_error);
        assert!(moof_rep.pending_moof);
        assert_eq!(moof_rep.class, RecordingClass::PartialRecoverable);
    }

    #[test]
    fn hevc_hvcc_populates_profile_tier_level_chroma_and_reserved_bits() {
        // Minimal valid HEVC Main10 (profile_idc=2, tier=1, level=123, 4:2:0, 10-bit) SPS NALU
        let mut bits = Vec::<u8>::new();
        let push_bits = |b: &mut Vec<u8>, val: u32, n: usize| {
            for i in (0..n).rev() {
                b.push(((val >> i) & 1) as u8);
            }
        };
        let push_ue = |b: &mut Vec<u8>, val: u32| {
            let code = val + 1;
            let len = 32 - code.leading_zeros() as usize;
            for _ in 0..(len - 1) {
                b.push(0);
            }
            push_bits(b, code, len);
        };
        push_bits(&mut bits, 0, 4); // vps_id
        push_bits(&mut bits, 0, 3); // max_sub_layers_minus1
        push_bits(&mut bits, 1, 1); // temporal_id_nesting
        push_bits(&mut bits, 0, 2); // profile_space
        push_bits(&mut bits, 1, 1); // tier_flag = High
        push_bits(&mut bits, 2, 5); // profile_idc = Main 10
        push_bits(&mut bits, 0x2000_0000, 32); // compat_flags
        push_bits(&mut bits, 0xB0, 8); // constraint[0]
        for _ in 0..5 {
            push_bits(&mut bits, 0, 8);
        }
        push_bits(&mut bits, 123, 8); // level_idc = 4.1
        push_ue(&mut bits, 0); // sps_id
        push_ue(&mut bits, 1); // chroma_format_idc = 4:2:0
        push_ue(&mut bits, 1920); // width
        push_ue(&mut bits, 1080); // height
        push_bits(&mut bits, 0, 1); // conformance_window_flag
        push_ue(&mut bits, 2); // bit_depth_luma_minus8 = 2 (10-bit)
        push_ue(&mut bits, 2); // bit_depth_chroma_minus8 = 2 (10-bit)

        let mut sps = vec![0x42, 0x01]; // HEVC SPS NAL header (type 33)
        for chunk in bits.chunks(8) {
            let mut byte = 0u8;
            for (i, &bit) in chunk.iter().enumerate() {
                byte |= bit << (7 - i);
            }
            sps.push(byte);
        }
        let vps = [0x40, 0x01, 0x0C];
        let pps = [0x44, 0x01, 0xC1];
        let mux = Fmp4Muxer::new(MuxVideoCodec::Hevc, 1920, 1080, 90_000);
        let init = mux.init_segment(&sps, &pps, Some(&vps));
        let pos = init.windows(4).position(|w| w == b"hvcC").expect("hvcC box");
        let hvcc = &init[pos + 4..];
        assert_eq!(hvcc[0], 1); // configurationVersion
        assert_eq!(hvcc[1], (1 << 5) | 2); // tier=1, Main10=2
        assert_eq!(&hvcc[2..6], &0x2000_0000u32.to_be_bytes());
        assert_eq!(hvcc[6], 0xB0);
        assert_eq!(hvcc[12], 123); // level 4.1
        assert_eq!(hvcc[13] & 0xF0, 0xF0);
        assert_eq!(hvcc[15] & 0xFC, 0xFC);
        assert_eq!(hvcc[16], 0xFC | 1);
        assert_eq!(hvcc[17], 0xF8 | 2);
        assert_eq!(hvcc[18], 0xF8 | 2);
        assert_eq!(hvcc[21] & 0x03, 0x03);
        assert_eq!(hvcc[22], 3); // VPS, SPS, PPS arrays
    }

    #[test]
    fn verify_mp4_reader_propagates_non_eof_io_error() {
        struct FailingHeaderReader {
            len: u64,
            fail_on_ext: bool,
            reads: usize,
        }
        impl Read for FailingHeaderReader {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                self.reads += 1;
                if self.fail_on_ext && self.reads == 1 {
                    let ext_hdr = [0, 0, 0, 1, b'm', b'd', b'a', b't'];
                    let n = buf.len().min(ext_hdr.len());
                    buf[..n].copy_from_slice(&ext_hdr[..n]);
                    return Ok(n);
                }
                Err(io::Error::new(io::ErrorKind::PermissionDenied, "disk error"))
            }
        }
        impl Seek for FailingHeaderReader {
            fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
                match pos {
                    SeekFrom::End(0) => Ok(self.len),
                    SeekFrom::Start(p) => Ok(p),
                    _ => Ok(0),
                }
            }
        }

        let mut r1 = FailingHeaderReader { len: 32, fail_on_ext: false, reads: 0 };
        let err1 = verify_mp4_reader(&mut r1).expect_err("must propagate non-EOF hdr error");
        assert_eq!(err1.kind(), io::ErrorKind::PermissionDenied);

        let mut r2 = FailingHeaderReader { len: 32, fail_on_ext: true, reads: 0 };
        let err2 = verify_mp4_reader(&mut r2).expect_err("must propagate non-EOF ext hdr error");
        assert_eq!(err2.kind(), io::ErrorKind::PermissionDenied);
    }
}
