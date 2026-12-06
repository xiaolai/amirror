import AppKit

/// Keep a pending message when AppKit already has a sheet attached to the viewer.
@MainActor
final class ViewerFeedback: NSObject {
    private weak var window: NSWindow?
    private weak var preferredWindow: NSWindow?
    private var pending: (title: String, detail: String)?

    init(window: NSWindow) {
        self.window = window
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(sheetEnded),
                                               name: NSWindow.didEndSheetNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sheetEnded),
                                               name: NSWindow.didBecomeKeyNotification, object: window)
    }

    func prefer(_ window: NSWindow) { preferredWindow = window }

    func clear() { pending = nil }

    func present(_ title: String, detail: String = "") {
        pending = (title, detail)
        showPending()
    }

    @objc private func sheetEnded() {
        DispatchQueue.main.async { [weak self] in self?.showPending() }
    }

    private func showPending() {
        guard let pending, let window, window.isVisible else { return }
        let host = preferredWindow.flatMap { $0.isVisible ? $0 : nil } ?? window
        guard host.attachedSheet == nil else { return }
        self.pending = nil
        let alert = NSAlert()
        alert.messageText = pending.title
        alert.informativeText = pending.detail
        alert.beginSheetModal(for: host)
    }
}
