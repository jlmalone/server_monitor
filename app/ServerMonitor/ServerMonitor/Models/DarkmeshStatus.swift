import Foundation
import SwiftUI

/// Snapshot of darkmesh-vpn-guard's view of the machine's network protection
/// state. Mirrors `/tmp/darkmesh-status.json` written by `darkmesh-healthcheck`.
///
/// The supervised healthcheck publishes a fresh snapshot periodically. This model is read-only — the
/// menu bar shows what the healthcheck found, it doesn't make decisions.
struct DarkmeshStatus: Codable, Equatable {
    let timestamp: String
    let vpnState: String
    let internetOk: Bool
    let dnsOk: Bool
    let tailscaleOk: Bool
    let verdict: String           // GO | DEGRADED | NO-GO | OFF | CAPTIVE | PENDING
    let autoDisconnected: Bool
    let autoDisconnectReason: String
    let autoDisconnectAt: String

    // Added in status schema 2. Optional so older status files decode to nil and
    // a missing field never breaks the panel (tolerate-or-warn).
    let schema: Int?
    let maxAgeSeconds: Int?
    let desired: String?
    let servicesOk: Bool?
    let reconnect: Reconnect?
    let pf: PFState?
    let inetE2EOk: Bool?
    let inetIpOk: Bool?
    let crdRequired: Bool?
    let crdOk: Bool?
    let crdReason: String?
    let dnsOverrideActive: Bool?
    let breakers: [String: Breaker]?
    let postureProfile: String?
    let postureReason: String?
    var machineID: UUID? = nil

    enum CodingKeys: String, CodingKey {
        case timestamp
        case vpnState                = "vpn_state"
        case internetOk              = "internet_ok"
        case dnsOk                   = "dns_ok"
        case tailscaleOk             = "tailscale_ok"
        case verdict
        case autoDisconnected        = "auto_disconnected"
        case autoDisconnectReason    = "auto_disconnect_reason"
        case autoDisconnectAt        = "auto_disconnect_at"
        case schema
        case maxAgeSeconds         = "max_age_seconds"
        case desired
        case servicesOk              = "services_ok"
        case reconnect
        case pf
        case inetE2EOk             = "inet_e2e_ok"
        case inetIpOk              = "inet_ip_ok"
        case crdRequired           = "crd_required"
        case crdOk                 = "crd_ok"
        case crdReason             = "crd_reason"
        case dnsOverrideActive     = "dns_override_active"
        case breakers
        case postureProfile       = "posture_profile"
        case postureReason        = "posture_reason"
        case machineID            = "machine_id"
    }

    /// Recovery snapshot authored by the reconnect watchdog and merged into the
    /// status file by the healthcheck (status schema 2+).
    struct Reconnect: Codable, Equatable {
        let phase: String?
        let vpnState: String?
        let consecutiveFails: Int?
        let appRestarts: Int?
        let gaveUp: Bool?
        let tunnelIp: String?
        let updatedAt: String?

        enum CodingKeys: String, CodingKey {
            case phase
            case vpnState         = "vpn_state"
            case consecutiveFails = "consecutive_fails"
            case appRestarts      = "app_restarts"
            case gaveUp           = "gave_up"
            case tunnelIp         = "tunnel_ip"
            case updatedAt        = "updated_at"
        }
    }

    /// PF kill-switch state authored by vpn-guard and merged into the status file
    /// by the healthcheck (status schema 2+). `pfAnchorEvaluated` is the
    /// "is the kill-switch actually wired" signal — false means loaded-but-dead.
    struct PFState: Codable, Equatable {
        let pfEnabled: Bool?
        let pfAnchor: String?
        let pfAnchorEvaluated: Bool?
        let pfKillActive: Bool?
        let pfKillRequested: Bool?
        let checkedAt: String?
        let healthcheckValidated: Bool?
        let evidenceReason: String?
        let operationSucceeded: Bool?
        var policyGeneration: String? = nil

        enum CodingKeys: String, CodingKey {
            case pfEnabled         = "pf_enabled"
            case pfAnchor          = "pf_anchor"
            case pfAnchorEvaluated = "pf_anchor_evaluated"
            case pfKillActive      = "pf_kill_active"
            case pfKillRequested   = "pf_kill_requested"
            case checkedAt         = "checked_at"
            case healthcheckValidated = "healthcheck_validated"
            case evidenceReason    = "evidence_reason"
            case operationSucceeded = "operation_succeeded"
            case policyGeneration   = "policy_generation"
        }

        static func isFresh(_ checkedAt: String?, now: Date = Date()) -> Bool {
            guard let checkedAt, let date = ISO8601DateFormatter().date(from: checkedAt) else { return false }
            return (0...120).contains(now.timeIntervalSince(date))
        }
    }

    struct Breaker: Codable, Equatable {
        let state: String?
        let rung: Int?
        let cycles: Int?
        let openedAt: Int?
        let gaveUp: Bool?
        let lastAction: String?

        enum CodingKeys: String, CodingKey {
            case state
            case rung
            case cycles
            case openedAt  = "opened_at"
            case gaveUp    = "gave_up"
            case lastAction = "last_action"
        }
    }

    /// Schema 3+ is fail-closed: a missing supervisor verdict is not healthy.
    var servicesHealthy: Bool { servicesOk == true }

    var authoredAt: Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp)
    }

    /// True only when the PF kill-switch is confirmed wired (anchor evaluated).
    /// nil when the status file predates the PF field (tolerate-or-warn).
    var pfKillSwitchWired: Bool? { vpnTransferClientBlocked.map { _ in true } }

    /// True while the PF gate for the VPN-bound public-network transfer client
    /// is intentionally blocking. Private LAN/Tailscale transfers are separate.
    var vpnTransferClientBlocked: Bool? {
        guard let pf, pf.healthcheckValidated == true, pf.evidenceReason == "confirmed",
              pf.operationSucceeded != false, pf.pfEnabled == true,
              pf.pfAnchor == "com.apple/vpn-guard", pf.pfAnchorEvaluated == true,
              let active = pf.pfKillActive, pf.pfKillRequested == active,
              let authoredAt, PFState.isFresh(pf.checkedAt, now: authoredAt),
              PFState.isFresh(pf.checkedAt) else { return nil }
        return active
    }

    var gaveUpFaults: [String] {
        breakers?.compactMap { key, value in value.gaveUp == true ? key : nil }.sorted() ?? []
    }

    /// Color cue for the menu-bar status row.
    var verdictColor: Color {
        switch verdict {
        case "GO":       return .green
        case "NO-GO":    return .red
        case "DEGRADED", "PENDING", "CAPTIVE": return .yellow
        case "OFF", "IDLE": return .secondary
        default:         return .gray
        }
    }

    /// One-glance emoji for the menu-bar icon and headlines.
    var verdictEmoji: String {
        switch verdict {
        case "GO":       return "🟢"
        case "NO-GO":    return "🔴"
        case "DEGRADED", "PENDING", "CAPTIVE": return "🟡"
        case "OFF", "IDLE": return "⚪️"
        default:         return "❔"
        }
    }
}
