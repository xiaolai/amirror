using System.Globalization;
using System.Reflection;
using System.Xml.Linq;

namespace Amirror.Windows.Services;

/// <summary>
/// Runtime lookup over Spina-generated RESW string tables (works unpackaged and in unit tests).
/// </summary>
public static class SpinaStrings
{
    private const string EnResourcePath = "Generated/Strings/en-US/Resources.resw";
    private const string ZhHansResourcePath = "Generated/Strings/zh-Hans/Resources.resw";

    private const string EnLogicalName = "Amirror.Generated.Strings.en-US.Resources.resw";
    private const string ZhHansLogicalName = "Amirror.Generated.Strings.zh-Hans.Resources.resw";

    private static readonly Lazy<IReadOnlyDictionary<string, string>> EnTable =
        new(() => LoadReswTable(EnLogicalName, EnResourcePath));

    private static readonly Lazy<IReadOnlyDictionary<string, string>> ZhHansTable =
        new(() => LoadReswTable(ZhHansLogicalName, ZhHansResourcePath));

    public static string Get(string key) => Get(key, null);

    public static string Get(string key, string? cultureName)
    {
        if (string.IsNullOrEmpty(key))
        {
            return string.Empty;
        }

        var culture = cultureName ?? CultureInfo.CurrentUICulture.Name;
        if (culture.StartsWith("zh", StringComparison.OrdinalIgnoreCase) &&
            ZhHansTable.Value.TryGetValue(key, out var zhValue))
        {
            return zhValue;
        }

        return EnTable.Value.TryGetValue(key, out var enValue) ? enValue : key;
    }

    public static string DeviceStatus(bool online, string transport) =>
        online ? Get("status_online")
        : string.Equals(transport, "Unauthorized", StringComparison.OrdinalIgnoreCase) ? Get("status_unauthorized")
        : string.Equals(transport, "Offline", StringComparison.OrdinalIgnoreCase) || string.IsNullOrWhiteSpace(transport) ? Get("status_offline")
        : transport;

    public static string FavoriteLabel(bool isFavorite) =>
        Get(isFavorite ? "apps_remove_favorite" : "apps_add_favorite");

    public static string FileKind(bool isDirectory) =>
        Get(isDirectory ? "files_kind_folder" : "files_kind_file");

    public static string TransferState(string state, string? failureReason) => state switch
    {
        "queued" => Get("files_state_queued"),
        "running" => Get("files_state_running"),
        "completed" => Get("files_state_completed"),
        "cancelled" => Get("files_state_cancelled"),
        "failed" => string.IsNullOrWhiteSpace(failureReason)
            ? Get("files_state_failed")
            : Get("files_state_failed_fmt").Replace("{reason}", failureReason),
        _ => state,
    };

    private static IReadOnlyDictionary<string, string> LoadReswTable(string logicalName, string relativePath)
    {
        var assembly = Assembly.GetExecutingAssembly();
        using var stream = assembly.GetManifestResourceStream(logicalName);
        if (stream is not null)
        {
            return ParseResw(stream);
        }

        var diskPath = Path.Combine(AppContext.BaseDirectory, relativePath.Replace('/', Path.DirectorySeparatorChar));
        if (File.Exists(diskPath))
        {
            using var fileStream = File.OpenRead(diskPath);
            return ParseResw(fileStream);
        }

        return new Dictionary<string, string>(StringComparer.Ordinal);
    }

    private static IReadOnlyDictionary<string, string> ParseResw(Stream stream)
    {
        var doc = XDocument.Load(stream);
        var table = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var data in doc.Root?.Elements("data") ?? [])
        {
            var name = data.Attribute("name")?.Value;
            var value = data.Element("value")?.Value;
            if (!string.IsNullOrEmpty(name) && value is not null)
            {
                table[name] = value;
            }
        }
        return table;
    }
}
