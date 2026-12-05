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

Run the host delivery fixtures with
[NotificationDelivery.swift](../macos/Host/Notifications/NotificationDelivery.swift) and
[NotificationDeliverySmoke.swift](../tests/macos/NotificationDeliverySmoke.swift) compiled together
using `swiftc`. The [Android fixture](../tests/android/notifications/smoke.py) exercises the
listener on a dedicated emulator.
