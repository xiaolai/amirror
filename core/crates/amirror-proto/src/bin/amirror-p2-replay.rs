//! Stdin replay driver invoking the real Phase 2 `amirror_proto` production functions.

use amirror_proto::{
    first_frame_watchdog, kb_key_emit, kb_next_cached_uhid, kb_next_cmd_held, kb_next_held_keys,
    kb_next_mode, kb_release_all, kb_schedule_uhid_reconnect, mp4_box_consumed,
    mp4_box_header_len, mp4_box_parse_status, mp4_classify_recording, reconnect_backoff_secs,
    reconnect_decision, reconnect_next_attempts, scrcpy_device_msg_action,
    scrcpy_device_msg_consumed, scrcpy_device_msg_status, scrcpy_v5_video_hdr_classify,
    vui_color_tag,
};
use std::io::{self, BufRead, Write};

fn main() {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    for line in stdin.lock().lines() {
        let Ok(line) = line else {
            break;
        };
        let mut fields = line.split_whitespace();
        let Some(tag_str) = fields.next() else {
            continue;
        };
        let tag: u64 = tag_str.parse().expect("valid tag");
        let args: Vec<u64> = fields.map(|s| s.parse().expect("valid u64 arg")).collect();
        let result = match tag {
            1 => scrcpy_device_msg_status(args[0], args[1], args[2]),
            2 => scrcpy_device_msg_consumed(args[0], args[1], args[2]),
            3 => scrcpy_device_msg_action(args[0]),
            4 => kb_next_mode(args[0], args[1], args[2]),
            5 => kb_next_cached_uhid(args[0], args[1]),
            6 => kb_next_cmd_held(args[0], args[1]),
            7 => kb_next_held_keys(args[0], args[1], args[2]),
            8 => kb_release_all(args[0]),
            9 => kb_schedule_uhid_reconnect(args[0], args[1], args[2]),
            10 => kb_key_emit(args[0], args[1]),
            11 => reconnect_backoff_secs(args[0]),
            12 => reconnect_next_attempts(args[0], args[1]),
            13 => reconnect_decision(args[0], args[1]),
            14 => vui_color_tag(args[0], args[1], args[2]),
            15 => scrcpy_v5_video_hdr_classify(args[0], args[1], args[2]),
            16 => first_frame_watchdog(args[0], args[1], args[2]),
            17 => mp4_box_parse_status(args[0], args[1], args[2]),
            18 => mp4_box_consumed(args[0], args[1], args[2]),
            19 => mp4_box_header_len(args[0], args[1], args[2]),
            20 => mp4_classify_recording(args[0], args[1], args[2], args[3], args[4], args[5], args[6]),
            other => panic!("unknown tag: {other}"),
        };
        writeln!(out, "{result}").expect("write stdout");
    }
}
