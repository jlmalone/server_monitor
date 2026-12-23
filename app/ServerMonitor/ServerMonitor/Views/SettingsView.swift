import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var monitor: ServiceMonitor
    @ObservedObject var backgroundService: BackgroundServiceManager
    @State private var deletionError: String?
    @State private var showingWizard = false
    @State private var editingService: Service?
    @State private var serviceToDelete: Service?
    @State private var showDeleteConfirmation = false
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                ConsoleTitle("Manage Services", symbol: "server.rack")
                Spacer()
                Text("\(monitor.services.count) services")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding()

            Divider()

            HStack(spacing: 12) {
                Image(systemName: backgroundService.agentStatus == .enabled
                      ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundColor(backgroundService.agentStatus == .enabled ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Infrastructure Agent").font(.subheadline.bold())
                    Text("Agent: \(backgroundService.agentStatusText) · Login: \(backgroundService.loginStatusText)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    if let error = backgroundService.lastError {
                        Text(error).font(.caption2).foregroundColor(.red).lineLimit(2)
                    }
                }
                Spacer()
                if backgroundService.needsApproval {
                    Button("Open Login Items") { backgroundService.openLoginItemsSettings() }
                } else if backgroundService.agentStatus != .enabled {
                    Button("Register") { backgroundService.registerIfNeeded() }
                }
                Button(action: { backgroundService.refresh() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain).accessibilityLabel("Refresh agent status")
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            
            Divider()
            
            if monitor.services.isEmpty {
                // Empty state
                VStack(spacing: 16) {
                    Image(systemName: "tray")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("No Services")
                        .font(.headline)
                    Text("Add a service to get started")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button(action: { showingWizard = true }) {
                        Label("Add Service", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxHeight: .infinity)
            } else {
                // Services list
                List {
                    ForEach(monitor.services) { service in
                        ServiceRow(
                            service: service,
                            onEdit: { editingService = service },
                            onDelete: {
                                serviceToDelete = service
                                showDeleteConfirmation = true
                            }
                        )
                    }
                }
                .listStyle(InsetListStyle())
            }
            
            Divider()
            
            // Footer with Add button
            HStack {
                Button(action: { showingWizard = true }) {
                    Label("Add Service", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Button(action: { monitor.refreshServiceStatuses() }) {
                    Label("Refresh Service Status", systemImage: "arrow.clockwise")
                }
                .help("Check current service status")
            }
            .padding()
        }
        .frame(minWidth: 580, minHeight: 460)
        .alert("Couldn’t delete service", isPresented: Binding(
            get: { deletionError != nil }, set: { if !$0 { deletionError = nil } }
        )) { Button("OK") { deletionError = nil } } message: { Text(deletionError ?? "") }
        .sheet(isPresented: $showingWizard) {
            ServiceWizardView(monitor: monitor)
        }
        .sheet(item: $editingService) { service in
            ServiceWizardView(monitor: monitor, editingService: service)
        }
        .alert("Delete Service?", isPresented: $showDeleteConfirmation, presenting: serviceToDelete) { service in
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                do { try monitor.remove(service: service) }
                catch { deletionError = error.localizedDescription }
            }
        } message: { service in
            Text("Are you sure you want to delete \"\(service.name)\"? This will stop the service and remove its configuration.")
        }
    }
}

// MARK: - Service Row

struct ServiceRow: View {
    let service: Service
    let onEdit: () -> Void
    let onDelete: () -> Void
    
    var body: some View {
        HStack(spacing: 12) {
            // Status indicator
            VStack(spacing: 4) {
                Image(systemName: service.status.icon).foregroundStyle(service.status.color)
                Text(service.status.rawValue.capitalized).font(.caption)
            }.frame(width: 64)
            
            // Service info
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(service.name)
                        .font(.headline)
                    
                    if !(service.enabled ?? true) {
                        Text("DISABLED")
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.2))
                            .cornerRadius(3)
                    }
                }
                
                Text(service.identifier)
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                if let path = service.path {
                    Text(path)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            
            Spacer()
            
            // Port badge
            if let port = service.port {
                Text(":\(port)")
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.1))
                    .cornerRadius(4)
            }
            
            // Action buttons
            Button(action: onEdit) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit \(service.name)").help("Edit service")
            
            Button(action: onDelete) {
                Image(systemName: "trash")
                    .foregroundColor(.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete \(service.name)").help("Delete service")
        }
        .padding(.vertical, 10)
    }
}

// MARK: - Preview

struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        SettingsView(monitor: ServiceMonitor(), backgroundService: BackgroundServiceManager(autoRegister: false))
    }
}
