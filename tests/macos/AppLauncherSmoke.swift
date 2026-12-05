import Foundation

@main
struct AppLauncherSmoke {
    @MainActor static func main() throws {
        let first = LaunchableApp(id: "org.example.chat", name: "聊天")
        let second = LaunchableApp(id: "org.example.tool", name: "A third-party app name with over thirty characters")
        let raw = """
        [server] INFO: List of apps:
         * 聊天                             org.example.chat
         - A third-party app name with over thirty characters
                                          org.example.tool
         - Another name                   org.example.tool
         - A third-party app name with over thirty characters
                                          org.example.tool
        SDL warning
        """
        let parsed = LaunchableApp.parse(raw)
        precondition(Set(parsed) == Set([first, second]))
        precondition(!LaunchableApp.validPackage("org.bad;false"))
        precondition(!LaunchableApp.validPackage("org.$(id)"))
        precondition(AppLaunchTools.virtualDisplay(in: "[server] INFO: New display: 1600x1200/160 (id=12)") == 12)
        precondition(AppLaunchTools.virtualDisplay(in: "[server] INFO: New display: 1600x1200/160 (id=12)\r") == 12)
        precondition(AppLaunchTools.virtualDisplay(in: "On original display (id=0)") == nil)
        precondition(AppLaunchTools.virtualDisplay(in: "[server] INFO: New display: 1600x1200/160 (id=0)") == nil)
        precondition(AppLaunchTools.virtualDisplay(in: "[server] INFO: New display: 1600x1200/160 (id=2147483648)") == nil)
        precondition(AppLaunchTools.virtualDisplay(in: "other log New display: 1600x1200/160 (id=12)") == nil)

        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let favorites = AndroidAppLauncher(defaults: defaults)
        favorites.toggle(first, deviceID: "One")
        favorites.toggle(second, deviceID: "Two")
        let restored = AndroidAppLauncher(defaults: defaults)
        precondition(restored.favorites["One"] == [first])
        precondition(restored.favorites["Two"] == [second])
        restored.reconcileFavorites(with: [], deviceID: "Two")
        precondition(restored.favorites["Two"] == nil)
        restored.toggle(first, deviceID: "One")
        precondition(AndroidAppLauncher(defaults: defaults).favorites.isEmpty)
        print("App list parsing, package validation, virtual display identification and per-device favorites passed.")
    }
}
