namespace Amirror.Windows.Core;

public sealed record LaunchOptions(
    NavSection InitialSection, bool OpenInspector, string? ThemeOverride, bool EnableSettingsToggles,
    double? WindowDipWidth, double? WindowDipHeight, string? ScreenshotOutputPath, int ScreenshotDelayMs,
    string? PreviewAdbDevicesFile, string? PreviewH264File = null);

/// <summary>Manages navigation history, Inspector toggle, search filter, and CLI launch flags.</summary>
public sealed class NavigationState
{
    private readonly Stack<NavSection> _backStack = new();
    public NavSection CurrentSection { get; private set; } = NavSection.Devices;
    public bool IsInspectorOpen { get; set; } = true;
    public string SearchQuery { get; set; } = string.Empty;
    public bool CanGoBack => _backStack.Count > 0;

    public bool Navigate(NavSection target, bool recordHistory = true)
    {
        if (target == CurrentSection) return false;
        if (recordHistory) _backStack.Push(CurrentSection);
        CurrentSection = target;
        return true;
    }

    public NavSection? GoBack() => _backStack.Count == 0 ? null : (CurrentSection = _backStack.Pop());

    public static LaunchOptions ParseLaunchArgs(IReadOnlyList<string> args)
    {
        if (args.Count > 0 && AmirrorCoreSession.TryOpen(out var session, out _, profilePath: null) && session is not null)
        {
            using (session) { try { return session.ParseLaunchOptions(args); } catch { } }
        }
        NavSection sec = NavSection.Devices; bool insp = true, demo = false;
        string? theme = null, shot = null, devFile = null, h264File = null;
        double? w = null, h = null; int delay = 900;
        for (int i = 0; i < args.Count; i++)
        {
            var a = args[i].ToLowerInvariant();
            if (a == "--demo-toggles-on") demo = true;
            else if (i + 1 >= args.Count) continue;
            else if (a == "--section") sec = SectionFromName(args[++i]);
            else if (a == "--inspector") insp = !args[++i].Equals("off", StringComparison.OrdinalIgnoreCase);
            else if (a == "--theme") theme = args[++i];
            else if (a == "--width") { if (double.TryParse(args[++i], System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var pw) && pw >= 640 && double.IsFinite(pw)) w = pw; }
            else if (a == "--height") { if (double.TryParse(args[++i], System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var ph) && ph >= 480 && double.IsFinite(ph)) h = ph; }
            else if (a == "--screenshot") shot = args[++i];
            else if (a == "--screenshot-delay-ms") { if (int.TryParse(args[++i], out var pd) && pd >= 100) delay = pd; }
            else if (a == "--preview-adb-devices-file") devFile = args[++i];
            else if (a == "--preview-h264-file") h264File = args[++i];
        }
        return new LaunchOptions(sec, insp, theme, demo, w, h, shot, delay, devFile, h264File);
    }

    internal static NavSection SectionFromName(string? raw) => raw?.Trim().ToLowerInvariant() switch
    {
        "apps" => NavSection.Apps,
        "files" => NavSection.Files,
        "settings" => NavSection.Settings,
        "help" => NavSection.Help,
        _ => NavSection.Devices,
    };

    public static NavSection ParseSection(string? raw) => SectionFromName(raw);
}
