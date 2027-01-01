using System.Collections.ObjectModel;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using Amirror.Windows.Controls;
using Amirror.Windows.Core;
using CommunityToolkit.Mvvm.ComponentModel;
using Microsoft.UI.Dispatching;
using Spina.Generated;

namespace Amirror.Windows.Services;

public sealed partial class AppViewModel : ObservableObject, IDisposable
{
    private AmirrorCoreSession? _core;
    private MediaFoundationDecoder? _decoder;
    private MirrorSurface? _mirrorSurface;
    private DispatcherQueue? _dispatcher;
    private Channel<VideoPacketPayload>? _videoChannel;
    private CancellationTokenSource? _decodeCts;
    private Task? _decodeTask;
    private readonly List<AndroidDeviceRow> _allDevices = [];
    private bool _hasLoadedRemoteFiles;
    private long _scanGeneration;
    private long _filesScanGeneration;
    private long _decodeGeneration;
    private bool _firstDecodedNotified;
    private bool _previewStreamActive;
    private bool _sessionStartedWithAudio;
    private bool _sessionAudioUnsupported;
    private string? _activeSessionKey;
    private string? _activeSessionSerial;
    private bool _activeSessionAudioEnabled;
    private bool _startingMirror;
    private readonly PinchSession _pinchSession = new();
    private long _flexResizeGen;
    private (int Width, int Height)? _pendingFlexTarget;

    private static string SessionKeyFor(AndroidDeviceRow d) =>
        string.IsNullOrWhiteSpace(d.HardwareSerial) ? d.Serial : d.HardwareSerial;
    private bool _loadingPrefs;
    private bool _suppressPrefsPersist;
    private bool _applyingCoreSlice;
    private bool _trackingActive;
    private bool _wakeupRegistered;
    private int _wakeupPending;
    private bool _disposed;
    private string? _loadedProfileSerial;
    private CoreGlobalPrefs _cachedGlobalPrefs = new(SavedWifiEndpoints: []);
    private readonly Dictionary<string, CoreDeviceProfile> _cachedProfiles = new(StringComparer.Ordinal);

    public bool IsMirrorSurfaceFocused { get; set; }

    public NavigationState Navigation { get; } = new();
    public AppSettingsModel Settings { get; } = new();
    public WasapiAudioBridge AudioBridge { get; } = new();
    public ClipboardPrivacyBridge ClipboardBridge { get; } = new();
    public DecodedVideoFrame? LatestDecodedFrame { get; private set; }
    public AmirrorCoreSession? CoreSession => _core;

    public ObservableCollection<AndroidDeviceRow> Devices { get; } = [];
    public ObservableCollection<LaunchableApp> Apps { get; } = [];
    public ObservableCollection<RemoteFileEntry> RemoteFiles { get; } = [];
    public ObservableCollection<FileTransferRow> TransferQueue { get; } = [];
    public ObservableCollection<CapabilityEntry> Capabilities { get; } = [];
    public ObservableCollection<ShortcutRow> Shortcuts { get; } = [];
    public ObservableCollection<TroubleshootingTip> TroubleshootingTips { get; } = [];
    public ObservableCollection<string> RemoteFolderSegments { get; } = ["sdcard", "Download"];
    public string AppVersionSummary => $"aMirror {DiagnosticsFormatter.AppVersionLabel()} ({DiagnosticsFormatter.ArchLabel})";

    [ObservableProperty] private string _coreStatus = "Initializing...";
    [ObservableProperty] private bool _coreAvailable;
    [ObservableProperty] private string _codecStatus = "Probing Media Foundation...";
    [ObservableProperty] private string _statusMessage = SpinaStrings.Get("status_no_device");
    [ObservableProperty] private string _deviceBannerMessage = "Connect an Android device via USB or Wi-Fi ADB to begin mirroring.";
    [ObservableProperty] private bool _isPreviewFixtureMode;
    [ObservableProperty] private bool _hasScanError;
    [ObservableProperty] private string _bannerTitle = SpinaStrings.Get("banner_waiting_for_device");
    [ObservableProperty] private Microsoft.UI.Xaml.Controls.InfoBarSeverity _bannerSeverity =
        Microsoft.UI.Xaml.Controls.InfoBarSeverity.Informational;
    [ObservableProperty] private AndroidDeviceRow? _selectedDevice;
    [ObservableProperty] private bool _isInspectorOpen;
    [ObservableProperty] private bool _canGoBack;
    [ObservableProperty] private string _searchQuery = string.Empty;
    [ObservableProperty] private string _appsFilter = string.Empty;
    [ObservableProperty] private string _appsStatus = "Connect an online Android device to query installed apps.";
    [ObservableProperty] private string _filesStatus = "Ready — connect an online Android device to browse /sdcard.";
    [ObservableProperty] private string _clipboardStatus = ClipboardModes.AgentAbsentWarning;
    [ObservableProperty] private string _updateStatus = "Managed via WinGet / App Installer (manifest template — code signing pending).";
    [ObservableProperty] private string _audioStatus = "Raw 48 kHz stereo PCM ready (Opus UNSUPPORTED in Windows core build)";
    [ObservableProperty] private bool _opusSupported;
    [ObservableProperty] private string _audioCardHeader = "Forward device audio (Raw PCM \u2192 WASAPI)";
    [ObservableProperty] private string _audioCardDescription = "Streams raw 48 kHz stereo float32 PCM via WASAPI (audio_codec=raw). Probing amirror_core.dll Opus support...";
    [ObservableProperty] private string _opusBadgeText = "Opus: UNSUPPORTED";
    [ObservableProperty] private string _audioToggleA11yName = "Forward device audio via WASAPI";
    [ObservableProperty] private string _notificationStatus = "Notifications are not available on Windows yet.";
    [ObservableProperty] private string _mirrorStageTitle = "No Device Attached";
    [ObservableProperty] private string _mirrorStageDetail = "Connect an Android device over USB or Wi-Fi ADB to begin mirroring.";
    [ObservableProperty] private bool _mirrorConnected;
    [ObservableProperty] private bool _isMirrorSessionActive;
    [ObservableProperty] private bool _isCameraMode;
    [ObservableProperty] private string _cameraFacing = "back";
    [ObservableProperty] private bool _cameraTorch;
    [ObservableProperty] private bool _isFlexDisplay;
    [ObservableProperty] private bool _hasAdbExecutable;
    [ObservableProperty] private string _lastWifiAdbEndpoint = string.Empty;
    [ObservableProperty] private bool _clipboardListenerAttached;
    [ObservableProperty] private string _clipboardListenerDescription = "Win32 AddClipboardFormatListener idle. Concealed password-manager clips, transient items, sensitive Android clips, and locked-screen changes are never synced.";

    // Bindable settings properties synced to Settings model
    [ObservableProperty] private string _videoQuality = "Balanced";
    [ObservableProperty] private int _targetFps = 60;
    [ObservableProperty] private bool _audioEnabled = true;
    [ObservableProperty] private bool _autoReconnect = true;
    [ObservableProperty] private bool _keepScreenAwake;
    [ObservableProperty] private bool _directHidKeyMode;
    [ObservableProperty] private string _clipboardSyncMode = "textOnly";
    [ObservableProperty] private bool _notificationsEnabled;
    [ObservableProperty] private bool _notificationRepliesEnabled;
    [ObservableProperty] private string _notificationAllowedApps = string.Empty;
    [ObservableProperty] private bool _keepRunningInTray;

    public string ClipboardDisplayLabel => ClipboardModes.Label(ClipboardSyncMode);
    public string DeviceCountLabel => Devices.Count == 1 ? "1 device" : $"{Devices.Count} devices";
    public bool HasSelectedOnlineDevice => SelectedDevice?.Online == true;
    public bool CanStartMirror => HasSelectedOnlineDevice && CoreAvailable && !IsMirrorSessionActive && !_startingMirror;
    public bool CanStopMirror => IsMirrorSessionActive;
    public bool CanToggleMirror => IsMirrorSessionActive || (HasSelectedOnlineDevice && CoreAvailable && !_startingMirror);
    public bool CanPushFiles => HasSelectedOnlineDevice && HasAdbExecutable && CoreAvailable;
    public bool ShowClipboardAgentWarning => !ClipboardBridge.IsAgentActive && ClipboardSyncMode != "off";
    public string AudioBridgeSummary => AudioBridge.StatusSummary;
    public string DevicesTitle => SpinaStrings.Get("nav_devices");
    public string RefreshLabel => SpinaStrings.Get("action_refresh");
    public string WifiAdbLabel => SpinaStrings.Get("action_wifi_adb");
    public string PairHelperLabel => SpinaStrings.Get("action_pair_helper");
    public string MirrorActionLabel => IsMirrorSessionActive ? SpinaStrings.Get("action_stop_mirror") : SpinaStrings.Get("action_start_mirror");
    public bool CanStartCamera => HasSelectedOnlineDevice && CoreAvailable && !_startingMirror;
    public bool CanToggleFlex => HasSelectedOnlineDevice && !_startingMirror;
    public bool CanToggleTorch => IsCameraMode && IsMirrorSessionActive && CameraFacing == "back";
    public string CameraActionLabel => IsCameraMode && IsMirrorSessionActive ? "Exit Camera" : "Phone Camera";
    public string CameraFacingLabel => CameraFacing == "front" ? "Front" : "Back";
    public string TorchActionLabel => CameraTorch ? "Torch On" : "Torch Off";
    public string FlexActionLabel => IsFlexDisplay ? "Flex: On" : "Flex VD";
    public Microsoft.UI.Xaml.Visibility EmptyFilesVisibility =>
        RemoteFiles.Count == 0 ? Microsoft.UI.Xaml.Visibility.Visible : Microsoft.UI.Xaml.Visibility.Collapsed;
    public Microsoft.UI.Xaml.Visibility EmptyQueueVisibility =>
        TransferQueue.Count == 0 ? Microsoft.UI.Xaml.Visibility.Visible : Microsoft.UI.Xaml.Visibility.Collapsed;
    public string FilesEmptyTitle => _hasLoadedRemoteFiles ? "Folder is empty" : "No remote directory loaded";
    public string FilesEmptyDetail => _hasLoadedRemoteFiles
        ? "No entries were returned for this /sdcard folder."
        : HasAdbExecutable
            ? "Select an online Android device and press Refresh."
            : "adb.exe is not installed on this Windows host. Transfers fail closed until Android Platform-Tools is available.";

    public void Initialize(LaunchOptions options, DispatcherQueue? dispatcher = null)
    {
        _dispatcher = dispatcher ?? DispatcherQueue.GetForCurrentThread();
        RemoteFiles.CollectionChanged += (_, _) => OnPropertyChanged(nameof(EmptyFilesVisibility));
        TransferQueue.CollectionChanged += (_, _) => OnPropertyChanged(nameof(EmptyQueueVisibility));
        LoadStaticCatalogs();
        ApplySettingsFromModel();

        IsInspectorOpen = options.OpenInspector;
        Navigation.IsInspectorOpen = options.OpenInspector;

        _suppressPrefsPersist = options.EnableSettingsToggles;

        HasAdbExecutable = LocateAdbPath() is not null;
        OnPropertyChanged(nameof(CanPushFiles));
        OnPropertyChanged(nameof(FilesEmptyDetail));

        var profilePath = options.EnableSettingsToggles
            ? null
            : AmirrorCoreSession.DefaultProfileStorePath();
        CoreAvailable = AmirrorCoreSession.TryOpen(out _core, out var msg, profilePath);
        CoreStatus = msg;
        if (CoreAvailable)
        {
            LoadPrefsFromCore();
        }
        if (options.EnableSettingsToggles)
        {
            _loadingPrefs = true;
            try
            {
                AutoReconnect = true;
                KeepScreenAwake = true;
                DirectHidKeyMode = true;
                KeepRunningInTray = true;
                AudioEnabled = true;
            }
            finally
            {
                _loadingPrefs = false;
            }
        }
        AudioBridge.StatusChanged += summary => EnqueueUi(() => AudioStatus = summary);
        ApplyAudioCodecStatus(CoreAvailable && _core?.OpusSupported == true);
        NotificationStatus = "Notifications are not available on Windows yet.";
        ClipboardBridge.PushPrivacyToCore(_core, ClipboardSyncMode);

        var codecProbe = MediaFoundationDecoder.ProbeCodecs();
        CodecStatus = codecProbe.Summary;

        if (CoreAvailable && _core is { } coreForWake)
        {
            RegisterEffectWakeup(coreForWake);
        }
        if (!string.IsNullOrWhiteSpace(options.PreviewAdbDevicesFile) && File.Exists(options.PreviewAdbDevicesFile))
        {
            LoadPreviewFixture(options.PreviewAdbDevicesFile);
        }
        else if (CoreAvailable && _core is { } coreForTrack && LocateAdbPath() is { } adbForTrack)
        {
            StartDeviceTracking(coreForTrack, adbForTrack);
        }
        else
        {
            _ = RefreshDevicesAsync();
        }

        if (!string.IsNullOrWhiteSpace(options.PreviewH264File) && File.Exists(options.PreviewH264File))
        {
            _ = DecodeAndPresentPreviewH264Async(options.PreviewH264File);
        }
        else if (!HasAdbExecutable)
        {
            FilesStatus = "Fail-closed: adb.exe not found on PATH or beside app. Install Android Platform-Tools to browse or transfer files.";
        }
    }

    public void AttachMirrorSurface(MirrorSurface surface)
    {
        _mirrorSurface = surface;
        if (MirrorConnected && LatestDecodedFrame is { } frame)
        {
            surface.PresentDecodedFrame(frame);
        }
    }

    public void DetachMirrorSurface(MirrorSurface surface)
    {
        if (ReferenceEquals(_mirrorSurface, surface))
        {
            _mirrorSurface = null;
        }
    }

    private void ApplyAudioCodecStatus(bool opusSupported)
    {
        OpusSupported = opusSupported;
        AudioBridge.SetCodecSupport(opusSupported);
        Capabilities.Clear();
        foreach (var cap in CapabilityCatalog.GetEntries(opusSupported))
        {
            Capabilities.Add(cap);
        }

        if (opusSupported)
        {
            AudioCardHeader = "Forward device audio (Opus 48 kHz)";
            AudioCardDescription = "Streams 48 kHz stereo Opus audio with automatic fallback.";
            OpusBadgeText = "Opus: Supported";
            AudioToggleA11yName = "Forward device audio";
        }
        else
        {
            AudioCardHeader = "Forward device audio (PCM 48 kHz)";
            AudioCardDescription = "Streams 48 kHz stereo PCM audio.";
            OpusBadgeText = "PCM Audio";
            AudioToggleA11yName = "Forward device audio";
        }
        AudioStatus = AudioBridge.StatusSummary;
    }

    private void LoadStaticCatalogs()
    {
        Capabilities.Clear();
        foreach (var cap in CapabilityCatalog.GetEntries(opusSupported: false))
        {
            Capabilities.Add(cap);
        }

        Shortcuts.Clear();
        Shortcuts.Add(new("F5", "Refresh ADB device list", "Global"));
        Shortcuts.Add(new("Ctrl+F", "Focus titlebar search", "Global"));
        Shortcuts.Add(new("Alt+Left", "Navigate back", "Global"));
        Shortcuts.Add(new("Ctrl+I", "Toggle Inspector panel", "Global"));
        Shortcuts.Add(new("Ctrl+1 / 3 / 4", "Devices / Files / Settings", "Navigation"));
        Shortcuts.Add(new("Right-click", "Android Back", "Mirror Surface"));
        Shortcuts.Add(new("Middle-click", "Android Home", "Mirror Surface"));
        Shortcuts.Add(new("Esc / Enter", "Dismiss / confirm dialog", "Dialogs"));

        TroubleshootingTips.Clear();
        TroubleshootingTips.Add(new("USB cable not detected", "Use a data-capable USB cable (many cables are charge-only). Unlock the phone and verify Developer options → USB debugging is enabled."));
        TroubleshootingTips.Add(new("Device shows Unauthorized", "Unlock your Android phone, tap Allow USB debugging (optionally Always allow from this computer), and click Refresh."));
        TroubleshootingTips.Add(new("Wireless ADB & Tailscale", "Connect both devices to the same private Wi-Fi (guest networks isolate clients) or Tailscale, and allow adb through Windows Firewall on private networks."));
        TroubleshootingTips.Add(new("Android 13+ restricted settings", "For optional Helper remote controls: open App Info → ⋮ → Allow restricted settings, then enable aMirror remote controls in Accessibility."));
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

    private void LoadPrefsFromCore()
    {
        var core = _core;
        if (core is null || _disposed) return;

        try
        {
            var snap = core.GetPrefs();
            if (!snap.Ok) return;

            _cachedGlobalPrefs = snap.Global;
            _cachedProfiles.Clear();
            foreach (var (serial, profile) in snap.Profiles)
            {
                _cachedProfiles[serial] = profile;
            }

            _loadingPrefs = true;
            try
            {
                if (snap.Global.KeepRunningInTray is { } keepInTray)
                {
                    KeepRunningInTray = keepInTray;
                }
                LastWifiAdbEndpoint = snap.Global.LastWifiAdbEndpoint ?? string.Empty;
            }
            finally
            {
                _loadingPrefs = false;
            }
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"prefs_get failed: {ex.Message}");
        }
    }

    private void ApplyDeviceProfile(CoreDeviceProfile profile)
    {
        _loadingPrefs = true;
        try
        {
            VideoQuality = profile.MirrorVideoQuality;
            TargetFps = (int)profile.MirrorFps;
            AudioEnabled = profile.MirrorAudioEnabled;
            AutoReconnect = profile.MirrorAutoReconnect;
            KeepScreenAwake = profile.MirrorKeepPhoneScreenAwake;
            DirectHidKeyMode = profile.MirrorDirectHidMode ?? false;
            var normalizedClip = ClipboardModes.Normalize(profile.MirrorClipboardSyncMode);
            ClipboardSyncMode = normalizedClip == "textAndImages" ? "textOnly" : normalizedClip;
        }
        finally
        {
            _loadingPrefs = false;
        }
    }

    private void PersistGlobalPrefs()
    {
        if (_loadingPrefs || _suppressPrefsPersist || _disposed || _core is null) return;

        var nextGlobal = _cachedGlobalPrefs with
        {
            KeepRunningInTray = KeepRunningInTray,
            LastWifiAdbEndpoint = string.IsNullOrWhiteSpace(LastWifiAdbEndpoint)
                ? null
                : LastWifiAdbEndpoint.Trim(),
            SavedWifiEndpoints = _cachedGlobalPrefs.SavedWifiEndpoints ?? [],
        };
        try
        {
            var res = _core.SetPrefs(global: nextGlobal);
            if (res.Ok && res.Global is not null)
            {
                _cachedGlobalPrefs = res.Global;
            }
            else if (!res.Ok)
            {
                System.Diagnostics.Debug.WriteLine($"prefs_set (global) rejected: {res.Error}");
            }
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"prefs_set (global) failed: {ex.Message}");
        }
    }

    private void PersistDeviceProfileIfReady()
    {
        if (_loadingPrefs || _suppressPrefsPersist || _disposed || _core is null) return;

        var hwSerial = SelectedDevice?.HardwareSerial;
        if (string.IsNullOrWhiteSpace(hwSerial)) return;

        var baseProfile = _cachedProfiles.TryGetValue(hwSerial, out var existing)
            ? existing
            : new CoreDeviceProfile();
        var nextProfile = baseProfile with
        {
            MirrorVideoQuality = VideoQuality,
            MirrorFps = TargetFps,
            MirrorAudioEnabled = AudioEnabled,
            MirrorAutoReconnect = AutoReconnect,
            MirrorKeepPhoneScreenAwake = KeepScreenAwake,
            MirrorDirectHidMode = DirectHidKeyMode,
            MirrorClipboardSyncMode = ClipboardModes.Normalize(ClipboardSyncMode),
        };
        try
        {
            var res = _core.SetPrefs(serial: hwSerial, profile: nextProfile);
            if (res.Ok && res.Profile is not null)
            {
                _cachedProfiles[hwSerial] = res.Profile;
            }
            else if (!res.Ok)
            {
                System.Diagnostics.Debug.WriteLine($"prefs_set (profile) rejected: {res.Error}");
            }
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"prefs_set (profile) failed: {ex.Message}");
        }
    }

    partial void OnVideoQualityChanged(string value)
    {
        Settings.VideoQuality = value;
        PersistDeviceProfileIfReady();
    }

    partial void OnTargetFpsChanged(int value)
    {
        Settings.TargetFps = value;
        PersistDeviceProfileIfReady();
    }

    partial void OnAudioEnabledChanged(bool value)
    {
        Settings.AudioEnabled = value;
        PersistDeviceProfileIfReady();
        var selectedKey = SelectedDevice is null ? null : SessionKeyFor(SelectedDevice);
        if (_loadingPrefs || (!string.IsNullOrEmpty(_activeSessionKey) && !string.Equals(_activeSessionKey, selectedKey, StringComparison.Ordinal)))
        {
            return;
        }
        try { _core?.SessionSetAudio(muted: !value); } catch { }
        if (!value)
        {
            _activeSessionAudioEnabled = false;
            AudioBridge.Stop();
            AudioStatus = _sessionAudioUnsupported
                ? "Device audio unsupported — video only"
                : AudioBridge.StatusSummary;
        }
        else if (IsMirrorSessionActive)
        {
            if (_sessionAudioUnsupported)
            {
                AudioBridge.Stop();
                AudioStatus = "Device audio unsupported — video only";
            }
            else if (_sessionStartedWithAudio)
            {
                _activeSessionAudioEnabled = true;
                AudioBridge.Start(_core);
                AudioStatus = AudioBridge.StatusSummary;
            }
            else
            {
                AudioStatus = "Audio takes effect on next mirror session (current session started muted).";
            }
        }
    }

    partial void OnAutoReconnectChanged(bool value)
    {
        Settings.AutoReconnect = value;
        PersistDeviceProfileIfReady();
    }

    partial void OnKeepScreenAwakeChanged(bool value)
    {
        Settings.KeepScreenAwake = value;
        PersistDeviceProfileIfReady();
    }

    partial void OnDirectHidKeyModeChanged(bool value)
    {
        Settings.DirectHidKeyMode = value;
        PersistDeviceProfileIfReady();
    }

    partial void OnNotificationsEnabledChanged(bool value) => Settings.NotificationsEnabled = value;
    partial void OnNotificationRepliesEnabledChanged(bool value) => Settings.NotificationRepliesEnabled = value;
    partial void OnNotificationAllowedAppsChanged(string value) => Settings.NotificationAllowedApps = value;

    partial void OnKeepRunningInTrayChanged(bool value)
    {
        Settings.KeepRunningInTray = value;
        PersistGlobalPrefs();
    }

    partial void OnLastWifiAdbEndpointChanged(string value) => PersistGlobalPrefs();

    public void SetClipboardListenerStatus(bool attached, string detail)
    {
        ClipboardListenerAttached = attached;
        var prefix = attached
            ? "Windows clipboard listener active."
            : $"Windows clipboard listener inactive ({detail}).";
        ClipboardListenerDescription = $"{prefix} Concealed password-manager clips, transient items, sensitive Android clips, and locked-screen changes are never synced.";
    }

    partial void OnIsMirrorSessionActiveChanged(bool value)
    {
        OnPropertyChanged(nameof(CanStartMirror));
        OnPropertyChanged(nameof(CanStopMirror));
        OnPropertyChanged(nameof(CanToggleMirror));
        OnPropertyChanged(nameof(MirrorActionLabel));
        OnPropertyChanged(nameof(CanStartCamera));
        OnPropertyChanged(nameof(CanToggleTorch));
        OnPropertyChanged(nameof(CameraActionLabel));
    }

    partial void OnIsCameraModeChanged(bool value) { OnPropertyChanged(nameof(CanToggleTorch)); OnPropertyChanged(nameof(CameraActionLabel)); }
    partial void OnCameraFacingChanged(string value) { if (value != "back" && CameraTorch) CameraTorch = false; OnPropertyChanged(nameof(CanToggleTorch)); OnPropertyChanged(nameof(CameraFacingLabel)); }
    partial void OnCameraTorchChanged(bool value) => OnPropertyChanged(nameof(TorchActionLabel));
    partial void OnIsFlexDisplayChanged(bool value) => OnPropertyChanged(nameof(FlexActionLabel));

    partial void OnMirrorConnectedChanged(bool value)
    {
        UpdateBannerState();
    }

    partial void OnClipboardSyncModeChanged(string value)
    {
        var raw = ClipboardModes.Normalize(value);
        var normalized = raw == "textAndImages" ? "textOnly" : raw;
        if (normalized != value)
        {
            ClipboardSyncMode = normalized;
            return;
        }
        Settings.ClipboardSyncMode = normalized;
        PersistDeviceProfileIfReady();
        OnPropertyChanged(nameof(ClipboardDisplayLabel));
        OnPropertyChanged(nameof(ShowClipboardAgentWarning));
        var selectedKey = SelectedDevice is null ? null : SessionKeyFor(SelectedDevice);
        if (!_loadingPrefs && (string.IsNullOrEmpty(_activeSessionKey) || string.Equals(_activeSessionKey, selectedKey, StringComparison.Ordinal)))
        {
            ClipboardBridge.PushPrivacyToCore(_core, normalized);
        }
        ClipboardStatus = normalized == "off"
            ? "Clipboard sync is turned off."
            : ClipboardModes.AgentAbsentWarning;
    }

    partial void OnSearchQueryChanged(string value)
    {
        Navigation.SearchQuery = value;
        ApplyDeviceFilter();
    }

    partial void OnSelectedDeviceChanged(AndroidDeviceRow? value)
    {
        if (!_applyingCoreSlice && _core is { } core && !_disposed)
        {
            try { core.DeviceSelect(value?.Serial); } catch { }
        }
        var hw = string.IsNullOrWhiteSpace(value?.HardwareSerial) ? null : value.HardwareSerial;
        if (_suppressPrefsPersist)
        {
            _loadedProfileSerial = hw;
        }
        else if (!string.Equals(_loadedProfileSerial, hw, StringComparison.Ordinal))
        {
            _loadedProfileSerial = hw;
            ApplyDeviceProfile(hw is not null && _cachedProfiles.TryGetValue(hw, out var stored) ? stored : new CoreDeviceProfile());
        }

        Interlocked.Increment(ref _filesScanGeneration);
        RemoteFiles.Clear();
        _hasLoadedRemoteFiles = false;
        OnPropertyChanged(nameof(FilesEmptyTitle));
        OnPropertyChanged(nameof(FilesEmptyDetail));
        OnPropertyChanged(nameof(HasSelectedOnlineDevice));
        OnPropertyChanged(nameof(CanStartMirror));
        OnPropertyChanged(nameof(CanToggleMirror));
        OnPropertyChanged(nameof(CanStartCamera));
        OnPropertyChanged(nameof(CanToggleFlex));
        OnPropertyChanged(nameof(CanPushFiles));
        FilesStatus = !HasAdbExecutable
            ? "Fail-closed: adb.exe not found. Install Android Platform-Tools to browse or transfer files."
            : value?.Online == true
                ? $"Ready to browse /sdcard on {value.DisplayName}. Press Refresh."
                : "Ready — connect an online Android device to browse /sdcard.";

        if (!_previewStreamActive && !IsMirrorSessionActive)
        {
            if (value is null)
            {
                MirrorStageTitle = "No Device Attached";
                MirrorStageDetail = "Connect an Android device over USB or Wi-Fi ADB to begin mirroring.";
            }
            else if (!value.Online)
            {
                MirrorStageTitle = $"{value.DisplayName} ({value.TransportLabel})";
                MirrorStageDetail = "Device is not authorized/online. Resolve ADB prompt on the handset and press Refresh.";
            }
            else
            {
                MirrorStageTitle = $"{value.DisplayName} — Ready";
                MirrorStageDetail = "Click Start Mirror to begin Media Foundation H.264/HEVC + D3D11 live mirroring.";
            }
        }
        UpdateBannerState();
    }

    private void UpdateBannerState()
    {
        if (_previewStreamActive && MirrorConnected)
        {
            BannerTitle = "Decoded H.264 Preview";
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Success;
        }
        else if (IsMirrorSessionActive && MirrorConnected)
        {
            BannerTitle = "Mirroring Active";
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Success;
        }
        else if (IsMirrorSessionActive || _startingMirror)
        {
            BannerTitle = "Connecting…";
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Informational;
        }
        else if (IsPreviewFixtureMode)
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
            BannerTitle = SpinaStrings.Get("banner_device_ready");
            BannerSeverity = Microsoft.UI.Xaml.Controls.InfoBarSeverity.Success;
        }
        else
        {
            BannerTitle = SpinaStrings.Get("banner_waiting_for_device");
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

        var bundledPlatformToolsAdb = Path.Combine(AppContext.BaseDirectory, "platform-tools", "adb.exe");
        if (File.Exists(bundledPlatformToolsAdb))
        {
            return bundledPlatformToolsAdb;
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

    public string? LocateScrcpyServerJar()
    {
        var env = Environment.GetEnvironmentVariable("SCRCPY_SERVER_PATH");
        if (!string.IsNullOrWhiteSpace(env) && File.Exists(env))
        {
            return env;
        }

        var localJar = Path.Combine(AppContext.BaseDirectory, "scrcpy-server");
        if (File.Exists(localJar))
        {
            return localJar;
        }

        var localJarExt = Path.Combine(AppContext.BaseDirectory, "scrcpy-server.jar");
        return File.Exists(localJarExt) ? localJarExt : null;
    }

    private void LoadPreviewFixture(string fixturePath)
    {
        if (_core is null)
        {
            HasScanError = false;
            IsPreviewFixtureMode = true;
            ReplaceDevices([]);
            DeviceBannerMessage = "Core library unavailable — preview fixture parsing requires amirror_core.dll.";
            StatusMessage = "Core library unavailable";
            UpdateBannerState();
            return;
        }

        var content = File.ReadAllText(fixturePath, Encoding.UTF8);
        var parsed = _core.ParseAdbDevices(content).Select(AmirrorCoreSession.ToDeviceRow).ToList();
        HasScanError = false;
        IsPreviewFixtureMode = true;
        ReplaceDevices(parsed);
        DeviceBannerMessage = "Layout preview fixture loaded via --preview-adb-devices-file (no live hardware device attached).";
        StatusMessage = $"{parsed.Count} preview fixture rows loaded";
        UpdateBannerState();
    }

    public async Task DecodeAndPresentPreviewH264Async(string h264Path)
    {
        try
        {
            var annexB = await File.ReadAllBytesAsync(h264Path);
            var frames = await Task.Run(() =>
            {
                _decoder ??= new MediaFoundationDecoder();
                return _decoder.DecodePacket(
                    annexB,
                    VideoCodec.H264,
                    0,
                    0,
                    ColorMatrix.Bt709,
                    ColorRange.Limited,
                    0,
                    isConfig: false,
                    drainAfterInput: true);
            });

            if (frames.Count == 0)
            {
                var status = _decoder?.DecoderStatus ?? "no frame emitted";
                EnqueueUi(() =>
                {
                    MirrorStageTitle = "H.264 Decode Failed";
                    MirrorStageDetail = $"Media Foundation returned 0 frames: {status}";
                });
                return;
            }

            var frame = frames[0];
            EnqueueUi(() =>
            {
                if (_mirrorSurface is null)
                {
                    // Preserve decoded frame until MirrorSurface attaches (e.g. --section settings --preview-h264-file).
                    LatestDecodedFrame = frame;
                    _previewStreamActive = true;
                    MirrorConnected = true;
                    StatusMessage = $"Decoded H.264 frame {frame.Width}x{frame.Height} (awaiting MirrorSurface attach)";
                    DeviceBannerMessage = $"Real H.264 Annex-B file decoded by inbox Media Foundation MFT ({frame.Width}x{frame.Height}); D3D11 upload runs when Devices opens.";
                }
                else if (_mirrorSurface.PresentDecodedFrame(frame))
                {
                    LatestDecodedFrame = frame;
                    _previewStreamActive = true;
                    MirrorConnected = true;
                    StatusMessage = $"Decoded H.264 frame {frame.Width}x{frame.Height} via Media Foundation";
                    DeviceBannerMessage = $"Real H.264 Annex-B file decoded by inbox Media Foundation MFT and uploaded via D3D11 CPU-upload ID3D11Texture2D ({frame.Width}x{frame.Height}).";
                }
                else
                {
                    LatestDecodedFrame = null;
                    _previewStreamActive = false;
                    MirrorConnected = false;
                    MirrorStageTitle = "D3D11 Presentation Failed";
                    MirrorStageDetail = _mirrorSurface.PresenterStatus;
                    StatusMessage = $"Decoded H.264 frame {frame.Width}x{frame.Height}; D3D11 upload failed";
                }
                UpdateBannerState();
            });
        }
        catch (Exception ex)
        {
            EnqueueUi(() =>
            {
                MirrorStageTitle = "H.264 Decode Error";
                MirrorStageDetail = ex.Message;
            });
        }
    }

    public async Task StartOrStopMirrorAsync()
    {
        if (IsMirrorSessionActive)
        {
            await StopMirrorAsync();
        }
        else
        {
            await StartMirrorAsync();
        }
    }

    private void NotifyModeCommands() { OnPropertyChanged(nameof(CanStartMirror)); OnPropertyChanged(nameof(CanToggleMirror)); OnPropertyChanged(nameof(CanStartCamera)); OnPropertyChanged(nameof(CanToggleFlex)); OnPropertyChanged(nameof(CanToggleTorch)); }
    public async Task StartMirrorAsync() => await StartMirrorForDeviceAsync(SelectedDevice, IsCameraMode, CameraFacing, CameraTorch, IsFlexDisplay);
    private async Task StartMirrorForDeviceAsync(AndroidDeviceRow? dev, bool camMode, string camFacing, bool camTorch, bool flexMode) {
        if (_startingMirror || IsMirrorSessionActive) return;
        var core = _core;
        if (core is null || dev is null || !dev.Online) { IsCameraMode = false; CameraTorch = false; StatusMessage = "Select an online Android device before starting mirroring."; return; }
        var adbPath = LocateAdbPath();
        if (adbPath is null) { IsCameraMode = false; CameraTorch = false; StatusMessage = "Fail-closed: adb.exe not found."; DeviceBannerMessage = "Install Android Platform-Tools or set ADB env var before starting a live session."; UpdateBannerState(); return; }
        var serverJar = LocateScrcpyServerJar();
        if (serverJar is null) { IsCameraMode = false; CameraTorch = false; StatusMessage = "Fail-closed: scrcpy-server payload not found."; DeviceBannerMessage = "Place scrcpy-server alongside Amirror.Windows.exe (or set SCRCPY_SERVER_PATH) to start live mirroring."; UpdateBannerState(); return; }

        _startingMirror = true;
        IsCameraMode = camMode; CameraFacing = camFacing; CameraTorch = camMode && camFacing == "back" && camTorch; IsFlexDisplay = !camMode && flexMode;
        NotifyModeCommands();
        var sp = SessionTargetResolver.ResolvePrefs(dev, SelectedDevice, _cachedProfiles,
            new(VideoQuality, TargetFps, AudioEnabled, KeepScreenAwake, AutoReconnect),
            new(SpinaDefaults.MirrorVideoQuality, (int)SpinaDefaults.MirrorFps, SpinaDefaults.MirrorAudioEnabled, SpinaDefaults.MirrorKeepPhoneScreenAwake, SpinaDefaults.MirrorAutoReconnect));
        var sessionAudio = !IsCameraMode && sp.AudioEnabled;
        _sessionAudioUnsupported = false;
        _previewStreamActive = false;
        _firstDecodedNotified = false;
        LatestDecodedFrame = null;
        MirrorConnected = false;
        EnsureDecodeWorkerStarted();

        core.SetVideoCallback(OnNativeVideoPacket);
        core.SetStatusCallback(OnNativeStatusEvent);

        try
        {
            var cfgJson = core.BuildSessionConfigJson(InputMapping.BuildSessionConfigRequest(
                adbPath, dev.Serial, dev.HardwareSerial, serverJar,
                sp.VideoQuality, sp.TargetFps, sessionAudio, sp.KeepScreenAwake, sp.AutoReconnect,
                IsCameraMode, CameraFacing, CameraTorch, IsFlexDisplay));
            try { core.SessionFocus("register", dev.Serial, dev.HardwareSerial, "connecting", cfgJson); } catch { }
            try { core.SessionSetAudio(muted: !sessionAudio); } catch { }
            var rc = await Task.Run(() => core.StartMirrorSessionJson(cfgJson));
            if (rc != 0)
            {
                try { core.SessionFocus("close"); } catch { }
                StopDecodeWorker(); core.SetVideoCallback(null); core.SetStatusCallback(null);
                IsCameraMode = false; CameraTorch = false; _startingMirror = false; StatusMessage = $"Session start failed (code {rc})";
                DeviceBannerMessage = $"amirror_session_start returned error {rc}. Check ADB connection and scrcpy-server SHA-256.";
                HasScanError = true; NotifyModeCommands(); UpdateBannerState(); return;
            }
            _sessionStartedWithAudio = sessionAudio; _activeSessionKey = SessionKeyFor(dev); _activeSessionSerial = dev.Serial; _activeSessionAudioEnabled = sessionAudio;
            IsMirrorSessionActive = true;
            MirrorStageTitle = $"Connecting to {dev.DisplayName}...";
            MirrorStageDetail = "Launching scrcpy-server and waiting for H.264/HEVC stream...";
            if (_sessionStartedWithAudio && _activeSessionAudioEnabled && !_sessionAudioUnsupported)
            {
                AudioBridge.Start(core);
                AudioStatus = AudioBridge.StatusSummary;
            }
            UpdateBannerState();
        }
        catch (Exception ex) {
            try { core.SessionFocus("close"); } catch { }
            StopDecodeWorker(); core.SetVideoCallback(null); core.SetStatusCallback(null);
            IsCameraMode = false; CameraTorch = false;
            StatusMessage = $"Session start failed: {ex.Message}"; DeviceBannerMessage = ex.Message; HasScanError = true;
        }
        finally
        {
            _startingMirror = false;
            NotifyModeCommands();
            UpdateBannerState();
        }
    }

    public async Task StopMirrorAsync()
    {
        Interlocked.Increment(ref _flexResizeGen);
        _pendingFlexTarget = null;
        _sessionStartedWithAudio = false;
        _sessionAudioUnsupported = false;
        _activeSessionKey = null;
        _activeSessionSerial = null;
        _activeSessionAudioEnabled = false;
        IsCameraMode = false; CameraTorch = false;
        AudioBridge.Stop();
        AudioStatus = AudioBridge.StatusSummary;
        StopDecodeWorker();
        var core = _core;
        if (core is not null)
        {
            try { core.SessionFocus("close"); } catch { }
            core.SetVideoCallback(null);
            core.SetStatusCallback(null);
            await Task.Run(core.StopMirrorSession);
        }
        IsMirrorSessionActive = false;
        MirrorConnected = false;
        _previewStreamActive = false;
        LatestDecodedFrame = null;
        MirrorStageTitle = SelectedDevice is null ? "No Device Attached" : $"{SelectedDevice.DisplayName} — Stopped";
        MirrorStageDetail = "Mirror session stopped cleanly.";
        UpdateBannerState();
    }

    private void EnsureDecodeWorkerStarted()
    {
        StopDecodeWorker();
        var myGen = Interlocked.Increment(ref _decodeGeneration);
        _decoder ??= new MediaFoundationDecoder();
        var myChannel = Channel.CreateBounded<VideoPacketPayload>(new BoundedChannelOptions(24)
        {
            SingleReader = true,
            SingleWriter = false,
            FullMode = BoundedChannelFullMode.DropOldest,
        });
        _videoChannel = myChannel;
        _decodeCts = new CancellationTokenSource();
        var ct = _decodeCts.Token;
        var reader = myChannel.Reader;
        _decodeTask = Task.Run(async () =>
        {
            try
            {
                await foreach (var pkt in reader.ReadAllAsync(ct))
                {
                    if (myGen != Volatile.Read(ref _decodeGeneration) || _decoder is null || pkt.Codec == VideoCodec.Jpeg)
                    {
                        continue;
                    }

                    var isConfig = (pkt.Flags & VideoFlags.Config) != 0;
                    var frames = _decoder.DecodePacket(
                        pkt.Data,
                        pkt.Codec,
                        pkt.Width,
                        pkt.Height,
                        pkt.ColorMatrix,
                        pkt.ColorRange,
                        pkt.PtsUs,
                        isConfig);

                    foreach (var frame in frames)
                    {
                        if (myGen != Volatile.Read(ref _decodeGeneration) || ct.IsCancellationRequested)
                        {
                            return;
                        }
                        if (!_firstDecodedNotified)
                        {
                            _firstDecodedNotified = true;
                            _core?.NotifyFrameDecoded();
                        }
                        LatestDecodedFrame = frame;
                        EnqueueUi(() =>
                        {
                            if (myGen != Volatile.Read(ref _decodeGeneration))
                            {
                                return;
                            }
                            if (_mirrorSurface is not null)
                            {
                                if (_mirrorSurface.PresentDecodedFrame(frame))
                                {
                                    LatestDecodedFrame = frame;
                                    MirrorConnected = true;
                                }
                                else
                                {
                                    MirrorConnected = false;
                                    StatusMessage = $"D3D11 present failed: {_mirrorSurface.PresenterStatus}";
                                    UpdateBannerState();
                                }
                            }
                            else
                            {
                                LatestDecodedFrame = frame;
                                MirrorConnected = true;
                            }
                        });
                    }
                }
            }
            catch (OperationCanceledException)
            {
                // Expected on stop.
            }
            catch (Exception ex)
            {
                // Never tear down a replacement session after this worker has been superseded/cancelled.
                if (myGen != Volatile.Read(ref _decodeGeneration) || ct.IsCancellationRequested)
                {
                    return;
                }
                myChannel.Writer.TryComplete(ex);
                var core = _core;
                if (core is not null)
                {
                    try
                    {
                        try { core.SessionFocus("close"); } catch { }
                        core.SetVideoCallback(null);
                        core.SetStatusCallback(null);
                        core.StopMirrorSession();
                    }
                    catch
                    {
                        // Best-effort cleanup after decode worker fault.
                    }
                }
                AudioBridge.Stop();
                EnqueueUi(() =>
                {
                    if (myGen != Volatile.Read(ref _decodeGeneration))
                    {
                        return;
                    }
                    Interlocked.Increment(ref _flexResizeGen);
                    _pendingFlexTarget = null;
                    _sessionStartedWithAudio = false;
                    _sessionAudioUnsupported = false;
                    _activeSessionKey = null;
                    _activeSessionSerial = null;
                    _activeSessionAudioEnabled = false;
                    IsCameraMode = false; CameraTorch = false;
                    IsMirrorSessionActive = false;
                    MirrorConnected = false;
                    LatestDecodedFrame = null;
                    AudioStatus = AudioBridge.StatusSummary;
                    HasScanError = true;
                    StatusMessage = $"Video decode error: {ex.Message}";
                    MirrorStageTitle = "Video Decode Error";
                    MirrorStageDetail = ex.Message;
                    UpdateBannerState();
                });
            }
        }, ct);
    }

    private void StopDecodeWorker()
    {
        Interlocked.Increment(ref _decodeGeneration);
        _videoChannel?.Writer.TryComplete();
        var cts = _decodeCts;
        _decodeCts = null;
        if (cts is not null)
        {
            cts.Cancel();
            try
            {
                _decodeTask?.Wait(TimeSpan.FromMilliseconds(300));
            }
            catch
            {
                // Ignore teardown races.
            }
            cts.Dispose();
        }
        _decodeTask = null;
        _videoChannel = null;
    }

    private void OnNativeVideoPacket(VideoPacketPayload packet)
    {
        _videoChannel?.Writer.TryWrite(packet);
    }

    private void OnNativeStatusEvent(StatusEventPayload evt)
    {
        EnqueueUi(() =>
        {
            switch (evt.Kind)
            {
                case StatusEvent.Connecting:
                    StatusMessage = "Connecting to Android device...";
                    UpdateBannerState();
                    break;
                case StatusEvent.Connected:
                    try { _core?.SessionFocus("update", status: "connected"); } catch { }
                    _firstDecodedNotified = false;
                    IsMirrorSessionActive = true;
                    if (_videoChannel is null)
                    {
                        EnsureDecodeWorkerStarted();
                    }
                    if (_sessionStartedWithAudio && !_sessionAudioUnsupported && _activeSessionAudioEnabled)
                    {
                        AudioBridge.Start(_core);
                        AudioStatus = AudioBridge.StatusSummary;
                    }
                    StatusMessage = "Connected — awaiting first decoded frame";
                    UpdateBannerState();
                    break;
                case StatusEvent.Reconnecting:
                    try { _core?.SessionFocus("update", status: "reconnecting"); } catch { }
                    StatusMessage = $"Reconnecting ({evt.Message})...";
                    UpdateBannerState();
                    break;
                case StatusEvent.AudioUnsupported:
                    _sessionAudioUnsupported = true;
                    AudioBridge.Stop();
                    AudioStatus = "Device audio unsupported — video only";
                    break;
                case StatusEvent.Undecodable:
                    StatusMessage = $"Undecodable video packet: {evt.Message}";
                    break;
                case StatusEvent.Disconnected:
                    try { _core?.SessionFocus("update", status: "disconnected"); } catch { }
                    _firstDecodedNotified = false;
                    // Flush stale pre-disconnect packets while keeping a fresh worker channel ready
                    // so auto-reconnect config+IDR packets arriving before UI Connected are not dropped.
                    EnsureDecodeWorkerStarted();
                    _sessionAudioUnsupported = false;
                    AudioBridge.Stop();
                    AudioStatus = AudioBridge.StatusSummary;
                    IsMirrorSessionActive = false;
                    IsCameraMode = false; CameraTorch = false;
                    MirrorConnected = false;
                    LatestDecodedFrame = null;
                    StatusMessage = string.IsNullOrWhiteSpace(evt.Message) ? "Disconnected" : $"Disconnected: {evt.Message}";
                    UpdateBannerState();
                    break;
                case StatusEvent.TeardownError:
                case StatusEvent.NoData:
                    StatusMessage = $"{evt.Kind}: {evt.Message}";
                    break;
            }
        });
    }

    public async Task ToggleCameraModeAsync() {
        if (_startingMirror) return;
        if (IsCameraMode && IsMirrorSessionActive) { await StopMirrorAsync(); return; }
        var target = SelectedDevice; if (IsMirrorSessionActive) await StopMirrorAsync();
        await StartMirrorForDeviceAsync(target, true, "back", false, false);
    }
    public async Task FlipCameraAsync() {
        if (_startingMirror || !IsCameraMode) return;
        var live = IsMirrorSessionActive; var target = live ? SessionTargetResolver.ResolveActiveDevice(_activeSessionSerial, _allDevices) : SelectedDevice;
        var next = CameraFacing == "front" ? "back" : "front";
        if (live) { await StopMirrorAsync(); if (target is not null) await StartMirrorForDeviceAsync(target, true, next, false, false); } else { CameraFacing = next; CameraTorch = false; }
    }
    public async Task ToggleCameraTorchAsync() {
        if (_startingMirror || !IsCameraMode || CameraFacing != "back") return;
        var live = IsMirrorSessionActive; var target = live ? SessionTargetResolver.ResolveActiveDevice(_activeSessionSerial, _allDevices) : SelectedDevice;
        var next = !CameraTorch;
        if (live) { await StopMirrorAsync(); if (target is not null) await StartMirrorForDeviceAsync(target, true, "back", next, false); } else CameraTorch = next;
    }
    public async Task ToggleFlexDisplayAsync() {
        if (_startingMirror) return;
        var live = IsMirrorSessionActive; var target = live ? SessionTargetResolver.ResolveActiveDevice(_activeSessionSerial, _allDevices) : SelectedDevice;
        var next = !IsFlexDisplay; if (live) await StopMirrorAsync();
        IsCameraMode = false; CameraTorch = false; IsFlexDisplay = next;
        if (live && target is not null) await StartMirrorForDeviceAsync(target, false, CameraFacing, false, next);
    }
    public void NotifyMirrorStageResized(double widthDip, double heightDip, double rasterScale) {
        if (!IsFlexDisplay || IsCameraMode || !IsMirrorSessionActive || _core is not { } core) return;
        var gen = Interlocked.Increment(ref _flexResizeGen);
        _ = Task.Run(async () => {
            await Task.Delay(200);
            if (gen != Volatile.Read(ref _flexResizeGen) || !IsFlexDisplay || !IsMirrorSessionActive) return;
            if (core.NormalizeFlexDisplaySize(widthDip, heightDip, rasterScale) is not { } dims) return;
            if (_pendingFlexTarget is null && LatestDecodedFrame is { } f && Math.Abs((int)f.Width - dims.Width) <= 1 && Math.Abs((int)f.Height - dims.Height) <= 1) return;
            _pendingFlexTarget = dims;
            core.SendInput(InputMapping.CreateDisplayActionEvent(core.SessionId, InputMapping.DisplayActionResizeDisplay, dims.Width, dims.Height));
            await Task.Delay(3000);
            if (gen != Volatile.Read(ref _flexResizeGen) || !IsFlexDisplay || !IsMirrorSessionActive) return;
            if (LatestDecodedFrame is { } cur && (Math.Abs((int)cur.Width - dims.Width) > 2 || Math.Abs((int)cur.Height - dims.Height) > 2))
                core.SendInput(InputMapping.CreateDisplayActionEvent(core.SessionId, InputMapping.DisplayActionResetVideo));
            _pendingFlexTarget = null;
        });
    }
    public void SendPinchGesture(int phase, double cx, double cy, double scaleFactor, uint videoW, uint videoH) {
        if (_core is not { } core || !IsMirrorSessionActive || IsCameraMode || videoW == 0 || videoH == 0) return;
        PinchPoint[] pts = phase == 0 ? _pinchSession.Begin(cx, cy, videoW, videoH, core.ComputePinchPoints)
            : (phase == 1 ? _pinchSession.ScaleBy(scaleFactor, core.ComputePinchPoints, cx, cy) : _pinchSession.End(core.ComputePinchPoints));
        foreach (var pt in pts)
            core.SendInput(new AmirrorInputEvent { SessionId = core.SessionId, Kind = (uint)InputKind.Touch, Action = pt.Action, Arg0 = (int)Math.Clamp(videoW, 1u, ushort.MaxValue), Arg1 = (int)Math.Clamp(videoH, 1u, ushort.MaxValue), X = pt.X, Y = pt.Y }, InputMapping.EncodePointerIdBytes(pt.PointerId));
    }

    public bool SendPointerEvent(
        MirrorMouseButton button,
        uint touchAction,
        double surfaceX,
        double surfaceY,
        double surfaceW,
        double surfaceH,
        uint videoW,
        uint videoH)
    {
        var core = _core;
        if (core is null || !IsMirrorSessionActive || IsCameraMode) return false;

        var evt = InputMapping.MapMouseEvent(
            core.SessionId, button, touchAction, surfaceX, surfaceY, surfaceW, surfaceH, videoW, videoH);
        if (evt is { } e)
        {
            core.SendInput(e);
            return true;
        }
        return false;
    }

    public void SendScrollEvent(
        double surfaceX,
        double surfaceY,
        double surfaceW,
        double surfaceH,
        uint videoW,
        uint videoH,
        double deltaX,
        double deltaY)
    {
        var core = _core;
        if (core is null || !IsMirrorSessionActive || IsCameraMode) return;

        var norm = InputMapping.NormalizePointer(surfaceX, surfaceY, surfaceW, surfaceH, videoW, videoH);
        var evt = InputMapping.CreateScrollEvent(core.SessionId, videoW, videoH, deltaX, deltaY);
        var pointBytes = InputMapping.EncodeScrollPointBytes(videoW, videoH, norm.X, norm.Y);
        core.SendInput(evt, pointBytes);
    }

    public void SendKeyEvent(int androidKeycode, uint keyAction, uint metaState = 0)
    {
        var core = _core;
        if (core is null || !IsMirrorSessionActive || IsCameraMode || androidKeycode <= 0) return;

        var evt = new AmirrorInputEvent
        {
            SessionId = core.SessionId,
            Kind = (uint)InputKind.Keycode,
            Action = keyAction,
            Arg0 = androidKeycode,
            Arg1 = (int)metaState,
        };
        core.SendInput(evt);
    }

    public void SendDisplayAction(uint action)
    {
        var core = _core;
        if (core is null || !IsMirrorSessionActive || IsCameraMode) return;

        var evt = new AmirrorInputEvent
        {
            SessionId = core.SessionId,
            Kind = (uint)InputKind.DisplayAction,
            Action = action,
        };
        core.SendInput(evt);
    }

    public void SendTextCommit(string text)
    {
        var core = _core;
        if (core is null || !IsMirrorSessionActive || IsCameraMode || string.IsNullOrEmpty(text)) return;
        core.InjectText(text);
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
        HasAdbExecutable = adbPath is not null;
        OnPropertyChanged(nameof(CanPushFiles));
        OnPropertyChanged(nameof(FilesEmptyDetail));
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
            var (ok, slice) = await Task.Run(() => core.DeviceRefresh(adbPath, timeoutMs: 5000, enrichSerial: true, enrichBattery: false));
            if (gen != Volatile.Read(ref _scanGeneration))
            {
                return;
            }
            if (slice is not null)
            {
                ApplyDevicesSlice(slice, ok);
            }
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

    private void RegisterEffectWakeup(AmirrorCoreSession core)
    {
        if (_wakeupRegistered || _disposed) return;
        _wakeupRegistered = true;
        // Post asynchronously so DrainCoreSnapshotDoorbell never re-enters CoreInterop's non-recursive _rwLock.
        core.SetEffectWakeup((_, _) =>
        {
            if (Interlocked.Exchange(ref _wakeupPending, 1) == 0)
            {
                if (_dispatcher is { } dq) dq.TryEnqueue(DrainCoreSnapshotDoorbell);
                else _ = Task.Run(DrainCoreSnapshotDoorbell);
            }
        });
    }

    private void StartDeviceTracking(AmirrorCoreSession core, string adbPath)
    {
        if (_trackingActive || _disposed) return;
        _trackingActive = true;
        try
        {
            core.ClipboardSetCapability(AmirrorClipboardSlice.CapReadAlways, ClipboardSyncMode, windowFocused: true, isScreenLocked: ClipboardBridge.IsSessionLocked);
        }
        catch { }
        RegisterEffectWakeup(core);
        try
        {
            core.DeviceStartTracking(adbPath, port: 5037, batteryPollSecs: 30);
            var (ok, _, _, slice) = core.SnapshotDevicesSlice(clear: true);
            if (ok && slice is { HasScanned: true }) ApplyDevicesSlice(slice, slice.ScanError is null);
        }
        catch (Exception ex) { System.Diagnostics.Debug.WriteLine($"device_start_tracking failed: {ex.Message}"); _ = RefreshDevicesAsync(); }
    }

    public Action<string, string, bool>? OnOsNotificationEffect { get; set; }
    private long _transferQueueSeq;
    public Action<string>? OnDismissNotificationEffect { get; set; }

    private void DrainCoreSnapshotDoorbell()
    {
        Volatile.Write(ref _wakeupPending, 0);
        if (_disposed || _core is not { } core) return;
        try
        {
            var raw = core.DispatchJson(new
            {
                op = AmirrorDispatchOps.SnapshotSlice,
                mask = (ulong)(AmirrorDirtyMask.Devices | AmirrorDirtyMask.Prefs | AmirrorDirtyMask.Files | AmirrorDirtyMask.Notify | AmirrorDirtyMask.Clipboard),
                clear = true,
            });
            using var doc = JsonDocument.Parse(raw);
            var clearedMask = doc.RootElement.TryGetProperty("cleared_mask", out var cmEl) ? cmEl.GetUInt64() : 0UL;
            if (doc.RootElement.TryGetProperty("slices", out var slices))
            {
                if ((clearedMask & (ulong)AmirrorDirtyMask.Devices) != 0 && !IsPreviewFixtureMode && slices.TryGetProperty("devices", out var devEl) && devEl.ValueKind == JsonValueKind.Object)
                {
                    var slice = JsonSerializer.Deserialize<AmirrorDevicesSlice>(devEl.GetRawText(), new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
                    if (slice is not null) ApplyDevicesSlice(slice, slice.ScanError is null);
                }
                if (slices.TryGetProperty("prefs", out var prefsEl) && prefsEl.TryGetProperty("global", out var gEl) && gEl.ValueKind == JsonValueKind.Object)
                {
                    var nextG = JsonSerializer.Deserialize<CoreGlobalPrefs>(gEl.GetRawText());
                    if (nextG is not null) _cachedGlobalPrefs = nextG;
                }
                if ((clearedMask & (ulong)AmirrorDirtyMask.Files) != 0 && slices.TryGetProperty("files", out var filesEl) && filesEl.ValueKind == JsonValueKind.Object)
                {
                    var fSlice = JsonSerializer.Deserialize<AmirrorFilesSlice>(filesEl.GetRawText(), new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
                    if (fSlice is not null) ApplyFilesSlice(fSlice);
                }
                if ((clearedMask & (ulong)AmirrorDirtyMask.Notify) != 0 && slices.TryGetProperty("notify", out var notifyEl) && notifyEl.TryGetProperty("status_i18n_key", out var keyEl))
                {
                    NotificationStatus = FormatNotifyStatus(keyEl.GetString());
                }
            }
            // Drain full FIFO batches of 32 (bounded to 32 batches / 1024 effects) so bursts never strand.
            for (var drained = 1; drained <= 32; drained++)
            {
                var effRaw = core.PollEffectsJson(32);
                using var effDoc = JsonDocument.Parse(effRaw);
                if (effDoc.RootElement.ValueKind != JsonValueKind.Array) break;
                var count = 0;
                foreach (var eff in effDoc.RootElement.EnumerateArray())
                {
                    count++;
                    var kind = eff.TryGetProperty("kind", out var kEl) ? kEl.GetString() : null;
                    if (kind == "show_toast" && eff.TryGetProperty("i18n_key", out var tEl))
                    {
                        var key = tEl.GetString();
                        if (!string.IsNullOrEmpty(key)) StatusMessage = key;
                    }
                    else if (kind == "show_os_notification"
                        && eff.TryGetProperty("id", out var idEl)
                        && eff.TryGetProperty("app_name", out var appEl))
                    {
                        var canReply = eff.TryGetProperty("can_reply", out var crEl) && crEl.GetBoolean();
                        OnOsNotificationEffect?.Invoke(idEl.GetString() ?? "", appEl.GetString() ?? "", canReply);
                    }
                    else if (kind == "dismiss_os_notification" && eff.TryGetProperty("id", out var dEl))
                    {
                        OnDismissNotificationEffect?.Invoke(dEl.GetString() ?? "");
                    }
                }
                if (count < 32) break;
                if (drained == 32 && Interlocked.Exchange(ref _wakeupPending, 1) == 0)
                {
                    if (_dispatcher is { } dq) dq.TryEnqueue(DrainCoreSnapshotDoorbell);
                    else _ = Task.Run(DrainCoreSnapshotDoorbell);
                }
            }
        }
        catch (Exception ex) { System.Diagnostics.Debug.WriteLine($"snapshot_slice failed: {ex.Message}"); }
    }

    private static string FormatNotifyStatus(string? key) => key switch
    {
        "notify.status.active" => "Active",
        "notify.status.paused_mirror_open" => "Paused while mirror window is open",
        "notify.status.no_companion" => "Notification companion APK not ready on device",
        "notify.status.allowlist_empty" => "Add allowed app package IDs before alerts flow.",
        "notify.status.listener_denied" => "Enable Android Notification Access for aMirror Helper.",
        "notify.status.not_ready" => "Waiting for Android notification listener.",
        "notify.status.poll_failed" => "Notification poll failed — retrying.",
        "notify.status.off" or null or "" => "Off",
        _ => key,
    };

    private void ApplyFilesSlice(AmirrorFilesSlice slice)
    {
        var seq = Interlocked.Increment(ref _transferQueueSeq);
        EnqueueUi(() =>
        {
            if (seq != Volatile.Read(ref _transferQueueSeq)) return;
            TransferQueue.Clear();
            foreach (var item in slice.Items)
            {
                TransferQueue.Add(new FileTransferRow(
                    item.Id, item.Direction, item.Name, item.RemoteFolder, item.LocalPath,
                    item.TotalBytes, item.TransferredBytes, item.State, item.FailureReason));
            }
        });
    }

    private void ApplyDevicesSlice(AmirrorDevicesSlice slice, bool ok)
    {
        IsPreviewFixtureMode = false;
        _applyingCoreSlice = true;
        try
        {
            if (!ok || !string.IsNullOrWhiteSpace(slice.ScanError))
            {
                var msg = string.IsNullOrWhiteSpace(slice.ScanError) ? "Device scan failed." : slice.ScanError;
                HasScanError = true;
                ReplaceDevices([]);
                StatusMessage = msg;
                DeviceBannerMessage = msg;
                UpdateBannerState();
                return;
            }
            HasScanError = false;
            var parsed = slice.Devices.Select(AmirrorCoreSession.ToDeviceRow).ToList();
            ReplaceDevices(parsed, slice.SelectedSerial);
            var online = parsed.Count(d => d.Online);
            var hasUnauth = parsed.Any(d => d.Unauthorized);
            StatusMessage = online > 0 ? $"{online} {(online == 1 ? "device" : "devices")} ready"
                : hasUnauth ? "Device detected (unauthorized)" : SpinaStrings.Get("status_no_device");
            DeviceBannerMessage = online > 0 ? "Select a device and click Start Mirror to stream over Media Foundation + D3D11."
                : hasUnauth ? SpinaStrings.Get("status_unauthorized_hint") : "No online Android device detected. Enable USB debugging or connect via Wi-Fi ADB.";
            UpdateBannerState();
        }
        finally { _applyingCoreSlice = false; }
    }

    private void ReplaceDevices(IReadOnlyList<AndroidDeviceRow> rows, string? preferredSerial = null)
    {
        _allDevices.Clear();
        _allDevices.AddRange(rows);
        ApplyDeviceFilter(preferredSerial);
    }

    private void ApplyDeviceFilter(string? preferredSerial = null)
    {
        var previousSerial = preferredSerial ?? SelectedDevice?.Serial;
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

    public async Task<(WirelessAdbConnectStatus Status, string Message)> ConnectWirelessAdbAsync(string hostInput)
    {
        var core = _core;
        if (core is null)
        {
            return (WirelessAdbConnectStatus.Failed, "Core library unavailable.");
        }

        var (epOk, endpoint, validationError) = core.ValidateWifiAdbEndpoint(hostInput, 5555);
        if (!epOk)
        {
            return (WirelessAdbConnectStatus.Failed, validationError ?? "Invalid endpoint.");
        }

        var adbPath = LocateAdbPath();
        if (adbPath is null)
        {
            return (WirelessAdbConnectStatus.Failed, "adb.exe was not found on PATH or beside the app.");
        }

        try
        {
            var res = await Task.Run(() => core.WifiConnect(adbPath, endpoint, defaultPort: 5555, timeoutMs: 10_000));
            var detail = string.IsNullOrWhiteSpace(res.Message) ? $"adb connect exited {res.ExitCode}" : res.Message;

            LastWifiAdbEndpoint = string.IsNullOrWhiteSpace(res.Endpoint) ? endpoint : res.Endpoint;
            await RefreshDevicesAsync();

            return res.Status switch
            {
                WirelessAdbConnectStatus.Connected => (res.Status, string.IsNullOrWhiteSpace(res.Message) ? $"Connected to {endpoint}." : res.Message),
                WirelessAdbConnectStatus.Unauthorized => (res.Status, "Device requires authorization \u2014 tap Allow USB debugging on your phone, then click Connect again (or close and click Refresh)."),
                _ => (WirelessAdbConnectStatus.Failed, detail),
            };
        }
        catch (Exception ex)
        {
            return (WirelessAdbConnectStatus.Failed, ex.Message);
        }
    }

    public async Task<(bool Ok, string Message)> PairWirelessAdbAsync(string pairEndpointInput, string pairingCodeInput)
    {
        var core = _core;
        if (core is null)
        {
            return (false, "Core library unavailable.");
        }

        var (epOk, pairEndpoint, endpointError) = core.ValidateWifiAdbEndpoint(pairEndpointInput, defaultPort: 0);
        if (!epOk)
        {
            return (false, endpointError ?? "Invalid endpoint.");
        }

        var (codeOk, code, codeError) = core.ValidatePairingCode(pairingCodeInput);
        if (!codeOk)
        {
            return (false, codeError ?? "Invalid pairing code.");
        }

        var adbPath = LocateAdbPath();
        if (adbPath is null)
        {
            return (false, "adb.exe was not found on PATH or beside the app.");
        }

        try
        {
            var res = await Task.Run(() => core.WifiPair(adbPath, pairEndpoint, code, timeoutMs: 15_000));
            var detail = string.IsNullOrWhiteSpace(res.Message) ? $"adb pair exited {res.ExitCode}" : res.Message;
            return (res.Ok, res.Ok && string.IsNullOrWhiteSpace(res.Message) ? $"Paired with {pairEndpoint}." : detail);
        }
        catch (Exception ex)
        {
            return (false, ex.Message);
        }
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
            FilesStatus = adb is null
                ? "Fail-closed: adb.exe not found. Install Android Platform-Tools to browse or transfer files."
                : "Connect an online Android device to browse /sdcard.";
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

    public async Task QueuePushFileAsync(string localPath)
    {
        var core = _core;
        var dev = SelectedDevice;
        var adb = LocateAdbPath();
        if (core is null || dev is null || !dev.Online || adb is null)
        {
            FilesStatus = adb is null
                ? "Push blocked (fail-closed): adb.exe is not installed on this host."
                : "Push blocked: connect an online Android device first.";
            return;
        }

        var folderRel = string.Join('/', RemoteFolderSegments.Skip(1));
        var (ok, id, err) = await Task.Run(() => core.QueueFilePush(adb, dev.Serial, folderRel, localPath));
        if (!ok)
        {
            FilesStatus = $"Push enqueue failed: {err ?? "unknown error"}";
            return;
        }
        FilesStatus = $"Queued push {Path.GetFileName(localPath)} (job {id})";
        await RefreshTransferQueueAsync();
    }

    public async Task QueuePullFileAsync(string remoteName, string destPath)
    {
        var core = _core;
        var dev = SelectedDevice;
        var adb = LocateAdbPath();
        if (core is null || dev is null || !dev.Online || adb is null)
        {
            FilesStatus = adb is null
                ? "Pull blocked (fail-closed): adb.exe is not installed on this host."
                : "Pull blocked: connect an online Android device first.";
            return;
        }

        var folderRel = string.Join('/', RemoteFolderSegments.Skip(1));
        var (ok, id, err) = await Task.Run(() => core.QueueFilePull(adb, dev.Serial, folderRel, remoteName, destPath));
        if (!ok)
        {
            FilesStatus = $"Pull enqueue failed: {err ?? "unknown error"}";
            return;
        }
        FilesStatus = $"Queued pull {remoteName} (job {id})";
        await RefreshTransferQueueAsync();
    }

    public async Task CancelTransferAsync(string transferId)
    {
        if (_core is null || string.IsNullOrWhiteSpace(transferId)) return;
        await Task.Run(() => _core.CancelFileTransfer(transferId));
        await RefreshTransferQueueAsync();
    }

    public async Task<bool> RefreshTransferQueueAsync()
    {
        var core = _core;
        if (core is null) return false;
        var seq = Interlocked.Increment(ref _transferQueueSeq);
        var items = await Task.Run(core.GetFilesQueueSnapshot);
        var hasActive = items.Any(i => i.State is "queued" or "running");
        EnqueueUi(() =>
        {
            if (seq != Volatile.Read(ref _transferQueueSeq)) return;
            TransferQueue.Clear();
            foreach (var item in items)
            {
                TransferQueue.Add(new FileTransferRow(
                    item.Id,
                    item.Direction,
                    item.Name,
                    item.RemoteFolder,
                    item.LocalPath,
                    item.TotalBytes,
                    item.TransferredBytes,
                    item.State,
                    item.FailureReason));
            }
        });
        return hasActive;
    }

    private void EnqueueUi(Action action)
    {
        if (_dispatcher is null)
        {
            action();
            return;
        }
        if (_dispatcher.HasThreadAccess)
        {
            action();
        }
        else
        {
            _dispatcher.TryEnqueue(() => action());
        }
    }

    public string BuildDiagnosticsReport() => DiagnosticsFormatter.BuildReport(
        DiagnosticsFormatter.AppVersionLabel(), CoreStatus, CodecStatus, AudioStatus,
        _allDevices.ToList(), IsMirrorSessionActive, VideoQuality, TargetFps, AudioEnabled,
        ClipboardSyncMode, DirectHidKeyMode);

    public bool ResetAllSettings()
    {
        var core = _core;
        var storedKeys = _cachedProfiles.Keys.ToList();
        var failed = false;
        if (core is not null && !_disposed)
        {
            foreach (var key in storedKeys)
            {
                try
                {
                    var raw = core.DispatchJson(new { op = "prefs_set", serial = key, delete_profile = true });
                    using var doc = JsonDocument.Parse(raw);
                    if (doc.RootElement.TryGetProperty("ok", out var okEl) && okEl.GetBoolean())
                        _cachedProfiles.Remove(key);
                    else
                        failed = true;
                }
                catch { failed = true; }
            }
            var resetGlobal = _cachedGlobalPrefs with { KeepRunningInTray = false, SavedWifiEndpoints = _cachedGlobalPrefs.SavedWifiEndpoints ?? [] };
            try
            {
                var res = core.SetPrefs(global: resetGlobal);
                if (res.Ok && res.Global is not null) _cachedGlobalPrefs = res.Global;
                else failed = true;
            }
            catch { failed = true; }
        }
        else
        {
            _cachedProfiles.Clear();
        }
        if (failed)
        {
            StatusMessage = "Could not reset all settings (failed to save preferences).";
            return false;
        }
        _loadingPrefs = true;
        try
        {
            VideoQuality = SpinaDefaults.MirrorVideoQuality;
            TargetFps = (int)SpinaDefaults.MirrorFps;
            AudioEnabled = SpinaDefaults.MirrorAudioEnabled;
            AutoReconnect = SpinaDefaults.MirrorAutoReconnect;
            KeepScreenAwake = SpinaDefaults.MirrorKeepPhoneScreenAwake;
            DirectHidKeyMode = false;
            ClipboardSyncMode = "textOnly";
            KeepRunningInTray = false;
        }
        finally
        {
            _loadingPrefs = false;
        }
        if (IsMirrorSessionActive)
        {
            var selectedKey = SelectedDevice is null ? null : SessionKeyFor(SelectedDevice);
            if (string.IsNullOrEmpty(_activeSessionKey) || string.Equals(_activeSessionKey, selectedKey, StringComparison.Ordinal))
            {
                try { _core?.SessionSetAudio(muted: !AudioEnabled); } catch { }
                if (AudioEnabled && _sessionStartedWithAudio && !_sessionAudioUnsupported)
                {
                    _activeSessionAudioEnabled = true;
                    AudioBridge.Start(_core);
                    AudioStatus = AudioBridge.StatusSummary;
                }
                else if (!AudioEnabled)
                {
                    _activeSessionAudioEnabled = false;
                    AudioBridge.Stop();
                    AudioStatus = AudioBridge.StatusSummary;
                }
            }
        }
        ClipboardBridge.PushPrivacyToCore(_core, ClipboardSyncMode);
        StatusMessage = "All settings reset to defaults.";
        return true;
    }

    public void Dispose()
    {
        _disposed = true;
        if (_trackingActive)
        {
            _trackingActive = false;
            try { _core?.DeviceStopTracking(); } catch { }
        }
        _core?.SetEffectWakeup(null);
        StopDecodeWorker();
        AudioBridge.Dispose();
        ClipboardBridge.Dispose();
        _decoder?.Dispose();
        _decoder = null;
        _core?.Dispose();
        _core = null;
    }
}
