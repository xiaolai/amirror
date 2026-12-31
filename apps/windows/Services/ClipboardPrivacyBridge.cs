using System.Runtime.InteropServices;
using Amirror.Windows.Core;
using Windows.ApplicationModel.DataTransfer;

namespace Amirror.Windows.Services;

/// <summary>
/// Thin Win32 `AddClipboardFormatListener` adapter forwarding clipboard privacy decisions
/// strictly to Rust `ClipboardCoordinator` (`clip_privacy_check` / `clipboard_set_capability`).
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
        if (_hwnd == IntPtr.Zero) return;
        try { RemoveClipboardFormatListener(_hwnd); } catch { }
        _hwnd = IntPtr.Zero;
    }

    private (bool Excluded, bool Allowed) EvaluateViaCore(AmirrorCoreSession? core, DataPackageView? content, string configuredMode, bool isImage, bool isAutoSync)
    {
        if (core is null || ClipboardModes.Normalize(configuredMode) == "off") { LastPrivacyVerdict = "Clipboard sync is off."; return (false, false); }
        if (isAutoSync && !IsAgentActive) { LastPrivacyVerdict = ClipboardModes.AgentAbsentWarning; return (false, false); }
        var excluded = content is null;
        if (content is not null)
        {
            try
            {
                var props = content.Properties;
                if ((props.TryGetValue("CanIncludeInClipboardHistory", out var h) && h is bool hb && !hb)
                    || (props.TryGetValue("CanUploadToCloudClipboard", out var c) && c is bool cb && !cb)
                    || (props.TryGetValue("ExcludeClipboardContentFromMonitorProcessing", out var e) && e is bool eb && eb))
                {
                    excluded = true;
                }
            }
            catch { excluded = true; }
        }
        var allowed = core.CheckClipboardPrivacy(configuredMode, isImage ? ["image/png"] : ["text/plain"], IsSessionLocked, excluded, isImage);
        LastPrivacyVerdict = allowed ? "Privacy gate passed." : "Blocked by clipboard privacy policy.";
        return (excluded, allowed);
    }

    public async Task OnClipboardUpdateAsync(AmirrorCoreSession? core, string configuredMode)
    {
        if (core is null || core.SessionId == 0) return;
        try
        {
            var content = Clipboard.GetContent();
            var isImage = !content.Contains(StandardDataFormats.Text) && content.Contains(StandardDataFormats.Bitmap);
            var (_, allowed) = EvaluateViaCore(core, content, configuredMode, isImage, isAutoSync: true);
            if (!allowed || isImage) return;
            if (content.Contains(StandardDataFormats.Text))
            {
                var text = await content.GetTextAsync();
                if (!string.IsNullOrEmpty(text)) core.SetClipboard(++_seq, paste: false, text);
            }
        }
        catch { /* Fail closed on clipboard read error. */ }
    }

    public void PushPrivacyToCore(AmirrorCoreSession? core, string configuredMode)
    {
        if (core is null) return;
        var mode = IsAgentActive ? ClipboardModes.Code(configuredMode) : 0u;
        core.ClipboardSetCapability(Spina.Generated.AmirrorClipboardSlice.CapReadAlways, IsAgentActive ? configuredMode : "off", true, IsSessionLocked);
        _ = core.SetClipboardPrivacy(mode, IsSessionLocked);
    }

    public void Dispose() => DetachListener();
}
