using Amirror.Windows.Core;
using Xunit;

namespace Amirror.Windows.Tests;

public sealed class CapabilityMatrixTests
{
    [Fact]
    public void CapabilityCatalog_DeclaresHonestWindowsStates()
    {
        Assert.NotEmpty(CapabilityCatalog.Entries);
        Assert.True(CapabilityCatalog.OpusAudioCompiledIn);
        Assert.True(CapabilityCatalog.RawPcmAudioSupported);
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

        var video = CapabilityCatalog.Entries.Single(e => e.Id == "video.d3d11_mf");
        Assert.Equal(CapabilitySupportStatus.Supported, video.Status);

        var rawAudio = CapabilityCatalog.Entries.Single(e => e.Id == "audio.wasapi_raw");
        Assert.Equal(CapabilitySupportStatus.Supported, rawAudio.Status);

        var audio = CapabilityCatalog.Entries.Single(e => e.Id == "audio.opus_wasapi");
        Assert.Equal(CapabilitySupportStatus.Supported, audio.Status);
        Assert.Equal("SUPPORTED", audio.StatusText);
        Assert.Contains("opus.lib", audio.Detail, StringComparison.OrdinalIgnoreCase);

        var fallbackEntries = CapabilityCatalog.GetEntries(opusSupported: false);
        var fallbackAudio = fallbackEntries.Single(e => e.Id == "audio.opus_wasapi");
        Assert.Equal(CapabilitySupportStatus.UnsupportedFailClosed, fallbackAudio.Status);
        Assert.Equal("UNSUPPORTED", fallbackAudio.StatusText);
        Assert.Contains("no-default-features", fallbackAudio.Detail, StringComparison.OrdinalIgnoreCase);

        var av1 = CapabilityCatalog.Entries.Single(e => e.Id == "video.av1");
        Assert.Equal(CapabilitySupportStatus.Phase2, av1.Status);

        var filesQueue = CapabilityCatalog.Entries.Single(e => e.Id == "files.queue");
        Assert.Equal(CapabilitySupportStatus.Supported, filesQueue.Status);

        var promise = CapabilityCatalog.Entries.Single(e => e.Id == "files.file_promise");
        Assert.Equal(CapabilitySupportStatus.Phase2, promise.Status);

        var tray = CapabilityCatalog.Entries.Single(e => e.Id == "tray.shell_notify_icon");
        Assert.Equal(CapabilitySupportStatus.Supported, tray.Status);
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
