# aMirror v2 Phase 3 Formal Design Atlas (`amirror_p3`)

## Loop Map

1. **Helper↔ADB Atomic Handoff (`handoff_*`)**: `NONE (0) -> HELPER (1) -> HANDOFF_PROBING (3) -> ADB (2)`. Keeps Helper stream live and rendering throughout probing and rollback (`ADB_FAILED -> HELPER`), ensuring `active_sessions <= 1` at every transition and resetting held keyboard modifiers strictly on atomic swap (`3 -> 2` with `adb_ready == 1`) or session teardown. `HandoffCoordinator::apply` explicitly guards `ADB_FIRST_FRAME` with `adb_ready == 0` so Helper stays live and modifiers are not reset while still probing.
2. **Helper Cast (`amirror-cast`)**:
   - `CastTrustStore` (`cast_trust_check`) blocks empty device IDs on targeted bindings (`has_target == 1`), hijacking another device's bound ADB window, and cross-binding mismatches.
   - Wire frame classifier (`cast_frame_classify`) enforces exact byte limits for `AMS\x01` (64 KiB), `AMC\x01` text (262,130 B), `AMC\x01` PNG (8 MiB), `AMV\x01` (8 MiB), and JPEG control frames (8 MiB).
   - Security lock (`cast_control_allowed`) permits remote controls **only** in JPEG-25fps mode with pinned TLS cert, constant-time HMAC match, active controls, and unlocked screen.
3. **Clipboard Privacy & Trust (`amirror-clipboard`)**:
   - `clip_privacy_allow_read`: `Off (0)` never reads pasteboard; `Text Only (1)` blocks images; `Text & Images (2)` allows images; locked screen, concealed/transient types, `IS_SENSITIVE`, and sensitive password-manager sources all fail closed before bytes are read.
   - `clip_arbitrate_incoming`: drops sensitive clips (`3`), active echo suppressions (`1`), and dedup/origin echoes (`2`).
   - `clip_api37_device_id`: always normalizes to `DEFAULT_DEVICE_ID = 0` (never `-1`).
   - `clip_provider_trust_check`: enforces serial, active user, APK SHA-256, authority owner, and monolithic `base.apk` or exits `77`.
4. **File Containment (`amirror-files`)**: rejects empty/`.`/`..`/slash/NUL/staging-prefix names, enforces `cd -P` containment under `/sdcard` with zero symlinks or traversals, and refuses overwrites/case-insensitive collisions or commits during quit lock.
5. **Notification Bridge (`amirror-notify`)**: `BridgeProvider` v2 polls only while enabled, mirror window closed, ADB connected, and inside the `15s` lease; replies require explicit opt-in, valid conversation title, `< 120s` token TTL, and `1..=4096` UTF-8 bytes.

## Escalation Matrix

| Trigger | Action |
|---|---|
| `cast_control_allowed == 0` | Reject control packet silently; keep stream view-only |
| `clip_provider_trust_check == 77` | Block clipboard/notify provider access immediately |
| `file_path_contained == 0` | Reject transfer before touching filesystem |
| `notify_should_poll == 0` | Stop polling until mirror closes or lease refreshes |
| `handoff_next_owner` on `ADB_FAILED` | Roll back seamlessly to `HELPER` without blanking window |
