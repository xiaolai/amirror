//! Per-handle `FilesCoordinator`: owns `FileTransferWorker`, `MirrorDropHelper`,
//! remote file-size `stat` enrichment, `DisplayCaptureHelper`, and `AppLauncher`.

use crate::effects::{AppEffect, CoordinatorWakeupHooks, ToastSeverity};
use crate::generated_protocol::{
    AppsSlice, FilesSlice, FileTransferSnapshotRow, LaunchableAppSnapshotRow,
    RemoteFileSnapshotRow, DIRTY_APPS, DIRTY_FILES,
};
use amirror_adb::{validate_adb_serial_arg, AdbClient, AdbRequest};
use amirror_files::{
    contained_shell_args, list_entries_script, parse_entries, shell_quote, FileTransferItem,
    FileTransferWorker, PhoneFolder, PullJobSpec, PushJobSpec, TransferDirection, TransferStatus,
};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const PNG_SIGNATURE: [u8; 8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
const PNG_IEND_CHUNK: [u8; 12] = [
    0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DropAction {
    InstallApk(PathBuf),
    PushFile { path: PathBuf, remote_name: String },
    Reject { path: String, reason_i18n_key: &'static str },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DisplayTarget {
    pub logical_id: u32,
    pub physical_id: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DisplayCaptureResult {
    pub png_bytes: Vec<u8>,
    pub physical_display_id: Option<String>,
}

#[derive(Clone, Debug, serde::Serialize)]
pub struct DropItemOutcome {
    pub path: String,
    pub action: &'static str,
    pub remote_name: Option<String>,
    pub ok: bool,
    pub status_i18n_key: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Clone, Debug, serde::Serialize)]
pub struct DropBatchOutcome {
    pub ok: bool,
    pub succeeded: u64,
    pub failed: u64,
    pub skipped: u64,
    pub results: Vec<DropItemOutcome>,
    pub status_i18n_key: &'static str,
}

#[derive(Default)]
struct FilesInner {
    remote_folder: Option<String>,
    remote_entries: Vec<RemoteFileSnapshotRow>,
    status_i18n_key: Option<String>,
    apps_device_key: Option<String>,
    apps_refresh_gen: u64,
    apps_refresh_device_key: Option<String>,
    apps: Vec<LaunchableAppSnapshotRow>,
    favorite_ids: Vec<String>,
}

pub struct FilesCoordinator {
    adb: Arc<AdbClient>,
    hooks: CoordinatorWakeupHooks,
    worker: Mutex<Option<Arc<FileTransferWorker>>>,
    inner: Mutex<FilesInner>,
}

impl Drop for FilesCoordinator {
    fn drop(&mut self) {
        self.shutdown();
    }
}

impl FilesCoordinator {
    pub fn new(adb: Arc<AdbClient>, hooks: CoordinatorWakeupHooks) -> Self {
        Self {
            adb,
            hooks,
            worker: Mutex::new(None),
            inner: Mutex::new(FilesInner::default()),
        }
    }

    pub fn shutdown(&self) {
        let worker = self.worker.lock().ok().and_then(|mut slot| slot.take());
        // Dropping `FileTransferWorker` outside the mutex cancels & joins its worker thread.
        drop(worker);
    }

    fn worker(&self) -> Result<Arc<FileTransferWorker>, String> {
        let mut slot = self
            .worker
            .lock()
            .map_err(|_| "files worker lock poisoned".to_string())?;
        if let Some(w) = slot.as_ref() {
            return Ok(Arc::clone(w));
        }
        let hooks = self.hooks.clone();
        let w = Arc::new(FileTransferWorker::new_with_callback(
            Arc::clone(&self.adb),
            Some(Arc::new(move || {
                let _ = hooks.emit_dirty(DIRTY_FILES);
            })),
        )?);
        *slot = Some(Arc::clone(&w));
        Ok(w)
    }

    fn existing_worker(&self) -> Option<Arc<FileTransferWorker>> {
        self.worker.lock().ok().and_then(|s| s.clone())
    }

    // -----------------------------------------------------------------------
    // MirrorDropHelper
    // -----------------------------------------------------------------------

    pub fn sanitize_remote_filename(raw: &str) -> String {
        Self::sanitize_remote_filename_opts(raw, false)
    }

    pub fn sanitize_remote_filename_opts(raw: &str, preserve_dotfiles: bool) -> String {
        let leaf = raw
            .split(['/', '\\'])
            .rfind(|s| !s.is_empty())
            .unwrap_or("");
        let mut cleaned = String::with_capacity(leaf.len());
        for ch in leaf.chars() {
            let code = ch as u32;
            if code <= 0x1F || code == 0x7F || ch == '/' || ch == '\\' {
                cleaned.push('_');
            } else {
                cleaned.push(ch);
            }
        }
        let mut cleaned = if preserve_dotfiles {
            // `leaf` has already had all `/` and `\` stripped, so internal `..` cannot traverse.
            cleaned.trim().to_string()
        } else {
            cleaned.replace("..", "_").trim().to_string()
        };
        if !preserve_dotfiles {
            while cleaned.starts_with('.') {
                cleaned.remove(0);
            }
        }
        cleaned = cleaned.trim().to_string();
        if cleaned.is_empty() || cleaned.chars().all(|c| c == '.' || c == '_') {
            return "dropped-file".to_string();
        }
        if cleaned.len() > 200 {
            let (stem, suffix) = match cleaned.rfind('.') {
                Some(idx) if idx > 0 && cleaned.len() - idx - 1 <= 24 => {
                    (&cleaned[..idx], &cleaned[idx..])
                }
                _ => (cleaned.as_str(), ""),
            };
            let budget = 200usize.saturating_sub(suffix.len()).max(1);
            let mut base = String::new();
            for ch in stem.chars() {
                if base.len() + ch.len_utf8() > budget {
                    break;
                }
                base.push(ch);
            }
            if base.is_empty() {
                format!("dropped-file{suffix}")
            } else {
                format!("{base}{suffix}")
            }
        } else {
            cleaned
        }
    }

    pub fn file_uri_for_remote_path(remote_path: &str) -> String {
        let mut out = String::from("file://");
        for &b in remote_path.as_bytes() {
            if b == b'/'
                || b.is_ascii_alphanumeric()
                || matches!(b, b'-' | b'.' | b'_' | b'~')
            {
                out.push(b as char);
            } else {
                out.push_str(&format!("%{b:02X}"));
            }
        }
        out
    }

    pub fn media_scan_args(serial: &str, remote_path: &str) -> Vec<String> {
        let uri = Self::file_uri_for_remote_path(remote_path);
        vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "am".to_string(),
            "broadcast".to_string(),
            "-a".to_string(),
            "android.intent.action.MEDIA_SCANNER_SCAN_FILE".to_string(),
            "-d".to_string(),
            shell_quote(&uri),
        ]
    }

    pub fn classify_drop_paths(paths: &[String]) -> Vec<DropAction> {
        Self::classify_drop_paths_opts(paths, true, false)
    }

    pub fn classify_drop_paths_opts(
        paths: &[String],
        install_apks: bool,
        preserve_dotfiles: bool,
    ) -> Vec<DropAction> {
        let mut used_names = BTreeSet::new();
        paths
            .iter()
            .map(|raw| {
                let path = if let Some(rest) = raw.strip_prefix("file://") {
                    PathBuf::from(rest)
                } else {
                    PathBuf::from(raw)
                };
                if path.as_os_str().is_empty() || !path.exists() {
                    return DropAction::Reject {
                        path: raw.clone(),
                        reason_i18n_key: "files.drop.not_found",
                    };
                }
                let Ok(meta) = std::fs::symlink_metadata(&path) else {
                    return DropAction::Reject {
                        path: raw.clone(),
                        reason_i18n_key: "files.drop.not_found",
                    };
                };
                if meta.file_type().is_symlink() {
                    return DropAction::Reject {
                        path: raw.clone(),
                        reason_i18n_key: "files.drop.symlink_rejected",
                    };
                }
                if meta.is_dir() {
                    return DropAction::Reject {
                        path: raw.clone(),
                        reason_i18n_key: "files.drop.directory_rejected",
                    };
                }
                if !meta.is_file() {
                    return DropAction::Reject {
                        path: raw.clone(),
                        reason_i18n_key: "files.drop.unsupported",
                    };
                }
                let is_apk = path
                    .extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("apk"));
                if install_apks && is_apk {
                    DropAction::InstallApk(path)
                } else {
                    let name = path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("dropped-file");
                    let base_name = Self::sanitize_remote_filename_opts(name, preserve_dotfiles);
                    let remote_name = dedup_remote_filename(&base_name, &mut used_names);
                    DropAction::PushFile { remote_name, path }
                }
            })
            .collect()
    }

    pub fn drop_files(
        &self,
        adb_path: &Path,
        port: u16,
        serial: &str,
        paths: &[String],
    ) -> Result<DropBatchOutcome, String> {
        self.drop_files_with_options(adb_path, port, serial, paths, true, false)
    }

    pub fn drop_files_with_options(
        &self,
        adb_path: &Path,
        port: u16,
        serial: &str,
        paths: &[String],
        install_apks: bool,
        preserve_dotfiles: bool,
    ) -> Result<DropBatchOutcome, String> {
        let serial = validate_adb_serial_arg(serial)?;
        let actions = Self::classify_drop_paths_opts(paths, install_apks, preserve_dotfiles);
        let mut results = Vec::with_capacity(actions.len());
        let mut succeeded = 0u64;
        let mut failed = 0u64;
        let mut skipped = 0u64;

        for action in actions {
            match action {
                DropAction::Reject {
                    path,
                    reason_i18n_key,
                } => {
                    skipped += 1;
                    results.push(DropItemOutcome {
                        path,
                        action: "reject",
                        remote_name: None,
                        ok: false,
                        status_i18n_key: reason_i18n_key,
                        error: None,
                    });
                }
                DropAction::InstallApk(local_path) => {
                    let path_str = local_path.to_string_lossy().into_owned();
                    let resp = self.adb.exec_blocking(&AdbRequest {
                        adb_path: adb_path.to_path_buf(),
                        host: "127.0.0.1".to_string(),
                        port,
                        pin_host: true,
                        args: vec![
                            "-s".to_string(),
                            serial.clone(),
                            "install".to_string(),
                            "-r".to_string(),
                            path_str.clone(),
                        ],
                        stdin_data: None,
                        timeout: Duration::from_secs(120),
                        max_output_bytes: 256 * 1024,
                    });
                    if resp.success() {
                        succeeded += 1;
                        results.push(DropItemOutcome {
                            path: path_str,
                            action: "install_apk",
                            remote_name: None,
                            ok: true,
                            status_i18n_key: "files.drop.apk_installed",
                            error: None,
                        });
                    } else {
                        failed += 1;
                        results.push(DropItemOutcome {
                            path: path_str,
                            action: "install_apk",
                            remote_name: None,
                            ok: false,
                            status_i18n_key: "files.drop.apk_failed",
                            error: Some(resp.error.clone().unwrap_or_else(|| resp.combined_lossy())),
                        });
                    }
                }
                DropAction::PushFile { path, remote_name } => {
                    let path_str = path.to_string_lossy().into_owned();
                    let remote_path = format!("/sdcard/Download/{remote_name}");
                    let resp = self.adb.exec_blocking(&AdbRequest {
                        adb_path: adb_path.to_path_buf(),
                        host: "127.0.0.1".to_string(),
                        port,
                        pin_host: true,
                        args: vec![
                            "-s".to_string(),
                            serial.clone(),
                            "push".to_string(),
                            path_str.clone(),
                            remote_path.clone(),
                        ],
                        stdin_data: None,
                        timeout: Duration::from_secs(120),
                        max_output_bytes: 256 * 1024,
                    });
                    if resp.success() {
                        let scan = self.adb.exec_blocking(&AdbRequest {
                            adb_path: adb_path.to_path_buf(),
                            host: "127.0.0.1".to_string(),
                            port,
                            pin_host: true,
                            args: Self::media_scan_args(&serial, &remote_path),
                            stdin_data: None,
                            timeout: Duration::from_secs(10),
                            max_output_bytes: 64 * 1024,
                        });
                        succeeded += 1;
                        results.push(DropItemOutcome {
                            path: path_str,
                            action: "push_file",
                            remote_name: Some(remote_name),
                            ok: true,
                            status_i18n_key: if scan.success() {
                                "files.drop.file_sent"
                            } else {
                                "files.drop.file_sent_scan_pending"
                            },
                            error: None,
                        });
                    } else {
                        failed += 1;
                        results.push(DropItemOutcome {
                            path: path_str,
                            action: "push_file",
                            remote_name: Some(remote_name),
                            ok: false,
                            status_i18n_key: "files.drop.file_failed",
                            error: Some(resp.error.clone().unwrap_or_else(|| resp.combined_lossy())),
                        });
                    }
                }
            }
        }

        let (status_i18n_key, severity) = if failed > 0 && succeeded == 0 {
            ("files.drop.failed", ToastSeverity::Error)
        } else if failed > 0 || (succeeded > 0 && skipped > 0) {
            ("files.drop.partial", ToastSeverity::Warning)
        } else if succeeded > 0 {
            ("files.drop.success", ToastSeverity::Success)
        } else {
            ("files.drop.unsupported", ToastSeverity::Warning)
        };

        if let Ok(mut st) = self.inner.lock() {
            st.status_i18n_key = Some(status_i18n_key.to_string());
        }
        let eff = AppEffect::toast_with(
            status_i18n_key,
            severity,
            [
                ("succeeded", succeeded.to_string()),
                ("failed", failed.to_string()),
                ("skipped", skipped.to_string()),
            ],
        );
        self.hooks.emit_effect_and_dirty(eff, DIRTY_FILES);

        Ok(DropBatchOutcome {
            ok: failed == 0 && succeeded > 0,
            succeeded,
            failed,
            skipped,
            results,
            status_i18n_key,
        })
    }

    // -----------------------------------------------------------------------
    // Remote listing with stat enrichment
    // -----------------------------------------------------------------------

    pub fn contained_size_script(names: &[String]) -> String {
        let mut script = String::new();
        for name in names {
            let q = shell_quote(name);
            script.push_str(&format!(
                "if [ ! -L {q} ] && [ -f {q} ]; then sz=$(stat -c '%s' {q} 2>/dev/null || wc -c < {q} 2>/dev/null || echo ''); printf '%s\\t%s\\0' {q} \"$sz\"; fi\n"
            ));
        }
        script
    }

    pub fn parse_remote_sizes(data: &[u8]) -> std::collections::BTreeMap<String, u64> {
        let mut map = std::collections::BTreeMap::new();
        for rec in data.split(|&b| b == 0) {
            let Ok(line) = std::str::from_utf8(rec) else {
                continue;
            };
            let Some((name, raw_size)) = line.rsplit_once('\t') else {
                continue;
            };
            if let Ok(bytes) = raw_size.trim().parse::<u64>() {
                map.insert(name.to_string(), bytes);
            }
        }
        map
    }

    pub fn list_entries(
        &self,
        adb_path: &Path,
        port: u16,
        serial: &str,
        folder: &PhoneFolder,
    ) -> Result<Vec<RemoteFileSnapshotRow>, String> {
        let mut args = vec!["-s".to_string(), serial.to_string()];
        args.extend(contained_shell_args(folder, list_entries_script())?);
        let resp = self.adb.exec_blocking(&AdbRequest {
            adb_path: adb_path.to_path_buf(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args,
            stdin_data: None,
            timeout: Duration::from_secs(20),
            max_output_bytes: 4 * 1024 * 1024,
        });
        if resp.status != Some(0) || resp.stdout_truncated {
            return Err(resp.combined_lossy());
        }
        let raw_entries = parse_entries(&resp.stdout);
        let file_names: Vec<String> = raw_entries
            .iter()
            .filter(|(_, is_dir)| !*is_dir)
            .map(|(name, _)| name.clone())
            .collect();
        let sizes = if file_names.is_empty() {
            std::collections::BTreeMap::new()
        } else {
            let script = Self::contained_size_script(&file_names);
            match contained_shell_args(folder, &script) {
                Ok(shell) => {
                    let mut sargs = vec!["-s".to_string(), serial.to_string()];
                    sargs.extend(shell);
                    let sresp = self.adb.exec_blocking(&AdbRequest {
                        adb_path: adb_path.to_path_buf(),
                        host: "127.0.0.1".to_string(),
                        port,
                        pin_host: true,
                        args: sargs,
                        stdin_data: None,
                        timeout: Duration::from_secs(8),
                        max_output_bytes: 1024 * 1024,
                    });
                    if sresp.status == Some(0) && !sresp.stdout_truncated {
                        Self::parse_remote_sizes(&sresp.stdout)
                    } else {
                        std::collections::BTreeMap::new()
                    }
                }
                Err(_) => std::collections::BTreeMap::new(),
            }
        };

        let mut rows: Vec<RemoteFileSnapshotRow> = raw_entries
            .into_iter()
            .map(|(name, directory)| RemoteFileSnapshotRow {
                size_bytes: if directory {
                    None
                } else {
                    sizes.get(&name).copied()
                },
                name,
                directory,
            })
            .collect();
        rows.sort_by(|a, b| {
            b.directory
                .cmp(&a.directory)
                .then_with(|| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()))
        });
        if let Ok(mut st) = self.inner.lock() {
            st.remote_folder = Some(folder.path());
            st.remote_entries = rows.clone();
            st.status_i18n_key = Some("files.list.ready".to_string());
        }
        let _ = self.hooks.emit_dirty(DIRTY_FILES);
        Ok(rows)
    }

    // -----------------------------------------------------------------------
    // DisplayCaptureHelper
    // -----------------------------------------------------------------------

    pub fn validate_png_iend(data: &[u8]) -> bool {
        data.len() >= PNG_SIGNATURE.len() + PNG_IEND_CHUNK.len()
            && data.starts_with(&PNG_SIGNATURE)
            && data.ends_with(&PNG_IEND_CHUNK)
    }

    pub fn parse_physical_displays(dumpsys: &str) -> Vec<DisplayTarget> {
        let mut targets: Vec<DisplayTarget> = Vec::new();
        for raw_line in dumpsys.lines() {
            let line = raw_line.trim();
            if !line.starts_with("mBaseDisplayInfo=DisplayInfo{")
                && !line.starts_with("DisplayDeviceInfo{")
            {
                continue;
            }
            if !line.contains("type INTERNAL")
                && !line.contains("uniqueId=\"local:")
                && !line.contains("uniqueId \"local:")
            {
                continue;
            }
            let Some(logical_id) = extract_u32(line, &["displayId ", "displayId="]) else {
                continue;
            };
            let Some(unique_id) = extract_quoted(line, &["uniqueId=\"", "uniqueId \""]) else {
                continue;
            };
            let Some(physical) = unique_id.strip_prefix("local:") else {
                continue;
            };
            if physical.is_empty() {
                continue;
            }
            if !targets.iter().any(|t| t.logical_id == logical_id) {
                targets.push(DisplayTarget {
                    logical_id,
                    physical_id: physical.to_string(),
                });
            }
        }
        targets
    }

    pub fn screenshot_command(
        logical_display_id: u32,
        available: &[DisplayTarget],
    ) -> Result<(Vec<String>, Option<String>), String> {
        if available.len() <= 1 && logical_display_id == 0 {
            let phys = available.first().map(|t| t.physical_id.clone());
            return Ok((
                vec!["exec-out".to_string(), "screencap".to_string(), "-p".to_string()],
                phys,
            ));
        }
        let target = available
            .iter()
            .find(|t| t.logical_id == logical_display_id && !t.physical_id.is_empty())
            .ok_or_else(|| "requested physical display not found".to_string())?;
        Ok((
            vec![
                "exec-out".to_string(),
                "screencap".to_string(),
                "-p".to_string(),
                "-d".to_string(),
                target.physical_id.clone(),
            ],
            Some(target.physical_id.clone()),
        ))
    }

    pub fn capture_display_png(
        &self,
        adb_path: &Path,
        port: u16,
        serial: &str,
        logical_display_id: u32,
    ) -> Result<DisplayCaptureResult, String> {
        let serial = validate_adb_serial_arg(serial)?;
        let disp = self.adb.exec_blocking(&AdbRequest {
            adb_path: adb_path.to_path_buf(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args: vec![
                "-s".to_string(),
                serial.clone(),
                "shell".to_string(),
                "dumpsys".to_string(),
                "display".to_string(),
            ],
            stdin_data: None,
            timeout: Duration::from_secs(3),
            max_output_bytes: 1024 * 1024,
        });
        if disp.status != Some(0) || disp.stdout_truncated {
            return Err("display query error".to_string());
        }
        let disp_text = String::from_utf8_lossy(&disp.stdout);
        let targets = Self::parse_physical_displays(&disp_text);
        let (cmd_args, physical_display_id) =
            Self::screenshot_command(logical_display_id, &targets)?;
        let mut args = vec!["-s".to_string(), serial];
        args.extend(cmd_args);
        let shot = self.adb.exec_blocking(&AdbRequest {
            adb_path: adb_path.to_path_buf(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args,
            stdin_data: None,
            timeout: Duration::from_secs(10),
            max_output_bytes: 24 * 1024 * 1024,
        });
        if shot.stdout_truncated {
            return Err("screenshot output truncated".to_string());
        }
        if shot.status != Some(0) || !Self::validate_png_iend(&shot.stdout) {
            return Err("invalid or incomplete PNG".to_string());
        }
        Ok(DisplayCaptureResult {
            png_bytes: shot.stdout,
            physical_display_id,
        })
    }

    // -----------------------------------------------------------------------
    // AppLauncher
    // -----------------------------------------------------------------------

    pub fn parse_launchable_packages(query_output: &str, pm_fallback: Option<&str>) -> Vec<LaunchableAppSnapshotRow> {
        let mut pkgs = BTreeSet::new();
        for raw in query_output.lines() {
            let line = raw.trim();
            if let Some((pkg, _)) = line.split_once('/') {
                if pkg.contains('.') && !pkg.contains(' ') {
                    pkgs.insert(pkg.to_string());
                }
            }
        }
        if pkgs.is_empty() {
            if let Some(pm_out) = pm_fallback {
                for raw in pm_out.lines() {
                    let line = raw.trim();
                    if let Some(pkg) = line.strip_prefix("package:") {
                        if !pkg.is_empty() {
                            pkgs.insert(pkg.to_string());
                        }
                    }
                }
            }
        }
        pkgs.into_iter()
            .map(|id| {
                let tail = id.rsplit('.').next().unwrap_or(&id);
                let mut chars = tail.chars();
                let name = match chars.next() {
                    Some(first) => format!("{}{}", first.to_uppercase(), chars.as_str()),
                    None => id.clone(),
                };
                LaunchableAppSnapshotRow {
                    id,
                    name,
                    favorite: false,
                }
            })
            .collect()
    }

    pub fn sort_apps_with_favorites(
        apps: &mut [LaunchableAppSnapshotRow],
        favorite_ids: &[String],
    ) {
        let fav_set: BTreeSet<&str> = favorite_ids.iter().map(String::as_str).collect();
        for app in apps.iter_mut() {
            app.favorite = fav_set.contains(app.id.as_str());
        }
        apps.sort_by(|a, b| {
            b.favorite
                .cmp(&a.favorite)
                .then_with(|| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()))
        });
    }

    pub fn refresh_apps(
        &self,
        adb_path: &Path,
        port: u16,
        serial: &str,
        device_key: &str,
        favorite_ids: &[String],
    ) -> Result<AppsSlice, String> {
        let apps = self.discover_launchable_apps(adb_path, port, serial)?;
        let slice = self.commit_apps_no_emit(device_key, apps, favorite_ids);
        self.emit_apps_dirty();
        Ok(slice)
    }

    /// Lock-free ADB app discovery so callers can acquire `hub -> files.inner` strictly after I/O.
    pub fn discover_launchable_apps(
        &self,
        adb_path: &Path,
        port: u16,
        serial: &str,
    ) -> Result<Vec<LaunchableAppSnapshotRow>, String> {
        let serial = validate_adb_serial_arg(serial)?;
        let q_resp = self.adb.exec_blocking(&AdbRequest {
            adb_path: adb_path.to_path_buf(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args: vec![
                "-s".to_string(),
                serial.clone(),
                "shell".to_string(),
                "cmd".to_string(),
                "package".to_string(),
                "query-activities".to_string(),
                "--brief".to_string(),
                "-a".to_string(),
                "android.intent.action.MAIN".to_string(),
                "-c".to_string(),
                "android.intent.category.LAUNCHER".to_string(),
            ],
            stdin_data: None,
            timeout: Duration::from_secs(8),
            max_output_bytes: 1024 * 1024,
        });
        let q_ok = q_resp.status == Some(0);
        let q_text = if q_ok {
            String::from_utf8_lossy(&q_resp.stdout).into_owned()
        } else {
            String::new()
        };
        let mut apps = Self::parse_launchable_packages(&q_text, None);
        if apps.is_empty() {
            let pm_resp = self.adb.exec_blocking(&AdbRequest {
                adb_path: adb_path.to_path_buf(),
                host: "127.0.0.1".to_string(),
                port,
                pin_host: true,
                args: vec![
                    "-s".to_string(),
                    serial,
                    "shell".to_string(),
                    "pm".to_string(),
                    "list".to_string(),
                    "packages".to_string(),
                    "-3".to_string(),
                ],
                stdin_data: None,
                timeout: Duration::from_secs(8),
                max_output_bytes: 512 * 1024,
            });
            let pm_ok = pm_resp.status == Some(0);
            if !q_ok && !pm_ok {
                return Err(pm_resp
                    .error
                    .clone()
                    .or_else(|| q_resp.error.clone())
                    .unwrap_or_else(|| "app discovery failed".to_string()));
            }
            let pm_text = if pm_ok {
                String::from_utf8_lossy(&pm_resp.stdout).into_owned()
            } else {
                String::new()
            };
            apps = Self::parse_launchable_packages(&q_text, Some(&pm_text));
        }
        Ok(apps)
    }

    /// Reserves a monotonic refresh generation for `device_key` so stale concurrent
    /// `apps_refresh` completions can never overwrite a newer device's app catalog.
    pub fn begin_apps_refresh(&self, device_key: &str) -> u64 {
        let Ok(mut st) = self.inner.lock() else {
            return 0;
        };
        st.apps_refresh_gen = st.apps_refresh_gen.wrapping_add(1).max(1);
        st.apps_refresh_device_key = Some(device_key.to_string());
        st.apps_refresh_gen
    }

    /// Commits discovered apps only if `(device_key, refresh_gen)` is still the latest refresh.
    pub fn commit_apps_for_refresh_no_emit(
        &self,
        device_key: &str,
        refresh_gen: u64,
        mut apps: Vec<LaunchableAppSnapshotRow>,
        favorite_ids: &[String],
    ) -> Option<AppsSlice> {
        Self::sort_apps_with_favorites(&mut apps, favorite_ids);
        let mut st = self.inner.lock().ok()?;
        if st.apps_refresh_gen != refresh_gen
            || st.apps_refresh_device_key.as_deref() != Some(device_key)
        {
            return None;
        }
        st.apps_device_key = Some(device_key.to_string());
        st.apps = apps.clone();
        st.favorite_ids = favorite_ids.to_vec();
        Some(AppsSlice {
            device_key: Some(device_key.to_string()),
            apps,
            favorite_ids: favorite_ids.to_vec(),
        })
    }

    /// Clears cached apps on a failed refresh only if `(device_key, refresh_gen)` is still current.
    pub fn clear_apps_for_failed_refresh_no_emit(
        &self,
        device_key: &str,
        refresh_gen: u64,
        favorite_ids: &[String],
    ) -> Option<AppsSlice> {
        let mut st = self.inner.lock().ok()?;
        if st.apps_refresh_gen != refresh_gen
            || st.apps_refresh_device_key.as_deref() != Some(device_key)
        {
            return None;
        }
        st.apps_device_key = Some(device_key.to_string());
        st.apps.clear();
        st.favorite_ids = favorite_ids.to_vec();
        Some(AppsSlice {
            device_key: Some(device_key.to_string()),
            apps: Vec::new(),
            favorite_ids: favorite_ids.to_vec(),
        })
    }

    /// Commits discovered apps under `files.inner` without emitting wakeup hooks (safe while holding `hub`).
    pub fn commit_apps_no_emit(
        &self,
        device_key: &str,
        mut apps: Vec<LaunchableAppSnapshotRow>,
        favorite_ids: &[String],
    ) -> AppsSlice {
        Self::sort_apps_with_favorites(&mut apps, favorite_ids);
        let slice = AppsSlice {
            device_key: Some(device_key.to_string()),
            apps: apps.clone(),
            favorite_ids: favorite_ids.to_vec(),
        };
        if let Ok(mut st) = self.inner.lock() {
            st.apps_device_key = Some(device_key.to_string());
            st.apps = apps;
            st.favorite_ids = favorite_ids.to_vec();
        }
        slice
    }

    /// Updates cached favorites under `files.inner` without emitting wakeup hooks (safe while holding `hub`).
    pub fn apply_favorites_update_no_emit(
        &self,
        device_key: &str,
        favorite_ids: Vec<String>,
    ) -> Option<AppsSlice> {
        let Ok(mut st) = self.inner.lock() else {
            return None;
        };
        if st.apps_device_key.as_deref() == Some(device_key)
            || st.apps_device_key.is_none()
        {
            st.apps_device_key = Some(device_key.to_string());
            st.favorite_ids = favorite_ids.clone();
            Self::sort_apps_with_favorites(&mut st.apps, &favorite_ids);
            Some(AppsSlice {
                device_key: st.apps_device_key.clone(),
                apps: st.apps.clone(),
                favorite_ids: st.favorite_ids.clone(),
            })
        } else {
            None
        }
    }

    pub fn emit_apps_dirty(&self) {
        let _ = self.hooks.emit_dirty(DIRTY_APPS);
    }

    pub fn apply_favorites_update(&self, device_key: &str, favorite_ids: Vec<String>) -> Option<AppsSlice> {
        let slice = self.apply_favorites_update_no_emit(device_key, favorite_ids);
        if slice.is_some() {
            self.emit_apps_dirty();
        }
        slice
    }

    // -----------------------------------------------------------------------
    // Queue operations
    // -----------------------------------------------------------------------

    pub fn queue_pull(&self, spec: PullJobSpec) -> Result<(String, bool), String> {
        self.queue_pull_with_rev(spec).map(|(id, _, locked)| (id, locked))
    }

    pub fn queue_pull_with_rev(&self, spec: PullJobSpec) -> Result<(String, u64, bool), String> {
        let worker = self.worker()?;
        worker.enqueue_pull_with_rev(spec)
    }

    pub fn queue_push(&self, spec: PushJobSpec) -> Result<(String, bool), String> {
        self.queue_push_with_rev(spec).map(|(id, _, locked)| (id, locked))
    }

    pub fn queue_push_with_rev(&self, spec: PushJobSpec) -> Result<(String, u64, bool), String> {
        let worker = self.worker()?;
        worker.enqueue_push_with_rev(spec)
    }

    pub fn queue_status(&self) -> (bool, Vec<FileTransferItem>) {
        let (_, locked, items) = self.queue_status_with_rev();
        (locked, items)
    }

    pub fn queue_status_with_rev(&self) -> (u64, bool, Vec<FileTransferItem>) {
        match self.existing_worker() {
            Some(w) => w.snapshot_with_rev(),
            None => (0, false, Vec::new()),
        }
    }

    pub fn queue_status_item(&self, id: &str) -> (bool, Option<FileTransferItem>) {
        let (_, locked, item) = self.queue_status_item_with_rev(id);
        (locked, item)
    }

    pub fn queue_status_item_with_rev(&self, id: &str) -> (u64, bool, Option<FileTransferItem>) {
        match self.existing_worker() {
            Some(w) => w.status_with_rev(id),
            None => (0, false, None),
        }
    }

    pub fn queue_cancel(&self, id: &str) -> (bool, bool) {
        let (cancelled, _, locked) = self.queue_cancel_with_rev(id);
        (cancelled, locked)
    }

    pub fn queue_cancel_with_rev(&self, id: &str) -> (bool, u64, bool) {
        match self.existing_worker() {
            Some(w) => w.cancel_with_rev(id),
            None => (false, 0, false),
        }
    }

    pub fn is_quit_locked(&self) -> bool {
        self.quit_locked_with_rev().1
    }

    pub fn quit_locked_with_rev(&self) -> (u64, bool) {
        match self.existing_worker() {
            Some(w) => w.quit_locked_with_rev(),
            None => (0, false),
        }
    }

    pub fn snapshot_files_slice(&self) -> FilesSlice {
        self.snapshot_files_slice_with_rev().1
    }

    /// Returns `(queue_rev, FilesSlice)` with `queue_rev`, `quit_locked`, and `items` read
    /// atomically from a single `FileTransferWorker` lock acquisition.
    pub fn snapshot_files_slice_with_rev(&self) -> (u64, FilesSlice) {
        let (queue_rev, quit_locked, raw_items) = self.queue_status_with_rev();
        let items = raw_items
            .into_iter()
            .map(transfer_row_from_item)
            .collect();
        let (remote_folder, remote_entries, status_i18n_key) = self
            .inner
            .lock()
            .map(|st| {
                (
                    st.remote_folder.clone(),
                    st.remote_entries.clone(),
                    st.status_i18n_key.clone(),
                )
            })
            .unwrap_or_default();
        (
            queue_rev,
            FilesSlice {
                quit_locked,
                items,
                remote_folder,
                remote_entries,
                status_i18n_key,
            },
        )
    }

    pub fn snapshot_apps_slice(&self) -> AppsSlice {
        self.inner
            .lock()
            .map(|st| AppsSlice {
                device_key: st.apps_device_key.clone(),
                apps: st.apps.clone(),
                favorite_ids: st.favorite_ids.clone(),
            })
            .unwrap_or_default()
    }
}

fn dedup_remote_filename(base: &str, used: &mut BTreeSet<String>) -> String {
    if used.insert(base.to_string()) {
        return base.to_string();
    }
    let (stem, suffix) = match base.rfind('.') {
        Some(idx) if idx > 0 && base.len() - idx - 1 <= 24 => (&base[..idx], &base[idx..]),
        _ => (base, ""),
    };
    for n in 2u32..10_000 {
        let tag = format!("-{n}");
        let budget = 200usize.saturating_sub(suffix.len() + tag.len()).max(1);
        let mut trimmed = String::new();
        for ch in stem.chars() {
            if trimmed.len() + ch.len_utf8() > budget {
                break;
            }
            trimmed.push(ch);
        }
        let candidate = format!("{trimmed}{tag}{suffix}");
        if used.insert(candidate.clone()) {
            return candidate;
        }
    }
    base.to_string()
}

fn transfer_row_from_item(item: FileTransferItem) -> FileTransferSnapshotRow {
    let direction = match item.direction {
        TransferDirection::Push => "push",
        TransferDirection::Pull => "pull",
    }
    .to_string();
    let (state, failure_reason) = match item.status {
        TransferStatus::Queued => ("queued".to_string(), None),
        TransferStatus::Running => ("running".to_string(), None),
        TransferStatus::Completed => ("completed".to_string(), None),
        TransferStatus::Cancelled => ("cancelled".to_string(), None),
        TransferStatus::Failed { reason } => ("failed".to_string(), Some(reason)),
    };
    FileTransferSnapshotRow {
        id: item.id,
        direction,
        name: item.name,
        remote_folder: item.remote_folder,
        local_path: item.local_path,
        total_bytes: item.total_bytes,
        transferred_bytes: item.transferred_bytes,
        state,
        failure_reason,
    }
}

fn extract_u32(line: &str, needles: &[&str]) -> Option<u32> {
    for needle in needles {
        if let Some(idx) = line.find(needle) {
            let digits: String = line[idx + needle.len()..]
                .chars()
                .take_while(|c| c.is_ascii_digit())
                .collect();
            if let Ok(v) = digits.parse::<u32>() {
                return Some(v);
            }
        }
    }
    None
}

fn extract_quoted<'a>(line: &'a str, needles: &[&str]) -> Option<&'a str> {
    for needle in needles {
        if let Some(idx) = line.find(needle) {
            let rest = &line[idx + needle.len()..];
            if let Some(end) = rest.find('"') {
                return Some(&rest[..end]);
            }
        }
    }
    None
}
