using System.Collections.ObjectModel;
using System.Text;
using System.Text.Json;
using Amirror.Windows.Core;
using CommunityToolkit.Mvvm.ComponentModel;

namespace Amirror.Windows.Services;

public sealed partial class AppViewModel : ObservableObject, IDisposable
{
    private AmirrorCoreSession? _core;
    private readonly List<AndroidDeviceRow> _allDevices = [];
    private bool _hasLoadedRemoteFiles;
    private long _scanGeneration;
    private long _filesScanGeneration;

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
    [ObservableProperty] private bool _hasScanError;
    [ObservableProperty] private string _bannerTitle = "Waiting for Device";
    [ObservableProperty] private Microsoft.UI.Xaml.Controls.InfoBarSeverity _bannerSeverity =
        Microsoft.UI.Xaml.Controls.InfoBarSeverity.Informational;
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
    public string FilesEmptyTitle => _hasLoadedRemoteFiles ? "Folder is empty" : "No remote directory loaded";
    public string FilesEmptyDetail => _hasLoadedRemoteFiles
        ? "No entries were returned for this /sdcard folder."
        : "Select an online Android device (with adb.exe) and press Refresh.";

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
            AutoReconnect = true;
            KeepScreenAwake = true;
            DirectHidKeyMode = true;
        }

        CoreAvailable = AmirrorCoreSession.TryOpen(out _core, out var msg);
        CoreStatus = msg;
        AudioStatus = AudioBridge.StatusSummary;
        NotificationStatus = "PHASE-2: BridgeProvider v2 polling not wired on Windows yet.";
        ClipboardBridge.PushPrivacyToCore(_core, ClipboardSyncMode);

        if (!string.IsNullOrWhiteSpace(options.PreviewAdbDevicesFile) && File.Exists(options.PreviewAdbDevicesFile))
        {
            LoadPreviewFixture(options.PreviewAdbDevicesFile);
        }
        else
        {
            _ = RefreshDevicesAsync();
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
        Shortcuts.Add(new("Ctrl+I", "Toggle Inspector panel", "Global"));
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

    partial void OnSearchQueryChanged(string value)
    {
        Navigation.SearchQuery = value;
        ApplyDeviceFilter();
    }

    partial void OnSelectedDeviceChanged(AndroidDeviceRow? value)
    {
        Interlocked.Increment(ref _filesScanGeneration);
        RemoteFiles.Clear();
        _hasLoadedRemoteFiles = false;
        OnPropertyChanged(nameof(FilesEmptyTitle));
        OnPropertyChanged(nameof(FilesEmptyDetail));
        FilesStatus = value?.Online == true
            ? $"Ready to browse /sdcard on {value.DisplayName}. Press Refresh."
            : "Ready — connect an online Android device to browse /sdcard.";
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
        UpdateBannerState();
    }

    private void UpdateBannerState()
    {
        if (IsPreviewFixtureMode)
        {
            BannerTitle = "Preview Fixture";
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Informational;
        }
        else if (!CoreAvailable)
        {
            BannerTitle = "Core Unavailable";
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Warning;
        }
        else if (HasScanError)
        {
            BannerTitle = "Device Scan Failed";
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Error;
        }
        else if (HasSelectedOnlineDevice)
        {
            BannerTitle = "Device Ready";
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Success;
        }
        else
        {
            BannerTitle = "Waiting for Device";
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Informational;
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
        HasScanError = false;
        IsPreviewFixtureMode = true;
        ReplaceDevices(parsed);
        DeviceBannerMessage = "Layout preview fixture loaded via --preview-adb-devices-file (no live hardware device attached).";
        StatusMessage = $"{parsed.Count} preview fixture rows loaded";
        UpdateBannerState();
    }

    public async Task RefreshDevicesAsync()
    {
        var gen = Interlocked.Increment(ref _scanGeneration);
        IsPreviewFixtureMode = false;
        var core = _core;
        if (core is null)
        {
            HasScanError = false;
            ReplaceDevices([]);
            StatusMessage = "Core library unavailable";
            DeviceBannerMessage = "Place amirror_core.dll alongside Amirror.Windows.exe to enable ADB discovery and mirroring.";
            UpdateBannerState();
            return;
        }

        var adbPath = LocateAdbPath();
        if (adbPath is null)
        {
            HasScanError = false;
            ReplaceDevices([]);
            StatusMessage = "No Android device connected (adb.exe not found)";
            DeviceBannerMessage = "adb.exe was not found on PATH or beside the app. Install Android Platform-Tools or set ADB env var.";
            UpdateBannerState();
            return;
        }

        try
        {
            var res = await Task.Run(() => core.AdbExec(adbPath, ["devices", "-l"], timeoutMs: 5000));
            if (gen != Volatile.Read(ref _scanGeneration))
            {
                return;
            }
            if (!res.Ok || res.Status != 0)
            {
                var err = res.Error ?? Encoding.UTF8.GetString(res.Stderr).Trim();
                var message = string.IsNullOrWhiteSpace(err) ? $"adb devices exited {res.Status}" : err;
                HasScanError = true;
                ReplaceDevices([]);
                StatusMessage = message;
                DeviceBannerMessage = $"ADB scan failed: {message}";
                UpdateBannerState();
                return;
            }

            HasScanError = false;
            var text = Encoding.UTF8.GetString(res.Stdout);
            var parsed = AdbDeviceListParser.Parse(text);
            ReplaceDevices(parsed);
            var online = parsed.Count(d => d.Online);
            StatusMessage = online == 0 ? "No Android device connected" : $"{online} {(online == 1 ? "device" : "devices")} ready";
            DeviceBannerMessage = online == 0
                ? "No online Android device detected. Enable USB debugging or pair via Wi-Fi Cast."
                : "Select a device to inspect capabilities, browse files, or open the mirror stage.";
            UpdateBannerState();
        }
        catch (Exception ex)
        {
            if (gen != Volatile.Read(ref _scanGeneration))
            {
                return;
            }
            HasScanError = true;
            ReplaceDevices([]);
            StatusMessage = $"Device scan failed: {ex.Message}";
            DeviceBannerMessage = $"ADB scan failed: {ex.Message}";
            UpdateBannerState();
        }
    }

    private void ReplaceDevices(IReadOnlyList<AndroidDeviceRow> rows)
    {
        _allDevices.Clear();
        _allDevices.AddRange(rows);
        ApplyDeviceFilter();
    }

    private void ApplyDeviceFilter()
    {
        var previousSerial = SelectedDevice?.Serial;
        var q = SearchQuery.Trim();
        var filtered = string.IsNullOrEmpty(q)
            ? _allDevices
            : _allDevices.Where(d =>
                d.DisplayName.Contains(q, StringComparison.OrdinalIgnoreCase) ||
                d.Serial.Contains(q, StringComparison.OrdinalIgnoreCase) ||
                d.TransportLabel.Contains(q, StringComparison.OrdinalIgnoreCase)).ToList();

        Devices.Clear();
        foreach (var row in filtered)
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

    public async Task RefreshRemoteFilesAsync()
    {
        var filesGen = Interlocked.Increment(ref _filesScanGeneration);
        var core = _core;
        var dev = SelectedDevice;
        var adb = LocateAdbPath();
        if (core is null || dev is null || !dev.Online || adb is null)
        {
            RemoteFiles.Clear();
            _hasLoadedRemoteFiles = false;
            OnPropertyChanged(nameof(FilesEmptyTitle));
            OnPropertyChanged(nameof(FilesEmptyDetail));
            FilesStatus = "Connect an online Android device (with adb.exe) to browse /sdcard.";
            return;
        }

        var serial = dev.Serial;
        var folderRel = string.Join('/', RemoteFolderSegments.Skip(1));
        FilesStatus = $"Listing /sdcard/{folderRel}...";
        try
        {
            var raw = await Task.Run(() => core.DispatchJson(new
            {
                op = "files_list",
                adb_path = adb,
                port = 5037,
                serial,
                folder = folderRel,
            }));
            if (filesGen != Volatile.Read(ref _filesScanGeneration) || SelectedDevice?.Serial != serial)
            {
                return;
            }
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;
            if (!(root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean()))
            {
                RemoteFiles.Clear();
                _hasLoadedRemoteFiles = false;
                OnPropertyChanged(nameof(FilesEmptyTitle));
                OnPropertyChanged(nameof(FilesEmptyDetail));
                var err = root.TryGetProperty("error", out var errEl) ? errEl.GetString() : null;
                FilesStatus = string.IsNullOrWhiteSpace(err)
                    ? "ADB command timed out or returned no output"
                    : err;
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
            _hasLoadedRemoteFiles = true;
            OnPropertyChanged(nameof(FilesEmptyTitle));
            OnPropertyChanged(nameof(FilesEmptyDetail));
            FilesStatus = $"{RemoteFiles.Count} items in /sdcard/{folderRel}";
        }
        catch (Exception ex)
        {
            if (filesGen != Volatile.Read(ref _filesScanGeneration) || SelectedDevice?.Serial != serial)
            {
                return;
            }
            RemoteFiles.Clear();
            _hasLoadedRemoteFiles = false;
            OnPropertyChanged(nameof(FilesEmptyTitle));
            OnPropertyChanged(nameof(FilesEmptyDetail));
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
