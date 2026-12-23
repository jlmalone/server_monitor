import AppKit
import Combine
import SwiftUI

@main
@MainActor
enum ServerMonitorEntryPoint {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "search-offline" {
            exit(OfflineCatalogCLI.run(Array(arguments.dropFirst())))
        }
        ServerMonitorApp.main()
    }
}

@MainActor
struct ServerMonitorApp: App {
    @StateObject private var monitor: ServiceMonitor
    @StateObject private var darkmesh: DarkmeshStatusMonitor
    @StateObject private var worker: WorkerStatusMonitor
    @StateObject private var lidSleep: LidSleepMonitor
    @StateObject private var transfers: TransfersMonitor
    @StateObject private var transferActions: TransferActionsModel
    @StateObject private var protection: ProtectionMonitor
    @StateObject private var versions: VersionMonitor
    @StateObject private var backgroundService: BackgroundServiceManager

    // AppKit owns the status item and popover. SwiftUI's MenuBarExtra window can
    // silently stop presenting after macOS privacy or service-state changes.
    private let statusBarController: StatusBarController

    init() {
        let monitor = ServiceMonitor()
        let darkmesh = DarkmeshStatusMonitor()
        let worker = WorkerStatusMonitor()
        let lidSleep = LidSleepMonitor()
        let transfers = TransfersMonitor()
        let transferActions = TransferActionsModel(transfers: transfers)
        let protection = ProtectionMonitor()
        let versions = VersionMonitor()
        let autoRegisterBackgroundServices =
            ProcessInfo.processInfo.environment["SERVER_MONITOR_DISABLE_AUTO_REGISTER"] != "1"
        let backgroundService = BackgroundServiceManager(autoRegister: autoRegisterBackgroundServices)

        _monitor = StateObject(wrappedValue: monitor)
        _darkmesh = StateObject(wrappedValue: darkmesh)
        _worker = StateObject(wrappedValue: worker)
        _lidSleep = StateObject(wrappedValue: lidSleep)
        _transfers = StateObject(wrappedValue: transfers)
        _transferActions = StateObject(wrappedValue: transferActions)
        _protection = StateObject(wrappedValue: protection)
        _versions = StateObject(wrappedValue: versions)
        _backgroundService = StateObject(wrappedValue: backgroundService)

        statusBarController = StatusBarController(
            monitor: monitor,
            darkmesh: darkmesh,
            worker: worker,
            lidSleep: lidSleep,
            transfers: transfers,
            transferActions: transferActions,
            protection: protection,
            versions: versions,
            backgroundService: backgroundService
        )
        AppResourceGuard.shared.start()
    }

    var body: some Scene {
        // The user-facing windows are owned by StatusBarController so opening
        // them never depends on a MenuBarExtra scene being presentable.
        Settings {
            EmptyView()
        }
    }
}

@MainActor
private struct StatusPopoverContent: View {
    @ObservedObject var monitor: ServiceMonitor
    @ObservedObject var darkmesh: DarkmeshStatusMonitor
    @ObservedObject var worker: WorkerStatusMonitor
    @ObservedObject var lidSleep: LidSleepMonitor
    @ObservedObject var transfers: TransfersMonitor
    @ObservedObject var transferActions: TransferActionsModel
    @ObservedObject var protection: ProtectionMonitor
    @ObservedObject var versions: VersionMonitor
    @ObservedObject var storage: StorageMonitor

    let openManager: () -> Void
    let openSettings: () -> Void
    let openNetwork: () -> Void
    let openStorage: () -> Void


    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ConsoleTitle("Server Monitor", symbol: "server.rack")
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text(monitor.totalCount == 0 ? "No enabled services" : "\(monitor.runningCount) of \(monitor.totalCount) running")
                        .font(.headline.monospacedDigit())
                    if let date = monitor.lastUpdate {
                        Text("Checked \(date, style: .time)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button(action: monitor.refreshServiceStatuses) {
                    Label("Refresh services", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }.help("Refresh services")
            }.padding(16)
            Divider()
            HStack(spacing: 8) {
                destination("Network", "network", openNetwork)
                destination("Storage", "internaldrive", openStorage)
                destination("Manager", "arrow.left.arrow.right", openManager)
            }.padding(12)
            ScrollView {
                VStack(spacing: 12) {
                    DarkmeshStatusView(monitor: darkmesh, protection: protection).consoleSurface()
                    VStack(spacing: 0) {
                        WorkerStatusView(monitor: worker)
                        if lidSleep.isLaptop {
                            Divider()
                            LidSleepView(monitor: lidSleep)
                        }
                        Divider()
                        Label(storage.localFree.map { "\(StorageDrive.bytes($0)) free" } ?? "Free space unavailable",
                              systemImage: "internaldrive")
                            .font(.callout.monospacedDigit())
                            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    }.consoleSurface()
                    TransfersView(monitor: transfers, actions: transferActions).consoleSurface()
                    MenuBarView(monitor: monitor).consoleSurface()
                    VersionsView(monitor: versions).consoleSurface()
                }.padding(.horizontal, 12).padding(.bottom, 12)
            }
            Divider()
            HStack {
                Button(action: openSettings) { Label("Manage Services", systemImage: "slider.horizontal.3") }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }.buttonStyle(.borderless)
            }.padding(14)
        }
        .frame(width: 420)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func destination(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.callout.weight(.medium))
                .frame(maxWidth: .infinity).padding(.vertical, 4)
        }.buttonStyle(.bordered)
    }
}

@MainActor
private final class StatusBarController: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private let monitor: ServiceMonitor
    private let darkmesh: DarkmeshStatusMonitor
    private let worker: WorkerStatusMonitor
    private let lidSleep: LidSleepMonitor
    private let transfers: TransfersMonitor
    private let transferActions: TransferActionsModel
    private let protection: ProtectionMonitor
    private let versions: VersionMonitor
    private let backgroundService: BackgroundServiceManager
    private var network: NetworkPostureMonitor?
    private let storage = StorageMonitor()
    private lazy var incidentMonitor = InfrastructureIncidentMonitor(monitor: storage, darkmesh: darkmesh, transfers: transfers)
    private var storageWindow: NSWindow?

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()
    private var settingsWindow: NSWindow?
    private var managerWindow: NSWindow?
    private var networkWindow: NSWindow?

    init(
        monitor: ServiceMonitor,
        darkmesh: DarkmeshStatusMonitor,
        worker: WorkerStatusMonitor,
        lidSleep: LidSleepMonitor,
        transfers: TransfersMonitor,
        transferActions: TransferActionsModel,
        protection: ProtectionMonitor,
        versions: VersionMonitor,
        backgroundService: BackgroundServiceManager
    ) {
        self.monitor = monitor
        self.darkmesh = darkmesh
        self.worker = worker
        self.lidSleep = lidSleep
        self.transfers = transfers
        self.transferActions = transferActions
        self.protection = protection
        self.versions = versions
        self.backgroundService = backgroundService
        super.init()

        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        observeStatusChanges()
        _ = incidentMonitor

        // SwiftUI constructs its App value before AppKit has completed startup
        // on some macOS releases. Creating an NSStatusItem synchronously from
        // that initializer can trap inside NSStatusBar. The first main-run-loop
        // turn happens after application startup has unwound.
        DispatchQueue.main.async { [weak self] in
            self?.installStatusItem()
        }
    }

    deinit {
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item

        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp])
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("Server Monitor")
            button.toolTip = "Server Monitor"
        }

        updateStatusItem()
    }

    @objc private func togglePopover(_ sender: Any?) {
        storage.refreshLocal()
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            loadPopoverContent()
            let available = button.window?.screen?.visibleFrame.height ?? 800
            popover.contentSize = NSSize(width: 420, height: min(760, available - 42))
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        // Keep the always-on status item cheap. Releasing the off-screen SwiftUI
        // tree prevents every monitor tick from laying out a hidden full panel.
        popover.contentViewController = nil
    }

    private func loadPopoverContent() {
        guard popover.contentViewController == nil else { return }
        let content = StatusPopoverContent(
            monitor: monitor,
            darkmesh: darkmesh,
            worker: worker,
            lidSleep: lidSleep,
            transfers: transfers,
            transferActions: transferActions,
            protection: protection,
            versions: versions,
            storage: storage,
            openManager: { [weak self] in self?.showManager() },
            openSettings: { [weak self] in self?.showSettings() },
            openNetwork: { [weak self] in self?.showNetworkStatus() },
            openStorage: { [weak self] in self?.showStorageStatus() }
        )
        popover.contentViewController = NSHostingController(rootView: content)
    }

    private func observeStatusChanges() {
        let publishers: [AnyPublisher<Void, Never>] = [
            monitor.objectWillChange.eraseToAnyPublisher(),
            darkmesh.objectWillChange.eraseToAnyPublisher(),
            transfers.objectWillChange.eraseToAnyPublisher(),
            transferActions.objectWillChange.eraseToAnyPublisher(),
            protection.objectWillChange.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(publishers)
            .sink { [weak self] in
                DispatchQueue.main.async {
                    self?.updateStatusItem()
                }
            }
            .store(in: &cancellables)
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let presentation = statusPresentation
        let base = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let color = NSImage.SymbolConfiguration(hierarchicalColor: presentation.color)
        let image = NSImage(
            systemSymbolName: monitor.overallStatus.icon,
            accessibilityDescription: presentation.description
        )?.withSymbolConfiguration(base.applying(color))
        image?.isTemplate = false
        button.image = image
        button.contentTintColor = nil
        button.setAccessibilityLabel(presentation.description)
        button.toolTip = presentation.description
    }

    private struct StatusPresentation {
        let color: NSColor
        let description: String
    }

    /// Combined menu-bar presentation. Network policy remains owned by Darkmesh;
    /// this read-only description explains the producer evidence behind the color.
    private var statusPresentation: StatusPresentation {
        let status = darkmesh.status
        let connectivity = [
            status.map { "internet \($0.internetOk ? "up" : "down")" },
            status.map { "DNS \($0.dnsOk ? "up" : "down")" },
            status.map { "Tailscale \($0.tailscaleOk ? "up" : "down")" },
            status.map { "VPN \($0.vpnState.lowercased())" }
        ].compactMap { $0 }.joined(separator: ", ")
        let posture = status?.postureProfile.map { "Posture: \($0)." } ?? "Posture unavailable."

        if let unavailable = darkmesh.staleReason ?? darkmesh.schemaError ?? darkmesh.parseError {
            return StatusPresentation(color: .systemGray, description: "Server Monitor unavailable. \(posture) \(unavailable)")
        }
        if darkmesh.fileMissing || status == nil {
            return StatusPresentation(color: .systemGray, description: "Server Monitor unavailable. \(posture) Darkmesh status is unavailable.")
        }
        if status?.verdict == "NO-GO" || status?.servicesHealthy == false || monitor.overallStatus == .stopped {
            let reason = status?.postureReason ?? "A required service or containment check failed."
            return StatusPresentation(color: .systemRed, description: "Server Monitor failed. \(posture) \(connectivity). \(reason)")
        }
        if status?.verdict == "DEGRADED" {
            let reason = status?.postureReason ?? "Optional VPN or another protection signal needs attention."
            return StatusPresentation(color: .systemOrange, description: "Server Monitor degraded. \(posture) \(connectivity). \(reason)")
        }
        if protection.atRisk {
            let failing = protection.failing.map(\.label).joined(separator: ", ")
            let reason = failing.isEmpty ? "Protection audit is pending." : "Protection checks need attention: \(failing)."
            return StatusPresentation(color: .systemOrange, description: "Server Monitor degraded. \(posture) \(connectivity). \(reason)")
        }
        if transfers.blocksOverallHealthy {
            return StatusPresentation(color: .systemOrange, description: "Server Monitor degraded. \(posture) \(connectivity). Transfers: \(transfers.headline).")
        }
        if transferActions.needsAttention {
            return StatusPresentation(color: .systemOrange, description: "Server Monitor degraded. \(posture) \(connectivity). A transfer action needs review.")
        }
        if status?.verdict == "GO" {
            switch monitor.overallStatus {
            case .running:
                let queue = transfers.queueFailed > 0 && transfers.queueRunning > 0
                    ? " Transfers: \(transfers.headline); failed entries need review."
                    : ""
                let gate = darkmesh.vpnTransferClientBlocked.map {
                    $0 ? "Transfer block confirmed." : "Transfer block cleared."
                } ?? "Transfer enforcement unverified."
                return StatusPresentation(color: .systemGreen, description: "Services healthy. \(posture) \(connectivity). \(gate)\(queue)")
            case .stopped: return StatusPresentation(color: .systemRed, description: "Server Monitor failed. \(posture) A required service is stopped.")
            case .checking: return StatusPresentation(color: .systemOrange, description: "Server Monitor checking. \(posture) \(connectivity).")
            case .unknown: return StatusPresentation(color: .systemGray, description: "Server Monitor unavailable. \(posture) Service state is unknown.")
            }
        }
        return StatusPresentation(color: .systemOrange, description: "Server Monitor degraded. \(posture) \(connectivity). Status is \(status?.verdict ?? "unknown").")
    }

    private func showSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let controller = NSHostingController(
                rootView: SettingsView(monitor: monitor, backgroundService: backgroundService)
            )
            let window = NSWindow(contentViewController: controller)
            window.title = "Manage Services"
            window.setContentSize(NSSize(width: 680, height: 520))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        present(settingsWindow)
    }

    private func showManager() {
        popover.performClose(nil)
        if managerWindow == nil {
            let controller = NSHostingController(rootView: TransferHistoryWindow(actions: transferActions, transfers: transfers))
            let window = NSWindow(contentViewController: controller)
            window.title = "Manager"
            window.setContentSize(NSSize(width: 920, height: 600))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            managerWindow = window
        }
        present(managerWindow)
    }

    private func showNetworkStatus() {
        popover.performClose(nil)
        if networkWindow == nil {
            let monitor = NetworkPostureMonitor()
            monitor.start()
            let controller = NSHostingController(rootView: NetworkStatusWindow(monitor: monitor, darkmesh: darkmesh))
            let window = NSWindow(contentViewController: controller)
            window.title = "Network Status"
            window.setContentSize(NSSize(width: 760, height: 600))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            networkWindow = window
            network = monitor
        }
        present(networkWindow)
    }

    private func showStorageStatus() {
        popover.performClose(nil)
        if storageWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: StorageStatusWindow(
                monitor: storage, darkmesh: darkmesh, transfers: transfers, versions: versions,
                incidentMonitor: incidentMonitor
            )))
            window.title = "Infrastructure"
            window.setContentSize(NSSize(width: 860, height: 600))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            storageWindow = window
        }
        present(storageWindow)
    }

    private func present(_ window: NSWindow?) {
        guard let window else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === settingsWindow {
            settingsWindow = nil
        } else if window === managerWindow {
            managerWindow = nil
        } else if window === storageWindow {
            storage.stop()
            storageWindow = nil
        } else if window === networkWindow {
            network?.stop()
            network = nil
            networkWindow = nil
        }
    }
}
