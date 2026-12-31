//! Minimal gettext-PO runtime lookup over Spina-generated catalogs.

use std::collections::HashMap;
use std::sync::OnceLock;

const EN_PO: &str = include_str!("../../generated/po/en.po");
const ZH_HANS_PO: &str = include_str!("../../generated/po/zh-Hans.po");

fn parse_po_catalog(content: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let mut current_ctx: Option<String> = None;
    let mut current_str: Option<String> = None;
    let mut active_field: Option<&str> = None;

    let flush = |map: &mut HashMap<String, String>,
                 ctx: &mut Option<String>,
                 val: &mut Option<String>| {
        if let (Some(k), Some(v)) = (ctx.take(), val.take()) {
            if !k.is_empty() {
                map.insert(k, v);
            }
        } else {
            ctx.take();
            val.take();
        }
    };

    for raw_line in content.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            flush(&mut map, &mut current_ctx, &mut current_str);
            active_field = None;
            continue;
        }
        if line.starts_with('#') {
            continue;
        }
        if let Some(rest) = line.strip_prefix("msgctxt ") {
            flush(&mut map, &mut current_ctx, &mut current_str);
            current_ctx = Some(unescape_po_quoted(rest.trim()));
            active_field = Some("msgctxt");
        } else if let Some(rest) = line.strip_prefix("msgstr ") {
            current_str = Some(unescape_po_quoted(rest.trim()));
            active_field = Some("msgstr");
        } else if line.starts_with("msgid ") {
            active_field = Some("msgid");
        } else if line.starts_with('"') {
            let chunk = unescape_po_quoted(line);
            match active_field {
                Some("msgctxt") => {
                    if let Some(ref mut c) = current_ctx {
                        c.push_str(&chunk);
                    }
                }
                Some("msgstr") => {
                    if let Some(ref mut s) = current_str {
                        s.push_str(&chunk);
                    }
                }
                _ => {}
            }
        }
    }
    flush(&mut map, &mut current_ctx, &mut current_str);
    map
}

fn unescape_po_quoted(quoted: &str) -> String {
    let inner = quoted
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .unwrap_or(quoted);
    let mut out = String::with_capacity(inner.len());
    let mut chars = inner.chars();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            match chars.next() {
                Some('"') => out.push('"'),
                Some('\\') => out.push('\\'),
                Some('n') => out.push('\n'),
                Some('t') => out.push('\t'),
                Some('r') => out.push('\r'),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(ch);
        }
    }
    out
}

fn en_table() -> &'static HashMap<String, String> {
    static EN: OnceLock<HashMap<String, String>> = OnceLock::new();
    EN.get_or_init(|| parse_po_catalog(EN_PO))
}

fn zh_hans_table() -> &'static HashMap<String, String> {
    static ZH: OnceLock<HashMap<String, String>> = OnceLock::new();
    ZH.get_or_init(|| parse_po_catalog(ZH_HANS_PO))
}

fn system_prefers_zh() -> bool {
    for var in ["LC_ALL", "LC_MESSAGES", "LANG"] {
        if let Ok(val) = std::env::var(var) {
            if !val.is_empty() {
                return val.to_ascii_lowercase().starts_with("zh");
            }
        }
    }
    false
}

pub fn tr_locale(key: &'static str, zh_hans: bool) -> &'static str {
    if zh_hans {
        if let Some(val) = zh_hans_table().get(key) {
            return val.as_str();
        }
    }
    en_table().get(key).map(String::as_str).unwrap_or(key)
}

pub fn gettext(key: &'static str) -> &'static str {
    tr_locale(key, system_prefers_zh())
}
