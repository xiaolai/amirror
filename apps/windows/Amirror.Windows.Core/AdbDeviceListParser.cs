namespace Amirror.Windows.Core;

/// <summary>
/// Thin wrapper mapping Rust `amirror_core` `adb_parse_devices` / `adb_devices_list` rows to UI DTOs.
/// </summary>
public static class AdbDeviceListParser
{
    public static IReadOnlyList<AndroidDeviceRow> Parse(AmirrorCoreSession core, string output)
    {
        if (string.IsNullOrWhiteSpace(output))
        {
            return [];
        }

        return core.ParseAdbDevices(output).Select(ToDeviceRow).ToList();
    }

    public static AndroidDeviceRow ToDeviceRow(CoreAdbDeviceRow row)
    {
        var transport = row.Online
            ? (row.IsWifi ? "Wi-Fi" : "USB")
            : FormatStateLabel(row.State);

        return new AndroidDeviceRow(
            Id: row.Serial,
            Serial: row.Serial,
            DisplayName: row.DisplayName,
            TransportLabel: transport,
            Online: row.Online,
            Resolution: row.Online ? "Auto" : row.State,
            HardwareSerial: row.HardwareSerial);
    }

    private static string FormatStateLabel(string value) =>
        string.IsNullOrEmpty(value) ? value : char.ToUpperInvariant(value[0]) + value[1..];
}
