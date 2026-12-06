import AppKit
import os
import SwiftUI

enum FileTransferActivity {
    static let updateMessage = "An amirror update is about to install. Try the transfer again after the update."

    private struct State {
        var count = 0
        var updating = false
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static var isBusy: Bool { state.withLock { $0.count > 0 } }

    static func begin() -> Bool {
        state.withLock {
            guard !$0.updating else { return false }
            $0.count += 1
            return true
        }
    }

    static func end() {
        state.withLock { $0.count -= 1 }
    }

    static func reserveForUpdate(prepare: @Sendable () -> Bool = { true }) -> Bool {
        state.withLock {
            guard $0.count == 0, !$0.updating, prepare() else { return false }
            $0.updating = true
            return true
        }
    }
}

struct DeviceFilesActions: View {
    let device: MirrorDevice
    let sessions: MirrorSessions
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Transfer Files…") { openWindow(id: "transfer", value: device.id) }
            .disabled(!device.online)
    }
}

struct TransferWindow: View {
    let resolveDevice: @MainActor () -> MirrorDevice?
    @State private var lastDevice: MirrorDevice?
    var body: some View {
        let device = resolveDevice()
        Group {
            if let target = device ?? lastDevice {
                TransferView(device: target, resolveDevice: resolveDevice)
            } else {
                ContentUnavailableView("Device disconnected", systemImage: "cable.connector")
            }
        }
        .onChange(of: device, initial: true) { _, new in
            if let new { lastDevice = new }
        }
    }
}

private struct FileJob: Identifiable {
    enum Route {
        case upload(URL)
        case download(String, URL)
    }
    enum Status { case waiting, running, done, failed(String) }
    let id = UUID()
    let folder: PhoneFolder
    let route: Route
    var state = Status.waiting
    var name: String {
        switch route {
        case .upload(let url): url.lastPathComponent
        case .download(let name, _): name
        }
    }
    var failed: Bool { if case .failed = state { true } else { false } }
    var savedURL: URL? {
        guard case .done = state, case .download(_, let destination) = route else { return nil }
        return destination
    }
}

struct TransferView: View {
    let device: MirrorDevice
    let resolveDevice: @MainActor () -> MirrorDevice?
    @State private var folder = PhoneFolder.downloads
    @State private var items: [PhoneFile] = []
    @State private var selection: Set<String> = []
    @State private var loading = false
    @State private var listingError: String?
    @State private var listingTask: Task<Void, Never>?
    @State private var jobs: [FileJob] = []
    @State private var transferring = false
    @State private var stoppingTransfer = false
    @State private var transferTask: Task<Void, Never>?
    @State private var showTransfers = false
    @State private var choosingFiles = false
    @State private var transferIssue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button("Up", systemImage: "chevron.up") { navigate(folder.parent) }
                    .labelStyle(.iconOnly)
                    .disabled(!connected || folder.components.isEmpty)
                    .help("Open the parent folder")
                Menu {
                    Button("Shared Storage") { navigate(.root) }
                    Button("Camera Photos") { navigate(.root.appending("DCIM")) }
                    Button("Screenshots") { navigate(.root.appending("Pictures").appending("Screenshots")) }
                    Button("Downloads") { navigate(.downloads) }
                } label: { Label(folder.displayName, systemImage: "folder") }
                    .disabled(!connected)
                Spacer()
                if loading && connected {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading folder")
                }
            }
            .padding(MirrorMetrics.itemSpacing)
            Divider()
            List(items, selection: $selection) { item in
                Label(item.name, systemImage: item.directory ? "folder" : "doc").lineLimit(1).tag(item.name)
            }
            .contextMenu(forSelectionType: String.self) { names in
                if names.count == 1, let name = names.first, items.contains(where: { $0.name == name && $0.directory }) {
                    Button("Open Folder") { navigate(folder.appending(name)) }.disabled(!connected)
                }
                Button("Save to Mac…") { save(names) }.disabled(names.isEmpty || folderTransferDisabled)
            } primaryAction: { names in
                if names.count == 1, let name = names.first, items.contains(where: { $0.name == name && $0.directory }) {
                    navigate(folder.appending(name))
                } else { save(names) }
            }
            .disabled(!connected)
            .overlay {
                if !connected {
                    ContentUnavailableView("Device disconnected", systemImage: "cable.connector",
                                           description: Text("Reconnect the Android device to browse and transfer files."))
                } else if let listingError {
                    ContentUnavailableView("Cannot open folder", systemImage: "folder.badge.questionmark", description: Text(listingError))
                } else if items.isEmpty && !loading {
                    ContentUnavailableView("Empty folder", systemImage: "folder")
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard !folderTransferDisabled else { return false }
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                return upload(files)
            }
            Divider()
            if let transferIssue {
                Label(transferIssue, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .padding(.horizontal, MirrorMetrics.itemSpacing)
                    .padding(.top, MirrorMetrics.labelSpacing)
            }
            if !jobs.isEmpty {
                HStack(alignment: .top) {
                    DisclosureGroup(isExpanded: $showTransfers) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: MirrorMetrics.labelSpacing) {
                                ForEach(jobs) { job in
                                    switch job.state {
                                    case .waiting:
                                        Label(job.name, systemImage: "clock").accessibilityValue("Waiting")
                                    case .running:
                                        Label(job.name, systemImage: "arrow.left.arrow.right").accessibilityValue("Transferring")
                                    case .done:
                                        Label(job.name, systemImage: "checkmark.circle").accessibilityValue("Complete")
                                    case .failed(let reason): Label("\(job.name) — \(reason)", systemImage: "exclamationmark.triangle")
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: FileMetrics.queueHeight)
                    } label: {
                        VStack(alignment: .leading, spacing: MirrorMetrics.labelSpacing) {
                            Text(batchStatus).lineLimit(1).font(.callout)
                            if let destination = downloadDirectory {
                                let path = destination.path
                                Text(path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(path)
                                    .accessibilityLabel("Destination: \(path)")
                            }
                        }
                    }
                    let saved = jobs.compactMap(\.savedURL)
                    if !transferring && !saved.isEmpty {
                        Spacer()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(saved) }
                    }
                }
                .padding(.horizontal, MirrorMetrics.itemSpacing)
                .padding(.top, MirrorMetrics.labelSpacing)
            }
            HStack {
                if transferring {
                    Button("Stop Transfer") {
                        stoppingTransfer = true
                        transferTask?.cancel()
                    }
                    .disabled(stoppingTransfer)
                }
                if jobs.contains(where: \.failed) {
                    Button("Retry Failed") { retry() }.disabled(transferControlsDisabled)
                }
                Spacer()
                    .overlay(alignment: .trailing) {
                        if !folderTransferDisabled && !items.isEmpty && selection.isEmpty {
                            Text("Select a file to save it to your Mac.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                if !folderTransferDisabled && !selection.isEmpty {
                    FileDragHandle(device: device, folder: folder, items: items.filter { selection.contains($0.name) })
                        .frame(width: FileMetrics.dragHandleTarget, height: FileMetrics.dragHandleTarget)
                        .help("Drag selected items to Finder")
                }
                Button("Save to Mac…") { save(selection) }.disabled(selection.isEmpty || folderTransferDisabled)
            }.padding(MirrorMetrics.itemSpacing)
        }
        .navigationTitle("Files — \(device.name)")
        .toolbar {
            Button("Send Files…", systemImage: "square.and.arrow.up") { chooseUpload() }
                .disabled(folderTransferDisabled)
            Button("Refresh", systemImage: "arrow.clockwise", action: refresh).disabled(!connected)
                .keyboardShortcut("r")
        }
        .onChange(of: resolveDevice(), initial: true) { _, target in
            items = []
            selection = []
            listingError = nil
            transferIssue = nil
            if target != nil {
                refresh()
            } else {
                listingTask?.cancel()
                listingTask = nil
                loading = false
            }
        }
        .onDisappear { listingTask?.cancel() }
    }

    private var connected: Bool { resolveDevice() != nil }
    private var transferControlsDisabled: Bool { transferring || choosingFiles || !connected }
    private var folderTransferDisabled: Bool { transferControlsDisabled || loading || listingError != nil }

    private var downloadDirectory: URL? {
        guard case .download(_, let destination) = jobs.first?.route else { return nil }
        return destination.deletingLastPathComponent()
    }

    private var batchStatus: String {
        if stoppingTransfer { return "Stopping transfer…" }
        let done = jobs.filter { if case .done = $0.state { true } else { false } }.count
        let failed = jobs.filter(\.failed).count
        if downloadDirectory != nil {
            if transferring { return "Saving to Mac… \(done) of \(jobs.count) saved" }
            return "\(done) of \(jobs.count) saved to Mac" + (failed > 0 ? " · \(failed) failed" : "")
        }
        if let current = jobs.first(where: { if case .running = $0.state { true } else { false } }) {
            return "\(done) of \(jobs.count) complete · \(current.name)"
        }
        return "\(done) of \(jobs.count) complete" + (failed > 0 ? " · \(failed) failed" : "")
    }

    private func navigate(_ new: PhoneFolder) {
        guard connected else { return }
        folder = new
        selection = []
        items = []
        refresh()
    }

    private func refresh() {
        guard let target = resolveDevice() else { return }
        let requestedFolder = folder
        listingTask?.cancel()
        listingError = nil
        loading = true
        listingTask = Task {
            do {
                let found = try await PhoneFiles.entries(target, in: requestedFolder)
                guard !Task.isCancelled, resolveDevice() == target else { return }
                items = found
                selection.formIntersection(found.map(\.name))
            } catch {
                guard !Task.isCancelled, resolveDevice() == target else { return }
                items = []
                selection = []
                listingError = error.localizedDescription
            }
            loading = false
            listingTask = nil
        }
    }

    private func chooseUpload() {
        guard !folderTransferDisabled else { return }
        let destination = folder
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Send"
        present(panel) { urls in
            begin(urls.map { FileJob(folder: destination, route: .upload($0)) })
        }
    }
    @discardableResult
    private func upload(_ urls: [URL]) -> Bool {
        begin(urls.map { FileJob(folder: folder, route: .upload($0)) })
    }
    private func save(_ selected: Set<String>) {
        guard !folderTransferDisabled, !selected.isEmpty else { return }
        let source = folder
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = .downloadsDirectory
        panel.message = "Choose where to save the selected items on your Mac."
        panel.prompt = "Save Here"
        present(panel) { urls in
            guard let destination = urls.first else { return }
            let downloads = selected.sorted().map {
                FileJob(folder: source, route: .download($0, destination.appendingPathComponent($0)))
            }
            begin(downloads)
        }
    }
    private func present(_ panel: NSOpenPanel, onSelection: @escaping ([URL]) -> Void) {
        choosingFiles = true
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            choosingFiles = false
            if response == .OK { onSelection(panel.urls) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
    @discardableResult
    private func begin(_ new: [FileJob]) -> Bool {
        guard !new.isEmpty, let target = reserveTransfer() else { return false }
        jobs = new
        run(on: target)
        return true
    }
    private func retry() {
        guard jobs.contains(where: \.failed), let target = reserveTransfer() else { return }
        for i in jobs.indices where jobs[i].failed { jobs[i].state = .waiting }
        run(on: target)
    }
    private func reserveTransfer() -> MirrorDevice? {
        guard !transferring, !choosingFiles else { return nil }
        guard let target = resolveDevice() else {
            transferIssue = "Device disconnected. Reconnect before transferring files."
            return nil
        }
        guard FileTransferActivity.begin() else {
            transferIssue = FileTransferActivity.updateMessage
            return nil
        }
        transferIssue = nil
        return target
    }
    private func run(on target: MirrorDevice) {
        transferring = true
        transferTask = Task {
            defer { FileTransferActivity.end() }
            for i in jobs.indices {
                guard case .waiting = jobs[i].state else { continue }
                if Task.isCancelled {
                    jobs[i].state = .failed("Stopped")
                    showTransfers = true
                    continue
                }
                guard let currentDevice = resolveDevice(), currentDevice.serial == target.serial, currentDevice.port == target.port else {
                    jobs[i].state = .failed("Device disconnected or connection changed. Reconnect and retry.")
                    showTransfers = true
                    continue
                }
                let job = jobs[i]
                jobs[i].state = .running
                do {
                    switch job.route {
                    case .upload(let source):
                        try await PhoneFiles.send(source, to: target, in: job.folder, transferID: job.id)
                    case .download(let name, let dest):
                        try await PhoneFiles.receive(name, on: target, to: dest, in: job.folder, replaceExisting: false)
                    }
                    jobs[i].state = .done
                } catch {
                    jobs[i].state = .failed(Task.isCancelled ? "Stopped" : error.localizedDescription)
                    showTransfers = true
                }
            }
            transferring = false
            stoppingTransfer = false
            transferTask = nil
            refresh()
        }
    }
}
