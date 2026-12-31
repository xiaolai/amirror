using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Xunit;

namespace Amirror.Windows.Tests;

internal sealed class WindowsOnlyFactAttribute : FactAttribute
{
    public WindowsOnlyFactAttribute()
    {
        if (!OperatingSystem.IsWindows())
        {
            Skip = "Media Foundation COM MFT tests require a Windows host.";
        }
    }
}

public sealed class MediaFoundationDecoderTests
{
    private static string FixturePath(string fileName) =>
        Path.Combine(AppContext.BaseDirectory, "Fixtures", fileName);

    [Fact]
    public void Nv12ToBgra_ConvertsColorBarsCorrectly()
    {
        // 2x2 NV12 limited-range BT.709 white (Y=235, U=128, V=128) and black (Y=16, U=128, V=128)
        byte[] nv12 =
        [
            235, 16,
            235, 16,
            128, 128,
        ];
        var dst = new byte[2 * 2 * 4];
        MediaFoundationDecoder.ConvertNv12ToBgra(nv12, 2, 2, 2, 0, 0, 2, 2, ColorMatrix.Bt709, ColorRange.Limited, dst);

        // Top-left white
        Assert.InRange(dst[0], 253, 255);
        Assert.InRange(dst[1], 253, 255);
        Assert.InRange(dst[2], 253, 255);
        Assert.Equal(255, dst[3]);

        // Top-right black
        Assert.InRange(dst[4], 0, 2);
        Assert.InRange(dst[5], 0, 2);
        Assert.InRange(dst[6], 0, 2);
        Assert.Equal(255, dst[7]);
    }

    [WindowsOnlyFact]
    public void RealH264Idr_DecodesNonZeroBgraPixels_OnWindowsMediaFoundation()
    {
        var path = FixturePath("test_idr_320x240.h264");
        Assert.True(File.Exists(path), $"Missing H.264 fixture at {path}");
        var annexB = File.ReadAllBytes(path);

        using var decoder = new MediaFoundationDecoder();
        var frames = decoder.DecodePacket(
            annexB,
            VideoCodec.H264,
            320,
            240,
            ColorMatrix.Bt709,
            ColorRange.Limited,
            ptsUs: 33_333,
            isConfig: false,
            drainAfterInput: true);

        Assert.True(frames.Count >= 1, $"Expected >=1 decoded H.264 frame, got 0. Status: {decoder.DecoderStatus}");
        var frame = frames[0];
        Assert.Equal(320u, frame.Width);
        Assert.Equal(240u, frame.Height);
        Assert.Equal(320 * 240 * 4, frame.BgraPixels.Length);

        var nonZeroRgb = 0;
        var distinctLuma = new HashSet<byte>();
        for (var i = 0; i < frame.BgraPixels.Length; i += 4)
        {
            var b = frame.BgraPixels[i + 0];
            var g = frame.BgraPixels[i + 1];
            var r = frame.BgraPixels[i + 2];
            var a = frame.BgraPixels[i + 3];
            Assert.Equal(255, a);
            if (r > 0 || g > 0 || b > 0) nonZeroRgb++;
            distinctLuma.Add((byte)((r + g + b) / 3));
        }

        Assert.True(nonZeroRgb > 50_000, $"Expected rich non-zero RGB pixels, got {nonZeroRgb}");
        Assert.True(distinctLuma.Count > 10, $"Expected varied test pattern luma values, got {distinctLuma.Count}");
    }

    [WindowsOnlyFact]
    public void RealH264_RepeatedDecode_25Iterations_NoDoubleReleaseCrash()
    {
        var path = FixturePath("test_idr_320x240.h264");
        Assert.True(File.Exists(path), $"Missing H.264 fixture at {path}");
        var annexB = File.ReadAllBytes(path);

        using var decoder = new MediaFoundationDecoder();
        var decodedTotal = 0;
        for (var iter = 0; iter < 25; iter++)
        {
            if (iter == 12)
            {
                decoder.Reset();
            }
            var frames = decoder.DecodePacket(
                annexB,
                VideoCodec.H264,
                320,
                240,
                ColorMatrix.Bt709,
                ColorRange.Limited,
                ptsUs: (ulong)(iter * 33_333),
                isConfig: false,
                drainAfterInput: true);
            Assert.True(frames.Count >= 1, $"Iteration {iter} decoded 0 frames: {decoder.DecoderStatus}");
            var f = frames[0];
            Assert.Equal(320u, f.Width);
            Assert.Equal(240u, f.Height);
            Assert.Contains(f.BgraPixels, b => b != 0 && b != 255);
            decodedTotal += frames.Count;
        }

        Assert.True(decodedTotal >= 25, $"Expected >=25 decoded frames across stress loop, got {decodedTotal}");
    }

    [WindowsOnlyFact]
    public void RealH264_640x360_And_ResolutionReset_DecodeCleanly()
    {
        var pathSmall = FixturePath("test_smpte_320x240.h264");
        var pathLarge = FixturePath("test_frame_640x360.h264");
        Assert.True(File.Exists(pathSmall) && File.Exists(pathLarge));

        using var decoder = new MediaFoundationDecoder();
        var smallFrames = decoder.DecodePacket(
            File.ReadAllBytes(pathSmall),
            VideoCodec.H264,
            320,
            240,
            ColorMatrix.Bt601,
            ColorRange.Limited,
            0,
            isConfig: false,
            drainAfterInput: true);
        Assert.True(smallFrames.Count >= 1, $"320x240 SMPTE decode failed: {decoder.DecoderStatus}");
        Assert.Equal(320u, smallFrames[0].Width);
        Assert.Equal(240u, smallFrames[0].Height);

        decoder.NotifyResolutionOrCodecChange(VideoCodec.H264, 640, 360);
        var largeFrames = decoder.DecodePacket(
            File.ReadAllBytes(pathLarge),
            VideoCodec.H264,
            640,
            360,
            ColorMatrix.Bt709,
            ColorRange.Limited,
            33_333,
            isConfig: false,
            drainAfterInput: true);
        Assert.True(largeFrames.Count >= 1, $"640x360 decode after reset failed: {decoder.DecoderStatus}");
        Assert.Equal(640u, largeFrames[0].Width);
        Assert.Equal(360u, largeFrames[0].Height);
        Assert.Contains(largeFrames[0].BgraPixels, b => b != 0 && b != 255);
    }

    [WindowsOnlyFact]
    public void CodecProbe_And_HevcDecode_WorkOnWindows()
    {
        var probe = MediaFoundationDecoder.ProbeCodecs();
        Assert.True(probe.H264Available, $"Inbox H.264 MFT must be available: {probe.Summary}");

        var hevcPath = FixturePath("test_idr_320x240.hevc");
        Assert.True(File.Exists(hevcPath), $"Missing HEVC fixture at {hevcPath}");
        if (!probe.HevcAvailable)
        {
            Assert.Contains("HEVC unavailable", probe.Summary, StringComparison.OrdinalIgnoreCase);
            return;
        }

        using var decoder = new MediaFoundationDecoder();
        var frames = decoder.DecodePacket(
            File.ReadAllBytes(hevcPath),
            VideoCodec.Hevc,
            320,
            240,
            ColorMatrix.Bt709,
            ColorRange.Limited,
            0,
            isConfig: false,
            drainAfterInput: true);
        Assert.True(frames.Count >= 1, $"HEVC MFT reported available but decoded 0 frames: {decoder.DecoderStatus}");
        Assert.Equal(320u, frames[0].Width);
        Assert.Equal(240u, frames[0].Height);
        var distinct = frames[0].BgraPixels.Distinct().Count();
        Assert.True(distinct >= 4, $"Expected varied decoded HEVC pixel values (distinctBytes>=4), got {distinct}");
    }

    [WindowsOnlyFact]
    public void RealH264_SplitConfigAndIdrPackets_DecodeCleanly()
    {
        var path = FixturePath("test_idr_320x240.h264");
        Assert.True(File.Exists(path), $"Missing H.264 fixture at {path}");
        var full = File.ReadAllBytes(path);

        // Locate start code of the IDR slice (NAL type 5) to mimic scrcpy split config + IDR packets.
        var splitAt = -1;
        for (var i = 0; i + 4 < full.Length; i++)
        {
            var is4 = full[i] == 0 && full[i + 1] == 0 && full[i + 2] == 0 && full[i + 3] == 1;
            var is3 = !is4 && full[i] == 0 && full[i + 1] == 0 && full[i + 2] == 1;
            if (!is4 && !is3) continue;
            var nalOff = is4 ? i + 4 : i + 3;
            if (nalOff < full.Length && (full[nalOff] & 0x1F) == 5)
            {
                splitAt = i;
                break;
            }
        }
        Assert.True(splitAt > 0, "Expected IDR NAL type 5 inside test_idr_320x240.h264");

        var config = full[..splitAt];
        var idr = full[splitAt..];

        using var decoder = new MediaFoundationDecoder();
        var cfgFrames = decoder.DecodePacket(config, VideoCodec.H264, 320, 240, ColorMatrix.Bt709, ColorRange.Limited, 0, isConfig: true, drainAfterInput: false);
        Assert.Empty(cfgFrames);

        var idrFrames = decoder.DecodePacket(idr, VideoCodec.H264, 320, 240, ColorMatrix.Bt709, ColorRange.Limited, 33_333, isConfig: false, drainAfterInput: false);
        var frames = idrFrames.Count > 0 ? idrFrames : decoder.Drain(ColorMatrix.Bt709, ColorRange.Limited);
        Assert.True(frames.Count >= 1, $"Split config + IDR failed to decode: {decoder.DecoderStatus}");
        Assert.Equal(320u, frames[0].Width);
        Assert.Equal(240u, frames[0].Height);
        Assert.True(frames[0].BgraPixels.Distinct().Count() >= 4);
    }

    [WindowsOnlyFact]
    public void RealHevc_SplitConfigAndIdrPackets_DecodeCleanly_WhenExtensionAvailable()
    {
        var probe = MediaFoundationDecoder.ProbeCodecs();
        if (!probe.HevcAvailable)
        {
            Assert.Contains("HEVC unavailable", probe.Summary, StringComparison.OrdinalIgnoreCase);
            return;
        }

        var path = FixturePath("test_idr_320x240.hevc");
        Assert.True(File.Exists(path), $"Missing HEVC fixture at {path}");
        var full = File.ReadAllBytes(path);

        // Locate first VCL slice NAL (HEVC types 0..21; IDR_W_RADL=19, IDR_N_LP=20, CRA=21).
        var splitAt = -1;
        for (var i = 0; i + 4 < full.Length; i++)
        {
            var is4 = full[i] == 0 && full[i + 1] == 0 && full[i + 2] == 0 && full[i + 3] == 1;
            var is3 = !is4 && full[i] == 0 && full[i + 1] == 0 && full[i + 2] == 1;
            if (!is4 && !is3) continue;
            var nalOff = is4 ? i + 4 : i + 3;
            if (nalOff >= full.Length) break;
            var nalType = (full[nalOff] >> 1) & 0x3F;
            if (nalType is >= 0 and <= 21)
            {
                splitAt = i;
                break;
            }
        }
        Assert.True(splitAt > 0, "Expected HEVC VCL slice NAL inside test_idr_320x240.hevc");

        var config = full[..splitAt];
        var idr = full[splitAt..];

        // Decoder starts defaulting to H.264 — verifies initial H264 -> HEVC transition preserves incoming VPS/SPS/PPS.
        using var decoder = new MediaFoundationDecoder();
        var cfgFrames = decoder.DecodePacket(config, VideoCodec.Hevc, 320, 240, ColorMatrix.Bt709, ColorRange.Limited, 0, isConfig: true, drainAfterInput: false);
        Assert.Empty(cfgFrames);

        var idrFrames = decoder.DecodePacket(idr, VideoCodec.Hevc, 320, 240, ColorMatrix.Bt709, ColorRange.Limited, 33_333, isConfig: false, drainAfterInput: false);
        var frames = idrFrames.Count > 0 ? idrFrames : decoder.Drain(ColorMatrix.Bt709, ColorRange.Limited);
        Assert.True(frames.Count >= 1, $"Split HEVC VPS/SPS/PPS + IDR failed to decode: {decoder.DecoderStatus}");
        Assert.Equal(320u, frames[0].Width);
        Assert.Equal(240u, frames[0].Height);
        Assert.True(frames[0].BgraPixels.Distinct().Count() >= 4);
    }

    [Fact]
    public void WasapiAudioBridge_LifecycleGuard_And_HonestOpusUnsupportedLabel()
    {
        using var bridge = new WasapiAudioBridge();
        var events = new List<string>();
        bridge.StatusChanged += events.Add;

        Assert.Equal(AudioBridgeState.Idle, bridge.State);
        Assert.False(bridge.OpusSupported);
        Assert.Contains("Opus UNSUPPORTED", bridge.StatusSummary, StringComparison.OrdinalIgnoreCase);
        Assert.False(bridge.Start(null));
        Assert.NotEqual(AudioBridgeState.RawPcmActive, bridge.State);
        Assert.NotEqual(AudioBridgeState.OpusActive, bridge.State);
        Assert.False(bridge.IsRunning);
        Assert.NotEmpty(events);
        Assert.Contains("Opus UNSUPPORTED", events[^1], StringComparison.OrdinalIgnoreCase);

        bridge.SetCodecSupport(true);
        Assert.True(bridge.OpusSupported);
        Assert.Contains("Opus 48 kHz stereo", bridge.StatusSummary, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("Opus 48 kHz stereo", events[^1], StringComparison.OrdinalIgnoreCase);

        var buf = new float[16];
        Array.Fill(buf, 0.5f);
        Assert.Equal(0, bridge.PullFrames(null, buf));
        Assert.All(buf, s => Assert.Equal(0f, s));

        bridge.Stop();
        bridge.Dispose(); // idempotent
    }
}
