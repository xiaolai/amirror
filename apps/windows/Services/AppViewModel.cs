using System.Collections.ObjectModel;
using System.Text;
using System.Text.Json;
using Amirror.Windows.Core;
using CommunityToolkit.Mvvm.ComponentModel;

namespace Amirror.Windows.Services;

public sealed partial class AppViewModel : ObservableObject, IDisposable
{
    private AmirrorCoreSession? _core;

    public NavigationState Navigation { get; } = new();
    public AppSettingsModel Settings { get; } = new();
    public WasapiAudioBridge AudioBridge { get; } = new();
    public ClipboardPrivacyBridge ClipboardBridge { get; } = new();

    public ObservableCollection<AndroidDeviceRow> Devices { get; } = [];
    public ObservableCollection<LaunchableApp> Apps { get; } = [];
    public ObservableCollection<RemoteFileEntry> RemoteFiles { get; } = [];
    public ObservableCollection<FileTransferRow> TransferQueue { get; } = [];
    public ObservableCollection<CapabilityEntry> Capabilities { get; } = [];
    public ObservableCollection<ShortcutRow> Shortcuts { get; } = [];
    public ObservableCollection<string> RemoteFolderSegments { get; } = ["sdcard", "Download"];

    [ObservableProperty] private string _coreStatus = "Initializing...";
    [ObservableProperty] private bool _coreAvailable;
    [ObservableProperty] private string _statusMessage = "No Android device connected";
    [ObservableProperty] private string _deviceBannerMessage = "Connect an Android device via USB or Wi-Fi ADB to begin mirroring.";
    [ObservableProperty] private bool _isPreviewFixtureMode;
    [ObservableProperty] private AndroidDeviceRow? _selectedDevice;
    [ObservableProperty] private bool _isInspectorOpen = true;
    [ObservableProperty] private bool _canGoBack;
    [ObservableProperty] private string _searchQuery = string.Empty;
    [ObservableProperty] private string _appsFilter = string.Empty;
    [ObservableProperty] private string _appsStatus = "Connect an online Android device to query installed apps.";
    [ObservableProperty] private string _filesStatus = "Ready — connect an online Android device to browse /sdcard.";
    [ObservableProperty] private string _clipboardStatus = ClipboardPrivacyPolicy.AgentAbsentWarning;
    [ObservableProperty] private string _updateStatus = "Managed via WinGet / App Installer (manifest template — code signing pending).";
    [ObservableProperty] private string _audioStatus = "Raw PCM fallback (Opus disabled in Windows core build)";
    [ObservableProperty] private string _notificationStatus = "Ready";
    [ObservableProperty] private string _mirrorStageTitle = "No Device Attached";
    [ObservableProperty] private string _mirrorStageDetail = "D3D11VA SwapChainPanel ready. Connect a device over USB or Wi-Fi ADB (zero fake frames).";
    [ObservableProperty] private bool _mirrorConnected;

    // Bindable settings properties synced to Settings model
    [ObservableProperty] private string _videoQuality = "Balanced";
    [ObservableProperty] private int _targetFps = 60;
    [ObservableProperty] private bool _audioEnabled = true;
    [ObservableProperty] private bool _autoReconnect = true;
    [ObservableProperty] private bool _keepScreenAwake;
    [ObservableProperty] private bool _directHidKeyMode;
    [ObservableProperty] private string _clipboardSyncMode = "textAndImages";
    [ObservableProperty] private bool _notificationsEnabled;
    [ObservableProperty] private bool _notificationRepliesEnabled;
    [ObservableProperty] private string _notificationAllowedApps = string.Empty;
    [ObservableProperty] private bool _keepRunningInTray;

    public string ClipboardDisplayLabel => ClipboardPrivacyPolicy.DisplayLabel(ClipboardSyncMode);
    public string DeviceCountLabel => Devices.Count == 1 ? "1 device" : $"{Devices.Count} devices";
    public bool HasSelectedOnlineDevice => SelectedDevice?.Online == true;
    public bool ShowClipboardAgentWarning => !ClipboardBridge.IsAgentActive && ClipboardSyncMode != "off";
    public string AudioBridgeSummary => AudioBridge.StatusSummary;
    public Microsoft.UI.Xaml.Visibility EmptyFilesVisibility =>
        RemoteFiles.Count == 0 ? Microsoft.UI.Xaml.Visibility.Visible : Microsoft.UI.Xaml.Visibility.Collapsed;
    public Microsoft.UI.Xaml.Visibility EmptyQueueVisibility =>
        TransferQueue.Count == 0 ? Microsoft.UI.Xaml.Visibility.Visible : Microsoft.UI.Xaml.Visibility.Collapsed;

    public void Initialize(LaunchOptions options)
    {
        RemoteFiles.CollectionChanged += (_, _) => OnPropertyChanged(nameof(EmptyFilesVisibility));
        TransferQueue.CollectionChanged += (_, _) => OnPropertyChanged(nameof(EmptyQueueVisibility));
        LoadStaticCatalogs();
        ApplySettingsFromModel();

        IsInspectorOpen = options.OpenInspector;
        Navigation.IsInspectorOpen = options.OpenInspector;

        if (options.EnableSettingsToggles)
        {
            KeepScreenAwake = true;
            DirectHidKeyMode = true;
            NotificationsEnabled = true;
            NotificationRepliesEnabled = true;
            KeepRunningInTray = true;
            NotificationAllowedApps = "org.mozilla.firefox, com.slack";
        }

        CoreAvailable = AmirrorCoreSession.TryOpen(out _core, out var msg);
        CoreStatus = msg;
        AudioStatus = AudioBridge.StatusSummary;
        NotificationStatus = App.Notifications.StatusSummary;
        ClipboardBridge.PushPrivacyToCore(_core, ClipboardSyncMode);

        if (!string.IsNullOrWhiteSpace(options.PreviewAdbDevicesFile) && File.Exists(options.PreviewAdbDevicesFile))
        {
            LoadPreviewFixture(options.PreviewAdbDevicesFile);
        }
        else
        {
            RefreshDevices();
        }
    }

    private void LoadStaticCatalogs()
    {
        Capabilities.Clear();
        foreach (var cap in CapabilityCatalog.Entries)
        {
            Capabilities.Add(cap);
        }

        Shortcuts.Clear();
        Shortcuts.Add(new("F5", "Refresh ADB device list", "Global"));
        Shortcuts.Add(new("Ctrl+F", "Focus titlebar search", "Global"));
        Shortcuts.Add(new("Alt+Left", "Navigate back", "Global"));
        Shortcuts.Add(new("Ctrl+1", "Devices Hub", "Navigation"));
        Shortcuts.Add(new("Ctrl+2", "Apps Launcher", "Navigation"));
        Shortcuts.Add(new("Ctrl+3", "Files Transfer", "Navigation"));
        Shortcuts.Add(new("Ctrl+4", "Settings", "Navigation"));
        Shortcuts.Add(new("Esc / Enter", "Dismiss / confirm dialog", "Dialogs"));
    }

    private void ApplySettingsFromModel()
    {
        VideoQuality = Settings.VideoQuality;
        TargetFps = Settings.TargetFps;
        AudioEnabled = Settings.AudioEnabled;
        AutoReconnect = Settings.AutoReconnect;
        KeepScreenAwake = Settings.KeepScreenAwake;
        DirectHidKeyMode = Settings.DirectHidKeyMode;
        ClipboardSyncMode = Settings.ClipboardSyncMode;
        NotificationsEnabled = Settings.NotificationsEnabled;
        NotificationRepliesEnabled = Settings.NotificationRepliesEnabled;
        NotificationAllowedApps = Settings.NotificationAllowedApps;
        KeepRunningInTray = Settings.KeepRunningInTray;
    }

    partial void OnVideoQualityChanged(string value) => Settings.VideoQuality = value;
    partial void OnTargetFpsChanged(int value) => Settings.TargetFps = value;
    partial void OnAudioEnabledChanged(bool value) => Settings.AudioEnabled = value;
    partial void OnAutoReconnectChanged(bool value) => Settings.AutoReconnect = value;
    partial void OnKeepScreenAwakeChanged(bool value) => Settings.KeepScreenAwake = value;
    partial void OnDirectHidKeyModeChanged(bool value) => Settings.DirectHidKeyMode = value;
    partial void OnNotificationsEnabledChanged(bool value) => Settings.NotificationsEnabled = value;
    partial void OnNotificationRepliesEnabledChanged(bool value) => Settings.NotificationRepliesEnabled = value;
    partial void OnNotificationAllowedAppsChanged(string value) => Settings.NotificationAllowedApps = value;
    partial void OnKeepRunningInTrayChanged(bool value) => Settings.KeepRunningInTray = value;

    partial void OnClipboardSyncModeChanged(string value)
    {
        var normalized = ClipboardPrivacyPolicy.NormalizeMode(value);
        Settings.ClipboardSyncMode = normalized;
        OnPropertyChanged(nameof(ClipboardDisplayLabel));
        OnPropertyChanged(nameof(ShowClipboardAgentWarning));
        ClipboardBridge.PushPrivacyToCore(_core, normalized);
        ClipboardStatus = normalized == "off"
            ? "Clipboard sync is turned off."
            : ClipboardPrivacyPolicy.AgentAbsentWarning;
    }

    partial void OnSelectedDeviceChanged(AndroidDeviceRow? value)
    {
        OnPropertyChanged(nameof(HasSelectedOnlineDevice));
        if (value is null)
        {
            MirrorStageTitle = "No Device Attached";
            MirrorStageDetail = "D3D11VA SwapChainPanel ready. Connect a device over USB or Wi-Fi ADB (zero fake frames).";
        }
        else if (!value.Online)
        {
            MirrorStageTitle = $"{value.DisplayName} ({value.TransportLabel})";
            MirrorStageDetail = "Device is not authorized/online. Resolve ADB prompt on the handset and press Refresh.";
        }
        else
        {
            MirrorStageTitle = $"{value.DisplayName} — Ready";
            MirrorStageDetail = "SwapChainPanel initialized (H.264/HEVC). Hardware D3D11VA NV12 decode completes in live session Phase 2.";
        }
    }

    public void SyncNavFlags()
    {
        CanGoBack = Navigation.CanGoBack;
        IsInspectorOpen = Navigation.IsInspectorOpen;
    }

    public string? LocateAdbPath()
    {
        var env = Environment.GetEnvironmentVariable("ADB");
        if (!string.IsNullOrWhiteSpace(env) && File.Exists(env))
        {
            return env;
        }

        var localAdb = Path.Combine(AppContext.BaseDirectory, "adb.exe");
        if (File.Exists(localAdb))
        {
            return localAdb;
        }

        var pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        foreach (var dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            var candidate = Path.Combine(dir.Trim(), "adb.exe");
            if (File.Exists(candidate))
            {
                return candidate;
            }
        }

        return null;
    }

    private void LoadPreviewFixture(string fixturePath)
    {
        var content = File.ReadAllText(fixturePath, Encoding.UTF8);
        var parsed = AdbDeviceListParser.Parse(content);
        ReplaceDevices(parsed);
        IsPreviewFixtureMode = true;
        DeviceBannerMessage = "Layout preview fixture loaded via --preview-adb-devices-file (no live hardware device attached).";
        StatusMessage = $"{parsed.Count} preview fixture rows loaded";
    }

    public void RefreshDevices()
    {
        IsPreviewFixtureMode = false;
        if (_core is null)
        {
            Devices.Clear();
            SelectedDevice = null;
            OnPropertyChanged(nameof(DeviceCountLabel));
            StatusMessage = "Core library unavailable";
            DeviceBannerMessage = "Place amirror_core.dll alongside Amirror.Windows.exe to enable ADB discovery and mirroring.";
            return;
        }

        var adbPath = LocateAdbPath();
        if (adbPath is null)
        {
            Devices.Clear();
            SelectedDevice = null;
            OnPropertyChanged(nameof(DeviceCountLabel));
            StatusMessage = "No Android device connected (adb.exe not found)";
            DeviceBannerMessage = "adb.exe was not found on PATH or beside the app. Install Android Platform-Tools or set ADB env var.";
            return;
        }

        try
        {
            var res = _core.AdbExec(adbPath, ["devices", "-l"], timeoutMs: 5000);
            if (!res.Ok || res.Status != 0)
            {
                var err = res.Error ?? Encoding.UTF8.GetString(res.Stderr).Trim();
                StatusMessage = string.IsNullOrEmpty(err) ? $"adb devices exited {res.Status}" : err;
                return;
            }

            var text = Encoding.UTF8.GetString(res.Stdout);
            var parsed = AdbDeviceListParser.Parse(text);
            ReplaceDevices(parsed);
            var online = parsed.Count(d => d.Online);
            StatusMessage = online == 0 ? "No Android device connected" : $"{online} {(online == 1 ? "device" : "devices")} ready";
            DeviceBannerMessage = online == 0
                ? "No online Android device detected. Enable USB debugging or pair via Wi-Fi Cast."
                : "Select a device to inspect capabilities, browse files, or open the mirror stage.";
        }
        catch (Exception ex)
        {
            StatusMessage = $"Device scan failed: {ex.Message}";
        }
    }

    private void ReplaceDevices(IReadOnlyList<AndroidDeviceRow> rows)
    {
        var previousSerial = SelectedDevice?.Serial;
        Devices.Clear();
        foreach (var row in rows)
        {
            Devices.Add(row);
        }

        SelectedDevice = Devices.FirstOrDefault(d => d.Serial == previousSerial) ?? Devices.FirstOrDefault();
        OnPropertyChanged(nameof(DeviceCountLabel));
    }

    public (bool Ok, string Message) ParseCastPairingUrl(string pairingUrl)
    {
        if (_core is null)
        {
            return (false, "Core library unavailable.");
        }

        try
        {
            var raw = _core.DispatchJson(new { op = "cast_pairing_parse", qr = pairingUrl });
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;
            if (root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean())
            {
                var host = root.GetProperty("host").GetString();
                var port = root.GetProperty("port").GetInt32();
                return (true, $"Parsed Helper pairing target {host}:{port} (TLS P-256 pinned).");
            }

            var err = root.TryGetProperty("error", out var errEl) ? errEl.GetString() : "Invalid pairing URL";
            return (false, err ?? "Invalid pairing URL");
        }
        catch (Exception ex)
        {
            return (false, ex.Message);
        }
    }

    public void RefreshRemoteFiles()
    {
        var dev = SelectedDevice;
        var adb = LocateAdbPath();
        if (_core is null || dev is null || !dev.Online || adb is null)
        {
            FilesStatus = "Connect an online Android device (with adb.exe) to browse /sdcard.";
            return;
        }

        var folderRel = string.Join('/', RemoteFolderSegments.Skip(1));
        try
        {
            var raw = _core.DispatchJson(new
            {
                op = "files_list",
                adb_path = adb,
                port = 5037,
                serial = dev.Serial,
                folder = folderRel,
            });
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;
            if (!(root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean()))
            {
                FilesStatus = root.TryGetProperty("error", out var errEl) ? errEl.GetString() ?? "List failed" : "List failed";
                return;
            }

            RemoteFiles.Clear();
            if (root.TryGetProperty("entries", out var entries) && entries.ValueKind == JsonValueKind.Array)
            {
                foreach (var entry in entries.EnumerateArray())
                {
                    var name = entry.GetProperty("name").GetString() ?? "";
                    var isDir = entry.TryGetProperty("directory", out var dEl) && dEl.GetBoolean();
                    RemoteFiles.Add(new RemoteFileEntry(name, isDir));
                }
            }
            FilesStatus = $"{RemoteFiles.Count} items in /sdcard/{folderRel}";
        }
        catch (Exception ex)
        {
            FilesStatus = $"File list error: {ex.Message}";
        }
    }

    public void Dispose()
    {
        AudioBridge.Stop();
        _core?.Dispose();
        _core = null;
    }
}
