import Foundation

@main
struct FramePreferenceSmoke {
    static func main() throws {
        precondition(MirrorProfile().preferredFrame == .plain)
        let prior = Data(#"{"quality":"Balanced","fps":30,"audio":false,"display":1,"reconnect":false}"#.utf8)
        var profile = try JSONDecoder().decode(MirrorProfile.self, from: prior)
        precondition(profile.preferredFrame == .plain && profile.display == 1 && profile.fps == 30)
        precondition(profile.sharedClipboard && !profile.arguments.contains("--no-clipboard-autosync"))
        profile.sharedClipboard = false
        precondition(profile.arguments.contains("--no-clipboard-autosync"))
        let privateProfile = try JSONDecoder().decode(MirrorProfile.self, from: JSONEncoder().encode(profile))
        precondition(!privateProfile.sharedClipboard)
        for style in DeviceFrameStyle.allCases {
            profile.preferredFrame = style
            let data = try JSONEncoder().encode(profile)
            let restored = try JSONDecoder().decode(MirrorProfile.self, from: data)
            precondition(restored.preferredFrame == style)
        }
        print("Fresh and legacy frames default off; explicit choices round-trip.")
    }
}
