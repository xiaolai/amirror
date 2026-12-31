using Spina.Generated;

namespace Amirror.Windows.Core;

public sealed record AndroidDeviceRow(
    string Id,
    string Serial,
    string DisplayName,
    string TransportLabel,
    bool Online,
    string Resolution,
    string? HardwareSerial = null)
{
    public bool Unauthorized => !Online && string.Equals(TransportLabel, "Unauthorized", StringComparison.OrdinalIgnoreCase);
    public string StatusBadge => Online ? "Online" : TransportLabel;
}

public sealed record LaunchableApp(string Id, string Name, bool IsFavorite = false);

public sealed record RemoteFileEntry(string Name, bool Directory, long? SizeBytes = null)
{
    public string KindLabel => Directory ? "Folder" : "File";
    public string SizeLabel => Directory
        ? "--"
        : SizeBytes is long bytes ? FormatBytes(bytes) : "--";

    private static string FormatBytes(long bytes)
    {
        if (bytes < 1024) return $"{bytes} B";
        if (bytes < 1024 * 1024) return $"{bytes / 1024.0:F1} KB";
        if (bytes < 1024 * 1024 * 1024) return $"{bytes / (1024.0 * 1024.0):F1} MB";
        return $"{bytes / (1024.0 * 1024.0 * 1024.0):F2} GB";
    }
}

public sealed record FileTransferRow(
    string Id,
    string Direction,
    string Name,
    string RemoteFolder,
    string LocalPath,
    ulong TotalBytes,
    ulong TransferredBytes,
    string State,
    string? FailureReason = null)
{
    public bool IsActive => State is "queued" or "running";
    public string StateLabel => State switch
    {
        "queued" => "Queued",
        "running" => "Running",
        "completed" => "Done",
        "cancelled" => "Cancelled",
        "failed" => string.IsNullOrWhiteSpace(FailureReason) ? "Failed" : $"Failed: {FailureReason}",
        _ => State,
    };
}

public sealed record TrustedCastEntry(string DeviceId, string Name, string? BoundAdbDeviceId = null);

public sealed record ShortcutRow(string Keys, string Action, string Scope);

public enum NavSection
{
    Devices = 0,
    Apps = 1,
    Files = 2,
    Settings = 3,
    Help = 4,
}

public sealed class AppSettingsModel
{
    public string VideoQuality { get; set; } = SpinaDefaults.MirrorVideoQuality;
    public int TargetFps { get; set; } = (int)SpinaDefaults.MirrorFps;
    public bool AudioEnabled { get; set; } = SpinaDefaults.MirrorAudioEnabled;
    public bool AutoReconnect { get; set; } = SpinaDefaults.MirrorAutoReconnect;
    public bool KeepScreenAwake { get; set; } = SpinaDefaults.MirrorKeepPhoneScreenAwake;
    public bool DirectHidKeyMode { get; set; }
    public string ClipboardSyncMode { get; set; } = ClipboardPrivacyPolicy.NormalizeMode(SpinaDefaults.MirrorClipboardSyncMode);
    public bool NotificationsEnabled { get; set; }
    public bool NotificationRepliesEnabled { get; set; }
    public string NotificationAllowedApps { get; set; } = string.Empty;
    public bool KeepRunningInTray { get; set; } = SpinaDefaults.AppKeepRunningInTray;

    public (int MaxSize, int BitRate) QualityPreset() => VideoQuality switch
    {
        "LowLatency" => (1280, 4_000_000),
        "HighDetail" => (2560, 16_000_000),
        _ => (1920, 8_000_000),
    };
}
