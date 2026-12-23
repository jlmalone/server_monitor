import SwiftUI

struct ConsoleTitle: View {
    let title: String
    let symbol: String

    init(_ title: String, symbol: String) {
        self.title = title
        self.symbol = symbol
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.title3.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            Text(title).font(.system(.title3, design: .rounded).weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        }
    }
}

extension View {
    func consoleSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5).allowsHitTesting(false))
    }
}

struct MenuBarView: View {
    @ObservedObject var monitor: ServiceMonitor

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Services", systemImage: "server.rack").font(.headline)
                Spacer()
                Menu("Bulk Actions") {
                    Button("Start All Enabled", action: monitor.startAll)
                        .disabled(monitor.runningCount == monitor.totalCount)
                    Button("Restart All Enabled", action: monitor.restartAll)
                        .disabled(monitor.totalCount == 0)
                    Divider()
                    Button("Stop All Running", role: .destructive, action: monitor.stopAll)
                        .disabled(!monitor.services.contains { $0.status == .running })
                }.fixedSize()
            }.padding(12)
            if monitor.services.isEmpty {
                Text("Choose Manage Services to add your first service.")
                    .foregroundStyle(.secondary).padding(.bottom, 16)
            }
            ForEach(monitor.services) { service in
                Divider().padding(.leading, 14)
                ServiceRowView(service: service, monitor: monitor)
            }
        }
    }
}

struct ServiceRowView: View {
    let service: Service
    @ObservedObject var monitor: ServiceMonitor

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: service.status.icon).foregroundStyle(service.status.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(service.name).font(.body.weight(.medium))
                HStack {
                    Text(service.status.rawValue.capitalized)
                    if service.enabled == false { Text("Disabled") }
                    if let port = service.port { Text(":\(port)") }
                    if let pid = service.pid { Text("PID \(pid)") }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let error = service.errorMessage {
                    Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            Spacer(minLength: 4)
            if service.status == .running {
                control("Restart", "arrow.clockwise") { monitor.restartService(service) }
                control("Stop", "stop.fill") { monitor.stopService(service) }
            } else {
                control("Start", "play.fill") { monitor.startService(service) }
            }
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func control(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 18, height: 20)
        }.buttonStyle(.bordered).help(title).accessibilityLabel("\(title) \(service.name)")
    }
}
