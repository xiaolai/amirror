using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class WirelessAdbValidatorTests
{
    [Theory]
    [InlineData("192.0.2.50", 5555, "192.0.2.50:5555")]
    [InlineData("  192.0.2.50  ", 5555, "192.0.2.50:5555")]
    [InlineData("192.0.2.50:5556", 5555, "192.0.2.50:5556")]
    [InlineData("198.51.100.42:1", 5555, "198.51.100.42:1")]
    [InlineData("198.51.100.42:65535", 5555, "198.51.100.42:65535")]
    [InlineData("pixel-10a.local", 5555, "pixel-10a.local:5555")]
    [InlineData("pixel-10a.example.test:37099", 5555, "pixel-10a.example.test:37099")]
    [InlineData("[::1]:5555", 5555, "[::1]:5555")]
    [InlineData("[fe80::1]:37099", 0, "[fe80::1]:37099")]
    [InlineData("[::1]", 5555, "[::1]:5555")]
    public void TryNormalizeEndpoint_AcceptsValidInputs(string input, int defaultPort, string expected)
    {
        var ok = WirelessAdbValidator.TryNormalizeEndpoint(input, defaultPort, out var endpoint, out var error);
        Assert.True(ok, error);
        Assert.Equal(expected, endpoint);
        Assert.Equal(string.Empty, error);
    }

    [Theory]
    [InlineData("", 5555)]
    [InlineData("   ", 5555)]
    [InlineData("-s", 5555)]
    [InlineData("-192.0.2.50", 5555)]
    [InlineData("--help", 5555)]
    [InlineData("192.0.2.50 5555", 5555)]
    [InlineData("192.0.2.50\t:5555", 5555)]
    [InlineData("192.0.2.50\n:5555", 5555)]
    [InlineData("192.0.2.50\0:5555", 5555)]
    [InlineData("192.0.2.50;whoami", 5555)]
    [InlineData("192.0.2.50|id", 5555)]
    [InlineData("192.0.2.50&id", 5555)]
    [InlineData("$(id)", 5555)]
    [InlineData("`id`", 5555)]
    [InlineData("192.0.2.50:5555/path", 5555)]
    [InlineData("192.0.2.50:0", 5555)]
    [InlineData("192.0.2.50:65536", 5555)]
    [InlineData("192.0.2.50:99999", 5555)]
    [InlineData("192.0.2.50:abc", 5555)]
    [InlineData("192.0.2.50:", 5555)]
    [InlineData("::1", 5555)]
    [InlineData("[]:5555", 5555)]
    [InlineData("[not-ipv6]:5555", 5555)]
    [InlineData("[fe80::1]:0", 5555)]
    [InlineData("[fe80::1]:65536", 5555)]
    [InlineData("[fe80::1]junk", 5555)]
    [InlineData("192.0.2.50", 0)]
    [InlineData("[::1]", 0)]
    [InlineData("..evil", 5555)]
    [InlineData(".hidden", 5555)]
    [InlineData("192.0.2.50", -1)]
    [InlineData("192.0.2.50", 70000)]
    public void TryNormalizeEndpoint_RejectsUnsafeOrInvalidInputs(string input, int defaultPort)
    {
        var ok = WirelessAdbValidator.TryNormalizeEndpoint(input, defaultPort, out var endpoint, out var error);
        Assert.False(ok);
        Assert.Equal(string.Empty, endpoint);
        Assert.False(string.IsNullOrWhiteSpace(error));
    }

    [Theory]
    [InlineData("123456", "123456")]
    [InlineData("123 456", "123456")]
    [InlineData("123-456", "123456")]
    [InlineData("  12-34 56  ", "123456")]
    [InlineData("000000", "000000")]
    public void TryValidatePairingCode_AcceptsSixDigitsWithSpacesOrHyphens(string input, string expected)
    {
        var ok = WirelessAdbValidator.TryValidatePairingCode(input, out var code, out var error);
        Assert.True(ok, error);
        Assert.Equal(expected, code);
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("12345")]
    [InlineData("1234567")]
    [InlineData("12a456")]
    [InlineData("123;56")]
    [InlineData("123_456")]
    public void TryValidatePairingCode_RejectsInvalidCodes(string input)
    {
        var ok = WirelessAdbValidator.TryValidatePairingCode(input, out var code, out var error);
        Assert.False(ok);
        Assert.Equal(string.Empty, code);
        Assert.False(string.IsNullOrWhiteSpace(error));
    }

    [Fact]
    public void ClassifyConnectOutput_DistinguishesConnectedUnauthorizedAndFailed()
    {
        Assert.Equal(
            WirelessAdbConnectStatus.Connected,
            WirelessAdbValidator.ClassifyConnectOutput("connected to 192.0.2.50:5555\n", "", 0));
        Assert.Equal(
            WirelessAdbConnectStatus.Connected,
            WirelessAdbValidator.ClassifyConnectOutput("already connected to 192.0.2.50:5555\n", "", 0));

        Assert.Equal(
            WirelessAdbConnectStatus.Unauthorized,
            WirelessAdbValidator.ClassifyConnectOutput("failed to authenticate to 192.0.2.50:5555\n", "", 0));
        Assert.Equal(
            WirelessAdbConnectStatus.Unauthorized,
            WirelessAdbValidator.ClassifyConnectOutput("", "device unauthorized. Please check confirmation dialog.", 1));

        Assert.Equal(
            WirelessAdbConnectStatus.Failed,
            WirelessAdbValidator.ClassifyConnectOutput("cannot connect to 192.0.2.50:5555: Connection refused (10061)\n", "", 0));
        Assert.Equal(
            WirelessAdbConnectStatus.Failed,
            WirelessAdbValidator.ClassifyConnectOutput("failed to connect to '192.0.2.50:5555': Connection refused\n", "", 0));
        Assert.Equal(
            WirelessAdbConnectStatus.Failed,
            WirelessAdbValidator.ClassifyConnectOutput("connected to 192.0.2.50:5555\n", "", 1));
        Assert.Equal(
            WirelessAdbConnectStatus.Failed,
            WirelessAdbValidator.ClassifyConnectOutput("disconnected from 192.0.2.50:5555\n", "", 0));
        Assert.Equal(
            WirelessAdbConnectStatus.Failed,
            WirelessAdbValidator.ClassifyConnectOutput("", "", 1));
    }

    [Fact]
    public void IsPairOutputSuccess_ChecksExitCodeAndOutputMarkers()
    {
        Assert.True(WirelessAdbValidator.IsPairOutputSuccess(
            "Successfully paired to 192.0.2.50:37099 [guid=adb-XYZ]\n", "", 0));
        Assert.False(WirelessAdbValidator.IsPairOutputSuccess(
            "Failed: Wrong password or connection was dropped.\n", "", 0));
        Assert.False(WirelessAdbValidator.IsPairOutputSuccess(
            "Failed: Unable to start pairing client.\n", "", 0));
        Assert.False(WirelessAdbValidator.IsPairOutputSuccess(
            "Successfully paired to 192.0.2.50:37099\n", "", 1));
    }

    [Fact]
    public void AndroidDeviceRow_UnauthorizedFlagMatchesState()
    {
        var rows = AdbDeviceListParser.Parse(
            "List of devices attached\nDEF987\tunauthorized transport_id:9\nABC123\tdevice model:Pixel_10a\n");
        Assert.True(rows[0].Unauthorized);
        Assert.False(rows[1].Unauthorized);
    }
}
