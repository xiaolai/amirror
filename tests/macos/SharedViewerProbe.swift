import AppKit
import Observation
import SwiftUI

@main
@MainActor
struct SharedViewerProbe {
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        guard arguments.count == 3 else {
            print("Usage: SharedViewerProbe <adb> <serial> <scrcpy-server>")
            exit(2)
        }
        let paths = Array(arguments)
        let adb = SharedViewerADBProbe(adb: paths[0], serial: paths[1], server: paths[2])
        let application = NSApplication.shared
        let controller = ProbeWindow(adb: adb)
        application.delegate = controller
        application.setActivationPolicy(.regular)
        application.run()
    }
}

@MainActor @Observable
private final class ProbeWindow: NSObject, NSApplicationDelegate, NSWindowDelegate {
    enum Transport: String {
        case adb = "ADB"
        case helper = "Android Helper"
    }

    private let adb: SharedViewerADBProbe
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private var helper: CastListener?
    @ObservationIgnored private var helperEvents: Task<Void, Never>?
    private(set) var transport = Transport.adb
    private(set) var image: CGImage?
    private(set) var code: CGImage?
    private(set) var issue: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var expectedWindowNumber: Int?

    init(adb: SharedViewerADBProbe) { self.adb = adb }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: CastMetrics.windowWidth, height: CastMetrics.windowHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.title = "amirror Shared Viewer Probe"
        window.contentMinSize = NSSize(width: CastMetrics.minimumWidth, height: CastMetrics.minimumHeight)
        window.contentView = NSHostingView(rootView: ProbeScreen(probe: self))
        window.delegate = self
        window.isReleasedWhenClosed = false
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        expectedWindowNumber = window.windowNumber
        select(.adb)
    }

    func select(_ next: Transport) {
        generation += 1
        let current = generation
        adb.stop()
        stopHelper()
        image = nil
        issue = nil
        transport = next
        report("selected")
        switch next {
        case .adb:
            adb.start { [weak self] image in
                guard let self, self.generation == current else { return }
                self.display(image)
            } failed: { [weak self] message in
                guard let self, self.generation == current else { return }
                self.issue = message
                self.report("failed")
            }
        case .helper:
            startHelper()
        }
    }

    private func startHelper() {
        guard let address = CastAddress.available().first else {
            issue = "Connect the Mac to a local network."
            return
        }
        let (events, output) = AsyncStream<CastListener.Event>.makeStream(bufferingPolicy: .bufferingNewest(1))
        do {
            let listener = try CastListener(address: address, events: output)
            helper = listener
            helperEvents = Task { [weak self] in
                for await event in events {
                    guard let self, self.helper === listener else { return }
                    switch event {
                    case .pairing(let url): self.code = CastPairingCode.image(url)
                    case .connected: self.code = nil
                    case .frame(let image):
                        self.code = nil
                        self.display(image)
                    case .stopped(let error):
                        self.stopHelper()
                        self.image = nil
                        self.issue = error.localizedDescription
                    }
                }
            }
            listener.start()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func stopHelper() {
        helper?.stop()
        helper = nil
        helperEvents?.cancel()
        helperEvents = nil
        code = nil
    }

    private func display(_ frame: CGImage) {
        if image == nil { report("first frame \(frame.width)x\(frame.height)") }
        image = frame
    }

    func send(_ gesture: CastGesture, from start: CastPoint = .zero, to end: CastPoint = .zero) {
        guard image != nil else { return }
        switch transport {
        case .adb: adb.send(gesture, from: start, to: end)
        case .helper: helper?.send(gesture.packet(from: start, to: end))
        }
        report("input \(gesture)")
    }

    func report(_ event: String) {
        guard let window else { return }
        precondition(window.windowNumber == expectedWindowNumber)
        FileHandle.standardOutput.write(Data("\(transport.rawValue) window=\(window.windowNumber) \(event)\n".utf8))
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        generation += 1
        stopHelper()
        Task {
            await adb.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        window?.contentView = nil
    }
}

private struct ProbeScreen: View {
    let probe: ProbeWindow

    var body: some View {
        VStack(spacing: CastMetrics.spacing) {
            HStack {
                Button("Use ADB") { probe.select(.adb) }
                    .disabled(probe.transport == .adb && probe.issue == nil)
                Button("Use Android Helper") { probe.select(.helper) }
                    .disabled(probe.transport == .helper && probe.issue == nil)
            }
            Text(probe.transport.rawValue)
            Divider()
            ZStack {
                ProbeDisplay(image: probe.image, send: probe.send)
                    .id(probe.transport)
                if let issue = probe.issue {
                    Text(issue).foregroundStyle(.secondary)
                } else if let code = probe.code {
                    Image(code, scale: 1, label: Text("amirror Helper pairing QR code"))
                        .interpolation(.none)
                        .resizable()
                        .frame(width: CastMetrics.codeSize, height: CastMetrics.codeSize)
                        .padding(CastMetrics.codeMargin)
                        .background(.white)
                } else if probe.image == nil {
                    ProgressView("Waiting for Android…")
                }
            }
            HStack {
                Button("Back") { probe.send(.back) }
                Button("Home") { probe.send(.home) }
                Button("Overview") { probe.send(.overview) }
            }
            .disabled(probe.image == nil)
        }
        .padding(CastMetrics.margin)
    }
}

private struct ProbeDisplay: NSViewRepresentable {
    let image: CGImage?
    let send: (CastGesture, CastPoint, CastPoint) -> Void

    func makeNSView(context: Context) -> MirrorDisplayView {
        let view = MirrorDisplayView()
        view.setAccessibilityHelp("Click or drag to control Android.")
        return view
    }

    func updateNSView(_ view: MirrorDisplayView, context: Context) {
        view.image = image
        view.gesture = send
    }

    static func dismantleNSView(_ view: MirrorDisplayView, coordinator: ()) {
        view.gesture = nil
        view.image = nil
    }
}
