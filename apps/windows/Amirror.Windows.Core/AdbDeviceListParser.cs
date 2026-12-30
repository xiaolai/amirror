namespace Amirror.Windows.Core;

/// <summary>
/// Parses `adb devices -l` output into structured device rows, matching `amirror-mac` parity.
/// </summary>
public static class AdbDeviceListParser
{
    public static IReadOnlyList<AndroidDeviceRow> Parse(string output)
    {
        if (string.IsNullOrWhiteSpace(output))
        {
            return [];
        }

        var rows = new List<AndroidDeviceRow>();
        var lines = output.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
        foreach (var rawLine in lines)
        {
            var line = rawLine.Trim();
            if (line.Length == 0 ||
                line.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase) ||
                line.StartsWith("*", StringComparison.Ordinal))
            {
                continue;
            }

            var parts = line.Split([' ', '\t'], StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length < 2)
            {
                continue;
            }

            var serial = parts[0];
            var state = parts[1];
            var online = string.Equals(state, "device", StringComparison.OrdinalIgnoreCase);
            var model = serial;

            for (var i = 2; i < parts.Length; i++)
            {
                var token = parts[i];
                if (token.StartsWith("model:", StringComparison.Ordinal) && token.Length > "model:".Length)
                {
                    model = token["model:".Length..].Replace('_', ' ');
                }
            }

            var isWifi = serial.Contains(':') || serial.Contains("_adb-tls-connect", StringComparison.Ordinal);
            var transport = online
                ? (isWifi ? "Wi-Fi" : "USB")
                : Capitalize(state);

            rows.Add(new AndroidDeviceRow(
                Id: serial,
                Serial: serial,
                DisplayName: model,
                TransportLabel: transport,
                Online: online,
                Resolution: online ? "Auto" : state));
        }

        return rows;
    }

    private static string Capitalize(string value)
    {
        if (string.IsNullOrEmpty(value)) return value;
        return char.ToUpperInvariant(value[0]) + value[1..];
    }
}
