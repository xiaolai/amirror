import Foundation

/// Runtime lookup over the Spina-generated `Generated/Localizable.xcstrings` catalog.
public enum SpinaStrings {
    public static let supportedLocales = ["en", "zh-Hans"]
    private static let catalogFileName = "Localizable.xcstrings"

    private static let entries: [String: [String: String]] = loadCatalog()

    public static func tr(
        _ key: String,
        locale: String? = nil,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        guard let localizations = entries[key] else {
            return key
        }
        let resolved: String
        if let locale {
            resolved = locale.lowercased().hasPrefix("zh") ? "zh-Hans" : "en"
        } else {
            resolved = Bundle.preferredLocalizations(
                from: supportedLocales,
                forPreferences: preferredLanguages
            ).first ?? "en"
        }
        if resolved == "zh-Hans", let zh = localizations["zh-Hans"] {
            return zh
        }
        return localizations["en"] ?? key
    }

    private final class BundleFinder {}

    private static let resourceBundleName = "AmirrorMac_SpinaGenerated.bundle"

    private static func locateCatalogURL() -> URL? {
        if let direct = Bundle.main.url(forResource: "Localizable", withExtension: "xcstrings") {
            return direct
        }
        if let resourceURL = Bundle.main.resourceURL {
            let bundled = resourceURL.appendingPathComponent(resourceBundleName)
            if let bundle = Bundle(url: bundled),
               let url = bundle.url(forResource: "Localizable", withExtension: "xcstrings") {
                return url
            }
            let loose = resourceURL.appendingPathComponent(catalogFileName)
            if FileManager.default.fileExists(atPath: loose.path) {
                return loose
            }
        }
        let siblingDirs = [
            Bundle.main.bundleURL.deletingLastPathComponent(),
            Bundle(for: BundleFinder.self).bundleURL.deletingLastPathComponent(),
        ]
        for dir in siblingDirs {
            let candidate = dir.appendingPathComponent(resourceBundleName)
            if let bundle = Bundle(url: candidate),
               let url = bundle.url(forResource: "Localizable", withExtension: "xcstrings") {
                return url
            }
        }
        return nil
    }

    private static func loadCatalog() -> [String: [String: String]] {
        guard let url = locateCatalogURL(),
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let strings = root["strings"] as? [String: Any] else {
            return [:]
        }

        var result: [String: [String: String]] = [:]
        result.reserveCapacity(strings.count)
        for (key, value) in strings {
            guard let item = value as? [String: Any],
                  let locs = item["localizations"] as? [String: Any] else {
                continue
            }
            var table: [String: String] = [:]
            for (lang, locValue) in locs {
                guard let locDict = locValue as? [String: Any],
                      let unit = locDict["stringUnit"] as? [String: Any],
                      let str = unit["value"] as? String else {
                    continue
                }
                table[lang] = str
            }
            result[key] = table
        }
        return result
    }
}
