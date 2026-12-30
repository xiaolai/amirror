using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace Amirror.Windows;

public partial class App : Application
{
    private const string InstanceKey = "local.adbmirror.windows";
    private MainWindow? _window;

    public static AppViewModel ViewModel { get; } = new();
    public static NotificationBridge Notifications { get; } = new();
    public static LaunchOptions LaunchOptions { get; private set; } =
        NavigationState.ParseLaunchArgs([]);

    public App()
    {
        InitializeComponent();
        CoreInterop.EnsureResolverInstalled();
        UnhandledException += OnAppUnhandledException;
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var rawArgs = Environment.GetCommandLineArgs().Skip(1).ToArray();
        LaunchOptions = NavigationState.ParseLaunchArgs(rawArgs);

        // Allow isolated screenshot capture instances only when explicitly requested via --screenshot.
        if (string.IsNullOrWhiteSpace(LaunchOptions.ScreenshotOutputPath))
        {
            var primary = AppInstance.FindOrRegisterForKey(InstanceKey);
            if (!primary.IsCurrent)
            {
                var activationArgs = AppInstance.GetCurrent().GetActivatedEventArgs();
                _ = primary.RedirectActivationToAsync(activationArgs);
                Exit();
                return;
            }
            primary.Activated += OnPrimaryInstanceActivated;
        }

        Notifications.TryRegister();
        ViewModel.Initialize(LaunchOptions);

        _window = new MainWindow(ViewModel, LaunchOptions);
        _window.Activate();
    }

    private void OnPrimaryInstanceActivated(object? sender, AppActivationArguments e)
    {
        LaunchOptions? forwarded = null;
        if (e.Data is global::Windows.ApplicationModel.Activation.ILaunchActivatedEventArgs launchArgs &&
            !string.IsNullOrWhiteSpace(launchArgs.Arguments))
        {
            var tokens = launchArgs.Arguments.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            forwarded = NavigationState.ParseLaunchArgs(tokens);
        }

        _window?.DispatcherQueue.TryEnqueue(() =>
        {
            if (forwarded is not null)
            {
                _window?.ApplyForwardedLaunchArgs(forwarded);
            }
            _window?.Activate();
        });
    }

    private static void OnAppUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        System.Diagnostics.Debug.WriteLine($"Unhandled WinUI exception: {e.Message}");
    }
}
