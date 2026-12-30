//! Android 12+ `BridgeProvider` v2 notification bridge (`15s` lease, `120s` reply TTL,
//! future-timestamp rejection, mirror-open suppression, exact instance-qualified URIs,
//! and privacy-safe generic body).

pub mod bridge;

pub use bridge::{
    build_catalog_read_args, build_pause_read_args, build_poll_read_args,
    build_recipient_read_args, build_reply_write_args, build_result_read_args,
    is_valid_package_name, is_valid_uuid, notify_catalog_via_adb, notify_pause_via_adb,
    notify_poll_via_adb, notify_provider_trust, notify_recipient_via_adb, notify_reply_via_adb,
    BridgeApp, BridgeCatalog, BridgePollEvent, BridgePollResponse, BridgeRecipient,
};

use amirror_proto::phase3::{
    notify_reply_allowed, notify_should_poll, NOTIFY_LEASE_SECS, NOTIFY_MAX_REPLY_BYTES,
    NOTIFY_REPLY_TTL_SECS,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

pub const BRIDGE_AUTHORITY: &str = "local.adbmirror.notifications";
pub const BRIDGE_PACKAGE: &str = "local.adbmirror.notifications";
pub const BRIDGE_PROVIDER: &str = ".BridgeProvider";
pub const BRIDGE_ENDPOINT_V2: &str = "content://local.adbmirror.notifications/v2";
pub const MINIMUM_ANDROID_API: u32 = 31;
pub const MAX_SOURCE_APPS: usize = 128;
pub const MAX_SOURCE_BYTES: usize = 24_000;
pub const PRIVACY_SAFE_BODY: &str = "Open the device to view it.";
pub const LEASE_DURATION_SECS: u64 = NOTIFY_LEASE_SECS;
pub const REPLY_TTL_SECS: u64 = NOTIFY_REPLY_TTL_SECS;
pub const MAX_REPLY_BYTES: usize = NOTIFY_MAX_REPLY_BYTES as usize;

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct NotificationPolicy {
    pub enabled: bool,
    pub replies_enabled: bool,
    pub instance_id: Option<String>,
    pub allowed_apps: BTreeSet<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct NotificationLease {
    pub granted_at_secs: u64,
}

impl NotificationLease {
    /// Returns `None` if `granted_at_secs` is in the future (fails closed instead of saturating to 0).
    pub fn age_secs(&self, now_secs: u64) -> Option<u64> {
        now_secs.checked_sub(self.granted_at_secs)
    }

    pub fn is_valid(&self, now_secs: u64) -> bool {
        self.age_secs(now_secs)
            .is_some_and(|age| age < LEASE_DURATION_SECS)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct NotificationAlert {
    pub alert_id: String,
    pub package: String,
    pub app_name: String,
    pub body: String,
    pub has_reply_action: bool,
    pub created_at_secs: u64,
}

impl NotificationAlert {
    /// Always emits the privacy-preserving body (`"Open the device to view it."`).
    pub fn privacy_safe(
        alert_id: String,
        package: String,
        app_name: String,
        has_reply_action: bool,
        created_at_secs: u64,
    ) -> Self {
        Self {
            alert_id,
            package,
            app_name,
            body: PRIVACY_SAFE_BODY.to_string(),
            has_reply_action,
            created_at_secs,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReplyRecipient {
    pub app: String,
    pub title: String,
    pub token_issued_at_secs: u64,
}

pub(crate) fn has_forbidden_format_char(c: char) -> bool {
    c.is_control()
        || matches!(
            c,
            '\u{00AD}'
                | '\u{061C}'
                | '\u{200B}'..='\u{200F}'
                | '\u{2028}'..='\u{202E}'
                | '\u{2060}'..='\u{2069}'
                | '\u{FEFF}'
        )
}

impl ReplyRecipient {
    pub fn has_valid_title(&self) -> bool {
        let trimmed = self.title.trim();
        if trimmed.is_empty() || self.title.chars().count() > 80 {
            return false;
        }
        self.title.chars().all(|c| !has_forbidden_format_char(c))
    }

    /// Denies future-dated tokens (`now_secs < token_issued_at_secs`), format/bidi chars, and tokens older than 120s.
    pub fn can_reply(&self, replies_enabled: bool, text: &str, now_secs: u64) -> bool {
        let Some(age) = now_secs.checked_sub(self.token_issued_at_secs) else {
            return false;
        };
        let non_blank = !text.trim().is_empty() && text.chars().all(|c| !has_forbidden_format_char(c));
        let len = if non_blank { text.len() as u64 } else { 0 };
        notify_reply_allowed(
            u64::from(replies_enabled),
            u64::from(self.has_valid_title()),
            age,
            len,
        ) == 1
    }
}

/// Polls `BridgeProvider` v2 strictly when enabled, mirror window closed, ADB connected,
/// and lease age is in `0..15s` (future timestamps rejected).
pub fn should_poll(
    policy: &NotificationPolicy,
    mirror_window_open: bool,
    adb_connected: bool,
    lease: &NotificationLease,
    now_secs: u64,
) -> bool {
    let Some(age) = lease.age_secs(now_secs) else {
        return false;
    };
    notify_should_poll(
        u64::from(policy.enabled),
        u64::from(mirror_window_open),
        u64::from(adb_connected),
        age,
    ) == 1
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn future_timestamps_and_ttl_boundaries_fail_closed() {
        let policy = NotificationPolicy {
            enabled: true,
            replies_enabled: true,
            instance_id: Some("11111111-1111-4111-8111-111111111111".into()),
            allowed_apps: BTreeSet::new(),
        };
        let lease = NotificationLease {
            granted_at_secs: 1000,
        };
        assert!(!should_poll(&policy, false, true, &lease, 999)); // future rejected
        assert!(should_poll(&policy, false, true, &lease, 1000));
        assert!(should_poll(&policy, false, true, &lease, 1014));
        assert!(!should_poll(&policy, false, true, &lease, 1015));
        assert!(!should_poll(&policy, true, true, &lease, 1001)); // mirror open

        let rec = ReplyRecipient {
            app: "com.example.chat".into(),
            title: "Alice".into(),
            token_issued_at_secs: 2000,
        };
        assert!(!rec.can_reply(true, "hi", 1999)); // future rejected
        assert!(rec.can_reply(true, "hi", 2119));
        assert!(!rec.can_reply(true, "hi", 2120));
        assert!(!rec.can_reply(true, "   ", 2001));
        assert!(!rec.can_reply(true, "hi\u{202E}spoof", 2001));
        assert!(!rec.can_reply(true, "hi\u{061C}alm", 2001));
        assert!(!rec.can_reply(true, "\u{200B}hidden", 2001));
        let bad_title = ReplyRecipient {
            app: "com.example.chat".into(),
            title: "Alice\u{2066}rtl".into(),
            token_issued_at_secs: 2000,
        };
        assert!(!bad_title.has_valid_title());
        assert!(!bad_title.can_reply(true, "hi", 2001));
    }
}
