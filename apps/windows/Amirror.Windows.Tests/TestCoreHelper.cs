using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

internal static class TestCoreHelper
{
    private static readonly object InitLock = new();

    public static string LocateCoreDll()
    {
        lock (InitLock)
        {
            var candidates = new[]
            {
                Environment.GetEnvironmentVariable("AMIRROR_CORE_LIB"),
                Path.Combine(AppContext.BaseDirectory, "amirror_core.dll"),
                Path.Combine(AppContext.BaseDirectory, "native", "amirror_core.dll"),
            }.Where(p => !string.IsNullOrWhiteSpace(p) && File.Exists(p)).ToArray();

            Assert.True(candidates.Length > 0, "amirror_core.dll not found (set AMIRROR_CORE_LIB or stage native/amirror_core.dll).");
            var dllPath = candidates[0]!;
            Environment.SetEnvironmentVariable("AMIRROR_CORE_LIB", dllPath);
            return dllPath;
        }
    }

    public static AmirrorCoreSession OpenLiveSession(string? profilePath = null)
    {
        LocateCoreDll();
        Assert.True(AmirrorCoreSession.TryOpen(out var session, out var status, profilePath), status);
        Assert.NotNull(session);
        return session!;
    }
}
