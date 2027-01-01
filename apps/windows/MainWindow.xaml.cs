using System.Runtime.InteropServices;
using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Amirror.Windows.Views;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace Amirror.Windows;

public sealed partial class MainWindow : Window
{
    public AppViewModel ViewModel { get; }
    private readonly LaunchOptions _launchOptions;
    private readonly HwndMessageHook _hwndHook = new();
    private readonly TrayIconBridge _trayIcon;
    private bool _suppressNavEvent;
    private bool _exitingExplicitly;

    public MainWindow(AppViewModel viewModel, LaunchOptions launchOptions)
    {
        ViewModel = viewModel;
        _launchOptions = launchOptions;

        InitializeComponent();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        AppTitleBar.Subtitle = $"Windows {(RuntimeInformation.ProcessArchitecture == Architecture.X64 ? "x64" : RuntimeInformation.ProcessArchitecture.ToString().ToUpperInvariant())}";

        ApplyRequestedTheme(launchOptions.ThemeOverride, launchOptions.ScreenshotOutputPath);

        var dipW = launchOptions.WindowDipWidth ?? 1220;
        var dipH = launchOptions.WindowDipHeight ?? 780;
        DisplayInterop.SizeWindowInDips(this, dipW, dipH);

        _trayIcon = new TrayIconBridge(
            onShow: () => DispatcherQueue.TryEnqueue(() =>
            {
                AppWindow.Show();
                Activate();
            }),
            onQuit: () => DispatcherQueue.TryEnqueue(() =>
            {
                _exitingExplicitly = true;
                Close();
            }));

        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        if (hwnd != IntPtr.Zero)
        {
            _hwndHook.Attach(hwnd, HandleWin32Message);
            var attached = ViewModel.ClipboardBridge.AttachListener(hwnd);
            ViewModel.SetClipboardListenerStatus(attached, ViewModel.ClipboardBridge.LastPrivacyVerdict);
            if (string.IsNullOrWhiteSpace(launchOptions.ScreenshotOutputPath))
            {
                _trayIcon.Attach(hwnd, "aMirror");
                _trayIcon.UpdateStatus(ViewModel.StatusMessage);
            }
        }

        ViewModel.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(AppViewModel.StatusMessage))
            {
                _trayIcon.UpdateStatus(ViewModel.StatusMessage);
            }
        };

        AppWindow.Closing += (_, args) =>
        {
            if (!_exitingExplicitly &&
                string.IsNullOrWhiteSpace(_launchOptions.ScreenshotOutputPath) &&
                ViewModel.KeepRunningInTray &&
                _trayIcon.IsActive)
            {
                args.Cancel = true;
                AppWindow.Hide();
            }
        };

        InspectorPanel.Visibility = ViewModel.IsInspectorOpen ? Visibility.Visible : Visibility.Collapsed;
        ViewModel.RequestNavigateDevices = () => DispatcherQueue.TryEnqueue(() => NavigateTo(NavSection.Devices));
        NavigateTo(launchOptions.InitialSection, recordHistory: false);

        Closed += (_, _) =>
        {
            _trayIcon.Dispose();
            ViewModel.ClipboardBridge.DetachListener();
            _hwndHook.Dispose();
            _ = Task.Run(ViewModel.Dispose);
        };

        if (!string.IsNullOrWhiteSpace(launchOptions.ScreenshotOutputPath))
        {
            ScheduleScreenshotAndExit(launchOptions.ScreenshotOutputPath, launchOptions.ScreenshotDelayMs);
        }
    }

    private bool HandleWin32Message(uint msg, IntPtr wParam, IntPtr lParam)
    {
        if (msg == ClipboardPrivacyBridge.WM_CLIPBOARDUPDATE && !ViewModel.IsCameraMode)
        {
            _ = ViewModel.ClipboardBridge.OnClipboardUpdateAsync(ViewModel.CoreSession, ViewModel.ClipboardSyncMode);
            return true;
        }
        if (msg == HwndMessageHook.WM_IME_COMPOSITION &&
            ViewModel.IsMirrorSessionActive &&
            ViewModel.IsMirrorSurfaceFocused)
        {
            var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            var committed = HwndMessageHook.TryReadImeResultString(hwnd, lParam);
            if (!string.IsNullOrEmpty(committed))
            {
                DispatcherQueue.TryEnqueue(() => ViewModel.SendTextCommit(committed));
                return true;
            }
        }
        return _trayIcon.HandleWindowMessage(msg, lParam);
    }

    private void ApplyRequestedTheme(string? themeOverride, string? screenshotOutputPath = null)
    {
        if (string.IsNullOrWhiteSpace(themeOverride)) return;

        var normalized = themeOverride.Trim().ToLowerInvariant();
        var isHighContrast = false;
        if (normalized is "highcontrast" or "hc")
        {
            var a11y = new global::Windows.UI.ViewManagement.AccessibilitySettings();
            isHighContrast = a11y.HighContrast;
            if (!isHighContrast)
            {
                if (!string.IsNullOrWhiteSpace(screenshotOutputPath))
                {
                    Console.Error.WriteLine("ERROR: --theme highcontrast/hc with --screenshot requires OS High Contrast mode to be enabled.");
                    Console.Error.Flush();
                    Environment.Exit(2);
                }
                Console.Error.WriteLine("WARN: OS High Contrast mode is off; falling back to Dark theme (not OS High Contrast proof).");
                ViewModel.StatusMessage = "Dark theme fallback (OS High Contrast is off)";
            }
        }
        var isDark = normalized is "dark" or "highcontrast" or "hc";
        var elementTheme = isDark ? ElementTheme.Dark : ElementTheme.Light;
        RootGrid.RequestedTheme = elementTheme;
        AppTitleBar.RequestedTheme = elementTheme;

        var themeKey = isHighContrast ? "HighContrast" : (isDark ? "Dark" : "Light");
        var tb = AppWindow.TitleBar;
        if (Microsoft.UI.Windowing.AppWindowTitleBar.IsCustomizationSupported())
        {
            tb.PreferredTheme = isDark
                ? Microsoft.UI.Windowing.TitleBarTheme.Dark
                : Microsoft.UI.Windowing.TitleBarTheme.Light;
        }
        var surfaceColor = isHighContrast ? null : ResolveThemeBrushColor(themeKey, "AmirrorColorSurface");
        AppTitleBar.Background = surfaceColor is { } titleBg ? new SolidColorBrush(titleBg) : null;
        tb.BackgroundColor = surfaceColor;
        tb.InactiveBackgroundColor = surfaceColor;
        if (isHighContrast)
        {
            tb.ButtonForegroundColor = ResolveThemeBrushColor(themeKey, "DSTitleBarButtonForegroundBrush");
            tb.ButtonInactiveForegroundColor = ResolveThemeBrushColor(themeKey, "DSTitleBarButtonInactiveForegroundBrush");
            tb.ButtonHoverForegroundColor = ResolveThemeBrushColor(themeKey, "DSTitleBarButtonHoverForegroundBrush");
            tb.ButtonHoverBackgroundColor = ResolveThemeBrushColor(themeKey, "DSTitleBarButtonHoverBackgroundBrush");
        }
        else
        {
            tb.ButtonForegroundColor = ResolveThemeBrushColor(themeKey, "AmirrorColorTitleBarButtonForeground");
            tb.ButtonInactiveForegroundColor = ResolveThemeBrushColor(themeKey, "AmirrorColorTitleBarButtonInactiveForeground");
            tb.ButtonHoverForegroundColor = ResolveThemeBrushColor(themeKey, "AmirrorColorTitleBarButtonHoverForeground");
            var hoverBgBase = ResolveThemeBrushColor(themeKey, "AmirrorColorTitleBarButtonHoverBackground");
            tb.ButtonHoverBackgroundColor = hoverBgBase is { } c
                ? global::Windows.UI.Color.FromArgb(isDark ? (byte)0x20 : (byte)0x18, c.R, c.G, c.B)
                : null;
        }
        tb.ButtonBackgroundColor = ResolveThemeBrushColor(themeKey, "DSTitleBarButtonBackgroundBrush");
        tb.ButtonInactiveBackgroundColor = ResolveThemeBrushColor(themeKey, "DSTitleBarButtonInactiveBackgroundBrush");
    }

    private static global::Windows.UI.Color? ResolveThemeBrushColor(string themeKey, string resourceKey)
    {
        return FindThemeBrushColor(Application.Current.Resources, themeKey, resourceKey);
    }

    private static global::Windows.UI.Color? FindThemeBrushColor(ResourceDictionary dict, string themeKey, string resourceKey)
    {
        if (dict.ThemeDictionaries.TryGetValue(themeKey, out var themeObj) &&
            themeObj is ResourceDictionary themeDict &&
            themeDict.TryGetValue(resourceKey, out var value))
        {
            if (value is global::Windows.UI.Color directColor)
            {
                return directColor;
            }
            if (value is SolidColorBrush brush)
            {
                return brush.Color;
            }
        }

        foreach (var merged in dict.MergedDictionaries)
        {
            var found = FindThemeBrushColor(merged, themeKey, resourceKey);
            if (found is not null)
            {
                return found;
            }
        }

        return null;
    }

    private void NavigateTo(NavSection section, bool recordHistory = true)
    {
        ViewModel.Navigation.Navigate(section, recordHistory);

        _suppressNavEvent = true;
        NavView.SelectedItem = section switch
        {
            NavSection.Apps => NavAppsItem,
            NavSection.Files => NavFilesItem,
            NavSection.Help => NavHelpItem,
            NavSection.Settings => NavSettingsItem,
            _ => NavDevicesItem,
        };
        _suppressNavEvent = false;

        var pageType = section switch
        {
            NavSection.Apps => typeof(AppsPage),
            NavSection.Files => typeof(FilesPage),
            NavSection.Settings => typeof(SettingsPage),
            NavSection.Help => typeof(HelpPage),
            _ => typeof(DevicesPage),
        };
        if (ContentFrame.CurrentSourcePageType != pageType)
        {
            ContentFrame.Navigate(pageType, ViewModel);
            if (!recordHistory)
            {
                ContentFrame.BackStack.Clear();
            }
        }

        ViewModel.SyncNavFlags();
    }

    public void ApplyForwardedLaunchArgs(LaunchOptions forwarded)
    {
        ApplyRequestedTheme(forwarded.ThemeOverride);
        ViewModel.Navigation.IsInspectorOpen = forwarded.OpenInspector;
        InspectorPanel.Visibility = forwarded.OpenInspector ? Visibility.Visible : Visibility.Collapsed;
        NavigateTo(forwarded.InitialSection, recordHistory: true);
    }

    private void NavView_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (_suppressNavEvent) return;

        var tag = (args.SelectedItem as NavigationViewItem)?.Tag?.ToString();
        if (string.Equals(tag, "inspector", StringComparison.OrdinalIgnoreCase))
        {
            return;
        }
        NavigateTo(NavigationState.ParseSection(tag));
    }

    private void NavView_ItemInvoked(NavigationView sender, NavigationViewItemInvokedEventArgs args)
    {
        if (args.InvokedItemContainer is NavigationViewItem item &&
            string.Equals(item.Tag?.ToString(), "inspector", StringComparison.OrdinalIgnoreCase))
        {
            ToggleInspector();
        }
    }

    private void SearchBox_TextChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        if (args.Reason == AutoSuggestionBoxTextChangeReason.UserInput || args.Reason == AutoSuggestionBoxTextChangeReason.ProgrammaticChange)
        {
            ViewModel.SearchQuery = sender.Text;
        }
    }

    private void OnToggleInspectorAccelerator(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        ToggleInspector();
        args.Handled = true;
    }

    private void ToggleInspector()
    {
        ViewModel.Navigation.IsInspectorOpen = !ViewModel.Navigation.IsInspectorOpen;
        ViewModel.SyncNavFlags();
        InspectorPanel.Visibility = ViewModel.IsInspectorOpen ? Visibility.Visible : Visibility.Collapsed;
    }

    private void AppTitleBar_BackRequested(TitleBar sender, object args)
    {
        var prev = ViewModel.Navigation.GoBack();
        if (prev is NavSection section)
        {
            _suppressNavEvent = true;
            NavView.SelectedItem = section switch
            {
                NavSection.Apps => NavAppsItem,
                NavSection.Files => NavFilesItem,
                NavSection.Help => NavHelpItem,
                NavSection.Settings => NavSettingsItem,
                _ => NavDevicesItem,
            };
            _suppressNavEvent = false;

            var pageType = section switch
            {
                NavSection.Apps => typeof(AppsPage),
                NavSection.Files => typeof(FilesPage),
                NavSection.Settings => typeof(SettingsPage),
                NavSection.Help => typeof(HelpPage),
                _ => typeof(DevicesPage),
            };
            ContentFrame.Navigate(pageType, ViewModel);
            ViewModel.SyncNavFlags();
        }
    }

    private void AppTitleBar_PaneToggleRequested(TitleBar sender, object args)
    {
        NavView.IsPaneOpen = !NavView.IsPaneOpen;
    }

    private void OnInspectorToggleClick(object sender, RoutedEventArgs e) => ToggleInspector();

    private void OnRefreshAccelerator(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        _ = ViewModel.RefreshDevicesAsync();
        args.Handled = true;
    }

    private void OnSearchAccelerator(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        SearchBox.Focus(FocusState.Programmatic);
        args.Handled = true;
    }

    private void OnBackAccelerator(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        AppTitleBar_BackRequested(AppTitleBar, EventArgs.Empty);
        args.Handled = true;
    }

    private void OnNavDevicesAccelerator(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        NavigateTo(NavSection.Devices);
        args.Handled = true;
    }

    private void OnNavAppsAccelerator(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (NavAppsItem.Visibility == Visibility.Visible) NavigateTo(NavSection.Apps);
        args.Handled = true;
    }

    private void OnNavFilesAccelerator(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        NavigateTo(NavSection.Files);
        args.Handled = true;
    }

    private void OnNavSettingsAccelerator(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        NavigateTo(NavSection.Settings);
        args.Handled = true;
    }

    private void ScheduleScreenshotAndExit(string outputPath, int delayMs)
    {
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds(delayMs);
        timer.IsRepeating = false;
        timer.Tick += (_, _) =>
        {
            var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            var ok = WindowCaptureHelper.CaptureWindowToPng(hwnd, outputPath);
            if (!ok)
            {
                Console.Error.WriteLine($"ERROR: Screenshot capture failed for '{outputPath}'.");
                Environment.ExitCode = 1;
            }
            Application.Current.Exit();
        };
        timer.Start();
    }
}
