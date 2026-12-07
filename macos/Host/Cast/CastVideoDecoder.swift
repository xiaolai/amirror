import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

struct CastVideoPacket: Equatable, Sendable {
    static let packetMagic: [UInt8] = [0x41, 0x4D, 0x56, 0x01] // "AMV\x01"
    static let flagConfig: UInt8 = 0x01
    static let flagKeyframe: UInt8 = 0x02
    static let headerBytes = 9 // 4 magic + 1 flags + 2 width + 2 height
    static let maximumPayloadBytes = 8 * 1024 * 1024
    static let maximumDimension = 4096

    let flags: UInt8
    let width: Int
    let height: Int
    let annexB: Data

    var isConfig: Bool { (flags & Self.flagConfig) != 0 }
    var isKeyframe: Bool { (flags & Self.flagKeyframe) != 0 }

    static func decodePacket(_ data: Data) -> Self? {
        guard data.count > headerBytes,
              data.count <= headerBytes + maximumPayloadBytes else { return nil }
        guard Array(data.prefix(packetMagic.count)) == packetMagic else { return nil }
        let base = data.startIndex
        let flags = data[base + 4]
        let width = (Int(data[base + 5]) << 8) | Int(data[base + 6])
        let height = (Int(data[base + 7]) << 8) | Int(data[base + 8])
        guard (1...maximumDimension).contains(width),
              (1...maximumDimension).contains(height),
              width * height <= 8 * 1024 * 1024 else { return nil }
        let payload = Data(data.dropFirst(headerBytes))
        guard !payload.isEmpty else { return nil }
        return Self(flags: flags, width: width, height: height, annexB: payload)
    }

    func encodePacket() -> Data {
        var out = Data(capacity: Self.headerBytes + annexB.count)
        out.append(contentsOf: Self.packetMagic)
        out.append(flags)
        out.append(UInt8((width >> 8) & 0xFF))
        out.append(UInt8(width & 0xFF))
        out.append(UInt8((height >> 8) & 0xFF))
        out.append(UInt8(height & 0xFF))
        out.append(annexB)
        return out
    }
}

/// Hardware-accelerated H.264 Annex-B decoder for Helper `"AMV\x01"` video packets.
/// Confined to `CastListener`'s serial queue.
final class CastH264Decoder {
    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var frameCounter: Int64 = 0

    deinit {
        reset()
    }

    func reset() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        sps = nil
        pps = nil
        frameCounter = 0
    }

    /// Consumes an `"AMV\x01"` packet. Config-only packets return `nil` (no error);
    /// video frames return a decoded `CGImage`.
    func decode(_ packet: CastVideoPacket) -> CGImage? {
        let nalus = Self.splitAnnexBNALUs(packet.annexB)
        guard !nalus.isEmpty else { return nil }

        var newSPS: Data?
        var newPPS: Data?
        var sliceNALUs: [Data] = []
        sliceNALUs.reserveCapacity(nalus.count)

        for nalu in nalus {
            guard let first = nalu.first else { continue }
            let nalType = first & 0x1F
            switch nalType {
            case 7:
                newSPS = nalu
            case 8:
                newPPS = nalu
            case 1, 5:
                sliceNALUs.append(nalu)
            default:
                break
            }
        }

        if let newSPS { sps = newSPS }
        if let newPPS { pps = newPPS }

        if newSPS != nil || newPPS != nil {
            rebuildSessionIfReady()
        }

        guard !sliceNALUs.isEmpty else { return nil }
        if session == nil {
            rebuildSessionIfReady()
        }
        guard let session, let formatDescription else { return nil }

        return decodeSlices(sliceNALUs, session: session, formatDescription: formatDescription)
    }

    static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        var nalus: [Data] = []
        var idx = 0

        func startCodeLength(at pos: Int) -> Int {
            if pos + 3 < count && bytes[pos] == 0 && bytes[pos + 1] == 0 && bytes[pos + 2] == 0 && bytes[pos + 3] == 1 {
                return 4
            }
            if pos + 2 < count && bytes[pos] == 0 && bytes[pos + 1] == 0 && bytes[pos + 2] == 1 {
                return 3
            }
            return 0
        }

        while idx < count {
            let scLen = startCodeLength(at: idx)
            if scLen == 0 {
                idx += 1
                continue
            }
            let naluStart = idx + scLen
            var naluEnd = naluStart
            while naluEnd < count && startCodeLength(at: naluEnd) == 0 {
                naluEnd += 1
            }
            if naluEnd > naluStart {
                nalus.append(Data(bytes[naluStart..<naluEnd]))
            }
            idx = naluEnd
        }
        return nalus
    }

    private func rebuildSessionIfReady() {
        guard let sps, let pps else { return }
        if let existing = session {
            VTDecompressionSessionInvalidate(existing)
            session = nil
        }
        formatDescription = nil

        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kVTParameterErr
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                var desc: CMVideoFormatDescription?
                let err = pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &desc
                        )
                    }
                }
                if err == noErr {
                    self.formatDescription = desc
                }
                return err
            }
        }
        guard status == noErr, let formatDescription else { return }

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        if createStatus == noErr {
            session = newSession
        }
    }

    private func decodeSlices(
        _ nalus: [Data],
        session: VTDecompressionSession,
        formatDescription: CMVideoFormatDescription
    ) -> CGImage? {
        var avcc = Data()
        for nalu in nalus {
            var length = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(nalu)
        }
        let totalBytes = avcc.count
        guard totalBytes > 4 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalBytes,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalBytes,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: totalBytes
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: frameCounter, timescale: 30),
            decodeTimeStamp: .invalid
        )
        frameCounter += 1
        var sampleSize = totalBytes
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        final class FrameBox: @unchecked Sendable {
            var image: CGImage?
        }
        let box = FrameBox()
        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { [ciContext] status, _, imageBuffer, _, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else { return }
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let rect = CGRect(
                x: 0,
                y: 0,
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer)
            )
            box.image = ciContext.createCGImage(ciImage, from: rect)
        }
        guard decodeStatus == noErr else { return nil }
        return box.image
    }
}
