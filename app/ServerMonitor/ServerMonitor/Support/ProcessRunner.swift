import Darwin
import Foundation

final class InteractiveReadLease: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    private init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    static func acquire(exclusive: Bool = false) -> InteractiveReadLease? {
        let root: URL
        if let path = ProcessInfo.processInfo.environment["SERVERMONITOR_INFRASTRUCTURE_ROOT"] {
            guard (path as NSString).isAbsolutePath else { return nil }
            root = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/server-monitor")
        }
        let path = root.appendingPathComponent("interactive-read.lock").path
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), (info.st_mode & 0o077) == 0,
              flock(descriptor, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            return nil
        }
        return InteractiveReadLease(descriptor)
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

private final class ProcessExitSignal: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var timestamp: DispatchTime?

    func signal() {
        lock.lock()
        timestamp = .now()
        lock.unlock()
        semaphore.signal()
    }

    func observed(by deadline: DispatchTime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return timestamp.map { $0 <= deadline } ?? false
    }
}

struct ProcessRunResult {
    let status: Int32
    let data: Data
    let timedOut: Bool
    var terminatedBySignal = false
    var localGroupMayRemain = false
    var outputComplete = false
    var outputReachedEOF = false
    var definitelyNotLaunched = false

    var succeeded: Bool { !timedOut && status == 0 }

    var output: String {
        String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func failureSummary(maxLength: Int = 180) -> String? {
        guard !succeeded else { return nil }
        if timedOut { return "timed out" }
        let firstLine = output
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let message = firstLine?.isEmpty == false
            ? firstLine!
            : "exited with status \(status)"
        guard message.count > maxLength else { return message }
        return String(message.prefix(maxLength - 1)) + "…"
    }
}

enum SnapshotFreshness {
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let fallbackFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func age(of timestamp: String, now: Date = Date(), rejectFuture: Bool = false) -> TimeInterval? {
        guard let date = formatter.date(from: timestamp) ?? fallbackFormatter.date(from: timestamp) else {
            return nil
        }
        let age = now.timeIntervalSince(date)
        return rejectFuture && age < 0 ? nil : max(0, age)
    }

    static func fileAge(path: String, now: Date = Date()) -> TimeInterval? {
        let expanded = (path as NSString).expandingTildeInPath
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: expanded),
              let modified = attributes[.modificationDate] as? Date else {
            return nil
        }
        return max(0, now.timeIntervalSince(modified))
    }

    static func staleReason(
        timestamp: String?,
        filePath: String?,
        maxAge: TimeInterval,
        label: String,
        now: Date = Date()
    ) -> String? {
        let observedAge = timestamp.flatMap { age(of: $0, now: now) }
            ?? filePath.flatMap { fileAge(path: $0, now: now) }
        guard let observedAge else { return "\(label) timestamp unavailable" }
        guard observedAge > maxAge else { return nil }
        return "\(label) stale (\(Int(observedAge))s old)"
    }
}

/// Runs a configured argv directly with a deadline. Callers decide whether stderr
/// should be captured; no implicit shell is involved, so configuration values are
/// never re-parsed as shell source. A temporary output file avoids pipe backpressure
/// if a child produces more output than expected.
enum ProcessRunner {
    private static let fallbackPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    static func run(
        _ argv: [String],
        timeout: TimeInterval = 30,
        includeStandardError: Bool = true,
        maxOutputBytes: Int = 1_048_576,
        currentDirectory: URL? = nil,
        processStarted: ((Process) -> Void)? = nil,
        shouldCancel: (() -> Bool)? = nil,
        ownsProcessGroup: Bool = false,
        environmentOverrides: [String: String] = [:],
        admittedDeadline: DispatchTime? = nil
    ) -> ProcessRunResult {
        guard let command = argv.first, !command.isEmpty else {
            return failure("empty command")
        }
        guard timeout.isFinite, timeout > 0, timeout < Double(Int.max / 1_000), maxOutputBytes >= 0 else {
            return failure("invalid process limits")
        }
        let deadline = admittedDeadline ?? (DispatchTime.now() + .milliseconds(max(1, Int(timeout * 1_000))))
        if DispatchTime.now() >= deadline {
            return ProcessRunResult(status: -1, data: Data(), timedOut: true, definitelyNotLaunched: true)
        }

        var environment = ProcessInfo.processInfo.environment
        if environment["PATH"]?.isEmpty != false {
            environment["PATH"] = fallbackPath
        } else if let path = environment["PATH"], !path.contains("/opt/homebrew/bin") {
            environment["PATH"] = path + ":" + fallbackPath
        }

        guard let executable = resolve(command, path: environment["PATH"] ?? fallbackPath) else {
            return failure("executable not found: \(command)")
        }

        let output = Pipe()
        let reader = output.fileHandleForReading
        let writer = output.fileHandleForWriting
        let descriptor = reader.fileDescriptor
        defer { try? reader.close(); try? writer.close() }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            return failure("unable to configure process output pipe")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(argv.dropFirst())
        process.environment = environment.merging(environmentOverrides) { _, override in override }
        process.currentDirectoryURL = currentDirectory
        process.standardOutput = output
        if includeStandardError { process.standardError = output }
        else { process.standardError = FileHandle.nullDevice }

        let exitSignal = ProcessExitSignal()
        let terminated = exitSignal.semaphore
        process.terminationHandler = { _ in exitSignal.signal() }

        do {
            if shouldCancel?() == true {
                return failure("cancelled")
            }
            if DispatchTime.now() >= deadline {
                return ProcessRunResult(status: -1, data: Data(), timedOut: true, definitelyNotLaunched: true)
            }
            try process.run()
            try? writer.close()
            processStarted?(process)
        } catch {
            return failure("spawn failed: \(error.localizedDescription)", definitelyNotLaunched: false)
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var outputEnded = false
        var outputComplete = false
        var outputReachedEOF = false
        var truncated = false
        func drainOutput() {
            guard !outputEnded else { return }
            // Limit each drain so a noisy process cannot postpone its deadline.
            for _ in 0..<4 {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                if count == 0 {
                    outputReachedEOF = true
                    outputComplete = !truncated
                    outputEnded = true
                    return
                }
                if count < 0 {
                    if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { outputEnded = true }
                    return
                }
                let retained = min(count, max(0, maxOutputBytes - data.count))
                data.append(contentsOf: buffer.prefix(retained))
                if retained < count { truncated = true }
            }
        }

        func waitForExit(until deadline: DispatchTime, cancellable: Bool) -> Bool {
            repeat {
                drainOutput()
                let wake = min(deadline, .now() + .milliseconds(25))
                if outputEnded {
                    if terminated.wait(timeout: wake) == .success { return true }
                } else {
                    if terminated.wait(timeout: .now()) == .success { return true }
                    var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                    let remaining = wake.uptimeNanoseconds > DispatchTime.now().uptimeNanoseconds ? 25 : 0
                    _ = Darwin.poll(&event, 1, Int32(remaining))
                }
            } while DispatchTime.now() < deadline && (!cancellable || shouldCancel?() != true)
            return terminated.wait(timeout: .now()) == .success
        }

        let exited = waitForExit(until: deadline, cancellable: true)
        var timedOut = !exited || !exitSignal.observed(by: deadline)
        if timedOut && process.isRunning {
            if !ownsProcessGroup || !signalOwnedGroup(process, signal: SIGTERM) {
                process.terminate()
            }
            if !waitForExit(until: .now() + .seconds(2), cancellable: false) {
                if !ownsProcessGroup || !signalOwnedGroup(process, signal: SIGKILL) {
                    if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                }
                _ = waitForExit(until: .now() + .seconds(2), cancellable: false)
            }
        }

        drainOutput()

        if process.isRunning {
            timedOut = true
            return ProcessRunResult(status: -1, data: data, timedOut: true)
        }
        return ProcessRunResult(
            status: process.terminationStatus, data: data, timedOut: timedOut,
            terminatedBySignal: process.terminationReason == .uncaughtSignal,
            localGroupMayRemain: ownsProcessGroup && groupMayRemain(process.processIdentifier),
            outputComplete: outputComplete, outputReachedEOF: outputReachedEOF
        )
    }

    /// Only signal the group while its original leader is still owned and alive.
    static func signalOwnedGroup(_ process: Process, signal: Int32) -> Bool {
        let pid = process.processIdentifier
        guard pid > 1, process.isRunning, getpgid(pid) == pid else { return false }
        return Darwin.kill(-pid, signal) == 0
    }

    private static func groupMayRemain(_ pid: Int32) -> Bool {
        guard pid > 1 else { return true }
        if Darwin.kill(-pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    private static func resolve(_ command: String, path: String) -> String? {
        let expanded = (command as NSString).expandingTildeInPath
        if expanded.contains("/") {
            return FileManager.default.isExecutableFile(atPath: expanded) ? expanded : nil
        }
        for directory in path.split(separator: ":", omittingEmptySubsequences: true) {
            let candidate = String(directory) + "/" + expanded
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static func failure(_ message: String, definitelyNotLaunched: Bool = true) -> ProcessRunResult {
        ProcessRunResult(status: 127, data: Data(message.utf8), timedOut: false,
                         definitelyNotLaunched: definitelyNotLaunched)
    }
}
