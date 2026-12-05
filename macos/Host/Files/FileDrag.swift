import AppKit
import SwiftUI
import UniformTypeIdentifiers

private final class PhoneFilePromise: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    let device: MirrorDevice
    let folder: PhoneFolder
    let item: PhoneFile
    init(device: MirrorDevice, folder: PhoneFolder, item: PhoneFile) {
        self.device = device
        self.folder = folder
        self.item = item
    }
    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String {
        item.name
    }
    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        guard FileTransferActivity.begin() else {
            completionHandler(PhoneFiles.Failure(FileTransferActivity.updateMessage))
            return
        }
        let callback = Completion(handler: completionHandler)
        Task {
            defer { FileTransferActivity.end() }
            do {
                try await PhoneFiles.receive(item.name, on: device, to: url, in: folder, replaceExisting: false)
                callback.handler(nil)
            } catch { callback.handler(error) }
        }
    }
    private struct Completion: @unchecked Sendable { let handler: (Error?) -> Void }
}

struct FileDragHandle: NSViewRepresentable {
    let device: MirrorDevice
    let folder: PhoneFolder
    let items: [PhoneFile]
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {
        view.promises = items.map { item in
            let writer = PhoneFilePromise(device: device, folder: folder, item: item)
            let type: UTType = item.directory ? .folder : (UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)
            let promise = NSFilePromiseProvider(fileType: type.identifier, delegate: writer)
            promise.userInfo = writer
            return promise
        }
    }

    final class Handle: NSImageView, NSDraggingSource {
        var promises: [NSFilePromiseProvider] = []
        init() {
            super.init(frame: .zero)
            image = NSImage(systemSymbolName: "hand.draw", accessibilityDescription: "Drag selected items to Finder")
            toolTip = "Drag selected items to Finder"
            setAccessibilityLabel("Drag selected items to Finder")
        }
        required init?(coder: NSCoder) { nil }
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            guard !promises.isEmpty else { return }
            let items = promises.map { promise in
                let item = NSDraggingItem(pasteboardWriter: promise)
                item.setDraggingFrame(bounds, contents: image)
                return item
            }
            beginDraggingSession(with: items, event: event, source: self)
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? .copy : []
        }
    }
}
