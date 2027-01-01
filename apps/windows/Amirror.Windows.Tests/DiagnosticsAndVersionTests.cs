using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class DiagnosticsAndVersionTests
{
    [Fact]
    public void DiagnosticsFormatter_RedactsSensitiveTokensIpsAndPaths()
    {
        var raw = @"pair=amirror://pair?v=1&host=203.0.113.42&port=8443&pin=abcdef0123456789abcdef0123456789&token=deadbeef00001111 path=C:\Users\alice\Desktop serial=R3CR0001XYZ ipv6=fe80::1ff:fe23:4567:890a ip=198.51.100.5:5555";
        var scrubbed = DiagnosticsFormatter.Redact(raw, ["R3CR0001XYZ"]);
        Assert.DoesNotContain("203.0.113.42", scrubbed);
        Assert.DoesNotContain("198.51.100.5", scrubbed);
        Assert.DoesNotContain("abcdef0123456789", scrubbed);
        Assert.DoesNotContain("deadbeef00001111", scrubbed);
        Assert.DoesNotContain(@"\alice\", scrubbed);
        Assert.DoesNotContain("R3CR0001XYZ", scrubbed);
        Assert.DoesNotContain("fe80", scrubbed);
        Assert.Contains("amirror://pair?<redacted>", scrubbed);
        Assert.Contains("<serial>", scrubbed);
    }

    [Fact]
    public void VersionMatchesUnifiedRelease_AndInspectorDefaultsCollapsed()
    {
        var expectedVersion = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "VERSION")).Trim();
        Assert.False(string.IsNullOrEmpty(expectedVersion));
        Assert.Equal(expectedVersion, DiagnosticsFormatter.AppVersionLabel());
        var nav = new NavigationState();
        Assert.False(nav.IsInspectorOpen);
        var opts = NavigationState.ParseLaunchArgs([]);
        Assert.False(opts.OpenInspector);
        var liveOpts = NavigationState.ParseLaunchArgs(["--section", "devices"]);
        Assert.False(liveOpts.OpenInspector);
    }
}
