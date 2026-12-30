//! Pure deterministic Phase 1 protocol and geometry contracts (`amirror-proto`).
//!
//! Zero OS I/O and zero external dependencies. Every function in `track`, `dedup`,
//! `route`, `reverse`, and `geometry` corresponds 1:1 to the formally proved
//! Rattle/AnTT specification in `verification/phase1/rattle/amirror_p1/src/main.rt`.

pub mod dedup;
pub mod geometry;
pub mod reverse;
pub mod route;
pub mod track;

pub use dedup::{
    dedup_select_transport, DEDUP_KEEP_BOTH, DEDUP_SELECT_A, DEDUP_SELECT_B, DEDUP_SELECT_NONE,
};
pub use geometry::{
    fold_parity_width, zoom_clamp_axis_origin, zoom_clamp_content_height,
    zoom_effective_short_floor, zoom_next_step, zoom_step_accepted, ZOOM_STEPS_PM,
};
pub use reverse::{
    reverse_cleanup_decision, stale_am_reverses, REV_DELETE_STALE_OWN, REV_KEEP_EXTERNAL_SCRCPY,
    REV_KEEP_LIVE_OWN, REV_KEEP_MALFORMED, REV_KEEP_NON_SCRCPY, REV_KEEP_OTHER_DEVICE,
};
pub use route::{
    classify_iface, classify_ipv4, route_select_pair, select_wlan_route_ip, IFACE_AP_HOTSPOT,
    IFACE_LOOPBACK, IFACE_OTHER, IFACE_RMNET_CELL, IFACE_TUN_VPN, IFACE_WLAN, IP_CGNAT,
    IP_INVALID, IP_LINK_LOCAL, IP_LOOPBACK, IP_MULTICAST_OR_BROADCAST, IP_PUBLIC,
    IP_RFC1918_PRIVATE, ROUTE_REJECT_BOTH, ROUTE_SELECT_A, ROUTE_SELECT_B,
};
pub use track::{
    track_allow_auto_mirror, track_frame_status, track_next_epoch, track_next_suppress,
    TrackFrameEvent, TrackFrameParser, MAX_TRACK_PAYLOAD, TRACK_INCOMPLETE, TRACK_INVALID_HEX,
    TRACK_RESTART_EOF, TRACK_VALID_FRAME,
};
