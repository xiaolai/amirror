//! Real background ADB Pull/Push worker for `amirror-files`.
//!
//! Pull: verifies remote item with `cd -P /sdcard` containment (no symlinks), pulls to a
//! sibling temp file, tracks real byte size/progress, and commits atomically with no-overwrite.
//! Push: rejects local symlinks, verifies `/sdcard` containment & non-existence, stages in
//! `.adb-mirror-transfer-<uuid>/payload`, pushes, moves atomically via `mv -nT`, and cleans up.
//! Quit lock is strictly released on completion, error, or cancellation.

use crate::{
    commit_no_overwrite, contained_shell_args, shell_quote, stage_dir_name, valid_name,
    validate_download_manifest, FileTransferItem, FileTransferQueue, PhoneFolder,
    TransferDirection, TransferStatus,
};
use amirror_adb::{AdbClient, AdbRequest};
use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, AtomicU8, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;
use uuid::Uuid;

#[derive(Clone, Debug)]
pub struct PullJobSpec {
    pub adb_path: PathBuf,
    pub port: u16,
    pub serial: String,
    pub folder: PhoneFolder,
    pub remote_name: String,
    pub dest_path: PathBuf,
    pub case_sensitive_dest: bool,
}

#[derive(Clone, Debug)]
pub struct PushJobSpec {
    pub adb_path: PathBuf,
    pub port: u16,
    pub serial: String,
    pub folder: PhoneFolder,
    pub local_path: PathBuf,
}

const PHASE_ACTIVE: u8 = 0;
const PHASE_COMMITTING: u8 = 1;
const PHASE_CANCELLED: u8 = 2;

fn try_cancel_phase(phase: &AtomicU8) -> bool {
    phase
        .compare_exchange(PHASE_ACTIVE, PHASE_CANCELLED, Ordering::AcqRel, Ordering::Acquire)
        .is_ok()
}

fn try_begin_commit(phase: &AtomicU8) -> bool {
    phase
        .compare_exchange(PHASE_ACTIVE, PHASE_COMMITTING, Ordering::AcqRel, Ordering::Acquire)
        .is_ok()
}

#[cfg(unix)]
fn strip_trailing_slashes(p: &Path) -> PathBuf {
    use std::os::unix::ffi::OsStrExt;
    let s = p.as_os_str().as_bytes();
    let mut end = s.len();
    while end > 1 && s[end - 1] == b'/' { end -= 1; }
    PathBuf::from(std::ffi::OsStr::from_bytes(&s[..end]))
}

#[cfg(not(unix))]
fn strip_trailing_slashes(p: &Path) -> PathBuf {
    let s = p.to_string_lossy();
    let trimmed = s.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() {
        p.to_path_buf()
    } else if trimmed.len() == 2 && trimmed.ends_with(':') {
        PathBuf::from(format!("{trimmed}\\"))
    } else {
        PathBuf::from(trimmed)
    }
}

#[cfg(unix)]
fn copy_verified_regular_file(src: &Path, dst: &Path) -> Result<u64, String> {
    use std::ffi::CString;
    use std::fs::OpenOptions;
    use std::io::Read;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::OpenOptionsExt;
    use std::os::unix::io::FromRawFd;

    let c_path = CString::new(src.as_os_str().as_bytes())
        .map_err(|_| "NUL byte in local source path".to_string())?;
    let fd = unsafe { libc::open(c_path.as_ptr(), libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC) };
    if fd < 0 {
        let err = io::Error::last_os_error();
        return Err(if err.raw_os_error() == Some(libc::ELOOP) { "refusing to push symlink source".into() } else { format!("open failed: {err}") });
    }
    let mut reader = unsafe { std::fs::File::from_raw_fd(fd) };
    if !reader.metadata().map_err(|e| format!("fstat failed: {e}"))?.is_file() { return Err("local source is not a regular file".into()); }
    let mut writer = OpenOptions::new().write(true).create_new(true).mode(0o600).open(dst).map_err(|e| format!("stage create failed: {e}"))?;
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = reader.read(&mut buf).map_err(|e| format!("read failed: {e}"))?;
        if n == 0 { break; }
        io::Write::write_all(&mut writer, &buf[..n]).map_err(|e| format!("write failed: {e}"))?;
        total = total.saturating_add(n as u64);
    }
    Ok(total)
}

#[cfg(any(windows, test))]
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0000_0400;

#[cfg(any(windows, test))]
fn is_reparse_point_attr(attrs: u32) -> bool {
    attrs & FILE_ATTRIBUTE_REPARSE_POINT != 0
}

#[cfg(windows)]
fn copy_verified_regular_file(src: &Path, dst: &Path) -> Result<u64, String> {
    use std::fs::OpenOptions;
    use std::io::Read;
    use std::os::windows::fs::{MetadataExt, OpenOptionsExt};

    const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;

    let mut reader = OpenOptions::new()
        .read(true)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .open(src)
        .map_err(|e| format!("open failed: {e}"))?;
    let meta = reader.metadata().map_err(|e| format!("stat failed: {e}"))?;
    if is_reparse_point_attr(meta.file_attributes()) {
        return Err("refusing to push symlink or reparse point source".into());
    }
    if !meta.is_file() {
        return Err("local source is not a regular file".into());
    }
    let mut writer = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dst)
        .map_err(|e| format!("stage create failed: {e}"))?;
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = reader.read(&mut buf).map_err(|e| format!("read failed: {e}"))?;
        if n == 0 { break; }
        io::Write::write_all(&mut writer, &buf[..n]).map_err(|e| format!("write failed: {e}"))?;
        total = total.saturating_add(n as u64);
    }
    Ok(total)
}

fn stage_verified_regular_file(src: &Path) -> Result<(PathBuf, u64), String> {
    let stage = std::env::temp_dir().join(format!(".amirror-push-{}", Uuid::new_v4()));
    match copy_verified_regular_file(src, &stage) {
        Ok(total) => Ok((stage, total)),
        Err(e) => {
            let _ = std::fs::remove_file(&stage);
            Err(e)
        }
    }
}

fn stage_dir_recursive(
    src: &Path, dst: &Path, rel: &str, total: &mut u64, empty_dirs: &mut Vec<String>,
) -> Result<(), String> {
    let meta = std::fs::symlink_metadata(src).map_err(|e| format!("inspect dir failed: {e}"))?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err("refusing to push symlink or non-directory".to_string());
    }
    #[cfg_attr(not(unix), allow(unused_mut))]
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(dst)
        .map_err(|e| format!("create staging dir failed: {e}"))?;
    let mut had_child = false;
    for entry in std::fs::read_dir(src).map_err(|e| format!("read dir failed: {e}"))? {
        let entry = entry.map_err(|e| format!("read dir entry failed: {e}"))?;
        let path = entry.path();
        let name = entry.file_name();
        let ft = std::fs::symlink_metadata(&path).map_err(|e| format!("inspect failed: {e}"))?.file_type();
        had_child = true;
        if ft.is_symlink() {
            return Err("refusing to push symlink inside directory".to_string());
        } else if ft.is_dir() {
            let n = name.to_str().ok_or_else(|| "non-UTF8 subdir name".to_string())?;
            if !valid_name(n) { return Err("invalid subdir name".to_string()); }
            let sub_rel = if rel.is_empty() { n.to_string() } else { format!("{rel}/{n}") };
            stage_dir_recursive(&path, &dst.join(&name), &sub_rel, total, empty_dirs)?;
        } else if ft.is_file() {
            *total = total.saturating_add(copy_verified_regular_file(&path, &dst.join(&name))?);
        } else {
            return Err("unsupported entry inside pushed directory".to_string());
        }
    }
    if !had_child { empty_dirs.push(rel.to_string()); }
    Ok(())
}

fn stage_verified_dir(src: &Path) -> Result<(PathBuf, u64, Vec<String>), String> {
    let stage = std::env::temp_dir().join(format!(".amirror-push-{}", Uuid::new_v4()));
    let (mut total, mut empty_dirs) = (0u64, Vec::new());
    if let Err(e) = stage_dir_recursive(src, &stage, "", &mut total, &mut empty_dirs) {
        let _ = std::fs::remove_dir_all(&stage);
        return Err(e);
    }
    Ok((stage, total, empty_dirs))
}

enum WorkItem {
    Pull { id: String, spec: PullJobSpec, phase: Arc<AtomicU8>, active_req_id: Arc<AtomicU64> },
    Push { id: String, spec: PushJobSpec, phase: Arc<AtomicU8>, active_req_id: Arc<AtomicU64> },
}

struct JobControl {
    phase: Arc<AtomicU8>,
    active_req_id: Arc<AtomicU64>,
}

struct SharedState {
    queue: FileTransferQueue,
    controls: BTreeMap<String, JobControl>,
    /// Tracks jobs whose worker execution/cleanup has not yet exited so quit-lock stays
    /// engaged even while a cancelled transfer cleans up its staging directory.
    in_flight_jobs: BTreeSet<String>,
    /// Monotonically advances under this same lock on every queue/in-flight mutation
    /// so UI clients never pair an idle snapshot with a newer concurrent revision.
    rev: u64,
    on_change: Option<Arc<dyn Fn() + Send + Sync>>,
}

fn emit_change(shared: &Arc<Mutex<SharedState>>) {
    let cb = shared.lock().ok().and_then(|st| st.on_change.clone());
    if let Some(f) = cb {
        f();
    }
}

pub struct FileTransferWorker {
    adb: Arc<AdbClient>,
    shared: Arc<Mutex<SharedState>>,
    tx: Option<mpsc::Sender<WorkItem>>,
    thread: Option<JoinHandle<()>>,
    next_req_id: AtomicU64,
}

impl FileTransferWorker {
    pub fn new(adb: Arc<AdbClient>) -> Result<Self, String> {
        Self::new_with_callback(adb, None)
    }

    pub fn new_with_callback(
        adb: Arc<AdbClient>,
        on_change: Option<Arc<dyn Fn() + Send + Sync>>,
    ) -> Result<Self, String> {
        let shared = Arc::new(Mutex::new(SharedState {
            queue: FileTransferQueue::default(),
            controls: BTreeMap::new(),
            in_flight_jobs: BTreeSet::new(),
            rev: 0,
            on_change,
        }));
        let (tx, rx) = mpsc::channel::<WorkItem>();
        let adb_w = Arc::clone(&adb);
        let shared_w = Arc::clone(&shared);
        let thread = std::thread::Builder::new()
            .name("amirror-files-worker".to_string())
            .spawn(move || {
                while let Ok(item) = rx.recv() {
                    match item {
                        WorkItem::Pull {
                            id,
                            spec,
                            phase,
                            active_req_id,
                        } => execute_pull(&adb_w, &shared_w, &id, spec, phase, active_req_id),
                        WorkItem::Push {
                            id,
                            spec,
                            phase,
                            active_req_id,
                        } => execute_push(&adb_w, &shared_w, &id, spec, phase, active_req_id),
                    }
                }
            })
            .map_err(|e| format!("failed to spawn files worker: {e}"))?;
        Ok(Self {
            adb,
            shared,
            tx: Some(tx),
            thread: Some(thread),
            next_req_id: AtomicU64::new(900_000_001),
        })
    }

    pub fn enqueue_pull(&self, spec: PullJobSpec) -> Result<String, String> {
        self.enqueue_pull_with_rev(spec).map(|(id, _, _)| id)
    }

    pub fn enqueue_pull_with_rev(&self, spec: PullJobSpec) -> Result<(String, u64, bool), String> {
        if !spec.folder.is_valid() { return Err("invalid remote folder".into()); }
        if !valid_name(&spec.remote_name) { return Err("invalid remote file name".into()); }
        let Some(parent) = spec.dest_path.parent() else { return Err("destination path must have a parent directory".into()); };
        if !parent.is_dir() { return Err("destination parent directory does not exist".into()); }
        let (id, phase, active_req_id) = (Uuid::new_v4().to_string(), Arc::new(AtomicU8::new(PHASE_ACTIVE)), Arc::new(AtomicU64::new(0)));
        active_req_id.store(self.next_req_id.fetch_add(10, Ordering::Relaxed), Ordering::Release);
        let (rev, locked) = {
            let mut st = self.shared.lock().map_err(|_| "files state poisoned".to_string())?;
            st.queue.enqueue(id.clone(), TransferDirection::Pull, spec.remote_name.clone(), spec.folder.path(), spec.dest_path.to_string_lossy().into_owned(), 0)?;
            st.in_flight_jobs.insert(id.clone());
            st.controls.insert(id.clone(), JobControl { phase: Arc::clone(&phase), active_req_id: Arc::clone(&active_req_id) });
            st.rev = st.rev.saturating_add(1);
            (st.rev, st.queue.is_quit_locked() || !st.in_flight_jobs.is_empty())
        };
        let tx = self.tx.as_ref().ok_or_else(|| "files worker stopped".to_string())?;
        if tx
            .send(WorkItem::Pull {
                id: id.clone(),
                spec,
                phase,
                active_req_id,
            })
            .is_err()
        {
            finish_job(&self.shared, &id, TransferStatus::Failed { reason: "worker stopped".into() });
            return Err("files worker stopped".to_string());
        }
        emit_change(&self.shared);
        Ok((id, rev, locked))
    }

    pub fn enqueue_push(&self, spec: PushJobSpec) -> Result<String, String> {
        self.enqueue_push_with_rev(spec).map(|(id, _, _)| id)
    }

    pub fn enqueue_push_with_rev(&self, mut spec: PushJobSpec) -> Result<(String, u64, bool), String> {
        if !spec.folder.is_valid() { return Err("invalid remote folder".into()); }
        spec.local_path = strip_trailing_slashes(&spec.local_path);
        let meta = std::fs::symlink_metadata(&spec.local_path).map_err(|e| format!("cannot inspect local file: {e}"))?;
        if meta.file_type().is_symlink() || (!meta.is_file() && !meta.is_dir()) {
            return Err("only regular local files and directories can be pushed".into());
        }
        let name = spec.local_path.file_name().and_then(|s| s.to_str()).ok_or_else(|| "invalid local filename".to_string())?.to_string();
        if !valid_name(&name) { return Err("invalid local filename".into()); }
        let total_bytes = if meta.is_file() { meta.len() } else { 0 };
        let (id, phase, active_req_id) = (Uuid::new_v4().to_string(), Arc::new(AtomicU8::new(PHASE_ACTIVE)), Arc::new(AtomicU64::new(0)));
        active_req_id.store(self.next_req_id.fetch_add(10, Ordering::Relaxed), Ordering::Release);
        let (rev, locked) = {
            let mut st = self.shared.lock().map_err(|_| "files state poisoned".to_string())?;
            st.queue.enqueue(id.clone(), TransferDirection::Push, name, spec.folder.path(), spec.local_path.to_string_lossy().into_owned(), total_bytes)?;
            st.in_flight_jobs.insert(id.clone());
            st.controls.insert(id.clone(), JobControl { phase: Arc::clone(&phase), active_req_id: Arc::clone(&active_req_id) });
            st.rev = st.rev.saturating_add(1);
            (st.rev, st.queue.is_quit_locked() || !st.in_flight_jobs.is_empty())
        };
        let tx = self.tx.as_ref().ok_or_else(|| "files worker stopped".to_string())?;
        if tx.send(WorkItem::Push { id: id.clone(), spec, phase, active_req_id }).is_err() {
            finish_job(&self.shared, &id, TransferStatus::Failed { reason: "worker stopped".into() });
            return Err("files worker stopped".into());
        }
        emit_change(&self.shared);
        Ok((id, rev, locked))
    }

    pub fn cancel(&self, id: &str) -> bool {
        self.cancel_with_rev(id).0
    }

    pub fn cancel_with_rev(&self, id: &str) -> (bool, u64, bool) {
        let res = self.shared.lock().ok().map(|mut st| {
            let mut cancelled = false;
            let mut req_id = 0u64;
            if let Some(c) = st.controls.get(id) {
                if try_cancel_phase(&c.phase) {
                    req_id = c.active_req_id.load(Ordering::Acquire);
                    cancelled = st.queue.cancel(id);
                    if cancelled {
                        st.rev = st.rev.saturating_add(1);
                    }
                }
            }
            let locked = st.queue.is_quit_locked() || !st.in_flight_jobs.is_empty();
            (cancelled, req_id, st.rev, locked)
        });
        if let Some((cancelled, req_id, rev, locked)) = res {
            if req_id > 0 {
                let _ = self.adb.cancel_request(req_id);
            }
            if cancelled {
                emit_change(&self.shared);
            }
            (cancelled, rev, locked)
        } else {
            (false, 0, false)
        }
    }

    pub fn status(&self, id: &str) -> Option<FileTransferItem> {
        self.status_with_rev(id).2
    }

    pub fn status_with_rev(&self, id: &str) -> (u64, bool, Option<FileTransferItem>) {
        self.shared
            .lock()
            .map(|st| {
                (
                    st.rev,
                    st.queue.is_quit_locked() || !st.in_flight_jobs.is_empty(),
                    st.queue.get(id).cloned(),
                )
            })
            .unwrap_or((0, false, None))
    }

    pub fn snapshot(&self) -> (bool, Vec<FileTransferItem>) {
        let (_, locked, items) = self.snapshot_with_rev();
        (locked, items)
    }

    pub fn snapshot_with_rev(&self) -> (u64, bool, Vec<FileTransferItem>) {
        self.shared
            .lock()
            .map(|st| {
                (
                    st.rev,
                    st.queue.is_quit_locked() || !st.in_flight_jobs.is_empty(),
                    st.queue.items().to_vec(),
                )
            })
            .unwrap_or((0, false, Vec::new()))
    }

    pub fn is_quit_locked(&self) -> bool {
        self.quit_locked_with_rev().1
    }

    pub fn quit_locked_with_rev(&self) -> (u64, bool) {
        self.shared
            .lock()
            .map(|st| {
                (
                    st.rev,
                    st.queue.is_quit_locked() || !st.in_flight_jobs.is_empty(),
                )
            })
            .unwrap_or((0, false))
    }
}

impl Drop for FileTransferWorker {
    fn drop(&mut self) {
        self.tx.take();
        if let Ok(st) = self.shared.lock() {
            for ctrl in st.controls.values() {
                if !try_cancel_phase(&ctrl.phase) {
                    continue;
                }
                let rid = ctrl.active_req_id.load(Ordering::Acquire);
                if rid > 0 {
                    let _ = self.adb.cancel_request(rid);
                }
            }
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

fn finish_job(shared: &Arc<Mutex<SharedState>>, id: &str, status: TransferStatus) {
    let cb = if let Ok(mut st) = shared.lock() {
        st.controls.remove(id);
        st.in_flight_jobs.remove(id);
        st.queue.finish(id, status);
        st.rev = st.rev.saturating_add(1);
        st.on_change.clone()
    } else {
        None
    };
    if let Some(f) = cb {
        f();
    }
}

struct AdbTarget<'a> {
    adb: &'a AdbClient,
    adb_path: &'a Path,
    port: u16,
    serial: &'a str,
    active_req_id: &'a Arc<AtomicU64>,
}

fn run_tracked_adb_step(
    target: &AdbTarget<'_>,
    req_id: u64,
    args: Vec<String>,
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    target.active_req_id.store(req_id, Ordering::Release);
    run_adb_step(target.adb, target.adb_path, target.port, target.serial, req_id, args, timeout)
}

fn run_adb_step(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    req_id: u64,
    args: Vec<String>,
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    let mut full = vec!["-s".to_string(), serial.to_string()];
    full.extend(args);
    let resp = adb.exec_blocking_with_id(
        req_id,
        &AdbRequest {
            adb_path: adb_path.to_path_buf(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args: full,
            stdin_data: None,
            timeout,
            max_output_bytes: 16 * 1024 * 1024,
        },
    );
    if resp.cancelled {
        return Err("cancelled".to_string());
    }
    if resp.timed_out {
        return Err("ADB transfer timed out".to_string());
    }
    if resp.stdout_truncated || resp.stderr_truncated {
        return Err("phone returned more output than could be safely verified".to_string());
    }
    if resp.status != Some(0) {
        let msg = resp.combined_lossy().trim().to_string();
        return Err(if msg.is_empty() {
            "file transfer interrupted".to_string()
        } else {
            msg
        });
    }
    Ok(resp.stdout)
}

fn execute_pull(
    adb: &AdbClient,
    shared: &Arc<Mutex<SharedState>>,
    id: &str,
    spec: PullJobSpec,
    phase: Arc<AtomicU8>,
    active_req_id: Arc<AtomicU64>,
) {
    if phase.load(Ordering::Acquire) == PHASE_CANCELLED {
        finish_job(shared, id, TransferStatus::Cancelled);
        return;
    }
    if let Ok(mut st) = shared.lock() {
        st.queue.mark_running(id);
    }
    emit_change(shared);
    let res = (|| -> Result<(), String> {
        let base_req = active_req_id.load(Ordering::Acquire);
        let target = AdbTarget {
            adb,
            adb_path: &spec.adb_path,
            port: spec.port,
            serial: &spec.serial,
            active_req_id: &active_req_id,
        };
        let src_q = shell_quote(&format!("./{}", spec.remote_name));
        let verify_script = format!(
            "[ ! -L {src_q} ] && {{ [ -f {src_q} ] || [ -d {src_q} ]; }} || {{ echo 'Item unavailable or symlink.' >&2; exit 1; }}\n\
             if [ -d {src_q} ]; then\n\
               find {src_q} ! -type f ! -type d -print0 || exit 1\n\
               printf '\\0'\n\
               find {src_q} -mindepth 1 -print0 || exit 1\n\
             else\n\
               printf '\\0'\n\
             fi"
        );
        let verify_args = contained_shell_args(&spec.folder, &verify_script)?;
        let manifest = run_tracked_adb_step(&target, base_req, verify_args, Duration::from_secs(30))?;
        validate_download_manifest(&manifest, &spec.remote_name, spec.case_sensitive_dest)?;
        if phase.load(Ordering::Acquire) == PHASE_CANCELLED {
            return Err("cancelled".to_string());
        }

        // Best-effort remote byte size query before pull.
        let stat_script = format!("stat -c %s {src_q} 2>/dev/null || echo 0");
        if let Ok(stat_args) = contained_shell_args(&spec.folder, &stat_script) {
            if let Ok(out) = run_tracked_adb_step(&target, base_req + 1, stat_args, Duration::from_secs(10)) {
                if let Ok(bytes) = String::from_utf8_lossy(&out).trim().parse::<u64>() {
                    if bytes > 0 {
                        if let Ok(mut st) = shared.lock() {
                            st.queue.update_progress(id, 0, Some(bytes));
                        }
                        emit_change(shared);
                    }
                }
            }
        }

        let parent = spec
            .dest_path
            .parent()
            .ok_or_else(|| "destination has no parent".to_string())?;
        let stage = parent.join(stage_dir_name(None));
        if phase.load(Ordering::Acquire) == PHASE_CANCELLED {
            return Err("cancelled".to_string());
        }
        let remote_full = format!("{}/{}", spec.folder.path(), spec.remote_name);
        let pull_res = run_tracked_adb_step(
            &target,
            base_req + 2,
            vec!["pull".to_string(), remote_full, stage.to_string_lossy().into_owned()],
            Duration::from_secs(3600),
        );
        if let Err(e) = pull_res {
            let _ = std::fs::remove_file(&stage);
            let _ = std::fs::remove_dir_all(&stage);
            return Err(e);
        }
        // Atomically transition Active -> Committing; if cancel() won, never rename!
        if !try_begin_commit(&phase) {
            let _ = std::fs::remove_file(&stage);
            let _ = std::fs::remove_dir_all(&stage);
            return Err("cancelled".to_string());
        }
        let pulled_bytes = std::fs::metadata(&stage).map(|m| m.len()).unwrap_or(0);
        if let Ok(mut st) = shared.lock() {
            st.queue.update_progress(id, pulled_bytes, Some(pulled_bytes));
        }
        emit_change(shared);
        if let Err(err) = commit_no_overwrite(&stage, &spec.dest_path) {
            let _ = std::fs::remove_file(&stage);
            let _ = std::fs::remove_dir_all(&stage);
            return Err(if err.kind() == io::ErrorKind::AlreadyExists {
                "destination already exists".to_string()
            } else {
                format!("atomic commit failed: {err}")
            });
        }
        Ok(())
    })();

    match res {
        Ok(()) => finish_job(shared, id, TransferStatus::Completed),
        Err(reason)
            if phase.load(Ordering::Acquire) == PHASE_CANCELLED || reason == "cancelled" =>
        {
            finish_job(shared, id, TransferStatus::Cancelled);
        }
        Err(reason) => finish_job(shared, id, TransferStatus::Failed { reason }),
    }
}

fn execute_push(
    adb: &AdbClient,
    shared: &Arc<Mutex<SharedState>>,
    id: &str,
    spec: PushJobSpec,
    phase: Arc<AtomicU8>,
    active_req_id: Arc<AtomicU64>,
) {
    if phase.load(Ordering::Acquire) == PHASE_CANCELLED {
        finish_job(shared, id, TransferStatus::Cancelled);
        return;
    }
    if let Ok(mut st) = shared.lock() {
        st.queue.mark_running(id);
    }
    emit_change(shared);
    let stage = stage_dir_name(Uuid::parse_str(id).ok());
    let base_req = active_req_id.load(Ordering::Acquire);
    let target = AdbTarget {
        adb,
        adb_path: &spec.adb_path,
        port: spec.port,
        serial: &spec.serial,
        active_req_id: &active_req_id,
    };
    let res = (|| -> Result<(), String> {
        // Re-verify local source with trailing slashes stripped + O_NOFOLLOW/fstat.
        let local_path = strip_trailing_slashes(&spec.local_path);
        let src_meta = std::fs::symlink_metadata(&local_path)
            .map_err(|e| format!("cannot inspect local source: {e}"))?;
        if src_meta.file_type().is_symlink() {
            return Err("refusing to push symlink source".to_string());
        }
        let (staged_local, is_dir_stage, bytes, empty_dirs) = if src_meta.is_file() {
            let (tmp, b) = stage_verified_regular_file(&local_path)?;
            (tmp, false, b, Vec::new())
        } else if src_meta.is_dir() {
            let (tmp, b, empties) = stage_verified_dir(&local_path)?;
            (tmp, true, b, empties)
        } else {
            return Err("local source is not a regular file or directory".to_string());
        };
        if let Ok(mut st) = shared.lock() {
            st.queue.update_progress(id, 0, Some(bytes));
        }
        emit_change(shared);
        struct TmpCleanup(PathBuf, bool);
        impl Drop for TmpCleanup {
            fn drop(&mut self) {
                let _ = if self.1 {
                    std::fs::remove_dir_all(&self.0)
                } else {
                    std::fs::remove_file(&self.0)
                };
            }
        }
        let _tmp_guard = TmpCleanup(staged_local.clone(), is_dir_stage);
        let push_src = staged_local.as_path();

        let name = spec
            .local_path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| "invalid local filename".to_string())?;
        let dest_q = shell_quote(&format!("./{name}"));
        let check = format!(
            "[ ! -e {dest_q} ] && [ ! -L {dest_q} ] || {{ echo 'Item already exists on phone.' >&2; exit 1; }}"
        );
        let mk_args = contained_shell_args(&spec.folder, &format!("{check}\nrm -rf ./{stage} && mkdir ./{stage}"))?;
        run_tracked_adb_step(&target, base_req, mk_args, Duration::from_secs(15))?;
        if phase.load(Ordering::Acquire) == PHASE_CANCELLED {
            return Err("cancelled".to_string());
        }
        let remote_stage_payload = format!("{}/{stage}/payload", spec.folder.path());
        run_tracked_adb_step(
            &target,
            base_req + 1,
            vec!["push".to_string(), push_src.to_string_lossy().into_owned(), remote_stage_payload],
            Duration::from_secs(3600),
        )?;
        // Real `adb push` omits empty directories; explicitly recreate them before `mv -nT`.
        if !empty_dirs.is_empty() {
            let mk = empty_dirs.iter().map(|r| {
                let target_rel = if r.is_empty() {
                    format!("./{stage}/payload")
                } else {
                    format!("./{stage}/payload/{r}")
                };
                format!("mkdir -p {}", shell_quote(&target_rel))
            }).collect::<Vec<_>>().join(" && ");
            run_tracked_adb_step(&target, base_req + 5, contained_shell_args(&spec.folder, &mk)?, Duration::from_secs(30))?;
        }
        // Atomic CAS Active -> Committing; if cancel() won, skip `mv -nT` and clean staging.
        if !try_begin_commit(&phase) {
            return Err("cancelled".to_string());
        }
        let commit_script = format!(
            "{check}\nmv -nT ./{stage}/payload {dest_q} && [ ! -e ./{stage}/payload ]"
        );
        let commit_args = contained_shell_args(&spec.folder, &commit_script)?;
        run_tracked_adb_step(&target, base_req + 2, commit_args, Duration::from_secs(30))?;
        if let Ok(rm_args) = contained_shell_args(&spec.folder, &format!("rmdir ./{stage}")) {
            let _ = run_tracked_adb_step(&target, base_req + 3, rm_args, Duration::from_secs(10));
        }
        Ok(())
    })();

    if res.is_err() {
        if let Ok(clean_args) = contained_shell_args(&spec.folder, &format!("rm -rf ./{stage}")) {
            let _ = run_tracked_adb_step(&target, base_req + 4, clean_args, Duration::from_secs(10));
        }
    }

    match res {
        Ok(()) => finish_job(shared, id, TransferStatus::Completed),
        Err(reason)
            if phase.load(Ordering::Acquire) != PHASE_COMMITTING
                && (phase.load(Ordering::Acquire) == PHASE_CANCELLED || reason == "cancelled") =>
        {
            finish_job(shared, id, TransferStatus::Cancelled);
        }
        Err(reason) => finish_job(shared, id, TransferStatus::Failed { reason }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;

    #[cfg(unix)]
    fn wait_terminal(worker: &FileTransferWorker, id: &str) -> FileTransferItem {
        for _ in 0..200 {
            let item = worker.status(id).expect("job exists");
            if item.status.is_terminal() {
                return item;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!("job {id} did not reach terminal state");
    }

    #[cfg(unix)]
    fn write_fake_adb(dir: &Path, sdcard: &Path) -> PathBuf {
        // Shim Android toybox `mv -nT` so the fake-adb shell test runs identically on macOS BSD mv.
        let shim_dir = dir.join("android-bin");
        std::fs::create_dir_all(&shim_dir).unwrap();
        let mv_shim = shim_dir.join("mv");
        std::fs::write(
            &mv_shim,
            r#"#!/bin/sh
if [ "$1" = "-nT" ] && [ $# -eq 3 ]; then
  [ ! -e "$3" ] && [ ! -L "$3" ] || { echo 'destination exists' >&2; exit 1; }
  exec "$REAL_MV" -n "$2" "$3"
fi
exec "$REAL_MV" "$@"
"#,
        )
        .unwrap();
        let mut mv_perms = std::fs::metadata(&mv_shim).unwrap().permissions();
        mv_perms.set_mode(0o755);
        std::fs::set_permissions(&mv_shim, mv_perms).unwrap();

        let p = dir.join("fake-adb.sh");
        let script = format!(
            r#"#!/bin/sh
# Strip optional -H <h> -P <p> -s <s>
while [ $# -gt 0 ]; do
  case "$1" in
    -H|-P|-s) shift 2 ;;
    *) break ;;
  esac
done
cmd="$1"; shift
case "$cmd" in
  shell)
    [ "$1" = "-T" ] && shift
    REAL_MV=$(command -v mv)
    export REAL_MV
    PATH="{shim_dir}:$PATH"
    export PATH
    body=$(printf '%s' "$1" | sed "s|/sdcard|{sdcard}|g")
    printf '%s\n' "$body" >> "{sdcard}/../adb-shell.log"
    sh -c "$body"
    ;;
  pull)
    src=$(printf '%s' "$1" | sed "s|/sdcard|{sdcard}|g")
    dst="$2"
    cp "$src" "$dst"
    ;;
  push)
    src="$1"
    dst=$(printf '%s' "$2" | sed "s|/sdcard|{sdcard}|g")
    mkdir -p "$(dirname "$dst")"
    cp -R "$src" "$dst"
    if [ -d "$dst" ]; then find "$dst" -type d -empty -delete; fi
    ;;
  *) exit 1 ;;
esac
"#,
            shim_dir = shim_dir.display(),
            sdcard = sdcard.display()
        );
        std::fs::write(&p, script).unwrap();
        let mut perms = std::fs::metadata(&p).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&p, perms).unwrap();
        p
    }

    #[cfg(unix)]
    #[test]
    fn worker_executes_pull_push_no_overwrite_and_rejects_symlink_escape() {
        let root = std::env::temp_dir().join(format!("amirror-files-worker-{}", Uuid::new_v4()));
        let sdcard = root.join("sdcard");
        let dl = sdcard.join("Download");
        let host = root.join("host");
        let outside = root.join("outside.txt");
        std::fs::create_dir_all(&dl).unwrap();
        std::fs::create_dir_all(&host).unwrap();
        std::fs::write(dl.join("hello.txt"), b"from-android-12345").unwrap();
        std::fs::write(&outside, b"secret-outside").unwrap();
        std::os::unix::fs::symlink(&outside, dl.join("escape_link")).unwrap();
        let adb_path = write_fake_adb(&root, &sdcard);

        let adb = Arc::new(AdbClient::new().expect("adb client"));
        let worker = FileTransferWorker::new(adb).expect("worker");

        // 1. Pull completes to real bytes and releases quit-lock.
        let dest = host.join("hello.txt");
        let pull_id = worker
            .enqueue_pull(PullJobSpec {
                adb_path: adb_path.clone(),
                port: 5037,
                serial: "FAKE".into(),
                folder: PhoneFolder::downloads(),
                remote_name: "hello.txt".into(),
                dest_path: dest.clone(),
                case_sensitive_dest: false,
            })
            .unwrap();
        let done = wait_terminal(&worker, &pull_id);
        assert_eq!(done.status, TransferStatus::Completed);
        assert_eq!(done.transferred_bytes, 18);
        assert_eq!(std::fs::read(&dest).unwrap(), b"from-android-12345");
        assert!(!worker.is_quit_locked());

        // 2. Pull collision preserves existing destination and releases quit-lock.
        std::fs::write(&dest, b"keep-local").unwrap();
        let coll_id = worker
            .enqueue_pull(PullJobSpec {
                adb_path: adb_path.clone(),
                port: 5037,
                serial: "FAKE".into(),
                folder: PhoneFolder::downloads(),
                remote_name: "hello.txt".into(),
                dest_path: dest.clone(),
                case_sensitive_dest: false,
            })
            .unwrap();
        let coll = wait_terminal(&worker, &coll_id);
        assert!(matches!(coll.status, TransferStatus::Failed { .. }));
        assert_eq!(std::fs::read(&dest).unwrap(), b"keep-local");
        assert!(!worker.is_quit_locked());

        // 3. Remote symlink rejected on Pull.
        let sym_id = worker
            .enqueue_pull(PullJobSpec {
                adb_path: adb_path.clone(),
                port: 5037,
                serial: "FAKE".into(),
                folder: PhoneFolder::downloads(),
                remote_name: "escape_link".into(),
                dest_path: host.join("escaped.txt"),
                case_sensitive_dest: false,
            })
            .unwrap();
        let sym = wait_terminal(&worker, &sym_id);
        assert!(matches!(sym.status, TransferStatus::Failed { .. }));
        assert!(!host.join("escaped.txt").exists());
        assert!(!worker.is_quit_locked());

        // 4. Push uploads real file to /sdcard/Download and rejects local symlink.
        let local_src = host.join("upload.bin");
        std::fs::write(&local_src, b"to-android").unwrap();
        let push_id = worker
            .enqueue_push(PushJobSpec {
                adb_path: adb_path.clone(),
                port: 5037,
                serial: "FAKE".into(),
                folder: PhoneFolder::downloads(),
                local_path: local_src,
            })
            .unwrap();
        let push_done = wait_terminal(&worker, &push_id);
        assert_eq!(push_done.status, TransferStatus::Completed);
        assert_eq!(std::fs::read(dl.join("upload.bin")).unwrap(), b"to-android");
        assert!(!worker.is_quit_locked());

        let local_link = host.join("sym_upload");
        std::os::unix::fs::symlink(&outside, &local_link).unwrap();
        assert!(worker
            .enqueue_push(PushJobSpec {
                adb_path: adb_path.clone(),
                port: 5037,
                serial: "FAKE".into(),
                folder: PhoneFolder::downloads(),
                local_path: local_link,
            })
            .is_err());

        // 5. In-flight Pull cancellation kills the active ADB request promptly and releases quit-lock.
        let slow_adb = root.join("slow-adb.sh");
        std::fs::write(
            &slow_adb,
            format!(
                r#"#!/bin/sh
while [ $# -gt 0 ]; do case "$1" in -H|-P|-s) shift 2 ;; *) break ;; esac; done
cmd="$1"; shift
case "$cmd" in
  shell)
    [ "$1" = "-T" ] && shift
    body=$(printf '%s' "$1" | sed "s|/sdcard|{sdcard}|g")
    sh -c "$body"
    ;;
  pull)
    sleep 10
    ;;
  *) exit 1 ;;
esac
"#,
                sdcard = sdcard.display()
            ),
        )
        .unwrap();
        let mut perms = std::fs::metadata(&slow_adb).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&slow_adb, perms).unwrap();

        let slow_id = worker
            .enqueue_pull(PullJobSpec {
                adb_path: slow_adb,
                port: 5037,
                serial: "FAKE".into(),
                folder: PhoneFolder::downloads(),
                remote_name: "hello.txt".into(),
                dest_path: host.join("cancelled.txt"),
                case_sensitive_dest: false,
            })
            .unwrap();
        std::thread::sleep(Duration::from_millis(120));
        assert!(worker.is_quit_locked());
        assert!(worker.cancel(&slow_id));
        let start_cancel = std::time::Instant::now();
        let c_done = wait_terminal(&worker, &slow_id);
        assert!(start_cancel.elapsed() < Duration::from_secs(3));
        assert_eq!(c_done.status, TransferStatus::Cancelled);
        // Poll briefly for worker teardown to release in_flight_jobs quit-lock.
        for _ in 0..50 {
            if !worker.is_quit_locked() {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(!worker.is_quit_locked());
        assert!(!host.join("cancelled.txt").exists());

        // 6. Push source swapped to symlink before execution is blocked via O_NOFOLLOW.
        let swap_path = host.join("swap_me.txt");
        std::fs::write(&swap_path, b"benign").unwrap();
        let (hold_tx, _hold_rx) = std::sync::mpsc::channel::<()>();
        drop(hold_tx);
        let blocked_id = Uuid::new_v4().to_string();
        let swap_phase = Arc::new(AtomicU8::new(PHASE_ACTIVE));
        let swap_req = Arc::new(AtomicU64::new(999_001));
        worker.shared.lock().unwrap().queue.enqueue(
            blocked_id.clone(),
            TransferDirection::Push,
            "swap_me.txt".into(),
            PhoneFolder::downloads().path(),
            swap_path.to_string_lossy().into_owned(),
            6,
        ).unwrap();
        // Swap regular file -> symlink pointing to outside secret before execute_push runs.
        std::fs::remove_file(&swap_path).unwrap();
        std::os::unix::fs::symlink(&outside, &swap_path).unwrap();
        execute_push(
            &worker.adb,
            &worker.shared,
            &blocked_id,
            PushJobSpec {
                adb_path: root.join("fake-adb.sh"),
                port: 5037,
                serial: "FAKE".into(),
                folder: PhoneFolder::downloads(),
                local_path: swap_path,
            },
            swap_phase,
            swap_req,
        );
        let swap_res = worker.status(&blocked_id).unwrap();
        assert!(matches!(swap_res.status, TransferStatus::Failed { .. }));
        assert!(!dl.join("swap_me.txt").exists());

        // 7. Atomic cancel/commit exclusivity.
        let p1 = AtomicU8::new(PHASE_ACTIVE);
        assert!(try_begin_commit(&p1));
        assert!(!try_cancel_phase(&p1));
        let p2 = AtomicU8::new(PHASE_ACTIVE);
        assert!(try_cancel_phase(&p2));
        assert!(!try_begin_commit(&p2));

        // 8. Dir push preserves empty subdir and rejects nested symlink.
        let dir_ok = host.join("dir_ok");
        std::fs::create_dir_all(dir_ok.join("empty_sub")).unwrap();
        std::fs::write(dir_ok.join("note.txt"), b"ok-dir").unwrap();
        let d_id = worker.enqueue_push(PushJobSpec {
            adb_path: adb_path.clone(), port: 5037, serial: "FAKE".into(),
            folder: PhoneFolder::downloads(), local_path: dir_ok,
        }).unwrap();
        assert_eq!(wait_terminal(&worker, &d_id).status, TransferStatus::Completed);
        assert!(dl.join("dir_ok/empty_sub").is_dir());
        assert_eq!(std::fs::read(dl.join("dir_ok/note.txt")).unwrap(), b"ok-dir");
        let shell_log = std::fs::read_to_string(root.join("adb-shell.log")).unwrap_or_default();
        assert!(shell_log.contains("mkdir -p") && shell_log.contains("/payload/empty_sub'"));

        let dir_link = host.join("link_to_dir");
        std::os::unix::fs::symlink(dl.join("dir_ok"), &dir_link).unwrap();
        let slash_link = PathBuf::from(format!("{}/", dir_link.display()));
        assert!(worker.enqueue_push(PushJobSpec {
            adb_path: adb_path.clone(), port: 5037, serial: "FAKE".into(),
            folder: PhoneFolder::downloads(), local_path: slash_link,
        }).is_err());

        let dir_bad = host.join("dir_bad");
        std::fs::create_dir_all(dir_bad.join("sub")).unwrap();
        std::os::unix::fs::symlink(&outside, dir_bad.join("sub/leak")).unwrap();
        let db_id = worker.enqueue_push(PushJobSpec {
            adb_path, port: 5037, serial: "FAKE".into(),
            folder: PhoneFolder::downloads(), local_path: dir_bad,
        }).unwrap();
        assert!(matches!(wait_terminal(&worker, &db_id).status, TransferStatus::Failed { .. }));
        assert!(!dl.join("dir_bad").exists());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn windows_reparse_point_attr_check() {
        assert!(is_reparse_point_attr(FILE_ATTRIBUTE_REPARSE_POINT));
        assert!(is_reparse_point_attr(0x0000_0420));
        assert!(!is_reparse_point_attr(0x0000_0080));
    }

    #[cfg(windows)]
    #[test]
    #[ignore = "requires Windows symlink privilege (Developer Mode or elevated shell)"]
    fn windows_rejects_symlink_file_via_open_reparse_point() {
        let tmp = std::env::temp_dir().join(format!("amirror-rp-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();
        let target = tmp.join("real.txt");
        let link = tmp.join("link.txt");
        let dst = tmp.join("out.txt");
        std::fs::write(&target, b"secret").unwrap();
        std::os::windows::fs::symlink_file(&target, &link)
            .expect("create symlink_file (enable Developer Mode or run elevated)");
        let err = copy_verified_regular_file(&link, &dst).unwrap_err();
        assert!(err.contains("reparse point") || err.contains("symlink"), "got: {err}");
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
