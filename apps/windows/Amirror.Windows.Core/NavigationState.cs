namespace Amirror.Windows.Core;

public sealed record LaunchOptions(
    NavSection InitialSection,
    bool OpenInspector,
    string? ThemeOverride,
    bool EnableSettingsToggles,
    double? WindowDipWidth,
    double? WindowDipHeight,
    string? ScreenshotOutputPath,
    int ScreenshotDelayMs,
    string? PreviewAdbDevicesFile,
    string? PreviewH264File = null);

/// <summary>
/// Manages navigation history, Inspector toggle, search filter, and deterministic CLI launch flags.
/// </summary>
public sealed class NavigationState
{
    private readonly Stack<NavSection> _backStack = new();

    public NavSection CurrentSection { get; private set; } = NavSection.Devices;
    public bool IsInspectorOpen { get; set; } = true;
    public string SearchQuery { get; set; } = string.Empty;
    public bool CanGoBack => _backStack.Count > 0;

    public bool Navigate(NavSection target, bool recordHistory = true)
    {
        if (target == CurrentSection)
        {
            return false;
        }

        if (recordHistory)
        {
            _backStack.Push(CurrentSection);
        }
        CurrentSection = target;
        return true;
    }

    public NavSection? GoBack()
    {
        if (_backStack.Count == 0)
        {
            return null;
        }

        CurrentSection = _backStack.Pop();
        return CurrentSection;
    }

    public static LaunchOptions ParseLaunchArgs(IReadOnlyList<string> args)
    {
        if (args.Count > 0 && AmirrorCoreSession.TryOpen(out var session, out _, profilePath: null) && session is not null)
        {
            using (session) return session.ParseLaunchOptions(args);
        }
        return new LaunchOptions(NavSection.Devices, true, null, false, null, null, null, 900, null, null);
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
