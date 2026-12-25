import SwiftUI

/// Bottom-of-menu section: always shows the app's own version + build, and (when
/// version commands are configured) an expandable list of the tools it monitors.
/// Expanding runs the commands lazily; a Refresh button re-runs them.
struct VersionsView: View {
    @ObservedObject var monitor: VersionMonitor
    @State private var expanded = false

    var body: some View {
        Group {
            if monitor.hasComponents {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 4) {
                        if monitor.releaseManifestUnavailable {
                            Text("Packaged release manifest unavailable")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let packagedAppVersion = monitor.packagedAppVersion {
                            row("Server Monitor packaged", packagedAppVersion, failed: false)
                        }
                        ForEach(monitor.statusSchemaChecks) { check in
                            row(check.id, check.result, failed: check.incompatible)
                        }
                        ForEach(monitor.rollbackArchiveChecks) { check in
                            row("\(check.id) previous \(check.version)", check.result.rawValue,
                                failed: check.result == .differs || check.result == .sizeDiffers)
                        }
                        if !monitor.rollbackArchiveChecks.isEmpty {
                            Text("Archive checks cover the recorded digest. Rollback compatibility is unverified.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        ForEach(monitor.components) { c in
                            row(c.label,
                                c.version ?? (monitor.loading ? "…" : "unavailable"),
                                failed: c.failed && !monitor.loading)
                            if c.comparesRelease && !monitor.loading {
                                row("Packaged", c.packaged ?? "unknown", failed: false)
                                row("Running", c.running ?? "unknown", failed: false)
                                if let packaged = c.packaged, let installed = c.version, installed != packaged {
                                    Text("Installed version differs from the packaged version")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                if let running = c.running, let installed = c.version, installed != running {
                                    Text("Running version differs from the installed version")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                if let installedIdentity = c.installedIdentity {
                                    identityRow("Installed identity", installedIdentity)
                                }
                                if let runningIdentity = c.runningIdentity {
                                    identityRow("Running identity", runningIdentity)
                                }
                            }
                        }
                        HStack {
                            Spacer()
                            if monitor.loading {
                                ProgressView().controlSize(.small)
                            } else {
                                Button { monitor.refresh() } label: {
                                    Label("Refresh", systemImage: "arrow.clockwise")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                                .help("Re-run version checks")
                            }
                        }
                        .padding(.top, 2)
                    }
                    .padding(.leading, 4)
                    .padding(.top, 4)
                } label: {
                    header
                }
                .onChange(of: expanded) { open in if open { monitor.refreshIfNeeded() } }
                .padding(.horizontal)
                .padding(.vertical, 6)
            } else {
                header
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            }
        }
    }

    private func identityRow(_ label: String, _ identity: ReleaseIdentityComparison) -> some View {
        let artifact = identity.artifactSizeDiffers ? "artifact size differs" : "artifact \(identity.artifact.rawValue)"
        return row(label, "source \(identity.source.rawValue) · \(artifact)",
                   failed: identity.source == .differs || identity.artifact == .differs)
    }

    /// Always-visible line naming the app and its version/build.
    private var header: some View {
        HStack(spacing: 6) {
            Text("Server Monitor")
                .font(.caption)
                .foregroundColor(.primary)
            Spacer()
            Text(monitor.appVersionText)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
    }

    private func row(_ label: String, _ value: String, failed: Bool) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospaced())
                .foregroundColor(failed ? .red : .secondary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
