import Foundation

@main
struct FramePreferenceSmoke {
    static func main() throws {
        let fresh = MirrorProfile()
        precondition(fresh.preferredFrame == .plain && !fresh.keepsPhoneScreenAwake)
        precondition(!fresh.arguments.contains { $0.hasPrefix("--screen-off-timeout=") })
        let prior = Data(#"{"quality":"Balanced","fps":30,"audio":false,"display":1,"reconnect":false}"#.utf8)
        var profile = try JSONDecoder().decode(MirrorProfile.self, from: prior)
        precondition(profile.preferredFrame == .plain && profile.display == 1 && profile.fps == 30)
        precondition(profile.sharedClipboard && !profile.arguments.contains("--no-clipboard-autosync"))
        precondition(!profile.keepsPhoneScreenAwake)
        precondition(!profile.arguments.contains { $0.hasPrefix("--screen-off-timeout=") })
        profile.keepsPhoneScreenAwake = true
        let awake = try JSONDecoder().decode(MirrorProfile.self, from: JSONEncoder().encode(profile))
        precondition(awake.keepsPhoneScreenAwake && awake.arguments.contains("--screen-off-timeout=2147483"))
        profile.keepsPhoneScreenAwake = false
        precondition(!profile.arguments.contains { $0.hasPrefix("--screen-off-timeout=") })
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
        print("Frame, clipboard and screen awake preferences preserve legacy defaults and round-trip.")
    }
}
