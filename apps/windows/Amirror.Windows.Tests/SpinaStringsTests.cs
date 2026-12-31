using Amirror.Windows.Services;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class SpinaStringsTests
{
    [Fact]
    public void ResolvesEnglishAndSimplifiedChineseGeneratedReswStrings()
    {
        Assert.Equal("Wi-Fi ADB", SpinaStrings.Get("action_wifi_adb", "en-US"));
        Assert.Equal("Pair Helper", SpinaStrings.Get("action_pair_helper", "en-US"));
        Assert.Equal("Refresh", SpinaStrings.Get("action_refresh", "en-US"));
        Assert.Equal("Start Mirroring", SpinaStrings.Get("action_start_mirror", "en-US"));
        Assert.Equal("Stop Mirroring", SpinaStrings.Get("action_stop_mirror", "en-US"));
        Assert.Equal("Waiting for Device", SpinaStrings.Get("banner_waiting_for_device", "en-US"));
        Assert.Equal("Device Ready", SpinaStrings.Get("banner_device_ready", "en-US"));
        Assert.Equal("No Android device connected", SpinaStrings.Get("status_no_device", "en-US"));
        Assert.Equal(
            "Device detected (unauthorized) — tap Allow USB debugging on your phone, then click Refresh.",
            SpinaStrings.Get("status_unauthorized_hint", "en-US"));

        Assert.Equal("配对助手", SpinaStrings.Get("action_pair_helper", "zh-Hans"));
        Assert.Equal("刷新", SpinaStrings.Get("action_refresh", "zh-CN"));
        Assert.Equal("开始镜像", SpinaStrings.Get("action_start_mirror", "zh-Hans"));
        Assert.Equal("等待设备连接", SpinaStrings.Get("banner_waiting_for_device", "zh-Hans"));
        Assert.Equal("设备已就绪", SpinaStrings.Get("banner_device_ready", "zh-Hans"));

        Assert.Equal("nonexistent_key_fallback", SpinaStrings.Get("nonexistent_key_fallback", "en-US"));
    }
}
