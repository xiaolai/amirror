namespace Amirror.Windows.Core;

public enum WirelessAdbConnectStatus
{
    Connected,
    Unauthorized,
    Failed,
}

/// <summary>
/// Pure validation and output classification helpers for Wi-Fi ADB `connect` and Android 11+ `pair`.
/// Keeps argument construction safe against flag injection, whitespace/control chars, and shell metachars.
/// </summary>
public static class WirelessAdbValidator
{
    public const int DefaultConnectPort = 5555;
    public const string UnauthorizedBannerMessage =
        "Device detected (unauthorized) \u2014 tap Allow USB debugging on your phone, then click Refresh.";

    public static bool TryNormalizeEndpoint(string? input, int defaultPort, out string endpoint, out string error)
    {
        endpoint = string.Empty;
        error = string.Empty;

        if (defaultPort != 0 && (defaultPort < 1 || defaultPort > 65535))
        {
            error = "Default port must be between 1 and 65535.";
            return false;
        }

        var trimmed = (input ?? string.Empty).Trim();
        if (trimmed.Length == 0)
        {
            error = defaultPort == 0
                ? "Enter the pairing IP:port shown in Wireless debugging."
                : "Enter a device IP address or hostname.";
            return false;
        }

        if (trimmed.StartsWith('-'))
        {
            error = "Host must not start with '-'.";
            return false;
        }

        foreach (var ch in trimmed)
        {
            if (char.IsWhiteSpace(ch) || char.IsControl(ch))
            {
                error = "Endpoint must not contain whitespace or control characters.";
                return false;
            }
        }

        if (trimmed.StartsWith('['))
        {
            var closeIdx = trimmed.IndexOf(']');
            if (closeIdx <= 1)
            {
                error = "Invalid IPv6 endpoint format. Use [ipv6]:port.";
                return false;
            }

            var ipv6 = trimmed[1..closeIdx];
            if (!ipv6.Contains(':') || !IsValidIpv6AddressChars(ipv6))
            {
                error = "Invalid IPv6 address inside brackets.";
                return false;
            }

            var remainder = trimmed[(closeIdx + 1)..];
            if (remainder.Length == 0)
            {
                if (defaultPort == 0)
                {
                    error = "Enter the pairing port after the IPv6 address (e.g. [::1]:37099).";
                    return false;
                }
                endpoint = $"[{ipv6}]:{defaultPort}";
                return true;
            }

            if (!remainder.StartsWith(':'))
            {
                error = "Invalid IPv6 endpoint format. Use [ipv6]:port.";
                return false;
            }

            var portPart = remainder[1..];
            if (!TryParsePort(portPart, out var parsedPort, out error))
            {
                return false;
            }

            endpoint = $"[{ipv6}]:{parsedPort}";
            return true;
        }

        var firstColon = trimmed.IndexOf(':');
        if (firstColon >= 0)
        {
            if (trimmed.IndexOf(':', firstColon + 1) >= 0)
            {
                error = "Use [ipv6]:port format for IPv6 addresses.";
                return false;
            }

            var host = trimmed[..firstColon];
            var portPart = trimmed[(firstColon + 1)..];
            if (!IsValidHost(host, out error))
            {
                return false;
            }
            if (!TryParsePort(portPart, out var parsedPort, out error))
            {
                return false;
            }

            endpoint = $"{host}:{parsedPort}";
            return true;
        }

        if (!IsValidHost(trimmed, out error))
        {
            return false;
        }

        if (defaultPort == 0)
        {
            error = "Enter the pairing IP:port shown in Wireless debugging (port required).";
            return false;
        }

        endpoint = $"{trimmed}:{defaultPort}";
        return true;
    }

    public static bool TryValidatePairingCode(string? input, out string code, out string error)
    {
        code = string.Empty;
        error = string.Empty;

        var trimmed = (input ?? string.Empty).Trim();
        if (trimmed.Length == 0)
        {
            error = "Enter the 6-digit Wi-Fi pairing code.";
            return false;
        }

        var digits = new char[6];
        var count = 0;
        foreach (var ch in trimmed)
        {
            if (ch == ' ' || ch == '-')
            {
                continue;
            }
            if (ch < '0' || ch > '9')
            {
                error = "Pairing code must contain exactly 6 digits (spaces or hyphens allowed).";
                return false;
            }
            if (count == 6)
            {
                error = "Pairing code must contain exactly 6 digits.";
                return false;
            }
            digits[count++] = ch;
        }

        if (count != 6)
        {
            error = "Pairing code must contain exactly 6 digits.";
            return false;
        }

        code = new string(digits);
        return true;
    }

    public static WirelessAdbConnectStatus ClassifyConnectOutput(string? stdout, string? stderr, int exitCode)
    {
        var combined = $"{stdout ?? string.Empty}\n{stderr ?? string.Empty}";
        var lower = combined.ToLowerInvariant();

        if (lower.Contains("failed to authenticate", StringComparison.Ordinal) ||
            lower.Contains("unauthorized", StringComparison.Ordinal))
        {
            return WirelessAdbConnectStatus.Unauthorized;
        }

        if (lower.Contains("failed to connect", StringComparison.Ordinal) ||
            lower.Contains("cannot connect", StringComparison.Ordinal) ||
            lower.Contains("unable to connect", StringComparison.Ordinal) ||
            lower.Contains("connection refused", StringComparison.Ordinal) ||
            lower.Contains("connection timed out", StringComparison.Ordinal) ||
            lower.Contains("timed out", StringComparison.Ordinal) ||
            lower.Contains("no route to host", StringComparison.Ordinal) ||
            lower.Contains("protocol fault", StringComparison.Ordinal))
        {
            return WirelessAdbConnectStatus.Failed;
        }

        if (exitCode == 0)
        {
            foreach (var rawLine in lower.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
            {
                var line = rawLine.Trim();
                if (line.StartsWith("connected to ", StringComparison.Ordinal) ||
                    line.StartsWith("already connected to ", StringComparison.Ordinal))
                {
                    return WirelessAdbConnectStatus.Connected;
                }
            }
        }

        return WirelessAdbConnectStatus.Failed;
    }

    public static bool IsPairOutputSuccess(string? stdout, string? stderr, int exitCode)
    {
        if (exitCode != 0)
        {
            return false;
        }

        var lower = $"{stdout ?? string.Empty}\n{stderr ?? string.Empty}".ToLowerInvariant();
        if (lower.Contains("failed:", StringComparison.Ordinal) ||
            lower.Contains("failed to ", StringComparison.Ordinal) ||
            lower.Contains("wrong password", StringComparison.Ordinal) ||
            lower.Contains("unable to ", StringComparison.Ordinal) ||
            lower.Contains("cannot ", StringComparison.Ordinal) ||
            lower.Contains("error:", StringComparison.Ordinal) ||
            lower.Contains("protocol fault", StringComparison.Ordinal) ||
            lower.Contains("connection refused", StringComparison.Ordinal) ||
            lower.Contains("timed out", StringComparison.Ordinal))
        {
            return false;
        }

        return lower.Contains("successfully paired", StringComparison.Ordinal);
    }

    private static bool IsValidHost(string host, out string error)
    {
        error = string.Empty;
        if (host.Length == 0 || host.Length > 253)
        {
            error = "Enter a valid IP address or hostname.";
            return false;
        }
        if (host.StartsWith('-') || host.StartsWith('.') || host.Contains("..", StringComparison.Ordinal))
        {
            error = "Host contains invalid leading or repeated punctuation.";
            return false;
        }
        foreach (var ch in host)
        {
            var isAsciiLetter = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z');
            var isAsciiDigit = ch >= '0' && ch <= '9';
            if (!isAsciiLetter && !isAsciiDigit && ch != '.' && ch != '_' && ch != '-')
            {
                error = "Host contains unsupported or unsafe characters.";
                return false;
            }
        }
        return true;
    }

    private static bool IsValidIpv6AddressChars(string ipv6)
    {
        if (ipv6.Length > 45)
        {
            return false;
        }
        foreach (var ch in ipv6)
        {
            var isHex = (ch >= '0' && ch <= '9') ||
                        (ch >= 'a' && ch <= 'f') ||
                        (ch >= 'A' && ch <= 'F');
            if (!isHex && ch != ':')
            {
                return false;
            }
        }
        return true;
    }

    private static bool TryParsePort(string portPart, out int port, out string error)
    {
        port = 0;
        error = string.Empty;

        if (portPart.Length == 0 || portPart.Length > 5)
        {
            error = "Port must be a number between 1 and 65535.";
            return false;
        }
        foreach (var ch in portPart)
        {
            if (ch < '0' || ch > '9')
            {
                error = "Port must contain digits only (1\u201365535).";
                return false;
            }
        }
        if (!int.TryParse(portPart, out port) || port < 1 || port > 65535)
        {
            error = "Port must be between 1 and 65535.";
            return false;
        }
        return true;
    }
}
