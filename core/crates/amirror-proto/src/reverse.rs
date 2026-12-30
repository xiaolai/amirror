//! SCID-scoped `localabstract:scrcpy_am_<scid>` reverse tunnel ownership checks.

pub const REV_KEEP_NON_SCRCPY: u64 = 0;
pub const REV_KEEP_EXTERNAL_SCRCPY: u64 = 1;
pub const REV_KEEP_MALFORMED: u64 = 2;
pub const REV_KEEP_OTHER_DEVICE: u64 = 3;
pub const REV_KEEP_LIVE_OWN: u64 = 4;
pub const REV_DELETE_STALE_OWN: u64 = 5;

pub fn reverse_cleanup_decision(
    is_scrcpy_localabstract: u64,
    has_am_prefix: u64,
    is_valid_scid_suffix: u64,
    same_device_scope: u64,
    in_live_scids: u64,
) -> u64 {
    if is_scrcpy_localabstract != 1 {
        return REV_KEEP_NON_SCRCPY;
    }
    if has_am_prefix != 1 {
        return REV_KEEP_EXTERNAL_SCRCPY;
    }
    if is_valid_scid_suffix != 1 {
        return REV_KEEP_MALFORMED;
    }
    if same_device_scope != 1 {
        return REV_KEEP_OTHER_DEVICE;
    }
    if in_live_scids != 0 {
        return REV_KEEP_LIVE_OWN;
    }
    REV_DELETE_STALE_OWN
}

/// Parses `adb -s <serial> reverse --list` output and returns only the stale
/// `localabstract:scrcpy_am_<hex>` remote specs owned by `aMirror`.
/// AOSP `adbd` emits `UsbFfs` in column 1 for USB transports already scoped by `-s`.
pub fn stale_am_reverses(listing: &str, target_scope: &str, live_scids: &[String]) -> Vec<String> {
    let mut to_remove = Vec::new();
    for line in listing.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.len() < 3 {
            continue;
        }
        let scope = fields[0];
        let remote = fields[1];
        let same_scope = u64::from(
            target_scope.is_empty()
                || scope == target_scope
                || scope.eq_ignore_ascii_case("UsbFfs")
                || scope == "(reverse)"
                || scope == "host",
        );
        let Some(tag) = remote.strip_prefix("localabstract:scrcpy_") else {
            let _ = reverse_cleanup_decision(0, 0, 0, same_scope, 0);
            continue;
        };
        let (has_am, valid_suffix, in_live) = if let Some(suffix) = tag.strip_prefix("am_") {
            let valid = !suffix.is_empty() && suffix.bytes().all(|b| b.is_ascii_hexdigit());
            let live = live_scids.iter().any(|s| s == tag || s == suffix);
            (1, u64::from(valid), u64::from(live))
        } else {
            (0, 0, 0)
        };
        if reverse_cleanup_decision(1, has_am, valid_suffix, same_scope, in_live)
            == REV_DELETE_STALE_OWN
        {
            to_remove.push(remote.to_string());
        }
    }
    to_remove
}
