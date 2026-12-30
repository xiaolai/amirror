import AmirrorCoreFFI
import AppKit
import CAmirrorCore
import Foundation

/// Pure AppKit mirror window controller (`NSToolbar` `.unifiedCompact`, `titleVisibility = .hidden`,
/// native traffic lights intact). Avoids SwiftUI toolbar KVO crashes on macOS 27.
@MainActor
public final class MirrorWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private static let toolbarIdentifier = NSToolbar.Identifier("local.adbmirror.mirror.toolbar")
    private static let itemBack = NSToolbarItem.Identifier("mirror.back")
    private static let itemHome = NSToolbarItem.Identifier("mirror.home")
    private static let itemRecents = NSToolbarItem.Identifier("mirror.recents")
    private static let itemScreenOff = NSToolbarItem.Identifier("mirror.screenOff")
    private static let itemZoom = NSToolbarItem.Identifier("mirror.zoom")
    private static let itemPin = NSToolbarItem.Identifier("mirror.pin")

    private let client: AmirrorCoreClient
    private let videoView: MetalVideoView
    private let decoder: VideoDecoder
    private let audio: AudioOutputEngine
    private var nativeSize = CGSize(width: 1080, height: 2400)
    private var screenOff = false
    private var pinned = false
    private var cmdHeld = false
    private var heldKeyCodes = Set<UInt16>()

    public var onClose: (() -> Void)?

    public init(title: String, client: AmirrorCoreClient) {
        self.client = client
        let initialRect = NSRect(
            x: 0,
            y: 0,
            width: MirrorMetrics.initialVideoWidth,
            height: MirrorMetrics.initialVideoHeight
        )
        let win = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = title
        win.titleVisibility = .hidden
        win.toolbarStyle = .unifiedCompact
        win.isReleasedWhenClosed = false
        win.center()

        let mv = MetalVideoView(frame: initialRect)
        self.videoView = mv
        self.audio = AudioOutputEngine(client: client)
        self.decoder = VideoDecoder { [weak mv] decoded in
            Task { @MainActor in
                mv?.present(frame: decoded)
            }
        }
        win.contentView = mv

        super.init(window: win)
        win.delegate = self

        let bar = NSToolbar(identifier: Self.toolbarIdentifier)
        bar.delegate = self
        bar.displayMode = .iconOnly
        bar.allowsUserCustomization = false
        win.toolbar = bar

        wireVideoCallbacks()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func wireVideoCallbacks() {
        videoView.onPointerEvent = { [weak self] event in
            self?.forwardPointer(event)
        }
        videoView.onKeyEvent = { [weak self] event, isDown in
            self?.forwardKey(event, isDown: isDown)
        }
        videoView.onFlagsChangedEvent = { [weak self] event in
            self?.handleFlagsChanged(event)
        }
        videoView.onFocusLost = { [weak self] in
            self?.releaseAllHeldKeys()
        }
    }

    public func submitEncodedPacket(meta: VideoPacketMeta, data: Data) {
        if meta.width > 1, meta.height > 1 {
            nativeSize = CGSize(width: meta.width, height: meta.height)
        }
        decoder.submitAnnexB(meta: meta, data: data)
    }

    public func applyZoom(_ action: MirrorWindowZoom.Action) {
        guard let window, let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let chrome = CGSize(
            width: window.frame.width - videoView.bounds.width,
            height: window.frame.height - videoView.bounds.height
        )
        guard let plan = MirrorWindowZoom.plan(
            nativePixels: nativeSize,
            backingScale: window.backingScaleFactor,
            chrome: chrome,
            frame: window.frame,
            visible: visible,
            currentContent: videoView.bounds.size,
            action: action,
            minimumContentWidth: MirrorMetrics.defaultToolbarMinWidth
        ) else { return }
        window.setFrame(plan.frame, display: true, animate: false)
    }

    public func togglePin() {
        pinned.toggle()
        window?.level = pinned ? .floating : .normal
    }

    public func toggleScreenOff() {
        screenOff.toggle()
        _ = client.setScreenPower(on: !screenOff)
    }

    public func releaseAllHeldKeys() {
        for keyCode in heldKeyCodes {
            sendKeycode(action: 1, keycode: Int32(keyCode))
        }
        heldKeyCodes.removeAll()
        cmdHeld = false
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        cmdHeld = event.modifierFlags.contains(.command)
        // CapsLock on macOS fires only via flagsChanged (keyCode 57) -> emit toggle down+up.
        if event.keyCode == 57 {
            sendKeycode(action: 0, keycode: MirrorMetrics.controlKeycodeCapsLock)
            sendKeycode(action: 1, keycode: MirrorMetrics.controlKeycodeCapsLock)
        }
    }

    private func forwardKey(_ event: NSEvent, isDown: Bool) {
        let code = Int32(event.keyCode)
        if isDown {
            if cmdHeld {
                // Cmd+key emits immediate synthetic key-up to prevent stuck keys.
                sendKeycode(action: 0, keycode: code)
                sendKeycode(action: 1, keycode: code)
            } else {
                heldKeyCodes.insert(event.keyCode)
                sendKeycode(action: 0, keycode: code)
            }
        } else {
            heldKeyCodes.remove(event.keyCode)
            sendKeycode(action: 1, keycode: code)
        }
    }

    private func forwardPointer(_ event: NSEvent) {
        let pt = videoView.convert(event.locationInWindow, from: nil)
        let w = max(1, videoView.bounds.width)
        let h = max(1, videoView.bounds.height)
        let nx = Double(max(0, min(1, pt.x / w)))
        let ny = Double(max(0, min(1, 1 - (pt.y / h))))
        if event.type == .scrollWheel {
            var ev = amirror_input_event_t(
                session_id: client.sessionId,
                kind: AMIRROR_INPUT_SCROLL.rawValue,
                action: 0,
                arg0: Int32(nativeSize.width),
                arg1: Int32(nativeSize.height),
                x: Double(event.scrollingDeltaX),
                y: Double(event.scrollingDeltaY),
                data: nil,
                len: 0
            )
            _ = client.sendInput(&ev)
            return
        }
        let action: UInt32
        switch event.type {
        case .leftMouseDown: action = 0
        case .leftMouseUp: action = 1
        default: action = 2
        }
        var ev = amirror_input_event_t(
            session_id: client.sessionId,
            kind: AMIRROR_INPUT_TOUCH.rawValue,
            action: action,
            arg0: Int32(nativeSize.width),
            arg1: Int32(nativeSize.height),
            x: nx,
            y: ny,
            data: nil,
            len: 0
        )
        _ = client.sendInput(&ev)
    }

    private func sendKeycode(action: UInt32, keycode: Int32) {
        var ev = amirror_input_event_t(
            session_id: client.sessionId,
            kind: AMIRROR_INPUT_KEYCODE.rawValue,
            action: action,
            arg0: keycode,
            arg1: 0,
            x: 0,
            y: 0,
            data: nil,
            len: 0
        )
        _ = client.sendInput(&ev)
    }

    private func sendDisplayAction(_ action: UInt32) {
        var ev = amirror_input_event_t(
            session_id: client.sessionId,
            kind: AMIRROR_INPUT_DISPLAY_ACTION.rawValue,
            action: action,
            arg0: 0,
            arg1: 0,
            x: 0,
            y: 0,
            data: nil,
            len: 0
        )
        _ = client.sendInput(&ev)
    }

    @objc private func toolbarBack() { sendDisplayAction(0) }
    @objc private func toolbarHome() { sendDisplayAction(1) }
    @objc private func toolbarRecents() { sendDisplayAction(2) }
    @objc private func toolbarScreenOff() { toggleScreenOff() }
    @objc private func toolbarZoomFit() { applyZoom(.fit) }
    @objc private func toolbarPin() { togglePin() }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.itemBack, Self.itemHome, Self.itemRecents, Self.itemScreenOff, Self.itemZoom, Self.itemPin]
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.itemBack:
            item.label = "Back"
            item.image = NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: "Back")
            item.action = #selector(toolbarBack)
        case Self.itemHome:
            item.label = "Home"
            item.image = NSImage(systemSymbolName: "circle", accessibilityDescription: "Home")
            item.action = #selector(toolbarHome)
        case Self.itemRecents:
            item.label = "Recents"
            item.image = NSImage(systemSymbolName: "square", accessibilityDescription: "Recents")
            item.action = #selector(toolbarRecents)
        case Self.itemScreenOff:
            item.label = "Screen Off"
            item.image = NSImage(systemSymbolName: "moon", accessibilityDescription: "Toggle Phone Screen")
            item.action = #selector(toolbarScreenOff)
        case Self.itemZoom:
            item.label = "Fit"
            item.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Fit Window")
            item.action = #selector(toolbarZoomFit)
        case Self.itemPin:
            item.label = "Pin"
            item.image = NSImage(systemSymbolName: "pin", accessibilityDescription: "Always on Top")
            item.action = #selector(toolbarPin)
        default:
            return nil
        }
        item.target = self
        item.isBordered = true
        item.toolTip = item.label
        return item
    }

    public func windowDidResignKey(_ notification: Notification) {
        releaseAllHeldKeys()
    }

    public func windowWillClose(_ notification: Notification) {
        releaseAllHeldKeys()
        audio.stop()
        videoView.flushTextureCache()
        decoder.reset()
        onClose?()
    }
}
