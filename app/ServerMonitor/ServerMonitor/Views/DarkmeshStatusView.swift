import SwiftUI

/// Compact "darkmesh protection" panel for the menu-bar dropdown.
///
/// Renders a one-line headline (verdict + emoji) plus a small grid of probe
/// indicators (Internet / DNS / Tailscale / the transfer client-via-VPN) and a
/// "last auto-disconnect" footnote when applicable. Tapping the row opens
/// the full status file in Finder for forensics.
struct DarkmeshStatusView: View {
    @ObservedObject var monitor: DarkmeshStatusMonitor
    @ObservedObject var protection: ProtectionMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header

            if let s = monitor.status {
                probeGrid(s)
                recoveryState(s)
                if let machineID = s.machineID {
                    Text("Machine ID \(machineID.uuidString.lowercased())")
                        .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if s.autoDisconnected || !s.autoDisconnectAt.isEmpty {
                    autoDisconnectFootnote(s)
                }
            } else if monitor.fileMissing {
                Text("darkmesh healthcheck not installed (run install-user-tools)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else if let err = monitor.parseError {
                Text("status file unreadable: \(err)")
                    .font(.caption2)
                    .foregroundColor(.red)
            } else if let reason = monitor.staleReason ?? monitor.schemaError {
                Text(reason)
                    .font(.caption2)
                    .foregroundColor(.red)
            }

            integritySection
        }
        .padding(.horizontal)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var header: some View {
        HStack {
            Label("VPN Protection", systemImage: "shield")
                .font(.headline)
            Spacer()
            if let s = monitor.status {
                let profileSatisfied = s.verdict == "GO" && s.servicesHealthy
                let label = profileSatisfied
                    ? "Profile satisfied"
                    : (s.verdict == "GO" ? "Supervisor degraded" : "\(s.verdictEmoji) \(s.verdict)")
                let color = s.servicesHealthy ? s.verdictColor : Color.red
                Text(label)
                    .font(.caption.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.2))
                    .foregroundColor(color)
                    .cornerRadius(4)
            } else {
                Text("Unavailable")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func probeGrid(_ s: DarkmeshStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            probeRow("VPN", value: s.vpnState, ok: s.vpnState == "Connected")
            let e2e = s.inetE2EOk ?? s.internetOk
            probeRow("Open internet", value: e2e ? "reachable" : "unreachable", ok: e2e)
            if let rawIP = s.inetIpOk {
                probeRow("Raw IP", value: rawIP ? "reachable" : "unreachable", ok: rawIP)
            }
            probeRow("DNS",        value: s.dnsOk ? "resolves" : "broken",              ok: s.dnsOk)
            probeRow("Tailscale",  value: s.tailscaleOk ? "online" : "unreachable",    ok: s.tailscaleOk)
            if let servicesOK = s.servicesOk {
                probeRow("Supervisor", value: servicesOK ? "healthy" : "degraded", ok: servicesOK)
            }
            let transferGate = monitor.vpnTransferClientBlocked.map { $0 ? "Block rules confirmed" : "Block rules cleared" }
            probeRow("Transfer gate", value: transferGate ?? "Enforcement unverified", ok: nil)
            if s.crdRequired == true {
                probeRow("Remote access", value: s.crdOk == true ? "reachable" : (s.crdReason ?? "unreachable"),
                         ok: s.crdOk == true)
            } else if s.crdRequired == false {
                probeRow("Remote access", value: "not required", ok: nil)
            }
        }
    }

    @ViewBuilder
    private func probeRow(_ label: String, value: String, ok: Bool?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok.map { $0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill" } ?? "minus.circle")
                .foregroundStyle(ok.map { $0 ? Color.green : Color.red } ?? Color.secondary)
                .frame(width: 16).accessibilityHidden(true)
            Text(label).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(value).font(.callout.weight(.medium)).multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func recoveryState(_ s: DarkmeshStatus) -> some View {
        if !s.gaveUpFaults.isEmpty {
            Text("Recovery stopped: \(s.gaveUpFaults.joined(separator: ", "))")
                .font(.caption2.bold())
                .foregroundColor(.red)
        } else if s.dnsOverrideActive == true {
            Text("Temporary DNS recovery active")
                .font(.caption2)
                .foregroundColor(.orange)
        }
    }

    @ViewBuilder
    private func autoDisconnectFootnote(_ s: DarkmeshStatus) -> some View {
        if !s.autoDisconnectAt.isEmpty {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "bolt.shield")
                    .font(.caption2)
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Auto-disconnected at \(s.autoDisconnectAt)")
                        .font(.caption2)
                        .foregroundColor(.orange)
                    if !s.autoDisconnectReason.isEmpty {
                        Text(s.autoDisconnectReason)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    /// Compact read-only fail-closed integrity row: an OK / AT RISK badge
    /// distinct from the VPN verdict plus the failing invariants.
    @ViewBuilder
    private var integritySection: some View {
        if protection.configured {
            Divider().padding(.vertical, 2)
            HStack(spacing: 8) {
                Image(systemName: protection.atRisk ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                    .font(.caption)
                    .foregroundColor(protection.badgeColor)
                Text("Protection")
                    .font(.caption)
                    .frame(width: 78, alignment: .leading)
                Text(protection.badgeText)
                    .font(.caption2.bold())
                    .foregroundColor(protection.badgeColor)
                Spacer()
                if protection.isRefreshing {
                    ProgressView().controlSize(.small)
                }
            }
            if protection.atRisk {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(protection.failing) { f in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 6) {
                                Circle().fill(Color.red).frame(width: 5, height: 5)
                                Text(f.note.map { "\(f.label) · \($0)" } ?? f.label)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            if let detail = f.detail {
                                Text(detail)
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.red)
                                    .lineLimit(2)
                                    .padding(.leading, 11)
                            }
                        }
                    }
                }
                .padding(.leading, 2)
            }
            if let checkedAt = protection.lastCheckedAt {
                Text("Last audit \(checkedAt.formatted(.relative(presentation: .numeric)))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

#Preview {
    DarkmeshStatusView(monitor: DarkmeshStatusMonitor(pollInterval: 60),
                       protection: ProtectionMonitor(pollInterval: 60))
        .frame(width: 396)
}
