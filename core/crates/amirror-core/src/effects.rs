//! Structured side-effect envelopes emitted by per-handle coordinators strictly outside mutexes.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::sync::Arc;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToastSeverity {
    Info,
    Success,
    Warning,
    Error,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum AppEffect {
    WriteHostClipboard {
        serial: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        text: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        png_b64: Option<String>,
    },
    ShowOsNotification {
        id: String,
        #[serde(default)]
        serial: String,
        app_id: String,
        app_name: String,
        body_i18n_key: String,
        token: String,
        can_reply: bool,
        audible: bool,
    },
    DismissOsNotification {
        id: String,
    },
    ShowToast {
        i18n_key: String,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        params: BTreeMap<String, String>,
        severity: ToastSeverity,
    },
}

impl AppEffect {
    pub fn toast(i18n_key: impl Into<String>, severity: ToastSeverity) -> Self {
        Self::ShowToast {
            i18n_key: i18n_key.into(),
            params: BTreeMap::new(),
            severity,
        }
    }

    pub fn toast_with(
        i18n_key: impl Into<String>,
        severity: ToastSeverity,
        params: impl IntoIterator<Item = (impl Into<String>, impl Into<String>)>,
    ) -> Self {
        Self::ShowToast {
            i18n_key: i18n_key.into(),
            params: params.into_iter().map(|(k, v)| (k.into(), v.into())).collect(),
            severity,
        }
    }
}

#[derive(Clone)]
pub struct CoordinatorWakeupHooks {
    pub mark_dirty: Arc<dyn Fn(u64) -> (u64, u64) + Send + Sync>,
    pub notify_wakeup: Arc<dyn Fn(u64, u64) + Send + Sync>,
    pub push_effect: Arc<dyn Fn(AppEffect) + Send + Sync>,
}

impl CoordinatorWakeupHooks {
    pub fn emit_dirty(&self, bits: u64) -> (u64, u64) {
        let (rev, mask) = (self.mark_dirty)(bits);
        (self.notify_wakeup)(rev, mask);
        (rev, mask)
    }

    pub fn emit_effect_and_dirty(&self, effect: AppEffect, bits: u64) -> (u64, u64) {
        (self.push_effect)(effect);
        let (rev, mask) = (self.mark_dirty)(bits);
        (self.notify_wakeup)(rev, mask);
        (rev, mask)
    }

    pub fn emit_effects_and_dirty(&self, effects: Vec<AppEffect>, bits: u64) -> (u64, u64) {
        for eff in effects {
            (self.push_effect)(eff);
        }
        let (rev, mask) = (self.mark_dirty)(bits);
        (self.notify_wakeup)(rev, mask);
        (rev, mask)
    }
}
