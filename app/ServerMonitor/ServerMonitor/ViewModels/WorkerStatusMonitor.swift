import Foundation
import SwiftUI

/// Optional local "worker node" the menu bar can start/stop and watch.
///
/// What the worker actually *is* (which directory, which launch script, which
/// pid/log files) is machine-specific and deliberately NOT stored in this
/// open-source repo. It is read at runtime from an untracked local config at
/// `~/.config/server-monitor/worker.json` (see `config/worker.example.json`
/// for the schema). With no config present, the panel reports "not configured"
/// and the controls stay hidden — the app stays generic.
struct WorkerConfig: Codable {
    var repoDir: String      // working directory the launch script runs in
    var script: String       // launch script, e.g. "run.sh"
    var arg: String          // argument passed to the script, e.g. "local"
    var pidPath: String      // file holding the running node's PID
    var logPath: String      // log to tail for the throughput line
    var ratePattern: String  // regex for the throughput substring, e.g. "Rate: [0-9,]+/s"

    static func load() -> WorkerConfig? {
        let path = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".config/server-monitor/worker.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(WorkerConfig.self, from: data)
    }
}

@MainActor
final class WorkerStatusMonitor: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var rate: String?
    @Published private(set) var busy = false
    let configured: Bool

    private let config: WorkerConfig?
    private let pollInterval: TimeInterval
    private var timer: Timer?

    init(pollInterval: TimeInterval = 5) {
        self.pollInterval = pollInterval
        self.config = WorkerConfig.load()
        self.configured = (config != nil)
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    deinit { timer?.invalidate() }

    func refresh() {
        guard config != nil else { running = false; return }
        running = isRunning()
        if busy { return }                       // keep the "working…" label until the action finishes
        rate = running ? lastRate() : nil
    }

    var headline: String {
        if !configured { return "not configured" }
        if busy { return "working…" }
        return running ? "Running" : "Stopped"
    }

    var headlineColor: Color {
        if !configured { return .secondary }
        if busy { return .orange }
        return running ? .green : .secondary
    }

    private func isRunning() -> Bool {
        guard let c = config,
              let raw = try? String(contentsOfFile: c.pidPath, encoding: .utf8),
              let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return kill(pid, 0) == 0                  // signal 0 = "does this pid exist?"
    }

    /// The log is progress-spam; read its tail and pull the latest throughput line.
    private func lastRate() -> String? {
        guard let c = config, let fh = FileHandle(forReadingAtPath: c.logPath) else { return nil }
        defer { try? fh.close() }
        guard let end = try? fh.seekToEnd() else { return nil }
        let chunk: UInt64 = 4096
        try? fh.seek(toOffset: end > chunk ? end - chunk : 0)
        guard let data = try? fh.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        for line in lines.reversed() {
            if let r = line.range(of: c.ratePattern, options: .regularExpression) {
                return String(line[r])
            }
        }
        return nil
    }

    func start() { run("start") }
    func stop()  { run("stop") }

    private func run(_ action: String) {
        guard let c = config, !busy else { return }
        busy = true
        Task.detached {
            let directory = URL(fileURLWithPath: c.repoDir)
            let script = directory.appendingPathComponent(c.script).path
            _ = ProcessRunner.run([script, action, c.arg], timeout: 60,
                                  includeStandardError: true, currentDirectory: directory)
            await MainActor.run {
                self.busy = false
                self.refresh()
            }
        }
    }
}

// MARK: - Transfers panel
//
// Generic, config-driven file-transfer monitor. WHAT it watches — which command
// prints the queue JSON, and which machines to poll — is machine-specific and
// lives in untracked ~/.config/server-monitor/transfers.json (schema in
// config/transfers.example.json). With no config the panel is inert. This
// open-source code only runs the configured command(s), decodes raw-byte queue
// JSON, and computes %/ETA for display — no host names or tool specifics here.

struct TransfersSource: Codable {
    var label: String          // machine label shown on each row, e.g. "this Mac"
    var statusFile: String?    // preferred local source: atomically-written queue JSON
    var command: [String]?     // bounded argv fallback, primarily for remote sources
    var retryFailedCommand: [String]? // explicit argv with {id}; absent keeps queue read-only
    var healthFile: String?    // optional scheduler/producer heartbeat file
    var maxHealthAgeSeconds: Double?
    var maxActiveSnapshotAgeSeconds: Double?
    /// Optional V1 delivery-receipt source. It is separate from the legacy
    /// queue snapshot so older producers retain their exact schema and UI.
    var receiptFile: String?
    var receiptCommand: [String]?

    var hasReceiptSource: Bool {
        (receiptFile?.isEmpty == false) || (receiptCommand?.isEmpty == false)
    }
}

/// Receipt files are data-only inputs. Read at most 256 KiB plus one sentinel
/// byte, so an oversized or unreadable configured file is unavailable before
/// JSON parsing and never allocates the entire file. Command sources continue
/// through ProcessRunner, which already bounds captured output.
enum ReceiptFileReader {
    static let maximumBytes = 256 * 1024

    static func read(url: URL, maximumBytes: Int = maximumBytes) -> Data? {
        guard maximumBytes >= 0, maximumBytes < Int.max,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return bounded(maximumBytes: maximumBytes) { count in
            try handle.read(upToCount: count) ?? Data()
        }
    }

    /// Callback seam for focused tests: the production reader asks for only
    /// `maximumBytes + 1`, then rejects rather than parses an oversize input.
    static func bounded(maximumBytes: Int, read: (Int) throws -> Data) -> Data? {
        guard maximumBytes >= 0, maximumBytes < Int.max,
              let data = try? read(maximumBytes + 1), data.count <= maximumBytes else { return nil }
        return data
    }
}

/// Optional reader for the transfer tool's JSON-lines history log, surfaced in
/// the Transfer History window (distinct from the live queue above). `command`
/// is argv that prints one record per line (executed directly with a deadline); it lives
/// under the optional "history" key in transfers.json. With it absent the
/// window says "not configured" — no host names or tool specifics in this repo.
struct TransfersHistorySource: Codable {
    var command: [String]
    var clearCommand: [String]?   // optional argv that prunes the history log; enables the Clean button
}

struct TransfersConfig: Codable {
    var sources: [TransfersSource]
    var pollSeconds: Double?
    var timeoutSeconds: Double?
    var history: TransfersHistorySource?

    static func load() -> TransfersConfig? {
        let path = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".config/server-monitor/transfers.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(TransfersConfig.self, from: data)
    }
}

// Decoded directly from the queue tool's `--json` output (raw bytes; we derive the rest).
struct TransfersQueueItem: Codable {
    let id: String
    let source: String
    let dest: String
    let status: String
    let mode: String
    let bytesTransferred: Int64
    let bytesTotal: Int64
    let filesDone: Int
    let filesTotal: Int
    let rateBytesPerSec: Int64
    let currentFile: String
    let error: String?
    let retryCount: Int?
}

struct TransfersQueueSummary: Codable { let running: Int; let pending: Int; let failed: Int }
struct TransfersQueueReport: Codable {
    let schema: Int?
    let generatedAt: String?
    let queue: [TransfersQueueItem]
    let summary: TransfersQueueSummary
}

struct TransferRow: Identifiable {
    let id: String
    let machine: String
    let title: String
    let status: String
    /// Compact status for the menu. The Queue view retains the original failure detail.
    let statusText: String
    let pctText: String?
    let rateText: String?
    let etaText: String?
    let sortPct: Int
    let queueID: String?
    let retryCommand: [String]?
    let failureDetail: String?
    let retryCount: Int?
    let sourcePath: String?
    let destination: String?
    let mode: String?
}

@MainActor
final class TransfersMonitor: ObservableObject {
    @Published private(set) var rows: [TransferRow] = []
    /// Fresh queue entries, including terminal states, for exact Manager bindings.
    @Published private(set) var queueRows: [TransferRow] = []
    @Published private(set) var running = 0
    @Published private(set) var pending = 0
    @Published private(set) var failed = 0
    @Published private(set) var queueRunning = 0
    @Published private(set) var queueFailed = 0
    @Published private(set) var receiptAttention = 0
    @Published private(set) var lastError: String?
    @Published private(set) var retryError: String?
    @Published private(set) var retryMessage: String?
    @Published private(set) var retryingID: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefreshAt: Date?
    let configured: Bool

    private let config: TransfersConfig?
    private var timer: Timer?
    /// Cadence when idle (nothing running/pending): cheap, from config, default 60s.
    private let idleInterval: TimeInterval
    /// Cadence while a transfer is active: fast enough that the panel tracks it
    /// instead of showing a minute-stale (often pre-byte) snapshot that looks frozen.
    private let activeInterval: TimeInterval

    init() {
        let cfg = TransfersConfig.load()
        self.config = cfg
        self.configured = (cfg != nil)
        self.idleInterval = cfg?.pollSeconds ?? 60
        self.activeInterval = min(cfg?.pollSeconds ?? 60, 10)
        guard cfg != nil else { return }
        refresh()   // reschedules the next tick on completion
    }

    deinit { timer?.invalidate() }

    /// One self-rescheduling tick: poll fast while a transfer is active, slow while
    /// idle, so an open menu tracks live progress without spawning the queue CLI
    /// every few seconds when nothing is running. Called after every refresh.
    private func scheduleNext() {
        timer?.invalidate()
        let delay = (running > 0 || pending > 0) ? activeInterval : idleInterval
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    var headline: String {
        if !configured { return "not configured" }
        if running == 0 && pending == 0 && failed == 0 { return lastError ?? "no transfers" }
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if pending > 0 { parts.append("\(pending) pending") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.joined(separator: ", ")
    }

    var headlineColor: Color {
        if !configured { return .secondary }
        if failed > 0 || lastError != nil { return .orange }
        if running > 0 { return .green }
        return .secondary
    }

    var needsAttention: Bool { failed > 0 || lastError != nil }

    /// Historical item failures stay visible in Transfers while fresh running
    /// work proves the queue is operating. Source/read errors still affect the
    /// combined status even when a prior snapshot reported running work.
    var blocksOverallHealthy: Bool {
        lastError != nil || receiptAttention > 0 || (queueFailed > 0 && queueRunning == 0)
    }

    func refresh() {
        guard let cfg = config, !isRefreshing else { return }
        isRefreshing = true
        Task.detached {
            var allRows: [TransferRow] = []
            var managerRows: [TransferRow] = []
            var r = 0, p = 0, f = 0
            var queueRunning = 0, queueFailed = 0, receiptAttention = 0
            var warnings: [String] = []
            for src in cfg.sources {
                if let data = Self.readSource(src, timeout: cfg.timeoutSeconds ?? 30),
                   let report = try? JSONDecoder().decode(TransfersQueueReport.self, from: data) {
                    let snapshotIsFresh = SnapshotFreshness.staleReason(
                        timestamp: report.generatedAt, filePath: src.statusFile,
                        maxAge: max(10, src.maxActiveSnapshotAgeSeconds ?? 30), label: src.label
                    ) == nil
                    if snapshotIsFresh {
                        managerRows.append(contentsOf: report.queue.map { Self.toRow($0, source: src) })
                    } else {
                        // Completion is historical queue evidence, not a live-progress
                        // assertion. Keep it visible between idle producer ticks;
                        // Manager still requires independent destination verification.
                        managerRows.append(contentsOf: report.queue
                            .filter { $0.status == "completed" }
                            .map { Self.toRow($0, source: src) })
                    }
                    let hasActiveQueue = report.summary.running > 0 || report.summary.pending > 0
                    if hasActiveQueue {
                        // A fresh active queue snapshot is direct proof that the producer is
                        // alive. A separate scheduler heartbeat may intentionally remain
                        // unchanged for the full duration of one long supervised transfer.
                        let maxAge = max(10, src.maxActiveSnapshotAgeSeconds ?? 30)
                        if let reason = SnapshotFreshness.staleReason(
                            timestamp: report.generatedAt,
                            filePath: src.statusFile,
                            maxAge: maxAge,
                            label: "\u{2018}\(src.label)\u{2019} active queue"
                        ) {
                            warnings.append(reason)
                        }
                    } else if let healthFile = src.healthFile {
                        let maxAge = max(10, src.maxHealthAgeSeconds ?? 240)
                        if let reason = SnapshotFreshness.staleReason(
                            timestamp: nil,
                            filePath: healthFile,
                            maxAge: maxAge,
                            label: "\u{2018}\(src.label)\u{2019} monitor"
                        ) {
                            warnings.append(reason)
                        }
                    }
                    r += report.summary.running
                    p += report.summary.pending
                    f += report.summary.failed
                    queueRunning += report.summary.running
                    queueFailed += report.summary.failed
                    for item in report.queue where item.status == "running" || item.status == "pending" || item.status == "failed" {
                        allRows.append(Self.toRow(item, source: src))
                    }
                } else {
                    warnings.append("\u{2018}\(src.label)\u{2019} queue unavailable")
                }

                if src.hasReceiptSource {
                    guard let receiptData = Self.readReceiptSource(src, timeout: cfg.timeoutSeconds ?? 30),
                          let decoded = TransferReceiptDecoder.decode(receiptData) else {
                        warnings.append("\u{2018}\(src.label)\u{2019} receipt unavailable")
                        continue
                    }
                    if decoded.isMalformed {
                        warnings.append("\u{2018}\(src.label)\u{2019} receipt malformed")
                    }
                    if decoded.receipts.contains(where: { $0.presentation == .verificationRequired }) {
                        warnings.append("\u{2018}\(src.label)\u{2019} destination evidence required")
                    }
                    for receipt in decoded.receipts {
                        let presentation = receipt.presentation
                        if presentation.isRunning { r += 1 }
                        if presentation.isPending { p += 1 }
                        if presentation.needsAttention {
                            f += 1
                            receiptAttention += 1
                        }
                        allRows.append(Self.receiptRow(receipt, machine: src.label))
                    }
                }
            }
            let rank: [String: Int] = ["running": 0, "pending": 1, "verifying": 2, "failed": 3, "cancelled": 4]
            allRows.sort {
                let a = rank[$0.status] ?? 9, b = rank[$1.status] ?? 9
                return a != b ? a < b : $0.sortPct > $1.sortPct
            }
            let fRows = allRows, fr = r, fp = p, ff = f
            let fManagerRows = managerRows
            let fqr = queueRunning, fqf = queueFailed, fra = receiptAttention
            let warning = warnings.isEmpty ? nil : warnings.joined(separator: " · ")
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.rows = fRows
                self.queueRows = fManagerRows
                self.running = fr
                self.pending = fp
                self.failed = ff
                self.queueRunning = fqr
                self.queueFailed = fqf
                self.receiptAttention = fra
                self.lastError = warning
                self.lastRefreshAt = Date()
                self.isRefreshing = false
                self.scheduleNext()
            }
        }
    }

    func retryFailed(_ row: TransferRow) {
        guard row.status == "failed", let command = row.retryCommand,
              retryingID == nil else { return }
        retryingID = row.id
        retryError = nil
        retryMessage = nil
        Task.detached {
            let result = ProcessRunner.run(command, timeout: 30, maxOutputBytes: 4096)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.retryingID = nil
                if result.succeeded {
                    self.retryMessage = "Requeue accepted for \(row.title); waiting for the queue snapshot."
                    self.refresh()
                } else {
                    self.retryError = result.failureSummary() ?? "Requeue failed"
                }
            }
        }
    }

    private nonisolated static func readSource(_ source: TransfersSource, timeout: TimeInterval) -> Data? {
        if let configuredPath = source.statusFile, !configuredPath.isEmpty {
            let path = (configuredPath as NSString).expandingTildeInPath
            return try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        }
        guard let command = source.command, !command.isEmpty else { return nil }
        let result = ProcessRunner.run(command, timeout: timeout, includeStandardError: false)
        return result.succeeded ? result.data : nil
    }

    private nonisolated static func readReceiptSource(_ source: TransfersSource, timeout: TimeInterval) -> Data? {
        if let configuredPath = source.receiptFile, !configuredPath.isEmpty {
            let path = (configuredPath as NSString).expandingTildeInPath
            return ReceiptFileReader.read(url: URL(fileURLWithPath: path))
        }
        guard let command = source.receiptCommand, !command.isEmpty else { return nil }
        let result = ProcessRunner.run(command, timeout: timeout, includeStandardError: false)
        return result.succeeded ? result.data : nil
    }

    private nonisolated static func queueStatus(_ item: TransfersQueueItem) -> String {
        if item.status == "running" {
            if item.bytesTotal <= 0 { return "starting…" }
            if item.bytesTransferred > item.bytesTotal { return "size estimate exceeded" }
        }
        guard item.status == "failed" else { return item.status }
        let detail = item.error?.lowercased() ?? ""
        if detail.contains("source changed during transfer") { return "Source changed during transfer" }
        if detail.contains("source has writable opens") { return "Source open for writing" }
        if detail.contains("cannot safely classify remote files") { return "Destination check failed" }
        if detail.contains("max retries exhausted") { return "Retries exhausted" }
        return detail.isEmpty ? "Failed · no details reported" : "Failed · see Queue"
    }

    private nonisolated static func toRow(_ i: TransfersQueueItem, source: TransfersSource) -> TransferRow {
        let machine = source.label
        let title = (i.source as NSString).lastPathComponent
        // A failed attempt can copy more than its original estimate. Bytes are
        // progress only while running, never evidence of verified delivery.
        let pct: Int? = i.status == "running" && i.bytesTotal > 0 &&
            i.bytesTransferred >= 0 && i.bytesTransferred <= i.bytesTotal
            ? Int((Double(i.bytesTransferred) / Double(i.bytesTotal) * 100).rounded()) : nil
        let isRunning = i.status == "running" && i.rateBytesPerSec > 0
        let rateText: String? = isRunning ? formatRate(i.rateBytesPerSec) : nil
        let etaText: String? = (isRunning && pct != nil && i.bytesTotal > i.bytesTransferred)
            ? "ETA " + formatDuration(Int((i.bytesTotal - i.bytesTransferred) / i.rateBytesPerSec)) : nil
        let statusText = queueStatus(i)
        let safeID = i.id.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil
        let retryCommand: [String]?
        if i.status == "failed", safeID,
           let template = source.retryFailedCommand, !template.isEmpty,
           template.contains(where: { $0.contains("{id}") }) {
            retryCommand = template.map { $0.replacingOccurrences(of: "{id}", with: i.id) }
        } else {
            retryCommand = nil
        }
        return TransferRow(
            id: "\(machine):\(i.id)", machine: machine, title: title, status: i.status,
            statusText: statusText,
            pctText: pct.map { "\($0)%" }, rateText: rateText, etaText: etaText, sortPct: pct ?? -1,
            queueID: i.id, retryCommand: retryCommand,
            failureDetail: i.error, retryCount: i.retryCount,
            sourcePath: i.source, destination: i.dest, mode: i.mode
        )
    }

    private nonisolated static func receiptRow(_ receipt: TransferReceiptView, machine: String) -> TransferRow {
        let presentation = receipt.presentation
        return TransferRow(
            id: "\(machine):receipt:\(receipt.id)", machine: machine,
            title: "Transfer \(receipt.transferId)", status: presentation.status,
            statusText: presentation.statusText, pctText: nil, rateText: nil,
            etaText: nil, sortPct: -1,
            queueID: nil, retryCommand: nil, failureDetail: nil, retryCount: nil,
            sourcePath: nil, destination: nil, mode: nil
        )
    }

    private nonisolated static func formatRate(_ bps: Int64) -> String {
        let mb = Double(bps) / 1_000_000
        return mb >= 1 ? String(format: "%.1f MB/s", mb) : String(format: "%.0f KB/s", Double(bps) / 1000)
    }

    private nonisolated static func formatDuration(_ s: Int) -> String {
        if s >= 3600 { return "\(s / 3600)h \((s % 3600) / 60)m" }
        if s >= 60 { return "\(s / 60)m" }
        return "\(s)s"
    }
}

// MARK: - Transfer History (secondary window)
//
// Browse the transfer tool's PAST operations from its JSON-lines history log —
// distinct from the live queue above. Useful for spotting failure spikes and
// drilling into a single run. WHAT emits the log is machine-specific and lives
// in untracked transfers.json under the optional "history" key (one JSON object
// per line). This open-source code only runs the configured command and decodes
// generic fields; no host names or tool specifics live here.

/// One past transfer operation, decoded from a single line of the history log.
/// Everything past `id`/`startTime`/`status` is optional so a schema drift or an
/// incomplete (e.g. cancelled) record degrades one cell rather than dropping the
/// whole row.
struct TransferHistoryRecord: Codable, Identifiable {
    let id: String
    let repositories: [String]?
    let sourceMachine: String?
    let targetMachine: String?
    let startTime: String
    let endTime: String?
    let status: String
    let filesTransferred: Int?
    let bytesTransferred: Int64?
    let errors: Int?
}

/// Loads + decodes the history log on demand (it is browsed, not watched, so no
/// polling timer — just an explicit Refresh). Decode + sort happen off the main
/// thread because the log can be tens of thousands of lines.
@MainActor
final class TransferHistoryLoader: ObservableObject {
    @Published private(set) var records: [TransferHistoryRecord] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    let configured: Bool

    private let command: [String]?
    private let clearCommand: [String]?

    /// True when a `history.clearCommand` is configured — enables the Clean button.
    var canClear: Bool { clearCommand?.isEmpty == false }

    init() {
        let history = TransfersConfig.load()?.history
        self.command = history?.command
        self.clearCommand = history?.clearCommand
        self.configured = (command?.isEmpty == false)
    }

    /// Run the configured prune command (e.g. drop FAILED entries from the log),
    /// then reload. The app only runs the argv you configure — what "clean" means
    /// is yours to define; it never edits a history store it wasn't told about.
    func clear() {
        guard let cmd = clearCommand, !cmd.isEmpty, !loading else { return }
        loading = true
        error = nil
        Task.detached {
            _ = Self.runArgv(cmd)
            await MainActor.run { [weak self] in
                self?.loading = false
                self?.reload()
            }
        }
    }

    func reload() {
        guard let cmd = command, !cmd.isEmpty else { return }
        loading = true
        error = nil
        Task.detached {
            let result = Self.loadRecords(cmd)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loading = false
                self.records = result.records
                if let e = result.error {
                    self.error = e
                } else {
                    self.error = result.records.isEmpty ? "no history records" : nil
                }
            }
        }
    }

    private nonisolated static func loadRecords(_ argv: [String]) -> (records: [TransferHistoryRecord], error: String?) {
        guard let data = runArgv(argv) else { return ([], "history command failed to run") }
        guard let text = String(data: data, encoding: .utf8) else { return ([], "history output was not UTF-8") }
        let dec = JSONDecoder()
        var out: [TransferHistoryRecord] = []
        out.reserveCapacity(4096)
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            // tolerate junk/partial lines — skip what doesn't decode rather than failing the load
            guard let rec = try? dec.decode(TransferHistoryRecord.self, from: Data(line.utf8)) else { continue }
            out.append(rec)
        }
        // newest first; parse each timestamp once (decorate-sort), unparseable sink to the bottom
        let sorted = out
            .map { (rec: $0, t: TransferHistoryDates.parse($0.startTime) ?? .distantPast) }
            .sorted { $0.t > $1.t }
            .map { $0.rec }
        return (sorted, nil)
    }

    /// Run argv directly with a deadline and bounded output.
    private nonisolated static func runArgv(_ argv: [String]) -> Data? {
        let result = ProcessRunner.run(argv, timeout: 60, includeStandardError: false,
                                       maxOutputBytes: 16 * 1_048_576)
        return result.succeeded ? result.data : nil
    }
}

/// ISO8601 parsing that tolerates any sub-second precision. The log writes
/// microseconds (e.g. `…55.705754Z`), which `ISO8601DateFormatter`'s fractional
/// mode rejects, so we strip the fractional part and parse to whole seconds —
/// ample for display + sort.
enum TransferHistoryDates {
    private static let fmt: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ s: String?) -> Date? {
        guard let s else { return nil }
        let cleaned = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return fmt.date(from: cleaned)
    }
}
