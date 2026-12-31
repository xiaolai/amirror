namespace Amirror.Windows.Core;

public enum WirelessAdbConnectStatus
{
    Connected,
    Unauthorized,
    Failed,
}

/// <summary>
/// Thin pass-through wrappers delegating Wi-Fi ADB validation to Rust `amirror_core`.
/// Output classification for `connect`/`pair` runs inside Rust (`adb_wifi_connect`/`adb_wifi_pair`).
/// </summary>
public static class WirelessAdbValidator
{
    public const int DefaultConnectPort = 5555;
    public const string UnauthorizedBannerMessage =
        "Device detected (unauthorized) \u2014 tap Allow USB debugging on your phone, then click Refresh.";

    public static bool TryNormalizeEndpoint(
        AmirrorCoreSession core,
        string? input,
        int defaultPort,
        out string endpoint,
        out string error)
    {
        var (ok, normalized, err) = core.ValidateWifiAdbEndpoint(input ?? string.Empty, defaultPort);
        endpoint = ok ? normalized : string.Empty;
        error = ok ? string.Empty : (err ?? "Invalid endpoint.");
        return ok;
    }

    public static bool TryValidatePairingCode(
        AmirrorCoreSession core,
        string? input,
        out string code,
        out string error)
    {
        var (ok, normalized, err) = core.ValidatePairingCode(input ?? string.Empty);
        code = ok ? normalized : string.Empty;
        error = ok ? string.Empty : (err ?? "Invalid pairing code.");
        return ok;
    }
}
