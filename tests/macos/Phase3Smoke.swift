import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

@main
struct Phase3Smoke {
    static func main() {
        testVideoPacketWireFormat()
        testAnnexBSplitter()
        testCapabilitiesVideoCodecBackwardCompatibility()
        testHardwareH264EncodeDecodeRoundtrip()
        print("Phase 3 macOS VideoToolbox H.264 smoke passed.")
    }

    private static func testVideoPacketWireFormat() {
        let annexB = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xE0, 0x1E])
        let packet = CastVideoPacket(
            flags: CastVideoPacket.flagConfig | CastVideoPacket.flagKeyframe,
            width: 720,
            height: 1280,
            annexB: annexB
        )
        let wire = packet.encodePacket()
        precondition(wire.count == CastVideoPacket.headerBytes + annexB.count)
        let decoded = CastVideoPacket.decodePacket(wire)
        precondition(decoded == packet, "CastVideoPacket roundtrip failed")
        precondition(decoded?.isConfig == true && decoded?.isKeyframe == true)

        // Reject bad magic
        var badMagic = wire
        badMagic[0] = 0x00
        precondition(CastVideoPacket.decodePacket(badMagic) == nil, "Bad magic should be rejected")

        // Reject zero dimension
        let zeroDim = CastVideoPacket(flags: 0, width: 0, height: 1280, annexB: annexB).encodePacket()
        precondition(CastVideoPacket.decodePacket(zeroDim) == nil, "Zero width should be rejected")

        // Reject oversized dimension
        let hugeDim = CastVideoPacket(flags: 0, width: 5000, height: 1280, annexB: annexB).encodePacket()
        precondition(CastVideoPacket.decodePacket(hugeDim) == nil, "Oversized width should be rejected")
    }

    private static func testAnnexBSplitter() {
        let stream = Data([
            0x00, 0x00, 0x00, 0x01, 0x67, 0xAA, 0xBB,
            0x00, 0x00, 0x01, 0x68, 0xCC,
            0x00, 0x00, 0x00, 0x01, 0x65, 0xDD, 0xEE, 0xFF,
        ])
        let nalus = CastH264Decoder.splitAnnexBNALUs(stream)
        precondition(nalus.count == 3, "Expected 3 NALUs, got \(nalus.count)")
        precondition(nalus[0] == Data([0x67, 0xAA, 0xBB]))
        precondition(nalus[1] == Data([0x68, 0xCC]))
        precondition(nalus[2] == Data([0x65, 0xDD, 0xEE, 0xFF]))
    }

    private static func testCapabilitiesVideoCodecBackwardCompatibility() {
        let legacyJSON = #"{"controlsActive":true,"blockedReason":"","deviceId":"abc","deviceName":"Pixel","frameSeq":7,"screenLocked":false}"#
        var legacyData = Data(CastCapabilities.packetMagic)
        legacyData.append(Data(legacyJSON.utf8))
        let legacy = CastCapabilities.decodePacket(legacyData)
        precondition(legacy != nil && legacy?.videoCodec == nil, "Legacy AMS packet must still decode")

        let v3JSON = #"{"controlsActive":true,"blockedReason":"","deviceId":"abc","deviceName":"Pixel","frameSeq":8,"screenLocked":false,"videoCodec":"h264"}"#
        var v3Data = Data(CastCapabilities.packetMagic)
        v3Data.append(Data(v3JSON.utf8))
        let v3 = CastCapabilities.decodePacket(v3Data)
        precondition(v3?.videoCodec == "h264", "Phase 3 AMS packet must decode videoCodec")
    }

    private static func testHardwareH264EncodeDecodeRoundtrip() {
        let width = 320
        let height = 240

        final class EncodedCapture: @unchecked Sendable {
            var packets: [Data] = []
        }
        let captured = EncodedCapture()

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanFalse!,
        ]
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        precondition(createStatus == noErr && session != nil, "VTCompressionSessionCreate failed: \(createStatus)")
        guard let session else { return }
        defer { VTCompressionSessionInvalidate(session) }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTCompressionSessionPrepareToEncodeFrames(session)

        var pixelBuffer: CVPixelBuffer?
        let pbStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
            &pixelBuffer
        )
        precondition(pbStatus == kCVReturnSuccess && pixelBuffer != nil, "CVPixelBufferCreate failed")
        guard let pixelBuffer else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let yPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let yPtr = yPlane.assumingMemoryBound(to: UInt8.self)
            for row in 0..<height {
                memset(yPtr + row * yStride, 128, width)
            }
        }
        if let uvPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let uvPtr = uvPlane.assumingMemoryBound(to: UInt8.self)
            for row in 0..<(height / 2) {
                memset(uvPtr + row * uvStride, 128, width)
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var infoFlags = VTEncodeInfoFlags()
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: 0, timescale: 30),
            duration: CMTime(value: 1, timescale: 30),
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary,
            infoFlagsOut: &infoFlags
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else {
                FileHandle.standardError.write(Data("Encode callback status=\(status) sample=\(sampleBuffer != nil)\n".utf8))
                return
            }
            let startCode = Data([0x00, 0x00, 0x00, 0x01])

            if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var paramCount = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil
                )
                if paramCount >= 2 {
                    var configAnnexB = Data()
                    for idx in 0..<paramCount {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        let err = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                            format, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                            parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                        )
                        if err == noErr, let ptr, size > 0 {
                            configAnnexB.append(startCode)
                            configAnnexB.append(ptr, count: size)
                        }
                    }
                    let cfgPacket = CastVideoPacket(
                        flags: CastVideoPacket.flagConfig,
                        width: width,
                        height: height,
                        annexB: configAnnexB
                    )
                    captured.packets.append(cfgPacket.encodePacket())
                }
            }

            if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                let totalLen = CMBlockBufferGetDataLength(dataBuffer)
                if totalLen > 4 {
                    var raw = Data(count: totalLen)
                    let copyErr = raw.withUnsafeMutableBytes { buf in
                        CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: totalLen, destination: buf.baseAddress!)
                    }
                    if copyErr == kCMBlockBufferNoErr {
                        var offset = 0
                        var frameAnnexB = Data()
                        while offset + 4 <= totalLen {
                            let nalLen = (Int(raw[offset]) << 24)
                                | (Int(raw[offset + 1]) << 16)
                                | (Int(raw[offset + 2]) << 8)
                                | Int(raw[offset + 3])
                            offset += 4
                            guard nalLen > 0, offset + nalLen <= totalLen else { break }
                            frameAnnexB.append(startCode)
                            frameAnnexB.append(raw[offset..<(offset + nalLen)])
                            offset += nalLen
                        }
                        if !frameAnnexB.isEmpty {
                            let framePacket = CastVideoPacket(
                                flags: CastVideoPacket.flagKeyframe,
                                width: width,
                                height: height,
                                annexB: frameAnnexB
                            )
                            captured.packets.append(framePacket.encodePacket())
                        }
                    }
                }
            }
        }
        precondition(encodeStatus == noErr, "VTCompressionSessionEncodeFrame failed: \(encodeStatus)")
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        precondition(captured.packets.count >= 2, "Expected SPS/PPS config + IDR packets, got \(captured.packets.count)")

        let decoder = CastH264Decoder()
        var decodedImage: CGImage?
        for wire in captured.packets {
            guard let packet = CastVideoPacket.decodePacket(wire) else {
                preconditionFailure("Failed to decode AMV wire packet")
            }
            if let image = decoder.decode(packet) {
                decodedImage = image
            }
        }
        guard let decodedImage else {
            preconditionFailure("CastH264Decoder did not produce a CGImage from valid H.264 Annex-B packets")
        }
        precondition(decodedImage.width == width && decodedImage.height == height,
                     "Decoded dimensions \(decodedImage.width)x\(decodedImage.height) != \(width)x\(height)")
    }
}
