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
    public const bool RawPcmAudioSupported = true;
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
            "amirror_core.dll exports cabi-bytes v1 and amirror_media v1 (+crt-static, zero VCRUNTIME imports)."),
        new(
            "adb.discovery",
            "ADB Device Discovery",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "Parses adb devices -l via amirror-adb; fails closed with empty state if adb.exe or phone is absent."),
        new(
            "video.d3d11_mf",
            "Media Foundation H.264/HEVC + D3D11",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "Pure C# Media Foundation MFT decoder (inbox msmpeg2vdec H.264 + runtime-probed HEVCVideoExtension) with VirtIO-safe CPU-upload ID3D11Texture2D SwapChainPanel."),
        new(
            "audio.wasapi_raw",
            "Audio (Raw 48kHz PCM -> WASAPI)",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "WASAPI shared-mode IAudioClient/IAudioRenderClient consuming raw 48 kHz stereo float32 PCM from amirror_audio_read (audio_codec=raw)."),
        new(
            "audio.opus_wasapi",
            "Audio Codec (Opus)",
            CapabilitySupportStatus.UnsupportedFailClosed,
            "UNSUPPORTED",
            "Windows MSVC cross-build compiles with --no-default-features (no opus.dll / libopus.a bundled); Opus disabled fail-closed in favor of raw PCM."),
        new(
            "video.av1",
            "AV1 Hardware Decode",
            CapabilitySupportStatus.Phase2,
            "PHASE-2",
            "H.264/HEVC Media Foundation decode is supported; AV1 is not bundled (no silent software dav1d fallback)."),
        new(
            "input.pointer_hid",
            "Pointer, Scroll, Keys & Text Input",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "Left pointer down/move/up, wheel scroll, right-click Back, middle-click Home, keyboard, and Unicode/TSF text commit wired to amirror_send_input."),
        new(
            "clipboard.privacy",
            "Clipboard Privacy Listener",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "Win32 AddClipboardFormatListener checks CanIncludeInClipboardHistory, CanUploadToCloudClipboard, and ExcludeClipboardContentFromMonitorProcessing before reading payload; auto-sync stays paused while Android ClipboardAgent is absent."),
        new(
            "files.queue",
            "Files Transfer Queue (/sdcard)",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "Rust amirror-files async list, push, pull, status, and cancel queue wired in FilesPage with honest fail-closed notice when adb.exe is absent."),
        new(
            "files.file_promise",
            "Virtual Drag-to-Explorer (IStream)",
            CapabilitySupportStatus.Phase2,
            "PHASE-2",
            "Zero-upfront IStream virtual drag-to-Explorer remains PHASE-2; use FilesPage push/pull pickers."),
        new(
            "tray.shell_notify_icon",
            "System Tray (Shell_NotifyIconW)",
            CapabilitySupportStatus.Supported,
            "SUPPORTED",
            "Win32 notification area icon with Show, Status, and Quit menu plus clean NIM_DELETE teardown on exit."),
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
        new(
            "packaging.msix_signing",
            "Code-Signed MSIX Installer",
            CapabilitySupportStatus.UnsupportedFailClosed,
            "UNSUPPORTED",
            "Unsigned unpackaged local ARM64 build for development; EV/OV code signing requires external certificate gate."),
    ];
}
