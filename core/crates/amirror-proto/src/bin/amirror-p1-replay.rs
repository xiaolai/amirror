//! Stdin replay driver invoking the real `amirror_proto` production functions.

use amirror_proto::{
    dedup_select_transport, fold_parity_width, reverse_cleanup_decision, route_select_pair,
    track_allow_auto_mirror, track_frame_status, track_next_epoch, track_next_suppress,
    zoom_clamp_axis_origin, zoom_clamp_content_height, zoom_effective_short_floor, zoom_next_step,
    zoom_step_accepted,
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
            1 => track_frame_status(args[0], args[1], args[2], args[3]),
            2 => track_next_epoch(args[0], args[1], args[2], args[3]),
            3 => track_next_suppress(args[0], args[1], args[2], args[3]),
            4 => track_allow_auto_mirror(args[0], args[1], args[2], args[3]),
            5 => dedup_select_transport(
                args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7], args[8],
            ),
            6 => route_select_pair(args[0], args[1], args[2], args[3]),
            7 => reverse_cleanup_decision(args[0], args[1], args[2], args[3], args[4]),
            8 => zoom_next_step(args[0], args[1]),
            9 => zoom_step_accepted(args[0], args[1], args[2], args[3], args[4]),
            10 => zoom_effective_short_floor(args[0], args[1]),
            11 => zoom_clamp_axis_origin(args[0], args[1], args[2], args[3]),
            12 => fold_parity_width(
                args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7], args[8],
            ),
            13 => zoom_clamp_content_height(args[0], args[1], args[2]),
            other => panic!("unknown tag: {other}"),
        };
        writeln!(out, "{result}").expect("write stdout");
    }
}
