//! Sole `adb` subprocess runner and actor (`amirror-adb`).
//!
//! Eliminates Porthole H1 (>64 KB pipe deadlock) and H2 (unbounded hang) by construction:
//! - Concurrent stdout + stderr drain to EOF *before* `child.wait()`
//! - Mandatory `Duration` deadline (`wait-for-device` clamped <= 15s) + `kill_on_drop(true)`
//! - Per-pipe `F_SETNOSIGPIPE` (macOS/BSD) / scoped blocked `SIGPIPE` (Linux) preventing exit 141
//! - Request-id cancellation killing in-flight children immediately (zero race with early cancel)
//! - Sanitized environment (strips `ADB_SERVER_SOCKET`, `ANDROID_ADB_SERVER_*`, `ADB_TRACE`, `DYLD_*`)
//! - Optional loopback pinning (`-H 127.0.0.1 -P <port>`)
//! - `track-devices -l` stream loop clearing `last_snapshot` on EOF/error, recycling on bad hex,
//!   and re-resolving ADB port on every reconnect iteration
//! - Pairing secrets passed strictly via stdin (never argv)
//! - Persistent `PropertyConnection` probe, mDNS GUID matching, USB->Wi-Fi switch with `adb usb` rollback
//! - SCID-scoped stale reverse cleanup (`localabstract:scrcpy_am_<scid>`, incl. `UsbFfs`)

pub mod parsers;
pub use parsers::{
    classify_adb_connect_output, is_adb_pair_output_success, normalize_wifi_adb_endpoint,
    normalize_wifi_adb_endpoint_opts, parse_adb_devices, parse_battery_dumpsys,
    parse_remote_submix_audio_state, validate_adb_serial_arg, validate_handoff_url,
    validate_pairing_code, validate_pairing_code_opts, AdbDeviceRow, BatteryInfo,
    RemoteSubmixAudioState, WifiConnectResult, WifiConnectStatus, DEFAULT_WIFI_ADB_PORT,
    KEYCODE_VOLUME_MUTE, REMOTE_SUBMIX_LOW_VOLUME_LEGACY_WARNING, REMOTE_SUBMIX_LOW_VOLUME_WARNING,
    REMOTE_SUBMIX_ZERO_VOLUME_WARNING, UNAUTHORIZED_BANNER_MESSAGE,
};

use amirror_proto::reverse::stale_am_reverses;
use amirror_proto::route::select_wlan_route_ip;
use amirror_proto::track::{TrackFrameEvent, TrackFrameParser};
use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::{mpsc, watch, Mutex, Notify};

pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(15);
pub const MAX_WAIT_FOR_DEVICE_TIMEOUT: Duration = Duration::from_secs(15);
pub const DEFAULT_MAX_OUTPUT_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_TRACK_BACKOFF_SECS: u64 = 15;

#[cfg(unix)]
fn disable_sigpipe_on_fd(fd: std::os::unix::io::RawFd) {
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    {
        // Prevent SIGPIPE from killing hosts whose SIGPIPE disposition is SIG_DFL.
        unsafe {
            let _ = libc::fcntl(fd, libc::F_SETNOSIGPIPE, 1);
        }
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "freebsd")))]
    {
        let _ = fd;
    }
}

async fn write_pipe_no_sigpipe(pipe: &mut ChildStdin, data: &[u8]) -> io::Result<()> {
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    {
        use std::os::unix::io::AsRawFd;
        disable_sigpipe_on_fd(pipe.as_raw_fd());
        pipe.write_all(data).await?;
        let _ = pipe.flush().await;
        Ok(())
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::io::{AsRawFd, FromRawFd, OwnedFd};
        use tokio::io::unix::AsyncFd;

        // RAII guard masking SIGPIPE strictly around synchronous non-blocking write(2) calls
        // (never held across `.await`).
        struct SigpipeGuard {
            set: libc::sigset_t,
            old: libc::sigset_t,
            blocked: bool,
        }
        impl SigpipeGuard {
            fn block() -> Self {
                let mut set: libc::sigset_t = unsafe { std::mem::zeroed() };
                let mut old: libc::sigset_t = unsafe { std::mem::zeroed() };
                let blocked = unsafe {
                    libc::sigemptyset(&mut set);
                    libc::sigaddset(&mut set, libc::SIGPIPE);
                    libc::pthread_sigmask(libc::SIG_BLOCK, &set, &mut old) == 0
                };
                Self { set, old, blocked }
            }
        }
        impl Drop for SigpipeGuard {
            fn drop(&mut self) {
                if self.blocked {
                    unsafe {
                        let ts = libc::timespec {
                            tv_sec: 0,
                            tv_nsec: 0,
                        };
                        let _ = libc::sigtimedwait(&self.set, std::ptr::null_mut(), &ts);
                        let _ = libc::pthread_sigmask(
                            libc::SIG_SETMASK,
                            &self.old,
                            std::ptr::null_mut(),
                        );
                    }
                }
            }
        }

        let dup_fd = unsafe { libc::fcntl(pipe.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 3) };
        if dup_fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let owned = unsafe { OwnedFd::from_raw_fd(dup_fd) };
        let flags = unsafe { libc::fcntl(owned.as_raw_fd(), libc::F_GETFL) };
        if flags >= 0 {
            let _ = unsafe {
                libc::fcntl(owned.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK)
            };
        }
        let async_fd =
            unsafe { AsyncFd::register_with_interest(owned, tokio::io::Interest::WRITABLE) }?;
        let mut offset = 0;
        while offset < data.len() {
            let mut ready = async_fd.writable().await?;
            match ready.try_io(|inner| {
                let _guard = SigpipeGuard::block();
                let n = unsafe {
                    libc::write(
                        inner.get_ref().as_raw_fd(),
                        data[offset..].as_ptr().cast::<libc::c_void>(),
                        data.len() - offset,
                    )
                };
                if n < 0 {
                    Err(io::Error::last_os_error())
                } else {
                    Ok(n as usize)
                }
            }) {
                Ok(Ok(0)) => {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "failed to write whole buffer to adb stdin",
                    ));
                }
                Ok(Ok(n)) => offset += n,
                Ok(Err(e)) if e.kind() == io::ErrorKind::Interrupted => continue,
                Ok(Err(e)) => return Err(e),
                Err(_would_block) => continue,
            }
        }
        Ok(())
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "freebsd",
        target_os = "linux"
    )))]
    {
        pipe.write_all(data).await?;
        let _ = pipe.flush().await;
        Ok(())
    }
}

#[derive(Default)]
pub struct CancelToken {
    cancelled: AtomicBool,
    notify: Notify,
}

impl CancelToken {
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        self.notify.notify_waiters();
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }

    pub async fn wait(&self) {
        loop {
            let notified = self.notify.notified();
            if self.is_cancelled() {
                return;
            }
            notified.await;
        }
    }
}

#[derive(Clone, Debug)]
pub struct AdbRequest {
    pub adb_path: PathBuf,
    pub host: String,
    pub port: u16,
    pub pin_host: bool,
    pub args: Vec<String>,
    pub stdin_data: Option<Vec<u8>>,
    pub timeout: Duration,
    pub max_output_bytes: usize,
}

impl AdbRequest {
    pub fn new(adb_path: impl Into<PathBuf>, port: u16, args: Vec<String>) -> Self {
        Self {
            adb_path: adb_path.into(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args,
            stdin_data: None,
            timeout: DEFAULT_TIMEOUT,
            max_output_bytes: DEFAULT_MAX_OUTPUT_BYTES,
        }
    }

    pub fn effective_timeout(&self) -> Duration {
        let raw = if self.timeout.is_zero() {
            DEFAULT_TIMEOUT
        } else {
            self.timeout
        };
        if self.args.iter().any(|a| a == "wait-for-device") {
            raw.min(MAX_WAIT_FOR_DEVICE_TIMEOUT)
        } else {
            raw
        }
    }

    pub fn full_args(&self) -> Vec<String> {
        let mut full = Vec::with_capacity(self.args.len() + 4);
        if self.port > 0 {
            if self.pin_host {
                let h = if self.host.is_empty() {
                    "127.0.0.1"
                } else {
                    self.host.as_str()
                };
                full.push("-H".to_string());
                full.push(h.to_string());
            }
            full.push("-P".to_string());
            full.push(self.port.to_string());
        }
        full.extend(self.args.iter().cloned());
        full
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AdbResponse {
    pub status: Option<i32>,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub timed_out: bool,
    pub cancelled: bool,
    pub stdout_truncated: bool,
    pub stderr_truncated: bool,
    pub error: Option<String>,
}

impl AdbResponse {
    pub fn success(&self) -> bool {
        !self.timed_out && !self.cancelled && self.error.is_none() && self.status == Some(0)
    }

    pub fn stdout_lossy(&self) -> String {
        String::from_utf8_lossy(&self.stdout).into_owned()
    }

    pub fn combined_lossy(&self) -> String {
        let mut buf = Vec::with_capacity(self.stdout.len() + self.stderr.len());
        buf.extend_from_slice(&self.stdout);
        buf.extend_from_slice(&self.stderr);
        String::from_utf8_lossy(&buf).into_owned()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MdnsServiceKind {
    Connect,
    Pairing,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MdnsService {
    pub name: String,
    pub kind: MdnsServiceKind,
    pub endpoint: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WifiQrPayload {
    pub service: String,
    pub password: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrackNotification {
    pub snapshot: String,
    pub device_count: u64,
    pub epoch: u64,
    pub suppress_auto_mirror: bool,
    pub allow_auto_mirror: bool,
    pub restarted: bool,
}

/// Builds a sanitized environment map for child `adb` invocations.
pub fn sanitized_adb_env() -> Vec<(String, String)> {
    std::env::vars()
        .filter(|(k, _)| {
            !matches!(
                k.as_str(),
                "ADB_SERVER_SOCKET"
                    | "ANDROID_ADB_SERVER_ADDRESS"
                    | "ANDROID_ADB_SERVER_PORT"
                    | "ADB_TRACE"
            ) && !k.starts_with("DYLD_")
        })
        .collect()
}

pub fn track_backoff_duration(attempt: u32) -> Duration {
    let secs = (1_u64 << attempt.min(4)).min(MAX_TRACK_BACKOFF_SECS);
    Duration::from_secs(secs)
}

pub fn parse_mdns_services(output: &str) -> Vec<MdnsService> {
    let mut services = Vec::new();
    for line in output.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.len() < 3 {
            continue;
        }
        let kind = match fields[1] {
            "_adb-tls-connect._tcp" | "_adb-tls-connect._tcp." => MdnsServiceKind::Connect,
            "_adb-tls-pairing._tcp" | "_adb-tls-pairing._tcp." => MdnsServiceKind::Pairing,
            _ => continue,
        };
        services.push(MdnsService {
            name: fields[0].to_string(),
            kind,
            endpoint: fields[2].to_string(),
        });
    }
    services
}

pub fn match_mdns_guid<'a>(
    services: &'a [MdnsService],
    guid: &str,
    kind: MdnsServiceKind,
) -> Option<&'a MdnsService> {
    if guid.is_empty() {
        return None;
    }
    services.iter().find(|s| s.kind == kind && s.name == guid)
}

/// Parses `WIFI:T:ADB;S:<service>;P:<password>;;` QR payloads.
pub fn parse_wifi_qr_payload(raw: &str) -> Option<WifiQrPayload> {
    let body = raw.trim().strip_prefix("WIFI:")?.strip_suffix(";;")?;
    let mut is_adb = false;
    let mut service = None;
    let mut password = None;
    for part in body.split(';') {
        if let Some(v) = part.strip_prefix("T:") {
            is_adb = v == "ADB";
        } else if let Some(v) = part.strip_prefix("S:") {
            if !v.is_empty() {
                service = Some(v.to_string());
            }
        } else if let Some(v) = part.strip_prefix("P:") {
            if !v.is_empty() {
                password = Some(v.to_string());
            }
        }
    }
    if !is_adb {
        return None;
    }
    Some(WifiQrPayload {
        service: service?,
        password: password?,
    })
}

async fn drain_capped<R: AsyncRead + Unpin>(
    mut reader: R,
    max_bytes: usize,
) -> io::Result<(Vec<u8>, bool)> {
    let mut kept = Vec::new();
    let mut truncated = false;
    let mut chunk = [0_u8; 16 * 1024];
    loop {
        let n = reader.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        if kept.len() < max_bytes {
            let room = max_bytes - kept.len();
            let take = room.min(n);
            kept.extend_from_slice(&chunk[..take]);
            if take < n {
                truncated = true;
            }
        } else {
            truncated = true;
        }
    }
    Ok((kept, truncated))
}

fn configure_command(req_path: &PathBuf, full_args: &[String]) -> Command {
    let mut cmd = Command::new(req_path);
    cmd.args(full_args)
        .env_clear()
        .envs(sanitized_adb_env())
        .kill_on_drop(true);
    cmd
}

/// Runs a single ADB command with concurrent stdout/stderr drain, SIGPIPE protection, and a mandatory timeout.
pub async fn exec_adb(req: &AdbRequest) -> AdbResponse {
    exec_adb_cancellable(req, None).await
}

pub async fn exec_adb_cancellable(
    req: &AdbRequest,
    cancel: Option<Arc<CancelToken>>,
) -> AdbResponse {
    if cancel.as_ref().is_some_and(|c| c.is_cancelled()) {
        return AdbResponse {
            status: None,
            stdout: Vec::new(),
            stderr: Vec::new(),
            timed_out: false,
            cancelled: true,
            stdout_truncated: false,
            stderr_truncated: false,
            error: Some("adb command cancelled".to_string()),
        };
    }

    let deadline = req.effective_timeout();
    let mut cmd = configure_command(&req.adb_path, &req.full_args());
    cmd.stdin(if req.stdin_data.is_some() {
        Stdio::piped()
    } else {
        Stdio::null()
    })
    .stdout(Stdio::piped())
    .stderr(Stdio::piped());

    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(err) => {
            return AdbResponse {
                status: None,
                stdout: Vec::new(),
                stderr: Vec::new(),
                timed_out: false,
                cancelled: false,
                stdout_truncated: false,
                stderr_truncated: false,
                error: Some(format!("failed to spawn adb: {err}")),
            };
        }
    };

    let stdin = child.stdin.take();
    #[cfg(unix)]
    if let Some(ref pipe) = stdin {
        use std::os::unix::io::AsRawFd;
        disable_sigpipe_on_fd(pipe.as_raw_fd());
    }
    let stdout = child.stdout.take();
    let stderr = child.stderr.take();
    let stdin_data = req.stdin_data.clone();
    let max_bytes = req.max_output_bytes;

    let io_fut = async {
        let write_fut = async {
            if let (Some(mut pipe), Some(data)) = (stdin, stdin_data) {
                let _ = write_pipe_no_sigpipe(&mut pipe, &data).await;
                let _ = pipe.shutdown().await;
            }
        };
        let read_out = async {
            if let Some(out) = stdout {
                drain_capped(out, max_bytes).await.unwrap_or_default()
            } else {
                (Vec::new(), false)
            }
        };
        let read_err = async {
            if let Some(err) = stderr {
                drain_capped(err, max_bytes).await.unwrap_or_default()
            } else {
                (Vec::new(), false)
            }
        };
        let (_, (out_bytes, out_trunc), (err_bytes, err_trunc)) =
            tokio::join!(write_fut, read_out, read_err);
        let status = child.wait().await.ok().and_then(|s| s.code());
        (out_bytes, out_trunc, err_bytes, err_trunc, status)
    };

    let wait_cancel = async {
        if let Some(token) = cancel.as_ref() {
            token.wait().await;
        } else {
            std::future::pending::<()>().await;
        }
    };

    tokio::select! {
        _ = wait_cancel => {
            let _ = child.kill().await;
            let _ = child.wait().await;
            AdbResponse {
                status: None,
                stdout: Vec::new(),
                stderr: Vec::new(),
                timed_out: false,
                cancelled: true,
                stdout_truncated: false,
                stderr_truncated: false,
                error: Some("adb command cancelled".to_string()),
            }
        }
        res = tokio::time::timeout(deadline, io_fut) => {
            match res {
                Ok((out_bytes, out_trunc, err_bytes, err_trunc, status)) => AdbResponse {
                    status,
                    stdout: out_bytes,
                    stderr: err_bytes,
                    timed_out: false,
                    cancelled: false,
                    stdout_truncated: out_trunc,
                    stderr_truncated: err_trunc,
                    error: None,
                },
                Err(_) => {
                    let _ = child.kill().await;
                    let _ = child.wait().await;
                    AdbResponse {
                        status: None,
                        stdout: Vec::new(),
                        stderr: Vec::new(),
                        timed_out: true,
                        cancelled: false,
                        stdout_truncated: false,
                        stderr_truncated: false,
                        error: Some(format!("adb command timed out after {} ms", deadline.as_millis())),
                    }
                }
            }
        }
    }
}

/// Persistent `adb shell -T <query>; exec cat` connection proving transport continuity.
pub struct PropertyConnection {
    child: Child,
    stdin: ChildStdin,
    stdout: ChildStdout,
}

impl PropertyConnection {
    pub async fn open(
        adb_path: PathBuf,
        port: u16,
        target_args: Vec<String>,
        query: &str,
        delimiter_count: usize,
        timeout: Duration,
    ) -> Result<(Self, Vec<u8>), String> {
        let mut args = target_args;
        args.push("shell".to_string());
        args.push("-T".to_string());
        args.push(format!("{query}; exec cat"));
        let req = AdbRequest::new(adb_path, port, args);
        let mut cmd = configure_command(&req.adb_path, &req.full_args());
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let mut child = cmd
            .spawn()
            .map_err(|e| format!("failed to open PropertyConnection: {e}"))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "missing PropertyConnection stdin".to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            disable_sigpipe_on_fd(stdin.as_raw_fd());
        }
        let mut stdout = child
            .stdout
            .take()
            .ok_or_else(|| "missing PropertyConnection stdout".to_string())?;

        let data = match read_until_delimiter(&mut stdout, 0, delimiter_count, timeout).await {
            Ok(d) => d,
            Err(e) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return Err(e);
            }
        };
        Ok((
            Self {
                child,
                stdin,
                stdout,
            },
            data,
        ))
    }

    pub async fn responds(&mut self, timeout: Duration) -> bool {
        let fut = async {
            if write_pipe_no_sigpipe(&mut self.stdin, b"\n").await.is_err() {
                return false;
            }
            matches!(
                read_until_delimiter(&mut self.stdout, b'\n', 1, timeout).await,
                Ok(buf) if buf.last() == Some(&b'\n')
            )
        };
        tokio::time::timeout(timeout, fut).await.unwrap_or(false)
    }

    pub async fn close(mut self) {
        let _ = self.child.kill().await;
        let _ = self.child.wait().await;
    }
}

async fn read_until_delimiter(
    stdout: &mut ChildStdout,
    delimiter: u8,
    mut remaining: usize,
    timeout: Duration,
) -> Result<Vec<u8>, String> {
    let mut data = Vec::new();
    let mut chunk = [0_u8; 4096];
    let res = tokio::time::timeout(timeout, async {
        while remaining > 0 && data.len() < 64 * 1024 {
            let n = stdout
                .read(&mut chunk)
                .await
                .map_err(|e| format!("read error: {e}"))?;
            if n == 0 {
                return Err("property stream EOF".to_string());
            }
            for &b in &chunk[..n] {
                data.push(b);
                if b == delimiter {
                    remaining -= 1;
                    if remaining == 0 {
                        return Ok(data);
                    }
                }
            }
        }
        if remaining == 0 {
            Ok(data)
        } else {
            Err("property response exceeded 64 KiB cap".to_string())
        }
    })
    .await;
    match res {
        Ok(inner) => inner,
        Err(_) => Err("property response timed out".to_string()),
    }
}

struct ManagedBgChild {
    child: Child,
    heartbeat_stop: Option<watch::Sender<bool>>,
    heartbeat_task: Option<tokio::task::JoinHandle<()>>,
}

async fn stop_managed_bg_child(mut entry: ManagedBgChild) {
    if let Some(tx) = entry.heartbeat_stop.take() {
        let _ = tx.send(true);
    }
    if let Some(mut task) = entry.heartbeat_task.take() {
        if tokio::time::timeout(Duration::from_millis(300), &mut task)
            .await
            .is_err()
        {
            task.abort();
        }
        // Brief grace so the local adb client forwards stdin EOF to adbd before host kill.
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let _ = entry.child.kill().await;
    let _ = entry.child.wait().await;
}

#[derive(Default)]
struct CancelRegistry {
    inflight: BTreeMap<u64, Arc<CancelToken>>,
    pending: BTreeSet<u64>,
}

impl CancelRegistry {
    fn register(&mut self, request_id: u64) -> Arc<CancelToken> {
        let token = Arc::new(CancelToken::default());
        if self.pending.remove(&request_id) {
            token.cancel();
        }
        self.inflight.insert(request_id, Arc::clone(&token));
        token
    }

    fn finish(&mut self, request_id: u64) {
        self.inflight.remove(&request_id);
        self.pending.remove(&request_id);
    }

    fn cancel(&mut self, request_id: u64) -> bool {
        if let Some(token) = self.inflight.get(&request_id) {
            token.cancel();
            return true;
        }
        if self.pending.len() >= 1024 {
            let _ = self.pending.pop_first();
        }
        self.pending.insert(request_id);
        true
    }

    fn cancel_all(&mut self) {
        for token in self.inflight.values() {
            token.cancel();
        }
    }
}

pub struct RequestCancelScope {
    cancels: Arc<std::sync::Mutex<CancelRegistry>>,
    request_id: u64,
    token: Arc<CancelToken>,
}

impl RequestCancelScope {
    pub fn token(&self) -> Arc<CancelToken> {
        Arc::clone(&self.token)
    }
}

impl Drop for RequestCancelScope {
    fn drop(&mut self) {
        if let Ok(mut reg) = self.cancels.lock() {
            reg.finish(self.request_id);
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct TrackState {
    pub epoch: u64,
    pub prev_device_count: u64,
    pub suppress_auto_mirror: bool,
}

#[derive(Default)]
struct TrackController {
    generation: u64,
    state: TrackState,
    stop_tx: Option<watch::Sender<bool>>,
}

/// Thread-safe handle to the sole `tokio`-backed `AdbClient` actor.
pub struct AdbClient {
    runtime: Option<tokio::runtime::Runtime>,
    next_id: AtomicU64,
    bg_children: Arc<Mutex<BTreeMap<u64, ManagedBgChild>>>,
    prop_conns: Arc<Mutex<BTreeMap<u64, PropertyConnection>>>,
    cancels: Arc<std::sync::Mutex<CancelRegistry>>,
    track_ctrl: Arc<std::sync::Mutex<TrackController>>,
}

impl AdbClient {
    pub fn new() -> Result<Self, String> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("amirror-adb")
            .build()
            .map_err(|e| format!("failed to start amirror-adb runtime: {e}"))?;
        Ok(Self {
            runtime: Some(runtime),
            next_id: AtomicU64::new(1),
            bg_children: Arc::new(Mutex::new(BTreeMap::new())),
            prop_conns: Arc::new(Mutex::new(BTreeMap::new())),
            cancels: Arc::new(std::sync::Mutex::new(CancelRegistry::default())),
            track_ctrl: Arc::new(std::sync::Mutex::new(TrackController::default())),
        })
    }

    pub fn runtime(&self) -> &tokio::runtime::Runtime {
        self.runtime.as_ref().expect("runtime alive until drop")
    }

    pub fn exec_blocking(&self, req: &AdbRequest) -> AdbResponse {
        self.runtime().block_on(exec_adb(req))
    }

    pub fn begin_request_scope(&self, request_id: u64) -> RequestCancelScope {
        let token = self
            .cancels
            .lock()
            .map(|mut reg| reg.register(request_id))
            .unwrap_or_else(|_| Arc::new(CancelToken::default()));
        RequestCancelScope {
            cancels: Arc::clone(&self.cancels),
            request_id,
            token,
        }
    }

    pub fn exec_blocking_with_token(
        &self,
        req: &AdbRequest,
        token: Option<Arc<CancelToken>>,
    ) -> AdbResponse {
        self.runtime().block_on(exec_adb_cancellable(req, token))
    }

    pub fn exec_blocking_with_id(&self, request_id: u64, req: &AdbRequest) -> AdbResponse {
        let scope = self.begin_request_scope(request_id);
        self.exec_blocking_with_token(req, Some(scope.token()))
    }

    pub fn cancel_request(&self, request_id: u64) -> bool {
        self.cancels
            .lock()
            .map(|mut reg| reg.cancel(request_id))
            .unwrap_or(false)
    }

    pub fn track_state(&self) -> TrackState {
        self.track_ctrl
            .lock()
            .map(|c| c.state)
            .unwrap_or_default()
    }

    pub fn reset_track_state(&self) {
        if let Ok(mut ctrl) = self.track_ctrl.lock() {
            if let Some(tx) = ctrl.stop_tx.take() {
                let _ = tx.send(true);
            }
            ctrl.generation = ctrl.generation.saturating_add(1);
            ctrl.state = TrackState::default();
        }
    }

    pub async fn exec(&self, req: &AdbRequest) -> AdbResponse {
        exec_adb(req).await
    }

    /// Sends a pairing code strictly over stdin (never in argv).
    pub async fn pair_with_stdin(
        &self,
        adb_path: PathBuf,
        port: u16,
        endpoint: &str,
        pairing_code: &str,
        timeout: Duration,
    ) -> AdbResponse {
        let mut req = AdbRequest::new(
            adb_path,
            port,
            vec!["pair".to_string(), endpoint.to_string()],
        );
        req.timeout = timeout;
        req.stdin_data = Some(format!("{pairing_code}\n").into_bytes());
        exec_adb(&req).await
    }

    /// Switches a USB-connected device to Wi-Fi TCP using strictly `wlan*` RFC1918 route selection
    /// and bounded timeout. If `adb connect` fails after `adb tcpip` succeeded, runs bounded
    /// rollback (`wait-for-device` <= 15s + `adb usb`) and reports exact rollback outcome.
    pub async fn switch_usb_to_wifi(
        &self,
        adb_path: PathBuf,
        port: u16,
        usb_serial: &str,
        tcp_port: u16,
    ) -> Result<String, String> {
        let mut route_req = AdbRequest::new(
            adb_path.clone(),
            port,
            vec![
                "-s".to_string(),
                usb_serial.to_string(),
                "shell".to_string(),
                "ip".to_string(),
                "route".to_string(),
            ],
        );
        route_req.timeout = Duration::from_secs(5);
        let route_resp = exec_adb(&route_req).await;
        if !route_resp.success() {
            return Err("failed to query device ip route".to_string());
        }
        let ip = select_wlan_route_ip(&route_resp.stdout_lossy())
            .ok_or_else(|| "no valid wlan* RFC1918 LAN IP found".to_string())?;

        let mut tcpip_req = AdbRequest::new(
            adb_path.clone(),
            port,
            vec![
                "-s".to_string(),
                usb_serial.to_string(),
                "tcpip".to_string(),
                tcp_port.to_string(),
            ],
        );
        tcpip_req.timeout = Duration::from_secs(5);
        let tcpip_resp = exec_adb(&tcpip_req).await;
        if !tcpip_resp.success() {
            return Err("adb tcpip failed; USB link retained".to_string());
        }

        let endpoint = format!("{ip}:{tcp_port}");
        let mut connect_req = AdbRequest::new(
            adb_path.clone(),
            port,
            vec!["connect".to_string(), endpoint.clone()],
        );
        connect_req.timeout = Duration::from_secs(8);
        let connect_resp = exec_adb(&connect_req).await;
        let text = connect_resp.combined_lossy().to_ascii_lowercase();
        if connect_resp.success()
            && (text.contains("connected to ") || text.contains("already connected to "))
        {
            return Ok(endpoint);
        }

        // Roll back adbd back to USB mode so the device does not stay stranded on TCP.
        let mut wait_req = AdbRequest::new(
            adb_path.clone(),
            port,
            vec![
                "-s".to_string(),
                usb_serial.to_string(),
                "wait-for-device".to_string(),
            ],
        );
        wait_req.timeout = MAX_WAIT_FOR_DEVICE_TIMEOUT;
        let wait_ok = exec_adb(&wait_req).await.success();

        let mut usb_req = AdbRequest::new(
            adb_path,
            port,
            vec!["-s".to_string(), usb_serial.to_string(), "usb".to_string()],
        );
        usb_req.timeout = Duration::from_secs(5);
        let usb_resp = exec_adb(&usb_req).await;
        if wait_ok && usb_resp.success() {
            Err("adb connect failed; USB rollback succeeded".to_string())
        } else if usb_resp.success() {
            Err("adb connect failed; USB rollback succeeded after wait warning".to_string())
        } else {
            Err(format!(
                "adb connect failed; USB rollback FAILED (wait_ok={wait_ok}, usb_status={:?})",
                usb_resp.status
            ))
        }
    }

    /// Removes ONLY stale `localabstract:scrcpy_am_<hex>` reverses not in `live_scids`.
    pub async fn cleanup_stale_reverses(
        &self,
        adb_path: PathBuf,
        port: u16,
        serial: &str,
        live_scids: &[String],
    ) -> Result<Vec<String>, String> {
        let mut list_req = AdbRequest::new(
            adb_path.clone(),
            port,
            vec![
                "-s".to_string(),
                serial.to_string(),
                "reverse".to_string(),
                "--list".to_string(),
            ],
        );
        list_req.timeout = Duration::from_secs(5);
        let list_resp = exec_adb(&list_req).await;
        if !list_resp.success() {
            return Err("adb reverse --list failed".to_string());
        }
        let stale = stale_am_reverses(&list_resp.stdout_lossy(), serial, live_scids);
        let mut removed = Vec::new();
        for remote in stale {
            let mut rm_req = AdbRequest::new(
                adb_path.clone(),
                port,
                vec![
                    "-s".to_string(),
                    serial.to_string(),
                    "reverse".to_string(),
                    "--remove".to_string(),
                    remote.clone(),
                ],
            );
            rm_req.timeout = Duration::from_secs(5);
            if exec_adb(&rm_req).await.success() {
                removed.push(remote);
            }
        }
        Ok(removed)
    }

    /// Spawns a long-lived background `adb` child (e.g., `ClipboardAgent`) owned by this client.
    pub fn spawn_background_blocking(&self, req: &AdbRequest) -> Result<u64, String> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let children = Arc::clone(&self.bg_children);
        self.runtime().block_on(async move {
            let mut cmd = configure_command(&req.adb_path, &req.full_args());
            cmd.stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            let child = cmd
                .spawn()
                .map_err(|e| format!("failed to spawn background adb: {e}"))?;
            children.lock().await.insert(
                id,
                ManagedBgChild {
                    child,
                    heartbeat_stop: None,
                    heartbeat_task: None,
                },
            );
            Ok(id)
        })
    }

    /// Spawns a long-lived background `adb` child with piped `stdin` fed `payload` every
    /// `interval`. On `stop_background_blocking`, `shutdown_all`, or off-runtime `Drop`,
    /// `stdin` shuts down cleanly (delivering EOF to the remote watchdog) before killing the
    /// host `adb` child; in-runtime `Drop` aborts the heartbeat task and calls `start_kill()`.
    pub fn spawn_background_with_heartbeat_blocking(
        &self,
        req: &AdbRequest,
        payload: &'static [u8],
        interval: Duration,
    ) -> Result<u64, String> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let children = Arc::clone(&self.bg_children);
        let effective_interval = if interval.is_zero() {
            Duration::from_secs(2)
        } else {
            interval
        };
        self.runtime().block_on(async move {
            let mut cmd = configure_command(&req.adb_path, &req.full_args());
            cmd.stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            let mut child = cmd
                .spawn()
                .map_err(|e| format!("failed to spawn background adb: {e}"))?;
            let (stop_tx, mut stop_rx) = watch::channel(false);
            let heartbeat_task = child.stdin.take().map(|mut stdin| {
                #[cfg(unix)]
                {
                    use std::os::unix::io::AsRawFd;
                    disable_sigpipe_on_fd(stdin.as_raw_fd());
                }
                tokio::spawn(async move {
                    let mut tick = tokio::time::interval(effective_interval);
                    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                    loop {
                        tokio::select! {
                            changed = stop_rx.changed() => {
                                if changed.is_err() || *stop_rx.borrow() {
                                    break;
                                }
                            }
                            _ = tick.tick() => {
                                if write_pipe_no_sigpipe(&mut stdin, payload).await.is_err() {
                                    break;
                                }
                            }
                        }
                    }
                    let _ = stdin.shutdown().await;
                    drop(stdin);
                })
            });
            children.lock().await.insert(
                id,
                ManagedBgChild {
                    child,
                    heartbeat_stop: Some(stop_tx),
                    heartbeat_task,
                },
            );
            Ok(id)
        })
    }

    pub fn background_running_blocking(&self, id: u64) -> bool {
        let children = Arc::clone(&self.bg_children);
        self.runtime().block_on(async move {
            let mut map = children.lock().await;
            let Some(entry) = map.get_mut(&id) else {
                return false;
            };
            matches!(entry.child.try_wait(), Ok(None))
        })
    }

    pub fn stop_background_blocking(&self, id: u64) {
        let children = Arc::clone(&self.bg_children);
        self.runtime().block_on(async move {
            if let Some(entry) = children.lock().await.remove(&id) {
                stop_managed_bg_child(entry).await;
            }
        });
    }

    pub fn prop_open_blocking(
        &self,
        adb_path: PathBuf,
        port: u16,
        target_args: Vec<String>,
        query: &str,
        delimiter_count: usize,
        timeout: Duration,
    ) -> Result<(u64, Vec<u8>), String> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let conns = Arc::clone(&self.prop_conns);
        self.runtime().block_on(async move {
            let (conn, data) =
                PropertyConnection::open(adb_path, port, target_args, query, delimiter_count, timeout)
                    .await?;
            conns.lock().await.insert(id, conn);
            Ok((id, data))
        })
    }

    pub fn prop_ping_blocking(&self, id: u64, timeout: Duration) -> bool {
        let conns = Arc::clone(&self.prop_conns);
        self.runtime().block_on(async move {
            let mut map = conns.lock().await;
            let Some(conn) = map.get_mut(&id) else {
                return false;
            };
            if conn.responds(timeout).await {
                true
            } else {
                if let Some(dead) = map.remove(&id) {
                    dead.close().await;
                }
                false
            }
        })
    }

    pub fn prop_close_blocking(&self, id: u64) {
        let conns = Arc::clone(&self.prop_conns);
        self.runtime().block_on(async move {
            if let Some(conn) = conns.lock().await.remove(&id) {
                conn.close().await;
            }
        });
    }

    /// Starts the `adb track-devices -l` stream loop feeding `TrackFrameParser` with fixed port.
    pub fn start_track_devices(
        &self,
        adb_path: PathBuf,
        port: u16,
        tx: mpsc::Sender<TrackNotification>,
    ) {
        self.start_track_devices_with_port_provider(adb_path, move || port, tx);
    }

    /// Starts the `adb track-devices -l` stream loop, re-resolving `port_provider()` on
    /// every reconnect iteration, clearing `last_snapshot` on EOF/error, and recycling the
    /// child immediately upon malformed headers.
    pub fn start_track_devices_with_port_provider<F>(
        &self,
        adb_path: PathBuf,
        port_provider: F,
        tx: mpsc::Sender<TrackNotification>,
    ) where
        F: Fn() -> u16 + Send + Sync + 'static,
    {
        let (stop_tx, mut stop_rx) = watch::channel(false);
        let (my_gen, initial_state) = {
            let mut ctrl = self
                .track_ctrl
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(prev) = ctrl.stop_tx.replace(stop_tx) {
                let _ = prev.send(true);
            }
            ctrl.generation = ctrl.generation.saturating_add(1);
            (ctrl.generation, ctrl.state)
        };

        let track_ctrl = Arc::clone(&self.track_ctrl);
        let port_provider = Arc::new(port_provider);
        self.runtime().spawn(async move {
            let mut parser = TrackFrameParser::from_state(
                initial_state.epoch,
                initial_state.prev_device_count,
                initial_state.suppress_auto_mirror,
            );
            let mut attempt: u32 = 0;

            let persist_state = |ctrl_arc: &Arc<std::sync::Mutex<TrackController>>, p: &TrackFrameParser| {
                if let Ok(mut ctrl) = ctrl_arc.lock() {
                    if ctrl.generation == my_gen {
                        ctrl.state = TrackState {
                            epoch: p.epoch(),
                            prev_device_count: p.prev_device_count(),
                            suppress_auto_mirror: p.suppress_auto_mirror(),
                        };
                    }
                }
            };

            while !*stop_rx.borrow() {
                let port = port_provider();
                let mut last_snapshot: Option<String> = None;
                let req = AdbRequest::new(
                    adb_path.clone(),
                    port,
                    vec!["track-devices".to_string(), "-l".to_string()],
                );
                let mut cmd = configure_command(&req.adb_path, &req.full_args());
                cmd.stdin(Stdio::null())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null());

                let mut child = match cmd.spawn() {
                    Ok(c) => c,
                    Err(_) => {
                        let wait = track_backoff_duration(attempt);
                        attempt = attempt.saturating_add(1);
                        tokio::select! {
                            _ = tokio::time::sleep(wait) => continue,
                            _ = stop_rx.changed() => break,
                        }
                    }
                };
                let mut received_valid = false;
                let mut malformed_header = false;
                if let Some(mut stdout) = child.stdout.take() {
                    let mut chunk = [0_u8; 8192];
                    'stream: loop {
                        tokio::select! {
                            _ = stop_rx.changed() => {
                                let _ = child.kill().await;
                                let _ = child.wait().await;
                                return;
                            }
                            read_res = stdout.read(&mut chunk) => {
                                match read_res {
                                    Ok(0) | Err(_) => break 'stream,
                                    Ok(n) => {
                                        for event in parser.feed(&chunk[..n]) {
                                            persist_state(&track_ctrl, &parser);
                                            match event {
                                                TrackFrameEvent::Snapshot {
                                                    payload,
                                                    device_count,
                                                    epoch,
                                                    suppress_auto_mirror,
                                                    allow_auto_mirror,
                                                } => {
                                                    received_valid = true;
                                                    if last_snapshot.as_deref() != Some(&payload) {
                                                        last_snapshot = Some(payload.clone());
                                                        let _ = tx.send(TrackNotification {
                                                            snapshot: payload,
                                                            device_count,
                                                            epoch,
                                                            suppress_auto_mirror,
                                                            allow_auto_mirror,
                                                            restarted: false,
                                                        }).await;
                                                    }
                                                }
                                                TrackFrameEvent::InvalidHex { epoch, suppress_auto_mirror } => {
                                                    malformed_header = true;
                                                    received_valid = false;
                                                    let _ = tx.send(TrackNotification {
                                                        snapshot: String::new(),
                                                        device_count: 0,
                                                        epoch,
                                                        suppress_auto_mirror,
                                                        allow_auto_mirror: false,
                                                        restarted: true,
                                                    }).await;
                                                    break 'stream;
                                                }
                                                _ => {}
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                let _ = child.kill().await;
                let _ = child.wait().await;
                if *stop_rx.borrow() {
                    break;
                }
                // Always clear snapshot deduplication before connecting to the replacement child.
                let _ = last_snapshot.take();
                if !malformed_header {
                    if let TrackFrameEvent::RestartEof {
                        epoch,
                        suppress_auto_mirror,
                    } = parser.on_eof_or_restart()
                    {
                        persist_state(&track_ctrl, &parser);
                        let _ = tx
                            .send(TrackNotification {
                                snapshot: String::new(),
                                device_count: 0,
                                epoch,
                                suppress_auto_mirror,
                                allow_auto_mirror: false,
                                restarted: true,
                            })
                            .await;
                    }
                }
                attempt = if received_valid {
                    0
                } else {
                    attempt.saturating_add(1)
                };
                let wait = track_backoff_duration(attempt);
                tokio::select! {
                    _ = tokio::time::sleep(wait) => {}
                    _ = stop_rx.changed() => break,
                }
            }
        });
    }

    pub fn stop_track_devices(&self) {
        if let Ok(mut ctrl) = self.track_ctrl.lock() {
            if let Some(tx) = ctrl.stop_tx.take() {
                let _ = tx.send(true);
            }
            ctrl.generation = ctrl.generation.saturating_add(1);
        }
    }

    pub fn shutdown_all(&self) {
        if self.runtime.is_none() {
            return;
        }
        self.stop_track_devices();
        if let Ok(mut reg) = self.cancels.lock() {
            reg.cancel_all();
        }
        let bg = Arc::clone(&self.bg_children);
        let props = Arc::clone(&self.prop_conns);
        self.runtime().block_on(async move {
            let mut map = bg.lock().await;
            let entries: Vec<ManagedBgChild> = std::mem::take(&mut *map).into_values().collect();
            drop(map);
            for entry in entries {
                stop_managed_bg_child(entry).await;
            }
            let mut pmap = props.lock().await;
            let conns: Vec<PropertyConnection> =
                std::mem::take(&mut *pmap).into_values().collect();
            drop(pmap);
            for conn in conns {
                conn.close().await;
            }
        });
    }
}

impl Drop for AdbClient {
    fn drop(&mut self) {
        if tokio::runtime::Handle::try_current().is_err() {
            self.shutdown_all();
        } else {
            self.stop_track_devices();
            if let Ok(mut reg) = self.cancels.lock() {
                reg.cancel_all();
            }
            if let Ok(mut bg) = self.bg_children.try_lock() {
                for entry in bg.values_mut() {
                    if let Some(tx) = entry.heartbeat_stop.take() {
                        let _ = tx.send(true);
                    }
                    if let Some(task) = entry.heartbeat_task.take() {
                        task.abort();
                    }
                    let _ = entry.child.start_kill();
                }
            }
            if let Ok(mut props) = self.prop_conns.try_lock() {
                for conn in props.values_mut() {
                    let _ = conn.child.start_kill();
                }
            }
            if let Some(rt) = self.runtime.take() {
                rt.shutdown_background();
            }
        }
    }
}

#[cfg(all(test, unix))]
mod heartbeat_tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn background_heartbeat_sends_payload_and_closes_stdin_on_stop() {
        let dir = std::env::temp_dir().join(format!("amirror-hb-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let out_path = dir.join("hb.log");
        let sh_path = dir.join("fake-adb.sh");
        std::fs::write(
            &sh_path,
            format!(
                "#!/bin/sh\nwhile IFS= read -r line; do echo \"$line\" >> \"{}\"; done\necho EOF >> \"{}\"\n",
                out_path.display(),
                out_path.display()
            ),
        )
        .unwrap();
        let mut perms = std::fs::metadata(&sh_path).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&sh_path, perms).unwrap();

        let adb = AdbClient::new().expect("adb client");
        let req = AdbRequest::new(sh_path, 0, vec![]);
        let bg_id = adb
            .spawn_background_with_heartbeat_blocking(&req, b"k\n", Duration::from_millis(80))
            .expect("spawn heartbeat");
        std::thread::sleep(Duration::from_millis(260));
        assert!(adb.background_running_blocking(bg_id));
        adb.stop_background_blocking(bg_id);
        assert!(!adb.background_running_blocking(bg_id));

        let log = std::fs::read_to_string(&out_path).unwrap_or_default();
        let beats = log.lines().filter(|l| *l == "k").count();
        assert!(beats >= 2, "expected >=2 heartbeats, got {beats}: {log:?}");
        assert!(log.lines().any(|l| l == "EOF"), "expected stdin EOF on stop: {log:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
