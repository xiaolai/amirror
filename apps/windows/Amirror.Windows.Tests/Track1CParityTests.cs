using System.Text.Json;
using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class Track1CParityTests
{
    [Fact]
    public void CameraAndFlexConfig_NormalizeThroughRustCore()
    {
        using var core = TestCoreHelper.OpenLiveSession();

        var backCfg = core.BuildSessionConfigJson(InputMapping.BuildSessionConfigRequest(
            "adb.exe", "SER1", "HW1", "scrcpy-server", "Balanced", 60, true, true, true,
            cameraMode: true, cameraFacing: "back", cameraTorch: true, flexDisplay: false));
        using (var doc = JsonDocument.Parse(backCfg))
        {
            var r = doc.RootElement;
            Assert.Equal("camera", r.GetProperty("video_source").GetString());
            Assert.Equal("back", r.GetProperty("camera_facing").GetString());
            Assert.True(r.GetProperty("camera_torch").GetBoolean());
            Assert.False(r.GetProperty("audio_enabled").GetBoolean());
            Assert.False(r.GetProperty("clipboard_autosync").GetBoolean());
        }

        var frontCfg = core.BuildSessionConfigJson(InputMapping.BuildSessionConfigRequest(
            "adb.exe", "SER1", "HW1", "scrcpy-server", "Balanced", 60, true, true, true,
            cameraMode: true, cameraFacing: "front", cameraTorch: true, flexDisplay: false));
        using (var doc = JsonDocument.Parse(frontCfg))
        {
            var r = doc.RootElement;
            Assert.Equal("front", r.GetProperty("camera_facing").GetString());
            Assert.False(r.GetProperty("camera_torch").GetBoolean());
        }

        var flexCfg = core.BuildSessionConfigJson(InputMapping.BuildSessionConfigRequest(
            "adb.exe", "SER1", "HW1", "scrcpy-server", "Balanced", 60, false, false, false,
            cameraMode: false, cameraFacing: "back", cameraTorch: false, flexDisplay: true, flexW: 800, flexH: 1200));
        using (var doc = JsonDocument.Parse(flexCfg))
        {
            var vd = doc.RootElement.GetProperty("new_display");
            Assert.True(vd.GetProperty("flex_display").GetBoolean());
            Assert.Equal(800, vd.GetProperty("width").GetInt32());
            Assert.Equal(1200, vd.GetProperty("height").GetInt32());
        }
    }

    [Fact]
    public void FlexResizeAndPinch_UseRustCoreAndReleaseSecondaryFirst()
    {
        using var core = TestCoreHelper.OpenLiveSession();

        var dims = core.NormalizeFlexDisplaySize(411.3, 914.7, 2.0);
        Assert.NotNull(dims);
        Assert.Equal(822, dims!.Value.Width);
        Assert.Equal(1828, dims.Value.Height);

        var resizeEvt = InputMapping.CreateDisplayActionEvent(7, InputMapping.DisplayActionResizeDisplay, dims.Value.Width, dims.Value.Height);
        Assert.Equal((uint)InputKind.DisplayAction, resizeEvt.Kind);
        Assert.Equal(6u, resizeEvt.Action);
        Assert.Equal(dims.Value.Width, resizeEvt.Arg0);
        Assert.Equal(dims.Value.Height, resizeEvt.Arg1);
        Assert.Equal(7u, InputMapping.CreateDisplayActionEvent(7, InputMapping.DisplayActionResetVideo).Action);

        var pinch = new PinchSession();
        var down = pinch.Begin(0.5, 0.5, 1080, 1920, core.ComputePinchPoints);
        Assert.Equal(2, down.Length);
        Assert.Equal(1UL, down[0].PointerId);
        Assert.Equal(2UL, down[1].PointerId);
        Assert.True(down[1].X > down[0].X);

        var move = pinch.ScaleBy(1.5, core.ComputePinchPoints, cx: 0.2, cy: 0.8);
        Assert.Equal(2, move.Length);
        Assert.True(move[1].X - move[0].X > down[1].X - down[0].X);
        Assert.InRange((move[0].X + move[1].X) * 0.5, 0.19, 0.21);
        Assert.InRange((move[0].Y + move[1].Y) * 0.5, 0.79, 0.81);

        var up = pinch.End(core.ComputePinchPoints);
        Assert.Equal(2, up.Length);
        Assert.Equal(2UL, up[0].PointerId);
        Assert.Equal(1UL, up[1].PointerId);
        Assert.Equal(InputMapping.TouchActionUp, up[0].Action);
        Assert.Equal(InputMapping.TouchActionUp, up[1].Action);
        Assert.Equal(new byte[] { 2, 0, 0, 0, 0, 0, 0, 0 }, InputMapping.EncodePointerIdBytes(2UL));
    }

    [Fact]
    public void ActiveSessionTargetAndPrefs_FailClosedWithoutCrossDeviceLeak()
    {
        var devA = new AndroidDeviceRow("A", "A", "Pixel A", "USB", true, "1080x2400", "HWA");
        var devB = new AndroidDeviceRow("B", "B", "Pixel B", "USB", true, "1080x2400", "HWB");
        Assert.Null(SessionTargetResolver.ResolveActiveDevice("A", [devB]));
        Assert.Equal("A", SessionTargetResolver.ResolveActiveDevice("A", [devA, devB])?.Serial);

        var profiles = new Dictionary<string, CoreDeviceProfile>
        {
            ["HWA"] = new() { MirrorAudioEnabled = false, MirrorVideoQuality = "Low bandwidth", MirrorFps = 30 },
        };
        var liveB = new SessionLaunchPrefs("High quality", 120, true, true, true);
        var defaults = new SessionLaunchPrefs("Balanced", 60, false, false, false);
        var resolvedA = SessionTargetResolver.ResolvePrefs(devA, devB, profiles, liveB, defaults);
        Assert.False(resolvedA.AudioEnabled);
        Assert.Equal("Low bandwidth", resolvedA.VideoQuality);
        Assert.Equal(30, resolvedA.TargetFps);

        var resolvedNoProfile = SessionTargetResolver.ResolvePrefs(new AndroidDeviceRow("C", "C", "C", "USB", true, "x", "HWC"), devB, profiles, liveB, defaults);
        Assert.Equal(defaults, resolvedNoProfile);

        var emuNoHw = new AndroidDeviceRow("emulator-5554", "emulator-5554", "Emu", "USB", true, "x", null);
        Assert.Equal(liveB, SessionTargetResolver.ResolvePrefs(emuNoHw, emuNoHw, profiles, liveB, defaults));
    }

    [Fact]
    public void WaveP3A_AppLaunchConfig_PngEncoder_And_QrCodeEncoder()
    {
        using var core = TestCoreHelper.OpenLiveSession();
        var appCfg = core.BuildSessionConfigJson(InputMapping.BuildSessionConfigRequest(
            "adb.exe", "SER1", "HW1", "scrcpy-server", "Balanced", 60, true, false, true,
            cameraMode: false, cameraFacing: "back", cameraTorch: false, flexDisplay: false, flexW: 720, flexH: 1280, startApp: "org.mozilla.firefox"));
        using (var doc = JsonDocument.Parse(appCfg))
        {
            Assert.Equal("org.mozilla.firefox", doc.RootElement.GetProperty("start_app").GetString());
            Assert.Equal(720, doc.RootElement.GetProperty("new_display").GetProperty("width").GetInt32());
        }

        // BGRA -> valid PNG signature and IHDR chunk
        var bgra = new byte[] { 0x00, 0x00, 0xFF, 0xFF, 0x00, 0xFF, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
        var png = PngEncoder.EncodeBgraToPng(2, 2, 8, bgra);
        Assert.True(png.Length > 33);
        Assert.Equal(new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A }, png[..8]);
        Assert.Equal("IHDR"u8.ToArray(), png[12..16]);

        // Margin pinch rejection guard returns false outside video bounds and true inside.
        Assert.False(InputMapping.TryResolvePinchStart(10, 100, 200, 200, 100, 200, out _));
        Assert.True(InputMapping.TryResolvePinchStart(100, 100, 200, 200, 100, 200, out var insideNorm));
        Assert.InRange(insideNorm.X, 0.49, 0.51);

        // Full 184-byte helper pairing URL encodes to QR Version 10 (57x57) matrix & PNG.
        var pin = new string('a', 64);
        var tok = new string('b', 64);
        var url = $"amirror://pair?v=1&host=192.0.2.42&port=54321&pin={pin}&token={tok}";
        var matrix = QrCodeEncoder.Encode(url);
        Assert.Equal(57, matrix.GetLength(0));
        Assert.True(matrix[0, 0]);
        Assert.True(matrix[0, matrix.GetLength(0) - 1]);
        Assert.True(matrix[matrix.GetLength(0) - 1, 0]);
        Assert.True(matrix[matrix.GetLength(0) - 8, 8]); // dark module
        var qrPng = QrCodeEncoder.EncodeToPng(url);
        Assert.Equal(new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A }, qrPng[..8]);
    }
}
