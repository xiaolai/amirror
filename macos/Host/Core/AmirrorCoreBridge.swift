import Darwin
import Foundation

/// Thread-safe Swift 6 wrapper over `libamirror_core.dylib` (`cabi-bytes` v1).
/// Serves as the sole host bridge for `adb` execution, streaming `track-devices -l`,
/// persistent `PropertyConnection` probes, and background `adb` agents.
enum AmirrorCoreBridge {
    struct AdbResult: Sendable {
        let status: Int32?
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
        let cancelled: Bool
        let stdoutTruncated: Bool
        let stderrTruncated: Bool
        let error: String?

        var succeeded: Bool {
            !timedOut && !cancelled && error == nil && status == 0
        }

        var combined: Data {
            if stderr.isEmpty { return stdout }
            if stdout.isEmpty { return stderr }
            var merged = Data(capacity: stdout.count + stderr.count)
            merged.append(stdout)
            merged.append(stderr)
            return merged
        }
    }

    struct TrackEffect: Decodable, Sendable {
        let event: String
        let epoch: UInt64
        let suppress_auto_mirror: Bool
        let allow_auto_mirror: Bool
        let device_count: UInt64
        let restarted: Bool
        let snapshot: String
    }

    enum BridgeError: LocalizedError {
        case libraryUnavailable(String)
        case abiMismatch(UInt32)
        case kernelError(Int32)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .libraryUnavailable(let detail):
                "Core library libamirror_core.dylib could not be loaded (\(detail))."
            case .abiMismatch(let version):
                "Unsupported libamirror_core ABI version \(version)."
            case .kernelError(let code):
                "Core kernel command failed (code \(code))."
            case .invalidResponse:
                "Core kernel returned an invalid response."
            }
        }
    }

    private struct RawSpinaBuf {
        var ptr: UnsafeMutablePointer<UInt8>?
        var len: Int
        var cap: Int
    }

    private typealias FnAbiVersion = @convention(c) () -> UInt32
    private typealias FnOpen = @convention(c) (
        UnsafePointer<UInt8>?,
        Int,
        UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
        UnsafeMutableRawPointer?
    ) -> Int32
    private typealias FnDispatch = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafePointer<UInt8>?,
        Int,
        UnsafeMutableRawPointer?
    ) -> Int32
    private typealias FnPollEffects = @convention(c) (
        UnsafeMutableRawPointer?,
        UInt32,
        UnsafeMutableRawPointer?
    ) -> Int32
    private typealias FnClose = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias FnBufFreeParts = @convention(c) (UnsafeMutablePointer<UInt8>?, Int, Int) -> Void
    private typealias FnAdbCancel = @convention(c) (UInt64) -> Bool

    private final class Runtime: @unchecked Sendable {
        let libHandle: UnsafeMutableRawPointer
        let kernelHandle: UnsafeMutableRawPointer
        let fnDispatch: FnDispatch
        let fnPollEffects: FnPollEffects
        let fnClose: FnClose
        let fnBufFreeParts: FnBufFreeParts
        let fnAdbCancel: FnAdbCancel

        init() throws {
            let candidates = Self.libraryCandidates()
            var loaded: UnsafeMutableRawPointer?
            var lastErr = "not found in \(candidates.joined(separator: ", "))"
            for path in candidates {
                guard FileManager.default.fileExists(atPath: path) else { continue }
                if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                    loaded = h
                    break
                }
                if let err = dlerror() {
                    lastErr = String(cString: err)
                }
            }
            guard let lib = loaded else {
                throw BridgeError.libraryUnavailable(lastErr)
            }
            func sym<T>(_ name: String, as type: T.Type) throws -> T {
                guard let ptr = dlsym(lib, name) else {
                    throw BridgeError.libraryUnavailable("missing symbol \(name)")
                }
                return unsafeBitCast(ptr, to: type)
            }
            let fnAbi = try sym("spina_kernel_abi_version", as: FnAbiVersion.self)
            let ver = fnAbi()
            guard ver == 1 else {
                dlclose(lib)
                throw BridgeError.abiMismatch(ver)
            }
            let fnOpen = try sym("spina_kernel_open", as: FnOpen.self)
            let dispatch = try sym("spina_kernel_dispatch", as: FnDispatch.self)
            let poll = try sym("spina_kernel_poll_effects", as: FnPollEffects.self)
            let close = try sym("spina_kernel_close", as: FnClose.self)
            let bufFree = try sym("amirror_buf_free_parts", as: FnBufFreeParts.self)
            let adbCancel = try sym("amirror_adb_cancel", as: FnAdbCancel.self)

            var handle: UnsafeMutableRawPointer?
            var outBuf = RawSpinaBuf(ptr: nil, len: 0, cap: 0)
            let rc = withUnsafeMutablePointer(to: &outBuf) { bufPtr in
                fnOpen(nil, 0, &handle, UnsafeMutableRawPointer(bufPtr))
            }
            if outBuf.ptr != nil { bufFree(outBuf.ptr, outBuf.len, outBuf.cap) }
            guard rc == 0, let opened = handle else {
                dlclose(lib)
                throw BridgeError.kernelError(rc)
            }
            libHandle = lib
            kernelHandle = opened
            fnDispatch = dispatch
            fnPollEffects = poll
            fnClose = close
            fnBufFreeParts = bufFree
            fnAdbCancel = adbCancel
        }

        private static func libraryCandidates() -> [String] {
            var paths: [String] = []
            if let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_DYLIB"], !env.isEmpty {
                paths.append(env)
            }
            if let fw = Bundle.main.privateFrameworksURL?.appendingPathComponent("libamirror_core.dylib").path {
                paths.append(fw)
            }
            if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
                paths.append(execDir.appendingPathComponent("../Frameworks/libamirror_core.dylib").standardizedFileURL.path)
            }
            let cwd = FileManager.default.currentDirectoryPath
            paths.append(cwd + "/target/release/libamirror_core.dylib")
            paths.append(cwd + "/target/debug/libamirror_core.dylib")
            paths.append(cwd + "/generated/artifacts/macos.dylib")
            return paths
        }

        func dispatch(_ payload: [String: Any]) throws -> [String: Any] {
            let encoded = try JSONSerialization.data(withJSONObject: payload)
            var outBuf = RawSpinaBuf(ptr: nil, len: 0, cap: 0)
            let rc = encoded.withUnsafeBytes { raw -> Int32 in
                let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                return withUnsafeMutablePointer(to: &outBuf) { bufPtr in
                    fnDispatch(kernelHandle, ptr, raw.count, UnsafeMutableRawPointer(bufPtr))
                }
            }
            defer {
                if outBuf.ptr != nil { fnBufFreeParts(outBuf.ptr, outBuf.len, outBuf.cap) }
            }
            guard rc == 0 else {
                throw BridgeError.kernelError(rc)
            }
            guard let ptr = outBuf.ptr, outBuf.len > 0 else {
                throw BridgeError.invalidResponse
            }
            let data = Data(bytes: ptr, count: outBuf.len)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw BridgeError.invalidResponse
            }
            return obj
        }

        func pollEffects(maxItems: UInt32) throws -> [TrackEffect] {
            var outBuf = RawSpinaBuf(ptr: nil, len: 0, cap: 0)
            let rc = withUnsafeMutablePointer(to: &outBuf) { bufPtr in
                fnPollEffects(kernelHandle, maxItems, UnsafeMutableRawPointer(bufPtr))
            }
            defer {
                if outBuf.ptr != nil { fnBufFreeParts(outBuf.ptr, outBuf.len, outBuf.cap) }
            }
            guard rc == 0 else {
                throw BridgeError.kernelError(rc)
            }
            guard let ptr = outBuf.ptr, outBuf.len > 0 else {
                return []
            }
            let data = Data(bytes: ptr, count: outBuf.len)
            return try JSONDecoder().decode([TrackEffect].self, from: data)
        }
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var cachedRuntime: Runtime?
    private nonisolated(unsafe) static var nextReqID: UInt64 = 1

    private static func allocateRequestID() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let id = nextReqID
        nextReqID &+= 1
        if nextReqID == 0 { nextReqID = 1 }
        return id
    }

    private static func runtime() throws -> Runtime {
        lock.lock()
        defer { lock.unlock() }
        if let existing = cachedRuntime { return existing }
        let created = try Runtime()
        cachedRuntime = created
        return created
    }

    static func cancelRequest(_ requestID: UInt64) -> Bool {
        guard let rt = try? runtime() else { return false }
        return rt.fnAdbCancel(requestID)
    }

    static func runAdbSync(
        adbPath: String,
        host: String = "127.0.0.1",
        port: Int = 5037,
        pinHost: Bool = true,
        arguments: [String],
        stdinData: Data? = nil,
        timeout: TimeInterval = 15,
        maxBytes: Int = 16 * 1024 * 1024,
        requestID: UInt64? = nil
    ) throws -> AdbResult {
        let rt = try runtime()
        var payload: [String: Any] = [
            "op": "adb_exec",
            "adb_path": adbPath,
            "host": host,
            "port": port,
            "pin_host": pinHost,
            "args": arguments,
            "timeout_ms": max(1, Int((timeout * 1000).rounded())),
            "max_bytes": max(1024, maxBytes),
        ]
        if let requestID {
            payload["request_id"] = requestID
        }
        if let stdinData {
            payload["stdin_b64"] = stdinData.base64EncodedString()
        }
        let resp = try rt.dispatch(payload)
        let status = (resp["status"] as? NSNumber)?.int32Value
        let stdoutB64 = resp["stdout_b64"] as? String ?? ""
        let stderrB64 = resp["stderr_b64"] as? String ?? ""
        let stdout = Data(base64Encoded: stdoutB64) ?? Data()
        let stderr = Data(base64Encoded: stderrB64) ?? Data()
        return AdbResult(
            status: status,
            stdout: stdout,
            stderr: stderr,
            timedOut: (resp["timed_out"] as? Bool) ?? false,
            cancelled: (resp["cancelled"] as? Bool) ?? false,
            stdoutTruncated: (resp["stdout_truncated"] as? Bool) ?? false,
            stderrTruncated: (resp["stderr_truncated"] as? Bool) ?? false,
            error: resp["error"] as? String
        )
    }

    static func runAdb(
        adbPath: String,
        host: String = "127.0.0.1",
        port: Int = 5037,
        pinHost: Bool = true,
        arguments: [String],
        stdinData: Data? = nil,
        timeout: TimeInterval = 15,
        maxBytes: Int = 16 * 1024 * 1024
    ) async throws -> AdbResult {
        let reqID = allocateRequestID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let res = try await Task.detached(priority: .utility) {
                try runAdbSync(
                    adbPath: adbPath,
                    host: host,
                    port: port,
                    pinHost: pinHost,
                    arguments: arguments,
                    stdinData: stdinData,
                    timeout: timeout,
                    maxBytes: maxBytes,
                    requestID: reqID
                )
            }.value
            if res.cancelled || Task.isCancelled {
                throw CancellationError()
            }
            return res
        } onCancel: {
            _ = cancelRequest(reqID)
        }
    }

    static func dedupSelectTransport(
        sameSerial: Bool,
        aOnline: Bool,
        aIsUSB: Bool,
        aActiveMirror: Bool,
        aPinned: Bool,
        bOnline: Bool,
        bIsUSB: Bool,
        bActiveMirror: Bool,
        bPinned: Bool
    ) -> UInt64? {
        guard let rt = try? runtime(),
              let resp = try? rt.dispatch([
                  "op": "dedup_select",
                  "same_serial": sameSerial ? 1 : 0,
                  "a_online": aOnline ? 1 : 0,
                  "a_is_usb": aIsUSB ? 1 : 0,
                  "a_active_mirror": aActiveMirror ? 1 : 0,
                  "a_pinned": aPinned ? 1 : 0,
                  "b_online": bOnline ? 1 : 0,
                  "b_is_usb": bIsUSB ? 1 : 0,
                  "b_active_mirror": bActiveMirror ? 1 : 0,
                  "b_pinned": bPinned ? 1 : 0,
              ]) else {
            return nil
        }
        return (resp["decision"] as? NSNumber)?.uint64Value
    }

    static func spawnAdbBackground(
        adbPath: String,
        host: String = "127.0.0.1",
        port: Int = 5037,
        pinHost: Bool = true,
        arguments: [String]
    ) throws -> UInt64 {
        let rt = try runtime()
        let resp = try rt.dispatch([
            "op": "adb_bg_spawn",
            "adb_path": adbPath,
            "host": host,
            "port": port,
            "pin_host": pinHost,
            "args": arguments,
        ])
        guard (resp["ok"] as? Bool) == true, let id = (resp["handle"] as? NSNumber)?.uint64Value else {
            throw BridgeError.invalidResponse
        }
        return id
    }

    static func isBackgroundRunning(_ handle: UInt64) -> Bool {
        guard let rt = try? runtime(),
              let resp = try? rt.dispatch(["op": "adb_bg_running", "handle": handle]) else {
            return false
        }
        return (resp["running"] as? Bool) ?? false
    }

    static func stopBackground(_ handle: UInt64) {
        guard let rt = try? runtime() else { return }
        _ = try? rt.dispatch(["op": "adb_bg_stop", "handle": handle])
    }

    static func openPropertyConnection(
        adbPath: String,
        port: Int,
        targetArgs: [String],
        query: String,
        delimiterCount: Int,
        timeout: TimeInterval = 4
    ) -> (UInt64, Data)? {
        guard let rt = try? runtime(),
              let resp = try? rt.dispatch([
                  "op": "adb_prop_open",
                  "adb_path": adbPath,
                  "port": port,
                  "target_args": targetArgs,
                  "query": query,
                  "delimiter_count": delimiterCount,
                  "timeout_ms": max(1, Int((timeout * 1000).rounded())),
              ]),
              (resp["ok"] as? Bool) == true,
              let id = (resp["handle"] as? NSNumber)?.uint64Value,
              let dataB64 = resp["data_b64"] as? String,
              let data = Data(base64Encoded: dataB64) else {
            return nil
        }
        return (id, data)
    }

    static func pingPropertyConnection(_ handle: UInt64, timeout: TimeInterval = 1) -> Bool {
        guard let rt = try? runtime(),
              let resp = try? rt.dispatch([
                  "op": "adb_prop_ping",
                  "handle": handle,
                  "timeout_ms": max(1, Int((timeout * 1000).rounded())),
              ]) else {
            return false
        }
        return (resp["alive"] as? Bool) ?? false
    }

    static func closePropertyConnection(_ handle: UInt64) {
        guard let rt = try? runtime() else { return }
        _ = try? rt.dispatch(["op": "adb_prop_close", "handle": handle])
    }

    static func startTrackDevices(adbPath: String, port: Int) throws {
        let rt = try runtime()
        let resp = try rt.dispatch([
            "op": "track_stream_start",
            "adb_path": adbPath,
            "port": port,
        ])
        guard (resp["ok"] as? Bool) == true else {
            throw BridgeError.invalidResponse
        }
    }

    static func stopTrackDevices() {
        guard let rt = try? runtime() else { return }
        _ = try? rt.dispatch(["op": "track_stream_stop"])
    }

    static func pollEffects(maxItems: UInt32 = 32) throws -> [TrackEffect] {
        try runtime().pollEffects(maxItems: maxItems)
    }
}
