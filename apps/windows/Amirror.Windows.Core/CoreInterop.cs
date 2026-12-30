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

/// <summary>
/// Safe managed wrapper around the in-process Rust `amirror_core.dll` kernel.
/// </summary>
public sealed unsafe class AmirrorCoreSession : IDisposable
{
    private IntPtr _handle;
    private readonly ReaderWriterLockSlim _rwLock = new(LockRecursionPolicy.NoRecursion);
    private int _disposeStarted;
    private bool _disposed;

    public uint KernelAbiVersion { get; }
    public uint MediaAbiVersion { get; }
    public ulong SessionId { get; }

    private AmirrorCoreSession(IntPtr handle, uint kernelAbi, uint mediaAbi, ulong sessionId)
    {
        _handle = handle;
        KernelAbiVersion = kernelAbi;
        MediaAbiVersion = mediaAbi;
        SessionId = sessionId;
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
            if (!string.IsNullOrEmpty(openJson))
            {
                using var doc = JsonDocument.Parse(openJson);
                if (doc.RootElement.TryGetProperty("session_id", out var sidProp))
                {
                    sid = sidProp.GetUInt64();
                }
            }

            session = new AmirrorCoreSession(handle, kAbi, mAbi, sid);
            statusMessage = $"Core ABI v{kAbi} / Media v{mAbi}";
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
