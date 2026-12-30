# aMirror v2 Phase 2 Pre-Design Atlas (`amirror_p2`, Task `#3709`)

> **Stage 1 (`T2_FORMAL --touches-ui`, `PREDESIGN_MODELING`)** — pure deterministic contracts modeled in Rattle/AnTT (`rattle/amirror_p2/src/main.rt`), independently checked by `oracle.py` before freezing `vectors.json`. No Rust or Swift production code is edited in Stage 1.

## 1. Loop Map (4 Pure Kernel Contracts, 20 `#[total]` Functions)

| Contract | Functions (stdin `tag`) | Real Producer → Consumer Boundary | Failure Mode Eliminated |
| --- | --- | --- | --- |
| **1. `scrcpy_device_msg_parse`** | `scrcpy_device_msg_status` (`1`), `scrcpy_device_msg_consumed` (`2`), `scrcpy_device_msg_action` (`3`) | `scrcpy-server` 5.0.1 control TCP socket → `amirror-proto::scrcpy_msg` → `amirror-scrcpy` reader loop | Porthole H4 256 KB control-drain `buffer.clear()` silent desync; unbounded clipboard/UHID allocations; advancing past unknown message types |
| **2. `keyboard_mode_fsm`** | `kb_next_mode` (`4`), `kb_next_cached_uhid` (`5`), `kb_next_cmd_held` (`6`), `kb_next_held_keys` (`7`), `kb_release_all` (`8`), `kb_schedule_uhid_reconnect` (`9`), `kb_key_emit` (`10`) | macOS/desktop key + `flagsChanged` events & `/dev/uhid` probe/errors → `amirror-proto::keyboard` → `amirror-scrcpy` control writer & per-`ro.serialno` cache | Stuck keys on `⌘+key`, disconnect, reconnect, or focus loss; missed CapsLock `flagsChanged` toggle; infinite reconnect storm on unsupported `/dev/uhid`; late probe overriding sticky `UNSUPPORTED` cache |
| **3. `reconnect_and_vui_color`** | `reconnect_backoff_secs` (`11`), `reconnect_next_attempts` (`12`), `reconnect_decision` (`13`), `vui_color_tag` (`14`), `scrcpy_v5_video_hdr_classify` (`15`), `first_frame_watchdog` (`16`) | `amirror-scrcpy` video socket (`12B` `scrcpy 5.0.1` `Streamer.java` hdr: `bit63=SESSION, bit62=CONFIG, bit61=KEY_FRAME`) + H.264/HEVC SPS VUI → `amirror-proto::{reconnect,vui}` → `amirror-core` reconnect loop & hardware decoder/Metal shader | Porthole M7 hardcoded BT.601 on 1080p streams; lost `full_range` flag; unbounded >4 MB video packet reads; backoff exceeding 15s cap or failing to stop at 600s deadline; penalizing backoff on UHID fallback; conflating `NoData` vs `Undecodable` |
| **4. `mp4_recording_verify`** | `mp4_box_parse_status` (`17`), `mp4_box_consumed` (`18`), `mp4_box_header_len` (`19`), `mp4_classify_recording` (`20`) | Streaming fMP4/MP4 file on disk → `amirror-proto::mp4` → `amirror-core` recorder finish/recovery UI | `offset + size` `u64` overflow; accepting `size < header_len` (`<8` or ext `<16`); misclassifying truncated tail fragment as `COMPLETE`; misclassifying missing `ftyp`/`moov` recording as `PARTIAL_RECOVERABLE` |

## 2. Escalation & Fail-Closed Matrix

| Input / Edge Condition | Contract Decision | Fail-Closed Guarantee |
| --- | --- | --- |
| `buf_len == 0` or fewer bytes than header/payload | `INCOMPLETE (0)`, `consumed = 0`, `action = WAIT_MORE (0)` | Never advances buffer or drops bytes on split TCP reads |
| `CLIPBOARD` `len_field > 262130` (`(1<<18)-14`) or `UHID_OUTPUT` `len_field > 4096` | `INVALID_LENGTH (4)`, `consumed = 0`, `action = TEARDOWN_FAIL_CLOSED (2)` | Rejects oversized headers immediately without waiting to buffer gigabytes |
| Any `msg_type >= 3` | `UNKNOWN_TYPE (5)`, `consumed = 0`, `action = TEARDOWN_FAIL_CLOSED (2)` | Fails closed and tears down stream cleanly — **never** `buffer.clear()` |
| `PROBE_FAIL (2)` or `RUNTIME_UHID_ERR (3)` | `mode = SDK (1)`, `cached = UNSUPPORTED (2)`, `held_keys = 0`, `cmd_held = 0`, `release_all = 1` | Sticky cache per `ro.serialno`; `schedule_uhid_reconnect = 1` **only** on first transition (`mode == 0 && cached != 2`) |
| Late `PROBE_OK (1)` when `cached_uhid == UNSUPPORTED (2)` | Stays `SDK (1)`, `cached = UNSUPPORTED (2)` | Race-free: cannot flip back to broken UHID |
| `KEY_DOWN (4)` while `cmd_held != 0` | Emits `SYNTH_KEY_DOWN_THEN_UP (3)`, `held_keys` unchanged | Eliminates stuck keys across macOS `⌘+key` shortcuts |
| `CAPSLOCK_FLAGS_CHANGED (6)` | Emits `CAPSLOCK_TOGGLE_DOWN_UP (4)`, `held_keys` unchanged | Fixes macOS `flagsChanged`-only CapsLock delivery |
| `DISCONNECT (9)` / `RECONNECT (10)` / `FOCUS_LOSS (11)` | `held_keys = 0`, `cmd_held = 0`, `release_all = 1`, `emit = RELEASE_ALL_RESET_MODS (5)` | Zero stuck modifiers or keys across session boundaries |
| `UHID_FALLBACK_RETRY (2)` before 600s deadline | `RETRY_UHID_FALLBACK (3)`, `attempts` unchanged | Non-penalty retry never climbs exponential backoff curve |
| `elapsed_secs >= 600` (without `FIRST_DECODED_FRAME`) | `STOP_DEADLINE_EXCEEDED (0)` | Reconnect loop stops cleanly at 600s |
| `FIRST_DECODED_FRAME (1)` (even at `>= 600s`) | `CONNECTED_RESET (2)`, `attempts = 0` | Resets backoff state cleanly once real frames decode |
| VUI `matrix_coeffs` explicit `1` / `5\|6` / `9\|10` | `BT709` / `BT601` / `BT2020`, preserving `full_range` (`0` or `1`) | Overrides height heuristic; `0\|2\|other` selects `BT709` at `height >= 720` else `BT601` |
| Video 12B hdr `pkt_size == 0` or `pkt_size > 4_000_000` | `INVALID_SIZE (5)` | Rejects zero-length spin packets and oversized headers before reading payload |
| First-frame watchdog timeout with `decoded_frames == 0` | `packets_received == 0 → NO_DATA (2)`; `>0 → UNDECODABLE (3)` | Distinguishes dead server/tunnel from decoder codec mismatch |
| MP4 `size32 == 1` with `size64 < 16`, or `size32` in `2..=7` | `INVALID_SIZE (2)`, `consumed = 0`, `header_len = 0` | Rejects malformed headers below `header_len` |
| MP4 `size > remaining` (incl. `size64 == u64::MAX`) | `OVERFLOW_OR_TRUNCATED_BODY (3)`, `consumed = 0`, `header_len = 0` | Overflow-free bounds check (`remaining < size`, zero `offset + size` wrap) |
| MP4 truncated fMP4 with `ftyp + moov + >=1 complete moof/mdat` | `PARTIAL_RECOVERABLE (2)` (never `COMPLETE (1)` when `hit_parse_error != 0`) | Exposes salvageable fragments without hiding truncation; missing `ftyp` or `moov` yields `CORRUPT (3)` |

## 3. Distinguishing Storyboards

| Storyboard | Multi-Step Input Trace | Expected Observable Outcome |
| --- | --- | --- |
| **S1: Oversized / Unknown Control Message** | `CLIPBOARD(262130)` → `CLIPBOARD(262131)` → `msg_type=7` | First dispatches (`consumed=262135`, action `1`); next two fail closed (`consumed=0`, action `2` teardown — zero `buffer.clear()`) |
| **S2: UHID Failure & Key Hygiene** | `Cmd+C` → `CapsLock flagsChanged` → `RUNTIME_UHID_ERR` → duplicate `RUNTIME_UHID_ERR` → late `PROBE_OK` | `Cmd+C` emits `3` (held unchanged); CapsLock emits `4`; first error schedules single retry (`1`), sets `SDK` + `UNSUPPORTED` + `release_all=1`; second error & late `PROBE_OK` stay `SDK` with `sched=0` |
| **S3: Reconnect Backoff & 600s Deadline** | `attempts=2` + `UHID_FALLBACK_RETRY` → normal `RETRY_FAILED` → `elapsed=600` → `FIRST_DECODED_FRAME` | UHID keeps `attempts=2` (`4s`); normal failure bumps to `3` (`8s`); `600s` returns `STOP_DEADLINE_EXCEEDED (0)`; decoded frame resets to `0` |
| **S4: VUI Color + Video Watchdog** | `(matrix=5, 1080p, 0)` · `(matrix=0, 1080p, 1)` · `(matrix=9, 2160p, 0)` · `hdr(bit63/bit62/bit61/delta/>4MB)` · timeout `(0 vs 4 pkts)` | `BT601_LIMITED (0)` · `BT709_FULL (3)` · `BT2020_LIMITED (4)` · `SESSION_META (1) / CONFIG (2) / KEYFRAME (3) / DELTA (4) / INVALID_SIZE (5)` · `NO_DATA (2)` vs `UNDECODABLE (3)` |
| **S5: fMP4 Crash Recovery** | `ext(size64=12)` · `ext(u64::MAX)` · `ftyp+moov+2 frags+err` · `no ftyp+err` · `no moov` · `clean ftyp+moov+mdat` | `INVALID_SIZE (2)` · `OVERFLOW (3)` · `PARTIAL_RECOVERABLE (2)` · `CORRUPT (3)` · `CORRUPT (3)` · `COMPLETE (1)` |

## 4. Negative Controls & Planned Stage 3 Mutants

- **14 AnTT negative controls** (`prove.py`) mutate `src/main.rt` directly across all 4 contracts (clipboard cap, unknown type fail-closed, action teardown, sticky UHID cache, `Cmd+key` held count, disconnect `release_all`, UHID reconnect storm, 15s backoff cap, UHID fallback penalty, 600s deadline, BT.601 1080p hardcode, 4 MB video packet guard, MP4 `size < 8`, partial MP4 without `ftyp`) and verify AnTT rejects every one.
- **14 Stage 3 source mutants** (`mutations.json`) target the planned `core/crates/amirror-proto/src/{scrcpy_msg,keyboard,reconnect,vui,mp4}.rs` files. `replay.py` enforces `replay_target: "REAL_IMPL"`, exits `2` on missing binary, and exits `1` on any mutant build failure (never counting build failures as kills).
