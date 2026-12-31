using System.Collections.Concurrent;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Spina.Generated;

namespace Amirror.Windows.Core;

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

    private static int _resolverInstalled;

    public static void EnsureResolverInstalled()
    {
        if (Interlocked.Exchange(ref _resolverInstalled, 1) != 0)
        {
            return;
        }

        NativeLibrary.SetDllImportResolver(typeof(SpinaKernelBridge).Assembly, ResolveNativeLibrary);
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
    public static partial int amirror_set_video_callback(ulong sessionId, IntPtr cb, IntPtr userData);

    [LibraryImport(NativeLibraryName)]
    public static partial int amirror_set_status_callback(ulong sessionId, IntPtr cb, IntPtr userData);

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

    public int StartMirrorSession(object configPayload)
    {
        if (SessionId == 0) return -4;
        var bytes = JsonSerializer.SerializeToUtf8Bytes(configPayload);
        fixed (byte* ptr = bytes)
        {
            return CoreInterop.amirror_session_start(SessionId, (IntPtr)ptr, (nuint)bytes.Length);
        }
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

    public (bool Ok, string? Id, string? Error) QueueFilePush(string adbPath, string serial, string folderRel, string localPath, int port = 5037)
    {
        var raw = DispatchJson(new
        {
            op = "files_queue_push",
            adb_path = adbPath,
            port,
            serial,
            folder = folderRel,
            local_path = localPath,
        });
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        var ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
        var id = root.TryGetProperty("id", out var idEl) ? idEl.GetString() : null;
        var err = root.TryGetProperty("error", out var errEl) ? errEl.GetString() : null;
        return (ok, id, err);
    }

    public (bool Ok, string? Id, string? Error) QueueFilePull(string adbPath, string serial, string folderRel, string remoteName, string destPath, int port = 5037)
    {
        var raw = DispatchJson(new
        {
            op = "files_queue_pull",
            adb_path = adbPath,
            port,
            serial,
            folder = folderRel,
            remote_name = remoteName,
            dest_path = destPath,
        });
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        var ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
        var id = root.TryGetProperty("id", out var idEl) ? idEl.GetString() : null;
        var err = root.TryGetProperty("error", out var errEl) ? errEl.GetString() : null;
        return (ok, id, err);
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

    public static bool TryOpen(out AmirrorCoreSession? session, out string statusMessage)
    {
        CoreInterop.EnsureResolverInstalled();
        session = null;

        try
        {
            var kAbi = SpinaKernelBridge.spina_kernel_abi_version();
            var mAbi = CoreInterop.amirror_media_abi_version();
            if (kAbi != SpinaKernelBridge.ExpectedAbiVersion)
            {
                statusMessage = $"Core ABI mismatch (expected {SpinaKernelBridge.ExpectedAbiVersion}, got {kAbi})";
                return false;
            }
            if (mAbi != CoreInterop.ExpectedMediaAbiVersion)
            {
                statusMessage = $"Media ABI mismatch (expected {CoreInterop.ExpectedMediaAbiVersion}, got {mAbi})";
                return false;
            }

            var rc = SpinaKernelBridge.spina_kernel_open(IntPtr.Zero, 0, out var handle, out var outBuf);
            var openJson = ConsumeSpinaBuf(outBuf);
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

    public string DispatchJson(object payload)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(payload);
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
