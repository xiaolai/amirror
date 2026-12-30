using Amirror.Windows.Core;

namespace Amirror.Windows.Services;

public enum AudioBridgeState
{
    Idle,
    RawPcmFallbackOpusDisabled,
    Active,
    Stopped,
}

/// <summary>
/// Safe pull bridge over `core-rt` SPSC ring (`amirror_audio_read`).
/// Reports honest `RawPcmFallbackOpusDisabled` when `amirror_core.dll` is built with `--no-default-features`.
/// </summary>
public sealed class WasapiAudioBridge
{
    private readonly float[] _scratch = new float[960 * 2];

    public AudioBridgeState State { get; private set; } = CapabilityCatalog.OpusAudioCompiledIn
        ? AudioBridgeState.Idle
        : AudioBridgeState.RawPcmFallbackOpusDisabled;

    public string StatusSummary => State switch
    {
        AudioBridgeState.RawPcmFallbackOpusDisabled =>
            "Raw PCM fallback (Opus disabled in Windows core build)",
        AudioBridgeState.Active => "WASAPI shared stream active",
        AudioBridgeState.Stopped => "Stopped",
        _ => "Idle (awaiting mirror session)",
    };

    public int PullFrames(AmirrorCoreSession? core, Span<float> destinationInterleaved)
    {
        if (core is null || destinationInterleaved.IsEmpty)
        {
            destinationInterleaved.Clear();
            return 0;
        }

        if (!CapabilityCatalog.OpusAudioCompiledIn)
        {
            State = AudioBridgeState.RawPcmFallbackOpusDisabled;
        }

        var liveFrames = core.ReadAudioFrames(destinationInterleaved);
        if (liveFrames > 0 && CapabilityCatalog.OpusAudioCompiledIn)
        {
            State = AudioBridgeState.Active;
        }
        return liveFrames;
    }

    public int ProbeRing(AmirrorCoreSession? core) => PullFrames(core, _scratch);

    public void Stop() => State = AudioBridgeState.Stopped;
}
