using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class ClipboardPrivacyTests
{
    [Theory]
    [InlineData("text_and_images", "textAndImages", 2u)]
    [InlineData("textAndImages", "textAndImages", 2u)]
    [InlineData("text_only", "textOnly", 1u)]
    [InlineData("textOnly", "textOnly", 1u)]
    [InlineData("off", "off", 0u)]
    [InlineData("unknown", "off", 0u)]
    [InlineData(null, "off", 0u)]
    public void ClipboardModes_NormalizeHandlesLegacyAndCanonicalValues(string? raw, string expected, uint expectedCode)
    {
        Assert.Equal(expected, ClipboardModes.Normalize(raw));
        Assert.Equal(expectedCode, ClipboardModes.Code(raw));
    }

    [Fact]
    public void ClipboardCoordinator_CorePrivacy_BlocksLockedAndSensitive()
    {
        using var core = TestCoreHelper.OpenLiveSession();
        core.ClipboardSetCapability("read_always", "textAndImages", windowFocused: true, isScreenLocked: false);
        Assert.False(core.CheckClipboardPrivacy("textAndImages", ["text/plain"], isScreenLocked: true, isSensitive: false, isImage: false));
        Assert.False(core.CheckClipboardPrivacy("textAndImages", ["text/plain"], isScreenLocked: false, isSensitive: true, isImage: false));
        Assert.False(core.CheckClipboardPrivacy("textOnly", ["image/png"], isScreenLocked: false, isSensitive: false, isImage: true));
        Assert.True(core.CheckClipboardPrivacy("textOnly", ["text/plain"], isScreenLocked: false, isSensitive: false, isImage: false));
        Assert.True(core.CheckClipboardPrivacy("textAndImages", ["image/png"], isScreenLocked: false, isSensitive: false, isImage: true));
    }
}
