import Foundation
import UserNotifications

@main
struct NotificationDeliverySmoke {
    static func main() throws {
        for (field, playsSound) in [(", \"audible\": true", true), (", \"audible\": false", false), ("", false)] {
            let json = """
                {"access": true, "ready": true, "events": [
                    {"app": "example.chat", "token": "79f1e770-0d49-4b91-ad83-cf61684f3352",
                     "reply": true\(field)}
                ]}
                """
            let poll = try JSONDecoder().decode(NotificationPoll.self, from: Data(json.utf8))
            let event = poll.events[0]
            precondition(event.app == "example.chat" && event.reply)
            let content = UNMutableNotificationContent()
            event.configureDelivery(content)
            precondition(content.interruptionLevel == (playsSound ? .active : .passive))
            precondition((content.sound != nil) == playsSound)
            let options = NotificationPoll.foregroundOptions(for: content)
            precondition(options == (playsSound ? [.banner, .list, .sound] : [.list]))
        }
        print("Notification delivery fixtures passed.")
    }
}
