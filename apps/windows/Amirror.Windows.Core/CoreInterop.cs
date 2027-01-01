using System.Collections.Concurrent;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Spina.Generated;

namespace Amirror.Windows.Core;

public static class ClipboardModes
{
    public const string AgentAbsentWarning = "ClipboardAgent not active — auto-sync paused for privacy.";
    public static string Normalize(string? raw) => raw switch { "text_and_images" or "textAndImages" => "textAndImages", "text_only" or "textOnly" => "textOnly", _ => "off" };
    public static string Label(string? raw) => Normalize(raw) switch { "textOnly" => "Text Only", "textAndImages" => "Text & Images", _ => "Off" };
    public static uint Code(string? raw) => Normalize(raw) switch { "textOnly" => 1u, "textAndImages" => 2u, _ => 0u };
}

public enum VideoCodec : byte
{
    H264 = 0,
    Hevc = 1,
    Jpeg = 2,
}

[Flags]
public enum VideoFlags : byte
{
    None = 0,
    Config = 1 << 0,
    Keyframe = 1 << 1,
    CastControl = 1 << 2,
}

public enum ColorMatrix : byte
{
    Bt601 = 0,
    Bt709 = 1,
    Bt2020 = 2,
}

public enum ColorRange : byte
{
    Limited = 0,
    Full = 1,
}

public enum InputKind : uint
{
    Touch = 0,
    Scroll = 1,
    Keycode = 2,
    Uhid = 3,
    TextCommit = 4,
    DisplayAction = 5,
}

public enum StatusEvent : uint
{
    Connecting = 0,
    Connected = 1,
    Clipboard = 2,
    NoData = 3,
    Undecodable = 4,
    TeardownError = 5,
    AudioUnsupported = 6,
    Disconnected = 7,
    RecordingSaved = 8,
    RecordingPartial = 9,
    RecordingCorrupt = 10,
    Reconnecting = 11,
}

/// <summary>
/// Byte-exact mirror of `amirror_video_packet_t` in `core/amirror-ffi/include/amirror_media.h`.
/// </summary>
[StructLayout(LayoutKind.Sequential)]
public struct AmirrorVideoPacket
{
    public ulong SessionId;
    public ulong PtsUs;
    public ulong FrameSeq;
    public uint Width;
    public uint Height;
    public uint CropLeft;
    public uint CropTop;
    public uint CropRight;
    public uint CropBottom;
    public byte Codec;
    public byte Flags;
    public byte ColorMatrix;
    public byte ColorRange;
    public IntPtr Data;
    public nuint Len;
}

/// <summary>
/// Byte-exact mirror of `amirror_input_event_t` in `core/amirror-ffi/include/amirror_media.h`.
/// </summary>
[StructLayout(LayoutKind.Sequential)]
public struct AmirrorInputEvent
{
    public ulong SessionId;
    public uint Kind;
    public uint Action;
    public int Arg0;
    public int Arg1;
    public double X;
    public double Y;
    public IntPtr Data;
    public nuint Len;
}

public static partial class CoreInterop
{
    public const uint ExpectedMediaAbiVersion = 1u;
    public const string NativeLibraryName = "amirror_core";
    private const string SpinaLogicalLibraryName = "spina_kernel";

    private static readonly object ResolverLock = new();
    private static bool _resolverInstalled;

    public static void EnsureResolverInstalled()
    {
        if (Volatile.Read(ref _resolverInstalled))
        {
            return;
        }

        lock (ResolverLock)
        {
            if (_resolverInstalled)
            {
                return;
            }

            NativeLibrary.SetDllImportResolver(typeof(SpinaKernelBridge).Assembly, ResolveNativeLibrary);
            Volatile.Write(ref _resolverInstalled, true);
        }
    }

    public static IReadOnlyList<string> CandidateLibraryPaths()
    {
        var list = new List<string>();
        var env = Environment.GetEnvironmentVariable("AMIRROR_CORE_LIB");
        if (!string.IsNullOrWhiteSpace(env))
        {
            list.Add(env);
        }

        var baseDir = AppContext.BaseDirectory;
        list.Add(Path.Combine(baseDir, "amirror_core.dll"));
        list.Add(Path.Combine(baseDir, "native", "amirror_core.dll"));
        return list;
    }

    private static IntPtr ResolveNativeLibrary(string libraryName, Assembly assembly, DllImportSearchPath? searchPath)
    {
        if (!string.Equals(libraryName, SpinaLogicalLibraryName, StringComparison.OrdinalIgnoreCase) &&
            !string.Equals(libraryName, NativeLibraryName, StringComparison.OrdinalIgnoreCase))
        {
            return IntPtr.Zero;
        }

        foreach (var candidate in CandidateLibraryPaths())
        {
            if (File.Exists(candidate) && NativeLibrary.TryLoad(candidate, out var loaded))
            {
                return loaded;
            }
        }

        return NativeLibrary.TryLoad(NativeLibraryName, assembly, searchPath, out var fallback)
            ? fallback
            : IntPtr.Zero;
    }

    [LibraryImport(NativeLibraryName)]
    public static partial uint amirror_media_abi_version();

    [LibraryImport(NativeLibraryName)]
    public static partial uint amirror_audio_read(ulong sessionId, IntPtr outInterleaved, uint frames);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_audio_set_gain(ulong sessionId, float gain);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_audio_set_muted(ulong sessionId, byte muted);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_set_video_callback(ulong sessionId, IntPtr cb, IntPtr userData);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_set_status_callback(ulong sessionId, IntPtr cb, IntPtr userData);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_set_effect_wakeup(ulong sessionId, IntPtr cb, IntPtr userData);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_send_input(in AmirrorInputEvent evt);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_start(ulong sessionId, IntPtr cfgJson, nuint cfgLen);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_stop(ulong sessionId);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_set_screen_power(ulong sessionId, byte on);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_start_recording(ulong sessionId, IntPtr pathUtf8, nuint pathLen);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_stop_recording(ulong sessionId);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_set_clipboard(ulong sessionId, ulong seq, byte paste, IntPtr utf8, nuint len);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_set_clipboard_privacy(ulong sessionId, uint syncMode, byte screenLocked);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_get_clipboard(ulong sessionId, byte copyKey);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_inject_text(ulong sessionId, IntPtr utf8, nuint len);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_keyboard_mode(ulong sessionId);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_notify_frame_decoded(ulong sessionId);

    [LibraryImport(NativeLibraryName)]
    public static partial ulong amirror_session_alloc(ulong parentSessionId);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_session_release(ulong sessionId);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_parse_active_display(IntPtr utf8, nuint len);

    [LibraryImport(NativeLibraryName)]
    [return: MarshalAs(UnmanagedType.I1)]
    public static partial bool amirror_adb_cancel(ulong requestId);

    [LibraryImport(NativeLibraryName)]
    public static partial void amirror_buf_free_parts(IntPtr ptr, nuint len, nuint cap);
}

public sealed record AdbExecResult(
    bool Ok,
    int? Status,
    byte[] Stdout,
    byte[] Stderr,
    bool StdoutTruncated,
    bool StderrTruncated,
    string? Error);

public sealed record VideoPacketPayload(
    ulong SessionId,
    ulong PtsUs,
    ulong FrameSeq,
    uint Width,
    uint Height,
    uint CropLeft,
    uint CropTop,
    uint CropRight,
    uint CropBottom,
    VideoCodec Codec,
    VideoFlags Flags,
    ColorMatrix ColorMatrix,
    ColorRange ColorRange,
    byte[] Data);

public sealed record StatusEventPayload(
    ulong SessionId,
    StatusEvent Kind,
    int Code,
    string Message);

public enum WirelessAdbConnectStatus
{
    Connected,
    Unauthorized,
    Failed,
}

public sealed record CoreWifiConnectResult(
    bool Ok,
    WirelessAdbConnectStatus Status,
    string Endpoint,
    string Message,
    string Stdout,
    string Stderr,
    int ExitCode);

public sealed record CoreAdbCommandResult(
    bool Ok,
    string Message,
    string Stdout,
    string Stderr,
    int ExitCode);

public sealed record CoreGlobalPrefs(
    [property: JsonPropertyName("keep_running_in_tray")] bool? KeepRunningInTray = null,
    [property: JsonPropertyName("last_wifi_adb_endpoint")] string? LastWifiAdbEndpoint = null,
    [property: JsonPropertyName("saved_wifi_endpoints")] IReadOnlyList<AmirrorSavedWifiEndpoint>? SavedWifiEndpoints = null,
    [property: JsonPropertyName("notify_allowed_apps")] IReadOnlyDictionary<string, IReadOnlyList<string>>? NotifyAllowedApps = null,
    [property: JsonPropertyName("app_favorites")] IReadOnlyDictionary<string, IReadOnlyList<string>>? AppFavorites = null,
    [property: JsonPropertyName("notifications_enabled")] bool? NotificationsEnabled = null,
    [property: JsonPropertyName("notification_replies_enabled")] bool? NotificationRepliesEnabled = null,
    [property: JsonPropertyName("trackpad_gestures_enabled")] bool? TrackpadGesturesEnabled = null);

public sealed record CoreDeviceProfile
{
    [JsonPropertyName("mirror_video_quality")]
    public string MirrorVideoQuality { get; init; } = SpinaDefaults.MirrorVideoQuality;

    [JsonPropertyName("mirror_fps")]
    public long MirrorFps { get; init; } = SpinaDefaults.MirrorFps;

    [JsonPropertyName("mirror_audio_enabled")]
    public bool MirrorAudioEnabled { get; init; } = SpinaDefaults.MirrorAudioEnabled;

    [JsonPropertyName("mirror_display_id")]
    public long MirrorDisplayId { get; init; } = SpinaDefaults.MirrorDisplayId;

    [JsonPropertyName("mirror_auto_reconnect")]
    public bool MirrorAutoReconnect { get; init; } = SpinaDefaults.MirrorAutoReconnect;

    [JsonPropertyName("mirror_clipboard_sync_mode")]
    public string MirrorClipboardSyncMode { get; init; } = SpinaDefaults.MirrorClipboardSyncMode;

    [JsonPropertyName("mirror_keep_phone_screen_awake")]
    public bool MirrorKeepPhoneScreenAwake { get; init; } = SpinaDefaults.MirrorKeepPhoneScreenAwake;

    [JsonPropertyName("mirror_window_zoom")]
    public double? MirrorWindowZoom { get; init; } = SpinaDefaults.MirrorWindowZoom;

    [JsonPropertyName("mirror_video_codec")]
    public string? MirrorVideoCodec { get; init; }

    [JsonPropertyName("mirror_audio_source")]
    public string? MirrorAudioSource { get; init; }

    [JsonPropertyName("mirror_audio_dup")]
    public bool? MirrorAudioDup { get; init; }

    [JsonPropertyName("mirror_direct_hid_mode")]
    public bool? MirrorDirectHidMode { get; init; }

    [JsonPropertyName("mirror_auto_screen_off")]
    public bool? MirrorAutoScreenOff { get; init; }

    [JsonPropertyName("mirror_power_off_on_close")]
    public bool? MirrorPowerOffOnClose { get; init; }

    [JsonPropertyName("mirror_window_muted")]
    public bool? MirrorWindowMuted { get; init; }

    [JsonPropertyName("mirror_window_volume")]
    public double? MirrorWindowVolume { get; init; }
}

public sealed record CorePrefsSnapshot(
    bool Ok,
    CoreGlobalPrefs Global,
    IReadOnlyDictionary<string, CoreDeviceProfile> Profiles);

public sealed record CorePrefsSetResult(
    bool Ok,
    CoreGlobalPrefs? Global,
    CoreDeviceProfile? Profile,
    string? Error);

public sealed record RemoteQueueTransferItem(
    string Id,
    string Direction,
    string Name,
    string RemoteFolder,
    string LocalPath,
    ulong TotalBytes,
    ulong TransferredBytes,
    string State,
    string? FailureReason);

/// <summary>
/// Safe managed wrapper around the in-process Rust `amirror_core.dll` kernel.
/// </summary>
public sealed unsafe class AmirrorCoreSession : IDisposable
{
    private static readonly ConcurrentDictionary<ulong, Action<VideoPacketPayload>> VideoCallbacks = new();
    private static readonly ConcurrentDictionary<ulong, Action<StatusEventPayload>> StatusCallbacks = new();
    private static readonly ConcurrentDictionary<ulong, Action<ulong, ulong>> EffectWakeupCallbacks = new();
    private static readonly JsonSerializerOptions CoreJsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    public static string DefaultProfileStorePath()
    {
        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return Path.Combine(localAppData, "aMirror", "profiles.json");
    }

    private IntPtr _handle;
    private readonly ReaderWriterLockSlim _rwLock = new(LockRecursionPolicy.NoRecursion);
    private int _disposeStarted;
    private bool _disposed;

    public uint KernelAbiVersion { get; }
    public uint MediaAbiVersion { get; }
    public ulong SessionId { get; }
    public bool OpusSupported { get; }
    public string AudioCodec { get; }

    private AmirrorCoreSession(
        IntPtr handle,
        uint kernelAbi,
        uint mediaAbi,
        ulong sessionId,
        bool opusSupported,
        string audioCodec)
    {
        _handle = handle;
        KernelAbiVersion = kernelAbi;
        MediaAbiVersion = mediaAbi;
        SessionId = sessionId;
        OpusSupported = opusSupported;
        AudioCodec = audioCodec;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void NativeVideoCallbackTrampoline(AmirrorVideoPacket* pkt, IntPtr userData)
    {
        if (pkt == null) return;
        var sid = pkt->SessionId;
        if (!VideoCallbacks.TryGetValue(sid, out var handler)) return;
        var data = pkt->Data != IntPtr.Zero && pkt->Len > 0
            ? new ReadOnlySpan<byte>((void*)pkt->Data, checked((int)pkt->Len)).ToArray()
            : [];
        try
        {
            handler(new VideoPacketPayload(
                sid,
                pkt->PtsUs,
                pkt->FrameSeq,
                pkt->Width,
                pkt->Height,
                pkt->CropLeft,
                pkt->CropTop,
                pkt->CropRight,
                pkt->CropBottom,
                (VideoCodec)pkt->Codec,
                (VideoFlags)pkt->Flags,
                (ColorMatrix)pkt->ColorMatrix,
                (ColorRange)pkt->ColorRange,
                data));
        }
        catch
        {
            // Never unwind managed exceptions across native Rust FFI callback boundary.
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void NativeStatusCallbackTrampoline(
        ulong sessionId,
        uint eventKind,
        int code,
        byte* msgUtf8,
        nuint msgLen,
        IntPtr userData)
    {
        if (!StatusCallbacks.TryGetValue(sessionId, out var handler)) return;
        var msg = msgUtf8 != null && msgLen > 0
            ? Encoding.UTF8.GetString(new ReadOnlySpan<byte>(msgUtf8, checked((int)msgLen)))
            : string.Empty;
        try
        {
            handler(new StatusEventPayload(sessionId, (StatusEvent)eventKind, code, msg));
        }
        catch
        {
            // Never unwind managed exceptions across native Rust FFI callback boundary.
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static void NativeEffectWakeupTrampoline(ulong stateRev, ulong dirtyMask, IntPtr userData)
    {
        if (!EffectWakeupCallbacks.TryGetValue((ulong)userData, out var handler)) return;
        try { handler(stateRev, dirtyMask); } catch { /* Never unwind across native FFI boundary. */ }
    }

    public int SetEffectWakeup(Action<ulong, ulong>? callback)
    {
        if (SessionId == 0) return -4;
        if (callback is null)
        {
            var rc = CoreInterop.amirror_set_effect_wakeup(SessionId, IntPtr.Zero, IntPtr.Zero);
            if (rc == 0) EffectWakeupCallbacks.TryRemove(SessionId, out _);
            return rc;
        }
        EffectWakeupCallbacks[SessionId] = callback;
        delegate* unmanaged[Cdecl]<ulong, ulong, IntPtr, void> fn = &NativeEffectWakeupTrampoline;
        return CoreInterop.amirror_set_effect_wakeup(SessionId, (IntPtr)fn, (IntPtr)SessionId);
    }

    public (bool Ok, ulong StateRev, ulong DirtyMask, AmirrorDevicesSlice? Devices) SnapshotDevicesSlice(bool clear = true)
    {
        using var doc = JsonDocument.Parse(DispatchJson(new { op = AmirrorDispatchOps.SnapshotSlice, mask = (ulong)AmirrorDirtyMask.Devices, clear }));
        var root = doc.RootElement;
        var ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
        var rev = root.TryGetProperty("state_rev", out var revEl) ? revEl.GetUInt64() : 0UL;
        var mask = root.TryGetProperty("dirty_mask", out var mEl) ? mEl.GetUInt64() : 0UL;
        AmirrorDevicesSlice? slice = root.TryGetProperty("slices", out var slicesEl) && slicesEl.TryGetProperty("devices", out var devEl) && devEl.ValueKind == JsonValueKind.Object
            ? JsonSerializer.Deserialize<AmirrorDevicesSlice>(devEl.GetRawText(), CoreJsonOptions)
            : null;
        return (ok, rev, mask, slice);
    }

    public (bool Ok, AmirrorDevicesSlice? Slice) DeviceRefresh(string adbPath, int timeoutMs = 5000, bool enrichSerial = false, bool enrichBattery = false, int port = 5037)
    {
        var raw = DispatchJson(new { op = AmirrorDispatchOps.DeviceRefresh, adb_path = adbPath, port, timeout_ms = timeoutMs, enrich_serial = enrichSerial, enrich_battery = enrichBattery });
        using var doc = JsonDocument.Parse(raw);
        return (doc.RootElement.TryGetProperty("ok", out var okEl) && okEl.GetBoolean(), JsonSerializer.Deserialize<AmirrorDevicesSlice>(raw, CoreJsonOptions));
    }

    public void DeviceStartTracking(string adbPath, int port = 5037, ulong batteryPollSecs = 30) =>
        _ = DispatchJson(new { op = AmirrorDispatchOps.DeviceStartTracking, adb_path = adbPath, port, battery_poll_secs = batteryPollSecs });

    public void DeviceStopTracking() => _ = DispatchJson(new { op = AmirrorDispatchOps.DeviceStopTracking });

    public void DeviceSelect(string? serial) => _ = DispatchJson(new { op = AmirrorDispatchOps.DeviceSelect, serial });

    public NavSection ParseNavSection(string? raw)
    {
        using var doc = JsonDocument.Parse(DispatchJson(new { op = AmirrorDispatchOps.InputNavParseSection, raw }));
        var name = doc.RootElement.TryGetProperty("section", out var el) ? el.GetString() : null;
        return NavigationState.SectionFromName(name);
    }

    public LaunchOptions ParseLaunchOptions(IReadOnlyList<string> args)
    {
        using var doc = JsonDocument.Parse(DispatchJson(new { op = AmirrorDispatchOps.InputNavParseArgs, args }));
        var o = doc.RootElement.GetProperty("options");
        return new LaunchOptions(
            NavigationState.SectionFromName(o.TryGetProperty("initial_section", out var s) ? s.GetString() : null),
            !o.TryGetProperty("open_inspector", out var oi) || oi.GetBoolean(),
            o.TryGetProperty("theme_override", out var th) && th.ValueKind == JsonValueKind.String ? th.GetString() : null,
            o.TryGetProperty("enable_settings_toggles", out var et) && et.GetBoolean(),
            o.TryGetProperty("window_dip_width", out var w) && w.ValueKind == JsonValueKind.Number ? w.GetDouble() : null,
            o.TryGetProperty("window_dip_height", out var h) && h.ValueKind == JsonValueKind.Number ? h.GetDouble() : null,
            o.TryGetProperty("screenshot_output_path", out var sp) && sp.ValueKind == JsonValueKind.String ? sp.GetString() : null,
            o.TryGetProperty("screenshot_delay_ms", out var sd) && sd.ValueKind == JsonValueKind.Number ? sd.GetInt32() : 900,
            o.TryGetProperty("preview_adb_devices_file", out var pd) && pd.ValueKind == JsonValueKind.String ? pd.GetString() : null,
            o.TryGetProperty("preview_h264_file", out var ph) && ph.ValueKind == JsonValueKind.String ? ph.GetString() : null);
    }

    public void ClipboardSetCapability(string capability, string syncMode, bool windowFocused, bool isScreenLocked) =>
        _ = DispatchJson(new { op = AmirrorDispatchOps.ClipboardSetCapability, capability, sync_mode = syncMode, window_focused = windowFocused, is_screen_locked = isScreenLocked });

    public bool CheckClipboardPrivacy(string mode, string[] types, bool isScreenLocked, bool isSensitive, bool isImage)
    {
        var raw = DispatchJson(new { op = "clip_privacy_check", mode, types, is_screen_locked = isScreenLocked, is_sensitive = isSensitive, is_image = isImage });
        using var doc = JsonDocument.Parse(raw);
        return doc.RootElement.TryGetProperty("allowed", out var el) && el.GetBoolean();
    }

    public string PollEffectsJson(uint maxItems = 32)
    {
        _rwLock.EnterReadLock();
        try
        {
            ObjectDisposedException.ThrowIf(_disposed || _handle == IntPtr.Zero, this);
            var rc = SpinaKernelBridge.spina_kernel_poll_effects(_handle, maxItems, out var buf);
            var json = ConsumeSpinaBuf(buf);
            return rc == 0 && !string.IsNullOrEmpty(json) ? json : "[]";
        }
        finally { _rwLock.ExitReadLock(); }
    }

    public static AndroidDeviceRow ToDeviceRow(AmirrorDeviceSnapshotRow row) =>
        new(row.Serial, row.Serial, row.DisplayName, row.TransportLabel, row.Online, row.Resolution, row.HardwareSerial);

    public int SetVideoCallback(Action<VideoPacketPayload>? callback)
    {
        if (SessionId == 0) return -4;
        if (callback is null)
        {
            VideoCallbacks.TryRemove(SessionId, out _);
            return CoreInterop.amirror_set_video_callback(SessionId, IntPtr.Zero, IntPtr.Zero);
        }

        VideoCallbacks[SessionId] = callback;
        delegate* unmanaged[Cdecl]<AmirrorVideoPacket*, IntPtr, void> fn = &NativeVideoCallbackTrampoline;
        return CoreInterop.amirror_set_video_callback(SessionId, (IntPtr)fn, IntPtr.Zero);
    }

    public int SetStatusCallback(Action<StatusEventPayload>? callback)
    {
        if (SessionId == 0) return -4;
        if (callback is null)
        {
            StatusCallbacks.TryRemove(SessionId, out _);
            return CoreInterop.amirror_set_status_callback(SessionId, IntPtr.Zero, IntPtr.Zero);
        }

        StatusCallbacks[SessionId] = callback;
        delegate* unmanaged[Cdecl]<ulong, uint, int, byte*, nuint, IntPtr, void> fn = &NativeStatusCallbackTrampoline;
        return CoreInterop.amirror_set_status_callback(SessionId, (IntPtr)fn, IntPtr.Zero);
    }

    public int StopMirrorSession() =>
        SessionId == 0 ? 0 : CoreInterop.amirror_session_stop(SessionId);

    public int NotifyFrameDecoded() =>
        SessionId == 0 ? 0 : CoreInterop.amirror_session_notify_frame_decoded(SessionId);

    public int SendInput(in AmirrorInputEvent evt, ReadOnlySpan<byte> extraBytes = default)
    {
        if (evt.SessionId == 0) return -4;
        if (extraBytes.IsEmpty)
        {
            return CoreInterop.amirror_send_input(evt);
        }

        fixed (byte* ptr = extraBytes)
        {
            var copy = evt;
            copy.Data = (IntPtr)ptr;
            copy.Len = (nuint)extraBytes.Length;
            return CoreInterop.amirror_send_input(copy);
        }
    }

    public int InjectText(string text)
    {
        if (SessionId == 0 || string.IsNullOrEmpty(text)) return -3;
        var utf8 = Encoding.UTF8.GetBytes(text);
        fixed (byte* ptr = utf8)
        {
            return CoreInterop.amirror_session_inject_text(SessionId, (IntPtr)ptr, (nuint)utf8.Length);
        }
    }

    public int SetScreenPower(bool on) =>
        SessionId == 0 ? -4 : CoreInterop.amirror_session_set_screen_power(SessionId, on ? (byte)1 : (byte)0);

    public int SetClipboard(ulong seq, bool paste, string text)
    {
        if (SessionId == 0) return -4;
        var utf8 = Encoding.UTF8.GetBytes(text);
        fixed (byte* ptr = utf8)
        {
            return CoreInterop.amirror_session_set_clipboard(SessionId, seq, paste ? (byte)1 : (byte)0, (IntPtr)ptr, (nuint)utf8.Length);
        }
    }

    public int RequestDeviceClipboard(bool copyKey = false) =>
        SessionId == 0 ? -4 : CoreInterop.amirror_session_get_clipboard(SessionId, copyKey ? (byte)1 : (byte)0);

    public int StartRecording(string outputPath)
    {
        if (SessionId == 0 || string.IsNullOrWhiteSpace(outputPath)) return -3;
        var utf8 = Encoding.UTF8.GetBytes(outputPath);
        fixed (byte* ptr = utf8)
        {
            return CoreInterop.amirror_session_start_recording(SessionId, (IntPtr)ptr, (nuint)utf8.Length);
        }
    }

    public int StopRecording() =>
        SessionId == 0 ? -4 : CoreInterop.amirror_session_stop_recording(SessionId);

    private bool DispatchOk(object payload, out JsonDocument doc)
    {
        doc = JsonDocument.Parse(DispatchJson(payload));
        return doc.RootElement.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
    }

    public (bool Ok, string? Id, string? Error) QueueFilePush(string adbPath, string serial, string folderRel, string localPath, int port = 5037)
    {
        var ok = DispatchOk(new { op = "files_queue_push", adb_path = adbPath, port, serial, folder = folderRel, local_path = localPath }, out var doc);
        using (doc)
        {
            var root = doc.RootElement;
            return (ok, root.TryGetProperty("id", out var idEl) ? idEl.GetString() : null, root.TryGetProperty("error", out var errEl) ? errEl.GetString() : null);
        }
    }

    public (bool Ok, string? Id, string? Error) QueueFilePull(string adbPath, string serial, string folderRel, string remoteName, string destPath, int port = 5037)
    {
        var ok = DispatchOk(new { op = "files_queue_pull", adb_path = adbPath, port, serial, folder = folderRel, remote_name = remoteName, dest_path = destPath }, out var doc);
        using (doc)
        {
            var root = doc.RootElement;
            return (ok, root.TryGetProperty("id", out var idEl) ? idEl.GetString() : null, root.TryGetProperty("error", out var errEl) ? errEl.GetString() : null);
        }
    }

    public IReadOnlyList<RemoteQueueTransferItem> GetFilesQueueSnapshot()
    {
        var raw = DispatchJson(new { op = "files_queue_status" });
        return ParseFilesQueueStatusJson(raw);
    }

    /// <summary>
    /// Parses Rust `amirror-files::FileTransferItem` JSON where `status` is tagged as
    /// `{ "state": "queued"|"running"|"completed"|"cancelled"|"failed", "reason"?: "..." }`,
    /// with fallback to legacy top-level `state`/`error` fields.
    /// </summary>
    public static IReadOnlyList<RemoteQueueTransferItem> ParseFilesQueueStatusJson(string rawJson)
    {
        if (string.IsNullOrWhiteSpace(rawJson))
        {
            return [];
        }

        using var doc = JsonDocument.Parse(rawJson);
        var root = doc.RootElement;
        if (!(root.TryGetProperty("items", out var items) && items.ValueKind == JsonValueKind.Array))
        {
            return [];
        }

        var list = new List<RemoteQueueTransferItem>();
        foreach (var el in items.EnumerateArray())
        {
            var state = "queued";
            string? reason = null;
            if (el.TryGetProperty("status", out var statusEl) && statusEl.ValueKind == JsonValueKind.Object)
            {
                if (statusEl.TryGetProperty("state", out var nestedState) && nestedState.ValueKind == JsonValueKind.String)
                {
                    state = nestedState.GetString() ?? "queued";
                }
                if (statusEl.TryGetProperty("reason", out var nestedReason) && nestedReason.ValueKind == JsonValueKind.String)
                {
                    reason = nestedReason.GetString();
                }
            }
            else if (el.TryGetProperty("state", out var topState) && topState.ValueKind == JsonValueKind.String)
            {
                state = topState.GetString() ?? "queued";
            }

            if (reason is null && el.TryGetProperty("error", out var topErr) && topErr.ValueKind == JsonValueKind.String)
            {
                reason = topErr.GetString();
            }

            list.Add(new RemoteQueueTransferItem(
                el.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? "" : "",
                el.TryGetProperty("direction", out var dEl) ? dEl.GetString() ?? "" : "",
                el.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? "" : "",
                el.TryGetProperty("remote_folder", out var rfEl) ? rfEl.GetString() ?? "" : "",
                el.TryGetProperty("local_path", out var lpEl) ? lpEl.GetString() ?? "" : "",
                el.TryGetProperty("total_bytes", out var tbEl) && tbEl.ValueKind == JsonValueKind.Number ? tbEl.GetUInt64() : 0,
                el.TryGetProperty("transferred_bytes", out var xbEl) && xbEl.ValueKind == JsonValueKind.Number ? xbEl.GetUInt64() : 0,
                state,
                reason));
        }
        return list;
    }

    public bool CancelFileTransfer(string id)
    {
        var raw = DispatchJson(new { op = "files_queue_cancel", id });
        using var doc = JsonDocument.Parse(raw);
        return doc.RootElement.TryGetProperty("cancelled", out var cEl) && cEl.GetBoolean();
    }

    public static bool TryOpen(out AmirrorCoreSession? session, out string statusMessage, string? profilePath = null)
    {
        CoreInterop.EnsureResolverInstalled();
        session = null;

        try
        {
            var kAbi = SpinaKernelBridge.spina_kernel_abi_version();
            var mAbi = CoreInterop.amirror_media_abi_version();
            if (kAbi != SpinaKernelBridge.ExpectedAbiVersion || AmirrorProtocolContract.SchemaVersion != 1u || (ulong)AmirrorDirtyMask.All != 0x1FFUL)
            {
                statusMessage = $"Core ABI mismatch (expected {SpinaKernelBridge.ExpectedAbiVersion}, got {kAbi})";
                return false;
            }
            if (mAbi != CoreInterop.ExpectedMediaAbiVersion)
            {
                statusMessage = $"Media ABI mismatch (expected {CoreInterop.ExpectedMediaAbiVersion}, got {mAbi})";
                return false;
            }

            int rc;
            SpinaKernelBridge.SpinaBuf outBuf;
            if (!string.IsNullOrWhiteSpace(profilePath))
            {
                var cfgBytes = JsonSerializer.SerializeToUtf8Bytes(new { profile_path = profilePath });
                fixed (byte* cfgPtr = cfgBytes)
                {
                    rc = SpinaKernelBridge.spina_kernel_open((IntPtr)cfgPtr, (nuint)cfgBytes.Length, out var hWithCfg, out outBuf);
                    var openJsonWithCfg = ConsumeSpinaBuf(outBuf);
                    return FinishOpen(rc, hWithCfg, openJsonWithCfg, kAbi, mAbi, out session, out statusMessage);
                }
            }

            rc = SpinaKernelBridge.spina_kernel_open(IntPtr.Zero, 0, out var handle, out outBuf);
            var openJson = ConsumeSpinaBuf(outBuf);
            return FinishOpen(rc, handle, openJson, kAbi, mAbi, out session, out statusMessage);
        }
        catch (DllNotFoundException)
        {
            statusMessage = "Core library unavailable (amirror_core.dll not found)";
            return false;
        }
        catch (EntryPointNotFoundException ex)
        {
            statusMessage = $"Core symbol missing: {ex.Message}";
            return false;
        }
        catch (BadImageFormatException)
        {
            statusMessage = "Core library architecture mismatch";
            return false;
        }
    }

    private static bool FinishOpen(
        int rc,
        IntPtr handle,
        string openJson,
        uint kAbi,
        uint mAbi,
        out AmirrorCoreSession? session,
        out string statusMessage)
    {
        session = null;
        if (rc != 0 || handle == IntPtr.Zero)
        {
            statusMessage = $"Core open failed (code {rc})";
            return false;
        }

        ulong sid = 0;
        var opusSupported = false;
        var audioCodec = "raw";
        if (!string.IsNullOrEmpty(openJson))
        {
            using var doc = JsonDocument.Parse(openJson);
            if (doc.RootElement.TryGetProperty("session_id", out var sidProp))
            {
                sid = sidProp.GetUInt64();
            }
            if (doc.RootElement.TryGetProperty("opus_supported", out var opusProp) &&
                opusProp.ValueKind is JsonValueKind.True or JsonValueKind.False)
            {
                opusSupported = opusProp.GetBoolean();
            }
            if (doc.RootElement.TryGetProperty("audio_codec", out var codecProp) &&
                codecProp.ValueKind == JsonValueKind.String)
            {
                audioCodec = codecProp.GetString() ?? (opusSupported ? "opus" : "raw");
            }
        }

        session = new AmirrorCoreSession(handle, kAbi, mAbi, sid, opusSupported, audioCodec);
        statusMessage = opusSupported
            ? $"Core ABI v{kAbi} / Media v{mAbi} (Opus ON)"
            : $"Core ABI v{kAbi} / Media v{mAbi} (Raw PCM)";
        return true;
    }

    public string DispatchJson(object payload)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(payload, CoreJsonOptions);
        _rwLock.EnterReadLock();
        try
        {
            ObjectDisposedException.ThrowIf(_disposed || _handle == IntPtr.Zero, this);
            fixed (byte* ptr = bytes)
            {
                var rc = SpinaKernelBridge.spina_kernel_dispatch(_handle, (IntPtr)ptr, (nuint)bytes.Length, out var outBuf);
                var resp = ConsumeSpinaBuf(outBuf);
                if (rc != 0)
                {
                    throw new InvalidOperationException($"spina_kernel_dispatch failed with code {rc}");
                }
                return resp;
            }
        }
        finally
        {
            _rwLock.ExitReadLock();
        }
    }

    public string SnapshotJson()
    {
        _rwLock.EnterReadLock();
        try
        {
            ObjectDisposedException.ThrowIf(_disposed || _handle == IntPtr.Zero, this);
            var rc = SpinaKernelBridge.spina_kernel_snapshot(_handle, out var outBuf);
            var resp = ConsumeSpinaBuf(outBuf);
            if (rc != 0)
            {
                throw new InvalidOperationException($"spina_kernel_snapshot failed with code {rc}");
            }
            return resp;
        }
        finally
        {
            _rwLock.ExitReadLock();
        }
    }

    public int ReadAudioFrames(Span<float> interleavedStereo)
    {
        if (interleavedStereo.IsEmpty || SessionId == 0)
        {
            return 0;
        }

        var frames = (uint)(interleavedStereo.Length / 2);
        fixed (float* ptr = interleavedStereo)
        {
            return (int)CoreInterop.amirror_audio_read(SessionId, (IntPtr)ptr, frames);
        }
    }

    public int SetAudioGain(float gain) =>
        SessionId == 0 || !float.IsFinite(gain) ? -3 : CoreInterop.amirror_audio_set_gain(SessionId, gain);

    public int SetAudioMuted(bool muted) =>
        SessionId == 0 ? -3 : CoreInterop.amirror_audio_set_muted(SessionId, muted ? (byte)1 : (byte)0);

    public string BuildSessionConfigJson(object requestPayload)
    {
        var raw = DispatchJson(requestPayload);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        if (!(root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean()) ||
            !root.TryGetProperty("config", out var cfgEl))
        {
            throw new InvalidOperationException("session_build_config failed");
        }
        return cfgEl.GetRawText();
    }

    public (bool Ok, float Gain, bool Muted) SessionSetAudio(float? gain = null, bool? muted = null)
    {
        var req = new Dictionary<string, object> { ["op"] = AmirrorDispatchOps.SessionSetAudio, ["session_id"] = SessionId };
        if (gain is float g) req["gain"] = g;
        if (muted is bool m) req["muted"] = m;
        var raw = DispatchJson(req);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        var ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
        var outGain = root.TryGetProperty("gain", out var gEl) ? gEl.GetSingle() : 1.0f;
        var outMuted = root.TryGetProperty("muted", out var mEl) && mEl.GetBoolean();
        return (ok, outGain, outMuted);
    }

    public void SessionFocus(string action, string? serial = null, string? hardwareSerial = null, string? status = null, string? configJson = null)
    {
        var req = new Dictionary<string, object> { ["op"] = AmirrorDispatchOps.SessionFocus, ["action"] = action, ["session_id"] = SessionId };
        if (serial is not null) req["serial"] = serial;
        if (hardwareSerial is not null) req["hardware_serial"] = hardwareSerial;
        if (status is not null) req["status"] = status;
        if (configJson is not null)
        {
            using var doc = JsonDocument.Parse(configJson);
            foreach (var k in new[] { "audio_enabled", "audio_source", "audio_dup", "video_codec" }) if (doc.RootElement.TryGetProperty(k, out var v)) req[k] = v.Clone();
        }
        _ = DispatchJson(req);
    }

    public int StartMirrorSessionJson(string configJson)
    {
        if (SessionId == 0) return -4;
        var bytes = Encoding.UTF8.GetBytes(configJson);
        fixed (byte* ptr = bytes)
        {
            return CoreInterop.amirror_session_start(SessionId, (IntPtr)ptr, (nuint)bytes.Length);
        }
    }

    public int SetClipboardPrivacy(uint syncMode, bool screenLocked) =>
        CoreInterop.amirror_session_set_clipboard_privacy(SessionId, syncMode, screenLocked ? (byte)1 : (byte)0);

    public int? ParseActiveDisplay(string dumpsys)
    {
        var utf8 = Encoding.UTF8.GetBytes(dumpsys);
        fixed (byte* ptr = utf8)
        {
            var rc = CoreInterop.amirror_parse_active_display((IntPtr)ptr, (nuint)utf8.Length);
            return rc >= 0 ? rc : null;
        }
    }

    public IReadOnlyList<AmirrorDeviceSnapshotRow> ParseAdbDevices(string stdout)
    {
        var raw = DispatchJson(new { op = "adb_parse_devices", stdout });
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        if (!(root.TryGetProperty("devices", out var devs) && devs.ValueKind == JsonValueKind.Array))
        {
            return [];
        }
        return JsonSerializer.Deserialize<List<AmirrorDeviceSnapshotRow>>(devs.GetRawText(), CoreJsonOptions) ?? [];
    }

    public (bool Ok, string Endpoint, string? Error) ValidateWifiAdbEndpoint(string input, int defaultPort = 5555)
    {
        var ok = DispatchOk(new { op = "adb_validate_wifi_endpoint", input, default_port = defaultPort }, out var doc);
        using (doc) return (ok, ReadString(doc.RootElement, "endpoint"), doc.RootElement.TryGetProperty("error", out var e) && e.ValueKind == JsonValueKind.String ? e.GetString() : null);
    }

    public (bool Ok, string Code, string? Error) ValidatePairingCode(string input)
    {
        var ok = DispatchOk(new { op = "adb_validate_pairing_code", input }, out var doc);
        using (doc) return (ok, ReadString(doc.RootElement, "code"), doc.RootElement.TryGetProperty("error", out var e) && e.ValueKind == JsonValueKind.String ? e.GetString() : null);
    }

    public CoreWifiConnectResult WifiConnect(string adbPath, string endpoint, int defaultPort = 5555, int timeoutMs = 10_000, int port = 5037)
    {
        var ok = DispatchOk(new { op = "adb_wifi_connect", adb_path = adbPath, port, endpoint, default_port = defaultPort, timeout_ms = timeoutMs }, out var doc);
        using (doc)
        {
            var root = doc.RootElement;
            var status = ReadString(root, "status") switch
            {
                "connected" => WirelessAdbConnectStatus.Connected,
                "unauthorized" => WirelessAdbConnectStatus.Unauthorized,
                _ => WirelessAdbConnectStatus.Failed,
            };
            return new CoreWifiConnectResult(ok, status, ReadString(root, "endpoint"), ReadString(root, "message"), ReadString(root, "stdout"), ReadString(root, "stderr"), ReadInt32(root, "exit_code", -1));
        }
    }

    public CoreAdbCommandResult WifiPair(string adbPath, string endpoint, string code, int timeoutMs = 15_000, int port = 5037) =>
        ParseAdbCommandResult(DispatchJson(new { op = "adb_wifi_pair", adb_path = adbPath, port, endpoint, code, timeout_ms = timeoutMs }));

    public CoreAdbCommandResult OpenUrl(string adbPath, string serial, string url, int timeoutMs = 5000, int port = 5037) =>
        ParseAdbCommandResult(DispatchJson(new { op = "adb_open_url", adb_path = adbPath, port, serial, url, timeout_ms = timeoutMs }));

    public (int Width, int Height)? NormalizeFlexDisplaySize(double widthPt, double heightPt, double scale) {
        using var doc = JsonDocument.Parse(DispatchJson(new { op = "geometry_normalize_flex", width_pt = widthPt, height_pt = heightPt, scale }));
        var r = doc.RootElement;
        return r.TryGetProperty("ok", out var ok) && ok.GetBoolean() ? (r.GetProperty("width").GetInt32(), r.GetProperty("height").GetInt32()) : null;
    }

    public (double X1, double Y1, double X2, double Y2)? ComputePinchPoints(double cx, double cy, double halfSpan, double angleRad, uint videoW, uint videoH) {
        using var doc = JsonDocument.Parse(DispatchJson(new { op = "geometry_pinch_points", cx, cy, half_span = halfSpan, angle_rad = angleRad, video_w = videoW, video_h = videoH }));
        var r = doc.RootElement;
        if (!(r.TryGetProperty("ok", out var ok) && ok.GetBoolean())) return null;
        var p1 = r.GetProperty("p1"); var p2 = r.GetProperty("p2");
        return (p1.GetProperty("x").GetDouble(), p1.GetProperty("y").GetDouble(), p2.GetProperty("x").GetDouble(), p2.GetProperty("y").GetDouble());
    }

    public static (ulong LastFinalizedId, bool Active, string? Message) ParseRecordingOutcome(string raw)
    {
        try
        {
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;
            var finId = root.TryGetProperty("last_finalized_id", out var idEl) && idEl.ValueKind == JsonValueKind.Number && idEl.TryGetUInt64(out var parsedId)
                ? parsedId
                : 0UL;
            var active = root.TryGetProperty("active", out var actEl) && actEl.ValueKind == JsonValueKind.True;
            string? text = null;
            if (root.TryGetProperty("last_event", out var evEl) && evEl.ValueKind == JsonValueKind.Number && evEl.TryGetUInt32(out var evCode))
            {
                var msg = root.TryGetProperty("last_message", out var mEl) && mEl.ValueKind == JsonValueKind.String ? mEl.GetString() ?? "" : "";
                text = (StatusEvent)evCode switch
                {
                    StatusEvent.RecordingSaved => string.IsNullOrWhiteSpace(msg) ? "Saved recording" : $"Saved recording: {msg}",
                    StatusEvent.RecordingPartial => string.IsNullOrWhiteSpace(msg) ? "Partial recording saved" : $"Partial recording: {msg}",
                    StatusEvent.RecordingCorrupt => string.IsNullOrWhiteSpace(msg) ? "Recording could not be finalized cleanly" : $"Recording corrupt: {msg}",
                    _ => null,
                };
            }
            return (finId, active, text);
        }
        catch { return (0UL, false, null); }
    }

    public CorePrefsSnapshot GetPrefs()
    {
        var ok = DispatchOk(new { op = "prefs_get" }, out var doc);
        using (doc)
        {
            var root = doc.RootElement;
            var global = root.TryGetProperty("global", out var gEl) && gEl.ValueKind == JsonValueKind.Object
                ? NormalizeGlobalPrefs(JsonSerializer.Deserialize<CoreGlobalPrefs>(gEl.GetRawText(), CoreJsonOptions))
                : new CoreGlobalPrefs(SavedWifiEndpoints: []);
            var profiles = root.TryGetProperty("profiles", out var pEl) && pEl.ValueKind == JsonValueKind.Object
                ? JsonSerializer.Deserialize<Dictionary<string, CoreDeviceProfile>>(pEl.GetRawText(), CoreJsonOptions) ?? new(StringComparer.Ordinal)
                : new Dictionary<string, CoreDeviceProfile>(StringComparer.Ordinal);
            return new CorePrefsSnapshot(ok, global, profiles);
        }
    }

    public CorePrefsSetResult SetPrefs(object? global = null, string? serial = null, object? profile = null)
    {
        var payload = new Dictionary<string, object> { ["op"] = "prefs_set" };
        if (global is not null) payload["global"] = global;
        if (serial is not null) payload["serial"] = serial;
        if (profile is not null) payload["profile"] = profile;
        var ok = DispatchOk(payload, out var doc);
        using (doc)
        {
            var root = doc.RootElement;
            var outGlobal = root.TryGetProperty("global", out var gEl) && gEl.ValueKind == JsonValueKind.Object
                ? NormalizeGlobalPrefs(JsonSerializer.Deserialize<CoreGlobalPrefs>(gEl.GetRawText(), CoreJsonOptions))
                : null;
            var outProfile = root.TryGetProperty("profile", out var pEl) && pEl.ValueKind == JsonValueKind.Object
                ? JsonSerializer.Deserialize<CoreDeviceProfile>(pEl.GetRawText(), CoreJsonOptions)
                : null;
            var error = root.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String ? errEl.GetString() : null;
            return new CorePrefsSetResult(ok, outGlobal, outProfile, error);
        }
    }

    private static CoreGlobalPrefs NormalizeGlobalPrefs(CoreGlobalPrefs? prefs) =>
        prefs is null
            ? new CoreGlobalPrefs(SavedWifiEndpoints: [])
            : prefs with { SavedWifiEndpoints = prefs.SavedWifiEndpoints ?? [] };

    private static CoreAdbCommandResult ParseAdbCommandResult(string raw)
    {
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        var ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
        return new CoreAdbCommandResult(
            ok,
            ReadString(root, "message"),
            ReadString(root, "stdout"),
            ReadString(root, "stderr"),
            ReadInt32(root, "exit_code", -1));
    }

    private static string ReadString(JsonElement root, string name) =>
        root.TryGetProperty(name, out var el) && el.ValueKind == JsonValueKind.String
            ? el.GetString() ?? string.Empty
            : string.Empty;

    private static int ReadInt32(JsonElement root, string name, int fallback) =>
        root.TryGetProperty(name, out var el) && el.ValueKind == JsonValueKind.Number
            ? el.GetInt32()
            : fallback;

    public AdbExecResult AdbExec(string adbPath, string[] args, int port = 5037, ulong timeoutMs = 5000, int maxBytes = 4 * 1024 * 1024)
    {
        var raw = DispatchJson(new
        {
            op = "adb_exec",
            adb_path = adbPath,
            host = "127.0.0.1",
            port,
            pin_host = true,
            args,
            timeout_ms = timeoutMs,
            max_bytes = maxBytes,
        });

        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        var ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
        int? status = root.TryGetProperty("status", out var stEl) && stEl.ValueKind == JsonValueKind.Number
            ? stEl.GetInt32()
            : null;
        var stdoutB64 = root.TryGetProperty("stdout_b64", out var soEl) ? soEl.GetString() ?? "" : "";
        var stderrB64 = root.TryGetProperty("stderr_b64", out var seEl) ? seEl.GetString() ?? "" : "";
        var stdoutTrunc = root.TryGetProperty("stdout_truncated", out var sotEl) && sotEl.GetBoolean();
        var stderrTrunc = root.TryGetProperty("stderr_truncated", out var setEl) && setEl.GetBoolean();
        var err = root.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String
            ? errEl.GetString()
            : null;

        return new AdbExecResult(
            ok,
            status,
            stdoutB64.Length > 0 ? Convert.FromBase64String(stdoutB64) : [],
            stderrB64.Length > 0 ? Convert.FromBase64String(stderrB64) : [],
            stdoutTrunc,
            stderrTrunc,
            err);
    }

    private static string ConsumeSpinaBuf(SpinaKernelBridge.SpinaBuf buf)
    {
        try
        {
            if (buf.Ptr == IntPtr.Zero || buf.Len == 0)
            {
                return string.Empty;
            }
            var span = new ReadOnlySpan<byte>((void*)buf.Ptr, checked((int)buf.Len));
            return Encoding.UTF8.GetString(span);
        }
        finally
        {
            if (buf.Ptr != IntPtr.Zero || buf.Cap != 0)
            {
                SpinaKernelBridge.spina_buf_free(buf);
            }
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposeStarted, 1) != 0)
        {
            return;
        }
        SetEffectWakeup(null);
        _rwLock.EnterWriteLock();
        try
        {
            _disposed = true;
            if (_handle != IntPtr.Zero)
            {
                var h = _handle;
                _handle = IntPtr.Zero;
                SpinaKernelBridge.spina_kernel_close(h);
            }
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
        _rwLock.Dispose();
    }
}
