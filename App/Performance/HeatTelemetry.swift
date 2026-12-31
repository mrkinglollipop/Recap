import AVFAudio
import Foundation
import MetricKit
import OSLog
import UIKit

/// Seven days of privacy-limited heat evidence: MetricKit aggregates and named activity edges only.
/// Activity marks are coalesced into one file per minute (`HeatMarkBuffer`), the folder is capped by age and count
/// (`Retention`), and uploads run at launch, whenever the app goes to the background and every 15 minutes while
/// marks are being written, in batches that skip a file the server refuses for good (`HeatOutbox`).
final class HeatTelemetry: NSObject, MXMetricManagerSubscriber {
    static let shared = HeatTelemetry()
    private static let window: TimeInterval = 60
    private static let uploadInterval: TimeInterval = 15 * 60
    private let queue = DispatchQueue(label: "recap.heat-telemetry")
    private let files = FileManager.default
    private let cpu = AwakeCPUProbe()
    private let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "HeatTelemetry")
    // Used only on queue.
    private var retention = Retention()
    private var buffer = HeatMarkBuffer()
    private var flushScheduled = false
    private var checkpointed = false
    private var pass: Task<Void, Never>?
    private var lastMaintenance: Date?
    private var lastUpload = Date.distantPast
    private var observers: [NSObjectProtocol] = []
    private lazy var directory = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("heat-metrics", isDirectory: true)
    private static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    private static let retryHistoryKey = "diagnostics.backgroundRetryReported"

    func start() {
        HeatActivity.recorder = { HeatTelemetry.activity($0, started: $1) }
        HeatActivity.costsWaiting = { HeatTelemetry.shared.costsWaiting() }
        BackgroundRetryDiagnostics.enqueue = { operation, code in
            HeatTelemetry.shared.recordBackgroundError(operation, code: code)
        }
        MXMetricManager.shared.add(self)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: nil) { [weak self] _ in self?.mark("thermal", state: Self.thermalName) })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { [weak self] _ in
                Self.wake(.background, .lifecycle, background: true)
                Task { @MainActor in
                    let hold = BackgroundTime.hold("heat-upload", system: .live)
                    await self?.uploadPending()
                    hold?.release()
                }
            })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main) { _ in Self.wake(.foreground, .lifecycle, background: false) })
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification,
            object: nil, queue: .main) { _ in Self.wake(.termination, .lifecycle) })
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                let sampled = Self.beginBurst(.audioSession)
                Self.endBurst(.audioSession, sampled)
            })
        }
        mark("thermal", state: Self.thermalName)
        Task { await uploadPending() }
    }
    static func activity(_ subsystem: String, started: Bool) { shared.mark(subsystem, state: started ? "start" : "stop") }
    func didReceive(_ payloads: [MXMetricPayload]) { payloads.forEach { store(kind: "metric", json: $0.jsonRepresentation()) } }
    func didReceive(_ payloads: [MXDiagnosticPayload]) { payloads.forEach { store(kind: "diagnostic", json: $0.jsonRepresentation()) } }

    /// Capture at callback delivery, and enqueue an outbox checkpoint on the existing diagnostics queue.
    static func wake(_ source: AwakeCPUProbe.Source, _ edge: AwakeCPUProbe.Edge, background: Bool? = nil) {
        record(source, edge, background: background, checkpoint: true)
    }

    /// `checkpoint` writes the window to disk now (lifecycle and OS task edges, which can end in suspension).
    /// Otherwise the sample joins the next ordinary flush window, so frequent callbacks add no disk write each.
    private static func record(_ source: AwakeCPUProbe.Source, _ edge: AwakeCPUProbe.Edge, background: Bool? = nil,
                               checkpoint: Bool) {
        let telemetry = shared
        let mark = telemetry.cpu.edge(source, edge, background: background)
        telemetry.queue.async {
            telemetry.buffer.add(mark ?? ["timestamp": HeatOutbox.timestamp(Date()), "subsystem": "awake_cpu",
                                         "state": edge.rawValue, "wake": source.name, "detail": source.detail ?? "",
                                         "sample_error": true])
            if checkpoint { telemetry.flushMarksQuietly() } else { telemetry.scheduleFlush() }
        }
    }

    static func beginBurst(_ source: AwakeCPUProbe.Source) -> Bool {
        let telemetry = shared
        guard let mark = telemetry.cpu.beginBurst(source) else { return false }
        telemetry.queue.async { telemetry.buffer.add(mark) }
        return true
    }

    static func endBurst(_ source: AwakeCPUProbe.Source, _ sampled: Bool) {
        if sampled { record(source, .leave, checkpoint: false) }
    }

    static func observeBurst(_ source: AwakeCPUProbe.Source, _ work: () -> Void) {
        let sampled = beginBurst(source)
        defer { endBurst(source, sampled) }
        work()
    }

    /// For async system callbacks: wait for the edge's queued disk checkpoint before handing the grant back.
    /// This schedules no new upload and uses no background assertion.
    static func checkpoint() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            shared.queue.async { continuation.resume() }
        }
    }

    static func backgroundWake(_ source: AwakeCPUProbe.Source, activity: String? = nil, _ work: () async -> Void) async {
        if let activity { Self.activity(activity, started: true) }
        wake(source, .enter)
        await work()
        if let activity { Self.activity(activity, started: false) }
        wake(source, .leave)
        await checkpoint()
    }

    /// Evidence of an attempted scheduling request alongside callback delivery.
    /// Joins an existing telemetry flush.
    static func submission(_ subsystem: String, accepted: Bool) {
        let telemetry = shared
        telemetry.queue.async {
            telemetry.buffer.add(subsystem: subsystem, state: accepted ? "accepted" : "rejected", at: Date())
        }
    }

    private static var thermalName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"; case .fair: "fair"; case .serious: "serious"; case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    // Marks wait in memory and go out as one file per window; a busy window flushes early.
    private func mark(_ subsystem: String, state: String) {
        queue.async {
            self.buffer.add(subsystem: subsystem, state: state, at: Date())
            if self.buffer.isFull { self.flushMarks() } else { self.scheduleFlush() }
        }
    }
    /// A step's CPU total (`HeatActivity.measure`) started a new window: make sure that window is written.
    private func costsWaiting() { queue.async { self.scheduleFlush() } }
    private func recordBackgroundError(_ operation: String, code: String) {
        queue.async {
            // Device-local diagnostic deduplication survives a cold background launch.
            // Keep only this build's fixed operation names and numeric or named codes.
            let defaults = UserDefaults.standard
            let reported = defaults.dictionary(forKey: Self.retryHistoryKey) as? [String: [String]] ?? [:]
            let signature = operation + "." + code
            let signatures = reported[Self.build] ?? []
            guard !signatures.contains(signature) else { return }
            BackgroundRetryDiagnostics.emit(operation, code)
            defaults.set([Self.build: signatures + [signature]], forKey: Self.retryHistoryKey)
        }
    }
    /// A background refresh can be suspended before the minute window ends. Checkpoint the
    /// scheduler's fallback count into the ordinary outbox without starting an upload.
    func checkpointRollupFallback() async {
        guard HeatActivity.hasPendingCount(BackgroundRetryDiagnostics.rollupFallback) else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.flushMarksQuietly()
                continuation.resume()
            }
        }
    }
    private func scheduleFlush() { // On queue.
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + Self.window) { self.flushMarks() }
    }
    private func flushMarks() { // On queue.
        flushScheduled = false
        flushMarksQuietly()
        guard checkpointed else { return }
        checkpointed = false
        maintain()
        if Date().timeIntervalSince(lastUpload) >= Self.uploadInterval {
            lastUpload = Date()
            Task { await uploadPending() }
        }
    }
    /// One `cpu` sample per flushed window: the process's CPU time so far (user + system) and its pid. The difference
    /// between two samples from one process is the CPU Recap used between them, alongside the window's marks.
    /// A mark of its own, so merging mark files keeps it.
    static func withCPUSample(_ marks: [[String: Any]]) -> [[String: Any]] {
        marks + [["timestamp": HeatOutbox.timestamp(Date()), "subsystem": "cpu", "state": "sample",
                  "cpu_ms": processCPUMilliseconds(), "pid": Int(ProcessInfo.processInfo.processIdentifier)]]
    }
    /// One `cost.<step>` entry per measured step: the CPU this window spent in it, to 0.01 ms, and how many times it
    /// ran (`HeatActivity.measure`). Sorted by step so a window's file reads the same way every time.
    static func costMarks(_ costs: [String: (nanoseconds: UInt64, count: Int)], at date: Date) -> [[String: Any]] {
        costs.sorted { $0.key < $1.key }.map { step, total in
            ["timestamp": HeatOutbox.timestamp(date), "subsystem": "cost." + step, "state": "total",
             "cpu_ms": (Double(total.nanoseconds) / 10_000).rounded() / 100, "count": total.count]
        }
    }
    static func processCPUMilliseconds() -> Int {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return -1 }
        let user = Int(usage.ru_utime.tv_sec) * 1000 + Int(usage.ru_utime.tv_usec) / 1000
        let system = Int(usage.ru_stime.tv_sec) * 1000 + Int(usage.ru_stime.tv_usec) / 1000
        return user + system
    }
    private func store(kind: String, json: Data) {
        queue.async {
            let cost = HeatActivity.begin()
            defer { HeatActivity.end("heat_payload", cost, scheduleFlush: false) }
            guard let data = HeatOutbox.envelope(kind: kind, payload: (try? JSONSerialization.jsonObject(with: json)) ?? [:], build: Self.build, at: Date()) else { return }
            HeatOutbox.write(data, to: self.directory, files: self.files)
            self.maintain()
        }
    }

    struct Retention {
        static let scanInterval: TimeInterval = 15 * 60
        static let lifetime: TimeInterval = 7 * 86_400
        static let defaultMaxFiles = 1_000
        let maxFiles: Int
        private var lastScan: Date?

        init(maxFiles: Int = Retention.defaultMaxFiles) { self.maxFiles = maxFiles }

        // Writes drive cleanup without a timer. An upload always checks the cutoff and the cap before listing its pending files.
        // Files older than seven days go first; then, if more than `maxFiles` remain, the oldest of those.
        mutating func prune(in directory: URL, files: FileManager, at now: Date = Date(), force: Bool = false, enforcingCap: Bool = true) {
            if !force, let lastScan, (0..<Self.scanInterval).contains(now.timeIntervalSince(lastScan)) { return }
            let modificationDate = URLResourceKey.contentModificationDateKey
            guard let urls = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [modificationDate]) else { return }
            lastScan = now
            let cutoff = now.addingTimeInterval(-Self.lifetime)
            var kept: [(url: URL, modified: Date)] = []
            for url in urls {
                let modified = (try? url.resourceValues(forKeys: [modificationDate]).contentModificationDate) ?? .distantPast
                if modified < cutoff { try? files.removeItem(at: url) } else { kept.append((url, modified)) }
            }
            guard enforcingCap, kept.count > maxFiles else { return }
            let oldestFirst = kept.sorted { $0.modified != $1.modified ? $0.modified < $1.modified : $0.url.lastPathComponent < $1.url.lastPathComponent }
            for entry in oldestFirst.prefix(kept.count - maxFiles) { try? files.removeItem(at: entry.url) }
        }
    }

    // Age cap, then fold small mark files, then the count cap, so a backlog is compacted before any of it is dropped.
    // Runs at most once per scan interval unless forced.
    private func maintain(force: Bool = false) { // On queue.
        // Not while a pass is sending: folding files then could merge one that is in flight and send its marks twice.
        if !force, pass != nil { return }
        let now = Date()
        if !force, let lastMaintenance, (0..<Retention.scanInterval).contains(now.timeIntervalSince(lastMaintenance)) { return }
        lastMaintenance = now
        let cost = HeatActivity.begin()
        defer { HeatActivity.end("heat_maintenance", cost, scheduleFlush: false) }
        HeatOutbox.maintain(in: directory, files: files, retention: &retention, at: now)
    }

    /// Joins the pass already running, or starts one. A caller that holds background time keeps it until the pass ends.
    private func uploadPending() async {
        let task: Task<Void, Never> = await withCheckedContinuation { continuation in
            queue.async {
                // Waiting marks reach disk whether this joins a running pass or starts one.
                self.flushMarksQuietly()
                if let running = self.pass { continuation.resume(returning: running); return }
                self.checkpointed = false
                self.lastUpload = Date()
                let new = Task {
                    await self.runPass()
                    self.queue.async { self.pass = nil }
                }
                self.pass = new
                continuation.resume(returning: new)
            }
        }
        await task.value
    }

    /// One pass: flush waiting marks, maintain the folder, then send oldest first. A file the server refuses for
    /// good is dropped and the rest still go.
    private func runPass() async {
        // Waiting marks reach disk first, signed in or not, so backgrounding never leaves them only in memory.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.flushMarksQuietly()
                self.maintain(force: true)
                continuation.resume()
            }
        }
        guard AccountConfiguration.enabled, let session = try? AccountConfiguration.ordinarySession() else {
            log.info("Diagnostics upload deferred: no account session")
            return
        }
        let transport = AccountURLSession()
        let endpoint = AccountConfiguration.serverURL.appendingPathComponent("v1/diagnostics/metrics")
        let summary = await HeatOutbox.drain(in: directory, files: files) { body in
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"; request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer " + session.token, forHTTPHeaderField: "Authorization")
            guard let (_, response) = try? await transport.data(for: request) else { return .retryLater }
            return HeatOutbox.result(forStatus: (response as? HTTPURLResponse)?.statusCode)
        }
        log.info("Diagnostics upload accepted=\(summary.accepted) rejected=\(summary.rejected) deferred=\(summary.stopped)")
    }
    /// The caller owns any existing flush timer or upload. Cost-only windows can be checkpointed too.
    private func flushMarksQuietly() { // On queue.
        let costs = HeatActivity.takeCosts()
        guard !buffer.isEmpty || !costs.isEmpty else { return }
        let cost = HeatActivity.begin()
        let written = Self.writeWindow(&buffer, costs: costs, build: Self.build, to: directory, files: files)
        HeatActivity.end("heat_checkpoint", cost, scheduleFlush: false)
        if written == false { log.error("Diagnostics checkpoint could not write its outbox file") }
        if written == true { checkpointed = true }
    }

    /// nil when nothing was waiting, false when there was an outbox error.
    static func writeWindow(_ buffer: inout HeatMarkBuffer, costs: [String: (nanoseconds: UInt64, count: Int)],
                            build: String, to directory: URL, files: FileManager) -> Bool? {
        guard !buffer.isEmpty || !costs.isEmpty else { return nil }
        let now = Date()
        let marks = withCPUSample(buffer.take() + costMarks(costs, at: now))
        guard let data = HeatOutbox.envelope(kind: "mark", payload: ["marks": marks], build: build, at: now) else { return false }
        return HeatOutbox.write(data, to: directory, files: files, at: now) != nil
    }
}
