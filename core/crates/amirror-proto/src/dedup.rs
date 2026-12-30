//! `ro.serialno` USB+Wi-Fi transport deduplication.

pub const DEDUP_KEEP_BOTH: u64 = 0;
pub const DEDUP_SELECT_A: u64 = 1;
pub const DEDUP_SELECT_B: u64 = 2;
pub const DEDUP_SELECT_NONE: u64 = 3;

#[allow(clippy::too_many_arguments)]
pub fn dedup_select_transport(
    same_serial: u64,
    a_online: u64,
    a_is_usb: u64,
    a_active_mirror: u64,
    a_pinned: u64,
    b_online: u64,
    b_is_usb: u64,
    b_active_mirror: u64,
    b_pinned: u64,
) -> u64 {
    if same_serial != 1 {
        return DEDUP_KEEP_BOTH;
    }
    if a_online != 1 && b_online != 1 {
        return DEDUP_SELECT_NONE;
    }
    if a_online != 1 {
        return DEDUP_SELECT_B;
    }
    if b_online != 1 {
        return DEDUP_SELECT_A;
    }
    if a_active_mirror != b_active_mirror {
        if a_active_mirror == 1 {
            return DEDUP_SELECT_A;
        }
        return DEDUP_SELECT_B;
    }
    if a_pinned != b_pinned {
        if a_pinned == 1 {
            return DEDUP_SELECT_A;
        }
        return DEDUP_SELECT_B;
    }
    if a_is_usb != b_is_usb {
        if a_is_usb == 1 {
            return DEDUP_SELECT_A;
        }
        return DEDUP_SELECT_B;
    }
    DEDUP_SELECT_A
}
