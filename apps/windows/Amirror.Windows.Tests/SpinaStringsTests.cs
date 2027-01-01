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
        Assert.Equal("应用", SpinaStrings.Get("nav_apps", "zh-Hans"));
        Assert.Equal("文件", SpinaStrings.Get("nav_files", "zh-Hans"));
        Assert.Equal("检查器", SpinaStrings.Get("nav_inspector", "zh-Hans"));
        Assert.Equal("生成新配对码", SpinaStrings.Get("cast_new_code", "zh-Hans"));
        Assert.Equal("停止监听", SpinaStrings.Get("cast_stop_listener", "zh-Hans"));
        Assert.Equal("受信任的设备", SpinaStrings.Get("cast_trusted_devices", "zh-Hans"));
        Assert.Equal("低延迟", SpinaStrings.Get("settings_quality_low", "zh-Hans"));
        Assert.Equal("高画质", SpinaStrings.Get("settings_quality_high", "zh-Hans"));
        Assert.Equal("上传", SpinaStrings.Get("files_upload", "zh-Hans"));
        Assert.Equal("下载", SpinaStrings.Get("files_download", "zh-Hans"));
        Assert.Equal("搜索应用…", SpinaStrings.Get("apps_search_placeholder", "zh-Hans"));
        Assert.Equal("导出诊断报告…", SpinaStrings.Get("menu_export_diagnostics", "zh-Hans"));
        Assert.Equal("确定重置所有设置？", SpinaStrings.Get("settings_reset_title", "zh-Hans"));
        Assert.Equal("在线", SpinaStrings.Get("status_online", "zh-Hans"));
        Assert.Equal("切换检查器（Ctrl+I）", SpinaStrings.Get("inspector_toggle_hint", "zh-Hans"));
        Assert.Contains("中日韩", SpinaStrings.Get("settings_keyboard_hint", "zh-Hans"));

        Assert.Equal("nonexistent_key_fallback", SpinaStrings.Get("nonexistent_key_fallback", "en-US"));
    }

    [Fact]
    public void DeviceStatus_LocalizesKnownStatesAndPreservesRawAdbStates()
    {
        var prev = System.Globalization.CultureInfo.CurrentUICulture;
        try
        {
            System.Globalization.CultureInfo.CurrentUICulture = new System.Globalization.CultureInfo("en-US");
            Assert.Equal("Online", SpinaStrings.DeviceStatus(true, "USB"));
            Assert.Equal("Unauthorized", SpinaStrings.DeviceStatus(false, "Unauthorized"));
            Assert.Equal("Offline", SpinaStrings.DeviceStatus(false, "Offline"));
            Assert.Equal("Offline", SpinaStrings.DeviceStatus(false, ""));
            Assert.Equal("recovery", SpinaStrings.DeviceStatus(false, "recovery"));
            Assert.Equal("sideload", SpinaStrings.DeviceStatus(false, "sideload"));
            Assert.Equal("bootloader", SpinaStrings.DeviceStatus(false, "bootloader"));

            System.Globalization.CultureInfo.CurrentUICulture = new System.Globalization.CultureInfo("zh-Hans");
            Assert.Equal("在线", SpinaStrings.DeviceStatus(true, "USB"));
            Assert.Equal("未授权", SpinaStrings.DeviceStatus(false, "Unauthorized"));
            Assert.Equal("离线", SpinaStrings.DeviceStatus(false, "Offline"));
            Assert.Equal("离线", SpinaStrings.DeviceStatus(false, ""));
            Assert.Equal("recovery", SpinaStrings.DeviceStatus(false, "recovery"));
        }
        finally
        {
            System.Globalization.CultureInfo.CurrentUICulture = prev;
        }
    }
}
