using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;

namespace Amirror.Windows.Services;

/// <summary>
/// Wraps `Microsoft.Windows.AppNotifications.AppNotificationManager` with privacy-safe bodies
/// matching `BridgeProvider` v2 ("Open the device to view it."). Safe when unpackaged COM toast
/// registration is unavailable (e.g. non-interactive sandbox or headless SSH session).
/// </summary>
public sealed class NotificationBridge
{
    public const string PrivacySafeBody = "Open the device to view it.";

    public bool IsRegistered { get; private set; }
    public string StatusSummary { get; private set; } = "Not registered";

    public void TryRegister()
    {
        try
        {
            var manager = AppNotificationManager.Default;
            manager.NotificationInvoked += OnNotificationInvoked;
            manager.Register();
            IsRegistered = true;
            StatusSummary = "AppNotificationManager ready";
        }
        catch (Exception ex)
        {
            IsRegistered = false;
            StatusSummary = $"Toast unavailable in current runtime ({ex.GetType().Name})";
        }
    }

    public bool TryShowPrivacySafeAlert(string appLabel)
    {
        if (!IsRegistered)
        {
            return false;
        }

        try
        {
            var notification = new AppNotificationBuilder()
                .AddText(string.IsNullOrWhiteSpace(appLabel) ? "amirror" : appLabel)
                .AddText(PrivacySafeBody)
                .BuildNotification();
            AppNotificationManager.Default.Show(notification);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static void OnNotificationInvoked(AppNotificationManager sender, AppNotificationActivatedEventArgs args)
    {
        System.Diagnostics.Debug.WriteLine($"Toast invoked: {args.Argument}");
    }
}
