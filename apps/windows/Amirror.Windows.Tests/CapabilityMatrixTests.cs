using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class CapabilityMatrixTests
{
    [Fact]
    public void CapabilityCatalog_DeclaresHonestWindowsStates()
    {
        Assert.NotEmpty(CapabilityCatalog.Entries);
        Assert.False(CapabilityCatalog.OpusAudioCompiledIn);
        Assert.False(CapabilityCatalog.Av1DecodeSupported);
        Assert.False(CapabilityCatalog.VirtualFilePromiseSupported);
        Assert.False(CapabilityCatalog.AutoUpdaterEnabled);

        foreach (var entry in CapabilityCatalog.Entries)
        {
            Assert.False(string.IsNullOrWhiteSpace(entry.Id));
            Assert.False(string.IsNullOrWhiteSpace(entry.Label));
            Assert.False(string.IsNullOrWhiteSpace(entry.StatusText));
            Assert.False(string.IsNullOrWhiteSpace(entry.Detail));
        }

        var audio = CapabilityCatalog.Entries.Single(e => e.Id == "audio.opus_wasapi");
        Assert.Equal(CapabilitySupportStatus.UnsupportedFailClosed, audio.Status);
        Assert.Contains("no-default-features", audio.Detail, StringComparison.OrdinalIgnoreCase);

        var av1 = CapabilityCatalog.Entries.Single(e => e.Id == "video.av1");
        Assert.Equal(CapabilitySupportStatus.Phase2, av1.Status);

        var promise = CapabilityCatalog.Entries.Single(e => e.Id == "files.file_promise");
        Assert.Equal(CapabilitySupportStatus.Phase2, promise.Status);
    }

    [Fact]
    public void CapabilityMatrixMarkdown_CoversCoreHonestyTokens()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        string? matrixPath = null;
        while (dir is not null)
        {
            var candidate = Path.Combine(dir.FullName, "CAPABILITY_MATRIX.md");
            if (File.Exists(candidate))
            {
                matrixPath = candidate;
                break;
            }
            dir = dir.Parent;
        }

        if (matrixPath is null)
        {
            return;
        }

        var text = File.ReadAllText(matrixPath);
        Assert.Contains("SUPPORTED", text);
        Assert.Contains("PHASE-2", text);
        Assert.Contains("UNSUPPORTED + FAIL-CLOSED", text);
        Assert.Contains("libopus", text);
        Assert.Contains("AV1", text);
        Assert.Contains("ClipboardAgent", text);
        Assert.Contains("WinGet", text);
    }
}
