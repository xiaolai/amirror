//! `wlan*` RFC1918 route selection rejecting VPN `tun*`, cellular, hotspot, and loopback.

pub const IFACE_OTHER: u64 = 0;
pub const IFACE_WLAN: u64 = 1;
pub const IFACE_TUN_VPN: u64 = 2;
pub const IFACE_RMNET_CELL: u64 = 3;
pub const IFACE_AP_HOTSPOT: u64 = 4;
pub const IFACE_LOOPBACK: u64 = 5;

pub const IP_INVALID: u64 = 0;
pub const IP_RFC1918_PRIVATE: u64 = 1;
pub const IP_LOOPBACK: u64 = 2;
pub const IP_LINK_LOCAL: u64 = 3;
pub const IP_CGNAT: u64 = 4;
pub const IP_PUBLIC: u64 = 5;
pub const IP_MULTICAST_OR_BROADCAST: u64 = 6;

pub const ROUTE_REJECT_BOTH: u64 = 0;
pub const ROUTE_SELECT_A: u64 = 1;
pub const ROUTE_SELECT_B: u64 = 2;

pub fn route_select_pair(iface_a: u64, ip_a: u64, iface_b: u64, ip_b: u64) -> u64 {
    if iface_a == 1 && ip_a == 1 {
        ROUTE_SELECT_A
    } else if iface_b == 1 && ip_b == 1 {
        ROUTE_SELECT_B
    } else {
        ROUTE_REJECT_BOTH
    }
}

pub fn classify_iface(name: &str) -> u64 {
    let lower = name.trim().to_ascii_lowercase();
    if lower == "lo" || lower.starts_with("lo:") {
        IFACE_LOOPBACK
    } else if lower.starts_with("wlan") {
        IFACE_WLAN
    } else if lower.starts_with("tun")
        || lower.starts_with("tap")
        || lower.starts_with("ppp")
        || lower.starts_with("wg")
        || lower.starts_with("vpn")
    {
        IFACE_TUN_VPN
    } else if lower.starts_with("rmnet")
        || lower.starts_with("ccmni")
        || lower.starts_with("wwan")
        || lower.starts_with("pdp")
    {
        IFACE_RMNET_CELL
    } else if lower.starts_with("ap")
        || lower.starts_with("swlan")
        || lower.starts_with("softap")
    {
        IFACE_AP_HOTSPOT
    } else {
        IFACE_OTHER
    }
}

pub fn classify_ipv4(ip: &str) -> u64 {
    let trimmed = ip.split('/').next().unwrap_or("").trim();
    let mut parts = trimmed.split('.');
    let (Some(a), Some(b), Some(c), Some(d), None) = (
        parts.next().and_then(|s| s.parse::<u8>().ok()),
        parts.next().and_then(|s| s.parse::<u8>().ok()),
        parts.next().and_then(|s| s.parse::<u8>().ok()),
        parts.next().and_then(|s| s.parse::<u8>().ok()),
        parts.next(),
    ) else {
        return IP_INVALID;
    };
    if a == 0 {
        return IP_INVALID;
    }
    if a == 127 {
        return IP_LOOPBACK;
    }
    if a == 169 && b == 254 {
        return IP_LINK_LOCAL;
    }
    if a == 100 && (64..=127).contains(&b) {
        return IP_CGNAT;
    }
    if a >= 224 || (a == 255 && b == 255 && c == 255 && d == 255) {
        return IP_MULTICAST_OR_BROADCAST;
    }
    if a == 10 || (a == 172 && (16..=31).contains(&b)) || (a == 192 && b == 168) {
        return IP_RFC1918_PRIVATE;
    }
    let _ = c;
    let _ = d;
    IP_PUBLIC
}

/// Scans `ip route` / `ip route show` / `ip route get` output and selects the
/// strictly valid `wlan*` RFC1918 LAN `src` address, ignoring VPN/cellular/loopback
/// entries even when they appear first.
pub fn select_wlan_route_ip(output: &str) -> Option<String> {
    let mut best: Option<(u64, u64, String)> = None;
    for line in output.lines() {
        let tokens: Vec<&str> = line.split_whitespace().collect();
        let dev = tokens
            .windows(2)
            .find(|w| w[0] == "dev")
            .map(|w| w[1])
            .unwrap_or("");
        let src = tokens
            .windows(2)
            .find(|w| w[0] == "src")
            .map(|w| w[1])
            .unwrap_or("");
        if dev.is_empty() || src.is_empty() {
            continue;
        }
        let iface_cls = classify_iface(dev);
        let ip_cls = classify_ipv4(src);
        let ip_clean = src.split('/').next().unwrap_or(src);
        match &best {
            None => {
                if route_select_pair(iface_cls, ip_cls, IFACE_OTHER, IP_INVALID) == ROUTE_SELECT_A {
                    best = Some((iface_cls, ip_cls, ip_clean.to_string()));
                }
            }
            Some((b_iface, b_ip, _)) => {
                if route_select_pair(*b_iface, *b_ip, iface_cls, ip_cls) == ROUTE_SELECT_B {
                    best = Some((iface_cls, ip_cls, ip_clean.to_string()));
                }
            }
        }
    }
    best.map(|(_, _, ip)| ip)
}
