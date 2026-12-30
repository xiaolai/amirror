import AmirrorCoreFFI
import AVFoundation
import Foundation

public enum AudioOutputEngineError: Error, LocalizedError, Equatable {
    case alreadyRunning
    case invalidFormat
    case invalidBuffer
    case renderFailed(Int)

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "Audio output engine is already running"
        case .invalidFormat:
            return "Failed to create standard non-interleaved stereo audio format"
        case .invalidBuffer:
            return "Failed to allocate offline PCM audio buffer"
        case let .renderFailed(code):
            return "Offline audio render failed (status \(code))"
        }
    }
}

/// Pulls lock-free stereo `f32` PCM from `core-rt` via `amirror_audio_read`.
/// Uses standard non-interleaved Float32 PCM (required by `AVAudioSourceNode` / `AVAudioEngine`),
/// a pre-allocated RT-safe scratch buffer, and `nonisolated static` helpers so no `@MainActor`
/// closure or heap allocation enters CoreAudio's RT render thread.
public final class AudioOutputEngine {
    static let scratchMaxFrames: Int = 4096

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var scratchBuffer: UnsafeMutablePointer<Float>?
    private var isManualRendering = false
    private let client: AmirrorCoreClient
    private let sessionId: UInt64

    var hasScratchBufferForTesting: Bool {
        scratchBuffer != nil
    }

    public init(client: AmirrorCoreClient, sessionId: UInt64? = nil) {
        self.client = client
        self.sessionId = sessionId ?? client.sessionId
    }

    deinit {
        stop()
    }

    public func start() throws {
        guard sourceNode == nil else { return }
        guard let format = Self.makeStandardFormat() else {
            return
        }
        let rawClient = Unmanaged.passUnretained(client).toOpaque()
        let scratch = ensureScratchBuffer()
        let node = Self.makeSourceNode(
            format: format,
            rawClient: rawClient,
            sessionId: sessionId,
            scratchInterleaved: scratch,
            scratchMaxFrames: Self.scratchMaxFrames
        )
        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
        if let buf = scratchBuffer {
            scratchBuffer = nil
            buf.deinitialize(count: Self.scratchMaxFrames * 2)
            buf.deallocate()
        }
        if isManualRendering {
            engine.disableManualRenderingMode()
            isManualRendering = false
        }
    }

    func renderOfflineFramesForTesting(frameCount: AVAudioFrameCount = 512) throws -> AVAudioPCMBuffer {
        guard sourceNode == nil else {
            throw AudioOutputEngineError.alreadyRunning
        }
        guard let format = Self.makeStandardFormat() else {
            throw AudioOutputEngineError.invalidFormat
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw AudioOutputEngineError.invalidBuffer
        }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: frameCount)
        isManualRendering = true
        defer { stop() }

        let rawClient = Unmanaged.passUnretained(client).toOpaque()
        let scratch = ensureScratchBuffer()
        let node = Self.makeSourceNode(
            format: format,
            rawClient: rawClient,
            sessionId: sessionId,
            scratchInterleaved: scratch,
            scratchMaxFrames: Self.scratchMaxFrames
        )
        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()

        let status = try engine.renderOffline(frameCount, to: buffer)
        guard status == .success else {
            throw AudioOutputEngineError.renderFailed(status.rawValue)
        }
        return buffer
    }

    private func ensureScratchBuffer() -> UnsafeMutablePointer<Float> {
        if let scratchBuffer {
            return scratchBuffer
        }
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: Self.scratchMaxFrames * 2)
        buf.initialize(repeating: 0, count: Self.scratchMaxFrames * 2)
        scratchBuffer = buf
        return buf
    }

    private nonisolated static func makeStandardFormat() -> AVAudioFormat? {
        AVAudioFormat(
            standardFormatWithSampleRate: MirrorMetrics.videoSampleRate,
            channels: MirrorMetrics.audioChannelCount
        )
    }

    private nonisolated static func makeSourceNode(
        format: AVAudioFormat,
        rawClient: UnsafeMutableRawPointer,
        sessionId: UInt64,
        scratchInterleaved: UnsafeMutablePointer<Float>,
        scratchMaxFrames: Int
    ) -> AVAudioSourceNode {
        nonisolated(unsafe) let clientPtr = rawClient
        nonisolated(unsafe) let scratchPtr = scratchInterleaved
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            Self.fillAudioBufferList(
                abl,
                frameCount: frameCount,
                scratchInterleaved: scratchPtr,
                scratchMaxFrames: scratchMaxFrames
            ) { outBuffer, count in
                AmirrorCoreClient.staticAudioPull(
                    rawClient: clientPtr,
                    sessionId: sessionId,
                    outBuffer: outBuffer,
                    frameCount: count
                )
            }
            return noErr
        }
    }

    nonisolated static func deinterleaveStereo(
        interleaved: UnsafePointer<Float>,
        frameCount: Int,
        left: UnsafeMutablePointer<Float>,
        leftOffset: Int,
        right: UnsafeMutablePointer<Float>,
        rightOffset: Int
    ) {
        for i in 0..<frameCount {
            left[leftOffset &+ i] = interleaved[i &* 2]
            right[rightOffset &+ i] = interleaved[i &* 2 &+ 1]
        }
    }

    nonisolated static func fillAudioBufferList(
        _ abl: UnsafeMutableAudioBufferListPointer,
        frameCount: AVAudioFrameCount,
        scratchInterleaved: UnsafeMutablePointer<Float>,
        scratchMaxFrames: Int,
        pullFrames: (UnsafeMutablePointer<Float>, UInt32) -> UInt32
    ) {
        let stride = MemoryLayout<Float>.stride
        let requested = Int(frameCount)
        guard requested > 0, scratchMaxFrames > 0 else { return }

        if abl.count >= 2,
           abl[0].mNumberChannels == 1,
           abl[1].mNumberChannels == 1,
           let leftRaw = abl[0].mData,
           let rightRaw = abl[1].mData {
            let leftCap = Int(abl[0].mDataByteSize) / stride
            let rightCap = Int(abl[1].mDataByteSize) / stride
            let framesToWrite = min(requested, leftCap, rightCap)
            let left = leftRaw.assumingMemoryBound(to: Float.self)
            let right = rightRaw.assumingMemoryBound(to: Float.self)

            var written = 0
            while written < framesToWrite {
                let chunk = min(scratchMaxFrames, framesToWrite - written)
                let got = Int(pullFrames(scratchInterleaved, UInt32(chunk)))
                let valid = min(got, chunk)
                if valid > 0 {
                    deinterleaveStereo(
                        interleaved: scratchInterleaved,
                        frameCount: valid,
                        left: left,
                        leftOffset: written,
                        right: right,
                        rightOffset: written
                    )
                }
                if valid < chunk {
                    let tail = chunk - valid
                    (left + written + valid).update(repeating: 0, count: tail)
                    (right + written + valid).update(repeating: 0, count: tail)
                }
                written += chunk
            }
            if leftCap > framesToWrite {
                (left + framesToWrite).update(repeating: 0, count: leftCap - framesToWrite)
            }
            if rightCap > framesToWrite {
                (right + framesToWrite).update(repeating: 0, count: rightCap - framesToWrite)
            }
            return
        }

        guard let buf = abl.first, let rawData = buf.mData else { return }
        let out = rawData.assumingMemoryBound(to: Float.self)
        if buf.mNumberChannels == 1 {
            let cap = Int(buf.mDataByteSize) / stride
            let framesToWrite = min(requested, cap)
            var written = 0
            while written < framesToWrite {
                let chunk = min(scratchMaxFrames, framesToWrite - written)
                let got = Int(pullFrames(scratchInterleaved, UInt32(chunk)))
                let valid = min(got, chunk)
                for i in 0..<valid {
                    out[written &+ i] = 0.5 * (scratchInterleaved[i &* 2] + scratchInterleaved[i &* 2 &+ 1])
                }
                if valid < chunk {
                    (out + written + valid).update(repeating: 0, count: chunk - valid)
                }
                written += chunk
            }
            if cap > framesToWrite {
                (out + framesToWrite).update(repeating: 0, count: cap - framesToWrite)
            }
        } else if buf.mNumberChannels == 2 {
            let cap = Int(buf.mDataByteSize) / (stride * 2)
            let framesToWrite = min(requested, cap)
            var written = 0
            while written < framesToWrite {
                let chunk = min(scratchMaxFrames, framesToWrite - written)
                let got = Int(pullFrames(out + (written * 2), UInt32(chunk)))
                let valid = min(got, chunk)
                if valid < chunk {
                    (out + (written + valid) * 2).update(repeating: 0, count: (chunk - valid) * 2)
                }
                written += chunk
            }
            if cap > framesToWrite {
                (out + framesToWrite * 2).update(repeating: 0, count: (cap - framesToWrite) * 2)
            }
        }
    }
}
