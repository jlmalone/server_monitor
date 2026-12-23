import SwiftUI
import AppKit

struct ServiceWizardView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var monitor: ServiceMonitor
    
    // Edit mode support
    var editingService: Service?
    var isEditMode: Bool { editingService != nil }
    
    @State private var name = ""
    @State private var path = ""
    @State private var portStr = ""
    @State private var healthUrl = ""
    private struct Argument: Identifiable {
        let id = UUID()
        var value: String
    }
    @State private var arguments: [Argument] = []
    @State private var saveError: String?
    @State private var command = ""
    @State private var enabled = true
    @State private var keepAlive = true
    
    init(monitor: ServiceMonitor, editingService: Service? = nil) {
        self.monitor = monitor
        self.editingService = editingService
        
        // Pre-populate fields if editing
        if let service = editingService {
            _name = State(initialValue: service.name)
            _path = State(initialValue: service.path ?? "")
            _portStr = State(initialValue: service.port.map { String($0) } ?? "")
            _healthUrl = State(initialValue: service.healthCheckURL ?? "")
            _command = State(initialValue: service.command?.first ?? "")
            _arguments = State(initialValue: (service.command ?? []).dropFirst().map { Argument(value: $0) })
            _enabled = State(initialValue: service.enabled ?? true)
            _keepAlive = State(initialValue: service.keepAlive ?? true)
        }
    }
    
    var body: some View {
        VStack(spacing: 16) {
            ConsoleTitle(isEditMode ? "Edit Service" : "Add Service", symbol: "terminal")
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Name
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Name").font(.callout.weight(.medium))
                        TextField("My App", text: $name)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .disabled(isEditMode)
                    }

                    // Working Directory
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Working Directory").font(.callout.weight(.medium))
                        HStack {
                            TextField("/path/to/project", text: $path)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                            Button("Browse…") {
                                browseForFolder()
                            }
                        }
                    }

                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Executable").font(.headline)
                        TextField("/usr/bin/env", text: $command).accessibilityLabel("Executable")
                        HStack {
                            Text("Arguments").font(.headline)
                            Spacer()
                            Button("Add Argument") { arguments.append(Argument(value: "")) }
                        }
                        Text("Use one field per argument. Spaces and empty fields are preserved.")
                            .font(.callout).foregroundStyle(.secondary)
                        ForEach($arguments) { $argument in
                            HStack {
                                TextField("Argument", text: $argument.value)
                                Button {
                                    arguments.removeAll { $0.id == argument.id }
                                } label: { Label("Remove argument", systemImage: "minus.circle").labelStyle(.iconOnly) }
                            }
                        }
                    }.textFieldStyle(.roundedBorder)
                    Divider()
                    // Port and Health Check in HStack
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Port").font(.callout.weight(.medium))
                            TextField("3000", text: $portStr)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                                .frame(width: 80)
                                .onChange(of: portStr) { newValue in
                                    let filtered = newValue.filter { "0123456789".contains($0) }
                                    if filtered != newValue {
                                        portStr = filtered
                                    }
                                }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Health Check URL").font(.callout.weight(.medium))
                            TextField("auto: http://localhost:PORT", text: $healthUrl)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                        }
                    }

                    Divider()

                    // Options
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Options").font(.callout.weight(.medium))
                        Toggle("Enabled", isOn: $enabled)
                        Toggle("Keep Alive (restart on crash)", isOn: $keepAlive)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
            }
            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).padding(.horizontal).fixedSize(horizontal: false, vertical: true)
            }
            
            // Buttons
            Divider()
            HStack {
                Button("Cancel") {
                    presentationMode.wrappedValue.dismiss()
                }
                .keyboardShortcut(.escape, modifiers: [])
                
                Spacer()
                
                Button(action: saveService) {
                    Text(isEditMode ? "Save Changes" : "Add Service")
                }
                .keyboardShortcut(.return, modifiers: [])
                .disabled(!isFormValid)
                .buttonStyle(.borderedProminent)
            }
            .padding()
        }
        .frame(width: 560, height: 580)
    }
    
    private var isFormValid: Bool {
        !name.isEmpty && !path.isEmpty && !command.isEmpty
    }
    
    private func browseForFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"
        panel.message = "Choose the working directory for your service"
        
        if panel.runModal() == .OK {
            if let url = panel.url {
                path = url.path
            }
        }
    }
    
    private func generateIdentifier(_ name: String) -> String {
        let safeName = name.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "vision.salient.\(safeName)"
    }
    
    private func saveService() {
        do {
            try persistService()
            presentationMode.wrappedValue.dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func persistService() throws {
        let invocation = [command] + arguments.map(\.value)
        let port = Int(portStr)
        let healthCheck = healthUrl.isEmpty && editingService?.port == port && editingService != nil
            ? nil : (healthUrl.isEmpty ? port.map { "http://localhost:\($0)" } : healthUrl)
        
        if isEditMode, let existing = editingService {
            // Update existing service
            var updated = existing
            updated.path = path
            updated.command = invocation
            updated.port = port
            updated.healthCheckURL = healthCheck
            updated.enabled = enabled
            updated.keepAlive = keepAlive
            
            try monitor.update(service: updated)
        } else {
            // Create new service
            let identifier = generateIdentifier(name)
            
            let newService = Service(
                name: name,
                identifier: identifier,
                port: port,
                healthCheckURL: healthCheck,
                critical: true,
                path: path,
                command: invocation,
                enabled: enabled,
                keepAlive: keepAlive
            )
            
            try monitor.add(service: newService)
        }
    }
}

// Preview
struct ServiceWizardView_Previews: PreviewProvider {
    static var previews: some View {
        ServiceWizardView(monitor: ServiceMonitor())
    }
}
