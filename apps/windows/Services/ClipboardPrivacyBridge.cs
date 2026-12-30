using Amirror.Windows.Core;
using Windows.ApplicationModel.DataTransfer;

namespace Amirror.Windows.Services;

/// <summary>
/// Bridges Windows clipboard privacy metadata (`CanIncludeInHistory` / monitor exclusion)
/// onto `ClipboardPrivacyPolicy` before reading payload bytes.
/// </summary>
public sealed class ClipboardPrivacyBridge
{
    public bool IsAgentActive { get; set; }
    public bool IsSessionLocked { get; set; }

    public ClipboardPrivacyEvaluation EvaluateCurrentClipboard(string configuredMode, bool isImage, bool isAutoSync = true)
    {
        var excluded = false;
        var cloudDisallowed = false;

        try
        {
            var content = Clipboard.GetContent();
            var props = content.Properties;
            if (props.TryGetValue("CanIncludeInClipboardHistory", out var canHistory) && canHistory is bool h && !h)
            {
                excluded = true;
            }
            if (props.TryGetValue("CanUploadToCloudClipboard", out var canCloud) && canCloud is bool c && !c)
            {
                cloudDisallowed = true;
            }
            if (props.TryGetValue("ExcludeClipboardContentFromMonitorProcessing", out var excl) && excl is bool e && e)
            {
                excluded = true;
            }
        }
        catch
        {
            // If clipboard metadata cannot be read cleanly, fail closed.
            excluded = true;
        }

        return ClipboardPrivacyPolicy.Evaluate(
            configuredMode,
            IsAgentActive,
            IsSessionLocked,
            isImage,
            excluded,
            cloudDisallowed,
            isAutoSync);
    }

    public void PushPrivacyToCore(AmirrorCoreSession? core, string configuredMode)
    {
        if (core is null)
        {
            return;
        }

        var mode = IsAgentActive
            ? (uint)ClipboardPrivacyPolicy.ToModeEnum(configuredMode)
            : 0u;
        _ = core.SetClipboardPrivacy(mode, IsSessionLocked);
    }
}
