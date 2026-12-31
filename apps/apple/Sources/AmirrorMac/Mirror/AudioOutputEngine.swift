import AmirrorCoreFFI
import AVFoundation
import Foundation
import os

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

private final class AudioConfigChangeRelay: @unchecked Sendable {
    private let lock = NSLock()
    private weak var owner: AudioOutputEngine?

    init(owner: AudioOutputEngine) {
        self.owner = owner
    }

    func invalidate() {
        lock.lock()
        owner = nil
        lock.unlock()
    }

    func handleChange() {
        lock.lock()
        let target = owner
        lock.unlock()
        target?.handleConfigurationChange()
    }
}

/// Pulls lock-free stereo `f32` PCM from `core-rt` via `amirror_audio_read`.
/// Uses standard non-interleaved Float32 PCM (required by `AVAudioSourceNode` / `AVAudioEngine`),
/// a pre-allocated RT-safe scratch buffer, and `nonisolated static` helpers so no `@MainActor`
/// closure or heap allocation enters CoreAudio's RT render thread.
public final class AudioOutputEngine {
    static let scratchMaxFrames: Int = 4096
    private nonisolated static let logger = Logger(subsystem: "local.adbmirror.mac", category: "audio")

    private let lifecycleLock = NSLock()
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var scratchBuffer: UnsafeMutablePointer<Float>?
    private var isManualRendering = false
    private var isStarted = false
    private var configurationChangeObserver: NSObjectProtocol?
    private var configurationChangeRelay: AudioConfigChangeRelay?
    private let gainState = OSAllocatedUnfairLock<(gain: Float, isMuted: Bool)>(
        initialState: (gain: MirrorMetrics.audioMaxGain, isMuted: false)
    )
    private let client: AmirrorCoreClient
    private let sessionId: UInt64

    public var volume: Float {
        gainState.withLock { $0.gain }
    }

    public var isMuted: Bool {
        gainState.withLock { $0.isMuted }
    }

    public func setVolume(_ value: Float) {
        let clamped = value.isFinite
            ? max(MirrorMetrics.audioMinGain, min(MirrorMetrics.audioMaxGain, value))
            : MirrorMetrics.audioMaxGain
        gainState.withLock { $0.gain = clamped }
    }

    public func setMuted(_ muted: Bool) {
        gainState.withLock { $0.isMuted = muted }
    }

    @discardableResult
    public func toggleMute() -> Bool {
        gainState.withLock { state in
            state.isMuted.toggle()
            return state.isMuted
        }
    }

    nonisolated static func effectiveGain(gain: Float, isMuted: Bool) -> Float {
        guard !isMuted, gain.isFinite else { return 0 }
        return max(MirrorMetrics.audioMinGain, min(MirrorMetrics.audioMaxGain, gain))
    }

    var hasScratchBufferForTesting: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return scratchBuffer != nil
    }

    var isStartedForTesting: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return isStarted
    }

    var hasConfigurationChangeObserverForTesting: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return configurationChangeObserver != nil
    }

    public init(client: AmirrorCoreClient, sessionId: UInt64? = nil) {
        self.client = client
        self.sessionId = sessionId ?? client.sessionId
    }

    deinit {
        stop()
    }

    public func start() throws {
        lifecycleLock.lock()
        guard sourceNode == nil else {
            lifecycleLock.unlock()
            return
        }
        guard let format = Self.makeStandardFormat() else {
            lifecycleLock.unlock()
            return
        }
        let rawClient = Unmanaged.passUnretained(client).toOpaque()
        let scratch = ensureScratchBuffer()
        let node = Self.makeSourceNode(
            format: format,
            rawClient: rawClient,
            sessionId: sessionId,
            scratchInterleaved: scratch,
            scratchMaxFrames: Self.scratchMaxFrames,
            gainState: gainState
        )
        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            isStarted = true
            let relay = AudioConfigChangeRelay(owner: self)
            configurationChangeRelay = relay
            configurationChangeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { _ in
                relay.handleChange()
            }
            lifecycleLock.unlock()
        } catch {
            lifecycleLock.unlock()
            stop()
            throw error
        }
    }

    public func stop() {
        lifecycleLock.lock()
        let observer = configurationChangeObserver
        let relay = configurationChangeRelay
        configurationChangeObserver = nil
        configurationChangeRelay = nil
        isStarted = false
        relay?.invalidate()
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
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
        lifecycleLock.unlock()
    }

    @discardableResult
    func handleConfigurationChange(
        isRunningOverride: Bool? = nil,
        hasSourceNodeOverride: Bool? = nil,
        restartAction: (() throws -> Void)? = nil
    ) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let running = isRunningOverride ?? engine.isRunning
        let hasNode = hasSourceNodeOverride ?? (sourceNode != nil)
        guard isStarted, !isManualRendering, !running, hasNode else {
            return false
        }
        if let restartAction {
            do {
                try restartAction()
                return true
            } catch {
                Self.logger.error("AVAudioEngine restart after route change failed: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        guard let format = Self.makeStandardFormat(), let node = sourceNode else {
            return false
        }
        if node.engine !== engine {
            engine.attach(node)
        } else {
            engine.disconnectNodeOutput(node)
        }
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            return true
        } catch {
            Self.logger.error("AVAudioEngine restart after route change failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func attachConfigurationChangeObserverForTesting() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard configurationChangeObserver == nil else { return }
        let relay = AudioConfigChangeRelay(owner: self)
        configurationChangeRelay = relay
        configurationChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { _ in
            relay.handleChange()
        }
        isStarted = true
    }

    @discardableResult
    func handleConfigurationChangeForTesting(
        isRunningOverride: Bool? = nil,
        hasSourceNodeOverride: Bool? = nil,
        restartAction: (() throws -> Void)? = nil
    ) -> Bool {
        handleConfigurationChange(
            isRunningOverride: isRunningOverride,
            hasSourceNodeOverride: hasSourceNodeOverride,
            restartAction: restartAction
        )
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
            scratchMaxFrames: Self.scratchMaxFrames,
            gainState: gainState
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
        scratchMaxFrames: Int,
        gainState: OSAllocatedUnfairLock<(gain: Float, isMuted: Bool)>
    ) -> AVAudioSourceNode {
        nonisolated(unsafe) let clientPtr = rawClient
        nonisolated(unsafe) let scratchPtr = scratchInterleaved
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let snap = gainState.withLock { $0 }
            let scale = Self.effectiveGain(gain: snap.gain, isMuted: snap.isMuted)
            Self.fillAudioBufferList(
                abl,
                frameCount: frameCount,
                scratchInterleaved: scratchPtr,
                scratchMaxFrames: scratchMaxFrames,
                gain: scale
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
        rightOffset: Int,
        gain: Float = 1.0
    ) {
        if gain == 1.0 {
            for i in 0..<frameCount {
                left[leftOffset &+ i] = interleaved[i &* 2]
                right[rightOffset &+ i] = interleaved[i &* 2 &+ 1]
            }
        } else if gain == 0.0 {
            (left + leftOffset).update(repeating: 0, count: frameCount)
            (right + rightOffset).update(repeating: 0, count: frameCount)
        } else {
            for i in 0..<frameCount {
                left[leftOffset &+ i] = interleaved[i &* 2] * gain
                right[rightOffset &+ i] = interleaved[i &* 2 &+ 1] * gain
            }
        }
    }

    nonisolated static func fillAudioBufferList(
        _ abl: UnsafeMutableAudioBufferListPointer,
        frameCount: AVAudioFrameCount,
        scratchInterleaved: UnsafeMutablePointer<Float>,
        scratchMaxFrames: Int,
        gain: Float = 1.0,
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
                        rightOffset: written,
                        gain: gain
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
                if gain == 0.0 {
                    (out + written).update(repeating: 0, count: valid)
                } else {
                    for i in 0..<valid {
                        out[written &+ i] = 0.5 * (scratchInterleaved[i &* 2] + scratchInterleaved[i &* 2 &+ 1]) * gain
                    }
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
                if gain == 0.0 {
                    (out + written * 2).update(repeating: 0, count: valid * 2)
                } else if gain != 1.0 {
                    let base = out + written * 2
                    for i in 0..<(valid * 2) {
                        base[i] *= gain
                    }
                }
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
