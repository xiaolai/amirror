//! `/sdcard` `cd -P` symlink-contained file transfer validation, Unicode NFC/case collision
//! detection, atomic no-overwrite commit (`RENAME_EXCL` / `renameat2(RENAME_NOREPLACE)`),
//! transfer queue with quit-lock guard, and real background ADB Pull/Push worker.

pub mod worker;

pub use worker::{FileTransferWorker, PullJobSpec, PushJobSpec};

use amirror_proto::phase3::{file_commit_allowed, file_name_valid, file_path_contained};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
#[cfg(unix)]
use std::ffi::CString;
use std::io;
use std::path::Path;
use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

pub const SDCARD_ROOT: &str = "/sdcard";
pub const STAGING_PREFIX: &str = ".adb-mirror-transfer-";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PhoneFolder {
    pub components: Vec<String>,
}

impl PhoneFolder {
    pub fn root() -> Self {
        Self { components: Vec::new() }
    }

    pub fn downloads() -> Self {
        Self {
            components: vec!["Download".to_string()],
        }
    }

    pub fn from_relative(rel: &str) -> Result<Self, String> {
        let stripped = if rel == SDCARD_ROOT {
            ""
        } else if let Some(rest) = rel.strip_prefix("/sdcard/") {
            rest
        } else {
            rel
        };
        let trimmed = stripped.trim_matches('/');
        if trimmed.is_empty() {
            return Ok(Self::root());
        }
        let mut components = Vec::new();
        for seg in trimmed.split('/') {
            if seg != seg.trim() || !valid_name(seg) {
                return Err(format!("invalid folder component: {seg}"));
            }
            components.push(seg.to_string());
        }
        Ok(Self { components })
    }

    pub fn path(&self) -> String {
        if self.components.is_empty() {
            SDCARD_ROOT.to_string()
        } else {
            format!("{SDCARD_ROOT}/{}", self.components.join("/"))
        }
    }

    pub fn is_valid(&self) -> bool {
        self.components.iter().all(|c| valid_name(c))
    }

    pub fn appending(&self, name: &str) -> Result<Self, String> {
        if !valid_name(name) {
            return Err("invalid folder name".to_string());
        }
        let mut components = self.components.clone();
        components.push(name.to_string());
        Ok(Self { components })
    }
}

pub fn valid_name(name: &str) -> bool {
    let is_empty = u64::from(name.is_empty());
    let is_dot = u64::from(name == "." || name == "..");
    let has_slash = u64::from(name.contains('/'));
    let has_nul = u64::from(name.as_bytes().contains(&0));
    let is_stage = u64::from(name.starts_with(STAGING_PREFIX));
    file_name_valid(is_empty, is_dot, has_slash, has_nul, is_stage) == 1
}

pub fn path_is_contained(
    resolved_under_root: bool,
    is_symlink: bool,
    has_traversal: bool,
    component_valid: bool,
) -> bool {
    file_path_contained(
        u64::from(resolved_under_root),
        u64::from(is_symlink),
        u64::from(has_traversal),
        u64::from(component_valid),
    ) == 1
}

pub fn can_commit_transfer(contained: bool, dest_collision: bool, quit_locked: bool) -> bool {
    file_commit_allowed(
        u64::from(contained),
        u64::from(dest_collision),
        u64::from(quit_locked),
    ) == 1
}

/// Canonical NFKC + full Unicode case/alias-folded key (`ſ`→`s`, `ß`/`ẞ`→`ss`, `ς`→`σ`, `µ`→`μ`).
pub fn normalize_collision_key(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    for ch in name.nfkc().flat_map(|c| c.to_lowercase()) {
        match ch {
            '\u{017F}' => out.push('s'),
            '\u{00DF}' | '\u{1E9E}' => out.push_str("ss"),
            '\u{03C2}' => out.push('\u{03C3}'),
            '\u{00B5}' => out.push('\u{03BC}'),
            other => out.push(other),
        }
    }
    out.nfkc().collect()
}

pub fn canonical_filename_key(name: &str) -> String {
    normalize_collision_key(name)
}

pub fn has_case_collision(existing_names: &[String], candidate: &str) -> bool {
    let target = normalize_collision_key(candidate);
    let seen: BTreeSet<String> = existing_names
        .iter()
        .map(|s| normalize_collision_key(s))
        .collect();
    seen.contains(&target)
}

pub fn stage_dir_name(transfer_id: Option<Uuid>) -> String {
    format!("{STAGING_PREFIX}{}", transfer_id.unwrap_or_else(Uuid::new_v4))
}

pub fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

/// Builds an ADB `shell -T` command that rejects symlinks on every `/sdcard` component
/// (even symlinks pointing inside `/sdcard`) and verifies `cd -P` stays under `$root`.
pub fn contained_shell_args(folder: &PhoneFolder, action: &str) -> Result<Vec<String>, String> {
    if !folder.is_valid() {
        return Err("invalid folder name".to_string());
    }
    let mut check = format!("root=$(cd -P {SDCARD_ROOT} && pwd -P) && cur=\"$root\" || exit 1\n");
    for seg in &folder.components {
        let seg_q = shell_quote(seg);
        check.push_str(&format!(
            "next=\"$cur/\"{}\n[ ! -L \"$next\" ] || {{ echo 'Folder contains a symlink.' >&2; exit 1; }}\ncur=\"$next\"\n",
            seg_q
        ));
    }
    check.push_str(
        "cd -P \"$cur\" || exit 1\n\
         case \"$PWD/\" in \"$root/\"*) ;; *) echo 'Folder is outside shared storage.' >&2; exit 1;; esac\n",
    );
    Ok(vec!["shell".to_string(), "-T".to_string(), format!("{check}{action}")])
}

/// Parses NUL-delimited `D<name>\0` / `F<name>\0` entries returned by `list_entries_script`.
pub fn parse_entries(data: &[u8]) -> Vec<(String, bool)> {
    let mut out = Vec::new();
    for rec in data.split(|&b| b == 0) {
        if rec.len() < 2 {
            continue;
        }
        let is_dir = match rec[0] {
            b'D' => true,
            b'F' => false,
            _ => continue,
        };
        if let Ok(name) = std::str::from_utf8(&rec[1..]) {
            if valid_name(name) {
                out.push((name.to_string(), is_dir));
            }
        }
    }
    out
}

pub fn list_entries_script() -> &'static str {
    "[ -r . ] || { echo 'Folder is not readable.' >&2; exit 1; }\n\
     for f in ./* ./.[!.]* ./..?*; do\n\
       [ -L \"$f\" ] && continue\n\
       if [ -d \"$f\" ]; then t=D; elif [ -f \"$f\" ]; then t=F; else continue; fi\n\
       case \"${f#./}\" in .adb-mirror-transfer-*) continue;; esac\n\
       printf '%s%s\\0' \"$t\" \"${f#./}\"\n\
     done"
}

/// Validates NUL-delimited download manifest for symlinks, invalid components, and NFC/case aliases.
pub fn validate_download_manifest(data: &[u8], name: &str, case_sensitive: bool) -> Result<(), String> {
    if !valid_name(name) {
        return Err("invalid file name".to_string());
    }
    if data.first() != Some(&0) {
        return Err("folder contains a symlink or unsupported item".to_string());
    }
    let prefix = format!("./{name}/");
    let mut seen = BTreeSet::new();
    for raw in data[1..].split(|&b| b == 0) {
        if raw.is_empty() {
            continue;
        }
        let s = std::str::from_utf8(raw)
            .map_err(|_| "phone file name is not valid UTF-8".to_string())?;
        let rel = s
            .strip_prefix(&prefix)
            .ok_or_else(|| "unexpected path in download manifest".to_string())?;
        if !rel.split('/').all(valid_name) {
            return Err("invalid path segment in download manifest".to_string());
        }
        // Normalize Unicode NFC even on case-sensitive volumes (APFS/macOS) so composed
        // and decomposed forms of the same name are always caught as collisions.
        let key = if case_sensitive {
            rel.nfc().collect::<String>()
        } else {
            canonical_filename_key(rel)
        };
        if !seen.insert(key) {
            return Err(format!("filename collision on destination volume: {rel}"));
        }
    }
    Ok(())
}

/// Atomically moves `stage` to `dest` refusing to overwrite an existing destination (`EEXIST`).
pub fn commit_no_overwrite(stage: &Path, dest: &Path) -> io::Result<()> {
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    {
        use std::os::unix::ffi::OsStrExt;
        let src_c = CString::new(stage.as_os_str().as_bytes())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in stage path"))?;
        let dst_c = CString::new(dest.as_os_str().as_bytes())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in dest path"))?;
        let rc = unsafe { libc::renamex_np(src_c.as_ptr(), dst_c.as_ptr(), libc::RENAME_EXCL) };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::ffi::OsStrExt;
        const RENAME_NOREPLACE: libc::c_uint = 1;
        let src_c = CString::new(stage.as_os_str().as_bytes())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in stage path"))?;
        let dst_c = CString::new(dest.as_os_str().as_bytes())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in dest path"))?;
        let rc = unsafe {
            libc::syscall(
                libc::SYS_renameat2,
                libc::AT_FDCWD,
                src_c.as_ptr(),
                libc::AT_FDCWD,
                dst_c.as_ptr(),
                RENAME_NOREPLACE,
            )
        };
        if rc != 0 {
            let err = io::Error::last_os_error();
            // On filesystems lacking renameat2(RENAME_NOREPLACE), fallback to atomic hard_link for regular files.
            if err.raw_os_error() == Some(libc::EINVAL) || err.raw_os_error() == Some(libc::ENOSYS) {
                std::fs::hard_link(stage, dest)?;
                let _ = std::fs::remove_file(stage);
                return Ok(());
            }
            return Err(err);
        }
        Ok(())
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))]
    {
        std::fs::hard_link(stage, dest)?;
        let _ = std::fs::remove_file(stage);
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransferDirection {
    Push,
    Pull,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum TransferStatus {
    Queued,
    Running,
    Completed,
    Failed { reason: String },
    Cancelled,
}

impl TransferStatus {
    pub fn is_terminal(&self) -> bool {
        matches!(self, Self::Completed | Self::Failed { .. } | Self::Cancelled)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct FileTransferItem {
    pub id: String,
    pub direction: TransferDirection,
    pub name: String,
    pub remote_folder: String,
    pub local_path: String,
    pub total_bytes: u64,
    pub transferred_bytes: u64,
    pub status: TransferStatus,
}

#[derive(Clone, Debug, Default)]
pub struct FileTransferQueue {
    items: Vec<FileTransferItem>,
}

impl FileTransferQueue {
    pub fn enqueue(
        &mut self,
        id: String,
        direction: TransferDirection,
        name: String,
        remote_folder: String,
        local_path: String,
        total_bytes: u64,
    ) -> Result<(), String> {
        if !valid_name(&name) {
            return Err("invalid transfer filename".to_string());
        }
        if self.items.iter().any(|i| i.id == id) {
            return Err("duplicate transfer id".to_string());
        }
        self.items.push(FileTransferItem {
            id,
            direction,
            name,
            remote_folder,
            local_path,
            total_bytes,
            transferred_bytes: 0,
            status: TransferStatus::Queued,
        });
        Ok(())
    }

    pub fn mark_running(&mut self, id: &str) -> bool {
        let Some(item) = self.items.iter_mut().find(|i| i.id == id) else {
            return false;
        };
        if item.status.is_terminal() {
            return false;
        }
        item.status = TransferStatus::Running;
        true
    }

    pub fn update_progress(&mut self, id: &str, transferred_bytes: u64, total_bytes: Option<u64>) -> bool {
        let Some(item) = self.items.iter_mut().find(|i| i.id == id) else {
            return false;
        };
        if item.status.is_terminal() {
            return false;
        }
        if let Some(tot) = total_bytes {
            item.total_bytes = tot;
        }
        item.transferred_bytes = transferred_bytes.min(item.total_bytes.max(transferred_bytes));
        item.status = TransferStatus::Running;
        true
    }

    pub fn finish(&mut self, id: &str, status: TransferStatus) -> bool {
        let Some(item) = self.items.iter_mut().find(|i| i.id == id) else {
            return false;
        };
        if item.status.is_terminal() {
            return false;
        }
        if matches!(status, TransferStatus::Completed) {
            item.transferred_bytes = item.total_bytes;
        }
        item.status = status;
        true
    }

    pub fn cancel(&mut self, id: &str) -> bool {
        self.finish(id, TransferStatus::Cancelled)
    }

    pub fn has_active_transfers(&self) -> bool {
        self.items.iter().any(|i| !i.status.is_terminal())
    }

    pub fn is_quit_locked(&self) -> bool {
        self.has_active_transfers()
    }

    pub fn items(&self) -> &[FileTransferItem] {
        &self.items
    }

    pub fn get(&self, id: &str) -> Option<&FileTransferItem> {
        self.items.iter().find(|i| i.id == id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unicode_nfc_and_case_collision_detected() {
        let existing = vec!["Caf\u{00e9}.jpg".to_string()]; // composed é
        assert!(has_case_collision(&existing, "CAFE\u{0301}.JPG")); // decomposed E + combining acute
        assert!(!has_case_collision(&existing, "other.jpg"));

        // Round-trip `/sdcard/...` paths from files_list and reject boundary whitespace.
        assert_eq!(PhoneFolder::from_relative("/sdcard/DCIM/Camera").unwrap().path(), "/sdcard/DCIM/Camera");
        assert_eq!(PhoneFolder::from_relative("/sdcard").unwrap().path(), "/sdcard");
        assert!(PhoneFolder::from_relative(" Download").is_err());
        assert!(PhoneFolder::from_relative("Download ").is_err());
        assert!(PhoneFolder::from_relative("DCIM/ Camera").is_err());

        // Alias & NFKC folding: ſ→s, ß/ẞ→ss, ﬁ→fi, ﬃ→ffi, µ→μ, ς→σ.
        assert_eq!(normalize_collision_key("Strau\u{00DF}.jpg"), normalize_collision_key("strauss.jpg"));
        assert_eq!(normalize_collision_key("ſample.txt"), normalize_collision_key("Sample.txt"));
        assert_eq!(normalize_collision_key("\u{FB01}le.txt"), normalize_collision_key("file.txt"));
        assert_eq!(normalize_collision_key("\u{FB03}.txt"), normalize_collision_key("ffi.txt"));
        assert_eq!(normalize_collision_key("\u{00B5}.txt"), normalize_collision_key("\u{03BC}.txt"));
        assert_eq!(normalize_collision_key("\u{03C2}.txt"), normalize_collision_key("\u{03C3}.txt"));
        assert!(has_case_collision(&["Straße.txt".to_string()], "STRASSE.TXT"));

        // Contained shell rejects symlink on every intermediate component.
        let args = contained_shell_args(&PhoneFolder::from_relative("DCIM/Camera").unwrap(), "true").unwrap();
        assert!(args[2].contains("[ ! -L \"$next\" ]"));
        assert_eq!(args[2].matches("[ ! -L \"$next\" ]").count(), 2);

        // Manifest-level NFC collision check even when case_sensitive == true!
        let mut manifest = Vec::new();
        manifest.push(0u8);
        manifest.extend_from_slice("./Photos/Caf\u{00e9}.jpg".as_bytes());
        manifest.push(0u8);
        manifest.extend_from_slice("./Photos/Cafe\u{0301}.jpg".as_bytes());
        manifest.push(0u8);
        assert!(validate_download_manifest(&manifest, "Photos", true).is_err());
    }

    #[test]
    fn commit_no_overwrite_preserves_existing_file() {
        let dir = std::env::temp_dir().join(format!("amirror-no-clobber-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let stage = dir.join("stage.tmp");
        let dest = dir.join("existing.txt");
        std::fs::write(&stage, b"new-data").unwrap();
        std::fs::write(&dest, b"keep-me").unwrap();
        let err = commit_no_overwrite(&stage, &dest).expect_err("must refuse overwrite");
        assert_eq!(err.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(std::fs::read(&dest).unwrap(), b"keep-me");
        let dest_new = dir.join("fresh.txt");
        commit_no_overwrite(&stage, &dest_new).expect("fresh commit");
        assert_eq!(std::fs::read(&dest_new).unwrap(), b"new-data");
        assert!(!stage.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
