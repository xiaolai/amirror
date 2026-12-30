import AmirrorCoreFFI
import AVFoundation
import Foundation

/// Pulls lock-free stereo `f32` PCM from `core-rt` via `amirror_audio_read`.
/// Uses a `nonisolated static` factory helper so no `@MainActor` closure enters CoreAudio's RT thread.
public final class AudioOutputEngine {
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private let client: AmirrorCoreClient
    private let sessionId: UInt64

    public init(client: AmirrorCoreClient, sessionId: UInt64? = nil) {
        self.client = client
        self.sessionId = sessionId ?? client.sessionId
    }

    public func start() throws {
        guard sourceNode == nil else { return }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: MirrorMetrics.videoSampleRate,
            channels: MirrorMetrics.audioChannelCount,
            interleaved: true
        ) else {
            return
        }
        let rawClient = Unmanaged.passUnretained(client).toOpaque()
        let node = Self.makeSourceNode(format: format, rawClient: rawClient, sessionId: sessionId)
        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    public func stop() {
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
    }

    private nonisolated static func makeSourceNode(
        format: AVAudioFormat,
        rawClient: UnsafeMutableRawPointer,
        sessionId: UInt64
    ) -> AVAudioSourceNode {
        nonisolated(unsafe) let clientPtr = rawClient
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard let buf = abl.first, let rawData = buf.mData else {
                return noErr
            }
            let out = rawData.assumingMemoryBound(to: Float.self)
            _ = AmirrorCoreClient.staticAudioPull(
                rawClient: clientPtr,
                sessionId: sessionId,
                outBuffer: out,
                frameCount: frameCount
            )
            return noErr
        }
    }
}
