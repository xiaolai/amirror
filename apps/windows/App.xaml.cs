using Amirror.Windows.Core;
using Amirror.Windows.Services;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace Amirror.Windows;

public partial class App : Application
{
    private const string InstanceKey = "local.adbmirror.windows";
    private MainWindow? _window;
    private readonly Queue<LaunchOptions> _pendingActivations = new();
    private readonly object _activationLock = new();

    public static AppViewModel ViewModel { get; } = new();
    public static NotificationBridge Notifications { get; } = new();
    public static IntPtr MainWindowHandle { get; private set; }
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
                try
                {
                    if (!primary.RedirectActivationToAsync(activationArgs).AsTask().Wait(TimeSpan.FromSeconds(5)))
                    {
                        System.Diagnostics.Debug.WriteLine("Activation redirect timed out after 5s.");
                    }
                }
                catch (Exception ex)
                {
                    System.Diagnostics.Debug.WriteLine($"Activation redirect failed: {ex.Message}");
                }
                Exit();
                return;
            }
            primary.Activated += OnPrimaryInstanceActivated;
        }

        Notifications.TryRegister();
        ViewModel.Initialize(LaunchOptions);

        var window = new MainWindow(ViewModel, LaunchOptions);
        MainWindowHandle = WinRT.Interop.WindowNative.GetWindowHandle(window);
        List<LaunchOptions> buffered;
        lock (_activationLock)
        {
            _window = window;
            buffered = [.. _pendingActivations];
            _pendingActivations.Clear();
        }
        window.Activate();
        foreach (var pending in buffered)
        {
            window.ApplyForwardedLaunchArgs(pending);
        }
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

        MainWindow? win;
        lock (_activationLock)
        {
            win = _window;
            if (win is null)
            {
                if (forwarded is not null)
                {
                    _pendingActivations.Enqueue(forwarded);
                }
                return;
            }
        }

        win.DispatcherQueue.TryEnqueue(() =>
        {
            if (forwarded is not null)
            {
                win.ApplyForwardedLaunchArgs(forwarded);
            }
            win.Activate();
        });
    }

    private static void OnAppUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        System.Diagnostics.Debug.WriteLine($"Unhandled WinUI exception: {e.Message}");
    }
}
