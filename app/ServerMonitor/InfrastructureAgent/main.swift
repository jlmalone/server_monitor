import Darwin
import Foundation
import Network

private struct ManagedChildConfig: Decodable, Equatable {
    let id: String
    let command: [String]
    let restartDelaySeconds: Double?
    let networkChangeSignal: String?
    let maxSilenceSeconds: Double?
}

private struct ScheduledJobConfig: Decodable, Equatable {
    let id: String
    let command: [String]
    let intervalSeconds: Double
    let timeoutSeconds: Double?
    let runAtStart: Bool?
    let acknowledgeUncertainRun: UUID?
    let cpuLimitSeconds: UInt64?
    let openFileLimit: UInt64?
    let requiresCompletionReceipt: Bool?
    let scheduledSlotCost: Int?
    let deferWhileInteractiveReads: Bool?
    let completionScope: ScheduledCompletionScope?

    var effectiveCompletionScope: ScheduledCompletionScope {
        completionScope ?? (requiresCompletionReceipt == true ? .receipt : .legacyLocalGroup)
    }
}

private enum ScheduledCompletionScope: String, Codable {
    case localGroup = "local-process-group"
    case receipt = "completion-receipt"
    case legacyLocalGroup = "legacy-local-process-group"
}

private struct ScheduledJobCompletion: Decodable {
    let schema: Int
    let runID: UUID
    let workFinished: Bool

    static func confirms(_ data: Data, runID: UUID) -> Bool {
        guard data.count <= 8192,
              let receipt = try? JSONDecoder().decode(Self.self, from: data) else { return false }
        return receipt.schema == 1 && receipt.runID == runID && receipt.workFinished
    }
}

private struct AgentConfig: Decodable {
    let schema: Int
    let persistentChildren: [ManagedChildConfig]
    let scheduledJobs: [ScheduledJobConfig]
    let maxScheduledJobsInFlight: Int?
    let maxScheduledStartsPerMinute: Int?
    let watchNetworkChanges: Bool?
    let watchPaths: [String]?
    let statusFile: String?
}

private struct ChildStatus: Encodable {
    let id: String
    let running: Bool
    let responsive: Bool
    let pid: Int32?
    let silenceSeconds: Int?
    let lastExitStatus: Int32?
}

private struct JobStatus: Encodable {
    let id: String
    let intervalSeconds: Double
    let running: Bool
    let lastRunAt: String?
    let lastExitStatus: Int32?
    let timedOut: Bool
    let lastLaunchSkipped: Bool?
    let runID: UUID?
    let terminationUncertain: Bool
    let terminationReason: String?
    let admissionError: String?
    let waitingForAdmission: Bool
    let scheduledSlotCost: Int
    let completionScope: ScheduledCompletionScope
    let lastCompletionScope: ScheduledCompletionScope?
}

private struct JobOwnership: Codable {
    let runID: UUID
    let startedAt: String
    var terminationReason: String? = nil
    var reservedSlots: Int? = nil
    var completionScope: ScheduledCompletionScope? = nil
}

private struct AgentStatus: Encodable {
    let schema = 2
    let timestamp: String
    let configLoaded: Bool
    let configError: String?
    let children: [ChildStatus]
    let scheduledJobs: [JobStatus]
    let scheduledJobLimit: Int
    let scheduledJobSlotsHeld: Int
    let scheduledStartLimit: Int
    let scheduledStartsInWindow: Int
    let removedJobHolds: [String: UUID]
    let removedJobOwnership: [String: JobOwnership]
}

private final class RunningChild {
    var config: ManagedChildConfig
    let process: Process
    let logHandle: FileHandle
    let logURL: URL
    let startedAt: Date

    init(config: ManagedChildConfig, process: Process, logHandle: FileHandle, logURL: URL) {
        self.config = config
        self.process = process
        self.logHandle = logHandle
        self.logURL = logURL
        startedAt = Date()
    }
}

private final class InfrastructureSupervisor {
    private let stateQueue = DispatchQueue(label: "vision.salient.infrastructure-agent.state")
    private let workQueue = DispatchQueue(label: "vision.salient.infrastructure-agent.jobs", qos: .utility,
                                          attributes: .concurrent)
    private let networkMonitorQueue = DispatchQueue(label: "vision.salient.infrastructure-agent.network")
    private let pathMonitor = NWPathMonitor()
    private let logLock = NSLock()
    private let decoder = JSONDecoder()
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private let configURL: URL
    private let logDirectory: URL
    private let defaultStatusURL: URL
    private var ownershipLock: Int32 = -1
    private var jobOwnership: [String: JobOwnership] = [:]
    private var scheduledStarts: [Double] = []
    private var ownershipError: String?

    private var config: AgentConfig?
    private var configError: String?
    private var configModifiedAt: Date?
    private var children: [String: RunningChild] = [:]
    private var childLastExit: [String: Int32] = [:]
    private var terminatingChildPIDs: [String: Int32] = [:]
    private var jobTimers: [String: DispatchSourceTimer] = [:]
    private var jobTimerConfigs: [String: ScheduledJobConfig] = [:]
    private var jobTimerTokens: [String: UUID] = [:]
    private var pendingJobIDs: [String] = []
    private struct PendingRestart {
        let token: UUID
        let work: DispatchWorkItem
    }
    private var childRestarts: [String: PendingRestart] = [:]
    private var activeJobIDs: Set<String> = []
    private var activeJobConfigs: [String: ScheduledJobConfig] = [:]
    private var activeJobProcesses: [String: Process] = [:]
    private var jobLastRun: [String: String] = [:]
    private var jobLastExit: [String: Int32] = [:]
    private var jobLastLaunchSkipped: [String: Bool] = [:]
    private var jobLastCompletionScope: [String: ScheduledCompletionScope] = [:]
    private var jobTimedOut: Set<String> = []
    private var networkFingerprint: String?
    private var receivedInitialNetworkPath = false
    private var lastHeartbeatAt = Date.distantPast
    private var maintenanceTimer: DispatchSourceTimer?
    private var shuttingDown = false

    init() {
        let userDirectory = FileManager.default.homeDirectoryForCurrentUser
        // An explicit isolated root permits real supervisor integration without
        // reading or replacing the operator's live configuration, logs or status.
        if let raw = ProcessInfo.processInfo.environment["SERVERMONITOR_INFRASTRUCTURE_ROOT"] {
            guard (raw as NSString).isAbsolutePath else {
                fputs("Infrastructure root must be absolute\n", stderr)
                Darwin.exit(78)
            }
            let root = URL(fileURLWithPath: raw, isDirectory: true)
            configURL = root.appendingPathComponent("infrastructure-agent.json")
            logDirectory = root.appendingPathComponent("logs", isDirectory: true)
            defaultStatusURL = root.appendingPathComponent("status.json")
        } else {
            configURL = userDirectory.appendingPathComponent(".config/server-monitor/infrastructure-agent.json")
            logDirectory = userDirectory.appendingPathComponent("Library/Logs/ServerMonitor/InfrastructureAgent", isDirectory: true)
            defaultStatusURL = userDirectory.appendingPathComponent("Library/Application Support/ServerMonitor/infrastructure-agent-status.json")
        }
    }

    func start() {
        stateQueue.async {
            try? FileManager.default.createDirectory(at: self.logDirectory, withIntermediateDirectories: true)
            self.loadJobOwnership()
            self.reloadConfiguration(force: true)
            self.startNetworkMonitor()
            self.startMaintenanceTimer()
            self.writeStatus()
        }
    }

    private var ownershipURL: URL {
        configURL.deletingLastPathComponent().appendingPathComponent("scheduled-job-ownership.json")
    }

    private var scheduledJobLimit: Int { config?.maxScheduledJobsInFlight ?? 4 }
    private var scheduledSlotsHeld: Int {
        jobOwnership.values.reduce(0) { $0 + ($1.reservedSlots ?? 1) }
    }
    private var scheduledStartLimit: Int { config?.maxScheduledStartsPerMinute ?? 60 }
    private var startsURL: URL {
        ownershipURL.deletingLastPathComponent().appendingPathComponent("scheduled-job-starts.json")
    }

    private func recentStarts(now: Double) -> [Double] {
        scheduledStarts.filter { now - $0 < 60 }
    }

    private func loadScheduledStarts() throws {
        let fd = Darwin.open(startsURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return }
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              let bytes = try handle.read(upToCount: 8193), bytes.count <= 8192 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let starts = try decoder.decode([Double].self, from: bytes)
        guard starts.count <= 120, starts.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        scheduledStarts = starts
    }

    private func reserveScheduledStart() -> Bool {
        let now = Date().timeIntervalSince1970
        let recent = recentStarts(now: now)
        guard recent.count < scheduledStartLimit else { return false }
        do {
            let updated = recent + [now]
            try encoder.encode(updated).write(to: startsURL, options: .atomic)
            scheduledStarts = updated
            return true
        } catch {
            ownershipError = "Scheduled job start history could not be written"
            log("Scheduled job start history could not be written")
            writeStatus()
            return false
        }
    }

    private func loadJobOwnership() {
        let directory = ownershipURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let lockPath = directory.appendingPathComponent("scheduled-job-ownership.lock").path
            let handle = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard handle >= 0 else {
                ownershipError = "Scheduled job ownership lock unavailable"
                return
            }
            guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(handle)
                ownershipError = "Another supervisor holds scheduled job ownership"
                return
            }
            ownershipLock = handle
            do {
                let fd = Darwin.open(ownershipURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                if fd < 0 && errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
                guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? file.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                      let bytes = try file.read(upToCount: 131_073), bytes.count <= 131_072 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let saved = try decoder.decode([String: JobOwnership].self, from: bytes)
                guard saved.values.allSatisfy({ (1...32).contains($0.reservedSlots ?? 1) }) else {
                    let reason = "Scheduled job ownership has an invalid slot reservation"
                    ownershipError = reason
                    log(reason)
                    return
                }
                jobOwnership = saved
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                jobOwnership = [:]
            }
            try loadScheduledStarts()
        } catch {
            ownershipError = "Scheduled job ownership or start history could not be read"
        }
        if let ownershipError { log(ownershipError) }
    }

    private func persistJobOwnership(_ updated: [String: JobOwnership]) -> Bool {
        guard ownershipLock >= 0, ownershipError == nil else { return false }
        do {
            try encoder.encode(updated).write(to: ownershipURL, options: .atomic)
            jobOwnership = updated
            return true
        } catch {
            ownershipError = "Scheduled job ownership history could not be written"
            log(ownershipError ?? "Scheduled job admission unavailable")
            return false
        }
    }

    func shutdown() {
        stateQueue.async {
            guard !self.shuttingDown else { return }
            self.shuttingDown = true
            self.maintenanceTimer?.cancel()
            self.maintenanceTimer = nil
            self.pathMonitor.cancel()
            self.jobTimers.values.forEach { $0.cancel() }
            self.jobTimers.removeAll()
            self.pendingJobIDs.removeAll()
            self.jobTimerConfigs.removeAll()
            self.jobTimerTokens.removeAll()
            self.childRestarts.values.forEach { $0.work.cancel() }
            self.childRestarts.removeAll()
            for child in self.children.values where child.process.isRunning {
                child.process.terminate()
            }
            for process in self.activeJobProcesses.values where process.isRunning {
                if !ProcessRunner.signalOwnedGroup(process, signal: SIGTERM) { process.terminate() }
            }
            self.writeStatus()
            self.stateQueue.asyncAfter(deadline: .now() + .seconds(2)) {
                for child in self.children.values where child.process.isRunning {
                    Darwin.kill(child.process.processIdentifier, SIGKILL)
                }
                for process in self.activeJobProcesses.values where process.isRunning {
                    if !ProcessRunner.signalOwnedGroup(process, signal: SIGKILL) {
                        Darwin.kill(process.processIdentifier, SIGKILL)
                    }
                }
                Darwin.exit(EXIT_SUCCESS)
            }
        }
    }

    /// Explicit operator recovery hook. SIGUSR2 recycles only persistent
    /// children; scheduled work (including a long queue drain) is left alone.
    func restartPersistentChildren() {
        stateQueue.async {
            guard !self.shuttingDown else { return }
            self.log("operator requested persistent-child restart")
            for child in self.children.values where child.process.isRunning {
                self.recycleChild(child, reason: "operator request")
            }
            self.writeStatus()
        }
    }

    private func startMaintenanceTimer() {
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, !self.shuttingDown else { return }
            self.reloadConfiguration(force: false)
            self.detectNetworkChange()
            self.recycleUnresponsiveChildren()
            self.drainScheduledJobs()
            if Date().timeIntervalSince(self.lastHeartbeatAt) >= 30 { self.writeStatus() }
        }
        timer.resume()
        maintenanceTimer = timer
    }

    private func reloadConfiguration(force: Bool) {
        let modified = (try? FileManager.default.attributesOfItem(atPath: configURL.path)[.modificationDate]) as? Date
        guard force || modified != configModifiedAt else { return }
        configModifiedAt = modified

        do {
            let data = try Data(contentsOf: configURL)
            let decoded = try decoder.decode(AgentConfig.self, from: data)
            guard [1, 2].contains(decoded.schema) else {
                throw NSError(domain: "InfrastructureAgent", code: 78,
                              userInfo: [NSLocalizedDescriptionKey: "unsupported config schema \(decoded.schema)"])
            }
            try validate(decoded)
            let watchPathsChanged = config?.watchPaths != decoded.watchPaths
            config = decoded
            configError = nil
            if watchPathsChanged { networkFingerprint = fingerprint(decoded.watchPaths ?? []) }
            reconfigureManagedWork(decoded)
            log("configuration loaded")
            writeStatus()
        } catch {
            config = nil
            configError = error.localizedDescription
            stopManagedWork()
            log("configuration unavailable: \(error.localizedDescription)")
        }
    }

    private func validate(_ candidate: AgentConfig) throws {
        func invalid(_ detail: String) -> NSError {
            NSError(domain: "InfrastructureAgent", code: 78,
                    userInfo: [NSLocalizedDescriptionKey: detail])
        }
        let childIDs = candidate.persistentChildren.map(\.id)
        let jobIDs = candidate.scheduledJobs.map(\.id)
        guard Set(childIDs).count == childIDs.count else { throw invalid("duplicate persistent child id") }
        guard Set(jobIDs).count == jobIDs.count else { throw invalid("duplicate scheduled job id") }
        guard candidate.maxScheduledJobsInFlight.map({ (1...32).contains($0) }) ?? true else {
            throw invalid("maxScheduledJobsInFlight must be between 1 and 32")
        }
        guard candidate.maxScheduledStartsPerMinute.map({ (1...120).contains($0) }) ?? true else {
            throw invalid("maxScheduledStartsPerMinute must be between 1 and 120")
        }
        guard candidate.persistentChildren.allSatisfy({
            !$0.id.isEmpty && !$0.command.isEmpty && ($0.restartDelaySeconds ?? 10) >= 1
                && ($0.maxSilenceSeconds == nil || $0.maxSilenceSeconds! >= 10)
        }) else { throw invalid("invalid persistent child") }
        guard candidate.scheduledJobs.allSatisfy({
            let timeout = $0.timeoutSeconds ?? 300
            let scope = $0.completionScope
            return !$0.id.isEmpty && !$0.command.isEmpty && $0.intervalSeconds.isFinite && $0.intervalSeconds >= 1
                && timeout.isFinite && timeout > 0 && timeout < Double(Int.max / 1_000)
                && ($0.cpuLimitSeconds.map { (1...86_400).contains($0) } ?? true)
                && ($0.openFileLimit.map { (32...65_536).contains($0) } ?? true)
                && (1...(candidate.maxScheduledJobsInFlight ?? 4)).contains($0.scheduledSlotCost ?? 1)
                && scope != .legacyLocalGroup
                && (candidate.schema == 1 || scope != nil)
                && ($0.requiresCompletionReceipt == nil || scope == nil || $0.requiresCompletionReceipt == (scope == .receipt))
        }) else { throw invalid("invalid scheduled job") }
        if let statusFile = candidate.statusFile, statusFile.isEmpty {
            throw invalid("statusFile must not be empty")
        }
    }

    private func reconfigureManagedWork(_ newConfig: AgentConfig) {
        let desiredChildren = Dictionary(uniqueKeysWithValues: newConfig.persistentChildren.map { ($0.id, $0) })
        for id in Array(childRestarts.keys) where desiredChildren[id] == nil {
            childRestarts.removeValue(forKey: id)?.work.cancel()
        }
        for child in children.values {
            guard let desired = desiredChildren[child.config.id] else {
                recycleChild(child, reason: "removed from configuration")
                continue
            }
            if child.config.command == desired.command {
                // Policy changes do not need a new process or a second producer.
                child.config = desired
            } else {
                // Keep the old handle until actual exit. Never start a replacement
                // while the previous owner may still hold its listener or work.
                recycleChild(child, reason: "command changed")
            }
        }
        for child in newConfig.persistentChildren where children[child.id] == nil && childRestarts[child.id] == nil {
            startChild(child)
        }

        let desiredJobs = Dictionary(uniqueKeysWithValues: newConfig.scheduledJobs.map { ($0.id, $0) })
        pendingJobIDs.removeAll { jobTimerConfigs[$0] != desiredJobs[$0] }
        for id in Array(jobTimers.keys) where jobTimerConfigs[id] != desiredJobs[id] {
            jobTimers.removeValue(forKey: id)?.cancel()
            jobTimerConfigs.removeValue(forKey: id)
            jobTimerTokens.removeValue(forKey: id)
        }
        for job in newConfig.scheduledJobs where jobTimers[job.id] == nil { startTimer(for: job) }
    }

    private func stopManagedWork() {
        jobTimers.values.forEach { $0.cancel() }
        jobTimers.removeAll()
        pendingJobIDs.removeAll()
        jobTimerConfigs.removeAll()
        jobTimerTokens.removeAll()
        childRestarts.values.forEach { $0.work.cancel() }
        childRestarts.removeAll()
        // In-flight scheduled work retains its admission fence and normal timeout.
        for child in children.values {
            recycleChild(child, reason: "configuration unavailable")
        }
    }

    private func startChild(_ childConfig: ManagedChildConfig) {
        guard !shuttingDown else { return }
        // A delayed restart from an older configuration can fire after a new
        // instance with the same ID is already running. Treat that as a no-op;
        // scheduling another retry here would create an endless restart-timer
        // chain and falsely report exit 127 for a healthy child.
        guard children[childConfig.id] == nil, childRestarts[childConfig.id] == nil else { return }
        guard let command = resolvedCommand(childConfig.command) else {
            childLastExit[childConfig.id] = 127
            writeStatus()
            scheduleChildRestart(childConfig)
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.environment = childEnvironment()
        let logURL = childLogURL(id: childConfig.id)
        let handle = openLog(at: logURL)
        process.standardOutput = handle
        process.standardError = handle
        process.terminationHandler = { [weak self, weak process] finished in
            guard let self, let process else { return }
            self.stateQueue.async {
                guard self.children[childConfig.id]?.process === process else { return }
                self.children.removeValue(forKey: childConfig.id)
                self.terminatingChildPIDs.removeValue(forKey: childConfig.id)
                try? handle.close()
                self.childLastExit[childConfig.id] = finished.terminationStatus
                self.log("child \(childConfig.id) exited \(finished.terminationStatus)")
                self.writeStatus()
                if let desired = self.config?.persistentChildren.first(where: { $0.id == childConfig.id }) {
                    self.scheduleChildRestart(desired)
                }
            }
        }
        do {
            try process.run()
            // A running replacement supersedes any historical launch failure.
            // Keeping the old nonzero code beside running=true makes healthy
            // supervision look degraded to status consumers.
            childLastExit.removeValue(forKey: childConfig.id)
            children[childConfig.id] = RunningChild(
                config: childConfig, process: process, logHandle: handle, logURL: logURL
            )
            log("child \(childConfig.id) started pid=\(process.processIdentifier)")
            writeStatus()
        } catch {
            childLastExit[childConfig.id] = 127
            try? handle.close()
            log("child \(childConfig.id) failed to start: \(error.localizedDescription)")
            writeStatus()
            scheduleChildRestart(childConfig)
        }
    }

    private func scheduleChildRestart(_ childConfig: ManagedChildConfig) {
        guard !shuttingDown,
              config?.persistentChildren.contains(where: { $0.id == childConfig.id }) == true,
              childRestarts[childConfig.id] == nil else { return }
        let delay = max(1, childConfig.restartDelaySeconds ?? 10)
        let token = UUID()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.shuttingDown,
                  self.childRestarts[childConfig.id]?.token == token,
                  let current = self.config?.persistentChildren.first(where: { $0.id == childConfig.id }) else {
                return
            }
            self.childRestarts.removeValue(forKey: childConfig.id)
            self.startChild(current)
        }
        childRestarts[childConfig.id] = PendingRestart(token: token, work: work)
        stateQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startTimer(for job: ScheduledJobConfig) {
        guard job.intervalSeconds >= 1 else {
            jobLastExit[job.id] = 78
            jobLastLaunchSkipped.removeValue(forKey: job.id)
            jobTimedOut.remove(job.id)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        let token = UUID()
        let initial = job.runAtStart == false ? job.intervalSeconds : 1
        timer.schedule(deadline: .now() + initial,
                       repeating: job.intervalSeconds,
                       leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, self.jobTimerTokens[job.id] == token else { return }
            guard !self.activeJobIDs.contains(job.id), !self.pendingJobIDs.contains(job.id) else { return }
            self.pendingJobIDs.append(job.id)
            self.drainScheduledJobs()
        }
        timer.resume()
        jobTimers[job.id] = timer
        jobTimerConfigs[job.id] = job
        jobTimerTokens[job.id] = token
    }

    private func drainScheduledJobs() {
        guard !shuttingDown, ownershipError == nil else { return }
        for id in pendingJobIDs {
            guard activeJobIDs.count < scheduledJobLimit,
                  recentStarts(now: Date().timeIntervalSince1970).count < scheduledStartLimit else { break }
            guard let job = jobTimerConfigs[id] else { continue }
            if let hold = jobOwnership[id], job.acknowledgeUncertainRun != hold.runID {
                pendingJobIDs.removeAll { $0 == id }
                continue
            }
            let launchLease: InteractiveReadLease?
            if job.deferWhileInteractiveReads == true {
                guard let lease = InteractiveReadLease.acquire(exclusive: true) else { continue }
                launchLease = lease
            } else {
                launchLease = nil
            }
            if (job.scheduledSlotCost ?? 1) > availableSlots(replacing: id) {
                let otherUnresolvedSlots = jobOwnership.filter { $0.key != id && !activeJobIDs.contains($0.key) }
                    .values.reduce(0) { $0 + ($1.reservedSlots ?? 1) }
                if (job.scheduledSlotCost ?? 1) <= scheduledJobLimit - otherUnresolvedSlots {
                    // Active runs can free enough capacity for this oldest request.
                    // Do not let another lighter request consume those freed slots.
                    break
                }
                continue
            }
            run(job, launchLease: launchLease)
        }
    }

    private func availableSlots(replacing id: String) -> Int {
        let previousSlots = jobOwnership[id].map { $0.reservedSlots ?? 1 } ?? 0
        return scheduledJobLimit - (scheduledSlotsHeld - previousSlots)
    }

    private func run(_ job: ScheduledJobConfig, launchLease: InteractiveReadLease?) {
        guard !shuttingDown, config?.scheduledJobs.contains(job) == true else { return }
        guard ownershipError == nil else { return }
        guard !activeJobIDs.contains(job.id) else {
            log("job \(job.id) skipped because its previous run is still active")
            return
        }
        guard activeJobIDs.count < scheduledJobLimit else { return }
        if let previous = jobOwnership[job.id] {
            guard job.acknowledgeUncertainRun == previous.runID else {
                pendingJobIDs.removeAll { $0 == job.id }
                return
            }
        }
        let slotCost = job.scheduledSlotCost ?? 1
        guard slotCost <= availableSlots(replacing: job.id) else { return }
        guard let agent = Bundle.main.executableURL?.path, let command = resolvedCommand(job.command) else {
            pendingJobIDs.removeAll { $0 == job.id }
            jobLastRun[job.id] = ISO8601DateFormatter().string(from: Date())
            jobLastExit[job.id] = 127
            jobLastLaunchSkipped[job.id] = true
            jobTimedOut.remove(job.id)
            jobLastCompletionScope.removeValue(forKey: job.id)
            writeStatus()
            return
        }
        guard reserveScheduledStart() else { return }
        pendingJobIDs.removeAll { $0 == job.id }
        var admitted = jobOwnership
        let timeout = job.timeoutSeconds ?? 300
        let deadline = DispatchTime.now() + .milliseconds(max(1, Int(timeout * 1_000)))
        let completionScope = job.effectiveCompletionScope
        let run = JobOwnership(runID: UUID(), startedAt: ISO8601DateFormatter().string(from: Date()),
                               reservedSlots: slotCost, completionScope: completionScope)
        admitted[job.id] = run
        guard persistJobOwnership(admitted) else { writeStatus(); return }
        activeJobIDs.insert(job.id)
        activeJobConfigs[job.id] = job
        writeStatus()
        workQueue.async { [weak self] in
            defer { launchLease?.release() }
            guard let self else { return }
            let launch = [
                agent, "--run-owned-job",
                String(job.cpuLimitSeconds ?? 0), String(job.openFileLimit ?? 0)
            ] + command
            let requiresReceipt = completionScope == .receipt
            let result = ProcessRunner.run(
                launch,
                timeout: timeout,
                includeStandardError: !requiresReceipt,
                maxOutputBytes: requiresReceipt ? 8193 : 1_048_576,
                processStarted: { process in
                    launchLease?.release()
                    self.stateQueue.sync {
                        if self.shuttingDown {
                            if !ProcessRunner.signalOwnedGroup(process, signal: SIGTERM) { process.terminate() }
                        } else {
                            self.activeJobProcesses[job.id] = process
                        }
                    }
                },
                ownsProcessGroup: true,
                environmentOverrides: ["SERVER_MONITOR_JOB_RUN_ID": run.runID.uuidString],
                admittedDeadline: deadline
            )
            let completionConfirmed = !requiresReceipt ||
                (result.outputComplete && ScheduledJobCompletion.confirms(result.data, runID: run.runID))
            self.stateQueue.async {
                self.activeJobIDs.remove(job.id)
                self.activeJobConfigs.removeValue(forKey: job.id)
                self.activeJobProcesses.removeValue(forKey: job.id)
                self.jobLastRun[job.id] = ISO8601DateFormatter().string(from: Date())
                self.jobLastExit[job.id] = result.definitelyNotLaunched ? nil : result.status
                self.jobLastLaunchSkipped[job.id] = result.definitelyNotLaunched
                self.jobLastCompletionScope.removeValue(forKey: job.id)
                if self.jobOwnership[job.id]?.runID == run.runID {
                    var updated = self.jobOwnership
                    if result.definitelyNotLaunched {
                        updated.removeValue(forKey: job.id)
                    } else if result.timedOut {
                        updated[job.id]?.terminationReason = "Job exceeded its deadline"
                    } else if result.localGroupMayRemain {
                        updated[job.id]?.terminationReason = "Local process group may still contain live processes"
                    } else if result.terminatedBySignal {
                        updated[job.id]?.terminationReason = "Job leader exited after receiving a signal"
                    } else if self.shuttingDown || result.status < 0 {
                        updated[job.id]?.terminationReason = "Supervisor did not establish normal job completion"
                    } else if !completionConfirmed {
                        updated[job.id]?.terminationReason = "Job did not return completion evidence for this run"
                    } else if completionScope == .localGroup && !result.outputReachedEOF {
                        updated[job.id]?.terminationReason = "Job output stayed open after the group leader finished"
                    } else {
                        updated.removeValue(forKey: job.id)
                    }
                    if self.persistJobOwnership(updated), updated[job.id] == nil, !result.definitelyNotLaunched {
                        self.jobLastCompletionScope[job.id] = completionScope
                    }
                }
                if result.timedOut { self.jobTimedOut.insert(job.id) } else { self.jobTimedOut.remove(job.id) }
                let outcome = result.definitelyNotLaunched ? "did not launch" : "returned status \(result.status)"
                self.log("job \(job.id) \(outcome)\(result.timedOut ? " (timeout)" : "")")
                self.writeStatus()
                self.drainScheduledJobs()
            }
        }
    }

    private func detectNetworkChange() {
        guard let paths = config?.watchPaths, !paths.isEmpty else { return }
        let current = fingerprint(paths)
        defer { networkFingerprint = current }
        guard let previous = networkFingerprint, current != previous else { return }
        signalNetworkAwareChildren(reason: "watched network configuration changed")
    }

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            self.stateQueue.async {
                guard !self.shuttingDown else { return }
                if !self.receivedInitialNetworkPath {
                    self.receivedInitialNetworkPath = true
                    return
                }
                guard self.config?.watchNetworkChanges == true else { return }
                self.signalNetworkAwareChildren(reason: "system network path changed")
            }
        }
        pathMonitor.start(queue: networkMonitorQueue)
    }

    private func signalNetworkAwareChildren(reason: String) {
        log(reason)
        for child in children.values {
            guard let name = child.config.networkChangeSignal,
                  let signal = signalNumber(name), child.process.isRunning,
                  terminatingChildPIDs[child.config.id] == nil else { continue }
            Darwin.kill(child.process.processIdentifier, signal)
        }
    }

    private func recycleUnresponsiveChildren() {
        let now = Date()
        for child in children.values {
            guard child.process.isRunning,
                  let limit = child.config.maxSilenceSeconds,
                  terminatingChildPIDs[child.config.id] != child.process.processIdentifier else { continue }
            let silence = now.timeIntervalSince(lastOutputAt(for: child))
            guard silence > limit else { continue }
            recycleChild(child, reason: "silent for \(Int(silence))s (limit \(Int(limit))s)")
        }
    }

    private func recycleChild(_ child: RunningChild, reason: String) {
        let process = child.process
        let pid = process.processIdentifier
        guard process.isRunning, terminatingChildPIDs[child.config.id] != pid else { return }
        terminatingChildPIDs[child.config.id] = pid
        log("child \(child.config.id) recycling pid=\(pid): \(reason)")
        process.terminate()
        writeStatus()
        stateQueue.asyncAfter(deadline: .now() + .seconds(5)) { [weak self, weak process] in
            guard let self, let process, process.isRunning,
                  self.children[child.config.id]?.process === process,
                  self.terminatingChildPIDs[child.config.id] == pid else { return }
            self.log("child \(child.config.id) ignored SIGTERM for 5s; sending SIGKILL pid=\(pid)")
            Darwin.kill(pid, SIGKILL)
            self.writeStatus()
        }
    }

    private func lastOutputAt(for child: RunningChild) -> Date {
        let attributes = try? FileManager.default.attributesOfItem(atPath: child.logURL.path)
        let modified = attributes?[.modificationDate] as? Date ?? .distantPast
        return max(child.startedAt, modified)
    }

    private func fingerprint(_ paths: [String]) -> String {
        paths.map { raw in
            let path = (raw as NSString).expandingTildeInPath
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = attributes?[.size] as? NSNumber ?? 0
            return "\(path)|\(date)|\(size)"
        }.joined(separator: "\n")
    }

    private func writeStatus() {
        let desiredChildren = config?.persistentChildren ?? []
        let desiredChildIDs = Set(desiredChildren.map(\.id))
        let stoppingChildren = children.values.map(\.config).filter { !desiredChildIDs.contains($0.id) }.sorted { $0.id < $1.id }
        let childReports = (desiredChildren + stoppingChildren).map { item in
            let child = children[item.id]
            let process = child?.process
            let running = process?.isRunning == true
            let silence = child.map { max(0, Int(Date().timeIntervalSince(lastOutputAt(for: $0)))) }
            let responsive = running && item.maxSilenceSeconds.map { Double(silence ?? 0) <= $0 } != false
            return ChildStatus(id: item.id, running: running, responsive: responsive,
                               pid: running ? process?.processIdentifier : nil,
                               silenceSeconds: silence,
                               lastExitStatus: childLastExit[item.id])
        }
        let desiredJobs = config?.scheduledJobs ?? []
        let desiredJobIDs = Set(desiredJobs.map(\.id))
        let drainingJobs = activeJobConfigs.values.filter { !desiredJobIDs.contains($0.id) }.sorted { $0.id < $1.id }
        let startsInWindow = recentStarts(now: Date().timeIntervalSince1970).count
        let slotsHeld = scheduledSlotsHeld
        let jobReports = (desiredJobs + drainingJobs).map { item in
            JobStatus(id: item.id, intervalSeconds: item.intervalSeconds,
                      running: activeJobIDs.contains(item.id),
                      lastRunAt: jobLastRun[item.id], lastExitStatus: jobLastExit[item.id],
                      timedOut: jobTimedOut.contains(item.id),
                      lastLaunchSkipped: jobLastLaunchSkipped[item.id],
                      runID: jobOwnership[item.id]?.runID,
                      terminationUncertain: jobOwnership[item.id] != nil && !activeJobIDs.contains(item.id),
                      terminationReason: activeJobIDs.contains(item.id) ? nil : jobOwnership[item.id].map {
                          $0.terminationReason ?? "The supervisor has no recorded completion for this run"
                      },
                      admissionError: ownershipError ?? (
                          jobOwnership[item.id] == nil && (item.scheduledSlotCost ?? 1) > scheduledJobLimit - slotsHeld
                          ? "Scheduled job capacity is held by active or unresolved runs"
                          : (jobOwnership[item.id] == nil && startsInWindow >= scheduledStartLimit
                             ? "Scheduled job start budget is exhausted" : nil)
                      ),
                      waitingForAdmission: pendingJobIDs.contains(item.id),
                      scheduledSlotCost: item.scheduledSlotCost ?? 1,
                      completionScope: item.effectiveCompletionScope, lastCompletionScope: jobLastCompletionScope[item.id])
        }
        let removedJobs = jobOwnership.filter { !desiredJobIDs.contains($0.key) }
        let report = AgentStatus(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            configLoaded: config != nil,
            configError: configError,
            children: childReports,
            scheduledJobs: jobReports,
            scheduledJobLimit: scheduledJobLimit,
            scheduledJobSlotsHeld: slotsHeld,
            scheduledStartLimit: scheduledStartLimit,
            scheduledStartsInWindow: startsInWindow,
            removedJobHolds: removedJobs.mapValues(\.runID),
            removedJobOwnership: removedJobs
        )
        let destination = config?.statusFile.map(expandedURL) ?? defaultStatusURL
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(report)
            try data.write(to: destination, options: .atomic)
            lastHeartbeatAt = Date()
        } catch {
            log("status write failed: \(error.localizedDescription)")
        }
    }

    private func resolvedCommand(_ argv: [String]) -> [String]? {
        guard let first = argv.first else { return nil }
        let expanded = (first as NSString).expandingTildeInPath
        let executable: String?
        if expanded.contains("/") {
            executable = FileManager.default.isExecutableFile(atPath: expanded) ? expanded : nil
        } else {
            executable = childEnvironment()["PATH"]?.split(separator: ":").lazy
                .map { String($0) + "/" + expanded }
                .first { FileManager.default.isExecutableFile(atPath: $0) }
        }
        guard let executable else { return nil }
        return [executable] + Array(argv.dropFirst())
    }

    private func childEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return environment
    }

    private func childLogURL(id: String) -> URL {
        let safeID = id.replacingOccurrences(of: "/", with: "-")
        return logDirectory.appendingPathComponent("\(safeID).log")
    }

    private func openLog(at url: URL) -> FileHandle {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = FileHandle(forWritingAtPath: url.path) ?? FileHandle.nullDevice
        _ = try? handle.seekToEnd()
        return handle
    }

    private func expandedURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    private func signalNumber(_ name: String) -> Int32? {
        switch name.uppercased() {
        case "HUP", "SIGHUP": return SIGHUP
        case "USR1", "SIGUSR1": return SIGUSR1
        case "USR2", "SIGUSR2": return SIGUSR2
        default: return nil
        }
    }

    private func log(_ message: String) {
        logLock.lock()
        defer { logLock.unlock() }
        let url = logDirectory.appendingPathComponent("agent.log")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: url.path) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}

// Establish the group in the child before executing any configured job code.
// The exec keeps the same PID, so the supervisor can identify the leader.
if CommandLine.arguments.dropFirst().first == "--run-owned-job" {
    let launch = CommandLine.arguments
    guard launch.count >= 5,
          let cpu = UInt64(launch[2]), cpu <= 86_400,
          let files = UInt64(launch[3]), files == 0 || (32...65_536).contains(files) else { Darwin.exit(126) }
    let command = Array(launch.dropFirst(4))
    guard let executable = command.first, executable.hasPrefix("/") else { Darwin.exit(127) }
    guard getpgrp() == getpid() || setpgid(0, 0) == 0 else { Darwin.exit(126) }
    signal(SIGTERM, SIG_DFL)
    signal(SIGINT, SIG_DFL)
    signal(SIGUSR2, SIG_DFL)
    guard applyJobLimit(RLIMIT_CPU, cpu), applyJobLimit(RLIMIT_NOFILE, files) else {
        fputs("Scheduled job resource limits could not be applied\n", stderr)
        Darwin.exit(126)
    }
    let arguments = command.map { strdup($0) }
    guard arguments.allSatisfy({ $0 != nil }) else { Darwin.exit(126) }
    var argv = arguments + [nil]
    argv.withUnsafeMutableBufferPointer { buffer in
        _ = execv(executable, buffer.baseAddress!)
    }
    Darwin.exit(127)
}

private func applyJobLimit(_ resource: Int32, _ requested: UInt64) -> Bool {
    if requested == 0 { return true }
    var limit = rlimit(rlim_cur: 0, rlim_max: 0)
    guard getrlimit(resource, &limit) == 0 else { return false }
    limit.rlim_max = min(limit.rlim_max, requested)
    limit.rlim_cur = min(limit.rlim_cur, limit.rlim_max)
    return setrlimit(resource, &limit) == 0
}

// Infrastructure work must remain subordinate to interactive use. Descendant
// processes inherit this priority, so every supervised child and scheduled job
// starts at the same low CPU priority without wrapper commands in private config.
_ = setpriority(PRIO_PROCESS, 0, 19)

private let supervisor = InfrastructureSupervisor()
supervisor.start()

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
signal(SIGUSR2, SIG_IGN)
let terminationSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminationSource.setEventHandler { supervisor.shutdown() }
terminationSource.resume()
let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
interruptSource.setEventHandler { supervisor.shutdown() }
interruptSource.resume()
let restartChildrenSource = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
restartChildrenSource.setEventHandler { supervisor.restartPersistentChildren() }
restartChildrenSource.resume()

dispatchMain()
