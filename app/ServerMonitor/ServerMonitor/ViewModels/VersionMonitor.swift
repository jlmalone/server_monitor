import CryptoKit
import Darwin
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
    enum Output: String, Codable { case text, releaseIdentity }
    var label: String
    var command: [String]   // argv; first line of stdout = version string
    var enabled: Bool?
    var manifestComponent: String?
    var runningCommand: [String]?
    var commandOutput: Output?
    var runningCommandOutput: Output?
    var id: String { label }
}

struct VersionsConfig: Codable {
    var components: [VersionComponent]
    var releaseManifestPath: String?
    var rollbackArchives: [String: String]?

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
        let artifactBytes: Int64?
        let statusSchemasPublished: [Int]?
        let darkmeshStatusSchemasAccepted: [Int]?
        let previousPackage: PreviousPackage?
    }

    struct PreviousPackage: Decodable {
        let version: String
        let artifactSha256: String
        let artifactBytes: Int64?
        let statusSchemasPublished: [Int]?

        var isValid: Bool {
            !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                artifactSha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil &&
                (artifactBytes.map { $0 > 0 } ?? true)
        }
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
                  $0.artifactSha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil &&
                  ($0.artifactBytes.map { $0 > 0 } ?? true)
              }) else { return nil }
        return manifest
    }
}

struct RollbackArchiveCheck: Identifiable {
    enum Result: String {
        case unconfigured = "Archive not configured"
        case unknown = "Archive could not be verified"
        case matches = "Archive digest matches"
        case differs = "Archive digest differs"
        case sizeDiffers = "Archive size differs"
    }

    let id: String
    let version: String
    let result: Result

    fileprivate static func inspect(
        _ component: String, pin: PackagedVersions.PreviousPackage, path: String?, deadline: TimeInterval
    ) -> Self {
        let result: Result
        if let path {
            if let observed = digest(path, deadline: deadline) {
                let sizeMatches = pin.artifactBytes.map { $0 == observed.bytes } ?? true
                if !sizeMatches {
                    result = .sizeDiffers
                } else {
                    result = observed.sha256 == pin.artifactSha256 ? .matches : .differs
                }
            } else {
                result = .unknown
            }
        } else {
            result = .unconfigured
        }
        return Self(id: component, version: pin.version, result: result)
    }

    private static func digest(_ path: String, deadline: TimeInterval) -> (bytes: Int64, sha256: String)? {
        guard (path as NSString).isAbsolutePath, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 512 * 1024 * 1024
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size > 0, info.st_size <= off_t(limit) else { return nil }
        var hash = SHA256()
        var bytes = 0
        do {
            while ProcessInfo.processInfo.systemUptime < deadline {
                let chunk = try file.read(upToCount: min(64 * 1024, limit - bytes + 1)) ?? Data()
                if chunk.isEmpty {
                    var final = stat()
                    guard off_t(bytes) == info.st_size, fstat(fd, &final) == 0,
                          final.st_size == info.st_size,
                          final.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                          final.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec,
                          ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                    let sha256 = hash.finalize().map { String(format: "%02x", $0) }.joined()
                    return (Int64(bytes), sha256)
                }
                bytes += chunk.count
                guard bytes <= limit else { return nil }
                hash.update(data: chunk)
            }
        } catch { return nil }
        return nil
    }
}

private struct ObservedRelease: Decodable {
    let schema: Int
    let version: String
    let sourceCommit: String?
    let artifactSha256: String?
    var artifactBytes: Int64? = nil
    var statusSchemasPublished: [Int]? = nil
    var darkmeshStatusSchemasAccepted: [Int]? = nil

    var isValid: Bool {
        schema == 1 && !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (sourceCommit.map { $0.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil } ?? true)
            && (artifactSha256.map { $0.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil } ?? true)
            && (artifactBytes.map { $0 > 0 } ?? true)
    }
}

struct StatusSchemaCheck: Identifiable {
    let id: String
    let result: String
    let incompatible: Bool

    init(_ id: String, published: [Int]?, accepted: [Int]?) {
        self.id = id
        guard let published, let accepted, !published.isEmpty, !accepted.isEmpty,
              published.allSatisfy({ $0 > 0 }), accepted.allSatisfy({ $0 > 0 }) else {
            result = "Unknown"
            incompatible = false
            return
        }
        let unsupported = Set(published).subtracting(accepted).sorted()
        incompatible = !unsupported.isEmpty
        result = unsupported.isEmpty ? "Schemas accepted"
            : "Unsupported schemas: " + unsupported.map { String($0) }.joined(separator: ", ")
    }
}

struct ReleaseIdentityComparison {
    enum Result: String { case matches, differs, unknown }
    let source: Result
    let artifact: Result
    let artifactSizeDiffers: Bool

    fileprivate init(observed: ObservedRelease?, packaged: PackagedVersions.Component?) {
        func compare(_ observed: String?, _ expected: String?) -> Result {
            guard let observed, let expected else { return .unknown }
            return observed == expected ? .matches : .differs
        }
        source = compare(observed?.sourceCommit, packaged?.sourceCommit)
        if let observedBytes = observed?.artifactBytes, let expectedBytes = packaged?.artifactBytes {
            artifactSizeDiffers = observedBytes != expectedBytes
        } else {
            artifactSizeDiffers = false
        }
        artifact = artifactSizeDiffers ? .differs : compare(observed?.artifactSha256, packaged?.artifactSha256)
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
    var installedIdentity: ReleaseIdentityComparison? = nil
    var runningIdentity: ReleaseIdentityComparison? = nil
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
    @Published private(set) var statusSchemaChecks: [StatusSchemaCheck] = []
    @Published private(set) var rollbackArchiveChecks: [RollbackArchiveCheck] = []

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
            var runningReleases: [String: ObservedRelease] = [:]
            var runningAllowance: TimeInterval = 10
            for c in comps {
                let installed = Self.readVersion(c.command, format: c.commandOutput, timeout: 30)
                let packaged = c.manifestComponent.flatMap { manifest?.components[$0] }
                var running: ObservedRelease?
                if c.manifestComponent != nil, let command = c.runningCommand, runningAllowance > 0 {
                    let started = DispatchTime.now().uptimeNanoseconds
                    running = Self.readVersion(command, format: c.runningCommandOutput, timeout: min(3, runningAllowance))
                    runningAllowance -= Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
                }
                if let key = c.manifestComponent, let running {
                    runningReleases[key] = running
                }
                out.append(ComponentVersion(
                    id: c.label, label: c.label,
                    version: installed?.version, failed: installed == nil,
                    packaged: packaged?.version,
                    running: running?.version, comparesRelease: c.manifestComponent != nil,
                    installedIdentity: ReleaseIdentityComparison(observed: installed, packaged: packaged),
                    runningIdentity: ReleaseIdentityComparison(observed: running, packaged: packaged)))
            }
            let packagedPublisher = manifest?.components["darkmesh"]?.statusSchemasPublished
            let packagedConsumer = manifest?.components["server-monitor"]?.darkmeshStatusSchemasAccepted
            let publisher = comps.filter { $0.manifestComponent == "darkmesh" }.count == 1
                ? runningReleases["darkmesh"] : nil
            let consumer = comps.filter { $0.manifestComponent == "server-monitor" }.count == 1
                ? runningReleases["server-monitor"] : nil
            var checks = manifest == nil ? [] : [
                StatusSchemaCheck("Packaged pair", published: packagedPublisher, accepted: packagedConsumer),
                StatusSchemaCheck("Packaged Darkmesh → this app", published: packagedPublisher,
                                  accepted: DarkmeshStatusMonitor.acceptedSchemas),
                StatusSchemaCheck("Packaged Darkmesh → running Server Monitor", published: packagedPublisher,
                                  accepted: consumer?.darkmeshStatusSchemasAccepted),
                StatusSchemaCheck("Running Darkmesh → packaged Server Monitor",
                                  published: publisher?.statusSchemasPublished,
                                  accepted: packagedConsumer),
            ]
            if let previous = manifest?.components["darkmesh"]?.previousPackage, previous.isValid {
                checks.append(StatusSchemaCheck(
                    "Previous Darkmesh \(previous.version) → this app",
                    published: previous.statusSchemasPublished, accepted: DarkmeshStatusMonitor.acceptedSchemas
                ))
            }
            let final = out
            let archiveDeadline = ProcessInfo.processInfo.systemUptime + 10
            let archiveChecks: [RollbackArchiveCheck] = (manifest?.components ?? [:])
                .sorted { $0.key < $1.key }.compactMap { key, component in
                    guard let pin = component.previousPackage, pin.isValid else {
                        return nil
                    }
                    return RollbackArchiveCheck.inspect(
                        key, pin: pin, path: cfg.rollbackArchives?[key], deadline: archiveDeadline
                    )
                }
            let finalChecks = checks
            await MainActor.run { [weak self] in
                self?.components = final
                self?.packagedAppVersion = manifest?.components["server-monitor"]?.version
                self?.statusSchemaChecks = finalChecks
                self?.rollbackArchiveChecks = archiveChecks
                self?.releaseManifestUnavailable = cfg.releaseManifestPath != nil && manifest == nil
                self?.loading = false
                self?.loadedOnce = true
            }
        }
    }

    private nonisolated static func readVersion(
        _ command: [String], format: VersionComponent.Output?, timeout: TimeInterval
    ) -> ObservedRelease? {
        guard !command.isEmpty else { return nil }
        let result = ProcessRunner.run(command, timeout: timeout, includeStandardError: false, maxOutputBytes: 8192)
        guard result.succeeded else { return nil }
        if format == .releaseIdentity {
            guard let observation = try? JSONDecoder().decode(ObservedRelease.self, from: result.data),
                  observation.isValid else { return nil }
            return observation
        }
        let line = result.output.split(separator: "\n", omittingEmptySubsequences: true).first
            .map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line, !line.isEmpty else { return nil }
        return ObservedRelease(schema: 1, version: line, sourceCommit: nil, artifactSha256: nil)
    }

    /// Load versions the first time only; safe to call whenever the panel appears.
    func refreshIfNeeded() {
        if !loadedOnce { refresh() }
    }

}
