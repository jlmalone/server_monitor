import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Manager (dual-pane cross-machine file browser + transfer)
//
// The "Files" tab: two Finder-style panes, each browsing a chosen machine's
// directories. Drag a row from one pane onto a folder (or the path bar) of the
// other to copy or move it into that exact directory. "Chicklets" are pinned
// root shortcuts shown identically above both panes; right-click a folder to
// make one. All behaviour is config-driven via TransferActionsModel — inert when
// no "manager" block is configured.

// MARK: Drag payload

struct TransferDragPayload {
    let machine: String
    let path: String
    let name: String
    let isDir: Bool
    let size: Int64?
}

private let kDelim = "\u{1}"

private func encodePayload(_ p: TransferDragPayload) -> String {
    [p.machine, p.path, p.name, p.isDir ? "1" : "0", p.size.map(String.init) ?? ""]
        .joined(separator: kDelim)
}

private func decodePayload(_ s: String) -> TransferDragPayload? {
    let f = s.components(separatedBy: kDelim)
    guard f.count >= 4, !f[0].isEmpty, !f[1].isEmpty else { return nil }
    return TransferDragPayload(machine: f[0], path: f[1], name: f[2], isDir: f[3] == "1",
                               size: f.count > 4 ? Int64(f[4]) : nil)
}

/// A pending drop awaiting Copy / Move / Cancel.
private struct PendingTransfer: Identifiable {
    let id = UUID()
    let payload: TransferDragPayload
    let destMachine: String
    let destPath: String
}

// MARK: Pane model

@MainActor
final class PaneModel: ObservableObject {
    @Published var machine: ManagerMachine?
    @Published var path: String
    @Published private(set) var entries: [DirEntry] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published var selectedPath: String?

    let machines: [ManagerMachine]
    private var loadToken = 0

    init(machine: ManagerMachine?, machines: [ManagerMachine]) {
        self.machine = machine
        self.machines = machines
        self.path = machine?.startPath ?? "/"
    }

    func reload() {
        guard let machine else { return }
        loading = true; error = nil; selectedPath = nil
        loadToken += 1
        let token = loadToken
        let m = machine, p = path
        Task {
            do {
                let result = try await DirectoryLister.list(machine: m, path: p)
                guard token == loadToken else { return }
                entries = result; loading = false
            } catch {
                guard token == loadToken else { return }
                self.error = error.localizedDescription; entries = []; loading = false
            }
        }
    }

    func enter(_ entry: DirEntry) {
        guard entry.isDir else { return }
        path = entry.path; reload()
    }

    func up() {
        let parent = (path as NSString).deletingLastPathComponent
        path = parent.isEmpty ? "/" : parent
        reload()
    }

    func switchMachine(_ m: ManagerMachine) {
        machine = m; path = m.startPath; reload()
    }

    func jump(machine m: ManagerMachine, path p: String) {
        machine = m; path = p; reload()
    }
}

// MARK: Manager view (two panes + shared chicklets)

struct ManagerView: View {
    @ObservedObject var actions: TransferActionsModel
    @ObservedObject var transfers: TransfersMonitor
    let showLogs: () -> Void
    let showQueue: () -> Void
    @StateObject private var chicklets: ChickletStore
    @StateObject private var left: PaneModel
    @StateObject private var right: PaneModel
    @State private var pending: PendingTransfer?

    init(actions: TransferActionsModel, transfers: TransfersMonitor,
         showLogs: @escaping () -> Void = {}, showQueue: @escaping () -> Void = {}) {
        _actions = ObservedObject(wrappedValue: actions)
        _transfers = ObservedObject(wrappedValue: transfers)
        self.showLogs = showLogs
        self.showQueue = showQueue
        _chicklets = StateObject(wrappedValue: ChickletStore(path: actions.chickletsPath))
        let ms = actions.machines
        _left = StateObject(wrappedValue: PaneModel(machine: ms.first, machines: ms))
        _right = StateObject(wrappedValue: PaneModel(machine: ms.count > 1 ? ms[1] : ms.first, machines: ms))
    }

    var body: some View {
        Group {
            if actions.configured {
                VStack(spacing: 0) {
                    if let operation = actions.operations.first {
                        latestOperation(operation)
                        Divider()
                    } else if let row = transfers.queueRows.first(where: { $0.status == "running" || $0.status == "pending" }) {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            TransferModeBadge(mode: TransferMode.fromQueue(row.mode))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.title).font(.callout.bold()).lineLimit(1).truncationMode(.middle)
                                Text(([row.status == "running" ? (TransferMode.fromQueue(row.mode)?.activityLabel ?? "Transfer in progress") : "Queued; waiting to start"] +
                                      [row.pctText, row.rateText, row.etaText].compactMap { $0 }).joined(separator: " · "))
                                    .font(.caption2).foregroundColor(.secondary)
                                TransferProgressBar(row: row)
                            }
                            Spacer()
                            Button("View Queue", action: showQueue).buttonStyle(.borderless).font(.caption)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        Divider()
                    }
                    HSplitView {
                        FilePaneView(pane: left, chicklets: chicklets, actions: actions,
                                     onDropInto: requestTransfer)
                            .frame(minWidth: 320)
                        FilePaneView(pane: right, chicklets: chicklets, actions: actions,
                                     onDropInto: requestTransfer)
                            .frame(minWidth: 320)
                    }
                }
            } else {
                placeholder
            }
        }
        .sheet(item: $pending) { p in
            TransferConfirmSheet(actions: actions, payload: p.payload,
                                 destMachine: p.destMachine, destPath: p.destPath) { pending = nil }
        }
        .onAppear { transfers.refresh() }
    }

    private func latestOperation(_ operation: TransferOperation) -> some View {
        HStack(spacing: 8) {
            TransferStateDot(state: operation.state)
            TransferModeBadge(mode: operation.mode)
            VStack(alignment: .leading, spacing: 1) {
                Text(operation.title).font(.callout.bold()).lineLimit(1).truncationMode(.middle)
                Text(operationSummary(operation))
                    .font(.caption2)
                    .foregroundColor(operation.state == .failed ? .red : (operation.state == .provisional ? .orange : .secondary))
                if let row = operation.queueRow { TransferProgressBar(row: row) }
            }
            Spacer()
            Button(operation.queueID == nil ? "View Log" : "View Queue",
                   action: operation.queueID == nil ? showLogs : showQueue)
                .buttonStyle(.borderless)
                .font(.caption)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func operationSummary(_ operation: TransferOperation) -> String {
        if operation.queueID != nil { return operation.queueSummary }
        switch operation.state {
        case .queued:
            return operation.queueSummary
        case .running:
            return "\(operation.mode.activityLabel) · attempt \(operation.attempt)/\(operation.maxAttempts)"
        case .retrying:
            return "Attempt \(operation.attempt)/\(operation.maxAttempts) failed; waiting to retry"
        case .provisional:
            return "\(operation.mode.rawValue) command exited 0; delivery unverified"
        case .failed:
            return "\(operation.mode.rawValue) failed after \(operation.attempt) attempts"
        case .stopped:
            return "\(operation.mode.rawValue) stopped"
        }
    }

    /// Bubble a drop up into a Copy/Move confirmation, unless it would be a no-op.
    private func requestTransfer(_ payload: TransferDragPayload, _ destMachine: String, _ destPath: String) {
        let dst = destPath.hasSuffix("/") ? String(destPath.dropLast()) : destPath
        if payload.machine == destMachine, (payload.path as NSString).deletingLastPathComponent == dst { return }
        if payload.machine == destMachine, payload.path == dst { return }
        pending = PendingTransfer(payload: payload, destMachine: destMachine, destPath: dst)
    }

    private var placeholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 40)).foregroundColor(.secondary).accessibilityHidden(true)
            Text("Manager not configured").font(.headline)
            Text("Add a \u{201C}manager\u{201D} block (machines + transferCommand) to ~/.config/server-monitor/transfers.json — see config/transfers.example.json.")
                .font(.caption).foregroundColor(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 460)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(40)
    }
}

// MARK: One pane

struct FilePaneView: View {
    @ObservedObject var pane: PaneModel
    @ObservedObject var chicklets: ChickletStore
    @ObservedObject var actions: TransferActionsModel
    let onDropInto: (TransferDragPayload, String, String) -> Void

    @State private var dropTargetPath: String?
    @State private var currentDirDropActive = false

    var body: some View {
        VStack(spacing: 0) {
            machineBar
                .background(Color.accentColor.opacity(0.06))
            Divider()
            chickletBar
            Divider()
            pathBar
            Divider()
            content
        }
        .onAppear { if pane.entries.isEmpty && pane.error == nil && !pane.loading { pane.reload() } }
    }

    // MARK: bars

    private var machineBar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(pane.machines) { m in
                    Button { pane.switchMachine(m) } label: {
                        Label(m.label, systemImage: m.isLocal ? "laptopcomputer" : "server.rack")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: (pane.machine?.isLocal ?? false) ? "laptopcomputer" : "server.rack")
                    Text(pane.machine?.label ?? "Select machine").font(.headline).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("Machine for this pane: \(pane.machine?.label ?? "none"). Click to switch.")
            Spacer()
            Button { pane.reload() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("Reload this directory")
                .accessibilityLabel("Reload")
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private var chickletBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if chicklets.items.isEmpty {
                    Text("Right-click a folder to pin it here.")
                        .font(.caption2).foregroundColor(.secondary)
                }
                ForEach(chicklets.items) { c in
                    Button { jump(c) } label: {
                        Label(c.label, systemImage: "bookmark.fill").font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.14)))
                    .help("\(c.machine):\(c.path)")
                    .contextMenu { Button(role: .destructive) { chicklets.remove(c) } label: { Label("Remove shortcut", systemImage: "trash") } }
                    .accessibilityLabel("Shortcut \(c.label), \(c.machine) \(c.path). Opens this pane there.")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
        }
        .frame(height: 30)
    }

    private var pathBar: some View {
        HStack(spacing: 8) {
            Button { pane.up() } label: { Image(systemName: "arrow.up") }
                .buttonStyle(.borderless).help("Up one directory").accessibilityLabel("Up one directory")
            Image(systemName: "folder").foregroundColor(.secondary).accessibilityHidden(true)
            Text(pane.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { pinCurrent() } label: { Image(systemName: "bookmark") }
                .buttonStyle(.borderless).help("Pin this folder as a shortcut")
                .accessibilityLabel("Pin this folder as a shortcut")
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(currentDirHighlighted ? Color.accentColor.opacity(0.18) : Color.clear)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { items, _ in
            handleDrop(items, into: pane.path)
        } isTargeted: { dropTargetPath = $0 ? pane.path : (dropTargetPath == pane.path ? nil : dropTargetPath) }
        .help("Drop here to transfer into this folder")
    }

    private var content: some View {
        ZStack {
            if let error = pane.error {
                paneMessage(icon: "exclamationmark.triangle", title: error,
                            detail: "Check the machine is reachable, then Reload.")
            } else if pane.entries.isEmpty && !pane.loading {
                paneMessage(icon: "tray", title: "Empty folder",
                            detail: "Drop here to transfer into this folder.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(pane.entries.enumerated()), id: \.element.id) { idx, entry in
                            FileRowView(entry: entry, machine: pane.machine?.label ?? "", row: idx,
                                        isSelected: pane.selectedPath == entry.path,
                                        isDropTarget: dropTargetPath == entry.path,
                                        onSelect: { pane.selectedPath = entry.path },
                                        onOpen: { pane.enter(entry) },
                                        onDrop: { items in handleDrop(items, into: entry.path) },
                                        onHover: { hovering in
                                            dropTargetPath = hovering ? entry.path
                                                : (dropTargetPath == entry.path ? nil : dropTargetPath)
                                        },
                                        onMakeChicklet: { makeChicklet(entry) })
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            if pane.loading {
                ProgressView().controlSize(.small)
                    .padding(8).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        // Dropping anywhere in the body that is not on a folder row targets the
        // currently-open directory, so you can drop into the folder you're viewing.
        .background(currentDirDropActive && dropTargetPath == nil ? Color.accentColor.opacity(0.10) : Color.clear)
        .overlay {
            if currentDirDropActive && dropTargetPath == nil {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(1).allowsHitTesting(false)
            }
        }
        .dropDestination(for: String.self) { items, _ in
            handleDrop(items, into: pane.path)
        } isTargeted: { currentDirDropActive = $0 }
    }

    private func paneMessage(icon: String, title: String, detail: String?) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 30)).foregroundColor(.secondary).accessibilityHidden(true)
            Text(title).font(.callout).multilineTextAlignment(.center)
            if let detail { Text(detail).font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center) }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var currentDirHighlighted: Bool { dropTargetPath == pane.path }

    // MARK: actions

    private func handleDrop(_ items: [String], into destPath: String) -> Bool {
        guard let payload = items.first.flatMap(decodePayload), let m = pane.machine else { return false }
        onDropInto(payload, m.label, destPath)
        return true
    }

    private func jump(_ c: Chicklet) {
        guard let m = pane.machines.first(where: { $0.label == c.machine }) else { return }
        pane.jump(machine: m, path: c.path)
    }

    private func pinCurrent() {
        guard let m = pane.machine else { return }
        let name = (pane.path as NSString).lastPathComponent
        chicklets.add(label: name.isEmpty ? m.label : name, machine: m.label, path: pane.path)
    }

    private func makeChicklet(_ entry: DirEntry) {
        guard let m = pane.machine else { return }
        chicklets.add(label: entry.name, machine: m.label, path: entry.path)
    }
}

// MARK: One row

struct FileRowView: View {
    let entry: DirEntry
    let machine: String
    let row: Int
    let isSelected: Bool
    let isDropTarget: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onDrop: ([String]) -> Bool
    let onHover: (Bool) -> Void
    let onMakeChicklet: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: entry.isDir ? "folder.fill" : iconName)
                .font(.system(size: 14)).foregroundStyle(iconColor)
                .frame(width: 20).accessibilityHidden(true)
            Text(entry.name).font(.system(size: 13))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            if let s = entry.size, !entry.isDir {
                Text(ByteCountFormatter.string(fromByteCount: s, countStyle: .file))
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if entry.isDir { onOpen() } else { onSelect() } }
        .onTapGesture(count: 1) { onSelect() }
        .draggable(encodePayload(TransferDragPayload(
            machine: machine, path: entry.path, name: entry.name, isDir: entry.isDir, size: entry.size)))
        .modifier(FolderDrop(enabled: entry.isDir, onDrop: onDrop, onHover: onHover))
        .contextMenu {
            if entry.isDir {
                Button { onOpen() } label: { Label("Open", systemImage: "arrow.right.circle") }
                Button { onMakeChicklet() } label: { Label("Pin shortcut", systemImage: "bookmark") }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel(rowLabel)
    }

    @ViewBuilder private var rowBackground: some View {
        if isSelected { Color.accentColor }
        else if isDropTarget { Color.accentColor.opacity(0.22) }
        else if row % 2 == 1 { Color.primary.opacity(0.04) }
        else { Color.clear }
    }

    private var iconColor: Color {
        if isSelected { return .white }
        return entry.isDir ? Color(red: 0.36, green: 0.60, blue: 0.87) : .secondary
    }

    /// Finder-ish icon by file extension.
    private var iconName: String {
        switch (entry.name as NSString).pathExtension.lowercased() {
        case "mkv", "mp4", "mov", "avi", "m4v", "webm", "ts": return "film"
        case "mp3", "flac", "wav", "aac", "m4a", "m4b", "ogg": return "music.note"
        case "jpg", "jpeg", "png", "gif", "heic", "webp", "tiff", "bmp": return "photo"
        case "zip", "gz", "tar", "7z", "rar", "bz2", "xz": return "doc.zipper"
        case "pdf": return "doc.richtext"
        case "txt", "md", "json", "log", "csv", "srt", "ass", "vtt", "yml", "yaml": return "doc.text"
        case "app", "dmg", "pkg": return "shippingbox"
        default: return "doc"
        }
    }

    private var rowLabel: String {
        var s = entry.isDir ? "Folder \(entry.name)" : "File \(entry.name)"
        if let sz = entry.size, !entry.isDir { s += ", \(ByteCountFormatter.string(fromByteCount: sz, countStyle: .file))" }
        s += entry.isDir ? ". Double-click to open, drag to transfer, or drop here." : ". Drag to transfer."
        return s
    }
}

/// Apply a drop destination only to folder rows.
private struct FolderDrop: ViewModifier {
    let enabled: Bool
    let onDrop: ([String]) -> Bool
    let onHover: (Bool) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.dropDestination(for: String.self) { items, _ in onDrop(items) } isTargeted: { onHover($0) }
        } else {
            content
        }
    }
}

// MARK: - Confirm sheet (Copy / Move / Cancel)

struct TransferConfirmSheet: View {
    @ObservedObject var actions: TransferActionsModel
    let payload: TransferDragPayload
    let destMachine: String
    let destPath: String
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Transfer this \(payload.isDir ? "folder" : "file")?").font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Label(payload.name, systemImage: payload.isDir ? "folder.fill" : "doc")
                    .font(.title3.bold()).lineLimit(2).truncationMode(.middle)
                routeRow("From", "\(payload.machine):\((payload.path as NSString).deletingLastPathComponent)")
                routeRow("Into", "\(destMachine):\(destPath)")
                if let s = payload.size, !payload.isDir {
                    Text(ByteCountFormatter.string(fromByteCount: s, countStyle: .file)).font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))

            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if actions.supports(.move) {
                    Button { launch(.move) } label: { Label("Move", systemImage: "arrow.right.to.line") }
                        .help("Copy to \(destMachine), then delete the original after it verifies")
                }
                Button { launch(.copy) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .keyboardShortcut(.defaultAction)
                    .help("Copy to \(destMachine), leaving the original in place")
            }
        }
        .padding(18).frame(width: 480)
    }

    private func routeRow(_ k: String, _ v: String) -> some View {
        HStack(spacing: 6) {
            Text(k).font(.caption).foregroundColor(.secondary).frame(width: 36, alignment: .leading)
            Text(v).font(.caption.monospaced()).foregroundColor(.secondary)
                .lineLimit(1).truncationMode(.head)
        }
    }

    private func launch(_ mode: TransferMode) {
        let dst = destPath.hasSuffix("/") ? destPath : destPath + "/"
        actions.startTransfer(name: payload.name, srcMachine: payload.machine, srcPath: payload.path,
                              dstMachine: destMachine, dstPath: dst, mode: mode)
        dismiss()
    }
}

// MARK: - Queue activity and Manager logs

enum TransferActivitySection: String, CaseIterable {
    case queue = "Queue"
    case managerLogs = "Manager logs"
}

struct TransferActivityView: View {
    @ObservedObject var actions: TransferActionsModel
    @ObservedObject var transfers: TransfersMonitor
    @Binding var section: TransferActivitySection
    @Binding var queueFailedOnly: Bool

    var body: some View {
        VStack(spacing: 0) {
            Picker("Transfer source", selection: $section) {
                ForEach(TransferActivitySection.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 330)
            .padding(10)
            Divider()
            if section == .queue {
                TransferQueueActivityView(monitor: transfers, failedOnly: $queueFailedOnly)
            } else {
                TransferLogsView(actions: actions)
            }
        }
        .onAppear { transfers.refresh() }
    }
}

private struct TransferQueueActivityView: View {
    @ObservedObject var monitor: TransfersMonitor
    @Binding var failedOnly: Bool
    @State private var retryCandidate: TransferRow?
    @State private var confirmRetry = false

    private var summary: String {
        if !monitor.configured { return "No queue source configured" }
        var parts: [String] = []
        parts.append("\(monitor.running) running")
        parts.append("\(monitor.pending) pending")
        parts.append("\(monitor.failed) failed")
        return parts.joined(separator: " · ")
    }

    private var displayedRows: [TransferRow] {
        failedOnly ? monitor.rows.filter { $0.status == "failed" } : monitor.rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(summary).font(.headline)
                Spacer()
                if monitor.failed > 0 {
                    Button(failedOnly ? "Show all" : "Review \(monitor.failed) failed") {
                        failedOnly.toggle()
                    }
                }
                Button { monitor.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(monitor.isRefreshing)
            }
            .padding(12)
            Text("Pending work is not an active transfer. Review a failed entry before requeueing it; completed delivery requires destination evidence.")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            if let warning = monitor.lastError {
                Text(warning).font(.caption).foregroundColor(.orange)
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
            if let retryError = monitor.retryError {
                Text("Requeue failed: \(retryError)").font(.caption).foregroundColor(.red)
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
            if let retryMessage = monitor.retryMessage {
                Text(retryMessage).font(.caption).foregroundColor(.green)
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
            if failedOnly && !displayedRows.isEmpty && !displayedRows.contains(where: { $0.retryCommand != nil }) {
                Text("Requeue is unavailable until this queue source has an exact failed-entry command installed and configured.")
                    .font(.caption).foregroundColor(.secondary)
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
            Divider()
            if displayedRows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "shippingbox").font(.system(size: 36)).foregroundColor(.secondary)
                    Text(failedOnly ? "No failed queue entries" :
                         monitor.lastError == nil ? "No queued transfers" : "Queue status unavailable")
                        .font(.headline)
                    Text(monitor.lastError != nil ? "Check the warning above." :
                         monitor.configured ? "No running, pending, or failed queue entries." :
                         "Configure a transfer source to see its queue.")
                        .font(.caption).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(displayedRows) { row in
                    HStack(spacing: 10) {
                        Image(systemName: row.status == "failed" ? "xmark.octagon.fill" :
                              row.status == "running" ? "arrow.right.circle.fill" : "clock")
                            .foregroundColor(row.status == "failed" ? .red :
                                             row.status == "running" ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).lineLimit(1).truncationMode(.middle)
                            HStack(spacing: 6) {
                                TransferModeBadge(mode: TransferMode.fromQueue(row.mode))
                                Text("\(row.machine) · \(row.statusText)")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            if let detail = row.failureDetail, row.status == "failed" {
                                Text(detail).font(.caption2).foregroundColor(.orange)
                                    .lineLimit(2).help(detail)
                            }
                            if let retries = row.retryCount, row.status == "failed" {
                                Text("Retries: \(retries)")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        if let pct = row.pctText { Text(pct).monospacedDigit().foregroundColor(.secondary) }
                        if let rate = row.rateText { Text(rate).monospacedDigit().foregroundColor(.secondary) }
                        if row.retryCommand != nil {
                            Button("Requeue") {
                                retryCandidate = row
                                confirmRetry = true
                            }
                            .disabled(monitor.retryingID != nil)
                            .accessibilityLabel("Requeue failed transfer \(row.title)")
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .confirmationDialog("Requeue this failed transfer?", isPresented: $confirmRetry, titleVisibility: .visible) {
            if let row = retryCandidate {
                Button("Requeue \(row.title)") { monitor.retryFailed(row) }
            }
            Button("Cancel", role: .cancel) { retryCandidate = nil }
        } message: {
            if let row = retryCandidate {
                Text("\(row.mode ?? "Transfer") \(row.queueID ?? "") from \(row.sourcePath ?? "?") to \(row.destination ?? "?"). \(row.failureDetail ?? "Review the failure before retrying.") The original overwrite and verification rules remain in force.")
            }
        }
    }
}

// MARK: - Logs tab (live-tail Manager-launched operations)

struct TransferLogsView: View {
    @ObservedObject var actions: TransferActionsModel
    @State private var selection: String?

    private var selectedOp: TransferOperation? { actions.operations.first { $0.id == selection } }

    private var hasFinished: Bool {
        actions.operations.contains { $0.state == .provisional || $0.state == .failed || $0.state == .stopped }
    }

    var body: some View {
        VStack(spacing: 0) {
            if hasFinished {
                HStack {
                    Spacer()
                    Button { actions.clearFinished() } label: { Label("Clear finished", systemImage: "trash") }
                        .buttonStyle(.borderless).font(.caption)
                        .help("Remove completed/failed/stopped transfers from this list (logs stay on disk)")
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            HSplitView {
                opList.frame(minWidth: 240, idealWidth: 280)
                if let op = selectedOp {
                    LogTailView(op: op, actions: actions)
                        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 36)).foregroundColor(.secondary).accessibilityHidden(true)
                        Text(actions.operations.isEmpty ? "No Manager logs in this session" : "Select a transfer to view its log")
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var opList: some View {
        Group {
            if actions.operations.isEmpty {
                VStack(spacing: 6) {
                    Text("No Manager logs in this session").font(.headline)
                    Text("Use Queue for queued transfers, or drag a file between panes to start a Manager transfer.")
                        .font(.caption).foregroundColor(.secondary)
                        .multilineTextAlignment(.center).frame(maxWidth: 240)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding()
            } else {
                List(actions.operations, selection: $selection) { op in
                    HStack(spacing: 8) {
                        TransferStateDot(state: op.state)
                        TransferModeBadge(mode: op.mode)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(op.title).font(.callout).lineLimit(1).truncationMode(.middle)
                            Text("\(op.mode.rawValue) · \(op.routeText)")
                                .font(.caption2).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                            if op.state == .retrying, let at = op.nextRetryAt {
                                HStack(spacing: 3) {
                                    Text("retry in"); Text(at, style: .timer).monospacedDigit()
                                    Text("· attempt \(op.attempt)/\(op.maxAttempts)")
                                }
                                .font(.caption2).foregroundColor(.orange)
                            }
                        }
                    }
                    .tag(op.id)
                    .accessibilityLabel("\(op.title), \(op.mode.rawValue) \(op.routeText), \(stateLabel(op.state))")
                }
            }
        }
    }

    private func stateLabel(_ s: TransferState) -> String {
        switch s {
        case .queued: return "queued"
        case .running:   return "running"
        case .retrying:  return "retrying after a failure"
        case .provisional: return "delivery unverified"
        case .failed:    return "failed"
        case .stopped:   return "stopped"
        }
    }
}

/// Status dot + (for VoiceOver) text — never colour alone.
struct TransferStateDot: View {
    let state: TransferState
    var body: some View {
        Group {
            switch state {
            case .queued: ProgressView().controlSize(.small)
            case .running:   ProgressView().controlSize(.small)
            case .retrying:  Image(systemName: "clock.arrow.circlepath").foregroundColor(.orange)
            case .provisional: Image(systemName: "exclamationmark.circle.fill").foregroundColor(.orange)
            case .failed:    Image(systemName: "xmark.octagon.fill").foregroundColor(.red)
            case .stopped:   Image(systemName: "minus.circle.fill").foregroundColor(.secondary)
            }
        }
        .frame(width: 16)
    }
}

/// Mode and lifecycle remain separate: a spinner never replaces Copy/Move.
struct TransferModeBadge: View {
    let mode: TransferMode?

    var body: some View {
        if let mode {
            Label(mode.rawValue, systemImage: mode.symbol)
                .font(.caption2.weight(.semibold))
                .foregroundColor(mode.color)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(mode.color.opacity(0.12), in: Capsule())
                .fixedSize()
                .help("\(mode.rawValue): \(mode.sourceDescription)")
                .accessibilityLabel("\(mode.rawValue). \(mode.sourceDescription)")
        }
    }
}

struct TransferProgressBar: View {
    let row: TransferRow

    var body: some View {
        if row.status == "running", row.sortPct >= 0 {
            ProgressView(value: Double(min(row.sortPct, 100)), total: 100)
                .progressViewStyle(.linear)
                .tint(TransferMode.fromQueue(row.mode)?.color ?? .accentColor)
                .frame(maxWidth: 260)
                .accessibilityLabel("Transfer progress")
        }
    }
}

/// Polls the operation's log file so the view follows a running transfer live,
/// and reads it once more when the op finishes.
@MainActor
final class LogTailer: ObservableObject {
    @Published var text = ""
    private var timer: Timer?

    func start(path: String, live: Bool) {
        read(path)
        timer?.invalidate()
        guard live else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.read(path) }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }
    deinit { timer?.invalidate() }

    private func read(_ path: String) {
        let t = TransferActionsModel.tail(path)
        if t != text { text = t }
    }
}

struct LogTailView: View {
    let op: TransferOperation
    @ObservedObject var actions: TransferActionsModel
    @StateObject private var tailer = LogTailer()

    private var isLive: Bool { op.state == .running || op.state == .retrying }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                TransferStateDot(state: op.state)
                TransferModeBadge(mode: op.mode)
                VStack(alignment: .leading, spacing: 1) {
                    Text(op.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(statusLine).font(.caption2).foregroundColor(.secondary)
                }
                Spacer()
                controls
                Button { NSWorkspace.shared.selectFile(op.logPath, inFileViewerRootedAtPath: "") } label: {
                    Label("Reveal Log", systemImage: "folder")
                }
                .buttonStyle(.borderless).font(.caption).help(op.logPath)
            }
            .padding(8)
            Divider()
            ScrollView {
                Text(tailer.text.isEmpty ? "…" : tailer.text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
        }
        .onAppear { tailer.start(path: op.logPath, live: isLive) }
        .onChange(of: op.state) { _ in tailer.start(path: op.logPath, live: isLive) }
        .onDisappear { tailer.stop() }
        .accessibilityLabel("Log for \(op.title), \(statusLine)")
    }

    private var statusLine: String {
        if op.queueID != nil { return op.queueSummary }
        switch op.state {
        case .queued: return op.queueSummary
        case .running:   return "attempt \(op.attempt)/\(op.maxAttempts) · running"
        case .retrying:  return "attempt \(op.attempt)/\(op.maxAttempts) failed · waiting to retry"
        case .provisional: return "exit 0 on attempt \(op.attempt); delivery unverified"
        case .failed:    return "failed after \(op.attempt) attempts"
        case .stopped:   return "stopped after \(op.attempt) attempts"
        }
    }

    @ViewBuilder private var controls: some View {
        switch op.state {
        case .retrying:
            if let at = op.nextRetryAt {
                HStack(spacing: 3) { Text("retry in"); Text(at, style: .timer).monospacedDigit() }
                    .font(.caption2).foregroundColor(.orange)
            }
            Button { actions.retryNow(op.id) } label: { Label("Retry Now", systemImage: "bolt.fill") }
                .buttonStyle(.borderless).font(.caption).accessibilityLabel("Retry now, skipping the backoff wait")
            Button { actions.stop(op.id) } label: { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(.borderless).font(.caption).foregroundColor(.red).accessibilityLabel("Stop retrying")
        case .failed, .stopped:
            if op.queueID == nil {
                Button { actions.retry(op.id) } label: { Label("Retry", systemImage: "arrow.clockwise") }
                    .buttonStyle(.borderless).font(.caption).accessibilityLabel("Retry from the first attempt")
            }
        default:
            EmptyView()
        }
    }
}
