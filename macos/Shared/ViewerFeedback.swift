import AppKit

/// Presents non-blocking in-window toast banners so transient errors never steal focus or interrupt input.
@MainActor
final class ViewerFeedback: NSObject {
    private weak var window: NSWindow?
    private weak var preferredWindow: NSWindow?
    private var banner: NSVisualEffectView?
    private var dismissTask: Task<Void, Never>?

    init(window: NSWindow) {
        self.window = window
        super.init()
    }

    func prefer(_ window: NSWindow) { preferredWindow = window }

    func clear() {
        dismissTask?.cancel()
        dismissTask = nil
        banner?.removeFromSuperview()
        banner = nil
    }

    func present(_ title: String, detail: String = "") {
        guard let window, window.isVisible else { return }
        let host = preferredWindow.flatMap { $0.isVisible ? $0 : nil } ?? window
        guard let content = host.contentView else { return }
        clear()

        let container = NSVisualEffectView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.blendingMode = .withinWindow
        container.material = .hudWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = ChromeMetrics.bannerCornerRadius
        container.layer?.masksToBounds = true

        let titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        titleLabel.textColor = .labelColor
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = ChromeMetrics.bannerSpacing

        if !detail.isEmpty {
            let detailLabel = NSTextField(wrappingLabelWithString: detail)
            detailLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            detailLabel.textColor = .secondaryLabelColor
            detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            textStack.addArrangedSubview(detailLabel)
        }

        let dismissButton = NSButton(title: "Dismiss", target: self, action: #selector(dismissBanner))
        dismissButton.bezelStyle = .accessoryBarAction
        dismissButton.controlSize = .small
        dismissButton.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [textStack, dismissButton])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = ChromeMetrics.bannerSpacing
        row.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)

        content.addSubview(container, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: ChromeMetrics.bannerPadding),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -ChromeMetrics.bannerPadding),
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: ChromeMetrics.bannerPadding),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -ChromeMetrics.bannerPadding),
            container.topAnchor.constraint(equalTo: content.topAnchor, constant: ChromeMetrics.bannerInset),
            container.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            container.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: ChromeMetrics.bannerInset),
            container.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -ChromeMetrics.bannerInset),
            container.widthAnchor.constraint(lessThanOrEqualToConstant: ChromeMetrics.bannerMaxWidth),
        ])

        banner = container
        let announcement = detail.isEmpty ? title : "\(title). \(detail)"
        NSAccessibility.post(element: host, notification: .announcementRequested,
                             userInfo: [.announcement: announcement, .priority: NSAccessibilityPriorityLevel.high.rawValue])

        dismissTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(ChromeMetrics.bannerAutoDismissSeconds)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    @objc private func dismissBanner() {
        clear()
    }
}
