using System.Runtime.InteropServices;

namespace Amirror.Windows.Core;

public sealed record DecodedVideoFrame(
    uint Width,
    uint Height,
    int StrideBytes,
    byte[] BgraPixels,
    VideoCodec Codec,
    ColorMatrix ColorMatrix,
    ColorRange ColorRange,
    ulong PtsUs);

public sealed record CodecProbeResult(bool H264Available, bool HevcAvailable, string Summary);

/// <summary>
/// Pure C# Media Foundation COM MFT video decoder (H.264 via inbox `msmpeg2vdec.dll`,
/// HEVC probed dynamically via `HEVCVideoExtension`).
/// Outputs top-down tightly packed BGRA32 frames suitable for VirtIO-safe CPU-upload `ID3D11Texture2D`.
/// </summary>
public sealed unsafe class MediaFoundationDecoder : IDisposable
{
    private const uint MF_VERSION = 0x00020070;
    private const uint MFSTARTUP_NOSOCKET = 0x00000001;
    private const uint COINIT_MULTITHREADED = 0x0;
    private const uint CLSCTX_INPROC_SERVER = 0x1;

    private const int S_OK = 0;
    private const int S_FALSE = 1;
    private const int RPC_E_CHANGED_MODE = unchecked((int)0x80010106);
    private const int MF_E_NOTACCEPTING = unchecked((int)0xC00D36B5);
    private const int MF_E_TRANSFORM_STREAM_CHANGE = unchecked((int)0xC00D6D61);
    private const int MF_E_TRANSFORM_NEED_MORE_INPUT = unchecked((int)0xC00D6D72);
    private const int MF_E_NO_MORE_TYPES = unchecked((int)0xC00D36B9);

    private const uint MFT_ENUM_FLAG_SYNCMFT = 0x00000001;
    private const uint MFT_ENUM_FLAG_ASYNCMFT = 0x00000002;
    private const uint MFT_ENUM_FLAG_LOCALMFT = 0x00000010;
    private const uint MFT_ENUM_FLAG_SORTANDFILTER = 0x00000040;
    private const uint MFT_OUTPUT_STREAM_PROVIDES_SAMPLES = 0x00000100;

    private const uint MFT_MESSAGE_COMMAND_FLUSH = 0x00000000;
    private const uint MFT_MESSAGE_COMMAND_DRAIN = 0x00000001;
    private const uint MFT_MESSAGE_NOTIFY_BEGIN_STREAMING = 0x10000000;
    private const uint MFT_MESSAGE_NOTIFY_END_STREAMING = 0x10000001;
    private const uint MFT_MESSAGE_NOTIFY_END_OF_STREAM = 0x10000002;
    private const uint MFT_MESSAGE_NOTIFY_START_OF_STREAM = 0x10000003;

    // Verified Windows SDK GUIDs (mfapi.h / mftransform.h / mfobjects.h)
    private static readonly Guid MFT_CATEGORY_VIDEO_DECODER = new("d6c02d4b-6833-45b4-971a-05a4b04bab91");
    private static readonly Guid CLSID_CMSH264DecoderMFT = new("62ce7e72-4c71-4d20-b15d-452831a87d9d");
    private static readonly Guid IID_IMFTransform = new("bf94c121-5b05-4e6f-8000-ba598961414d");

    private static readonly Guid MF_MT_MAJOR_TYPE = new("48eba18e-f8c9-4687-bf11-0a74c9f96a8f");
    private static readonly Guid MF_MT_SUBTYPE = new("f7e34c9a-42e8-4714-b74b-cb29d72c35e5");
    private static readonly Guid MF_MT_FRAME_SIZE = new("1652c33d-d6b2-4012-b834-72030849a37d");
    private static readonly Guid MF_MT_DEFAULT_STRIDE = new("644b4e48-1e02-4516-b0eb-c01ca9d49ac6");
    private static readonly Guid MF_MT_MINIMUM_DISPLAY_APERTURE = new("d7388766-18fe-48c6-a177-ee894867c8c4");

    private static readonly Guid MFMediaType_Video = MakeFourCcGuid("vids");
    private static readonly Guid MFVideoFormat_H264 = MakeFourCcGuid("H264");
    private static readonly Guid MFVideoFormat_HEVC = MakeFourCcGuid("HEVC");
    private static readonly Guid MFVideoFormat_NV12 = MakeFourCcGuid("NV12");
    private static readonly Guid MFVideoFormat_IYUV = MakeFourCcGuid("IYUV");
    private static readonly Guid MFVideoFormat_YV12 = MakeFourCcGuid("YV12");
    private static readonly Guid MFVideoFormat_RGB32 = new("00000016-0000-0010-8000-00aa00389b71");
    private static readonly Guid MFVideoFormat_ARGB32 = new("00000015-0000-0010-8000-00aa00389b71");

    [StructLayout(LayoutKind.Sequential)]
    private struct MFT_REGISTER_TYPE_INFO
    {
        public Guid MajorType;
        public Guid SubType;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MFT_OUTPUT_STREAM_INFO
    {
        public uint DwFlags;
        public uint CbSize;
        public uint CbAlignment;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MFT_OUTPUT_DATA_BUFFER
    {
        public uint DwStreamID;
        public IntPtr PSample;
        public uint DwStatus;
        public IntPtr PEvents;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MFVideoArea
    {
        public int OffsetX;
        public int OffsetY;
        public int Width;
        public int Height;
    }

    [DllImport("ole32.dll")]
    private static extern int CoInitializeEx(IntPtr pvReserved, uint dwCoInit);

    [DllImport("ole32.dll")]
    private static extern void CoUninitialize();

    [DllImport("ole32.dll")]
    private static extern int CoCreateInstance(in Guid rclsid, IntPtr pUnkOuter, uint dwClsContext, in Guid riid, out IntPtr ppv);

    [DllImport("ole32.dll")]
    private static extern void CoTaskMemFree(IntPtr pv);

    [DllImport("mfplat.dll")]
    private static extern int MFStartup(uint version, uint dwFlags);

    [DllImport("mfplat.dll")]
    private static extern int MFShutdown();

    [DllImport("mfplat.dll")]
    private static extern int MFCreateMediaType(out IntPtr ppMFType);

    [DllImport("mfplat.dll")]
    private static extern int MFCreateSample(out IntPtr ppIMFSample);

    [DllImport("mfplat.dll")]
    private static extern int MFCreateMemoryBuffer(uint cbMaxLength, out IntPtr ppBuffer);

    [DllImport("mfplat.dll")]
    private static extern int MFTEnumEx(
        Guid guidCategory,
        uint flags,
        IntPtr pInputType,
        IntPtr pOutputType,
        out IntPtr pppMFTActivate,
        out uint pnumMFTActivate);

    private readonly object _gate = new();
    private System.Collections.Concurrent.BlockingCollection<Action>? _comQueue;
    private Thread? _comThread;
    private bool _mfStarted;
    private bool _disposed;
    private IntPtr _transform;
    private uint _inputStreamId;
    private uint _outputStreamId;
    private bool _mftProvidesOutputSamples;
    private uint _outputBufferSize;
    private Guid _outputSubtype;
    private uint _codedWidth;
    private uint _codedHeight;
    private uint _displayWidth;
    private uint _displayHeight;
    private int _cropX;
    private int _cropY;
    private int _defaultStride;
    private VideoCodec _activeCodec = VideoCodec.H264;
    private bool _streamInitialized;
    private byte[]? _cachedSpsPps;
    private bool _needsReset;

    public VideoCodec ActiveCodec => _activeCodec;
    public bool IsInitialized => _transform != IntPtr.Zero && _streamInitialized;
    public uint OutputWidth => _displayWidth > 0 ? _displayWidth : _codedWidth;
    public uint OutputHeight => _displayHeight > 0 ? _displayHeight : _codedHeight;
    public string DecoderStatus { get; private set; } = "Uninitialized";

    public static bool IsSupportedPlatform => OperatingSystem.IsWindows();

    private static Guid MakeFourCcGuid(string fourCc)
    {
        uint fcc = fourCc[0]
            | ((uint)fourCc[1] << 8)
            | ((uint)fourCc[2] << 16)
            | ((uint)fourCc[3] << 24);
        return new Guid(fcc, 0x0000, 0x0010, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71);
    }

    public static CodecProbeResult ProbeCodecs()
    {
        if (!IsSupportedPlatform)
        {
            return new CodecProbeResult(false, false, "Media Foundation unavailable on non-Windows host");
        }

        try
        {
            var comHr = CoInitializeEx(IntPtr.Zero, COINIT_MULTITHREADED);
            var didCoInit = comHr is S_OK or S_FALSE;
            int mfHr;
            try
            {
                mfHr = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
            }
            catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
            {
                if (didCoInit) CoUninitialize();
                return new CodecProbeResult(false, false, $"Media Foundation unavailable ({ex.GetType().Name}: missing mfplat.dll / Windows Media Feature Pack)");
            }
            if (mfHr < 0)
            {
                if (didCoInit) CoUninitialize();
                return new CodecProbeResult(false, false, $"MFStartup failed (0x{mfHr:X8})");
            }

            try
            {
                var h264 = CanInstantiateDecoder(VideoCodec.H264);
                var hevc = CanInstantiateDecoder(VideoCodec.Hevc);
                var summary = (h264, hevc) switch
                {
                    (true, true) => "H.264 (msmpeg2vdec) + HEVC (HEVCVideoExtension) available",
                    (true, false) => "H.264 (msmpeg2vdec) available; HEVC unavailable (install HEVC Video Extension)",
                    (false, true) => "HEVC available; H.264 MFT unavailable",
                    _ => "No H.264/HEVC Media Foundation decoder available",
                };
                return new CodecProbeResult(h264, hevc, summary);
            }
            finally
            {
                MFShutdown();
                if (didCoInit) CoUninitialize();
            }
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            return new CodecProbeResult(false, false, $"Media Foundation unavailable ({ex.GetType().Name})");
        }
    }

    private static bool CanInstantiateDecoder(VideoCodec codec)
    {
        IntPtr mft = IntPtr.Zero;
        try
        {
            mft = TryCreateDecoderMft(codec, out _);
            return mft != IntPtr.Zero;
        }
        finally
        {
            ReleaseCom(ref mft);
        }
    }

    private T RunOnComThread<T>(Func<T> action)
    {
        System.Collections.Concurrent.BlockingCollection<Action>? queue;
        lock (_gate)
        {
            if (_disposed)
            {
                throw new ObjectDisposedException(nameof(MediaFoundationDecoder));
            }
            if (_comThread is null || _comQueue is null)
            {
                var q = new System.Collections.Concurrent.BlockingCollection<Action>();
                var t = new Thread(() =>
                {
                    var comHr = CoInitializeEx(IntPtr.Zero, COINIT_MULTITHREADED);
                    var didCoInit = comHr is S_OK or S_FALSE;
                    try
                    {
                        foreach (var work in q.GetConsumingEnumerable())
                        {
                            work();
                        }
                    }
                    finally
                    {
                        ReleaseDecoderTransform(clearSpsPps: true);
                        if (_mfStarted)
                        {
                            try { MFShutdown(); } catch { }
                            _mfStarted = false;
                        }
                        if (didCoInit)
                        {
                            try { CoUninitialize(); } catch { }
                        }
                    }
                })
                {
                    IsBackground = true,
                    Name = "Amirror.MediaFoundation.COM",
                };
                _comQueue = q;
                _comThread = t;
                t.Start();
            }
            queue = _comQueue;
        }

        if (Thread.CurrentThread == _comThread)
        {
            return action();
        }

        using var done = new ManualResetEventSlim(false);
        T result = default!;
        Exception? failure = null;
        queue.Add(() =>
        {
            try
            {
                result = action();
            }
            catch (Exception ex)
            {
                failure = ex;
            }
            finally
            {
                done.Set();
            }
        });
        done.Wait();
        if (failure is not null)
        {
            System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(failure).Throw();
        }
        return result;
    }

    public bool TryInitialize(VideoCodec codec, uint initialWidth, uint initialHeight, out string message)
    {
        if (_disposed)
        {
            message = "Decoder disposed";
            return false;
        }
        if (!IsSupportedPlatform)
        {
            message = DecoderStatus = "Media Foundation requires Windows";
            return false;
        }
        var res = RunOnComThread(() =>
        {
            var ok = TryInitializeOnComThread(codec, initialWidth, initialHeight, clearSpsPps: codec != _activeCodec, out var msg);
            return (ok, msg);
        });
        message = res.msg;
        return res.ok;
    }

    private bool TryInitializeOnComThread(VideoCodec codec, uint initialWidth, uint initialHeight, bool clearSpsPps, out string message)
    {
        if (codec == VideoCodec.Jpeg)
        {
            message = DecoderStatus = "JPEG packets do not use Media Foundation H.264/HEVC decoder";
            return false;
        }

        if (!EnsureRuntimeStarted(out message))
        {
            DecoderStatus = message;
            return false;
        }

        ReleaseDecoderTransform(clearSpsPps: clearSpsPps);
        _activeCodec = codec;
        _codedWidth = initialWidth > 0 ? initialWidth : 1280;
        _codedHeight = initialHeight > 0 ? initialHeight : 720;
        _displayWidth = _codedWidth;
        _displayHeight = _codedHeight;
        _cropX = 0;
        _cropY = 0;
        _defaultStride = 0;

        try
        {
            _transform = TryCreateDecoderMft(codec, out var createErr);
            if (_transform == IntPtr.Zero)
            {
                message = DecoderStatus = createErr;
                return false;
            }
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            message = DecoderStatus = $"Media Foundation unavailable ({ex.GetType().Name})";
            return false;
        }

        var streamHr = ResolveStreamIds(_transform, out _inputStreamId, out _outputStreamId);
        if (streamHr < 0)
        {
            ReleaseDecoderTransform(clearSpsPps: false);
            message = DecoderStatus = $"GetStreamIDs failed (0x{streamHr:X8})";
            return false;
        }

        var hr = ConfigureInputType(codec, _codedWidth, _codedHeight);
        if (hr < 0)
        {
            ReleaseDecoderTransform(clearSpsPps: false);
            message = DecoderStatus = $"SetInputType({codec}) failed (0x{hr:X8})";
            return false;
        }

        hr = NegotiateOutputType(out var outErr);
        if (hr < 0)
        {
            ReleaseDecoderTransform(clearSpsPps: false);
            message = DecoderStatus = outErr;
            return false;
        }

        ProcessMessage(_transform, MFT_MESSAGE_COMMAND_FLUSH, 0);
        ProcessMessage(_transform, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
        ProcessMessage(_transform, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);

        _streamInitialized = true;
        _needsReset = false;
        message = DecoderStatus = $"{codec} MFT ready ({OutputWidth}x{OutputHeight}, {FourCcLabel(_outputSubtype)})";
        return true;
    }

    public void NotifyResolutionOrCodecChange(VideoCodec codec, uint width, uint height)
    {
        lock (_gate)
        {
            if (codec != _activeCodec || (width > 0 && width != _codedWidth) || (height > 0 && height != _codedHeight))
            {
                _needsReset = true;
                _activeCodec = codec;
                if (width > 0) _codedWidth = width;
                if (height > 0) _codedHeight = height;
            }
        }
    }

    public void Reset()
    {
        if (_disposed || !IsSupportedPlatform || _comThread is null) return;
        _ = RunOnComThread(() =>
        {
            if (_transform != IntPtr.Zero)
            {
                ProcessMessage(_transform, MFT_MESSAGE_COMMAND_FLUSH, 0);
                ProcessMessage(_transform, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
                ProcessMessage(_transform, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
            }
            _needsReset = false;
            return 0;
        });
    }

    /// <summary>
    /// Feeds an encoded Annex-B packet into the Media Foundation MFT and returns any decoded BGRA32 frames.
    /// Handles SPS/PPS config caching, dynamic `MF_E_TRANSFORM_STREAM_CHANGE` renegotiation,
    /// codec switches, and resolution changes safely.
    /// </summary>
    public IReadOnlyList<DecodedVideoFrame> DecodePacket(
        ReadOnlySpan<byte> annexBData,
        VideoCodec codec,
        uint hintedWidth,
        uint hintedHeight,
        ColorMatrix colorMatrix,
        ColorRange colorRange,
        ulong ptsUs,
        bool isConfig,
        bool drainAfterInput = false)
    {
        if (_disposed || annexBData.IsEmpty || !IsSupportedPlatform)
        {
            return [];
        }

        var packetCopy = annexBData.ToArray();
        return RunOnComThread(() =>
        {
            var data = packetCopy.AsSpan();
            var codecChanged = codec != _activeCodec;
            byte[]? incomingConfig = isConfig ? packetCopy : null;

            var resChanged = hintedWidth > 0 && hintedHeight > 0 &&
                             _codedWidth > 0 && _codedHeight > 0 &&
                             (hintedWidth != _codedWidth || hintedHeight != _codedHeight);
            if (!_streamInitialized || _needsReset || codecChanged || (resChanged && isConfig))
            {
                // Clear old codec config before init, then cache incoming config packet AFTER ReleaseDecoderTransform.
                if (!TryInitializeOnComThread(codec, hintedWidth > 0 ? hintedWidth : _codedWidth, hintedHeight > 0 ? hintedHeight : _codedHeight, clearSpsPps: codecChanged, out _))
                {
                    return [];
                }
            }

            if (incomingConfig is not null)
            {
                _cachedSpsPps = incomingConfig;
            }

            byte[]? combined = null;
            ReadOnlySpan<byte> payload = data;
            if (!isConfig && _cachedSpsPps is not null && !StartsWithSps(data, codec))
            {
                combined = new byte[_cachedSpsPps.Length + data.Length];
                _cachedSpsPps.CopyTo(combined, 0);
                data.CopyTo(combined.AsSpan(_cachedSpsPps.Length));
                payload = combined;
                _cachedSpsPps = null;
            }
            else if (isConfig && !ContainsSlice(data, codec))
            {
                return [];
            }
            else if (!isConfig)
            {
                _cachedSpsPps = null;
            }

            var frames = new List<DecodedVideoFrame>();
            var accessUnits = SplitAccessUnits(payload, codec);
            if (accessUnits.Count == 0)
            {
                accessUnits.Add((0, payload.Length));
            }

            for (var i = 0; i < accessUnits.Count; i++)
            {
                var (offset, length) = accessUnits[i];
                if (length <= 0) continue;
                var auSlice = payload.Slice(offset, length);
                var sample = CreateInputSample(auSlice, ptsUs);
                if (sample == IntPtr.Zero)
                {
                    continue;
                }

                try
                {
                    var inputHr = ProcessInput(_transform, _inputStreamId, sample, 0);
                    if (inputHr == MF_E_NOTACCEPTING)
                    {
                        DrainAvailableOutputs(frames, codec, colorMatrix, colorRange, ptsUs);
                        inputHr = ProcessInput(_transform, _inputStreamId, sample, 0);
                    }

                    if (inputHr < 0 && inputHr != MF_E_NOTACCEPTING)
                    {
                        DecoderStatus = $"ProcessInput failed (0x{inputHr:X8})";
                        return frames;
                    }
                }
                finally
                {
                    ReleaseCom(ref sample);
                }

                if (!drainAfterInput || i == accessUnits.Count - 1)
                {
                    DrainAvailableOutputs(frames, codec, colorMatrix, colorRange, ptsUs);
                }
            }

            if (drainAfterInput)
            {
                ProcessMessage(_transform, MFT_MESSAGE_NOTIFY_END_OF_STREAM, _inputStreamId);
                ProcessMessage(_transform, MFT_MESSAGE_COMMAND_DRAIN, 0);
                DrainAvailableOutputs(frames, codec, colorMatrix, colorRange, ptsUs);
            }

            return frames;
        });
    }

    public IReadOnlyList<DecodedVideoFrame> Drain(ColorMatrix colorMatrix = ColorMatrix.Bt709, ColorRange colorRange = ColorRange.Limited)
    {
        if (_disposed || !IsSupportedPlatform || _comThread is null)
        {
            return [];
        }
        return RunOnComThread(() =>
        {
            var frames = new List<DecodedVideoFrame>();
            if (_transform == IntPtr.Zero || !_streamInitialized)
            {
                return frames;
            }

            ProcessMessage(_transform, MFT_MESSAGE_NOTIFY_END_OF_STREAM, _inputStreamId);
            ProcessMessage(_transform, MFT_MESSAGE_COMMAND_DRAIN, 0);
            DrainAvailableOutputs(frames, _activeCodec, colorMatrix, colorRange, 0);
            return frames;
        });
    }

    private void DrainAvailableOutputs(
        List<DecodedVideoFrame> frames,
        VideoCodec codec,
        ColorMatrix colorMatrix,
        ColorRange colorRange,
        ulong fallbackPtsUs)
    {
        for (var attempt = 0; attempt < 32; attempt++)
        {
            IntPtr allocatedSample = IntPtr.Zero;
            if (!_mftProvidesOutputSamples)
            {
                var bufSize = Math.Max(_outputBufferSize, Math.Max(1u, _codedWidth * _codedHeight * 2u));
                allocatedSample = CreateOutputSample(bufSize);
                if (allocatedSample == IntPtr.Zero)
                {
                    return;
                }
            }

            var output = new MFT_OUTPUT_DATA_BUFFER
            {
                DwStreamID = _outputStreamId,
                PSample = allocatedSample,
                DwStatus = 0,
                PEvents = IntPtr.Zero,
            };

            var hr = ProcessOutput(_transform, 0, 1, &output, out _);
            var mftSample = output.PSample;
            var events = output.PEvents;
            try
            {
                if (hr == MF_E_TRANSFORM_STREAM_CHANGE)
                {
                    if (NegotiateOutputType(out var err) < 0)
                    {
                        DecoderStatus = err;
                        return;
                    }
                    continue;
                }

                if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
                {
                    return;
                }

                if (hr < 0)
                {
                    DecoderStatus = $"ProcessOutput failed (0x{hr:X8})";
                    return;
                }

                var sampleToRead = mftSample != IntPtr.Zero ? mftSample : allocatedSample;
                if (sampleToRead != IntPtr.Zero &&
                    TryExtractBgraFrame(sampleToRead, codec, colorMatrix, colorRange, fallbackPtsUs, out var frame))
                {
                    frames.Add(frame!);
                    DecoderStatus = $"{codec} decoded {frame!.Width}x{frame.Height} ({FourCcLabel(_outputSubtype)})";
                }
            }
            finally
            {
                if (events != IntPtr.Zero)
                {
                    ReleaseCom(ref events);
                }
                // Release each distinct COM sample pointer exactly once across every branch.
                if (mftSample != IntPtr.Zero && mftSample != allocatedSample)
                {
                    ReleaseCom(ref mftSample);
                }
                if (allocatedSample != IntPtr.Zero)
                {
                    ReleaseCom(ref allocatedSample);
                }
            }
        }
    }

    private bool EnsureRuntimeStarted(out string message)
    {
        if (!_mfStarted)
        {
            int mfHr;
            try
            {
                mfHr = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
            }
            catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
            {
                message = $"Media Foundation unavailable ({ex.GetType().Name})";
                return false;
            }
            if (mfHr < 0)
            {
                message = $"MFStartup failed (0x{mfHr:X8})";
                return false;
            }
            _mfStarted = true;
        }

        message = string.Empty;
        return true;
    }

    private static IntPtr TryCreateDecoderMft(VideoCodec codec, out string error)
    {
        var subtype = codec == VideoCodec.Hevc ? MFVideoFormat_HEVC : MFVideoFormat_H264;
        var inputInfo = new MFT_REGISTER_TYPE_INFO
        {
            MajorType = MFMediaType_Video,
            SubType = subtype,
        };

        var flags = MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_ASYNCMFT | MFT_ENUM_FLAG_LOCALMFT | MFT_ENUM_FLAG_SORTANDFILTER;
        var hr = MFTEnumEx(
            MFT_CATEGORY_VIDEO_DECODER,
            flags,
            (IntPtr)(&inputInfo),
            IntPtr.Zero,
            out var activatesPtr,
            out var count);

        if (hr >= 0 && activatesPtr != IntPtr.Zero && count > 0)
        {
            try
            {
                var list = (IntPtr*)activatesPtr;
                for (uint i = 0; i < count; i++)
                {
                    var act = list[i];
                    if (act == IntPtr.Zero) continue;
                    var actHr = ActivateObject(act, IID_IMFTransform, out var mft);
                    if (actHr >= 0 && mft != IntPtr.Zero)
                    {
                        error = string.Empty;
                        return mft;
                    }
                }
            }
            finally
            {
                var list = (IntPtr*)activatesPtr;
                for (uint i = 0; i < count; i++)
                {
                    if (list[i] != IntPtr.Zero)
                    {
                        ReleaseCom(ref list[i]);
                    }
                }
                CoTaskMemFree(activatesPtr);
            }
        }
        else if (activatesPtr != IntPtr.Zero)
        {
            CoTaskMemFree(activatesPtr);
        }

        if (codec == VideoCodec.H264)
        {
            var directHr = CoCreateInstance(CLSID_CMSH264DecoderMFT, IntPtr.Zero, CLSCTX_INPROC_SERVER, IID_IMFTransform, out var mft);
            if (directHr >= 0 && mft != IntPtr.Zero)
            {
                error = string.Empty;
                return mft;
            }
            error = $"H.264 MFT unavailable (MFTEnumEx=0x{hr:X8}, count={count}, CoCreate=0x{directHr:X8})";
            return IntPtr.Zero;
        }

        error = $"HEVC MFT unavailable (install Microsoft HEVC Video Extension; MFTEnumEx=0x{hr:X8}, count={count})";
        return IntPtr.Zero;
    }

    private int ConfigureInputType(VideoCodec codec, uint width, uint height)
    {
        var hr = MFCreateMediaType(out var mediaType);
        if (hr < 0 || mediaType == IntPtr.Zero)
        {
            return hr;
        }

        try
        {
            var major = MFMediaType_Video;
            var sub = codec == VideoCodec.Hevc ? MFVideoFormat_HEVC : MFVideoFormat_H264;
            hr = SetGuid(mediaType, MF_MT_MAJOR_TYPE, major);
            if (hr < 0) return hr;
            hr = SetGuid(mediaType, MF_MT_SUBTYPE, sub);
            if (hr < 0) return hr;
            if (width > 0 && height > 0)
            {
                hr = SetUInt64(mediaType, MF_MT_FRAME_SIZE, ((ulong)width << 32) | height);
                if (hr < 0) return hr;
            }
            return SetInputType(_transform, _inputStreamId, mediaType, 0);
        }
        finally
        {
            ReleaseCom(ref mediaType);
        }
    }

    private int NegotiateOutputType(out string error)
    {
        Guid[] preferred =
        [
            MFVideoFormat_NV12,
            MFVideoFormat_IYUV,
            MFVideoFormat_YV12,
            MFVideoFormat_RGB32,
            MFVideoFormat_ARGB32,
        ];

        for (var p = 0; p < preferred.Length; p++)
        {
            for (uint i = 0; i < 64; i++)
            {
                var getHr = GetOutputAvailableType(_transform, _outputStreamId, i, out var availType);
                if (getHr == MF_E_NO_MORE_TYPES || getHr < 0 || availType == IntPtr.Zero)
                {
                    break;
                }

                try
                {
                    if (GetGuid(availType, MF_MT_SUBTYPE, out var sub) >= 0 && sub == preferred[p])
                    {
                        var setHr = SetOutputType(_transform, _outputStreamId, availType, 0);
                        if (setHr >= 0)
                        {
                            _outputSubtype = sub;
                            ReadOutputGeometry(availType);
                            QueryOutputBufferRequirements();
                            error = string.Empty;
                            return S_OK;
                        }
                    }
                }
                finally
                {
                    ReleaseCom(ref availType);
                }
            }
        }

        error = "No supported uncompressed output type (NV12/IYUV/YV12/RGB32) exposed by MFT";
        return unchecked((int)0xC00D36B2);
    }

    private void ReadOutputGeometry(IntPtr outputType)
    {
        if (GetUInt64(outputType, MF_MT_FRAME_SIZE, out var packed) >= 0)
        {
            var w = (uint)(packed >> 32);
            var h = (uint)(packed & 0xFFFFFFFFu);
            if (w > 0 && h > 0)
            {
                _codedWidth = w;
                _codedHeight = h;
                _displayWidth = w;
                _displayHeight = h;
            }
        }

        _cropX = 0;
        _cropY = 0;
        var area = new MFVideoArea();
        if (GetBlob(outputType, MF_MT_MINIMUM_DISPLAY_APERTURE, (byte*)&area, (uint)sizeof(MFVideoArea), out var blobLen) >= 0 &&
            blobLen >= (uint)sizeof(MFVideoArea))
        {
            // MFOffset encodes integer part in upper 16 bits (signed fixed 16.16)
            var offX = area.OffsetX >> 16;
            var offY = area.OffsetY >> 16;
            if (area.Width > 0 && area.Height > 0 &&
                offX >= 0 && offY >= 0 &&
                offX + area.Width <= _codedWidth &&
                offY + area.Height <= _codedHeight)
            {
                _cropX = offX;
                _cropY = offY;
                _displayWidth = (uint)area.Width;
                _displayHeight = (uint)area.Height;
            }
        }

        _defaultStride = 0;
        if (GetUInt32(outputType, MF_MT_DEFAULT_STRIDE, out var rawStride) >= 0)
        {
            _defaultStride = unchecked((int)rawStride);
        }
    }

    private void QueryOutputBufferRequirements()
    {
        var hr = GetOutputStreamInfo(_transform, _outputStreamId, out var info);
        if (hr >= 0)
        {
            _mftProvidesOutputSamples = (info.DwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
            _outputBufferSize = info.CbSize;
        }
        else
        {
            _mftProvidesOutputSamples = false;
            _outputBufferSize = Math.Max(1u, _codedWidth * _codedHeight * 2u);
        }
    }

    private bool TryExtractBgraFrame(
        IntPtr sample,
        VideoCodec codec,
        ColorMatrix colorMatrix,
        ColorRange colorRange,
        ulong fallbackPtsUs,
        out DecodedVideoFrame? frame)
    {
        frame = null;
        var ptsUs = fallbackPtsUs;
        if (GetSampleTime(sample, out var hns) >= 0 && hns >= 0)
        {
            ptsUs = (ulong)(hns / 10);
        }

        var hr = ConvertToContiguousBuffer(sample, out var buffer);
        if (hr < 0 || buffer == IntPtr.Zero)
        {
            return false;
        }

        try
        {
            hr = LockBuffer(buffer, out var ptr, out _, out var currentLen);
            if (hr < 0 || ptr == null || currentLen == 0)
            {
                return false;
            }

            try
            {
                var w = (int)OutputWidth;
                var h = (int)OutputHeight;
                var codedW = (int)_codedWidth;
                var codedH = (int)_codedHeight;
                if (w <= 0 || h <= 0 || codedW <= 0 || codedH <= 0)
                {
                    return false;
                }

                var bgra = new byte[w * h * 4];
                var src = new ReadOnlySpan<byte>(ptr, (int)currentLen);

                if (_outputSubtype == MFVideoFormat_NV12)
                {
                    var stride = _defaultStride != 0 ? Math.Abs(_defaultStride) : codedW;
                    ConvertNv12ToBgra(src, codedW, codedH, stride, _cropX, _cropY, w, h, colorMatrix, colorRange, bgra);
                }
                else if (_outputSubtype == MFVideoFormat_IYUV || _outputSubtype == MFVideoFormat_YV12)
                {
                    var stride = _defaultStride != 0 ? Math.Abs(_defaultStride) : codedW;
                    var swapUv = _outputSubtype == MFVideoFormat_YV12;
                    ConvertI420ToBgra(src, codedW, codedH, stride, _cropX, _cropY, w, h, swapUv, colorMatrix, colorRange, bgra);
                }
                else if (_outputSubtype == MFVideoFormat_RGB32 || _outputSubtype == MFVideoFormat_ARGB32)
                {
                    var rawStride = _defaultStride != 0 ? _defaultStride : codedW * 4;
                    var absStride = Math.Abs(rawStride);
                    var bottomUp = rawStride < 0;
                    for (var y = 0; y < h; y++)
                    {
                        var srcRow = bottomUp ? (codedH - 1 - (_cropY + y)) : (_cropY + y);
                        var srcOff = srcRow * absStride + _cropX * 4;
                        if (srcOff < 0 || srcOff + w * 4 > src.Length) break;
                        src.Slice(srcOff, w * 4).CopyTo(bgra.AsSpan(y * w * 4, w * 4));
                        for (var x = 0; x < w; x++)
                        {
                            bgra[y * w * 4 + x * 4 + 3] = 255;
                        }
                    }
                }
                else
                {
                    return false;
                }

                frame = new DecodedVideoFrame((uint)w, (uint)h, w * 4, bgra, codec, colorMatrix, colorRange, ptsUs);
                return true;
            }
            finally
            {
                UnlockBuffer(buffer);
            }
        }
        finally
        {
            ReleaseCom(ref buffer);
        }
    }

    public static void ConvertNv12ToBgra(
        ReadOnlySpan<byte> nv12,
        int codedW,
        int codedH,
        int stride,
        int cropX,
        int cropY,
        int width,
        int height,
        ColorMatrix matrix,
        ColorRange range,
        Span<byte> dstBgra)
    {
        var yPlaneSize = stride * codedH;
        GetYuvCoefficients(matrix, range, out var yOff, out var yScale, out var rv, out var gu, out var gv, out var bu);

        for (var y = 0; y < height; y++)
        {
            var sy = cropY + y;
            var yRow = sy * stride;
            var uvRow = yPlaneSize + (sy >> 1) * stride;
            var dstRow = y * width * 4;

            for (var x = 0; x < width; x++)
            {
                var sx = cropX + x;
                var yIdx = yRow + sx;
                var uvIdx = uvRow + (sx & ~1);
                if (yIdx >= nv12.Length || uvIdx + 1 >= nv12.Length) continue;

                var yy = (nv12[yIdx] - yOff) * yScale;
                var u = nv12[uvIdx] - 128.0;
                var v = nv12[uvIdx + 1] - 128.0;

                var dstIdx = dstRow + x * 4;
                dstBgra[dstIdx + 0] = ClampByte(yy + bu * u);
                dstBgra[dstIdx + 1] = ClampByte(yy - gu * u - gv * v);
                dstBgra[dstIdx + 2] = ClampByte(yy + rv * v);
                dstBgra[dstIdx + 3] = 255;
            }
        }
    }

    private static void ConvertI420ToBgra(
        ReadOnlySpan<byte> src,
        int codedW,
        int codedH,
        int yStride,
        int cropX,
        int cropY,
        int width,
        int height,
        bool swapUv,
        ColorMatrix matrix,
        ColorRange range,
        Span<byte> dstBgra)
    {
        var uvStride = Math.Max(1, yStride / 2);
        var uvHeight = Math.Max(1, codedH / 2);
        var ySize = yStride * codedH;
        var uvSize = uvStride * uvHeight;
        var uBase = swapUv ? ySize + uvSize : ySize;
        var vBase = swapUv ? ySize : ySize + uvSize;
        GetYuvCoefficients(matrix, range, out var yOff, out var yScale, out var rv, out var gu, out var gv, out var bu);

        for (var y = 0; y < height; y++)
        {
            var sy = cropY + y;
            var yRow = sy * yStride;
            var uvRow = (sy >> 1) * uvStride;
            var dstRow = y * width * 4;

            for (var x = 0; x < width; x++)
            {
                var sx = cropX + x;
                var yIdx = yRow + sx;
                var uIdx = uBase + uvRow + (sx >> 1);
                var vIdx = vBase + uvRow + (sx >> 1);
                if (yIdx >= src.Length || uIdx >= src.Length || vIdx >= src.Length) continue;

                var yy = (src[yIdx] - yOff) * yScale;
                var u = src[uIdx] - 128.0;
                var v = src[vIdx] - 128.0;

                var dstIdx = dstRow + x * 4;
                dstBgra[dstIdx + 0] = ClampByte(yy + bu * u);
                dstBgra[dstIdx + 1] = ClampByte(yy - gu * u - gv * v);
                dstBgra[dstIdx + 2] = ClampByte(yy + rv * v);
                dstBgra[dstIdx + 3] = 255;
            }
        }
    }

    private static void GetYuvCoefficients(
        ColorMatrix matrix,
        ColorRange range,
        out double yOff,
        out double yScale,
        out double rv,
        out double gu,
        out double gv,
        out double bu)
    {
        if (range == ColorRange.Full)
        {
            yOff = 0.0;
            yScale = 1.0;
            (rv, gu, gv, bu) = matrix switch
            {
                ColorMatrix.Bt601 => (1.402, 0.344136, 0.714136, 1.772),
                ColorMatrix.Bt2020 => (1.4746, 0.164553, 0.571353, 1.8814),
                _ => (1.5748, 0.187324, 0.468124, 1.8556), // BT.709
            };
        }
        else
        {
            yOff = 16.0;
            yScale = 255.0 / 219.0;
            var uvScale = 255.0 / 224.0;
            (rv, gu, gv, bu) = matrix switch
            {
                ColorMatrix.Bt601 => (1.402 * uvScale, 0.344136 * uvScale, 0.714136 * uvScale, 1.772 * uvScale),
                ColorMatrix.Bt2020 => (1.4746 * uvScale, 0.164553 * uvScale, 0.571353 * uvScale, 1.8814 * uvScale),
                _ => (1.5748 * uvScale, 0.187324 * uvScale, 0.468124 * uvScale, 1.8556 * uvScale), // BT.709
            };
        }
    }

    private static byte ClampByte(double v) => v <= 0 ? (byte)0 : v >= 255 ? (byte)255 : (byte)(v + 0.5);

    private static IntPtr CreateInputSample(ReadOnlySpan<byte> data, ulong ptsUs)
    {
        var hr = MFCreateSample(out var sample);
        if (hr < 0 || sample == IntPtr.Zero) return IntPtr.Zero;
        hr = MFCreateMemoryBuffer((uint)data.Length, out var buffer);
        if (hr < 0 || buffer == IntPtr.Zero)
        {
            ReleaseCom(ref sample);
            return IntPtr.Zero;
        }

        try
        {
            hr = LockBuffer(buffer, out var ptr, out var maxLen, out _);
            if (hr < 0 || ptr == null || maxLen < (uint)data.Length)
            {
                ReleaseCom(ref sample);
                return IntPtr.Zero;
            }
            try
            {
                data.CopyTo(new Span<byte>(ptr, data.Length));
            }
            finally
            {
                UnlockBuffer(buffer);
            }

            SetCurrentLength(buffer, (uint)data.Length);
            AddBuffer(sample, buffer);
            SetSampleTime(sample, (long)(ptsUs * 10));
            return sample;
        }
        finally
        {
            ReleaseCom(ref buffer);
        }
    }

    private static IntPtr CreateOutputSample(uint size)
    {
        var hr = MFCreateSample(out var sample);
        if (hr < 0 || sample == IntPtr.Zero) return IntPtr.Zero;
        hr = MFCreateMemoryBuffer(size, out var buffer);
        if (hr < 0 || buffer == IntPtr.Zero)
        {
            ReleaseCom(ref sample);
            return IntPtr.Zero;
        }
        try
        {
            AddBuffer(sample, buffer);
            return sample;
        }
        finally
        {
            ReleaseCom(ref buffer);
        }
    }

    /// <summary>
    /// Splits concatenated Annex-B streams on Access Unit Delimiter (AUD) boundaries
    /// (H.264 NAL type 9, HEVC NAL type 35) so each `IMFSample` carries one access unit.
    /// </summary>
    private static List<(int Offset, int Length)> SplitAccessUnits(ReadOnlySpan<byte> data, VideoCodec codec)
    {
        var units = new List<(int Offset, int Length)>();
        var currentStart = -1;
        var seenSliceInUnit = false;

        for (var i = 0; i + 4 < data.Length; i++)
        {
            var is4 = data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1;
            var is3 = !is4 && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1;
            if (!is4 && !is3) continue;

            var nalOff = is4 ? i + 4 : i + 3;
            if (nalOff >= data.Length) break;

            var isAud = codec == VideoCodec.H264
                ? (data[nalOff] & 0x1F) == 9
                : ((data[nalOff] >> 1) & 0x3F) == 35;
            var isSlice = codec == VideoCodec.H264
                ? (data[nalOff] & 0x1F) is >= 1 and <= 5
                : ((data[nalOff] >> 1) & 0x3F) is >= 0 and <= 21;

            if (currentStart < 0)
            {
                currentStart = i;
            }
            else if (isAud && seenSliceInUnit)
            {
                units.Add((currentStart, i - currentStart));
                currentStart = i;
                seenSliceInUnit = false;
            }

            if (isSlice)
            {
                seenSliceInUnit = true;
            }
            i = nalOff;
        }

        if (currentStart >= 0 && currentStart < data.Length)
        {
            units.Add((currentStart, data.Length - currentStart));
        }

        return units;
    }

    private static bool StartsWithSps(ReadOnlySpan<byte> data, VideoCodec codec)
    {
        for (var i = 0; i + 4 < data.Length; i++)
        {
            if (data[i] == 0 && data[i + 1] == 0 &&
                ((data[i + 2] == 1) || (data[i + 2] == 0 && data[i + 3] == 1)))
            {
                var off = data[i + 2] == 1 ? i + 3 : i + 4;
                if (off >= data.Length) return false;
                if (codec == VideoCodec.H264)
                {
                    var nal = data[off] & 0x1F;
                    if (nal == 7) return true;
                }
                else
                {
                    var nal = (data[off] >> 1) & 0x3F;
                    if (nal is 32 or 33) return true;
                }
                i = off;
            }
        }
        return false;
    }

    private static bool ContainsSlice(ReadOnlySpan<byte> data, VideoCodec codec)
    {
        for (var i = 0; i + 4 < data.Length; i++)
        {
            if (data[i] == 0 && data[i + 1] == 0 &&
                ((data[i + 2] == 1) || (data[i + 2] == 0 && data[i + 3] == 1)))
            {
                var off = data[i + 2] == 1 ? i + 3 : i + 4;
                if (off >= data.Length) return false;
                if (codec == VideoCodec.H264)
                {
                    var nal = data[off] & 0x1F;
                    if (nal is >= 1 and <= 5) return true;
                }
                else
                {
                    var nal = (data[off] >> 1) & 0x3F;
                    if (nal is >= 0 and <= 21) return true;
                }
                i = off;
            }
        }
        return false;
    }

    private static string FourCcLabel(Guid g)
    {
        if (g == MFVideoFormat_NV12) return "NV12";
        if (g == MFVideoFormat_IYUV) return "IYUV";
        if (g == MFVideoFormat_YV12) return "YV12";
        if (g == MFVideoFormat_RGB32) return "RGB32";
        if (g == MFVideoFormat_ARGB32) return "ARGB32";
        return g.ToString("N")[..8];
    }

    private void ReleaseDecoderTransform(bool clearSpsPps)
    {
        if (_transform != IntPtr.Zero)
        {
            ProcessMessage(_transform, MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
            ReleaseCom(ref _transform);
        }
        _streamInitialized = false;
        if (clearSpsPps)
        {
            _cachedSpsPps = null;
        }
    }

    public void Dispose()
    {
        System.Collections.Concurrent.BlockingCollection<Action>? queue;
        Thread? thread;
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            queue = _comQueue;
            thread = _comThread;
            _comQueue = null;
            _comThread = null;
        }

        if (queue is not null)
        {
            queue.CompleteAdding();
            var joined = true;
            if (thread is not null && thread != Thread.CurrentThread)
            {
                joined = thread.Join(TimeSpan.FromSeconds(3));
            }
            if (joined)
            {
                queue.Dispose();
            }
        }
    }

    // ---- COM Vtable Helpers (64-bit Windows ABI) ----
    private static IntPtr Slot(IntPtr obj, int index) => (*(IntPtr**)obj)[index];

    private static void ReleaseCom(ref IntPtr obj)
    {
        if (obj == IntPtr.Zero) return;
        var ptr = obj;
        obj = IntPtr.Zero;
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint>)Slot(ptr, 2);
        fn(ptr);
    }

    // IMFActivate (inherits IMFAttributes: 33 slots 0..32)
    private static int ActivateObject(IntPtr act, in Guid riid, out IntPtr ppv)
    {
        fixed (Guid* pRiid = &riid)
        fixed (IntPtr* pOut = &ppv)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, IntPtr*, int>)Slot(act, 33);
            return fn(act, pRiid, pOut);
        }
    }

    // IMFAttributes
    private static int GetUInt32(IntPtr attrs, in Guid key, out uint val)
    {
        fixed (Guid* pKey = &key)
        fixed (uint* pVal = &val)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, uint*, int>)Slot(attrs, 7);
            return fn(attrs, pKey, pVal);
        }
    }

    private static int GetUInt64(IntPtr attrs, in Guid key, out ulong val)
    {
        fixed (Guid* pKey = &key)
        fixed (ulong* pVal = &val)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, ulong*, int>)Slot(attrs, 8);
            return fn(attrs, pKey, pVal);
        }
    }

    private static int GetGuid(IntPtr attrs, in Guid key, out Guid val)
    {
        fixed (Guid* pKey = &key)
        fixed (Guid* pVal = &val)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, Guid*, int>)Slot(attrs, 10);
            return fn(attrs, pKey, pVal);
        }
    }

    private static int GetBlob(IntPtr attrs, in Guid key, byte* buf, uint bufSize, out uint blobSize)
    {
        fixed (Guid* pKey = &key)
        fixed (uint* pSize = &blobSize)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, byte*, uint, uint*, int>)Slot(attrs, 15);
            return fn(attrs, pKey, buf, bufSize, pSize);
        }
    }

    private static int SetUInt64(IntPtr attrs, in Guid key, ulong val)
    {
        fixed (Guid* pKey = &key)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, ulong, int>)Slot(attrs, 22);
            return fn(attrs, pKey, val);
        }
    }

    private static int SetGuid(IntPtr attrs, in Guid key, in Guid val)
    {
        fixed (Guid* pKey = &key)
        fixed (Guid* pVal = &val)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, Guid*, Guid*, int>)Slot(attrs, 24);
            return fn(attrs, pKey, pVal);
        }
    }

    // IMFTransform (mftransform.h)
    private static int ResolveStreamIds(IntPtr mft, out uint inId, out uint outId)
    {
        uint idIn = 0;
        uint idOut = 0;
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, uint*, uint, uint*, int>)Slot(mft, 5);
        var hr = fn(mft, 1, &idIn, 1, &idOut);
        if (hr == unchecked((int)0x80004001)) // E_NOTIMPL -> fixed IDs 0, 0
        {
            inId = 0;
            outId = 0;
            return S_OK;
        }
        inId = idIn;
        outId = idOut;
        return hr;
    }

    private static int GetOutputStreamInfo(IntPtr mft, uint streamId, out MFT_OUTPUT_STREAM_INFO info)
    {
        fixed (MFT_OUTPUT_STREAM_INFO* pInfo = &info)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, MFT_OUTPUT_STREAM_INFO*, int>)Slot(mft, 7);
            return fn(mft, streamId, pInfo);
        }
    }

    private static int GetOutputAvailableType(IntPtr mft, uint streamId, uint typeIndex, out IntPtr ppType)
    {
        fixed (IntPtr* pType = &ppType)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, uint, IntPtr*, int>)Slot(mft, 14);
            return fn(mft, streamId, typeIndex, pType);
        }
    }

    private static int SetInputType(IntPtr mft, uint streamId, IntPtr mediaType, uint flags)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, IntPtr, uint, int>)Slot(mft, 15);
        return fn(mft, streamId, mediaType, flags);
    }

    private static int SetOutputType(IntPtr mft, uint streamId, IntPtr mediaType, uint flags)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, IntPtr, uint, int>)Slot(mft, 16);
        return fn(mft, streamId, mediaType, flags);
    }

    private static int ProcessMessage(IntPtr mft, uint msg, nuint param)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, nuint, int>)Slot(mft, 23);
        return fn(mft, msg, param);
    }

    private static int ProcessInput(IntPtr mft, uint streamId, IntPtr sample, uint flags)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, IntPtr, uint, int>)Slot(mft, 24);
        return fn(mft, streamId, sample, flags);
    }

    private static int ProcessOutput(IntPtr mft, uint flags, uint count, MFT_OUTPUT_DATA_BUFFER* buffers, out uint status)
    {
        fixed (uint* pStatus = &status)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, uint, MFT_OUTPUT_DATA_BUFFER*, uint*, int>)Slot(mft, 25);
            return fn(mft, flags, count, buffers, pStatus);
        }
    }

    // IMFSample (inherits IMFAttributes: 33 slots 0..32)
    private static int GetSampleTime(IntPtr sample, out long hns)
    {
        fixed (long* pHns = &hns)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, long*, int>)Slot(sample, 35);
            return fn(sample, pHns);
        }
    }

    private static int SetSampleTime(IntPtr sample, long hns)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, long, int>)Slot(sample, 36);
        return fn(sample, hns);
    }

    private static int ConvertToContiguousBuffer(IntPtr sample, out IntPtr ppBuffer)
    {
        fixed (IntPtr* pBuf = &ppBuffer)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, IntPtr*, int>)Slot(sample, 41);
            return fn(sample, pBuf);
        }
    }

    private static int AddBuffer(IntPtr sample, IntPtr buffer)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, IntPtr, int>)Slot(sample, 42);
        return fn(sample, buffer);
    }

    // IMFMediaBuffer
    private static int LockBuffer(IntPtr buffer, out byte* ppbBuffer, out uint pcbMax, out uint pcbCurrent)
    {
        fixed (byte** pPtr = &ppbBuffer)
        fixed (uint* pMax = &pcbMax)
        fixed (uint* pCur = &pcbCurrent)
        {
            var fn = (delegate* unmanaged[Stdcall]<IntPtr, byte**, uint*, uint*, int>)Slot(buffer, 3);
            return fn(buffer, pPtr, pMax, pCur);
        }
    }

    private static int UnlockBuffer(IntPtr buffer)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, int>)Slot(buffer, 4);
        return fn(buffer);
    }

    private static int SetCurrentLength(IntPtr buffer, uint len)
    {
        var fn = (delegate* unmanaged[Stdcall]<IntPtr, uint, int>)Slot(buffer, 6);
        return fn(buffer, len);
    }
}
