# Android notification delivery on macOS

The companion skips ongoing notifications, foreground-service notifications, progress-category
notifications, and posts Android ranks as blocked. Each listening session remembers the Android
keys of active notifications from allowed apps in the current profile. The initial snapshot
supplies keys only for deduplication. It queues no alerts and retains no notification text.

When a post sets Android's only-alert-once flag, updates to the same active key produce no new
Mac alert. If an update arrives before the first alert is polled, that alert can still appear.
An update invalidates the previous reply token and removes its reply action from any queued
alert. Updates that become ineligible also drop the queued alert. Once Android removes a
notification, a new post using the same key can alert again.

Mac banners and the default Mac sound require default or higher Android importance, a channel
sound, and Android's recorded sound or vibration for that specific post. Other eligible posts
go quietly to Notification Center, including when Android ranking or the poll response's
audible field is missing. macOS notification and Focus settings still apply.
[Android notification rankings](https://developer.android.com/reference/android/service/notification/NotificationListenerService.Ranking), [Apple interruption levels](https://developer.apple.com/documentation/usernotifications/unnotificationinterruptionlevel)

The poll sends the source package, an opaque token, reply availability, and a single audible
flag. Notification titles and bodies stay out of the poll. Opening the reply composer still
requires separate consent to share the conversation title and Android-side validation of the
active notification and reply action.

On macOS, notification policy, `BridgeProvider` v2 URI construction, `15s` poll leases, `120s`
reply TTLs, future-timestamp rejection, and control/bidi format-character filtering live in
[`core/crates/amirror-notify`](../core/crates/amirror-notify/src/lib.rs). The SwiftPM host client
[`NotificationBridgeClient.swift`](../apps/apple/Sources/AmirrorMac/App/NotificationBridgeClient.swift)
delegates per-device allowed package ID persistence to `ProfileStore` v2 (`profiles.json`, with
read-only one-time migration from legacy `UserDefaults` key
`amirror.notifyAllowedApps.v1.<deviceKey>`), pauses polling while a mirror window is open or
disabled, displays a privacy-safe generic macOS notification body (`New notification on Android`
with the app name), and validates inline replies before forwarding them through `amirror-core`.

Run the notification unit tests with `cargo test -p amirror-notify` and
`scripts/verify-apple.sh` (or `swift test --package-path apps/apple` with `AMIRROR_CORE_LIB` set).
The [Android fixture](../tests/android/notifications/smoke.py) exercises `app.amirror/.notifications.MirrorListener` via `app.amirror/.notifications.BridgeProvider` (in unified `amirror.apk`) on a
dedicated emulator.
