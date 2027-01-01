using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;

namespace Amirror.Windows.Core;

public static partial class DiagnosticsFormatter
{
    public static string ArchLabel => RuntimeInformation.ProcessArchitecture switch
    {
        Architecture.X64 => "x64",
        Architecture.Arm64 => "ARM64",
        var other => other.ToString().ToUpperInvariant(),
    };

    public static string AppVersionLabel(Assembly? assembly = null)
    {
        var asm = assembly ?? typeof(DiagnosticsFormatter).Assembly;
        var info = asm.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        if (!string.IsNullOrWhiteSpace(info))
        {
            var plus = info.IndexOf('+');
            return plus > 0 ? info[..plus] : info;
        }
        return asm.GetName().Version?.ToString(3) ?? "unknown";
    }

    public static string Redact(string input, IEnumerable<string>? knownSerials = null)
    {
        if (string.IsNullOrEmpty(input)) return string.Empty;
        var text = input;
        if (knownSerials is not null)
        {
            foreach (var serial in knownSerials)
            {
                if (!string.IsNullOrEmpty(serial) && serial.Length >= 4)
                {
                    text = text.Replace(serial, "<serial>", StringComparison.Ordinal);
                }
            }
        }
        text = PairingUrlRegex().Replace(text, "amirror://pair?<redacted>");
        text = SecretKvRegex().Replace(text, "$1=<redacted>");
        text = UserPathRegex().Replace(text, @"C:\Users\<user>\");
        text = Ipv4Regex().Replace(text, "<ip>");
        text = Ipv6Regex().Replace(text, "<ipv6>");
        text = LongHexRegex().Replace(text, "<hex>");
        return text;
    }

    public static string BuildReport(
        string versionLabel,
        string coreStatus,
        string codecStatus,
        string audioStatus,
        IReadOnlyList<AndroidDeviceRow> devices,
        bool sessionActive,
        string videoQuality,
        int targetFps,
        bool audioEnabled,
        string clipboardMode,
        bool directHid)
    {
        var online = devices.Count(d => d.Online);
        var unauth = devices.Count(d => d.Unauthorized);
        var usb = devices.Count(d => d.TransportLabel == "USB");
        var wifi = devices.Count(d => d.TransportLabel == "Wi-Fi");
        var serials = devices
            .SelectMany(d => new[] { d.Serial, d.HardwareSerial ?? string.Empty })
            .Where(s => !string.IsNullOrEmpty(s))
            .ToArray();
        var lines = new[]
        {
            "aMirror Diagnostics (Redacted)",
            $"Generated: {DateTimeOffset.UtcNow:O}",
            $"App Version: {versionLabel}",
            $"OS: {RuntimeInformation.OSDescription} ({ArchLabel})",
            $"Engine: {Redact(coreStatus, serials)}",
            $"Video: {Redact(codecStatus, serials)}",
            $"Audio: {Redact(audioStatus, serials)}",
            $"Devices: total={devices.Count} online={online} unauthorized={unauth} usb={usb} wifi={wifi}",
            $"Session: {(sessionActive ? "active" : "idle")}",
            $"Settings: quality={videoQuality} fps={targetFps} audio={audioEnabled} clipboard={clipboardMode} direct_hid={directHid}",
        };
        return Redact(string.Join(Environment.NewLine, lines), serials) + Environment.NewLine;
    }

    [GeneratedRegex(@"amirror://pair\?[^\s""']+", RegexOptions.IgnoreCase)]
    private static partial Regex PairingUrlRegex();

    [GeneratedRegex(@"(token|pin|secret|password|key)=[^\s&""']+", RegexOptions.IgnoreCase)]
    private static partial Regex SecretKvRegex();

    [GeneratedRegex(@"[A-Za-z]:\\Users\\[^\\\s""']+\\", RegexOptions.IgnoreCase)]
    private static partial Regex UserPathRegex();

    [GeneratedRegex(@"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?\b")]
    private static partial Regex Ipv4Regex();

    [GeneratedRegex(@"\b(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{1,4}\b|\b(?:[0-9a-fA-F]{1,4}:){1,7}:[0-9a-fA-F:]+\b|::[0-9a-fA-F:]+\b")]
    private static partial Regex Ipv6Regex();

    [GeneratedRegex(@"\b[0-9a-fA-F]{24,}\b")]
    private static partial Regex LongHexRegex();
}
