import CAmirrorCore
import Darwin
import Foundation

public enum ColorMatrixTag: UInt8, Sendable, Equatable {
    case bt601 = 0
    case bt709 = 1
    case bt2020 = 2
}

public struct VideoColorSpaceTag: Sendable, Equatable {
    public let matrix: ColorMatrixTag
    public let fullRange: Bool

    public init(matrix: ColorMatrixTag = .bt709, fullRange: Bool = false) {
        self.matrix = matrix
        self.fullRange = fullRange
    }

    public init(rawMatrix: UInt8, rawRange: UInt8) {
        self.matrix = ColorMatrixTag(rawValue: rawMatrix) ?? .bt709
        self.fullRange = rawRange != 0
    }
}

public struct VideoPacketMeta: Sendable, Equatable {
    public let sessionId: UInt64
    public let ptsUs: UInt64
    public let frameSeq: UInt64
    public let width: Int
    public let height: Int
    public let cropLeft: Int
    public let cropTop: Int
    public let cropRight: Int
    public let cropBottom: Int
    public let codec: UInt8
    public let flags: UInt8
    public let colorSpace: VideoColorSpaceTag

    public init(
        sessionId: UInt64,
        ptsUs: UInt64,
        frameSeq: UInt64,
        width: Int,
        height: Int,
        cropLeft: Int,
        cropTop: Int,
        cropRight: Int,
        cropBottom: Int,
        codec: UInt8,
        flags: UInt8,
        colorSpace: VideoColorSpaceTag
    ) {
        self.sessionId = sessionId
        self.ptsUs = ptsUs
        self.frameSeq = frameSeq
        self.width = width
        self.height = height
        self.cropLeft = cropLeft
        self.cropTop = cropTop
        self.cropRight = cropRight
        self.cropBottom = cropBottom
        self.codec = codec
        self.flags = flags
        self.colorSpace = colorSpace
    }

    public var isConfig: Bool { (flags & UInt8(AMIRROR_VIDEO_FLAG_CONFIG.rawValue)) != 0 }
    public var isKeyframe: Bool { (flags & UInt8(AMIRROR_VIDEO_FLAG_KEYFRAME.rawValue)) != 0 }
    public var isHevc: Bool { codec == UInt8(AMIRROR_CODEC_HEVC.rawValue) }
}

public enum AmirrorCoreError: Error, Equatable, Sendable {
    case libraryNotFound
    case missingSymbol(String)
    case abiMismatch(expected: UInt32, actual: UInt32)
    case callFailed(Int32)
    case invalidResponse
}

public final class AmirrorCoreClient: @unchecked Sendable {
    public enum StatusEvent: UInt32, Sendable {
        case connecting = 0
        case connected = 1
        case clipboard = 2
        case noData = 3
        case undecodable = 4
        case teardownError = 5
        case audioUnsupported = 6
        case disconnected = 7
        case recordingSaved = 8
        case recordingPartial = 9
        case recordingCorrupt = 10
        case reconnecting = 11
    }

    public struct AdbExecResult: Sendable {
        public let ok: Bool
        public let status: Int32?
        public let stdout: Data
        public let stderr: Data
        public let stdoutTruncated: Bool
        public let stderrTruncated: Bool
        public let error: String?

        public init(
            ok: Bool,
            status: Int32?,
            stdout: Data,
            stderr: Data,
            stdoutTruncated: Bool = false,
            stderrTruncated: Bool = false,
            error: String? = nil
        ) {
            self.ok = ok
            self.status = status
            self.stdout = stdout
            self.stderr = stderr
            self.stdoutTruncated = stdoutTruncated
            self.stderrTruncated = stderrTruncated
            self.error = error
        }
    }

    private typealias AbiVersionFn = @convention(c) () -> UInt32
    private typealias OpenFn = @convention(c) (
        UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<SpinaBuf>?
    ) -> Int32
    private typealias DispatchFn = @convention(c) (
        UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<SpinaBuf>?
    ) -> Int32
    private typealias SnapshotFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<SpinaBuf>?) -> Int32
    private typealias PollEffectsFn = @convention(c) (UnsafeMutableRawPointer?, UInt32, UnsafeMutablePointer<SpinaBuf>?) -> Int32
    private typealias CloseFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias FreeBufFn = @convention(c) (SpinaBuf) -> Void
    private typealias AudioReadFn = @convention(c) (UInt64, UnsafeMutablePointer<Float>?, UInt32) -> UInt32
    private typealias SetVideoCbFn = @convention(c) (UInt64, amirror_video_callback_t?, UnsafeMutableRawPointer?) -> Int32
    private typealias SetStatusCbFn = @convention(c) (UInt64, amirror_status_callback_t?, UnsafeMutableRawPointer?) -> Int32
    private typealias SendInputFn = @convention(c) (UnsafePointer<amirror_input_event_t>?) -> Int32
    private typealias SessionStartFn = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias SessionStopFn = @convention(c) (UInt64) -> Int32
    private typealias ScreenPowerFn = @convention(c) (UInt64, UInt8) -> Int32
    private typealias RecStartFn = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias RecStopFn = @convention(c) (UInt64) -> Int32
    private typealias SetClipFn = @convention(c) (UInt64, UInt64, UInt8, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias SetClipPrivacyFn = @convention(c) (UInt64, UInt32, UInt8) -> Int32
    private typealias GetClipFn = @convention(c) (UInt64, UInt8) -> Int32
    private typealias InjectTextFn = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias KeyboardModeFn = @convention(c) (UInt64) -> Int32
    private typealias NotifyFrameDecodedFn = @convention(c) (UInt64) -> Int32
    private typealias SessionAllocFn = @convention(c) (UInt64) -> UInt64
    private typealias SessionReleaseFn = @convention(c) (UInt64) -> Int32
    private typealias ParseActiveDisplayFn = @convention(c) (UnsafePointer<UInt8>?, Int) -> Int32

    private var dylib: UnsafeMutableRawPointer?
    private let fnOpen: OpenFn
    private let fnDispatch: DispatchFn
    private let fnSnapshot: SnapshotFn
    private let fnPollEffects: PollEffectsFn
    private let fnClose: CloseFn
    private let fnFreeBuf: FreeBufFn
    private let fnAudioRead: AudioReadFn
    private let fnSetVideoCb: SetVideoCbFn
    private let fnSetStatusCb: SetStatusCbFn
    private let fnSendInput: SendInputFn
    private let fnSessionStart: SessionStartFn
    private let fnSessionStop: SessionStopFn
    private let fnScreenPower: ScreenPowerFn
    private let fnRecStart: RecStartFn
    private let fnRecStop: RecStopFn
    private let fnSetClip: SetClipFn
    private let fnSetClipPrivacy: SetClipPrivacyFn
    private let fnGetClip: GetClipFn
    private let fnInjectText: InjectTextFn
    private let fnKeyboardMode: KeyboardModeFn
    private let fnNotifyFrameDecoded: NotifyFrameDecodedFn
    private let fnSessionAlloc: SessionAllocFn
    private let fnSessionRelease: SessionReleaseFn
    private let fnParseActiveDisplay: ParseActiveDisplayFn

    public let kernelAbiVersion: UInt32
    public let mediaAbiVersion: UInt32
    public private(set) var handle: UnsafeMutableRawPointer?
    public private(set) var sessionId: UInt64 = 0

    public static func defaultSearchPaths() -> [String] {
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"], !env.isEmpty {
            candidates.append(env)
        }
        if let fw = Bundle.main.privateFrameworksURL {
            candidates.append(fw.appendingPathComponent("libamirror_core.dylib").path)
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments.first ?? ".").deletingLastPathComponent()
        candidates.append(execDir.appendingPathComponent("libamirror_core.dylib").path)
        candidates.append(execDir.appendingPathComponent("../Frameworks/libamirror_core.dylib").path)
        let cwd = FileManager.default.currentDirectoryPath
        candidates.append("\(cwd)/target/release/libamirror_core.dylib")
        candidates.append("\(cwd)/target/debug/libamirror_core.dylib")
        candidates.append("\(cwd)/../../target/release/libamirror_core.dylib")
        candidates.append("\(cwd)/../../target/debug/libamirror_core.dylib")
        return candidates
    }

    public init(libraryPath: String? = nil) throws {
        let paths = libraryPath.map { [$0] } ?? Self.defaultSearchPaths()
        var loaded: UnsafeMutableRawPointer?
        for path in paths where FileManager.default.fileExists(atPath: path) {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                loaded = h
                break
            }
        }
        guard let rawDylib = loaded else { throw AmirrorCoreError.libraryNotFound }
        // Keep `self.dylib = nil` until every stored property is initialized; Swift does NOT run
        // `deinit` for throws before initialization completes, so local `dlclose(rawDylib)` closes
        // exactly once on pre-init errors, and `closeDylib()` closes once post-init!
        func sym<T>(_ name: String, as type: T.Type) throws -> T {
            guard let ptr = dlsym(rawDylib, name) else {
                dlclose(rawDylib)
                throw AmirrorCoreError.missingSymbol(name)
            }
            return unsafeBitCast(ptr, to: T.self)
        }

        let fnKernelAbi = try sym("spina_kernel_abi_version", as: AbiVersionFn.self)
        let fnMediaAbi = try sym("amirror_media_abi_version", as: AbiVersionFn.self)
        let kAbi = fnKernelAbi()
        let mAbi = fnMediaAbi()
        guard kAbi == UInt32(SPINA_KERNEL_ABI_VERSION) else {
            dlclose(rawDylib)
            throw AmirrorCoreError.abiMismatch(expected: UInt32(SPINA_KERNEL_ABI_VERSION), actual: kAbi)
        }
        guard mAbi == UInt32(AMIRROR_MEDIA_ABI_VERSION) else {
            dlclose(rawDylib)
            throw AmirrorCoreError.abiMismatch(expected: UInt32(AMIRROR_MEDIA_ABI_VERSION), actual: mAbi)
        }
        self.kernelAbiVersion = kAbi
        self.mediaAbiVersion = mAbi

        self.fnOpen = try sym("spina_kernel_open", as: OpenFn.self)
        self.fnDispatch = try sym("spina_kernel_dispatch", as: DispatchFn.self)
        self.fnSnapshot = try sym("spina_kernel_snapshot", as: SnapshotFn.self)
        self.fnPollEffects = try sym("spina_kernel_poll_effects", as: PollEffectsFn.self)
        self.fnClose = try sym("spina_kernel_close", as: CloseFn.self)
        self.fnFreeBuf = try sym("spina_buf_free", as: FreeBufFn.self)
        self.fnAudioRead = try sym("amirror_audio_read", as: AudioReadFn.self)
        self.fnSetVideoCb = try sym("amirror_set_video_callback", as: SetVideoCbFn.self)
        self.fnSetStatusCb = try sym("amirror_set_status_callback", as: SetStatusCbFn.self)
        self.fnSendInput = try sym("amirror_send_input", as: SendInputFn.self)
        self.fnSessionStart = try sym("amirror_session_start", as: SessionStartFn.self)
        self.fnSessionStop = try sym("amirror_session_stop", as: SessionStopFn.self)
        self.fnScreenPower = try sym("amirror_session_set_screen_power", as: ScreenPowerFn.self)
        self.fnRecStart = try sym("amirror_session_start_recording", as: RecStartFn.self)
        self.fnRecStop = try sym("amirror_session_stop_recording", as: RecStopFn.self)
        self.fnSetClip = try sym("amirror_session_set_clipboard", as: SetClipFn.self)
        self.fnSetClipPrivacy = try sym("amirror_session_set_clipboard_privacy", as: SetClipPrivacyFn.self)
        self.fnGetClip = try sym("amirror_session_get_clipboard", as: GetClipFn.self)
        self.fnInjectText = try sym("amirror_session_inject_text", as: InjectTextFn.self)
        self.fnKeyboardMode = try sym("amirror_session_keyboard_mode", as: KeyboardModeFn.self)
        self.fnNotifyFrameDecoded = try sym("amirror_session_notify_frame_decoded", as: NotifyFrameDecodedFn.self)
        self.fnSessionAlloc = try sym("amirror_session_alloc", as: SessionAllocFn.self)
        self.fnSessionRelease = try sym("amirror_session_release", as: SessionReleaseFn.self)
        self.fnParseActiveDisplay = try sym("amirror_parse_active_display", as: ParseActiveDisplayFn.self)
        self.dylib = rawDylib

        var outHandle: UnsafeMutableRawPointer?
        var outBuf = SpinaBuf(ptr: nil, len: 0, cap: 0)
        let rc = fnOpen(nil, 0, &outHandle, &outBuf)
        guard rc == 0, let rawHandle = outHandle else {
            // Free Rust-allocated buffer BEFORE closing dylib, and nil `self.dylib` so `deinit` never double-closes!
            fnFreeBuf(outBuf)
            closeDylib()
            throw AmirrorCoreError.callFailed(rc)
        }
        defer { fnFreeBuf(outBuf) }
        self.handle = rawHandle
        if let ptr = outBuf.ptr, outBuf.len > 0 {
            let data = Data(bytes: ptr, count: outBuf.len)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sid = obj["session_id"] as? NSNumber {
                self.sessionId = sid.uint64Value
            }
        }
    }

    private func closeDylib() {
        if let d = dylib {
            dylib = nil
            dlclose(d)
        }
    }

    deinit {
        if let h = handle {
            handle = nil
            fnClose(h)
        }
        closeDylib()
    }

    public func allocMirrorSession() -> UInt64 {
        fnSessionAlloc(sessionId)
    }

    @discardableResult
    public func releaseMirrorSession(_ sid: UInt64) -> Int32 {
        fnSessionRelease(sid)
    }

    public func parseActiveDisplay(from dumpsys: String) -> Int32? {
        let data = Data(dumpsys.utf8)
        let rc = data.withUnsafeBytes { raw in
            fnParseActiveDisplay(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        return rc >= 0 ? rc : nil
    }

    public func dispatchJSON(_ payload: [String: Any]) throws -> Data {
        guard let h = handle else { throw AmirrorCoreError.callFailed(-1) }
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        var outBuf = SpinaBuf(ptr: nil, len: 0, cap: 0)
        let rc = reqData.withUnsafeBytes { raw in
            fnDispatch(h, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &outBuf)
        }
        defer { fnFreeBuf(outBuf) }
        guard rc == 0 else { throw AmirrorCoreError.callFailed(rc) }
        guard let ptr = outBuf.ptr else { return Data() }
        return Data(bytes: ptr, count: outBuf.len)
    }

    public func snapshotJSON() throws -> Data {
        guard let h = handle else { throw AmirrorCoreError.callFailed(-1) }
        var outBuf = SpinaBuf(ptr: nil, len: 0, cap: 0)
        let rc = fnSnapshot(h, &outBuf)
        defer { fnFreeBuf(outBuf) }
        guard rc == 0 else { throw AmirrorCoreError.callFailed(rc) }
        guard let ptr = outBuf.ptr else { return Data() }
        return Data(bytes: ptr, count: outBuf.len)
    }

    public func readAudioFrames(sessionId overrideId: UInt64? = nil, into outPtr: UnsafeMutablePointer<Float>, frameCount: UInt32) -> UInt32 {
        let sid = overrideId ?? sessionId
        guard sid != 0 else { return 0 }
        return fnAudioRead(sid, outPtr, frameCount)
    }

    public func setVideoCallback(sessionId overrideId: UInt64? = nil, _ cb: amirror_video_callback_t?, userData: UnsafeMutableRawPointer?) -> Int32 {
        fnSetVideoCb(overrideId ?? sessionId, cb, userData)
    }

    public func setStatusCallback(sessionId overrideId: UInt64? = nil, _ cb: amirror_status_callback_t?, userData: UnsafeMutableRawPointer?) -> Int32 {
        fnSetStatusCb(overrideId ?? sessionId, cb, userData)
    }

    public func sendInput(sessionId overrideId: UInt64? = nil, _ event: inout amirror_input_event_t) -> Int32 {
        event.session_id = overrideId ?? sessionId
        return withUnsafePointer(to: &event) { fnSendInput($0) }
    }

    public func startSession(sessionId overrideId: UInt64? = nil, configJSON: Data) -> Int32 {
        let sid = overrideId ?? sessionId
        return configJSON.withUnsafeBytes { raw in
            fnSessionStart(sid, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    public func stopSession(sessionId overrideId: UInt64? = nil) -> Int32 {
        fnSessionStop(overrideId ?? sessionId)
    }

    public func setScreenPower(sessionId overrideId: UInt64? = nil, on: Bool) -> Int32 {
        fnScreenPower(overrideId ?? sessionId, on ? 1 : 0)
    }

    public func startRecording(sessionId overrideId: UInt64? = nil, path: String) -> Int32 {
        let sid = overrideId ?? sessionId
        let data = Data(path.utf8)
        return data.withUnsafeBytes { raw in
            fnRecStart(sid, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    public func stopRecording(sessionId overrideId: UInt64? = nil) -> Int32 {
        fnRecStop(overrideId ?? sessionId)
    }

    public func setClipboard(sessionId overrideId: UInt64? = nil, sequence: UInt64, paste: Bool, text: String) -> Int32 {
        let sid = overrideId ?? sessionId
        let data = Data(text.utf8)
        return data.withUnsafeBytes { raw in
            fnSetClip(sid, sequence, paste ? 1 : 0, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    @discardableResult
    public func setClipboardPrivacy(sessionId overrideId: UInt64? = nil, syncMode: UInt32, screenLocked: Bool) -> Int32 {
        fnSetClipPrivacy(overrideId ?? sessionId, syncMode, screenLocked ? 1 : 0)
    }

    public func getClipboard(sessionId overrideId: UInt64? = nil, copyKey: UInt8 = 0) -> Int32 {
        fnGetClip(overrideId ?? sessionId, copyKey)
    }

    public func injectText(sessionId overrideId: UInt64? = nil, _ text: String) -> Int32 {
        let sid = overrideId ?? sessionId
        let data = Data(text.utf8)
        return data.withUnsafeBytes { raw in
            fnInjectText(sid, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    /// Returns `0` for UHID boot-keyboard mode, `1` for SDK `INJECT_KEYCODE` fallback, or `<0` on error.
    public func sessionKeyboardMode(sessionId overrideId: UInt64? = nil) -> Int32 {
        fnKeyboardMode(overrideId ?? sessionId)
    }

    @discardableResult
    public func notifyFrameDecoded(sessionId overrideId: UInt64? = nil) -> Int32 {
        fnNotifyFrameDecoded(overrideId ?? sessionId)
    }

    public func adbExec(
        adbPath: String,
        port: UInt16 = 5037,
        args: [String],
        timeoutMs: UInt64 = 10_000,
        maxBytes: Int = 4 * 1024 * 1024
    ) throws -> AdbExecResult {
        let respData = try dispatchJSON([
            "op": "adb_exec",
            "adb_path": adbPath,
            "host": "127.0.0.1",
            "port": Int(port),
            "pin_host": true,
            "args": args,
            "timeout_ms": timeoutMs,
            "max_bytes": maxBytes,
        ])
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw AmirrorCoreError.invalidResponse
        }
        let ok = obj["ok"] as? Bool ?? false
        let status = (obj["status"] as? NSNumber)?.int32Value
        let stdoutB64 = obj["stdout_b64"] as? String ?? ""
        let stderrB64 = obj["stderr_b64"] as? String ?? ""
        let stdout = Data(base64Encoded: stdoutB64) ?? Data()
        let stderr = Data(base64Encoded: stderrB64) ?? Data()
        let stdoutTruncated = obj["stdout_truncated"] as? Bool ?? false
        let stderrTruncated = obj["stderr_truncated"] as? Bool ?? false
        let err = obj["error"] as? String
        return AdbExecResult(
            ok: ok,
            status: status,
            stdout: stdout,
            stderr: stderr,
            stdoutTruncated: stdoutTruncated,
            stderrTruncated: stderrTruncated,
            error: err
        )
    }

    public nonisolated static func staticAudioPull(
        rawClient: UnsafeMutableRawPointer?,
        sessionId: UInt64,
        outBuffer: UnsafeMutablePointer<Float>?,
        frameCount: UInt32
    ) -> UInt32 {
        guard let rawClient, let outBuffer else { return 0 }
        let client = Unmanaged<AmirrorCoreClient>.fromOpaque(rawClient).takeUnretainedValue()
        return client.readAudioFrames(sessionId: sessionId, into: outBuffer, frameCount: frameCount)
    }
}
