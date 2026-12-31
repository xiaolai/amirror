using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class DeviceParserAndNavTests
{
    [Fact]
    public void AdbDeviceListParser_ParsesUsbWifiUnauthorizedNoPermissionsAndHeaders()
    {
        const string sample = """
            * daemon not running; starting now at tcp:5037
            List of devices attached
            4A1234567890	device usb:1-1 product:cheetah model:Pixel_7_Pro device:cheetah transport_id:4
            192.0.2.42:5555	device product:stallion model:Pixel_10a device:stallion transport_id:7
            adb-XYZ._adb-tls-connect._tcp	device model:Galaxy_Z_Fold6
            DEF987654321	unauthorized transport_id:9
            GHI000111222	offline transport_id:10
            NOPE12345	no permissions (missing udev rules?) usb:1-2 transport_id:11
            """;

        using var session = TestCoreHelper.OpenLiveSession();
        var rows = session.ParseAdbDevices(sample).Select(AmirrorCoreSession.ToDeviceRow).ToList();
        Assert.Equal(6, rows.Count);

        Assert.Equal("Pixel 7 Pro", rows[0].DisplayName);
        Assert.Equal("USB", rows[0].TransportLabel);
        Assert.True(rows[0].Online);

        Assert.Equal("Pixel 10a", rows[1].DisplayName);
        Assert.Equal("Wi-Fi", rows[1].TransportLabel);
        Assert.True(rows[1].Online);

        Assert.Equal("Galaxy Z Fold6", rows[2].DisplayName);
        Assert.Equal("Wi-Fi", rows[2].TransportLabel);
        Assert.True(rows[2].Online);

        Assert.Equal("Unauthorized", rows[3].TransportLabel);
        Assert.False(rows[3].Online);
        Assert.True(rows[3].Unauthorized);

        Assert.Equal("Offline", rows[4].TransportLabel);
        Assert.False(rows[4].Online);

        Assert.Equal("No Permissions", rows[5].TransportLabel);
        Assert.False(rows[5].Online);
        Assert.False(rows[5].Unauthorized);
    }

    [Fact]
    public void NavigationState_TracksHistoryAndParsesLaunchArgs()
    {
        var nav = new NavigationState();
        Assert.Equal(NavSection.Devices, nav.CurrentSection);
        Assert.False(nav.CanGoBack);

        Assert.True(nav.Navigate(NavSection.Files));
        Assert.True(nav.CanGoBack);
        Assert.False(nav.Navigate(NavSection.Files));

        Assert.True(nav.Navigate(NavSection.Settings));
        Assert.Equal(NavSection.Files, nav.GoBack());
        Assert.Equal(NavSection.Devices, nav.GoBack());
        Assert.Null(nav.GoBack());

        var opts = NavigationState.ParseLaunchArgs(
        [
            "--section", "settings",
            "--inspector", "off",
            "--theme", "dark",
            "--demo-toggles-on",
            "--width", "1440",
            "--height", "900",
            "--screenshot", "out.png",
            "--screenshot-delay-ms", "1200",
        ]);
        Assert.Equal(NavSection.Settings, opts.InitialSection);
        Assert.False(opts.OpenInspector);
        Assert.Equal("dark", opts.ThemeOverride);
        Assert.True(opts.EnableSettingsToggles);
        Assert.Equal(1440, opts.WindowDipWidth);
        Assert.Equal(900, opts.WindowDipHeight);
        Assert.Equal("out.png", opts.ScreenshotOutputPath);
        Assert.Equal(1200, opts.ScreenshotDelayMs);
    }
}
