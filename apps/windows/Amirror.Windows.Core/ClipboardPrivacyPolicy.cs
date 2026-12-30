namespace Amirror.Windows.Core;

public enum ClipboardSyncMode : uint
{
    Off = 0,
    TextOnly = 1,
    TextAndImages = 2,
}

public sealed record ClipboardPrivacyEvaluation(bool Allowed, ClipboardSyncMode EffectiveMode, string Reason);

/// <summary>
/// Mirrors `amirror-clipboard::ClipboardPrivacyPolicy` rules on Windows before payload bytes are read.
/// Defaults to fail-closed whenever `clipboardAgentActive` is false for auto-sync.
/// </summary>
public static class ClipboardPrivacyPolicy
{
    public const string AgentAbsentWarning =
        "ClipboardAgent not active — stock scrcpy carries no IS_SENSITIVE metadata, so auto-sync stays paused for privacy.";

    public static string NormalizeMode(string? raw) => raw switch
    {
        "text_and_images" or "textAndImages" => "textAndImages",
        "text_only" or "textOnly" => "textOnly",
        "off" => "off",
        _ => "off",
    };

    public static ClipboardSyncMode ToModeEnum(string? raw) => NormalizeMode(raw) switch
    {
        "textOnly" => ClipboardSyncMode.TextOnly,
        "textAndImages" => ClipboardSyncMode.TextAndImages,
        _ => ClipboardSyncMode.Off,
    };

    public static string DisplayLabel(string? raw) => NormalizeMode(raw) switch
    {
        "textOnly" => "Text Only",
        "textAndImages" => "Text & Images",
        _ => "Off",
    };

    public static ClipboardPrivacyEvaluation Evaluate(
        string? configuredMode,
        bool clipboardAgentActive,
        bool isScreenLocked,
        bool isImage,
        bool isSensitiveOrExcludedFromHistory,
        bool isCloudSyncDisallowed = false,
        bool isAutoSync = true)
    {
        var mode = ToModeEnum(configuredMode);
        if (mode == ClipboardSyncMode.Off)
        {
            return new ClipboardPrivacyEvaluation(false, ClipboardSyncMode.Off, "Clipboard sync is off.");
        }

        if (isAutoSync && !clipboardAgentActive)
        {
            return new ClipboardPrivacyEvaluation(false, ClipboardSyncMode.Off, AgentAbsentWarning);
        }

        if (isScreenLocked)
        {
            return new ClipboardPrivacyEvaluation(false, ClipboardSyncMode.Off, "Paused while Windows session is locked.");
        }

        if (isSensitiveOrExcludedFromHistory || isCloudSyncDisallowed)
        {
            return new ClipboardPrivacyEvaluation(false, mode, "Blocked concealed or history-excluded clipboard item.");
        }

        if (isImage && mode != ClipboardSyncMode.TextAndImages)
        {
            return new ClipboardPrivacyEvaluation(false, mode, "Image sync requires Text & Images mode.");
        }

        return new ClipboardPrivacyEvaluation(true, mode, "Privacy gate passed.");
    }
}
