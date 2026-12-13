import Foundation
import SwiftUI

// MARK: - Component versions
//
// Surfaces the app's OWN version/build (from the bundle) plus the versions of the
// external tools it monitors. WHICH tools and HOW each one reports its version is
// machine-specific and lives ONLY in untracked ~/.config/server-monitor/versions.json
// (schema in config/versions.example.json). This open-source code just runs the
// configured argv positionally and shows the first line of its output. No tool
// names, host paths, or vendor specifics here. With no config only the app's own
// version shows.
//
// Version commands run LAZILY (first time the panel is expanded, and on manual
// Refresh) and are cached, never on a status poll, so a heavyweight probe (e.g.
// a JVM CLI or `brew`) costs nothing until you actually look.

/// One external component whose version we surface. `command` prints the version
/// on stdout; the first non-empty line is displayed.
struct VersionComponent: Codable, Identifiable {
    var label: String
    var command: [String]   // argv; first line of stdout = version string
    var enabled: Bool?
    var manifestComponent: String?
    var runningCommand: [String]?
    var id: String { label }
}

struct VersionsConfig: Codable {
    var components: [VersionComponent]
    var releaseManifestPath: String?

    static func load() -> VersionsConfig? {
        let path = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".config/server-monitor/versions.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(VersionsConfig.self, from: data)
    }
}

private struct PackagedVersions: Decodable {
    struct Component: Decodable {
        let version: String
        let sourceCommit: String
        let artifactSha256: String
    }

    let schema: Int
    let components: [String: Component]

    static func load(_ path: String) -> Self? {
        guard (path as NSString).isAbsolutePath else { return nil }
        let url = URL(fileURLWithPath: path)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let limit = 128 * 1024
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let manifest = try? JSONDecoder().decode(Self.self, from: data), manifest.schema == 1,
              manifest.components.values.allSatisfy({
                  !$0.version.isEmpty &&
                  $0.sourceCommit.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil &&
                  $0.artifactSha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
              }) else { return nil }
        return manifest
    }
}

/// Resolved version for display.
struct ComponentVersion: Identifiable {
    let id: String
    let label: String
    var version: String?     // nil until resolved / on failure
    var failed: Bool
    var packaged: String? = nil
    var running: String? = nil
    var comparesRelease: Bool = false
}

@MainActor
final class VersionMonitor: ObservableObject {
    /// The app's own version + build, always available from the bundle.
    let appVersion: String
    let appBuild: String

    @Published private(set) var components: [ComponentVersion]
    @Published private(set) var loading = false
    @Published private(set) var loadedOnce = false
    @Published private(set) var releaseManifestUnavailable = false
    @Published private(set) var packagedAppVersion: String?

    private let config: VersionsConfig?

    init() {
        let info = Bundle.main.infoDictionary
        self.appVersion = (info?["CFBundleShortVersionString"] as? String) ?? "?"
        self.appBuild   = (info?["CFBundleVersion"] as? String) ?? "?"
        let cfg = VersionsConfig.load()
        self.config = cfg
        let enabled = (cfg?.components ?? []).filter { $0.enabled ?? true }
        self.components = enabled.map {
            ComponentVersion(id: $0.label, label: $0.label, version: nil, failed: false)
        }
    }

    /// "1.0.1 (2)": short version with build in parentheses.
    var appVersionText: String { "\(appVersion) (\(appBuild))" }

    var hasComponents: Bool { !components.isEmpty || config?.releaseManifestPath != nil }

    /// Run every enabled component command off the UI actor with a deadline.
    /// Lazy + cached: called on first expand and on manual Refresh, never on a poll.
    func refresh() {
        guard let cfg = config, !loading else { return }
        let comps = cfg.components.filter { $0.enabled ?? true }
        guard !comps.isEmpty || cfg.releaseManifestPath != nil else { return }
        loading = true
        Task.detached {
            let manifest = cfg.releaseManifestPath.flatMap(PackagedVersions.load)
            var out: [ComponentVersion] = []
            var runningAllowance: TimeInterval = 10
            for c in comps {
                let version = Self.readVersion(c.command, timeout: 30)
                var running: String?
                if c.manifestComponent != nil, let command = c.runningCommand, runningAllowance > 0 {
                    let started = DispatchTime.now().uptimeNanoseconds
                    running = Self.readVersion(command, timeout: min(3, runningAllowance))
                    runningAllowance -= Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
                }
                out.append(ComponentVersion(
                    id: c.label, label: c.label,
                    version: version, failed: version == nil,
                    packaged: c.manifestComponent.flatMap { manifest?.components[$0]?.version },
                    running: running, comparesRelease: c.manifestComponent != nil))
            }
            let final = out
            await MainActor.run { [weak self] in
                self?.components = final
                self?.packagedAppVersion = manifest?.components["server-monitor"]?.version
                self?.releaseManifestUnavailable = cfg.releaseManifestPath != nil && manifest == nil
                self?.loading = false
                self?.loadedOnce = true
            }
        }
    }

    private nonisolated static func readVersion(_ command: [String], timeout: TimeInterval) -> String? {
        guard !command.isEmpty else { return nil }
        let result = ProcessRunner.run(command, timeout: timeout, includeStandardError: false, maxOutputBytes: 8192)
        guard result.succeeded else { return nil }
        let line = result.output.split(separator: "\n", omittingEmptySubsequences: true).first
            .map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Load versions the first time only; safe to call whenever the panel appears.
    func refreshIfNeeded() {
        if !loadedOnce { refresh() }
    }

}
