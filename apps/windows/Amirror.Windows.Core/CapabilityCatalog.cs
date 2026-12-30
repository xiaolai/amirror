namespace Amirror.Windows.Core;

public enum CapabilitySupportStatus
{
    Supported,
    Phase2,
    UnsupportedFailClosed,
}

public sealed record CapabilityEntry(
    string Id,
    string Label,
    CapabilitySupportStatus Status,
    string StatusText,
    string Detail);

/// <summary>
/// Single in-code source of truth mirroring `apps/windows/CAPABILITY_MATRIX.md` so UI never lies.
/// </summary>
public static class CapabilityCatalog
{
    public const bool OpusAudioCompiledIn = false;
    public const bool Av1DecodeSupported = false;
    public const bool VirtualFilePromiseSupported = false;
    public const bool AutoUpdaterEnabled = false;

    public static IReadOnlyList<CapabilityEntry> Entries { get; } =
    [
        new(
            "core.cabi_bytes",
            "Spina Core ABI (ARM64)",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "amirror_core.dll exports cabi-bytes v1 and amirror_media v1."),
        new(
            "adb.discovery",
            "ADB Device Discovery",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "Parses adb devices -l via amirror-adb; shows empty state if adb or phone is absent."),
        new(
            "video.d3d11va",
            "D3D11VA SwapChainPanel",
            CapabilitySupportStatus.Phase2,
            "PHASE-2",
            "SwapChainPanel stage present; amirror_set_video_callback, ColorSpaceTag wiring, and MF/D3D11VA NV12 decode are PHASE-2."),
        new(
            "audio.opus_wasapi",
            "Audio (Opus -> WASAPI)",
            CapabilitySupportStatus.UnsupportedFailClosed,
            "UNSUPPORTED",
            "Windows MSVC cross-build compiles with --no-default-features (no bundled libopus.a); audio forwarding disabled in Settings."),
        new(
            "video.av1",
            "AV1 Hardware Decode",
            CapabilitySupportStatus.Phase2,
            "PHASE-2",
            "H.264/HEVC session negotiation is PHASE-2; AV1 is not bundled (no silent software dav1d fallback)."),
        new(
            "clipboard.privacy",
            "Clipboard Privacy Gate",
            CapabilitySupportStatus.Phase2,
            "PHASE-2",
            "Policy & Windows exclusion markers (CanIncludeInClipboardHistory, CanUploadToCloudClipboard, ExcludeClipboardContentFromMonitorProcessing) implemented; live clipboard listener pending."),
        new(
            "files.file_promise",
            "Files Transfer & Drag Promise",
            CapabilitySupportStatus.Phase2,
            "PHASE-2",
            "Async /sdcard directory listing wired; push/pull transfer queue actions and IStream virtual drag-to-Explorer remain PHASE-2."),
        new(
            "notify.toast",
            "Windows App Notifications",
            CapabilitySupportStatus.Phase2,
            "PHASE-2",
            "AppNotificationManager adapter registers cleanly with privacy-safe body helper; BridgeProvider v2 polling and inline replies remain disabled in Settings."),
        new(
            "updates.winget",
            "Updates (WinGet / MSIX)",
            CapabilitySupportStatus.Phase2,
            "PHASE-2",
            "WinGet manifest templates shipped; signed MSIX feed requires EV/OV code-signing certificate."),
    ];
}
