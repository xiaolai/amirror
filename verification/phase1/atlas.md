# aMirror v2 Phase 1 Pre-Design Atlas (`amirror_p1`, Task `#3696`)

> **Stage 1 (`T2_FORMAL` `PREDESIGN_MODELING`)** — pure deterministic contracts modeled in Rattle/AnTT (`rattle/amirror_p1/src/main.rt`), independently checked by `oracle.py` before freezing `vectors.json`. No Rust or Swift production code is edited in Stage 1.

## 1. Loop Map (4 Pure Kernel Contracts, 13 `#[total]` Functions)

| Contract | Functions (stdin `tag`) | Real Producer → Consumer Boundary | Failure Mode Eliminated |
| --- | --- | --- | --- |
| **1. `track_frame_and_epoch`** | `track_frame_status` (`1`), `track_next_epoch` (`2`), `track_next_suppress` (`3`), `track_allow_auto_mirror` (`4`) | `adb track-devices -l` TCP/stdout byte stream → `amirror-adb` tracker actor → auto-mirror trigger | Corrupted/truncated 4-hex length prefixes; false auto-mirror bursts when `adbd` restarts and re-enumerates already-connected phones (RFC §2.4 M14) |
| **2. `dedup_and_route`** | `dedup_select_transport` (`5`), `route_select_pair` (`6`) | `adb devices -l` + `ro.serialno` + `ip route` lines → `amirror-adb` device table & Wi-Fi target selector | Dropping an active Wi-Fi mirror when USB plugs in; duplicating one phone across USB+Wi-Fi; selecting `tun0`/VPN, `rmnet*`/cellular, `ap*`/hotspot, loopback, or CGNAT ahead of `wlan*` RFC1918 LAN IP (RFC §2.4 M11, M15) |
| **3. `reverse_cleanup_decision`** | `reverse_cleanup_decision` (`7`) | `adb reverse --list` entries → `amirror-scrcpy` stale-tunnel sweeper | Killing an external user CLI `scrcpy` session (missing `am_` prefix), deleting an active `aMirror` tunnel in `live_scids`, or cross-sweeping another device (RFC §2.4 M12) |
| **4. `zoom_step_and_clamp` + `fold_parity_width`** | `zoom_next_step` (`8`), `zoom_step_accepted` (`9`), `zoom_effective_short_floor` (`10`), `zoom_clamp_axis_origin` (`11`), `fold_parity_width` (`12`), `zoom_clamp_content_height` (`13`) | `MirrorWindowZoom` / `FoldMirrorGeometry` (`amirror-proto::geometry`) → 4 desktop window managers | Drift from v1.8.2 9-step table, `180pt` min short side, `16pt` min long-side delta, off-screen origin or taller-than-screen portrait rotation, and oversized foldable cover windows (RFC §2.4 M15, §6.1) |

## 2. Escalation & Fail-Closed Matrix

| Input / Edge Condition | Contract Decision | Fail-Closed Guarantee |
| --- | --- | --- |
| `eof_or_restart != 0` or `status >= 2` (`INVALID_HEX` / `RESTART_EOF`) | `epoch` increments (saturating at `u32::MAX`), `suppress_auto_mirror = 1`, `allow_auto_mirror = 0` | Zero auto-mirror until valid non-empty baseline arrives |
| `buf_len < 4` or `buf_len - 4 < payload_len` | `INCOMPLETE (0)`; preserves `epoch` and `suppress` | Never emits partial frame or clears buffer prematurely |
| `VALID_FRAME` with `frame_device_count == 0` after `prev_device_count > 0` | `epoch` increments, `suppress_auto_mirror = 1`, `allow_auto_mirror = 0` | Snapshot collapse treated identically to `adbd` restart |
| `VALID_FRAME` with `frame_device_count == 0` while `prev_suppress == 1` | `suppress_auto_mirror` stays `1`, `allow_auto_mirror = 0` | Intermediate empty `0000` after restart cannot disarm suppression before phone re-enumerates |
| `same_serial != 1` | `KEEP_BOTH (0)` | Distinct physical devices are never merged |
| Both transports online; Wi-Fi `active_mirror == 1` or `pinned == 1`; USB idle | Keeps active/pinned Wi-Fi link | Never kills an active mirroring stream during USB plug-in/handoff |
| `tun*` / `rmnet*` / `ap*` / `lo` appears before `wlan*` RFC1918 | Skips non-`wlan*` / non-RFC1918 candidate; picks `wlan*` RFC1918 or `REJECT_BOTH (0)` | Zero VPN/cellular/CGNAT/loopback/public IP leaks |
| `localabstract:scrcpy_<tag>` missing `am_` prefix, invalid suffix, other device, or in `live_scids` | Returns `KEEP_*` (`0..4`), **never** `DELETE_STALE_OWN (5)` | Only stale `aMirror`-owned entries on the target device are ever removed |
| Portrait rotation `proposed_h + chrome_h > vis_h` | `zoom_clamp_content_height` returns `vis_h - chrome_h` (or `0` if `vis_h <= chrome_h`) | Frame height never exceeds monitor `visibleFrame` |
| `vis_min + (vis_len - win_size)` would overflow `u64` | `zoom_clamp_axis_origin` returns `vis_min` | Overflow-free totality across full `u64` domain |
| Any zero/out-of-range (`> 65535`) fold panel dimension or DPI | `fold_parity_width` returns `0` (`None`) | Never divides by zero or returns bogus dimensions |

> **Stage 2 note on post-restart suppression:** In this pure clock-free FSM, an empty `VALID_FRAME` while `prev_suppress == 1` keeps `suppress == 1` so an intermediate `0000` frame after `adbd` restart cannot trigger a false auto-mirror when the existing phone re-appears 100ms later. On the first non-empty frame (`frame_device_count > 0`), `allow_auto_mirror == 0` and `next_suppress == 0` (baseline re-established). A clock-based idle grace timer may be layered outside this pure FSM in `amirror-adb` if desired for the rare case of a genuinely empty daemon restarting and staying empty until a new phone plugs in hours later.

## 3. Distinguishing Storyboards

| Storyboard | Multi-Step Input Trace | Expected Observable Outcome |
| --- | --- | --- |
| **S1: `adbd` restart storm** | `(steady: epoch=1, cnt=1, sup=0)` → `0000` empty collapse → `0000` idle → phone re-appears (`cnt=1`) → second phone plugs in (`cnt=2`) | Step 1: `epoch=2, sup=1, allow=0` · Step 2: `sup=1, allow=0` · Step 3: `allow=0, sup=0` (baseline!) · Step 4: `allow=1` (genuine hotplug!) |
| **S2: USB plug-in during active Wi-Fi mirror** | `(same=1, a=Wi-Fi online active, b=USB online idle)` → `(same=1, a=Wi-Fi online idle, b=USB online idle)` | Active Wi-Fi kept (`1`), then once idle USB wins (`2`) |
| **S3: Mixed `adb reverse --list` sweep** | `[tcp:8080, scrcpy_deadbeef, scrcpy_am_, other-dev scrcpy_am_1234, live scrcpy_am_abcd, stale scrcpy_am_9999]` | Only `scrcpy_am_9999` returns `DELETE_STALE_OWN (5)`; all 5 others kept |
| **S4: Razr cover vs inner physical parity** | `avail=(1512,900)`, `inner=(1080×2640, 2.65")`, `cover=(1056×1066, 2.59")`, `saved_scale=0` | `cover_w = 359pt`, `inner_w = 368pt` (same ~138.6–138.9 pt/in parity instead of blowing cover up to `891pt`) |

## 4. Negative Controls & Planned Stage 3 Mutants

- **10 AnTT negative controls** (`prove.py`) inject bugs directly into `src/main.rt` (drop epoch suppression, auto-mirror during suppression, drop active Wi-Fi protection, accept VPN `tun*`, drop `am_` prefix check, delete live tunnel, lower `180pt` floor, lower `16pt` delta, drop `visibleFrame` height clamp, fold parity returning `0` on valid input) and assert AnTT rejects every single one.
- **13 Stage 3 source mutants** (`mutations.json`) target the planned `core/crates/amirror-proto/src/{track,dedup,route,reverse,geometry}.rs` implementation for `replay.py --run-mutants` after Stage 2 builds `amirror-p1-replay`.
