import AmirrorCoreFFI
@testable import AmirrorMac
import AVFoundation
import Foundation
import XCTest

final class AudioOutputEngineTests: XCTestCase {
    func testOfflineRenderNonInterleavedStereoWithRealClient() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"] else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        defer { _ = client.releaseMirrorSession(sid) }

        let audio = AudioOutputEngine(client: client, sessionId: sid)
        let buffer = try audio.renderOfflineFramesForTesting(frameCount: 512)
        XCTAssertEqual(buffer.frameLength, 512)
        XCTAssertFalse(buffer.format.isInterleaved)
        XCTAssertEqual(buffer.format.channelCount, 2)
        XCTAssertEqual(buffer.format.commonFormat, .pcmFormatFloat32)
        XCTAssertEqual(buffer.format.sampleRate, MirrorMetrics.videoSampleRate)
        XCTAssertNotNil(buffer.floatChannelData)
        XCTAssertFalse(audio.hasScratchBufferForTesting)
    }

    func testDeinterleaveStereoAndByteSizeClamping() {
        let sentinel: Float = -99.0
        let interleaved: [Float] = [1.0, -1.0, 2.0, -2.0, 3.0, -3.0, 4.0, -4.0]
        var left = [Float](repeating: sentinel, count: 6)
        var right = [Float](repeating: sentinel, count: 6)

        interleaved.withUnsafeBufferPointer { src in
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    AudioOutputEngine.deinterleaveStereo(
                        interleaved: src.baseAddress!,
                        frameCount: 4,
                        left: lBuf.baseAddress!,
                        leftOffset: 0,
                        right: rBuf.baseAddress!,
                        rightOffset: 0
                    )
                }
            }
        }
        XCTAssertEqual(left, [1.0, 2.0, 3.0, 4.0, sentinel, sentinel])
        XCTAssertEqual(right, [-1.0, -2.0, -3.0, -4.0, sentinel, sentinel])

        // Verify fillAudioBufferList clamps strictly to min(frameCount, leftCap, rightCap)
        // and zero-fills only within each buffer's mDataByteSize without touching guard slots.
        let stride = MemoryLayout<Float>.stride
        var leftStorage = [Float](repeating: sentinel, count: 6)
        var rightStorage = [Float](repeating: sentinel, count: 6)
        var scratch = [Float](repeating: 0, count: 4)
        let ablStorage = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(ablStorage.unsafeMutablePointer) }

        leftStorage.withUnsafeMutableBufferPointer { lBuf in
            rightStorage.withUnsafeMutableBufferPointer { rBuf in
                scratch.withUnsafeMutableBufferPointer { sc in
                    ablStorage[0] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(5 * stride),
                        mData: lBuf.baseAddress
                    )
                    ablStorage[1] = AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(3 * stride),
                        mData: rBuf.baseAddress
                    )
                    var chunkIndex: Float = 1.0
                    AudioOutputEngine.fillAudioBufferList(
                        ablStorage,
                        frameCount: 8,
                        scratchInterleaved: sc.baseAddress!,
                        scratchMaxFrames: 2
                    ) { out, count in
                        for i in 0..<Int(count) {
                            out[i * 2] = chunkIndex
                            out[i * 2 + 1] = -chunkIndex
                            chunkIndex += 1.0
                        }
                        return count
                    }
                }
            }
        }
        // Left has cap=5, right has cap=3 -> writes 3 frames, zero-fills left[3..<5], leaves guard slots untouched.
        XCTAssertEqual(leftStorage, [1.0, 2.0, 3.0, 0.0, 0.0, sentinel])
        XCTAssertEqual(rightStorage, [-1.0, -2.0, -3.0, sentinel, sentinel, sentinel])

        // Verify mono downmix clamps to mDataByteSize / 4.
        var monoStorage = [Float](repeating: sentinel, count: 5)
        let monoABL = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(monoABL.unsafeMutablePointer) }
        monoStorage.withUnsafeMutableBufferPointer { mBuf in
            scratch.withUnsafeMutableBufferPointer { sc in
                monoABL[0] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(3 * stride),
                    mData: mBuf.baseAddress
                )
                AudioOutputEngine.fillAudioBufferList(
                    monoABL,
                    frameCount: 8,
                    scratchInterleaved: sc.baseAddress!,
                    scratchMaxFrames: 2
                ) { out, count in
                    for i in 0..<Int(count) {
                        out[i * 2] = 2.0
                        out[i * 2 + 1] = 4.0
                    }
                    return count
                }
            }
        }
        XCTAssertEqual(monoStorage, [3.0, 3.0, 3.0, sentinel, sentinel])

        // Verify interleaved stereo clamps to mDataByteSize / 8 and zero-fills underrun tail.
        var stereoStorage = [Float](repeating: sentinel, count: 8)
        let stereoABL = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(stereoABL.unsafeMutablePointer) }
        stereoStorage.withUnsafeMutableBufferPointer { sBuf in
            scratch.withUnsafeMutableBufferPointer { sc in
                stereoABL[0] = AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(3 * 2 * stride),
                    mData: sBuf.baseAddress
                )
                var pulled = false
                AudioOutputEngine.fillAudioBufferList(
                    stereoABL,
                    frameCount: 8,
                    scratchInterleaved: sc.baseAddress!,
                    scratchMaxFrames: 2
                ) { out, _ in
                    if !pulled {
                        pulled = true
                        out[0] = 5.0
                        out[1] = -5.0
                        return 1
                    }
                    return 0
                }
            }
        }
        XCTAssertEqual(stereoStorage, [5.0, -5.0, 0.0, 0.0, 0.0, 0.0, sentinel, sentinel])
    }

    func testOfflineStartStopRestartIdempotency() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"] else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        defer { _ = client.releaseMirrorSession(sid) }

        let audio = AudioOutputEngine(client: client, sessionId: sid)
        audio.stop()
        XCTAssertFalse(audio.hasScratchBufferForTesting)

        let first = try audio.renderOfflineFramesForTesting(frameCount: 256)
        XCTAssertEqual(first.frameLength, 256)
        XCTAssertFalse(audio.hasScratchBufferForTesting)

        audio.stop()
        XCTAssertFalse(audio.hasScratchBufferForTesting)

        let second = try audio.renderOfflineFramesForTesting(frameCount: 512)
        XCTAssertEqual(second.frameLength, 512)
        XCTAssertFalse(audio.hasScratchBufferForTesting)
    }

    func testConfigurationChangeObserverLifecycleAndSafeTeardown() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"] else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        defer { _ = client.releaseMirrorSession(sid) }

        let audio = AudioOutputEngine(client: client, sessionId: sid)
        XCTAssertFalse(audio.isStartedForTesting)
        XCTAssertFalse(audio.hasConfigurationChangeObserverForTesting)

        // Config change before start is a safe no-op (even if stopped with a node).
        var restarts = 0
        XCTAssertFalse(
            audio.handleConfigurationChangeForTesting(
                isRunningOverride: false,
                hasSourceNodeOverride: true,
                restartAction: { restarts += 1 }
            )
        )
        XCTAssertEqual(restarts, 0)
        XCTAssertFalse(audio.isStartedForTesting)

        // Attaching observer sets started state; no restart when engine is already running.
        audio.attachConfigurationChangeObserverForTesting()
        XCTAssertTrue(audio.isStartedForTesting)
        XCTAssertTrue(audio.hasConfigurationChangeObserverForTesting)
        XCTAssertFalse(
            audio.handleConfigurationChangeForTesting(
                isRunningOverride: true,
                hasSourceNodeOverride: true,
                restartAction: { restarts += 1 }
            )
        )
        XCTAssertEqual(restarts, 0)

        // Stopped engine with active sourceNode restarts cleanly on route change.
        XCTAssertTrue(
            audio.handleConfigurationChangeForTesting(
                isRunningOverride: false,
                hasSourceNodeOverride: true,
                restartAction: { restarts += 1 }
            )
        )
        XCTAssertEqual(restarts, 1)

        // Without sourceNode, config change is a safe no-op.
        XCTAssertFalse(audio.handleConfigurationChangeForTesting(isRunningOverride: false))
        XCTAssertEqual(restarts, 1)

        // stop() removes observer and clears started flag cleanly (no further restarts).
        audio.stop()
        XCTAssertFalse(audio.isStartedForTesting)
        XCTAssertFalse(audio.hasConfigurationChangeObserverForTesting)
        XCTAssertFalse(
            audio.handleConfigurationChangeForTesting(
                isRunningOverride: false,
                hasSourceNodeOverride: true,
                restartAction: { restarts += 1 }
            )
        )
        XCTAssertEqual(restarts, 1)
        audio.stop()
        XCTAssertFalse(audio.hasConfigurationChangeObserverForTesting)
    }
}
