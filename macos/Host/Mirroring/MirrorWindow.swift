import AppKit

/// The window outlives the transport. Backend changes replace its callbacks and
/// controls while keeping the same content view, window level, and placement.
final class MirrorWindow: NSWindow, NSWindowDelegate {
    private enum Backend: Equatable { case adb(Int), helper }

    private let display = MirrorDisplayView()
    private var chrome: ViewerController?
    private let mirrorTitle: String
    private var initialDisplay = true
    private var needsAspectUpdate = false
    private var videoSize: CGSize?
    private var lastBackend: Backend?
    private var preserveNextFrame = false
    private var preferredVideoWidth: CGFloat?
    private var rememberedZoom: Double?
    private(set) var persistedZoomFactor: Double?
    private var reapplyZoom = false
    private var resetPointer: (() -> Void)?
    private var closeInput: (() -> Void)?
    private var helperModel: String = ""
    private var helperControlsActive = true
    private var helperSwitchToADB: (() -> Void)?
    private var helperSend: ((CastGesture, CastPoint, CastPoint) -> Void)?
    private var helperFeedback: ViewerFeedback?
    private var activeFeedback: ViewerFeedback?
    var onClose: (() -> Void)?
    var onChromeChanged: (() -> Void)?
    var onZoomChanged: ((Double?) -> Void)?

    init(title: String, screen: NSScreen?) {
        mirrorTitle = title
        let visible = (screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let size = MirrorMetrics.initialVideoSize
        super.init(contentRect: NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                                      width: size.width, height: size.height),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        self.title = title
        isReleasedWhenClosed = false
        collectionBehavior = .fullScreenPrimary
        backgroundColor = .black
        contentView = display
        delegate = self
    }

    required init?(coder: NSCoder) { nil }

    var viewport: NSRect? { display.viewport }
    var retainedImage: CGImage? { display.image }
    var activeTransition: MirrorTransition? { display.transition }
    var statusBadgeTitle: String? { display.statusBadge?.title }
    var isHelperViewOnly: Bool { lastBackend == .helper && !helperControlsActive }

    func show() {
        if isMiniaturized { deminiaturize(nil) }
        NSApp.activate()
        makeKeyAndOrderFront(nil)
    }

    func presentFeedback(_ title: String, detail: String = "") {
        activeFeedback?.present(title, detail: detail)
    }

    func installADB(device: MirrorDevice, displayID: Int, profile: MirrorProfile, controls: AndroidControls,
                    input: HostedADBInput, feedback: ViewerFeedback, foldScale: ViewerController.FoldScale?,
                    preferredWidth: CGFloat?,
                    onScreenshot: (() -> Void)? = nil,
                    onClipboard: ((ViewerController.ClipboardAction) -> Void)? = nil) {
        let switchingPanel: Bool
        if case let .adb(previous) = lastBackend { switchingPanel = previous != displayID }
        else { switchingPanel = false }
        preserveNextFrame = !initialDisplay && !switchingPanel
        preferredVideoWidth = initialDisplay || switchingPanel ? preferredWidth : nil
        if initialDisplay, let zoom = profile.windowZoom, zoom > 0 {
            rememberedZoom = zoom
        }
        lastBackend = .adb(displayID)
        display.mouse = input.mouse
        display.drop = input.drop
        display.onEscape = nil
        display.setAccessibilityHelp("Click or drag to control the phone.")
        resetPointer = input.resetPointer
        closeInput = input.close
        activeFeedback = feedback
        let controller = ViewerController(
            window: self, feedback: feedback,
            supportedControls: Set(PhoneControl.allCases), sendControl: controls.send,
            readPosture: controls.posture, setScreenPower: input.setScreenPower,
            keyboard: input.keyboard, foldScale: foldScale,
            onScreenshot: onScreenshot, onClipboard: onClipboard, zoom: zoomControls)
        input.makeControlsMenu = { [weak controller] in controller?.makeControlsMenu() ?? NSMenu() }
        setChrome(controller)
    }

    func installHelper(model: String, switchToADB: (() -> Void)?,
                       controlsActive: Bool = true, blockedReason: String = "",
                       rememberedZoom: Double? = nil,
                       send: @escaping (CastGesture, CastPoint, CastPoint) -> Void) {
        clearBackend(transition: display.transition, preserveFrame: true)
        preserveNextFrame = !initialDisplay
        preferredVideoWidth = nil
        if initialDisplay, let rememberedZoom, rememberedZoom > 0 {
            self.rememberedZoom = rememberedZoom
        }
        lastBackend = .helper
        helperModel = model
        helperSwitchToADB = switchToADB
        helperSend = send
        helperControlsActive = controlsActive
        applyHelperCapabilities(controlsActive: controlsActive, blockedReason: blockedReason)
    }

    func updateHelperCapabilities(controlsActive: Bool, blockedReason: String) {
        guard lastBackend == .helper else { return }
        if helperControlsActive == controlsActive {
            updateHelperBadge(controlsActive: controlsActive, blockedReason: blockedReason)
            return
        }
        helperControlsActive = controlsActive
        applyHelperCapabilities(controlsActive: controlsActive, blockedReason: blockedReason)
    }

    func showHelperLocked(onCancel: @escaping () -> Void) {
        guard lastBackend == .helper else { return }
        display.transition = .phoneLocked(onCancel: onCancel)
        title = "\(mirrorTitle) · Phone locked"
    }

    private func applyHelperCapabilities(controlsActive: Bool, blockedReason: String) {
        guard let send = helperSend else { return }
        if controlsActive {
            display.gesture = send
            display.onEscape = { send(.back, .zero, .zero) }
            display.setAccessibilityHelp("Click or drag to control the phone.")
        } else {
            display.gesture = nil
            display.onEscape = nil
            display.setAccessibilityHelp("View-only mode. Enable amirror remote controls in Android Accessibility settings.")
        }
        let navigation: [PhoneControl: CastGesture] = [.back: .back, .home: .home, .recents: .overview]
        let supported: Set<PhoneControl> = controlsActive ? Set(navigation.keys) : []
        let feedback = helperFeedback ?? ViewerFeedback(window: self)
        helperFeedback = feedback
        activeFeedback = feedback
        if let existing = chrome {
            existing.uninstall()
            toolbar = nil
            chrome = nil
        }
        let controller = ViewerController(
            window: self, feedback: feedback,
            supportedControls: supported, sendControl: { control in
                if let gesture = navigation[control] { send(gesture, .zero, .zero) }
            }, switchToADB: helperSwitchToADB, zoom: zoomControls)
        setChrome(controller)
        updateHelperBadge(controlsActive: controlsActive, blockedReason: blockedReason)
    }

    private func updateHelperBadge(controlsActive: Bool, blockedReason: String) {
        if controlsActive {
            display.statusBadge = nil
        } else {
            let guidance: String = switch blockedReason {
            case "view_only":
                "Turn on “Allow controls for this session” in amirror Helper on your phone to enable taps and navigation."
            default:
                "On Android 13+, open App Info for amirror Helper → tap ⋮ → Allow restricted settings, then enable amirror remote controls in Accessibility settings."
            }
            display.statusBadge = MirrorStatusBadge(
                title: "View Only",
                symbol: "eye",
                actionTitle: "Enable Controls",
                onAction: { [weak self] in
                    self?.helperFeedback?.present("Enable Remote Controls on Android", detail: guidance)
                }
            )
        }
    }

    var menuControls: Set<PhoneControl> { chrome?.menuControls ?? [] }
    var canCaptureScreenshot: Bool { chrome?.canCaptureScreenshot ?? false }
    var canSetScreenPower: Bool { chrome?.canSetScreenPower ?? false }
    var canResizeVideo: Bool { videoSize != nil && !styleMask.contains(.fullScreen) && preferredVideoWidth == nil }
    var canZoomIn: Bool {
        guard canResizeVideo, let metrics = currentZoomMetrics() else { return false }
        return MirrorWindowZoom.canZoomIn(
            nativePixels: metrics.native, backingScale: backingScaleFactor,
            chrome: metrics.chrome, visible: metrics.visible, currentContent: metrics.content,
            minimumContentWidth: metrics.minContentWidth
        )
    }
    var canZoomOut: Bool {
        guard canResizeVideo, let metrics = currentZoomMetrics() else { return false }
        return MirrorWindowZoom.canZoomOut(
            nativePixels: metrics.native, backingScale: backingScaleFactor,
            chrome: metrics.chrome, visible: metrics.visible, currentContent: metrics.content,
            minimumContentWidth: metrics.minContentWidth
        )
    }
    var hasChrome: Bool { chrome != nil }
    var keepsOnTop: Bool { chrome?.keepsOnTop ?? false }

    func sendMenuControl(_ control: PhoneControl) -> Bool {
        chrome?.performShortcutControl(control) ?? false
    }

    func sendMenuScreenshot() -> Bool {
        chrome?.performMenuScreenshot() ?? false
    }

    func sendMenuScreenPower(_ on: Bool) -> Bool {
        chrome?.performMenuScreenPower(on) ?? false
    }

    func toggleMenuPin() {
        chrome?.performMenuTogglePin()
    }

    private func setChrome(_ controller: ViewerController) {
        let frame = self.frame
        controller.onChromeChanged = { [weak self] in self?.onChromeChanged?() }
        chrome = controller
        controller.install(adjustInitialSize: false)
        if self.frame != frame, !styleMask.contains(.fullScreen) { setFrame(frame, display: true) }
        title = display.transition.map { "\(mirrorTitle) · \($0.title)" } ?? mirrorTitle
        subtitle = ""
        onChromeChanged?()
    }

    func clearBackend(transition: MirrorTransition? = nil, preserveFrame: Bool = true) {
        let frame = self.frame
        if let chrome {
            chrome.uninstall()
            toolbar = nil
            self.chrome = nil
        }
        closeInput?()
        closeInput = nil
        resetPointer = nil
        display.reset(preserveFrame: preserveFrame)
        display.transition = preserveFrame ? transition : nil
        subtitle = ""
        title = (preserveFrame ? transition : nil).map { "\(mirrorTitle) · \($0.title)" } ?? mirrorTitle
        if self.frame != frame, !styleMask.contains(.fullScreen) { setFrame(frame, display: true) }
        onChromeChanged?()
    }

    func clearBackend(message: String) {
        clearBackend(transition: MirrorTransition(title: message, message: "\(message)…"), preserveFrame: true)
    }

    func update(_ image: CGImage) {
        let size = CGSize(width: image.width, height: image.height)
        if display.image?.width != image.width || display.image?.height != image.height { resetPointer?() }
        // Swap atomically: clear transition HUD and install the new frame in the same turn.
        display.transition = nil
        display.image = image
        title = mirrorTitle
        if preserveNextFrame {
            preserveNextFrame = false
            needsAspectUpdate = false
            rememberedZoom = nil
            let hadVideo = videoSize != nil
            videoSize = size
            contentAspectRatio = size
            if !hadVideo {
                chrome?.refreshZoomControls()
                onChromeChanged?()
            }
            return
        }
        if let videoSize, videoSize.width * size.height == size.width * videoSize.height, preferredVideoWidth == nil {
            self.videoSize = size
            return
        }
        reapplyZoom = persistedZoomFactor != nil && videoSize != nil
        needsAspectUpdate = true
        adaptToScreen()
        chrome?.refreshZoomControls()
        onChromeChanged?()
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !styleMask.contains(.fullScreen), let metrics = currentZoomMetrics() else {
            return frameSize
        }
        return MirrorWindowZoom.constrainFrameSize(
            frameSize, nativePixels: metrics.native, chrome: metrics.chrome, visible: metrics.visible,
            minimumContentWidth: metrics.minContentWidth
        )
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        adaptToScreen()
        recordCurrentZoomAfterResize()
        chrome?.refreshZoomControls()
        onChromeChanged?()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        display.roundedCorners = false
        chrome?.refreshZoomControls()
        onChromeChanged?()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        display.roundedCorners = true
        adaptToScreen()
        chrome?.refreshZoomControls()
        onChromeChanged?()
    }

    func windowWillClose(_ notification: Notification) {
        clearBackend(transition: nil, preserveFrame: false)
        let didClose = onClose
        onClose = nil
        didClose?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == [.command, .shift], key == "k" {
            if !event.isARepeat { chrome?.presentControls() }
            return true
        }
        if modifiers == .command, key == "w" {
            if !event.isARepeat { performClose(nil) }
            return true
        }
        if attachedSheet == nil,
           let zoomAction = MirrorWindowZoom.shortcutAction(
               key: key,
               command: modifiers.contains(.command),
               shift: modifiers.contains(.shift),
               option: modifiers.contains(.option),
               control: modifiers.contains(.control)
           ) {
            if zoomAction != .actualSize || !event.isARepeat {
                _ = apply(zoomAction)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        // Reserve window close strictly for ⌘W and the close button.
        if let onEscape = display.onEscape {
            onEscape()
        } else if firstResponder is NSControl {
            makeFirstResponder(display)
        }
    }

    func resizeVideo(_ action: HostedADBInput.WindowAction) {
        switch action {
        case .fit: _ = applyZoom(.fit)
        case .pixelPerfect: _ = applyZoom(.actualSize)
        }
    }

    @discardableResult
    func applyZoom(_ mode: MenuResize) -> Bool {
        let action: MirrorWindowZoom.Action
        switch mode {
        case .zoomIn:
            guard canZoomIn else { return false }
            action = .zoomIn
        case .zoomOut:
            guard canZoomOut else { return false }
            action = .zoomOut
        case .actualSize: action = .actualSize
        case .fit: action = .fit
        }
        return apply(action)
    }

    private var zoomControls: ViewerController.ZoomControls {
        ViewerController.ZoomControls(
            zoomIn: { [weak self] in _ = self?.applyZoom(.zoomIn) },
            zoomOut: { [weak self] in _ = self?.applyZoom(.zoomOut) },
            actualSize: { [weak self] in _ = self?.applyZoom(.actualSize) },
            fitWindow: { [weak self] in _ = self?.applyZoom(.fit) },
            canZoomIn: { [weak self] in self?.canZoomIn ?? false },
            canZoomOut: { [weak self] in self?.canZoomOut ?? false },
            canReset: { [weak self] in self?.canResizeVideo ?? false }
        )
    }

    private func currentZoomMetrics() -> (native: CGSize, chrome: CGSize, visible: CGRect,
                                          content: CGSize, minContentWidth: CGFloat)? {
        guard let native = videoSize ?? display.image.map({ CGSize(width: $0.width, height: $0.height) }),
              native.width > 1, native.height > 1 else { return nil }
        let bounds = display.bounds.size
        let chrome = CGSize(width: max(0, frame.width - bounds.width), height: max(0, frame.height - bounds.height))
        let content: CGSize
        if bounds.width > 1, bounds.height > 1 {
            let fitScale = min(bounds.width / native.width, bounds.height / native.height)
            content = CGSize(width: (native.width * fitScale).rounded(), height: (native.height * fitScale).rounded())
        } else {
            content = bounds
        }
        let visible = (screen ?? NSScreen.main)?.visibleFrame ?? frame
        let minContentWidth = max(0, minSize.width - chrome.width)
        return (native, chrome, visible, content, minContentWidth)
    }

    private func recordCurrentZoomAfterResize() {
        guard !styleMask.contains(.fullScreen), let metrics = currentZoomMetrics() else { return }
        if chrome?.hasFoldScale == true {
            if persistedZoomFactor != nil {
                persistedZoomFactor = nil
                onZoomChanged?(nil)
            }
            return
        }
        let scale = backingScaleFactor > 0 ? backingScaleFactor : 1
        let nativeWidthPoints = metrics.native.width / scale
        guard nativeWidthPoints > 1 else { return }
        let factor = Double(metrics.content.width / nativeWidthPoints)
        guard factor.isFinite, factor > 0 else { return }
        persistedZoomFactor = factor
        onZoomChanged?(factor)
    }

    private func apply(_ action: MirrorWindowZoom.Action) -> Bool {
        guard !styleMask.contains(.fullScreen), preferredVideoWidth == nil, let metrics = currentZoomMetrics() else { return false }
        switch action {
        case .zoomIn where !canZoomIn: return false
        case .zoomOut where !canZoomOut: return false
        default: break
        }
        guard let plan = MirrorWindowZoom.plan(
            nativePixels: metrics.native, backingScale: backingScaleFactor, chrome: metrics.chrome,
            frame: frame, visible: metrics.visible, currentContent: metrics.content, action: action,
            minimumContentWidth: metrics.minContentWidth
        ) else { return false }
        videoSize = metrics.native
        contentAspectRatio = metrics.native
        persistedZoomFactor = plan.rememberedFactor.map(Double.init)
        rememberedZoom = nil
        preferredVideoWidth = nil
        needsAspectUpdate = false
        initialDisplay = false
        reapplyZoom = false
        if plan.frame != frame {
            setFrame(plan.frame, display: true)
            displayIfNeeded()
        }
        if chrome?.hasFoldScale == true {
            persistedZoomFactor = nil
            chrome?.saveCurrentFoldScale()
            onZoomChanged?(nil)
        } else {
            onZoomChanged?(persistedZoomFactor)
        }
        chrome?.refreshZoomControls()
        layoutIfNeeded()
        onChromeChanged?()
        return true
    }

    private func adaptToScreen() {
        guard needsAspectUpdate, !styleMask.contains(.fullScreen), !inLiveResize, let image = display.image else { return }
        if preferredVideoWidth == nil, initialDisplay, let zoom = rememberedZoom, zoom > 0 {
            needsAspectUpdate = false
            videoSize = CGSize(width: image.width, height: image.height)
            _ = apply(.factor(CGFloat(zoom)))
            return
        }
        if preferredVideoWidth == nil, reapplyZoom, let factor = persistedZoomFactor, factor > 0 {
            needsAspectUpdate = false
            videoSize = CGSize(width: image.width, height: image.height)
            _ = apply(.factor(CGFloat(factor)))
            return
        }
        needsAspectUpdate = false
        let size = CGSize(width: image.width, height: image.height)
        let previous = videoSize
        videoSize = size
        contentAspectRatio = size
        let current = display.bounds.size
        let visible = (screen ?? NSScreen.main)?.visibleFrame ?? frame
        let decorations = frame.height - current.height
        let usable = visible.insetBy(dx: MirrorMetrics.foldedScreenMargin, dy: 0)
        let available = CGSize(width: usable.width, height: visible.height - decorations - MirrorMetrics.videoScreenMargin)
        var preference = current
        if initialDisplay {
            preference = size
            if let preferredVideoWidth {
                preference = CGSize(width: preferredVideoWidth, height: preferredVideoWidth * size.height / size.width)
            }
        } else if previous != nil, let preferredVideoWidth {
            // Fold changes have a physical scale preference supplied by MirrorSessions.
            preference = CGSize(width: preferredVideoWidth, height: preferredVideoWidth * size.height / size.width)
        } else if (current.width > current.height) != (size.width > size.height) {
            preference = CGSize(width: current.height, height: current.width)
        }
        self.preferredVideoWidth = nil
        initialDisplay = false
        let scale = min(max(1, min(preference.width, available.width)) / size.width,
                        max(1, min(preference.height, available.height)) / size.height)
        let width = max(1, (size.width * scale).rounded())
        let height = max(1, (size.height * scale).rounded()) + decorations
        let x = min(max(frame.midX - width / 2, usable.minX), usable.maxX - width)
        let y = min(max(frame.maxY - height, visible.minY + MirrorMetrics.videoScreenMargin), visible.maxY - height)
        let next = NSRect(x: x, y: y, width: width, height: height)
        if next != frame { setFrame(next, display: true) }
    }
}
