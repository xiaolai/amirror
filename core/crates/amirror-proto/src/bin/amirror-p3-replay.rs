//! Stdin replay driver invoking the real Phase 3 `amirror_proto::phase3` production functions.

use amirror_proto::phase3::{
    cast_control_allowed, cast_frame_classify, cast_trust_check, clip_api37_device_id,
    clip_arbitrate_incoming, clip_privacy_allow_read, clip_provider_trust_check,
    file_commit_allowed, file_name_valid, file_path_contained, handoff_active_sessions,
    handoff_keep_helper_live, handoff_next_owner, handoff_reset_mods, notify_reply_allowed,
    notify_should_poll,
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
        let a: Vec<u64> = fields.map(|s| s.parse().expect("valid u64 arg")).collect();
        let res = match tag {
            1 => handoff_next_owner(a[0], a[1], a[2], a[3]),
            2 => handoff_active_sessions(a[0]),
            3 => handoff_keep_helper_live(a[0], a[1]),
            4 => handoff_reset_mods(a[0], a[1]),
            5 => cast_trust_check(a[0], a[1], a[2], a[3]),
            6 => cast_frame_classify(a[0], a[1]),
            7 => cast_control_allowed(a[0], a[1], a[2], a[3], a[4]),
            8 => clip_privacy_allow_read(a[0], a[1], a[2], a[3], a[4], a[5]),
            9 => clip_arbitrate_incoming(a[0], a[1], a[2], a[3]),
            10 => clip_api37_device_id(a[0], a[1]),
            11 => clip_provider_trust_check(a[0], a[1], a[2], a[3], a[4]),
            12 => file_name_valid(a[0], a[1], a[2], a[3], a[4]),
            13 => file_path_contained(a[0], a[1], a[2], a[3]),
            14 => file_commit_allowed(a[0], a[1], a[2]),
            15 => notify_should_poll(a[0], a[1], a[2], a[3]),
            16 => notify_reply_allowed(a[0], a[1], a[2], a[3]),
            other => panic!("unknown tag: {other}"),
        };
        writeln!(out, "{res}").expect("write stdout");
    }
}
