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
        var section = NavSection.Devices;
        var inspector = true;
        string? theme = null;
        var enableToggles = false;
        double? width = null;
        double? height = null;
        string? screenshotPath = null;
        var delayMs = 900;
        string? previewDevicesFile = null;
        string? previewH264File = null;

        for (var i = 0; i < args.Count; i++)
        {
            var arg = args[i];
            if (string.Equals(arg, "--section", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                section = ParseSection(args[++i]);
            }
            else if (string.Equals(arg, "--inspector", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                inspector = !string.Equals(args[++i], "off", StringComparison.OrdinalIgnoreCase);
            }
            else if (string.Equals(arg, "--theme", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                theme = args[++i];
            }
            else if (string.Equals(arg, "--demo-toggles-on", StringComparison.OrdinalIgnoreCase))
            {
                enableToggles = true;
            }
            else if (string.Equals(arg, "--width", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count &&
                     double.TryParse(args[++i], out var w) && w >= 640)
            {
                width = w;
            }
            else if (string.Equals(arg, "--height", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count &&
                     double.TryParse(args[++i], out var h) && h >= 480)
            {
                height = h;
            }
            else if (string.Equals(arg, "--screenshot", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                screenshotPath = args[++i];
            }
            else if (string.Equals(arg, "--screenshot-delay-ms", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count &&
                     int.TryParse(args[++i], out var d) && d >= 100)
            {
                delayMs = d;
            }
            else if (string.Equals(arg, "--preview-adb-devices-file", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                previewDevicesFile = args[++i];
            }
            else if (string.Equals(arg, "--preview-h264-file", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                previewH264File = args[++i];
            }
        }

        return new LaunchOptions(section, inspector, theme, enableToggles, width, height, screenshotPath, delayMs, previewDevicesFile, previewH264File);
    }

    public static NavSection ParseSection(string? raw) => raw?.Trim().ToLowerInvariant() switch
    {
        "apps" => NavSection.Apps,
        "files" => NavSection.Files,
        "settings" => NavSection.Settings,
        "help" => NavSection.Help,
        _ => NavSection.Devices,
    };
}
