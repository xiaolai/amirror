import Foundation
import UserNotifications

struct NotificationPoll: Decodable, Sendable {
    struct Event: Decodable, Sendable {
        let app: String
        let token: UUID
        let reply: Bool
        private let audible: Bool?

        func configureDelivery(_ content: UNMutableNotificationContent) {
            let playsSound = audible == true
            content.interruptionLevel = playsSound ? .active : .passive
            content.sound = playsSound ? .default : nil
        }
    }

    let access: Bool
    let ready: Bool
    let events: [Event]

    static func foregroundOptions(for content: UNNotificationContent) -> UNNotificationPresentationOptions {
        content.interruptionLevel == .active && content.sound != nil ? [.banner, .list, .sound] : [.list]
    }
}
