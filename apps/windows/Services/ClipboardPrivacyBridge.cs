using System.Runtime.InteropServices;
using Amirror.Windows.Core;
using Windows.ApplicationModel.DataTransfer;

namespace Amirror.Windows.Services;

/// <summary>
/// Real Win32 `AddClipboardFormatListener` bridge enforcing `ClipboardPrivacyPolicy`
/// (`CanIncludeInClipboardHistory`, `CanUploadToCloudClipboard`, `ExcludeClipboardContentFromMonitorProcessing`)
/// before reading clipboard payload bytes.
/// </summary>
public sealed class ClipboardPrivacyBridge : IDisposable
{
    public const uint WM_CLIPBOARDUPDATE = 0x031D;

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AddClipboardFormatListener(IntPtr hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RemoveClipboardFormatListener(IntPtr hwnd);

    private IntPtr _hwnd;
    private ulong _seq;

    public bool IsAgentActive { get; set; }
    public bool IsSessionLocked { get; set; }
    public bool IsListenerAttached => _hwnd != IntPtr.Zero;
    public string LastPrivacyVerdict { get; private set; } = "Listener idle";

    public bool AttachListener(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return false;
        DetachListener();
        if (AddClipboardFormatListener(hwnd))
        {
            _hwnd = hwnd;
            LastPrivacyVerdict = "Clipboard listener active (privacy-filtered)";
            return true;
        }
        LastPrivacyVerdict = $"AddClipboardFormatListener failed (err {Marshal.GetLastWin32Error()})";
        return false;
    }

    public void DetachListener()
    {
        if (_hwnd != IntPtr.Zero)
        {
            try
            {
                RemoveClipboardFormatListener(_hwnd);
            }
            catch
            {
                // Ignore window teardown races.
            }
            _hwnd = IntPtr.Zero;
        }
    }

    public ClipboardPrivacyEvaluation EvaluateCurrentClipboard(string configuredMode, bool isImage, bool isAutoSync = true)
    {
        DataPackageView? content = null;
        try
        {
            content = Clipboard.GetContent();
        }
        catch
        {
            // Fall through with null snapshot -> fail closed inside EvaluateSnapshot.
        }
        return EvaluateSnapshot(content, configuredMode, isImage, isAutoSync);
    }

    public ClipboardPrivacyEvaluation EvaluateSnapshot(
        DataPackageView? content,
        string configuredMode,
        bool isImage,
        bool isAutoSync = true)
    {
        var excluded = false;
        var cloudDisallowed = false;

        if (content is null)
        {
            excluded = true;
        }
        else
        {
            try
            {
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
        }

        var eval = ClipboardPrivacyPolicy.Evaluate(
            configuredMode,
            IsAgentActive,
            IsSessionLocked,
            isImage,
            excluded,
            cloudDisallowed,
            isAutoSync);
        LastPrivacyVerdict = eval.Reason;
        return eval;
    }

    public async Task OnClipboardUpdateAsync(AmirrorCoreSession? core, string configuredMode)
    {
        if (core is null || core.SessionId == 0)
        {
            return;
        }

        try
        {
            // Capture a single DataPackageView snapshot for both privacy check and payload read (no TOCTOU race).
            var content = Clipboard.GetContent();
            var isImage = !content.Contains(StandardDataFormats.Text) && content.Contains(StandardDataFormats.Bitmap);
            var eval = EvaluateSnapshot(content, configuredMode, isImage, isAutoSync: true);
            if (!eval.Allowed || isImage)
            {
                return;
            }

            if (content.Contains(StandardDataFormats.Text))
            {
                var text = await content.GetTextAsync();
                if (!string.IsNullOrEmpty(text))
                {
                    core.SetClipboard(++_seq, paste: false, text);
                }
            }
        }
        catch
        {
            // Fail closed on clipboard read error.
        }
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

    public void Dispose() => DetachListener();
}
