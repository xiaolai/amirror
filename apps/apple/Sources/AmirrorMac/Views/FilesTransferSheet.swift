import AmirrorCoreFFI
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FilesTransferSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space12) {
            HStack(spacing: AppleDesignTokens.space8) {
                Text(SpinaStrings.tr("action_transfer_files"))
                    .font(.title3)
                Text("/sdcard/\(state.currentRemoteFolderString)")
                    .font(.caption)
                    .fontDesign(.monospaced)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if !state.currentRemoteFolder.isEmpty {
                    Button {
                        state.refreshRemoteFiles(folder: Array(state.currentRemoteFolder.dropLast()))
                    } label: {
                        Image(systemName: "chevron.left")
                            .frame(width: AppleDesignTokens.iconButtonTarget, height: AppleDesignTokens.iconButtonTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(SpinaStrings.tr("files_parent_folder"))
                    .accessibilityLabel(SpinaStrings.tr("files_parent_folder"))
                }
                Button {
                    state.promptPushLocalFile()
                } label: {
                    Label(SpinaStrings.tr("files_push"), systemImage: "arrow.up.doc")
                }
                .adaptiveGlassButton(prominent: true)
                .disabled(state.selectedDevice?.online != true)
                Button {
                    state.refreshRemoteFiles()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: AppleDesignTokens.iconButtonTarget, height: AppleDesignTokens.iconButtonTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(SpinaStrings.tr("action_refresh"))
                .accessibilityLabel(SpinaStrings.tr("action_refresh"))
            }
            List(state.remoteFiles) { item in
                HStack(spacing: AppleDesignTokens.space10) {
                    Image(systemName: item.directory ? "folder.fill" : "doc")
                        .foregroundStyle(item.directory ? Color.accentColor : Color.secondary)
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if item.directory {
                        Button(SpinaStrings.tr("common_open")) {
                            state.refreshRemoteFiles(folder: state.currentRemoteFolder + [item.name])
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Text(Self.formatSize(item.sizeBytes))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(minWidth: AppleDesignTokens.sizeColumnMinWidth, alignment: .trailing)
                        FilePromiseDragBadge(
                            fileName: item.name,
                            folder: state.currentRemoteFolderString,
                            deviceSerial: state.selectedDevice?.online == true ? state.selectedDevice?.serial : nil,
                            client: state.coreClient
                        )
                        .frame(width: AppleDesignTokens.iconButtonTarget, height: AppleDesignTokens.iconButtonTarget)
                        Button(SpinaStrings.tr("files_pull")) {
                            state.promptPullRemoteFile(item)
                        }
                        .buttonStyle(.borderless)
                        .disabled(state.selectedDevice?.online != true)
                    }
                }
                .padding(.vertical, AppleDesignTokens.space4)
            }
            .overlay {
                if state.remoteFiles.isEmpty {
                    ContentUnavailableView(SpinaStrings.tr("files_empty_folder"), systemImage: "folder", description: Text(state.fileStatusMessage))
                }
            }
            if !state.fileTransferQueue.isEmpty {
                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    Text(SpinaStrings.tr("files_transfers"))
                        .font(.headline)
                    VStack(spacing: AppleDesignTokens.space6) {
                        ForEach(state.fileTransferQueue) { row in
                            HStack(spacing: AppleDesignTokens.space10) {
                                Image(systemName: row.direction == "push" ? "arrow.up.circle" : "arrow.down.circle")
                                    .foregroundStyle(row.isActive ? Color.accentColor : Color.secondary)
                                Text(row.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                ProgressView(value: Double(row.transferredBytes), total: Double(max(1, row.totalBytes)))
                                    .frame(width: AppleDesignTokens.progressBarWidth)
                                Text("\(Self.formatSize(Int64(row.transferredBytes))) / \(Self.formatSize(Int64(row.totalBytes)))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Text(row.stateLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if row.isActive {
                                    Button(SpinaStrings.tr("common_cancel")) {
                                        state.cancelTransfer(id: row.id)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }
            }
            HStack {
                Text(state.fileStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(SpinaStrings.tr("common_done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(AppleDesignTokens.space20)
        .frame(
            minWidth: AppleDesignTokens.sheetMinWidth,
            idealWidth: AppleDesignTokens.sheetIdealWidth,
            minHeight: AppleDesignTokens.sheetMinHeight,
            idealHeight: AppleDesignTokens.sheetIdealHeight
        )
        .task(id: state.selectedDevice?.id) {
            state.refreshRemoteFiles()
            state.refreshTransferQueueStatus()
        }
    }

    private static func formatSize(_ bytes: Int64?) -> String {
        guard let bytes, bytes >= 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Native `NSFilePromiseProvider` drag-to-Finder badge backed by `files_queue_pull`,
/// `ActiveTransferGuard` quit-lock, and atomic `renamex_np(RENAME_EXCL)` commit.
private struct FilePromiseDragBadge: NSViewRepresentable {
    let fileName: String
    let folder: String
    let deviceSerial: String?
    let client: AmirrorCoreClient?

    func makeNSView(context: Context) -> DragHandle {
        DragHandle(fileName: fileName, folder: folder, deviceSerial: deviceSerial, client: client)
    }

    func updateNSView(_ nsView: DragHandle, context: Context) {
        nsView.fileName = fileName
        nsView.folder = folder
        nsView.deviceSerial = deviceSerial
        nsView.client = client
    }

    final class DragHandle: NSImageView, NSDraggingSource {
        var fileName: String
        var folder: String
        var deviceSerial: String?
        var client: AmirrorCoreClient?

        init(fileName: String, folder: String, deviceSerial: String?, client: AmirrorCoreClient?) {
            self.fileName = fileName
            self.folder = folder
            self.deviceSerial = deviceSerial
            self.client = client
            super.init(frame: .zero)
            let tip = SpinaStrings.tr("files_drag_to_finder")
            image = NSImage(systemSymbolName: "hand.draw", accessibilityDescription: tip)
            toolTip = tip
            setAccessibilityLabel("\(tip): \(fileName)")
        }

        required init?(coder: NSCoder) { nil }

        override func mouseDown(with event: NSEvent) {}

        override func mouseDragged(with event: NSEvent) {
            let ext = (fileName as NSString).pathExtension
            let type = UTType(filenameExtension: ext) ?? .data
            let writer = PromiseWriter(
                fileName: fileName,
                folder: folder,
                adbPath: AppState.locateAdbPath(),
                deviceSerial: deviceSerial,
                client: client
            )
            let promise = NSFilePromiseProvider(fileType: type.identifier, delegate: writer)
            promise.userInfo = writer
            let item = NSDraggingItem(pasteboardWriter: promise)
            item.setDraggingFrame(bounds, contents: image)
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? .copy : []
        }
    }

    private final class PromiseWriter: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
        let fileName: String
        let folder: String
        let adbPath: String?
        let deviceSerial: String?
        let client: AmirrorCoreClient?

        init(fileName: String, folder: String, adbPath: String?, deviceSerial: String?, client: AmirrorCoreClient?) {
            self.fileName = fileName
            self.folder = folder
            self.adbPath = adbPath
            self.deviceSerial = deviceSerial
            self.client = client
        }

        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            fileName
        }

        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
            guard let serial = deviceSerial, let client, let adbPath else {
                completionHandler(NSError(
                    domain: "local.adbmirror.files",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: SpinaStrings.tr("files_drag_need_online_fmt").replacingOccurrences(of: "{name}", with: fileName)]
                ))
                return
            }
            let f = folder
            let name = fileName
            let box = CompletionBox(handler: completionHandler)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try AppState.performFilePromisePull(
                        client: client,
                        adbPath: adbPath,
                        serial: serial,
                        folder: f,
                        remoteName: name,
                        destinationURL: url
                    )
                    box.handler(nil)
                } catch {
                    box.handler(error)
                }
            }
        }
    }

    private struct CompletionBox: @unchecked Sendable {
        let handler: (Error?) -> Void
    }
}
