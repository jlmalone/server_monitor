import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import SwiftUI

struct StorageConfiguration: Decodable, Sendable {
    struct Host: Decodable, Sendable {
        let address: String
        let ssh: String
        let machineID: UUID?
        var observationID: String {
            machineID.map { "machine:\($0.uuidString.lowercased())" } ?? "host:\(address)"
        }
    }
    struct Catalog: Decodable, Identifiable, Sendable {
        struct RootLabel: Decodable, Sendable { let machine: String; let drive: String }
        struct DeviceBinding: Decodable, Equatable, Sendable {
            let origin: UUID
            let root: UUID
            let physicalDevice: UUID
            let localRootPath: String?
            let localVolumeUUID: UUID?
            let remoteRootPath: String?
            let remoteRootIdentity: String?
        }
        var id: String { name }
        let name: String
        let kind: String
        let path: String
        let ssh: String?
        let sqlite: String?
        var roots: [String: RootLabel]? = nil
        var physicalDevices: [DeviceBinding]? = nil
        var maintenanceJobID: String? = nil
        var maintenanceStatusPath: String? = nil
    }
    let hosts: [Host]?
    let catalogs: [Catalog]?

    static func load() -> Self {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/server-monitor/storage.json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber, size.intValue < 262_144,
              let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self(hosts: [], catalogs: [])
        }
        return config
    }
}

fileprivate struct CatalogMaintenanceReport: Decodable {
    struct Issue: Sendable {
        let title: String
        let detail: String
        let reportedAt: Date
        var runID: UUID? = nil
    }

    struct Job: Decodable {
        let id: String
        let lastRunAt: String?
        let lastExitStatus: Int32?
        let timedOut: Bool?
        let lastLaunchSkipped: Bool?
        let running: Bool?
        let runID: UUID?
        let terminationUncertain: Bool?
        let terminationReason: String?
    }

    struct RemovedJob: Decodable {
        let runID: UUID
        let terminationReason: String?
    }

    struct Assessment: Sendable {
        let sourceID: String
        let incidentKey: String
        let freshAt: Date
        let issue: Issue?
        let succeededAt: Date?
        let deferredAt: Date?
    }

    let schema: Int
    let timestamp: String?
    let configLoaded: Bool?
    let scheduledJobs: [Job]
    let removedJobHolds: [String: UUID]?
    let removedJobOwnership: [String: RemovedJob]?

    static func assessments(for sources: [StorageConfiguration.Catalog]) -> [Assessment] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultURL = home.appendingPathComponent("Library/Application Support/ServerMonitor/infrastructure-agent-status.json")
        let now = Date()
        var reports: [URL: CatalogMaintenanceReport] = [:]
        var attempted = Set<URL>()
        return sources.filter { $0.kind == "offlineCatalog" && $0.maintenanceJobID != nil }.prefix(32).compactMap { source -> Assessment? in
            guard let jobID = source.maintenanceJobID else { return nil }
            let url: URL
            if let path = source.maintenanceStatusPath {
                guard (path as NSString).isAbsolutePath else { return nil }
                url = URL(fileURLWithPath: path).standardizedFileURL
            } else {
                url = defaultURL
            }
            if !attempted.contains(url), attempted.count < 8 {
                attempted.insert(url)
                reports[url] = read(url, now: now)
            }
            guard let report = reports[url] else { return nil }
            let key = "catalog:\(url.path.utf8.count):\(url.path)\(jobID)"
            return report.assess(sourceID: source.id, key: key, jobID: jobID, now: now)
        }
    }

    private static func read(_ url: URL, now: Date) -> Self? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let limit = 128 * 1024
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size > 0, info.st_size <= off_t(limit),
              (0...90).contains(now.timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec)),
              let data = try? handle.read(upToCount: limit + 1), data.count == Int(info.st_size),
              let report = try? JSONDecoder().decode(Self.self, from: data), report.schema == 2,
              report.configLoaded == true else { return nil }
        return report
    }

    private func assess(sourceID: String, key: String, jobID: String, now: Date) -> Assessment? {
        let parser = ISO8601DateFormatter()
        guard let reportTime = timestamp.flatMap({ parser.date(from: $0) }),
              (0...90).contains(now.timeIntervalSince(reportTime)) else { return nil }
        func assessment(issue: Issue? = nil, succeededAt: Date? = nil, deferredAt: Date? = nil) -> Assessment {
            Assessment(sourceID: sourceID, incidentKey: key, freshAt: reportTime,
                       issue: issue, succeededAt: succeededAt, deferredAt: deferredAt)
        }
        let jobs = scheduledJobs.filter { $0.id == jobID }
        guard jobs.count <= 1 else { return nil }
        guard let job = jobs.first else {
            let ownership = removedJobOwnership?[jobID]
            guard let runID = ownership?.runID ?? removedJobHolds?[jobID] else { return nil }
            return assessment(issue: Issue(title: "Removed catalog maintenance job still holds admission",
                         detail: ownership?.terminationReason ?? "The supervisor has no recorded completion for this run.",
                         reportedAt: reportTime, runID: runID))
        }
        if job.terminationUncertain == true {
            return assessment(issue: Issue(title: "Catalog maintenance reported an unresolved run",
                         detail: job.terminationReason ?? "The supervisor has no recorded completion for this run.",
                         reportedAt: reportTime, runID: job.runID))
        }
        guard job.running == false,
              let date = job.lastRunAt.flatMap({ parser.date(from: $0) }),
              date <= reportTime else { return nil }
        if job.lastLaunchSkipped == true, job.timedOut == true,
           job.terminationUncertain == false, job.runID == nil {
            return assessment(deferredAt: date)
        }
        guard let status = job.lastExitStatus else { return nil }
        if status == 77 {
            return assessment(issue: Issue(title: "Catalog maintenance reported a permission failure",
                        detail: "Check the scheduled worker’s access to the volume, catalog state and index.",
                        reportedAt: date))
        }
        if status == 0 && job.terminationUncertain == false && job.runID == nil {
            return assessment(succeededAt: date)
        }
        if status == 75 && job.terminationUncertain == false && job.runID == nil {
            return assessment(deferredAt: date)
        }
        return nil
    }
}

struct StorageDrive: Identifiable, Codable {
    var id: String { device + mount }
    let device: String
    let mount: String
    let total: Int64
    let free: Int64
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }
}

struct StorageMachine: Identifiable, Codable {
    let id: String
    var name: String
    var state: String
    var drives: [StorageDrive] = []
    var observed: Date?
    var machineID: UUID?
}

struct CatalogRootObservation: Codable, Identifiable, Sendable {
    var id: String { "\(origin.uuidString)/\(root.uuidString)" }
    let origin: UUID
    let root: UUID
    let revision: Int64
    let observedAt: String
    let exchangedAt: String
    let withdrawn: Int
    let lastScanMillis: Int64?
    let snapshotKind: String?
}

struct CatalogIndexObservation: Codable, Identifiable, Sendable {
    var id: String { sourcePath }
    let name: String
    let sourcePath: String
    var readAt: Date?
    var roots: [CatalogRootObservation] = []
    var more = false
    var state = "Never observed"
}

private struct StorageObservationCache: Codable {
    private let schema: Int
    let machines: [StorageMachine]
    let nextPeerAddress: String?
    var catalogs: [CatalogIndexObservation]?
    private static let limit = 256 * 1024
    private static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ServerMonitor/StorageCache", isDirectory: true)
    private static let file = directory.appendingPathComponent("observations.json")

    static func restore() -> Self? {
        guard privateDirectory(), let data = readData(),
              let saved = try? JSONDecoder().decode(Self.self, from: data), saved.schema == 1 else { return nil }
        let now = Date()
        var seen = Set<String>()
        let rows = saved.machines.compactMap { row -> StorageMachine? in
            guard let observed = row.observed, observed <= now, !row.drives.isEmpty,
                  row.drives.allSatisfy({ $0.total > 0 && $0.free >= 0 && $0.free <= $0.total }),
                  seen.insert(row.id).inserted else { return nil }
            var cached = row
            cached.state = "Showing last reading"
            return cached
        }
        let catalogs = saved.catalogs?.filter { $0.readAt.map { $0 <= now } == true }.map { row in
            var cached = row
            cached.state = "Showing last reading"
            return cached
        }
        return Self(schema: 1, machines: rows, nextPeerAddress: saved.nextPeerAddress, catalogs: catalogs)
    }

    static func save(machines: [StorageMachine], nextPeerAddress: String?, catalogs: [CatalogIndexObservation]) {
        let rows = machines.filter { $0.observed != nil && !$0.drives.isEmpty }.map { row in
            var cached = row
            cached.state = "Showing last reading"
            return cached
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let knownCatalogs = catalogs.filter { $0.readAt != nil }
        let snapshot = Self(schema: 1, machines: rows, nextPeerAddress: nextPeerAddress, catalogs: knownCatalogs)
        guard let full = try? encoder.encode(snapshot) else { return }
        let data: Data
        if full.count > limit {
            guard let storageOnly = try? encoder.encode(Self(schema: 1, machines: rows, nextPeerAddress: nextPeerAddress)),
                  storageOnly.count <= limit else { return }
            data = storageOnly
        } else {
            data = full
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard privateDirectory() else { return }
            if readData() == data { return }
            try data.write(to: file, options: .atomic)
        } catch { return }
    }

    private static func privateDirectory() -> Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 &&
            (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) &&
            info.st_uid == getuid() && (info.st_mode & 0o077) == 0
    }

    private static func readData() -> Data? {
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size <= off_t(limit), let data = try? handle.read(upToCount: limit + 1),
              data.count <= limit else { return nil }
        return data
    }
}

/// Only explicit refreshes contact peers. The menu reads local filesystem metadata only.
@MainActor
final class StorageMonitor: ObservableObject {
    @Published var localFree: Int64?
    @Published var machines: [StorageMachine] = []
    @Published private(set) var catalogs: [CatalogIndexObservation] = []
    @Published var busy = false
    @Published var message = ""
    private var timer: AnyCancellable?
    private var refreshTask: Task<Void, Never>?
    private var nextPeerAddress: String?

    init() {
        if let cached = StorageObservationCache.restore() {
            machines = Self.currentCachedMachines(cached.machines, hosts: Self.configuredHosts())
            nextPeerAddress = cached.nextPeerAddress
            catalogs = Self.catalogRows(Self.localCatalogSources(), cached: cached.catalogs ?? [])
        }
        refreshLocal()
        timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.refreshLocal() }
    }
    func refreshLocal() {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        localFree = (attrs?[.systemFreeSize] as? NSNumber)?.int64Value
    }
    func stop() {
        guard busy else { return }
        refreshTask?.cancel()
        message = "Refresh stopped. Readings retain their observation time."
    }
    func refresh(includePeers: Bool = true, peerID: String? = nil, includeCatalogs: Bool = false) {
        guard !busy else { return }
        refreshLocal()
        busy = true
        message = "Reading mounted drives…"
        let configured = Self.configuredHosts()
        let cached = Self.currentCachedMachines(machines, hosts: configured)
        var rowsAtStart = cached
        let cachedIDs = Set(cached.map(\.id))
        rowsAtStart += configured.compactMap { host in
            cachedIDs.contains(host.observationID) ? nil :
                StorageMachine(id: host.observationID, name: host.ssh, state: "Never observed")
        }
        machines = rowsAtStart
        let hosts: [StorageConfiguration.Host]
        if !includePeers {
            hosts = []
        } else if let peerID {
            hosts = configured.filter { $0.observationID == peerID }
        } else if let nextPeerAddress, let start = configured.firstIndex(where: { $0.address == nextPeerAddress }) {
            hosts = Array(configured[start...]) + Array(configured[..<start])
        } else {
            hosts = configured
        }
        let initialRows = rowsAtStart
        let catalogSources = includeCatalogs && peerID == nil ? Self.localCatalogSources() : []
        let cachedCatalogs = Self.catalogRows(catalogSources, cached: catalogs)
        refreshTask = Task.detached { [weak self] in
            let readLease = InteractiveReadLease.acquire()
            defer { readLease?.release() }
            let deadline = ProcessInfo.processInfo.systemUptime + 20
            var rows = initialRows
            if peerID == nil {
                let local = ProcessRunner.run(["/bin/df", "-Pk"], timeout: 5, shouldCancel: { Task.isCancelled })
                let localName = Host.current().localizedName ?? "This Mac"
                Self.update(&rows, id: "local", name: localName, result: local)
                if !Task.isCancelled { await self?.publish(rows) }
            }

            if includeCatalogs && peerID == nil && !Task.isCancelled {
                let roots = Self.readCatalogs(catalogSources, cached: cachedCatalogs,
                                              deadline: min(deadline, ProcessInfo.processInfo.systemUptime + 5))
                if !Task.isCancelled { await self?.publishCatalogs(roots) }
            }

            var nextAddress: String?
            var budgetReached = false
            for (index, host) in hosts.enumerated() {
                if Task.isCancelled { nextAddress = host.address; break }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard index < 32, remaining > 4 else {
                    budgetReached = true
                    nextAddress = host.address
                    break
                }
                let run = ProcessRunner.run(
                    Self.ssh(host.ssh, command: Self.driveCommand(machineID: host.machineID)),
                    timeout: min(10, remaining - 4),
                    includeStandardError: false,
                    shouldCancel: { Task.isCancelled }
                )
                if Task.isCancelled { nextAddress = host.address; break }
                Self.update(&rows, id: host.observationID, name: host.ssh, result: run, machineID: host.machineID)
                await self?.publish(rows)
            }
            await self?.finishRefresh(
                cancelled: Task.isCancelled, budgetReached: budgetReached,
                peerUnavailable: peerID != nil && hosts.isEmpty,
                advancesPeerCursor: includePeers && peerID == nil, nextAddress: nextAddress
            )
        }
    }

    private static func localCatalogSources() -> [StorageConfiguration.Catalog] {
        var paths = Set<String>()
        return Array((StorageConfiguration.load().catalogs ?? []).filter {
            $0.kind == "offlineCatalog" && $0.ssh == nil && ($0.path as NSString).isAbsolutePath &&
                paths.insert($0.path).inserted
        }.prefix(8))
    }

    private static func catalogRows(_ sources: [StorageConfiguration.Catalog],
                                    cached: [CatalogIndexObservation]) -> [CatalogIndexObservation] {
        sources.map { source in
            guard let known = cached.first(where: { $0.sourcePath == source.path }) else {
                return CatalogIndexObservation(name: source.name, sourcePath: source.path)
            }
            return CatalogIndexObservation(name: source.name, sourcePath: source.path, readAt: known.readAt,
                                           roots: known.roots, more: known.more, state: known.state)
        }
    }

    nonisolated private static func readCatalogs(_ sources: [StorageConfiguration.Catalog],
                                                cached: [CatalogIndexObservation],
                                                deadline: TimeInterval) -> [CatalogIndexObservation] {
        zip(sources, cached).map { source, cachedRow in
            var row = cachedRow
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0.25, !Task.isCancelled else {
                row.state = "Refresh deferred"
                return row
            }
            let query = """
            SELECT origin, root, revision, observed_at AS observedAt, exchanged_at AS exchangedAt, withdrawn
            FROM offline_roots ORDER BY origin, root LIMIT 33;
            """
            let receiptMatches = """
            s.origin=r.origin AND s.root=r.root AND s.revision=r.revision AND s.recorded_at=r.observed_at
                AND s.digest=r.digest AND r.withdrawn=0
            """
            func withFreshness(includeSnapshotKind: Bool) -> String {
                let snapshot = includeSnapshotKind ? """
                   ,(SELECT k.snapshot_kind FROM offline_scan_receipts AS s
                     LEFT JOIN offline_scan_snapshot_kinds AS k
                     ON k.origin=s.origin AND k.root=s.root AND k.peer=s.peer
                        AND k.digest=s.digest AND k.validated_at_ms=s.validated_at_ms
                     WHERE \(receiptMatches) ORDER BY s.validated_at_ms DESC, s.peer LIMIT 1) AS snapshotKind
                """ : ""
                return """
            SELECT r.origin, r.root, r.revision, r.observed_at AS observedAt, r.exchanged_at AS exchangedAt, r.withdrawn,
                   (SELECT MAX(s.validated_at_ms) FROM offline_scan_receipts AS s
                    WHERE \(receiptMatches)) AS lastScanMillis
                   \(snapshot)
            FROM offline_roots AS r ORDER BY r.origin, r.root LIMIT 33;
            """
            }
            let readDeadline = ProcessInfo.processInfo.systemUptime + min(2, remaining)
            let command = [source.sqlite ?? "/usr/bin/sqlite3", "-readonly", "-json", "-cmd", ".timeout 500", source.path]
            var result = ProcessRunner.run(command + [withFreshness(includeSnapshotKind: true)], timeout: min(2, remaining),
                                           maxOutputBytes: 32 * 1024, shouldCancel: { Task.isCancelled })
            if !result.succeeded, result.output.contains("no such table: offline_scan_snapshot_kinds"),
               readDeadline - ProcessInfo.processInfo.systemUptime > 0.1, !Task.isCancelled {
                result = ProcessRunner.run(command + [withFreshness(includeSnapshotKind: false)],
                                           timeout: readDeadline - ProcessInfo.processInfo.systemUptime,
                                           maxOutputBytes: 32 * 1024, shouldCancel: { Task.isCancelled })
            }
            let remainingAfterRead = readDeadline - ProcessInfo.processInfo.systemUptime
            if !result.succeeded, remainingAfterRead > 0.1, !Task.isCancelled {
                result = ProcessRunner.run(command + [query], timeout: remainingAfterRead,
                                           maxOutputBytes: 32 * 1024, shouldCancel: { Task.isCancelled })
            }
            let roots = result.data.isEmpty ? [] : try? JSONDecoder().decode([CatalogRootObservation].self, from: result.data)
            guard result.succeeded, result.outputComplete, let roots, roots.count <= 33,
                  roots.allSatisfy({ $0.revision > 0 && (0...1).contains($0.withdrawn) }),
                  Set(roots.map(\.id)).count == roots.count else {
                row.state = row.readAt == nil ? "Index unavailable" : "Index unavailable · showing last reading"
                return row
            }
            row.readAt = Date()
            row.roots = Array(roots.prefix(32))
            row.more = roots.count > 32
            row.state = "Index read"
            return row
        }
    }

    private func publishCatalogs(_ rows: [CatalogIndexObservation]) {
        guard refreshTask?.isCancelled == false else { return }
        catalogs = rows
    }

    private static func configuredHosts() -> [StorageConfiguration.Host] {
        var addresses = Set<String>()
        var identities = Set<String>()
        return (StorageConfiguration.load().hosts ?? []).filter {
            !$0.address.isEmpty && !$0.ssh.isEmpty && addresses.insert($0.address).inserted &&
                identities.insert($0.observationID).inserted
        }
    }

    private static func currentCachedMachines(_ rows: [StorageMachine], hosts: [StorageConfiguration.Host]) -> [StorageMachine] {
        let byID = Dictionary(uniqueKeysWithValues: hosts.map { ($0.observationID, $0) })
        return rows.compactMap { row in
            if row.id == "local" { return row }
            guard let host = byID[row.id] else { return nil }
            guard let machineID = host.machineID else { return row.name == host.ssh ? row : nil }
            guard row.machineID == machineID else { return nil }
            if row.name == host.ssh { return row }
            var renamed = row
            renamed.name = host.ssh
            renamed.state = "Showing last reading"
            return renamed
        }
    }

    nonisolated private static func driveCommand(machineID: UUID?) -> String {
        guard let machineID else { return "nice -n 19 df -Pk" }
        let expected = machineID.uuidString.lowercased()
        let script = """
        identity=${DARKMESH_MACHINE_ID_FILE:-"$HOME/.config/darkmesh/machine-id"}
        matches_id() {
            [ -f "$identity" ] && [ ! -L "$identity" ] &&
                [ "$(head -c 37 < "$identity")" = '\(expected)' ]
        }
        matches_id || exit 78
        df -Pk || exit 1
        matches_id || exit 78
        """
        return "nice -n 19 sh -c " + quote(script)
    }
    private func publish(_ rows: [StorageMachine]) {
        guard refreshTask?.isCancelled == false else { return }
        machines = rows
    }
    private func finishRefresh(
        cancelled: Bool, budgetReached: Bool, peerUnavailable: Bool, advancesPeerCursor: Bool, nextAddress: String?
    ) {
        if advancesPeerCursor { nextPeerAddress = nextAddress }
        StorageObservationCache.save(machines: machines, nextPeerAddress: nextPeerAddress, catalogs: catalogs)
        if !cancelled {
            if peerUnavailable {
                message = "This machine is no longer configured for storage refresh."
            } else if budgetReached {
                message = "Refresh budget reached. Other readings retain their observation time."
            } else {
                message = "Mounted filesystems only. Shared APFS capacity is not additive."
            }
        }
        refreshTask = nil
        busy = false
    }
    nonisolated private static func update(
        _ rows: inout [StorageMachine], id: String, name: String, result: ProcessRunResult, machineID: UUID? = nil
    ) {
        var row = rows.first { $0.id == id } ?? StorageMachine(id: id, name: name, state: "Unavailable")
        let drives = result.succeeded && result.outputComplete ? Self.drives(result.output) : []
        if drives.isEmpty {
            if machineID != nil && result.status == 78 {
                row.state = row.observed == nil ? "Machine identity unverified" : "Machine identity unverified · showing last reading"
            } else {
                row.state = row.observed == nil ? "Unavailable" : "Showing last reading"
            }
        } else {
            row.state = "Storage read"
            row.drives = drives
            row.observed = Date()
            row.machineID = machineID
        }
        if let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index] = row
        } else {
            rows.append(row)
        }
    }
    nonisolated static func ssh(_ target: String, command: String) -> [String] {
        ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=1", "--", target, command]
    }
    nonisolated static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    nonisolated static func drives(_ output: String) -> [StorageDrive] {
        output.split(separator: "\n").dropFirst().compactMap { line in
            let fields = line.split(maxSplits: 5, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 6, let total = Int64(fields[1]), let free = Int64(fields[3]), total > 0,
                  total <= Int64.max / 1024, free >= 0, free <= Int64.max / 1024,
                  fields[0] != "devfs", !fields[0].hasPrefix("map ") else { return nil }
            return StorageDrive(device: String(fields[0]), mount: String(fields[5]), total: total * 1024, free: free * 1024)
        }
    }
}

struct CatalogHit: Codable, Identifiable {
    let id: Int64
    let path: String
    let machine: String
    let drive: String
    let size: Int64
    let cid: String
    let date: String
    var verifiedAt: String? = nil
    var exchangedAt: String? = nil
    var knownLocations: Int? = nil
    var knownPhysicalDevices: Int? = nil
    var locationsWithoutDeviceIdentity: Int? = nil
    var catalogScope: String? = nil
    var localAvailability: String? = nil
    var localAvailabilityEvidence: CatalogLocalAvailability? = nil
    var availabilityCheckedAt: Date? = nil
    var localVerificationAvailable: Bool? = nil
    var remoteVerificationAvailable: Bool? = nil
    var physicalDevice: UUID? = nil
}

struct CatalogPage: Encodable {
    var hits: [CatalogHit]
    var cursor: Int64
    var more: Bool
    var note: String
    var revisionToken: String? = nil
}

enum OfflineCatalogCLI {
    static func run(_ arguments: [String]) -> Int32 {
        let usage = "Usage: ServerMonitor search-offline <name-or-path> [cursor [revision-token]]"
        if arguments == ["--help"] {
            print(usage)
            return 0
        }
        guard (1...3).contains(arguments.count),
              let query = arguments.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty, query.utf8.count <= 512, !query.contains("\0"),
              let cursor = arguments.count >= 2 ? Int64(arguments[1]) : 0,
              cursor >= 0 else {
            return failure(usage, code: 2)
        }
        let sources = StorageConfiguration.load().catalogs?.filter { $0.kind == "offlineCatalog" } ?? []
        guard sources.count == 1, let source = sources.first else {
            return failure("Configure one offline catalog in storage.json.", code: 1)
        }
        do {
            let page = try CatalogReader.read(source, query: query, mode: "Name / path", cursor: cursor,
                                              expectedRevision: arguments.count == 3 ? arguments[2] : nil)
            let data = try JSONEncoder().encode(page)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([10]))
            return 0
        } catch {
            return failure(error.localizedDescription, code: 1)
        }
    }

    private static func failure(_ message: String, code: Int32) -> Int32 {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return code
    }
}

enum CatalogCopyFilter: String, CaseIterable, Hashable, Identifiable {
    case all = "Any number of copies"
    case oneLocation = "One known location"
    case oneDevice = "All known locations on one mapped drive"

    var id: Self { self }
}

enum CatalogLocalAvailability: String, Codable {
    case readable
    case unavailable
    case unverified
}

enum CatalogAvailabilityFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "Any local availability"
    case readable = "Local path readable"
    case unavailable = "Local path unavailable"
    case unverified = "Local availability unknown"

    var id: Self { self }

    func matches(_ evidence: CatalogLocalAvailability?) -> Bool {
        switch self {
        case .all: return true
        case .readable: return evidence == .readable
        case .unavailable: return evidence == .unavailable
        case .unverified: return evidence == nil || evidence == .unverified
        }
    }
}

struct CatalogByteVerification: Sendable {
    let message: String
    var matched = false
}

/// Read-only adapters: existing FTS index, Sietch location registry, or streamed local TSV.
enum CatalogReader {
    private struct OfflinePage: Decodable {
        let revision: String
        let hits: String
    }

    private static let queryLock = NSLock()
    static func read(_ source: StorageConfiguration.Catalog, query: String, mode: String, cursor: Int64,
                     expectedRevision: String? = nil, copies: CatalogCopyFilter = .all,
                     availability: CatalogAvailabilityFilter = .all) throws -> CatalogPage {
        guard queryLock.try() else { throw failure("A previous query is finishing. Try again shortly.") }
        defer { queryLock.unlock() }
        if source.kind == "flatFile" { return try flat(source, query: query, cursor: cursor) }
        func sql(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }
        let statement: String
        var indexedStatement: String?
        var deviceBindings = ""
        var bindingsByScope: [String: StorageConfiguration.Catalog.DeviceBinding] = [:]
        if source.kind == "offlineCatalog" {
            guard source.ssh == nil else { throw failure("Offline catalogs must be local") }
            let predicate = mode == "Hash"
                ? "l.sha256 = \(sql(query.lowercased()))"
                : """
                    EXISTS (
                        SELECT 1 FROM offline_locations m
                        JOIN offline_roots mr ON mr.origin=m.origin AND mr.root=m.root AND mr.withdrawn=0
                        WHERE m.sha256=l.sha256 AND instr(lower(m.path),lower(\(sql(query)))) > 0
                    )
                    """
            let labels = source.roots ?? [:]
            func label(_ property: (StorageConfiguration.Catalog.RootLabel) -> String, fallback: String) -> String {
                guard !labels.isEmpty else { return fallback }
                let clauses = labels.sorted { $0.key < $1.key }.map { "WHEN \(sql($0.key)) THEN \(sql(property($0.value)))" }
                return "CASE l.root " + clauses.joined(separator: " ") + " ELSE " + fallback + " END"
            }
            let machine = label({ $0.machine }, fallback: "l.origin")
            let drive = label({ $0.drive }, fallback: "l.root")
            let bindings = source.physicalDevices ?? []
            guard bindings.count <= 256 else { throw failure("Too many physical device mappings.") }
            var devices: [String: UUID] = [:]
            for binding in bindings {
                let key = "\(binding.origin.uuidString.lowercased())/\(binding.root.uuidString.lowercased())"
                if let existing = bindingsByScope[key], existing != binding {
                    throw failure("An offline catalog root has conflicting physical device mappings.")
                }
                bindingsByScope[key] = binding
                devices[key] = binding.physicalDevice
            }
            deviceBindings = devices.sorted { $0.key < $1.key }.map { key, device in
                let scope = key.split(separator: "/").map(String.init)
                return "(\(sql(scope[0])),\(sql(scope[1])),\(sql(device.uuidString.lowercased())))"
            }.joined(separator: ",")
            let deviceRows = deviceBindings.isEmpty ? "SELECT NULL,NULL,NULL WHERE 0" : "VALUES " + deviceBindings
            let copyCondition: String
            switch copies {
            case .all:
                copyCondition = "1"
            case .oneLocation:
                copyCondition = """
                    NOT EXISTS (
                        SELECT 1 FROM offline_locations m
                        JOIN offline_roots mr ON mr.origin=m.origin AND mr.root=m.root AND mr.withdrawn=0
                        WHERE m.sha256=l.sha256 AND m.rowid<>l.rowid
                    )
                    """
            case .oneDevice:
                copyCondition = """
                    EXISTS (
                        SELECT 1 FROM device_roots own
                        WHERE own.origin=lower(l.origin) AND own.root=lower(l.root)
                          AND NOT EXISTS (
                            SELECT 1 FROM offline_locations m
                            JOIN offline_roots mr ON mr.origin=m.origin AND mr.root=m.root AND mr.withdrawn=0
                            LEFT JOIN device_roots d ON d.origin=lower(m.origin) AND d.root=lower(m.root)
                            WHERE m.sha256=l.sha256 AND (d.device IS NULL OR d.device<>own.device)
                          )
                    )
                    """
            }
            func offlineStatement(_ filter: String) -> String {
                """
                WITH device_roots(origin,root,device) AS (\(deviceRows)),
                page AS (
                SELECT l.rowid AS id, substr(l.path,1,4096) AS path, \(machine) AS machine, \(drive) AS drive,
                       l.size, l.sha256 AS cid, r.observed_at AS date, l.verified_at AS verifiedAt, r.exchanged_at AS exchangedAt,
                       CASE WHEN length(l.path) <= 4096 THEN lower(l.origin) || '/' || lower(l.root) END AS catalogScope
                FROM offline_locations l JOIN offline_roots r ON r.origin=l.origin AND r.root=l.root
                WHERE l.rowid > \(cursor) AND r.withdrawn=0 AND (\(filter)) AND (\(copyCondition))
                ORDER BY l.rowid LIMIT 51
                ),
                content AS (SELECT DISTINCT cid FROM page),
                copy_totals AS (
                    SELECT content.cid, count(*) AS knownLocations, count(DISTINCT d.device) AS knownPhysicalDevices,
                           count(*) - count(d.device) AS locationsWithoutDeviceIdentity
                    FROM content CROSS JOIN offline_locations m ON m.sha256=content.cid
                    JOIN offline_roots r ON r.origin=m.origin AND r.root=m.root AND r.withdrawn=0
                    LEFT JOIN device_roots d ON d.origin=lower(m.origin) AND d.root=lower(m.root)
                    GROUP BY content.cid
                )
                SELECT json_array(
                    (SELECT schema_version FROM pragma_schema_version),
                    (SELECT json_group_array(json_array(origin,root,revision,digest,withdrawn))
                     FROM (SELECT origin,root,revision,digest,withdrawn FROM offline_roots ORDER BY origin,root))
                ) AS revision,
                (SELECT json_group_array(json_object('id',id,'path',path,'machine',machine,'drive',drive,
                    'size',size,'cid',cid,'date',date,'verifiedAt',verifiedAt,'exchangedAt',exchangedAt,
                    'knownLocations',knownLocations,'knownPhysicalDevices',knownPhysicalDevices,
                    'locationsWithoutDeviceIdentity',locationsWithoutDeviceIdentity,'catalogScope',catalogScope))
                 FROM (SELECT page.*, copy_totals.knownLocations, copy_totals.knownPhysicalDevices,
                              copy_totals.locationsWithoutDeviceIdentity
                       FROM page JOIN copy_totals USING (cid) ORDER BY id)) AS hits;
                """
            }
            statement = offlineStatement(predicate)
            if mode != "Hash", query.unicodeScalars.count >= 3,
               query.unicodeScalars.allSatisfy({ (32...126).contains($0.value) }) {
                let phrase = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                indexedStatement = offlineStatement("""
                    l.sha256 IN (
                        SELECT m.sha256 FROM offline_path_fts
                        JOIN offline_path_keys k ON k.id=offline_path_fts.rowid
                        JOIN offline_locations m ON m.origin=k.origin AND m.root=k.root AND m.path=k.path
                        JOIN offline_roots mr ON mr.origin=m.origin AND mr.root=m.root AND mr.withdrawn=0
                        WHERE offline_path_fts MATCH \(sql(phrase)) AND instr(lower(m.path),lower(\(sql(query)))) > 0
                    )
                    """)
            }
        } else if source.kind == "sqliteCatalog" {
            let term = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            let predicate: String
            switch mode {
            case "CID": predicate = "f.cid = \(sql(query))"
            case "Hash": predicate = "f.hash = \(sql(query))"
            default: predicate = "f.id IN (SELECT rowid FROM files_fts WHERE files_fts MATCH \(sql(term)))"
            }
            statement = "SELECT f.id, substr(f.path,1,4096) AS path, cs.machine, cs.drive_label AS drive, f.size, f.cid, cs.catalog_date AS date FROM files f JOIN catalog_sources cs ON cs.id=f.source_id WHERE f.id > \(cursor) AND \(predicate) ORDER BY f.id LIMIT 51;"
        } else if source.kind == "sqliteRegistry" {
            let predicate = mode == "CID" ? "cid = \(sql(query))" : "instr(lower(file_path),lower(\(sql(query)))) > 0"
            statement = "SELECT rowid AS id, substr(file_path,1,4096) AS path, machine_name AS machine, '' AS drive, coalesce(file_size,0) AS size, cid, coalesce(verified_at,registered_at,'') AS date FROM content_locations WHERE rowid > \(cursor) AND \(predicate) ORDER BY rowid LIMIT 51;"
        } else { throw failure("Unsupported catalog type") }
        func runStatement(_ sqlText: String) -> ProcessRunResult {
            let argv = [source.sqlite ?? "/usr/bin/sqlite3", "-readonly", "-json", "-cmd", ".timeout 1000", "-cmd", ".progress 10000 --limit 1000 --quiet", source.path, "PRAGMA cache_size=-2048; PRAGMA temp_store=FILE; " + sqlText]
            let command = source.ssh.map { StorageMonitor.ssh($0, command: "nice -n 19 " + argv.map(StorageMonitor.quote).joined(separator: " ")) } ?? argv
            return ProcessRunner.run(command, timeout: 15, maxOutputBytes: 1_048_576)
        }
        var run = runStatement(indexedStatement ?? statement)
        if indexedStatement != nil, !run.succeeded, !run.timedOut {
            let error = run.output.lowercased()
            if error.contains("no such table: offline_path_fts") || error.contains("no such module: fts5") ||
                error.contains("no such tokenizer: trigram") {
                run = runStatement(statement)
            }
        }
        guard run.succeeded else { throw failure(run.failureSummary() ?? "Query failed") }
        let decoder = JSONDecoder()
        let hits: [CatalogHit]
        var revisionToken: String?
        if source.kind == "offlineCatalog" {
            guard let result = try decoder.decode([OfflinePage].self, from: run.data).first else {
                throw failure("Catalog revision was unavailable.")
            }
            let identity = try JSONEncoder().encode([source.path, query, mode, copies.rawValue, deviceBindings, result.revision])
            let token = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
            if let expectedRevision, expectedRevision != token {
                throw failure("The catalog changed. Start the search again.")
            }
            revisionToken = token
            hits = try decoder.decode([CatalogHit].self, from: Data(result.hits.utf8))
        } else {
            hits = run.data.isEmpty || run.output.isEmpty ? [] : try decoder.decode([CatalogHit].self, from: run.data)
        }
        let availabilityDeadline = ProcessInfo.processInfo.systemUptime + 2
        let remoteOrigins = Set((StorageConfiguration.load().hosts ?? []).compactMap(\.machineID))
        let page = hits.prefix(50).map { hit in
            var checked = hit
            guard let scope = hit.catalogScope, let binding = bindingsByScope[scope] else { return checked }
            checked.physicalDevice = binding.physicalDevice
            checked.remoteVerificationAvailable = remoteOrigins.contains(binding.origin) &&
                binding.remoteRootPath != nil && binding.remoteRootIdentity != nil
            guard ProcessInfo.processInfo.systemUptime < availabilityDeadline,
                  let rootPath = binding.localRootPath, let volume = binding.localVolumeUUID else { return checked }
            let location = localLocation(hit, rootPath: rootPath, volume: volume)
            checked.localAvailability = location.detail
            checked.localAvailabilityEvidence = location.evidence
            checked.localVerificationAvailable = location.file != nil && hit.size <= localVerificationByteLimit
            checked.availabilityCheckedAt = Date()
            return checked
        }
        let displayed = page.filter { availability.matches($0.localAvailabilityEvidence) }
        let localNote = availability == .all ? "Local observations. Copy availability is unknown until checked."
            : "Availability filter checked this page. Next continues through the catalog."
        let note = source.kind == "offlineCatalog"
            ? localNote
            : "Catalog observations, not proof that files are currently present. Scan dates appear on each result."
        return CatalogPage(hits: displayed, cursor: page.last?.id ?? cursor, more: hits.count > 50, note: note,
                           revisionToken: revisionToken)
    }

    private static let localVerificationByteLimit: Int64 = 1024 * 1024 * 1024

    static func verifyRemoteCopy(_ hit: CatalogHit, in source: StorageConfiguration.Catalog) -> CatalogByteVerification {
        guard source.kind == "offlineCatalog", let scope = hit.catalogScope, hit.size >= 0,
              let binding = (source.physicalDevices ?? []).first(where: {
                  "\($0.origin.uuidString.lowercased())/\($0.root.uuidString.lowercased())" == scope
              }), let rootPath = binding.remoteRootPath, let rootIdentity = binding.remoteRootIdentity,
              rootPath.hasPrefix("/"), !rootPath.utf8.contains(0),
              rootIdentity.range(of: "^[0-9]+:[0-9]+$", options: .regularExpression) != nil else {
            return .init(message: "Remote root identity is unconfigured")
        }
        let hosts = (StorageConfiguration.load().hosts ?? []).filter { $0.machineID == binding.origin }
        guard hosts.count == 1, let host = hosts.first, !host.ssh.isEmpty else {
            return .init(message: "Remote machine enrollment is missing or ambiguous")
        }
        let root = URL(fileURLWithPath: rootPath).standardizedFileURL
        let components = hit.path.split(separator: "/", omittingEmptySubsequences: false)
        guard root.path == rootPath, !hit.path.utf8.contains(0),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              hit.cid.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            return .init(message: "Remote catalog path or digest is invalid")
        }
        let file = components.reduce(root) { $0.appendingPathComponent(String($1)) }
        let parent = file.deletingLastPathComponent()
        let byteLimit = hit.size <= localVerificationByteLimit ? hit.size + 1 : 0
        let quote = StorageMonitor.quote
        let script = #"""
        set -o pipefail
        ulimit -t 15 || exit 76
        root=\#(quote(rootPath))
        file=\#(quote(file.path))
        parent=\#(quote(parent.path))
        expected_machine=\#(quote(binding.origin.uuidString.lowercased()))
        expected_root=\#(quote(rootIdentity))
        identity=${DARKMESH_MACHINE_ID_FILE:-"$HOME/.config/darkmesh/machine-id"}
        case "$(uname -s)" in
          Darwin)
            fingerprint() { stat -f '%d:%i:%z:%m:%c' "$1"; }
            digest() { shasum -a 256; }
            ;;
          Linux)
            fingerprint() { stat -c '%d:%i:%s:%y:%z' "$1"; }
            digest() { sha256sum; }
            ;;
          *) exit 76 ;;
        esac
        scope_matches() {
            [ -f "$identity" ] && [ ! -L "$identity" ] &&
                [ "$(head -c 37 < "$identity")" = "$expected_machine" ] &&
                [ "$(cd -P -- "$root" && pwd -P)" = "$root" ] &&
                [ "$(cd -P -- "$parent" && pwd -P)" = "$parent" ] || return 1
            root_stat=$(fingerprint "$root") || return 1
            root_rest=${root_stat#*:}
            [ "${root_stat%%:*}:${root_rest%%:*}" = "$expected_root" ]
        }
        scope_matches || exit 78
        [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || exit 74
        before=$(fingerprint "$file") || exit 74
        [ "${before%%:*}" = "${root_stat%%:*}" ] || exit 78
        fields=${before#*:}
        fields=${fields#*:}
        [ "${fields%%:*}" = "\#(hit.size)" ] || exit 75
        if [ "\#(byteLimit)" -gt 0 ]; then
            hashed=$(head -c "\#(byteLimit)" < "$file" | digest) || exit 76
            hash=${hashed%% *}
        else
            hash=metadata-only
        fi
        scope_matches && [ ! -L "$file" ] && [ "$(fingerprint "$file")" = "$before" ] || exit 78
        printf '%s\n' "$hash"
        """#
        let run = ProcessRunner.run(
            StorageMonitor.ssh(host.ssh, command: "nice -n 19 /bin/bash -c " + quote(script)),
            timeout: 20, includeStandardError: false, maxOutputBytes: 256,
            shouldCancel: { Task.isCancelled }
        )
        guard run.succeeded, run.outputComplete else {
            switch run.status {
            case 74: return .init(message: "Remote copy unavailable at the mapped location")
            case 75: return .init(message: "Remote file size differs")
            case 78: return .init(message: "Remote machine, root, or file identity unverified")
            default: return .init(message: "Remote copy observation unavailable")
            }
        }
        let output = run.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if output == "metadata-only" && byteLimit == 0 {
            return .init(message: "Remote path readable and size matches")
        }
        guard output.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            return .init(message: "Remote verification output unavailable")
        }
        if output == hit.cid { return .init(message: "Remote bytes match the catalog SHA-256", matched: true) }
        return .init(message: "Remote bytes differ from the catalog SHA-256")
    }

    private static func localLocation(_ hit: CatalogHit, rootPath: String, volume: UUID)
        -> (file: URL?, detail: String, evidence: CatalogLocalAvailability) {
        let root = URL(fileURLWithPath: rootPath).standardizedFileURL
        guard rootPath.hasPrefix("/"), root.path == rootPath,
              root.resolvingSymlinksInPath().path == root.path,
              let rootInfo = try? root.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey, .volumeUUIDStringKey]),
              rootInfo.isDirectory == true, rootInfo.volumeIsLocal == true,
              rootInfo.volumeUUIDString.flatMap(UUID.init(uuidString:)) == volume else {
            return (nil, "Mapped local volume unavailable or unverified", .unverified)
        }
        let components = hit.path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !hit.path.utf8.contains(0) else { return (nil, "Catalog path unavailable for local check", .unverified) }
        let file = components.reduce(root) { $0.appendingPathComponent(String($1)) }
        guard file.path == file.resolvingSymlinksInPath().path,
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey, .fileSizeKey, .volumeUUIDStringKey]),
              info.isRegularFile == true,
              info.volumeUUIDString.flatMap(UUID.init(uuidString:)) == volume else {
            return (nil, "File unavailable at mapped location", .unavailable)
        }
        guard info.isReadable == true else { return (nil, "File is not readable at mapped location", .unavailable) }
        guard let size = info.fileSize, Int64(size) == hit.size else { return (nil, "Local file size differs", .unavailable) }
        return (file, "Local path readable and size matches", .readable)
    }

    static func verifyLocalCopy(_ hit: CatalogHit, in source: StorageConfiguration.Catalog) -> CatalogByteVerification {
        guard source.kind == "offlineCatalog", let scope = hit.catalogScope,
              hit.size >= 0, hit.size <= localVerificationByteLimit,
              hit.cid.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              let binding = (source.physicalDevices ?? []).first(where: {
                  "\($0.origin.uuidString.lowercased())/\($0.root.uuidString.lowercased())" == scope
              }), let root = binding.localRootPath, let volume = binding.localVolumeUUID else {
            return .init(message: "Local byte verification unavailable")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        let observation = localLocation(hit, rootPath: root, volume: volume)
        guard let location = observation.file else { return .init(message: observation.detail) }
        let fd = Darwin.open(location.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .init(message: "Could not open the mapped file") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              before.st_size == hit.size else { return .init(message: "File changed before verification") }
        var hash = SHA256()
        var remaining = hit.size
        do {
            while remaining > 0 {
                guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else {
                    return .init(message: "Byte verification did not finish within its budget")
                }
                guard let bytes = try handle.read(upToCount: Int(min(remaining, 256 * 1024))), !bytes.isEmpty else {
                    return .init(message: "File changed while being read")
                }
                hash.update(data: bytes)
                remaining -= Int64(bytes.count)
            }
        } catch { return .init(message: "Could not read the mapped file") }
        var after = stat()
        var current = stat()
        guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline,
              localLocation(hit, rootPath: root, volume: volume).file == location,
              fstat(fd, &after) == 0, lstat(location.path, &current) == 0,
              (current.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              after.st_dev == current.st_dev, after.st_ino == current.st_ino,
              before.st_size == after.st_size, after.st_size == current.st_size,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              after.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec else {
            return .init(message: "File identity or availability changed during verification")
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        if digest == hit.cid { return .init(message: "Local bytes match the catalog SHA-256", matched: true) }
        return .init(message: "Local bytes differ from the catalog SHA-256")
    }
    static func failure(_ message: String) -> NSError { NSError(domain: "Storage", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    static func flat(_ source: StorageConfiguration.Catalog, query: String, cursor: Int64) throws -> CatalogPage {
        guard source.ssh == nil else { throw failure("Flat-file search needs a local catalog. Use the remote FTS database for network catalogs.") }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: source.path))
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(max(0, cursor)))
        var position = cursor
        var buffer = Data()
        var hits: [CatalogHit] = []
        let deadline = Date().addingTimeInterval(3)
        let budget = cursor + 32 * 1024 * 1024
        while Date() < deadline && position < budget {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                let count = buffer.distance(from: buffer.startIndex, to: end) + 1
                let line = String(decoding: buffer.prefix(count - 1), as: UTF8.self)
                buffer.removeFirst(count)
                position += Int64(count)
                if !line.hasPrefix("#"), line.localizedCaseInsensitiveContains(query) {
                    hits.append(CatalogHit(id: position, path: String(line.prefix(4096)), machine: source.name, drive: "", size: 0, cid: "", date: "Flat catalog"))
                    if hits.count == 50 { return CatalogPage(hits: hits, cursor: position, more: true, note: "Streamed TSV rows. Next continues from the last byte read.") }
                }
            }
            guard buffer.count <= 1_048_576 else { throw failure("Catalog line exceeds the 1 MiB safety limit") }
            if chunk.isEmpty {
                if !buffer.isEmpty {
                    let line = String(decoding: buffer, as: UTF8.self)
                    position += Int64(buffer.count)
                    if !line.hasPrefix("#"), line.localizedCaseInsensitiveContains(query) {
                        hits.append(CatalogHit(id: position, path: String(line.prefix(4096)), machine: source.name, drive: "", size: 0, cid: "", date: "Flat catalog"))
                    }
                }
                return CatalogPage(hits: hits, cursor: position, more: false, note: "End of catalog.")
            }
        }
        return CatalogPage(hits: hits, cursor: position, more: true, note: "Scan budget reached. Next continues searching; zero rows here does not mean no matches remain.")
    }
}

@MainActor
final class CatalogSearchModel: ObservableObject {
    @Published var sources = StorageConfiguration.load().catalogs ?? []
    @Published var selected = ""
    @Published var query = ""
    @Published var mode = "Name / path"
    @Published var copyFilter: CatalogCopyFilter = .all
    @Published var availabilityFilter: CatalogAvailabilityFilter = .all
    @Published var hits: [CatalogHit] = []
    @Published var busy = false
    @Published var note = "Search the existing index. No catalog rebuild or file scan runs automatically."
    @Published var more = false
    @Published private(set) var verifyingID: Int64?
    @Published private(set) var copyVerification: [Int64: (outcome: CatalogByteVerification, checkedAt: Date)] = [:]
    private var verificationTask: Task<Void, Never>?
    private var cursor: Int64 = 0
    private var revisionToken: String?
    private var generation = UUID()
    private var activeQuery = ""
    private var activeMode = ""
    private var activeSource = ""
    private var activeCopyFilter: CatalogCopyFilter = .all
    private var activeAvailabilityFilter: CatalogAvailabilityFilter = .all

    init() { selected = sources.first?.id ?? "" }
    func invalidate() {
        resetVerification()
        generation = UUID()
        busy = false
        hits = []
        more = false
        cursor = 0
        revisionToken = nil
    }

    private func resetVerification() {
        verificationTask?.cancel()
        verificationTask = nil
        verifyingID = nil
        copyVerification = [:]
    }

    func verify(_ hit: CatalogHit, remote: Bool = false) {
        let available = remote ? hit.remoteVerificationAvailable : hit.localVerificationAvailable
        guard verifyingID == nil, available == true,
              let source = sources.first(where: { $0.id == selected }) else { return }
        verifyingID = hit.id
        let token = generation
        verificationTask = Task.detached { [weak self] in
            let readLease = InteractiveReadLease.acquire()
            defer { readLease?.release() }
            let result = remote ? CatalogReader.verifyRemoteCopy(hit, in: source) : CatalogReader.verifyLocalCopy(hit, in: source)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                self.copyVerification[hit.id] = (result, Date())
                self.verifyingID = nil
                self.verificationTask = nil
            }
        }
    }
    func search(next: Bool = false) {
        guard !busy, let source = sources.first(where: { $0.id == selected }) else { return }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 512, !text.contains("\0") else { note = "Enter 1 to 512 bytes of search text."; return }
        let copies = source.kind == "offlineCatalog" ? copyFilter : .all
        let availability = source.kind == "offlineCatalog" ? availabilityFilter : .all
        let continuing = next && activeQuery == text && activeSource == selected && activeMode == mode &&
            activeCopyFilter == copies && activeAvailabilityFilter == availability
        let start = continuing ? cursor : 0
        let expectedRevision = continuing ? revisionToken : nil
        activeQuery = text; activeSource = selected; activeMode = mode; activeCopyFilter = copies
        activeAvailabilityFilter = availability
        resetVerification()
        busy = true; hits = []; more = false
        let token = UUID(); generation = token
        let searchMode = mode
        Task.detached { [weak self] in
            let readLease = InteractiveReadLease.acquire()
            defer { readLease?.release() }
            let result = Result {
                try CatalogReader.read(source, query: text, mode: searchMode, cursor: start,
                                       expectedRevision: expectedRevision, copies: copies, availability: availability)
            }
            await MainActor.run { [weak self] in
                guard let self, self.generation == token else { return }
                self.busy = false
                switch result {
                case .success(let page):
                    self.hits = page.hits
                    self.cursor = page.cursor
                    self.revisionToken = page.revisionToken
                    self.more = page.more
                    self.note = "\(page.hits.count) results on this page. \(page.note)"
                case .failure(let error): self.note = "Search unavailable: \(error.localizedDescription)"
                }
            }
        }
    }
}

private struct InfrastructureIncidentObservation: Equatable {
    let key: String
    let title: String
    let detail: String
    let observedAt: Date
    let maximumAge: TimeInterval
    let isOpen: Bool
    var freshnessAt: Date? = nil
}

fileprivate struct InfrastructureIncident: Codable, Identifiable {
    let id: UUID
    let key: String
    let title: String
    let detail: String
    let openedAt: Date
    var acknowledgedAt: Date?
    var resolvedAt: Date?
}

@MainActor
final class InfrastructureIncidentMonitor: ObservableObject {
    private let monitor: StorageMonitor
    private let darkmesh: DarkmeshStatusMonitor
    private let transfers: TransfersMonitor
    private let catalogSources: [StorageConfiguration.Catalog]
    private var subscriptions = Set<AnyCancellable>()
    private var catalogReadInProgress = false
    @Published fileprivate private(set) var maintenanceAssessments: [CatalogMaintenanceReport.Assessment] = []
    @Published fileprivate private(set) var incidents: [InfrastructureIncident] = []

    init(monitor: StorageMonitor, darkmesh: DarkmeshStatusMonitor, transfers: TransfersMonitor) {
        self.monitor = monitor
        self.darkmesh = darkmesh
        self.transfers = transfers
        self.catalogSources = StorageConfiguration.load().catalogs ?? []
        if let data = UserDefaults.standard.data(forKey: "infrastructureIncidentHistory"), data.count <= 256 * 1024 {
            incidents = (try? JSONDecoder().decode([InfrastructureIncident].self, from: data)) ?? []
        }

        // Published properties emit before they are set. Observe on the next
        // main-queue turn so each episode uses the committed monitor snapshot.
        Publishers.Merge3(
            darkmesh.$status.map { _ in () },
            transfers.$lastRefreshAt.map { _ in () },
            monitor.$machines.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.recordCurrentIncidents() }
        .store(in: &subscriptions)

        if catalogSources.contains(where: { $0.kind == "offlineCatalog" && $0.maintenanceJobID != nil }) {
            Timer.publish(every: 60, tolerance: 5, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in self?.refreshMaintenanceStatus() }
                .store(in: &subscriptions)
            refreshMaintenanceStatus()
        }
    }

    func refreshMaintenanceStatus() {
        guard !catalogReadInProgress,
              catalogSources.contains(where: { $0.kind == "offlineCatalog" && $0.maintenanceJobID != nil }) else { return }
        catalogReadInProgress = true
        let sources = catalogSources
        Task { [weak self] in
            let assessments = await Task.detached(priority: .utility) {
                CatalogMaintenanceReport.assessments(for: sources)
            }.value
            guard let self else { return }
            self.catalogReadInProgress = false
            self.maintenanceAssessments = assessments
            self.recordCurrentIncidents()
        }
    }

    private var incidentObservations: [InfrastructureIncidentObservation] {
        var observations: [InfrastructureIncidentObservation] = []
        if let status = darkmesh.status {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = parser.date(from: status.timestamp) ?? ISO8601DateFormatter().date(from: status.timestamp) {
                let limit = min(60, max(10, status.maxAgeSeconds ?? 60))
                observations.append(.init(key: "internet", title: "Internet unavailable",
                                          detail: "Darkmesh reported that its internet check failed.",
                                          observedAt: date, maximumAge: TimeInterval(limit), isOpen: !status.internetOk))
            }
        }
        if let date = transfers.lastRefreshAt {
            observations.append(.init(key: "transfer-refresh", title: "Transfer observation failed",
                                      detail: transfers.lastError ?? "", observedAt: date, maximumAge: 60,
                                      isOpen: transfers.lastError != nil))
        }
        for machine in monitor.machines where machine.state == "Storage read" {
            guard let date = machine.observed else { continue }
            for drive in machine.drives where drive.total > 0 && drive.free >= 0 && drive.free <= drive.total {
                let key = "storage:\(machine.id.utf8.count):\(machine.id)\(drive.device.utf8.count):\(drive.device)\(drive.mount)"
                observations.append(.init(key: key, title: "Low free space on \(machine.name)",
                                          detail: "\(drive.mount) had \(StorageDrive.bytes(drive.free)) free.",
                                          observedAt: date, maximumAge: 300,
                                          isOpen: Double(drive.free) / Double(drive.total) < 0.1))
            }
        }
        for assessment in maintenanceAssessments {
            if let issue = assessment.issue {
                let detail = issue.runID.map { "\(issue.detail) Run ID \($0.uuidString)." } ?? issue.detail
                observations.append(.init(key: assessment.incidentKey, title: issue.title, detail: detail,
                                          observedAt: issue.reportedAt, maximumAge: 90, isOpen: true,
                                          freshnessAt: assessment.freshAt))
            } else if let date = assessment.succeededAt {
                observations.append(.init(key: assessment.incidentKey, title: "", detail: "",
                                          observedAt: date, maximumAge: 90, isOpen: false,
                                          freshnessAt: assessment.freshAt))
            }
        }
        return observations
    }

    private func recordCurrentIncidents() {
        var history = incidents
        var changed = false
        let now = Date()
        var active = history.filter { $0.resolvedAt == nil }.count
        for observation in incidentObservations {
            let evidenceTime = observation.freshnessAt ?? observation.observedAt
            guard (0...observation.maximumAge).contains(now.timeIntervalSince(evidenceTime)) else { continue }
            if let index = history.firstIndex(where: { $0.key == observation.key && $0.resolvedAt == nil }) {
                if !observation.isOpen && observation.observedAt > history[index].openedAt {
                    history[index].resolvedAt = observation.observedAt
                    active -= 1
                    changed = true
                }
            } else if observation.isOpen && active < 64 &&
                        !history.contains(where: { $0.key == observation.key && ($0.resolvedAt ?? .distantPast) >= observation.observedAt }) {
                history.append(InfrastructureIncident(id: UUID(), key: observation.key,
                                                      title: observation.title, detail: String(observation.detail.prefix(512)),
                                                      openedAt: observation.observedAt))
                active += 1
                changed = true
            }
        }
        if changed { saveIncidents(history) }
    }

    private func saveIncidents(_ history: [InfrastructureIncident]) {
        let active = history.filter { $0.resolvedAt == nil }
        let resolved = history.filter { $0.resolvedAt != nil }.sorted {
            ($0.resolvedAt ?? .distantPast) > ($1.resolvedAt ?? .distantPast)
        }
        let retained = active + Array(resolved.prefix(64))
        if let data = try? JSONEncoder().encode(retained), data.count <= 256 * 1024 {
            UserDefaults.standard.set(data, forKey: "infrastructureIncidentHistory")
            incidents = retained
        }
    }

    fileprivate func acknowledgeIncident(_ id: UUID) {
        var history = incidents
        guard let index = history.firstIndex(where: { $0.id == id && $0.acknowledgedAt == nil }) else { return }
        history[index].acknowledgedAt = Date()
        saveIncidents(history)
    }
}

struct StorageStatusWindow: View {
    @ObservedObject var monitor: StorageMonitor
    @ObservedObject var darkmesh: DarkmeshStatusMonitor
    @ObservedObject var transfers: TransfersMonitor
    @ObservedObject var versions: VersionMonitor
    @ObservedObject var incidentMonitor: InfrastructureIncidentMonitor
    @StateObject private var search = CatalogSearchModel()
    private enum SectionName { case overview, drives, catalog, incidents }
    @State private var section: SectionName = .overview
    @State private var diagnosticReport: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                ConsoleTitle("Infrastructure", symbol: "desktopcomputer")
                Spacer()
                Button("Diagnostics") { diagnosticReport = makeDiagnosticReport() }
                Button("Refresh") {
                    monitor.refresh(includeCatalogs: true)
                    incidentMonitor.refreshMaintenanceStatus()
                }.disabled(monitor.busy)
                if monitor.busy { Button("Stop") { monitor.stop() } }
            }
            Picker("Infrastructure section", selection: Binding(
                get: { section },
                set: { value in
                    if value == .incidents { incidentMonitor.refreshMaintenanceStatus() }
                    section = value
                }
            )) {
                Text("Overview").tag(SectionName.overview)
                Text("Drives").tag(SectionName.drives)
                Text("Search Sietch").tag(SectionName.catalog)
                Text("Incidents").tag(SectionName.incidents)
            }.pickerStyle(.segmented).labelsHidden()
            Divider()
            switch section {
            case .overview: overview
            case .drives: drives
            case .catalog: catalog
            case .incidents: incidentCenter
            }
        }
        .padding(20).frame(minWidth: 720, minHeight: 480)
        .sheet(isPresented: Binding(
            get: { diagnosticReport != nil },
            set: { if !$0 { diagnosticReport = nil } }
        )) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Infrastructure diagnostics").font(.headline)
                ScrollView {
                    Text(diagnosticReport ?? "")
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Done") { diagnosticReport = nil }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            .frame(minWidth: 560, minHeight: 380)
        }
        .onAppear {
            monitor.refresh(includePeers: false)
            incidentMonitor.refreshMaintenanceStatus()
        }
        .onDisappear { monitor.stop(); search.invalidate() }
    }

    private var selectedMaintenance: CatalogMaintenanceReport.Assessment? {
        incidentMonitor.maintenanceAssessments.first { $0.sourceID == search.selected }
    }

    private var maintenanceIssue: CatalogMaintenanceReport.Issue? {
        selectedMaintenance?.issue
    }

    private func maintenanceDeferred(_ date: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Catalog maintenance deferred").font(.callout.weight(.semibold))
            Text("Last deferred \(date, style: .relative) ago. Search uses the last published catalog when available.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var incidentCenter: some View {
        let history = incidentMonitor.incidents
        return List {
            Section("Open incidents") {
                if !history.contains(where: { $0.resolvedAt == nil }) { Text("No open incidents recorded") }
                ForEach(history.filter { $0.resolvedAt == nil }) { incident in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(incident.title).font(.headline)
                        Text(incident.detail)
                        Text("Observed \(incident.openedAt.formatted())").foregroundStyle(.secondary)
                        if let acknowledged = incident.acknowledgedAt {
                            Text("Acknowledged \(acknowledged.formatted())").foregroundStyle(.secondary)
                        } else {
                            Button("Acknowledge") { incidentMonitor.acknowledgeIncident(incident.id) }
                        }
                    }
                }
            }
            Section("Resolved incidents") {
                ForEach(history.filter { $0.resolvedAt != nil }) { incident in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(incident.title)
                        if let resolved = incident.resolvedAt {
                            Text("Resolved \(resolved.formatted())").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func makeDiagnosticReport() -> String {
        let formatter = ISO8601DateFormatter()
        var lines = ["Snapshot created \(formatter.string(from: Date()))", "", "Network"]
        if let status = darkmesh.status {
            lines.append("Reported at \(status.timestamp)")
            lines.append("Internet \(status.internetOk ? "available" : "unavailable")")
            lines.append("Selected posture \(status.postureProfile ?? "unknown")")
            lines.append("Recovery verdict \(status.verdict)")
            let supervisor = status.servicesOk.map { $0 ? "healthy" : "degraded" } ?? "unknown"
            lines.append("Infrastructure supervisor \(supervisor)")
            let containment = darkmesh.vpnTransferClientBlocked.map { $0 ? "confirmed blocking" : "confirmed clear" }
            lines.append("Transfer containment \(containment ?? "unverified")")
        } else {
            lines.append(darkmesh.staleReason ?? darkmesh.schemaError ?? "Current network observation unavailable")
        }

        lines += ["", "Transfer queues"]
        if let checked = transfers.lastRefreshAt {
            lines.append("Refresh last attempted \(formatter.string(from: checked))")
            if let warning = transfers.lastError {
                lines.append(warning)
            } else {
                lines.append("\(transfers.running) active, \(transfers.pending) pending, \(transfers.failed) need attention")
            }
        } else {
            lines.append(transfers.configured ? "Waiting for transfer observations" : "Transfer sources are not configured")
        }

        lines += ["", "Storage observations"]
        if monitor.machines.isEmpty { lines.append("No storage observations available") }
        for machine in monitor.machines {
            lines.append("\(machine.name) · \(machine.state)")
            if let identity = machine.machineID { lines.append("  Machine ID \(identity.uuidString.lowercased())") }
            if let observed = machine.observed {
                lines.append("  Observed \(formatter.string(from: observed))")
                for drive in machine.drives {
                    let warning = drive.total > 0 && Double(drive.free) / Double(drive.total) < 0.1 ? " · low free space" : ""
                    lines.append("  \(drive.mount) · \(StorageDrive.bytes(drive.free)) free of \(StorageDrive.bytes(drive.total))\(warning)")
                }
            } else {
                lines.append("  No capacity observation available")
            }
        }

        lines += ["", "Catalog observations"]
        if monitor.catalogs.isEmpty { lines.append("No catalog observations available") }
        for catalog in monitor.catalogs {
            lines.append("\(catalog.name) · \(catalog.state)")
            if let readAt = catalog.readAt { lines.append("  Index read \(formatter.string(from: readAt))") }
            for root in catalog.roots {
                lines.append("  \(catalogRootLabel(root, catalog: catalog)) · \(catalogRootStatus(root))")
            }
            if catalog.more { lines.append("  Additional roots omitted") }
        }
        lines += ["", "Selected catalog maintenance"]
        if let source = search.sources.first(where: { $0.id == search.selected }) {
            lines.append(source.name)
        }
        if let issue = maintenanceIssue {
            lines += [issue.title, issue.detail, "Reported at \(formatter.string(from: issue.reportedAt))"]
            if let runID = issue.runID { lines.append("Run ID \(runID.uuidString)") }
        } else if let date = selectedMaintenance?.deferredAt {
            lines.append("Catalog maintenance deferred at \(formatter.string(from: date)). Search uses the last published catalog when available.")
        } else {
            lines.append("No maintenance issue available for the selected catalog")
        }

        lines += ["", "Release status schemas"]
        if !versions.loadedOnce || versions.statusSchemaChecks.isEmpty {
            lines.append("No compatibility assessment available")
        }
        if versions.loadedOnce && versions.releaseManifestUnavailable { lines.append("Packaged release manifest unavailable") }
        for check in versions.statusSchemaChecks { lines.append("\(check.id) · \(check.result)") }
        return lines.joined(separator: "\n")
    }

    private func catalogRootLabel(_ root: CatalogRootObservation, catalog: CatalogIndexObservation) -> String {
        let source = search.sources.first { $0.path == catalog.sourcePath }
        if let label = source?.roots?[root.root.uuidString.lowercased()] {
            return "\(label.machine) · \(label.drive)"
        }
        return root.id.lowercased()
    }

    private func catalogRootStatus(_ root: CatalogRootObservation) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plainParser = ISO8601DateFormatter()
        let now = Date()
        let interval = DateComponentsFormatter()
        interval.allowedUnits = [.day, .hour, .minute, .second]
        interval.unitsStyle = .abbreviated
        interval.maximumUnitCount = 1
        func age(_ stamp: String) -> String {
            guard let date = parser.date(from: stamp) ?? plainParser.date(from: stamp), date <= now else {
                return "unknown"
            }
            return (interval.string(from: now.timeIntervalSince(date)) ?? "0s") + " ago"
        }
        let revision = "\(root.withdrawn == 1 ? "Withdrawn · " : "")revision \(root.revision) recorded \(age(root.observedAt)) · indexed locally \(age(root.exchangedAt))"
        guard let millis = root.lastScanMillis, millis > 0, root.withdrawn == 0 else { return revision }
        let scanDate = Date(timeIntervalSince1970: Double(millis) / 1000)
        guard scanDate <= now else { return revision }
        let scanAge = interval.string(from: now.timeIntervalSince(scanDate)) ?? "0s"
        let validationLabel: String
        switch root.snapshotKind {
        case "APFS_SNAPSHOT": validationLabel = "APFS snapshot validated"
        case "BTRFS_SNAPSHOT": validationLabel = "Btrfs snapshot validated"
        case "ZFS_SNAPSHOT": validationLabel = "ZFS snapshot validated"
        case "NILFS2_SNAPSHOT": validationLabel = "NILFS2 snapshot validated"
        case "FS_VERITY_FILES": validationLabel = "fs-verity files and live directories validated"
        default: validationLabel = "last successful scan"
        }
        return "\(revision) · \(validationLabel) \(scanAge) ago"
    }

    private var overview: some View {
        List {
            Section("Local network") {
                if let status = darkmesh.status {
                    overviewRow("Internet", status.internetOk ? "Available" : "Unavailable")
                    overviewRow("Selected posture", status.postureProfile ?? "Unknown")
                    overviewRow("Infrastructure supervisor", status.servicesHealthy ? "Healthy" : "Degraded")
                    let containment = darkmesh.vpnTransferClientBlocked.map {
                        $0 ? "Confirmed blocking" : "Confirmed clear"
                    } ?? "Unverified"
                    overviewRow("Transfer containment", containment)
                    overviewRow("Reported at", status.timestamp)
                } else {
                    Text(darkmesh.staleReason ?? darkmesh.schemaError ?? "Current network observation unavailable")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Transfer queues") {
                if let checked = transfers.lastRefreshAt {
                    Text("Last refresh attempt \(checked, style: .relative) ago").foregroundStyle(.secondary)
                    if let warning = transfers.lastError {
                        Text(warning).foregroundStyle(.secondary)
                    } else {
                        overviewRow("Reported work", "\(transfers.running) active · \(transfers.pending) pending · \(transfers.failed) need attention")
                    }
                } else {
                    Text(transfers.configured ? "Waiting for transfer observations" : "Transfer sources are not configured")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Storage observations") {
                if monitor.machines.isEmpty { Text("No storage observations yet").foregroundStyle(.secondary) }
                ForEach(monitor.machines) { machine in
                    VStack(alignment: .leading, spacing: 3) {
                        if let observed = machine.observed {
                            overviewRow(machine.name, "\(machine.drives.count) mounted filesystems · \(machine.state)")
                            Text("Observed \(observed, style: .relative) ago").font(.caption2).foregroundStyle(.secondary)
                            ForEach(machine.drives.filter { $0.total > 0 && Double($0.free) / Double($0.total) < 0.1 }) { drive in
                                Label("\(drive.mount) has \(StorageDrive.bytes(drive.free)) free", systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                            }
                        } else {
                            overviewRow(machine.name, machine.state)
                        }
                    }
                }
            }
            Section("Catalog observations") {
                if monitor.catalogs.isEmpty { Text("Use Refresh to read configured local indexes.").foregroundStyle(.secondary) }
                ForEach(monitor.catalogs) { catalog in
                    overviewRow(catalog.name, catalog.state)
                    if let readAt = catalog.readAt {
                        Text("Index read \(readAt, style: .relative) ago").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(catalog.roots) { root in
                        overviewRow(catalogRootLabel(root, catalog: catalog), catalogRootStatus(root))
                    }
                    if catalog.more { Text("Additional roots omitted").foregroundStyle(.secondary) }
                }
            }
            Section("Catalog maintenance") {
                if let issue = maintenanceIssue {
                    Button(issue.title) { section = .catalog }.buttonStyle(.borderless)
                    Text(issue.detail).foregroundStyle(.secondary)
                } else if let date = selectedMaintenance?.deferredAt {
                    maintenanceDeferred(date)
                } else {
                    Text("No catalog maintenance issue available").foregroundStyle(.secondary)
                }
            }
            if versions.loadedOnce {
                Section("Release status schemas") {
                    if versions.releaseManifestUnavailable {
                        Text("Packaged release manifest unavailable").foregroundStyle(.secondary)
                    }
                    ForEach(versions.statusSchemaChecks) { check in
                        overviewRow(check.id, check.result)
                    }
                }
            }
        }
    }

    private func overviewRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
    }
    private var drives: some View {
        VStack(alignment: .leading) {
            if monitor.busy { ProgressView().controlSize(.small) }
            Text(monitor.message).font(.caption).foregroundStyle(.secondary)
            List(monitor.machines) { machine in
                DisclosureGroup {
                    if machine.drives.isEmpty { Text(machine.state).foregroundStyle(.secondary) }
                    ForEach(machine.drives) { drive in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label(drive.mount, systemImage: "externaldrive")
                                Spacer()
                                Text("\(StorageDrive.bytes(drive.free)) free / \(StorageDrive.bytes(drive.total))").monospacedDigit()
                            }
                            ProgressView(value: Double(max(0, drive.total - drive.free)), total: Double(drive.total))
                                .tint(Double(drive.free) / Double(drive.total) < 0.1 ? .orange : .accentColor)
                            Text(drive.device).font(.caption2).foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                } label: {
                    HStack {
                        Label(machine.name, systemImage: machine.id == "local" ? "laptopcomputer" : "desktopcomputer")
                        Spacer()
                        Text(machine.state).font(.caption).foregroundStyle(.secondary)
                        if let observed = machine.observed {
                            Text("Observed \(observed, style: .relative) ago")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if machine.id.hasPrefix("host:") {
                            Button("Refresh") { monitor.refresh(peerID: machine.id) }
                                .buttonStyle(.borderless)
                                .disabled(monitor.busy)
                        }
                    }
                }
            }
        }
    }
    private var catalog: some View {
        VStack(alignment: .leading, spacing: 10) {
            if search.sources.isEmpty {
                Text("No Sietch catalog configured. Add a database or local flat catalog in storage.json.")
                Button("Open configuration folder") { NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/server-monitor")) }
            } else {
                HStack {
                    Picker("Catalog", selection: $search.selected) { ForEach(search.sources) { Text($0.name).tag($0.id) } }
                    if selectedKind != "flatFile" {
                        Picker("Match", selection: $search.mode) {
                            Text("Name / path").tag("Name / path")
                            if selectedKind != "offlineCatalog" { Text("CID").tag("CID") }
                            if selectedKind == "sqliteCatalog" || selectedKind == "offlineCatalog" { Text("Hash").tag("Hash") }
                        }.frame(width: 180)
                    }
                }.disabled(search.busy)
                if selectedKind == "offlineCatalog" {
                    HStack {
                        Picker("Catalog copies", selection: $search.copyFilter) {
                            ForEach(CatalogCopyFilter.allCases) { filter in Text(filter.rawValue).tag(filter) }
                        }
                        Picker("Availability", selection: $search.availabilityFilter) {
                            ForEach(CatalogAvailabilityFilter.allCases) { filter in Text(filter.rawValue).tag(filter) }
                        }
                    }
                    .disabled(search.busy)
                }
                if let issue = maintenanceIssue {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(issue.title)
                            .font(.callout.weight(.semibold))
                        HStack(spacing: 4) {
                            Text("Last reported")
                            Text(issue.reportedAt, style: .relative)
                            Text("ago")
                        }.font(.caption)
                        Text(issue.detail).font(.caption)
                        if let runID = issue.runID {
                            Text("Run ID \(runID.uuidString)").font(.caption.monospaced()).textSelection(.enabled)
                        }
                        Text("Search uses the last published catalog when available.").font(.caption)
                    }
                    .foregroundStyle(.secondary)
                } else if let date = selectedMaintenance?.deferredAt {
                    maintenanceDeferred(date)
                }
                HStack {
                    TextField("Search all indexed machines and drives", text: $search.query).onSubmit { search.search() }.disabled(search.busy)
                    Button("Search") { search.search() }.disabled(search.busy)
                    if search.busy { ProgressView().controlSize(.small) }
                    Button("Next page") { search.search(next: true) }.disabled(search.busy || !search.more)
                }
                Text(search.note).font(.caption).foregroundStyle(.secondary)
                List {
                    if selectedKind == "offlineCatalog" {
                        let groups = Dictionary(grouping: search.hits, by: \.cid)
                        ForEach(groups.keys.sorted(), id: \.self) { hash in
                            if let copies = groups[hash], let first = copies.first {
                                Section {
                                    ForEach(copies) { hit in catalogRow(hit, showIdentity: false) }
                                } header: {
                                    VStack(alignment: .leading) {
                                        Text((first.path as NSString).lastPathComponent)
                                        Text(hash).font(.caption2).textSelection(.enabled)
                                        if let count = first.knownLocations, let devices = first.knownPhysicalDevices,
                                           let unknown = first.locationsWithoutDeviceIdentity {
                                            Text("\(count) catalog locations · \(devices) identified physical devices · \(unknown) locations with unknown device")
                                                .font(.caption2).foregroundStyle(.secondary)
                                        }
                                        if copies.contains(where: { search.copyVerification[$0.id]?.outcome.matched == true }) {
                                            TimelineView(.periodic(from: Date(), by: 30)) { context in
                                                let devices = recentlyVerifiedDevices(copies, now: context.date)
                                                Text("\(devices) mapped drives verified in the last five minutes on this page")
                                                    .font(.caption2).foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        ForEach(search.hits) { hit in catalogRow(hit, showIdentity: true) }
                    }
                }
            }
        }
        .onChange(of: search.selected) { _ in
            search.mode = "Name / path"
            search.copyFilter = .all
            search.availabilityFilter = .all
            search.invalidate()
        }
        .onChange(of: search.mode) { _ in search.invalidate() }
        .onChange(of: search.copyFilter) { _ in search.invalidate() }
        .onChange(of: search.availabilityFilter) { _ in search.invalidate() }
        .onChange(of: search.query) { _ in search.invalidate() }
    }

    private var selectedKind: String? { search.sources.first(where: { $0.id == search.selected })?.kind }

    private func recentlyVerifiedDevices(_ copies: [CatalogHit], now: Date) -> Int {
        Set(copies.compactMap { hit -> UUID? in
            guard let verification = search.copyVerification[hit.id], verification.outcome.matched,
                  (0...300).contains(now.timeIntervalSince(verification.checkedAt)) else { return nil }
            return hit.physicalDevice
        }).count
    }

    private func catalogRow(_ hit: CatalogHit, showIdentity: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(hit.path).textSelection(.enabled).lineLimit(3)
            Text("\(hit.machine)  ·  \(hit.drive)  ·  \(StorageDrive.bytes(hit.size))").font(.caption)
            if let verifiedAt = hit.verifiedAt, let exchangedAt = hit.exchangedAt {
                Text("Catalog revision recorded \(hit.date)  ·  Bytes verified \(verifiedAt)").font(.caption2)
                Text("Catalog indexed locally \(exchangedAt)").font(.caption2)
                if let availability = hit.localAvailability, let checked = hit.availabilityCheckedAt {
                    Text("\(availability) · Checked \(checked, style: .relative) ago").font(.caption2)
                } else {
                    Text("Availability unknown").font(.caption2)
                }
                if hit.localVerificationAvailable == true {
                    Button(search.verifyingID == hit.id ? "Verifying…" : "Verify local bytes") { search.verify(hit) }
                        .buttonStyle(.borderless)
                        .disabled(search.verifyingID != nil || search.busy)
                }
                if hit.remoteVerificationAvailable == true {
                    Button(search.verifyingID == hit.id ? "Checking…" : "Check remote copy") { search.verify(hit, remote: true) }
                        .buttonStyle(.borderless)
                        .disabled(search.verifyingID != nil || search.busy)
                }
                if let verification = search.copyVerification[hit.id] {
                    Text("\(verification.outcome.message) · Checked \(verification.checkedAt, style: .relative) ago").font(.caption2)
                }
            } else {
                Text("Historical catalog date \(hit.date)").font(.caption2)
            }
            if showIdentity && !hit.cid.isEmpty { Text(hit.cid).font(.caption2).textSelection(.enabled) }
        }.padding(.vertical, 4)
    }
}
