using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class ClipboardPrivacyTests
{
    [Theory]
    [InlineData("text_and_images", "textAndImages", ClipboardSyncMode.TextAndImages)]
    [InlineData("textAndImages", "textAndImages", ClipboardSyncMode.TextAndImages)]
    [InlineData("text_only", "textOnly", ClipboardSyncMode.TextOnly)]
    [InlineData("textOnly", "textOnly", ClipboardSyncMode.TextOnly)]
    [InlineData("off", "off", ClipboardSyncMode.Off)]
    [InlineData("unknown", "off", ClipboardSyncMode.Off)]
    [InlineData(null, "off", ClipboardSyncMode.Off)]
    public void NormalizeMode_HandlesLegacyAndCanonicalValues(string? raw, string expected, ClipboardSyncMode expectedEnum)
    {
        Assert.Equal(expected, ClipboardPrivacyPolicy.NormalizeMode(raw));
        Assert.Equal(expectedEnum, ClipboardPrivacyPolicy.ToModeEnum(raw));
    }

    [Fact]
    public void AutoSync_FailsClosed_WhenClipboardAgentAbsent()
    {
        var eval = ClipboardPrivacyPolicy.Evaluate(
            configuredMode: "textAndImages",
            clipboardAgentActive: false,
            isScreenLocked: false,
            isImage: false,
            isSensitiveOrExcludedFromHistory: false);

        Assert.False(eval.Allowed);
        Assert.Equal(ClipboardSyncMode.Off, eval.EffectiveMode);
        Assert.Contains("ClipboardAgent", eval.Reason);
    }

    [Fact]
    public void Evaluate_BlocksLockedScreen_Sensitive_And_CloudExcluded()
    {
        Assert.False(ClipboardPrivacyPolicy.Evaluate("textAndImages", true, true, false, false).Allowed);
        Assert.False(ClipboardPrivacyPolicy.Evaluate("textAndImages", true, false, false, true).Allowed);
        Assert.False(ClipboardPrivacyPolicy.Evaluate("textAndImages", true, false, false, false, isCloudSyncDisallowed: true).Allowed);
        Assert.False(ClipboardPrivacyPolicy.Evaluate("textOnly", true, false, true, false).Allowed);
        Assert.True(ClipboardPrivacyPolicy.Evaluate("textOnly", true, false, false, false).Allowed);
        Assert.True(ClipboardPrivacyPolicy.Evaluate("textAndImages", true, false, true, false).Allowed);
    }
}
