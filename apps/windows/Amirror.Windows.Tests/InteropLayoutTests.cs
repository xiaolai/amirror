using System.Runtime.InteropServices;
using Amirror.Windows.Core;
using Spina.Generated;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class InteropLayoutTests
{
    [Fact]
    public void SpinaBuf_Matches_C11_64Bit_Layout()
    {
        Assert.Equal(24, Marshal.SizeOf<SpinaKernelBridge.SpinaBuf>());
        Assert.Equal(0, (int)Marshal.OffsetOf<SpinaKernelBridge.SpinaBuf>(nameof(SpinaKernelBridge.SpinaBuf.Ptr)));
        Assert.Equal(8, (int)Marshal.OffsetOf<SpinaKernelBridge.SpinaBuf>(nameof(SpinaKernelBridge.SpinaBuf.Len)));
        Assert.Equal(16, (int)Marshal.OffsetOf<SpinaKernelBridge.SpinaBuf>(nameof(SpinaKernelBridge.SpinaBuf.Cap)));
    }

    [Fact]
    public void AmirrorVideoPacket_Matches_C11_64Bit_Layout()
    {
        // 3*u64 (24) + 6*u32 (24) + 4*u8 (4) + 4 pad (4) + ptr (8) + size_t (8) = 72 bytes
        Assert.Equal(72, Marshal.SizeOf<AmirrorVideoPacket>());
        Assert.Equal(0, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.SessionId)));
        Assert.Equal(8, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.PtsUs)));
        Assert.Equal(16, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.FrameSeq)));
        Assert.Equal(24, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.Width)));
        Assert.Equal(28, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.Height)));
        Assert.Equal(48, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.Codec)));
        Assert.Equal(49, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.Flags)));
        Assert.Equal(50, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.ColorMatrix)));
        Assert.Equal(51, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.ColorRange)));
        Assert.Equal(56, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.Data)));
        Assert.Equal(64, (int)Marshal.OffsetOf<AmirrorVideoPacket>(nameof(AmirrorVideoPacket.Len)));
    }

    [Fact]
    public void AmirrorInputEvent_Matches_C11_64Bit_Layout()
    {
        // u64 (8) + 2*u32 (8) + 2*i32 (8) + 2*double (16) + ptr (8) + size_t (8) = 56 bytes
        Assert.Equal(56, Marshal.SizeOf<AmirrorInputEvent>());
        Assert.Equal(0, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.SessionId)));
        Assert.Equal(8, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.Kind)));
        Assert.Equal(12, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.Action)));
        Assert.Equal(16, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.Arg0)));
        Assert.Equal(20, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.Arg1)));
        Assert.Equal(24, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.X)));
        Assert.Equal(32, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.Y)));
        Assert.Equal(40, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.Data)));
        Assert.Equal(48, (int)Marshal.OffsetOf<AmirrorInputEvent>(nameof(AmirrorInputEvent.Len)));
    }

    [Fact]
    public void NotifyIconDataW_Matches_Win64_976Bytes()
    {
        Assert.Equal(976, Marshal.SizeOf<Amirror.Windows.Services.TrayIconBridge.NOTIFYICONDATAW>());
    }

    [Fact]
    public void ParseFilesQueueStatusJson_ReadsNestedRustTransferStatus()
    {
        const string json = """
        {
          "ok": true,
          "quit_locked": false,
          "items": [
            { "id": "j1", "direction": "push", "name": "a.txt", "remote_folder": "Download", "local_path": "C:\\a.txt", "total_bytes": 100, "transferred_bytes": 0, "status": { "state": "queued" } },
            { "id": "j2", "direction": "push", "name": "b.txt", "remote_folder": "Download", "local_path": "C:\\b.txt", "total_bytes": 100, "transferred_bytes": 40, "status": { "state": "running" } },
            { "id": "j3", "direction": "pull", "name": "c.txt", "remote_folder": "Download", "local_path": "C:\\c.txt", "total_bytes": 100, "transferred_bytes": 100, "status": { "state": "completed" } },
            { "id": "j4", "direction": "pull", "name": "d.txt", "remote_folder": "Download", "local_path": "C:\\d.txt", "total_bytes": 100, "transferred_bytes": 10, "status": { "state": "failed", "reason": "adb exited 1" } },
            { "id": "j5", "direction": "push", "name": "e.txt", "remote_folder": "Download", "local_path": "C:\\e.txt", "total_bytes": 100, "transferred_bytes": 0, "status": { "state": "cancelled" } }
          ]
        }
        """;

        var items = AmirrorCoreSession.ParseFilesQueueStatusJson(json);
        Assert.Equal(5, items.Count);
        Assert.Equal("queued", items[0].State);
        Assert.Equal("running", items[1].State);
        Assert.Equal("completed", items[2].State);
        Assert.Equal("failed", items[3].State);
        Assert.Equal("adb exited 1", items[3].FailureReason);
        Assert.Equal("cancelled", items[4].State);
    }

    [Fact]
    public void MediaEnums_And_SpinaDefaults_MatchContract()
    {
        Assert.Equal(1u, SpinaKernelBridge.ExpectedAbiVersion);
        Assert.Equal(1u, CoreInterop.ExpectedMediaAbiVersion);
        Assert.Equal(0, (int)VideoCodec.H264);
        Assert.Equal(1, (int)VideoCodec.Hevc);
        Assert.Equal(2, (int)VideoCodec.Jpeg);
        Assert.Equal(4, (int)VideoFlags.CastControl);
        Assert.Equal(2, (int)ColorMatrix.Bt2020);
        Assert.Equal(1, (int)ColorRange.Full);
        Assert.Equal(11u, (uint)StatusEvent.Reconnecting);
        Assert.Equal("Balanced", SpinaDefaults.MirrorVideoQuality);
        Assert.Equal(60L, SpinaDefaults.MirrorFps);
        Assert.Equal(262130L, SpinaDefaults.MaxClipboardBytes);
    }

    [Fact]
    public void LiveCoreDll_OpensAndDispatchesPing()
    {
        using var session = TestCoreHelper.OpenLiveSession();
        Assert.Equal(1u, session.KernelAbiVersion);
        Assert.Equal(1u, session.MediaAbiVersion);
        var expectOpusEnv = Environment.GetEnvironmentVariable("AMIRROR_EXPECT_OPUS");
        var expectOpus = !string.Equals(expectOpusEnv, "0", StringComparison.OrdinalIgnoreCase);
        if (expectOpus)
        {
            Assert.True(session.OpusSupported, $"Expected live amirror_core.dll built with audio-opus (AMIRROR_EXPECT_OPUS={expectOpusEnv ?? "<unset>"}, codec={session.AudioCodec}).");
            Assert.Equal("opus", session.AudioCodec);
        }
        else
        {
            Assert.False(session.OpusSupported, $"Expected live amirror_core.dll built without audio-opus (AMIRROR_EXPECT_OPUS=0, codec={session.AudioCodec}).");
            Assert.Equal("raw", session.AudioCodec);
        }
        var ping = session.DispatchJson(new { op = "ping" });
        Assert.Contains("\"ok\":true", ping);
        var snap = session.SnapshotJson();
        Assert.Contains("\"media_abi_version\":1", snap);
        Assert.Contains($"\"opus_supported\":{(expectOpus ? "true" : "false")}", snap);
        Assert.Contains($"\"audio_codec\":\"{(expectOpus ? "opus" : "raw")}\"", snap);
    }

    [Fact]
    public void LiveCoreDll_OpenWithTempProfilePath_PersistsGlobalAndDeviceProfiles()
    {
        var tempDir = Path.Combine(Path.GetTempPath(), $"amirror_r3_profiles_{Guid.NewGuid():N}");
        var profilePath = Path.Combine(tempDir, "profiles.json");
        try
        {
            using (var session = TestCoreHelper.OpenLiveSession(profilePath))
            {
                var badSerial = session.SetPrefs(
                    serial: "192.0.2.50:5555",
                    profile: new CoreDeviceProfile { MirrorFps = 90 });
                Assert.False(badSerial.Ok);
                Assert.False(string.IsNullOrWhiteSpace(badSerial.Error));

                var saved = session.SetPrefs(
                    global: new CoreGlobalPrefs(
                        KeepRunningInTray: true,
                        LastWifiAdbEndpoint: "192.0.2.50:5555",
                        SavedWifiEndpoints: [new CoreSavedWifiEndpoint("Lab", "192.0.2.50:5555")]),
                    serial: "R3CR7777WINTEST",
                    profile: new CoreDeviceProfile
                    {
                        MirrorVideoQuality = "HighDetail",
                        MirrorFps = 120,
                        MirrorAudioEnabled = false,
                        MirrorAutoReconnect = false,
                        MirrorKeepPhoneScreenAwake = true,
                        MirrorDirectHidMode = true,
                        MirrorClipboardSyncMode = "off",
                        MirrorVideoCodec = "h265",
                        MirrorWindowVolume = 0.65,
                    });
                Assert.True(saved.Ok, saved.Error);
            }

            Assert.True(File.Exists(profilePath));

            using (var reopened = TestCoreHelper.OpenLiveSession(profilePath))
            {
                var prefs = reopened.GetPrefs();
                Assert.True(prefs.Ok);
                Assert.True(prefs.Global.KeepRunningInTray);
                Assert.Equal("192.0.2.50:5555", prefs.Global.LastWifiAdbEndpoint);
                Assert.NotNull(prefs.Global.SavedWifiEndpoints);
                Assert.Single(prefs.Global.SavedWifiEndpoints!);
                Assert.Equal("Lab", prefs.Global.SavedWifiEndpoints![0].Alias);

                Assert.True(prefs.Profiles.TryGetValue("R3CR7777WINTEST", out var profile));
                Assert.Equal("HighDetail", profile!.MirrorVideoQuality);
                Assert.Equal(120L, profile.MirrorFps);
                Assert.False(profile.MirrorAudioEnabled);
                Assert.False(profile.MirrorAutoReconnect);
                Assert.True(profile.MirrorKeepPhoneScreenAwake);
                Assert.Equal(true, profile.MirrorDirectHidMode);
                Assert.Equal("off", profile.MirrorClipboardSyncMode);
                Assert.Equal("h265", profile.MirrorVideoCodec);
                Assert.Equal(0.65, profile.MirrorWindowVolume);
            }
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public void DeviceProfileTracker_ResetsOnMissingAndDisconnect_AndGuardsLiveAudioDuringLoad()
    {
        var tracker = new DeviceProfileTracker();
        var storedA = new CoreDeviceProfile
        {
            MirrorVideoQuality = "HighDetail",
            MirrorFps = 120,
            MirrorAudioEnabled = false,
            MirrorClipboardSyncMode = "off",
        };
        var cached = new Dictionary<string, CoreDeviceProfile>(StringComparer.Ordinal)
        {
            ["R3CR0001A"] = storedA,
        };

        // Select A -> loads stored A.
        var appliedA = tracker.ResolveSelection("R3CR0001A", cached);
        Assert.NotNull(appliedA);
        Assert.Equal(120L, appliedA!.MirrorFps);
        Assert.Equal("off", appliedA.MirrorClipboardSyncMode);
        Assert.False(appliedA.MirrorAudioEnabled);

        // Re-selecting A does not re-apply.
        Assert.Null(tracker.ResolveSelection("R3CR0001A", cached));

        // Switch to B (missing profile) -> resets to defaults (never inherits A).
        var appliedB = tracker.ResolveSelection("R3CR0002B", cached);
        Assert.NotNull(appliedB);
        Assert.Equal(SpinaDefaults.MirrorFps, appliedB!.MirrorFps);
        Assert.Equal(SpinaDefaults.MirrorVideoQuality, appliedB.MirrorVideoQuality);
        Assert.Equal(SpinaDefaults.MirrorClipboardSyncMode, appliedB.MirrorClipboardSyncMode);
        Assert.Equal(SpinaDefaults.MirrorAudioEnabled, appliedB.MirrorAudioEnabled);

        // Disconnect -> resets to defaults and clears LoadedSerial.
        var appliedDisconnect = tracker.ResolveSelection(null, cached);
        Assert.NotNull(appliedDisconnect);
        Assert.Null(tracker.LoadedSerial);
        Assert.Equal(SpinaDefaults.MirrorFps, appliedDisconnect!.MirrorFps);

        // Second disconnect with no active serial -> no-op.
        Assert.Null(tracker.ResolveSelection(null, cached));

        // First connect to unstored B after disconnect -> defaults applied cleanly.
        var appliedBAgain = tracker.ResolveSelection("R3CR0002B", cached);
        Assert.NotNull(appliedBAgain);
        Assert.Equal(SpinaDefaults.MirrorClipboardSyncMode, appliedBAgain!.MirrorClipboardSyncMode);

        // Live AudioBridge side effects must be suppressed while loading profiles
        // or when the selected device does not match the active mirror session.
        Assert.False(DeviceProfileTracker.ShouldApplyLiveAudioChange(isLoadingPrefs: true));
        Assert.True(DeviceProfileTracker.ShouldApplyLiveAudioChange(isLoadingPrefs: false));

        var deviceA = new AndroidDeviceRow("usb-a", "192.0.2.10:5555", "Pixel A", "Wi-Fi", true, "Auto", "R3CR0001A");
        var deviceB = new AndroidDeviceRow("usb-b", "192.0.2.11:5555", "Pixel B", "Wi-Fi", true, "Auto", "R3CR0002B");
        var deviceNoHw = new AndroidDeviceRow("usb-c", "192.0.2.12:5555", "Pixel C", "Wi-Fi", true, "Auto", null);
        var keyA = DeviceProfileTracker.SessionKeyFor(deviceA);
        var keyB = DeviceProfileTracker.SessionKeyFor(deviceB);
        var keyNoHw = DeviceProfileTracker.SessionKeyFor(deviceNoHw);

        // (a) A on -> select B (off profile loaded) -> A stays on across reconnect.
        Assert.False(DeviceProfileTracker.ShouldApplyLiveAudioChange(isLoadingPrefs: true, keyA, keyB));
        // (b) Edit B off while A session is active -> leaves A untouched.
        Assert.False(DeviceProfileTracker.ShouldApplyLiveAudioChange(isLoadingPrefs: false, keyA, keyB));
        // (c) Mute A while A is selected -> allowed so reconnect stays muted.
        Assert.True(DeviceProfileTracker.ShouldApplyLiveAudioChange(isLoadingPrefs: false, keyA, keyA));
        // (d) Null HardwareSerial falls back to Serial.
        Assert.Equal("R3CR0001A", keyA);
        Assert.Equal("192.0.2.12:5555", keyNoHw);
        Assert.True(DeviceProfileTracker.ShouldApplyLiveAudioChange(isLoadingPrefs: false, keyNoHw, keyNoHw));
        Assert.False(DeviceProfileTracker.ShouldApplyLiveAudioChange(isLoadingPrefs: false, keyNoHw, keyA));

        // Clipboard privacy live mutations share the same active-session identity guard.
        Assert.False(DeviceProfileTracker.ShouldApplyLiveSessionChange(isLoadingPrefs: true, keyA, keyA));
        Assert.False(DeviceProfileTracker.ShouldApplyLiveSessionChange(isLoadingPrefs: false, keyA, keyB));
        Assert.True(DeviceProfileTracker.ShouldApplyLiveSessionChange(isLoadingPrefs: false, keyA, keyA));
        Assert.True(DeviceProfileTracker.ShouldApplyLiveSessionChange(isLoadingPrefs: false, activeSessionKey: null, selectedDeviceKey: keyB));
        Assert.False(DeviceProfileTracker.ShouldApplyLiveSessionChange(isLoadingPrefs: false, keyNoHw, keyA));
    }
}
