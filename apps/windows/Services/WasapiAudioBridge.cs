using System.Runtime.InteropServices;
using Amirror.Windows.Core;

namespace Amirror.Windows.Services;

public enum AudioBridgeState
{
    Idle,
    Starting,
    OpusActive,
    RawPcmActive,
    Unavailable,
    Stopped,
}

/// <summary>
/// Real WASAPI shared-mode audio renderer (`IMMDeviceEnumerator` -> `IAudioClient` -> `IAudioRenderClient`)
/// consuming 48 kHz stereo float32 PCM from `core-rt` SPSC ring (`amirror_audio_read`).
/// Reports Opus `SUPPORTED` when the loaded `amirror_core.dll` is built with `audio-opus` (static BSD-3 `opus.lib`),
/// and fails closed to the raw-PCM label when built with `--no-default-features`.
/// </summary>
public sealed unsafe class WasapiAudioBridge : IDisposable
{
    private const uint SampleRate = 48_000;
    private const ushort Channels = 2;
    private const ushort BitsPerSample = 32;
    private const ushort WaveFormatIeeeFloat = 3;
    private const int AudClntShareModeShared = 0;
    private const uint AudClntStreamFlagsAutoConvertPcm = 0x80000000;
    private const uint AudClntStreamFlagsSrcDefaultQuality = 0x08000000;
    private const uint CLSCTX_ALL = 0x17;
    private const uint COINIT_MULTITHREADED = 0x0;
    private const int S_OK = 0;
    private const int S_FALSE = 1;
    private const int RPC_E_CHANGED_MODE = unchecked((int)0x80010106);

    private static readonly Guid CLSID_MMDeviceEnumerator = new("bcde0395-e52f-467c-8e3d-c4579291692e");
    private static readonly Guid IID_IMMDeviceEnumerator = new("a95664d2-9614-4f35-a746-de8db63617e6");
    private static readonly Guid IID_IAudioClient = new("1cb9ad4c-dbfa-4c32-b178-c2f568a703b2");
    private static readonly Guid IID_IAudioRenderClient = new("f294acfc-3146-4483-a7bf-addca7c260e2");

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct WAVEFORMATEX
    {
        public ushort WFormatTag;
        public ushort NChannels;
        public uint NSamplesPerSec;
        public uint NAvgBytesPerSec;
        public ushort NBlockAlign;
        public ushort WBitsPerSample;
        public ushort CbSize;
    }

    [DllImport("ole32.dll")]
    private static extern int CoInitializeEx(IntPtr pvReserved, uint dwCoInit);

    [DllImport("ole32.dll")]
    private static extern void CoUninitialize();

    [DllImport("ole32.dll")]
    private static extern int CoCreateInstance(in Guid rclsid, IntPtr pUnkOuter, uint dwClsContext, in Guid riid, out IntPtr ppv);

    private readonly object _gate = new();
    private CancellationTokenSource? _cts;
    private Task? _renderTask;
    private string _detail = "Raw 48 kHz stereo PCM ready (Opus UNSUPPORTED in Windows core build)";
    private long _generation;
    private bool _opusSupported;

    public AudioBridgeState State { get; private set; } = AudioBridgeState.Idle;
    public bool OpusSupported => _opusSupported;
    public bool IsRunning => _renderTask is { IsCompleted: false };
    public long FramesWritten { get; private set; }
    public event Action<string>? StatusChanged;

    public void SetCodecSupport(bool opusSupported)
    {
        string summary;
        lock (_gate)
        {
            _opusSupported = opusSupported;
            if (State == AudioBridgeState.Idle)
            {
                _detail = opusSupported
                    ? "Opus 48 kHz stereo \u2192 WASAPI ready (raw PCM fallback)"
                    : "Raw 48 kHz stereo PCM ready (Opus UNSUPPORTED in Windows core build)";
            }
            summary = StatusSummary;
        }
        StatusChanged?.Invoke(summary);
    }

    public string StatusSummary => _opusSupported
        ? State switch
        {
            AudioBridgeState.Starting => "Starting WASAPI audio stream (Opus 48 kHz stereo)...",
            AudioBridgeState.OpusActive => "WASAPI audio active (Opus 48 kHz stereo)",
            AudioBridgeState.RawPcmActive => "WASAPI Raw PCM active (48 kHz stereo)",
            AudioBridgeState.Unavailable => _detail,
            AudioBridgeState.Stopped => "Stopped (Opus 48 kHz stereo ready)",
            _ => "Opus 48 kHz stereo \u2192 WASAPI ready (raw PCM fallback)",
        }
        : State switch
        {
            AudioBridgeState.Starting => "Starting WASAPI raw PCM stream (48 kHz stereo; Opus UNSUPPORTED)...",
            AudioBridgeState.OpusActive => "WASAPI audio active (48 kHz stereo; Opus UNSUPPORTED)",
            AudioBridgeState.RawPcmActive => "WASAPI Raw PCM active (48 kHz stereo; Opus UNSUPPORTED)",
            AudioBridgeState.Unavailable => _detail,
            AudioBridgeState.Stopped => "Stopped (Opus UNSUPPORTED; raw PCM ready)",
            _ => "Raw 48 kHz stereo PCM ready (Opus UNSUPPORTED in Windows core build)",
        };

    private void SetState(AudioBridgeState state, string? detail = null, long? expectedGen = null)
    {
        string summary;
        lock (_gate)
        {
            if (expectedGen is long g && g != _generation)
            {
                return;
            }
            State = state;
            if (detail is not null)
            {
                _detail = detail;
            }
            summary = StatusSummary;
        }
        StatusChanged?.Invoke(summary);
    }

    public bool Start(AmirrorCoreSession? core)
    {
        lock (_gate)
        {
            StopLocked();
            if (core is null || core.SessionId == 0)
            {
                State = AudioBridgeState.Idle;
                StatusChanged?.Invoke(StatusSummary);
                return false;
            }
            if (!OperatingSystem.IsWindows())
            {
                State = AudioBridgeState.Unavailable;
                _detail = "WASAPI requires Windows";
                StatusChanged?.Invoke(StatusSummary);
                return false;
            }

            _opusSupported = core.OpusSupported;
            _cts = new CancellationTokenSource();
            var ct = _cts.Token;
            var myGen = ++_generation;
            State = AudioBridgeState.Starting;
            StatusChanged?.Invoke(StatusSummary);
            _renderTask = Task.Factory.StartNew(() => RenderLoop(core, ct, myGen), ct, TaskCreationOptions.LongRunning, TaskScheduler.Default);
            return true;
        }
    }

    public int PullFrames(AmirrorCoreSession? core, Span<float> destinationInterleaved)
    {
        if (core is null || destinationInterleaved.IsEmpty)
        {
            destinationInterleaved.Clear();
            return 0;
        }

        return core.ReadAudioFrames(destinationInterleaved);
    }

    private void RenderLoop(AmirrorCoreSession core, CancellationToken ct, long myGen)
    {
        var comHr = CoInitializeEx(IntPtr.Zero, COINIT_MULTITHREADED);
        var didCoInit = comHr is S_OK or S_FALSE;
        if (comHr < 0 && comHr != RPC_E_CHANGED_MODE)
        {
            SetState(AudioBridgeState.Unavailable, $"WASAPI CoInitializeEx failed (0x{comHr:X8})", myGen);
            return;
        }

        IntPtr enumerator = IntPtr.Zero;
        IntPtr device = IntPtr.Zero;
        IntPtr audioClient = IntPtr.Zero;
        IntPtr renderClient = IntPtr.Zero;
        try
        {
            var hr = CoCreateInstance(CLSID_MMDeviceEnumerator, IntPtr.Zero, CLSCTX_ALL, IID_IMMDeviceEnumerator, out enumerator);
            if (hr < 0 || enumerator == IntPtr.Zero)
            {
                SetState(AudioBridgeState.Unavailable, $"MMDeviceEnumerator unavailable (0x{hr:X8})", myGen);
                return;
            }

            // eRender = 0, eMultimedia = 1
            hr = GetDefaultAudioEndpoint(enumerator, 0, 1, out device);
            if (hr < 0 || device == IntPtr.Zero)
            {
                SetState(AudioBridgeState.Unavailable, $"No default audio output endpoint (0x{hr:X8})", myGen);
                return;
            }

            hr = Activate(device, IID_IAudioClient, CLSCTX_ALL, IntPtr.Zero, out audioClient);
            if (hr < 0 || audioClient == IntPtr.Zero)
            {
                SetState(AudioBridgeState.Unavailable, $"IAudioClient activate failed (0x{hr:X8})", myGen);
                return;
            }

            var blockAlign = (ushort)(Channels * (BitsPerSample / 8));
            var fmt = new WAVEFORMATEX
            {
                WFormatTag = WaveFormatIeeeFloat,
                NChannels = Channels,
                NSamplesPerSec = SampleRate,
                NAvgBytesPerSec = SampleRate * blockAlign,
                NBlockAlign = blockAlign,
                WBitsPerSample = BitsPerSample,
                CbSize = 0,
            };

            const long bufferDurationHns = 400_000; // 40 ms
            hr = InitializeAudioClient(
                audioClient,
                AudClntShareModeShared,
                AudClntStreamFlagsAutoConvertPcm | AudClntStreamFlagsSrcDefaultQuality,
                bufferDurationHns,
                0,
                &fmt,
                IntPtr.Zero);
            if (hr < 0)
            {
                SetState(AudioBridgeState.Unavailable, $"WASAPI Initialize(48kHz f32) failed (0x{hr:X8})", myGen);
                return;
            }

            hr = GetBufferSize(audioClient, out var bufferFrames);
            if (hr < 0 || bufferFrames == 0)
            {
                SetState(AudioBridgeState.Unavailable, $"WASAPI GetBufferSize failed (0x{hr:X8})", myGen);
                return;
            }

            hr = GetService(audioClient, IID_IAudioRenderClient, out renderClient);
            if (hr < 0 || renderClient == IntPtr.Zero)
            {
                SetState(AudioBridgeState.Unavailable, $"IAudioRenderClient unavailable (0x{hr:X8})", myGen);
                return;
            }

            hr = StartAudioClient(audioClient);
            if (hr < 0)
            {
                SetState(AudioBridgeState.Unavailable, $"WASAPI Start failed (0x{hr:X8})", myGen);
                return;
            }

            // Drain stale buffered PCM from muted periods before playback so unmute does not play ~170ms backlog.
            var drainBuf = new float[960 * Channels];
            for (var i = 0; i < 64 && !ct.IsCancellationRequested; i++)
            {
                if (core.ReadAudioFrames(drainBuf) == 0)
                {
                    break;
                }
            }

            SetState(_opusSupported ? AudioBridgeState.OpusActive : AudioBridgeState.RawPcmActive, expectedGen: myGen);

            var scratch = new float[bufferFrames * Channels];
            while (!ct.IsCancellationRequested)
            {
                var padHr = GetCurrentPadding(audioClient, out var padding);
                if (padHr < 0)
                {
                    SetState(AudioBridgeState.Unavailable, $"WASAPI audio endpoint lost (GetCurrentPadding 0x{padHr:X8})", myGen);
                    break;
                }

                var avail = bufferFrames > padding ? bufferFrames - padding : 0;
                if (avail == 0)
                {
                    ct.WaitHandle.WaitOne(5);
                    continue;
                }

                var neededFloats = (int)(avail * Channels);
                if (scratch.Length < neededFloats)
                {
                    scratch = new float[neededFloats];
                }

                var span = scratch.AsSpan(0, neededFloats);
                span.Clear();
                var got = core.ReadAudioFrames(span);
                var bufHr = GetRenderBuffer(renderClient, avail, out var dstPtr);
                if (bufHr < 0 || dstPtr == null)
                {
                    SetState(AudioBridgeState.Unavailable, $"WASAPI audio endpoint lost (GetBuffer 0x{bufHr:X8})", myGen);
                    break;
                }

                var dstSpan = new Span<float>(dstPtr, neededFloats);
                span.CopyTo(dstSpan);
                var relHr = ReleaseRenderBuffer(renderClient, avail, got == 0 ? 2u /* AUDCLNT_BUFFERFLAGS_SILENT */ : 0u);
                if (relHr < 0)
                {
                    SetState(AudioBridgeState.Unavailable, $"WASAPI audio endpoint lost (ReleaseBuffer 0x{relHr:X8})", myGen);
                    break;
                }
                FramesWritten += avail;
                if (got == 0)
                {
                    ct.WaitHandle.WaitOne(8);
                }
            }

            StopAudioClient(audioClient);
        }
        catch (Exception ex)
        {
            SetState(AudioBridgeState.Unavailable, $"WASAPI error: {ex.Message}", myGen);
        }
        finally
        {
            ReleaseCom(ref renderClient);
            ReleaseCom(ref audioClient);
            ReleaseCom(ref device);
            ReleaseCom(ref enumerator);
            if (didCoInit) CoUninitialize();
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            StopLocked();
        }
    }

    private void StopLocked()
    {
        ++_generation;
        var cts = _cts;
        _cts = null;
        if (cts is not null)
        {
            cts.Cancel();
            try
            {
                _renderTask?.Wait(TimeSpan.FromMilliseconds(500));
            }
            catch
            {
                // Ignore cancellation exceptions on teardown.
            }
            cts.Dispose();
        }
        _renderTask = null;
        if (State is AudioBridgeState.OpusActive or AudioBridgeState.RawPcmActive or AudioBridgeState.Starting)
        {
            State = AudioBridgeState.Stopped;
            StatusChanged?.Invoke(StatusSummary);
        }
    }

    public void Dispose() => Stop();

    // ---- COM Vtable Helpers ----
    private static IntPtr Slot(IntPtr obj, int index) => (*(IntPtr**)obj)[index];

    private static void ReleaseCom(ref IntPtr obj)
    {
        if (obj == IntPtr.Zero) return;
        var ptr = obj;
        obj = IntPtr.Zero;
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint>)Slot(ptr, 2);
        fn(ptr);
    }

    private static int GetDefaultAudioEndpoint(IntPtr enumerator, int dataFlow, int role, out IntPtr device)
    {
        fixed (IntPtr* pOut = &device)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, int, int, IntPtr*, int>)Slot(enumerator, 4);
            return fn(enumerator, dataFlow, role, pOut);
        }
    }

    private static int Activate(IntPtr device, in Guid iid, uint clsCtx, IntPtr activationParams, out IntPtr ppv)
    {
        fixed (Guid* pIid = &iid)
        fixed (IntPtr* pOut = &ppv)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, uint, IntPtr, IntPtr*, int>)Slot(device, 3);
            return fn(device, pIid, clsCtx, activationParams, pOut);
        }
    }

    private static int InitializeAudioClient(IntPtr client, int shareMode, uint flags, long bufDur, long periodicity, WAVEFORMATEX* fmt, IntPtr sessionGuid)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, int, uint, long, long, WAVEFORMATEX*, IntPtr, int>)Slot(client, 3);
        return fn(client, shareMode, flags, bufDur, periodicity, fmt, sessionGuid);
    }

    private static int GetBufferSize(IntPtr client, out uint numFrames)
    {
        fixed (uint* pOut = &numFrames)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint*, int>)Slot(client, 4);
            return fn(client, pOut);
        }
    }

    private static int GetCurrentPadding(IntPtr client, out uint numFrames)
    {
        fixed (uint* pOut = &numFrames)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint*, int>)Slot(client, 6);
            return fn(client, pOut);
        }
    }

    private static int StartAudioClient(IntPtr client)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, int>)Slot(client, 10);
        return fn(client);
    }

    private static int StopAudioClient(IntPtr client)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, int>)Slot(client, 11);
        return fn(client);
    }

    private static int GetService(IntPtr client, in Guid riid, out IntPtr service)
    {
        fixed (Guid* pRiid = &riid)
        fixed (IntPtr* pOut = &service)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, IntPtr*, int>)Slot(client, 14);
            return fn(client, pRiid, pOut);
        }
    }

    private static int GetRenderBuffer(IntPtr renderClient, uint numFrames, out float* ppData)
    {
        fixed (float** pOut = &ppData)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, float**, int>)Slot(renderClient, 3);
            return fn(renderClient, numFrames, pOut);
        }
    }

    private static int ReleaseRenderBuffer(IntPtr renderClient, uint numFrames, uint flags)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, uint, int>)Slot(renderClient, 4);
        return fn(renderClient, numFrames, flags);
    }
}
