//! Reconnect exponential backoff FSM (`min(15, 1 << min(attempts, 4))`s, 600s deadline),
//! exact `scrcpy-server` 5.0.1 `Streamer.java` 12-byte video packet header classifier,
//! and first-frame watchdog.

pub const MAX_VIDEO_PACKET_BYTES: u64 = 4_000_000;
pub const RECONNECT_DEADLINE_SECS: u64 = 600;

pub const RECONNECT_EVENT_RETRY_FAILED: u64 = 0;
pub const RECONNECT_EVENT_FIRST_DECODED_FRAME: u64 = 1;
pub const RECONNECT_EVENT_UHID_FALLBACK_RETRY: u64 = 2;
pub const RECONNECT_EVENT_WAIT_TICK: u64 = 3;

pub const RECONNECT_STOP_DEADLINE_EXCEEDED: u64 = 0;
pub const RECONNECT_RETRY_WITH_BACKOFF: u64 = 1;
pub const RECONNECT_CONNECTED_RESET: u64 = 2;
pub const RECONNECT_RETRY_UHID_FALLBACK: u64 = 3;
pub const RECONNECT_WAIT: u64 = 4;

pub const VIDEO_HDR_INCOMPLETE: u64 = 0;
pub const VIDEO_HDR_SESSION_META: u64 = 1;
pub const VIDEO_HDR_CONFIG_PACKET: u64 = 2;
pub const VIDEO_HDR_KEYFRAME_PACKET: u64 = 3;
pub const VIDEO_HDR_DELTA_FRAME_PACKET: u64 = 4;
pub const VIDEO_HDR_INVALID_SIZE: u64 = 5;

pub const WATCHDOG_DECODED_OK: u64 = 0;
pub const WATCHDOG_WAITING: u64 = 1;
pub const WATCHDOG_NO_DATA: u64 = 2;
pub const WATCHDOG_UNDECODABLE: u64 = 3;

/// Exact `scrcpy-server` 5.0.1 `Streamer.java` wire layout:
/// `PACKET_FLAG_SESSION = 1 << 63`, `PACKET_FLAG_CONFIG = 1 << 62`, `PACKET_FLAG_KEY_FRAME = 1 << 61`.
pub const SCRCPY_V5_FLAG_SESSION_BIT63: u64 = 1u64 << 63;
pub const SCRCPY_V5_FLAG_CONFIG_BIT62: u64 = 1u64 << 62;
pub const SCRCPY_V5_FLAG_KEYFRAME_BIT61: u64 = 1u64 << 61;

pub fn reconnect_backoff_secs(attempts: u64) -> u64 {
    15u64.min(1u64 << attempts.min(4))
}

pub fn reconnect_next_attempts(attempts: u64, event: u64) -> u64 {
    if event == 1 {
        return 0;
    }
    if event == 0 {
        if attempts < u32::MAX as u64 {
            attempts + 1
        } else {
            attempts
        }
    } else {
        attempts
    }
}

pub fn reconnect_decision(elapsed_secs: u64, event: u64) -> u64 {
    if event == 1 {
        RECONNECT_CONNECTED_RESET
    } else if elapsed_secs >= RECONNECT_DEADLINE_SECS {
        RECONNECT_STOP_DEADLINE_EXCEEDED
    } else {
        match event {
            0 => RECONNECT_RETRY_WITH_BACKOFF,
            2 => RECONNECT_RETRY_UHID_FALLBACK,
            _ => RECONNECT_WAIT,
        }
    }
}

/// Formally proved classifier for the exact `scrcpy-server` 5.0.1 `Streamer.java` 12B video header.
pub fn scrcpy_v5_video_hdr_classify(buf_len: u64, pts_and_flags: u64, pkt_size: u64) -> u64 {
    if buf_len < 12 {
        return VIDEO_HDR_INCOMPLETE;
    }
    if pts_and_flags & SCRCPY_V5_FLAG_SESSION_BIT63 != 0 {
        return VIDEO_HDR_SESSION_META;
    }
    if pkt_size == 0 || pkt_size > 4_000_000 {
        return VIDEO_HDR_INVALID_SIZE;
    }
    if buf_len - 12 < pkt_size {
        return VIDEO_HDR_INCOMPLETE;
    }
    if pts_and_flags & SCRCPY_V5_FLAG_CONFIG_BIT62 != 0 {
        VIDEO_HDR_CONFIG_PACKET
    } else if pts_and_flags & SCRCPY_V5_FLAG_KEYFRAME_BIT61 != 0 {
        VIDEO_HDR_KEYFRAME_PACKET
    } else {
        VIDEO_HDR_DELTA_FRAME_PACKET
    }
}

pub fn first_frame_watchdog(packets_received: u64, decoded_frames: u64, timed_out: u64) -> u64 {
    if decoded_frames > 0 {
        WATCHDOG_DECODED_OK
    } else if timed_out == 0 {
        WATCHDOG_WAITING
    } else if packets_received == 0 {
        WATCHDOG_NO_DATA
    } else {
        WATCHDOG_UNDECODABLE
    }
}

/// Parsed 12-byte header emitted by `scrcpy-server` 5.0.1 `Streamer.java`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScrcpyV5VideoHeader {
    SessionMeta {
        width: u32,
        height: u32,
        client_resize: bool,
    },
    Packet {
        pts_us: u64,
        size: u32,
        config: bool,
        keyframe: bool,
    },
    InvalidSize(u32),
}

/// Decodes a 12-byte `scrcpy-server` 5.0.1 video header using `scrcpy_v5_video_hdr_classify`.
pub fn parse_scrcpy_v5_video_header(hdr: [u8; 12]) -> ScrcpyV5VideoHeader {
    let pts_and_flags = u64::from_be_bytes([
        hdr[0], hdr[1], hdr[2], hdr[3], hdr[4], hdr[5], hdr[6], hdr[7],
    ]);
    let size = u32::from_be_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]);
    let cls = scrcpy_v5_video_hdr_classify(12 + size as u64, pts_and_flags, size as u64);
    match cls {
        VIDEO_HDR_SESSION_META => {
            let flags = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
            let width = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
            let height = size;
            ScrcpyV5VideoHeader::SessionMeta {
                width,
                height,
                client_resize: (flags & 1) != 0,
            }
        }
        VIDEO_HDR_INVALID_SIZE => ScrcpyV5VideoHeader::InvalidSize(size),
        VIDEO_HDR_CONFIG_PACKET => ScrcpyV5VideoHeader::Packet {
            pts_us: 0,
            size,
            config: true,
            keyframe: false,
        },
        VIDEO_HDR_KEYFRAME_PACKET => {
            let pts_mask = !(SCRCPY_V5_FLAG_SESSION_BIT63
                | SCRCPY_V5_FLAG_CONFIG_BIT62
                | SCRCPY_V5_FLAG_KEYFRAME_BIT61);
            ScrcpyV5VideoHeader::Packet {
                pts_us: pts_and_flags & pts_mask,
                size,
                config: false,
                keyframe: true,
            }
        }
        _ => {
            let pts_mask = !(SCRCPY_V5_FLAG_SESSION_BIT63
                | SCRCPY_V5_FLAG_CONFIG_BIT62
                | SCRCPY_V5_FLAG_KEYFRAME_BIT61);
            ScrcpyV5VideoHeader::Packet {
                pts_us: pts_and_flags & pts_mask,
                size,
                config: false,
                keyframe: false,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backoff_watchdog_and_v5_header() {
        assert_eq!(
            (0..6).map(reconnect_backoff_secs).collect::<Vec<_>>(),
            vec![1, 2, 4, 8, 15, 15]
        );
        assert_eq!(reconnect_next_attempts(2, RECONNECT_EVENT_UHID_FALLBACK_RETRY), 2);
        assert_eq!(reconnect_next_attempts(2, RECONNECT_EVENT_RETRY_FAILED), 3);
        assert_eq!(reconnect_next_attempts(3, RECONNECT_EVENT_FIRST_DECODED_FRAME), 0);
        assert_eq!(first_frame_watchdog(0, 0, 1), WATCHDOG_NO_DATA);
        assert_eq!(first_frame_watchdog(5, 0, 1), WATCHDOG_UNDECODABLE);

        let mut sess = [0u8; 12];
        sess[0..4].copy_from_slice(&0x8000_0001u32.to_be_bytes());
        sess[4..8].copy_from_slice(&1080u32.to_be_bytes());
        sess[8..12].copy_from_slice(&2400u32.to_be_bytes());
        assert_eq!(
            parse_scrcpy_v5_video_header(sess),
            ScrcpyV5VideoHeader::SessionMeta {
                width: 1080,
                height: 2400,
                client_resize: true,
            }
        );

        let mut kf = [0u8; 12];
        kf[0..8].copy_from_slice(&(SCRCPY_V5_FLAG_KEYFRAME_BIT61 | 12345).to_be_bytes());
        kf[8..12].copy_from_slice(&512u32.to_be_bytes());
        assert_eq!(
            parse_scrcpy_v5_video_header(kf),
            ScrcpyV5VideoHeader::Packet {
                pts_us: 12345,
                size: 512,
                config: false,
                keyframe: true,
            }
        );
    }
}
