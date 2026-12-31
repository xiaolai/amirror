import AmirrorCoreFFI
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public struct DecodedVideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let width: Int
    public let height: Int
    public let ptsUs: UInt64
    public let colorSpace: VideoColorSpaceTag
    public let decodeEpoch: UInt64

    public init(
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        ptsUs: UInt64,
        colorSpace: VideoColorSpaceTag,
        decodeEpoch: UInt64 = 0
    ) {
        self.pixelBuffer = pixelBuffer
        self.width = width
        self.height = height
        self.ptsUs = ptsUs
        self.colorSpace = colorSpace
        self.decodeEpoch = decodeEpoch
    }
}

/// Hardware H.264/HEVC decoder backed by `VTDecompressionSession`.
/// Immutable `VideoColorSpaceTag` and monotonic `decodeEpoch` travel with every output frame
/// so pre-`reset()` / pre-Flip async callbacks never repopulate UI or Snapshot buffers.
public final class VideoDecoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.adbmirror.mac.vtdecode", qos: .userInteractive)
    private let backlogLock = NSLock()
    private var _decodeEpoch: UInt64 = 0
    private var pendingPackets = 0
    private var awaitingKeyframe = false
    private static let maxPendingPackets = 8
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sps: Data?
    private var pps: Data?
    private var vps: Data?
    private var currentIsHevc = false
    private var currentFullRange = false
    private let onFrame: @Sendable (DecodedVideoFrame) -> Void
    public var onDecoded: (@Sendable () -> Void)?
    public var onError: (@Sendable (String) -> Void)?

    public var decodeEpoch: UInt64 {
        backlogLock.lock()
        defer { backlogLock.unlock() }
        return _decodeEpoch
    }

    public func isCurrentDecodeEpoch(_ epoch: UInt64) -> Bool {
        backlogLock.lock()
        defer { backlogLock.unlock() }
        return _decodeEpoch == epoch
    }

    public func deliverIfCurrentEpoch(_ frame: DecodedVideoFrame) -> Bool {
        guard isCurrentDecodeEpoch(frame.decodeEpoch) else { return false }
        onDecoded?()
        onFrame(frame)
        return true
    }

    public static func preferredPixelFormat(fullRange: Bool) -> OSType {
        fullRange
            ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    public init(onFrame: @escaping @Sendable (DecodedVideoFrame) -> Void) {
        self.onFrame = onFrame
    }

    deinit {
        invalidateSession()
    }

    public func submitAnnexB(meta: VideoPacketMeta, data: Data) {
        backlogLock.lock()
        if !meta.isConfig {
            if meta.isKeyframe {
                awaitingKeyframe = false
            } else if awaitingKeyframe || pendingPackets >= Self.maxPendingPackets {
                // Flush delta frames and await the next IDR/keyframe when backlog exceeds cap.
                awaitingKeyframe = true
                backlogLock.unlock()
                return
            }
        }
        let epoch = _decodeEpoch
        pendingPackets += 1
        backlogLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.backlogLock.lock()
            let currentEpoch = self._decodeEpoch
            if currentEpoch == epoch {
                self.pendingPackets = max(0, self.pendingPackets - 1)
            }
            self.backlogLock.unlock()
            guard currentEpoch == epoch else { return }
            self.handlePacket(meta: meta, data: data, epoch: epoch)
        }
    }

    /// Non-blocking reset: advances `decodeEpoch` so queued packets and in-flight async VT
    /// callbacks are dropped immediately, and schedules teardown on the serial decode queue.
    public func reset() {
        backlogLock.lock()
        _decodeEpoch &+= 1
        pendingPackets = 0
        awaitingKeyframe = false
        backlogLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.invalidateSession()
            self.sps = nil
            self.pps = nil
            self.vps = nil
            self.formatDesc = nil
        }
    }

    private func invalidateSession() {
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
    }

    static func extractConfigParameterSets(
        from data: Data,
        isHevc: Bool
    ) -> (vps: Data?, sps: Data?, pps: Data?) {
        var foundVps: Data?
        var foundSps: Data?
        var foundPps: Data?
        for nalu in splitAnnexB(data) where !nalu.isEmpty {
            if isHevc {
                guard nalu.count >= 2 else { continue }
                let type = (nalu[nalu.startIndex] >> 1) & 0x3F
                switch type {
                case 32: foundVps = Data(nalu)
                case 33: foundSps = Data(nalu)
                case 34: foundPps = Data(nalu)
                default: break
                }
            } else {
                let type = nalu[nalu.startIndex] & 0x1F
                switch type {
                case 7: foundSps = Data(nalu)
                case 8: foundPps = Data(nalu)
                default: break
                }
            }
        }
        return (foundVps, foundSps, foundPps)
    }

    private func handlePacket(meta: VideoPacketMeta, data: Data, epoch: UInt64) {
        guard isCurrentDecodeEpoch(epoch) else { return }
        if meta.isConfig {
            if currentIsHevc != meta.isHevc {
                invalidateSession()
                vps = nil
                sps = nil
                pps = nil
                formatDesc = nil
                currentIsHevc = meta.isHevc
            }
            currentFullRange = meta.colorSpace.fullRange
            let extracted = Self.extractConfigParameterSets(from: data, isHevc: meta.isHevc)
            if let v = extracted.vps { vps = v }
            if let s = extracted.sps { sps = s }
            if let p = extracted.pps { pps = p }
            rebuildSessionIfReady(isHevc: meta.isHevc, fullRange: currentFullRange)
            return
        }
        let nalus = Self.splitAnnexB(data)
        if meta.colorSpace.fullRange != currentFullRange {
            currentFullRange = meta.colorSpace.fullRange
            rebuildSessionIfReady(isHevc: currentIsHevc, fullRange: currentFullRange)
        }

        guard let session, let formatDesc else { return }
        var avcc = Data()
        for nalu in nalus where !nalu.isEmpty {
            var length = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(contentsOf: nalu)
        }
        guard !avcc.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let statusBlock = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            var buf: CMBlockBuffer?
            let rc1 = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: raw.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: raw.count,
                flags: 0,
                blockBufferOut: &buf
            )
            guard rc1 == noErr, let buf else { return rc1 }
            let rc2 = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: buf,
                offsetIntoDestination: 0,
                dataLength: raw.count
            )
            if rc2 == noErr { blockBuffer = buf }
            return rc2
        }
        guard statusBlock == noErr, let blockBuffer else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(meta.ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        let context = BoxedDecodeContext(
            ptsUs: meta.ptsUs,
            colorSpace: meta.colorSpace,
            decodeEpoch: epoch,
            decoder: self
        )
        let refcon = Unmanaged.passRetained(context).toOpaque()
        var flagsOut: VTDecodeInfoFlags = []
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: refcon,
            infoFlagsOut: &flagsOut
        )
        if decodeStatus != noErr {
            Unmanaged<BoxedDecodeContext>.fromOpaque(refcon).release()
        }
    }

    private func rebuildSessionIfReady(isHevc: Bool, fullRange: Bool) {
        guard let sps, let pps else { return }
        var newDesc: CMVideoFormatDescription?
        let descStatus: OSStatus
        if isHevc {
            guard let vps else { return }
            descStatus = vps.withUnsafeBytes { vPtr in
                sps.withUnsafeBytes { sPtr in
                    pps.withUnsafeBytes { pPtr in
                        guard let vb = vPtr.bindMemory(to: UInt8.self).baseAddress,
                              let sb = sPtr.bindMemory(to: UInt8.self).baseAddress,
                              let pb = pPtr.bindMemory(to: UInt8.self).baseAddress else {
                            return kCMFormatDescriptionError_InvalidParameter
                        }
                        let ptrs: [UnsafePointer<UInt8>] = [vb, sb, pb]
                        let sizes: [Int] = [vPtr.count, sPtr.count, pPtr.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: ptrs,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &newDesc
                        )
                    }
                }
            }
        } else {
            descStatus = sps.withUnsafeBytes { sPtr in
                pps.withUnsafeBytes { pPtr in
                    guard let sb = sPtr.bindMemory(to: UInt8.self).baseAddress,
                          let pb = pPtr.bindMemory(to: UInt8.self).baseAddress else {
                        return kCMFormatDescriptionError_InvalidParameter
                    }
                    let ptrs: [UnsafePointer<UInt8>] = [sb, pb]
                    let sizes: [Int] = [sPtr.count, pPtr.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &newDesc
                    )
                }
            }
        }
        guard descStatus == noErr, let newDesc else {
            onError?("Video format description failed (\(descStatus))")
            return
        }
        invalidateSession()
        formatDesc = newDesc

        let pixelAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Self.preferredPixelFormat(fullRange: fullRange),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var outputRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: Self.vtOutputCallback,
            decompressionOutputRefCon: nil
        )
        var newSession: VTDecompressionSession?
        let rc = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newDesc,
            decoderSpecification: nil,
            imageBufferAttributes: pixelAttrs as CFDictionary,
            outputCallback: &outputRecord,
            decompressionSessionOut: &newSession
        )
        if rc == noErr {
            session = newSession
        } else {
            onError?("Video decoder creation failed (\(rc))")
        }
    }

    private nonisolated static let vtOutputCallback: VTDecompressionOutputCallback = {
        _, sourceFrameRefCon, status, _, imageBuffer, _, _ in
        guard let refcon = sourceFrameRefCon else { return }
        let ctx = Unmanaged<BoxedDecodeContext>.fromOpaque(refcon).takeRetainedValue()
        guard status == noErr, let pb = imageBuffer, let decoder = ctx.decoder else { return }
        let frame = DecodedVideoFrame(
            pixelBuffer: pb,
            width: CVPixelBufferGetWidth(pb),
            height: CVPixelBufferGetHeight(pb),
            ptsUs: ctx.ptsUs,
            colorSpace: ctx.colorSpace,
            decodeEpoch: ctx.decodeEpoch
        )
        _ = decoder.deliverIfCurrentEpoch(frame)
    }

    private static func splitAnnexB(_ data: Data) -> [Data.SubSequence] {
        var ranges: [(Int, Int)] = []
        let bytes = [UInt8](data)
        var i = 0
        while i + 3 <= bytes.count {
            if i + 4 <= bytes.count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                ranges.append((i, i + 4))
                i += 4
            } else if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                ranges.append((i, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        var out: [Data.SubSequence] = []
        for idx in ranges.indices {
            let start = ranges[idx].1
            let end = idx + 1 < ranges.count ? ranges[idx + 1].0 : bytes.count
            if start < end {
                let sIdx = data.index(data.startIndex, offsetBy: start)
                let eIdx = data.index(data.startIndex, offsetBy: end)
                out.append(data[sIdx..<eIdx])
            }
        }
        return out
    }
}

private final class BoxedDecodeContext {
    let ptsUs: UInt64
    let colorSpace: VideoColorSpaceTag
    let decodeEpoch: UInt64
    weak var decoder: VideoDecoder?

    init(
        ptsUs: UInt64,
        colorSpace: VideoColorSpaceTag,
        decodeEpoch: UInt64,
        decoder: VideoDecoder
    ) {
        self.ptsUs = ptsUs
        self.colorSpace = colorSpace
        self.decodeEpoch = decodeEpoch
        self.decoder = decoder
    }
}
