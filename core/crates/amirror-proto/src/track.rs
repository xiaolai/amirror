//! `adb track-devices -l` 4-hex length-prefixed framing and `adb_server_epoch` FSM.

pub const MAX_TRACK_PAYLOAD: u64 = 65_535;
pub const MAX_EPOCH: u64 = 4_294_967_295;

pub const TRACK_INCOMPLETE: u64 = 0;
pub const TRACK_VALID_FRAME: u64 = 1;
pub const TRACK_INVALID_HEX: u64 = 2;
pub const TRACK_RESTART_EOF: u64 = 3;

pub fn track_frame_status(
    buf_len: u64,
    header_valid: u64,
    payload_len: u64,
    eof_or_restart: u64,
) -> u64 {
    if eof_or_restart != 0 {
        TRACK_RESTART_EOF
    } else if buf_len < 4 {
        TRACK_INCOMPLETE
    } else if header_valid != 1 || payload_len > 65535 {
        TRACK_INVALID_HEX
    } else if buf_len - 4 < payload_len {
        TRACK_INCOMPLETE
    } else {
        TRACK_VALID_FRAME
    }
}

pub fn track_next_epoch(
    status: u64,
    prev_device_count: u64,
    frame_device_count: u64,
    epoch: u64,
) -> u64 {
    if status == TRACK_INCOMPLETE {
        epoch
    } else if status == TRACK_VALID_FRAME {
        if prev_device_count > 0 && frame_device_count == 0 {
            if epoch < MAX_EPOCH {
                epoch + 1
            } else {
                epoch
            }
        } else {
            epoch
        }
    } else if epoch < MAX_EPOCH {
        epoch + 1
    } else {
        epoch
    }
}

pub fn track_next_suppress(
    status: u64,
    prev_device_count: u64,
    frame_device_count: u64,
    prev_suppress: u64,
) -> u64 {
    if status == TRACK_INCOMPLETE {
        u64::from(prev_suppress > 0)
    } else if status == TRACK_VALID_FRAME {
        if (prev_device_count > 0) & (frame_device_count == 0) {
            1
        } else if prev_suppress > 0 {
            u64::from(frame_device_count == 0)
        } else {
            0
        }
    } else {
        1
    }
}

#[allow(clippy::if_same_then_else)]
pub fn track_allow_auto_mirror(
    status: u64,
    prev_device_count: u64,
    frame_device_count: u64,
    prev_suppress: u64,
) -> u64 {
    if status != TRACK_VALID_FRAME {
        0
    } else if prev_suppress != 0 {
        0
    } else {
        u64::from(frame_device_count > prev_device_count)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TrackFrameEvent {
    Incomplete,
    Snapshot {
        payload: String,
        device_count: u64,
        epoch: u64,
        suppress_auto_mirror: bool,
        allow_auto_mirror: bool,
    },
    InvalidHex {
        epoch: u64,
        suppress_auto_mirror: bool,
    },
    RestartEof {
        epoch: u64,
        suppress_auto_mirror: bool,
    },
}

/// Stateful byte-stream wrapper over the proved `track_*` pure functions.
#[derive(Clone, Debug)]
pub struct TrackFrameParser {
    buf: Vec<u8>,
    epoch: u64,
    prev_device_count: u64,
    suppress_auto_mirror: u64,
}

impl Default for TrackFrameParser {
    fn default() -> Self {
        Self::new()
    }
}

impl TrackFrameParser {
    pub fn new() -> Self {
        Self::from_state(0, 0, false)
    }

    pub fn from_state(epoch: u64, prev_device_count: u64, suppress_auto_mirror: bool) -> Self {
        Self {
            buf: Vec::new(),
            epoch,
            prev_device_count,
            suppress_auto_mirror: u64::from(suppress_auto_mirror),
        }
    }

    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    pub fn prev_device_count(&self) -> u64 {
        self.prev_device_count
    }

    pub fn suppress_auto_mirror(&self) -> bool {
        self.suppress_auto_mirror != 0
    }

    /// Feeds raw bytes from `adb track-devices -l` and yields all parsed events.
    pub fn feed(&mut self, chunk: &[u8]) -> Vec<TrackFrameEvent> {
        self.buf.extend_from_slice(chunk);
        let mut events = Vec::new();
        loop {
            let (header_valid, payload_len) = if self.buf.len() >= 4 {
                match parse_hex4(&self.buf[..4]) {
                    Some(n) => (1, n),
                    None => (0, 0),
                }
            } else {
                (1, 0)
            };
            let status = track_frame_status(self.buf.len() as u64, header_valid, payload_len, 0);
            match status {
                TRACK_INCOMPLETE => break,
                TRACK_INVALID_HEX => {
                    self.buf.clear();
                    self.epoch = track_next_epoch(TRACK_INVALID_HEX, self.prev_device_count, 0, self.epoch);
                    self.suppress_auto_mirror = track_next_suppress(
                        TRACK_INVALID_HEX,
                        self.prev_device_count,
                        0,
                        self.suppress_auto_mirror,
                    );
                    self.prev_device_count = 0;
                    events.push(TrackFrameEvent::InvalidHex {
                        epoch: self.epoch,
                        suppress_auto_mirror: self.suppress_auto_mirror != 0,
                    });
                    break;
                }
                TRACK_VALID_FRAME => {
                    let total = 4 + payload_len as usize;
                    let payload = String::from_utf8_lossy(&self.buf[4..total]).into_owned();
                    self.buf.drain(..total);
                    let dev_count = count_online_or_listed_devices(&payload);
                    let allow = track_allow_auto_mirror(
                        TRACK_VALID_FRAME,
                        self.prev_device_count,
                        dev_count,
                        self.suppress_auto_mirror,
                    ) != 0;
                    self.epoch = track_next_epoch(
                        TRACK_VALID_FRAME,
                        self.prev_device_count,
                        dev_count,
                        self.epoch,
                    );
                    self.suppress_auto_mirror = track_next_suppress(
                        TRACK_VALID_FRAME,
                        self.prev_device_count,
                        dev_count,
                        self.suppress_auto_mirror,
                    );
                    self.prev_device_count = dev_count;
                    events.push(TrackFrameEvent::Snapshot {
                        payload,
                        device_count: dev_count,
                        epoch: self.epoch,
                        suppress_auto_mirror: self.suppress_auto_mirror != 0,
                        allow_auto_mirror: allow,
                    });
                }
                _ => break,
            }
        }
        events
    }

    /// Signals stream EOF or `adbd` restart; bumps epoch and enables suppression.
    pub fn on_eof_or_restart(&mut self) -> TrackFrameEvent {
        self.buf.clear();
        let status = track_frame_status(0, 0, 0, 1);
        self.epoch = track_next_epoch(status, self.prev_device_count, 0, self.epoch);
        self.suppress_auto_mirror =
            track_next_suppress(status, self.prev_device_count, 0, self.suppress_auto_mirror);
        self.prev_device_count = 0;
        TrackFrameEvent::RestartEof {
            epoch: self.epoch,
            suppress_auto_mirror: self.suppress_auto_mirror != 0,
        }
    }
}

fn parse_hex4(bytes: &[u8]) -> Option<u64> {
    if bytes.len() != 4 {
        return None;
    }
    let mut val = 0_u64;
    for &b in bytes {
        let digit = match b {
            b'0'..=b'9' => (b - b'0') as u64,
            b'a'..=b'f' => (b - b'a' + 10) as u64,
            b'A'..=b'F' => (b - b'A' + 10) as u64,
            _ => return None,
        };
        val = (val << 4) | digit;
    }
    Some(val)
}

fn count_online_or_listed_devices(payload: &str) -> u64 {
    payload
        .lines()
        .filter(|line| {
            let mut fields = line.split_whitespace();
            let Some(_serial) = fields.next() else {
                return false;
            };
            matches!(
                fields.next(),
                Some(
                    "device"
                        | "offline"
                        | "unauthorized"
                        | "recovery"
                        | "sideload"
                        | "bootloader"
                        | "authorizing"
                        | "connecting"
                        | "rescue"
                )
            )
        })
        .count() as u64
}
