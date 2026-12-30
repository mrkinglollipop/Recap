import Foundation
import GRDB

// SPIKE: what the on-device recap trial reads from the database (read transactions only) and the
// one file it keeps. See OnDeviceTrialModels.swift.

enum OnDeviceTrialSelection {
    // Synchronous wrappers, so a caller in an async context gets GRDB's synchronous read.
    static func plan(database: RecapDatabase, limit: Int) throws -> [Int64] {
        try database.queue.read { try plan($0, limit: limit) }
    }
    static func current(database: RecapDatabase, ids: [Int64]) throws -> [Int64: Int64] {
        try database.queue.read { try current($0, ids: ids) }
    }
    static func load(database: RecapDatabase, id: Int64, store: ProcessingStore) throws -> OnDeviceTrialCase? {
        try database.queue.read { try load($0, id: id, store: store) }
    }

    /// The last `limit` (capped) closed pendant conversations whose current recap Claude wrote,
    /// newest first. A device recap, an open or merged conversation, an import and a conversation
    /// with no recap are left out.
    static func plan(_ db: Database, limit: Int) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT c.id FROM conversation c JOIN run r ON r.id=c.run_id
            WHERE c.state='closed' AND c.import_id IS NULL AND r.origin='cloud' AND r.kind='extract'
              AND EXISTS(SELECT 1 FROM summary s WHERE s.scope='conversation' AND s.scope_key=CAST(c.id AS TEXT))
            ORDER BY c.end_time DESC, c.id DESC LIMIT ?
            """, arguments: [OnDeviceTrial.clampedLimit(limit)])
    }

    /// `plan`, then reordered shortest first (by the characters the device is given), so the first
    /// results arrive early. A conversation that no longer loads is left out.
    static func planShortestFirst(database: RecapDatabase, store: ProcessingStore, limit: Int) throws -> [Int64] {
        let ids = try plan(database: database, limit: limit)
        var sized: [(id: Int64, size: Int)] = []
        for id in ids {
            try Task.checkCancellation()
            if let trialCase = try load(database: database, id: id, store: store) { sized.append((id, trialCase.fullInput.text.count)) }
        }
        return shortestFirst(sized)
    }

    /// Smallest size first; equal sizes keep their given (newest first) order.
    static func shortestFirst(_ sized: [(id: Int64, size: Int)]) -> [Int64] {
        sized.enumerated().sorted { ($0.element.size, $0.offset) < ($1.element.size, $1.offset) }.map(\.element.id)
    }

    /// Each still-closed conversation's current `transcript_rev`, for `OnDeviceTrialState.keeping`.
    static func current(_ db: Database, ids: [Int64]) throws -> [Int64: Int64] {
        var result: [Int64: Int64] = [:]
        for id in ids {
            if let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=? AND state='closed' AND import_id IS NULL", arguments: [id]) {
                result[id] = rev
            }
        }
        return result
    }

    /// One conversation's stored Claude recap and both device inputs. nil when it no longer
    /// qualifies or has no transcript lines.
    static func load(_ db: Database, id: Int64, store: ProcessingStore) throws -> OnDeviceTrialCase? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT c.start_time,c.end_time,c.transcript_rev,c.ambient,c.hidden_reason,r.provider,r.model
            FROM conversation c JOIN run r ON r.id=c.run_id
            WHERE c.id=? AND c.state='closed' AND c.import_id IS NULL AND r.origin='cloud'
            """, arguments: [id]),
              let summary = try Row.fetchOne(db, sql: "SELECT body,layout FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(id)])
        else { return nil }
        let start: Int64 = row["start_time"], end: Int64 = row["end_time"]
        let body = (summary["body"] as String?).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let manual = try Row.fetchOne(db, sql: """
            SELECT id,value,previous_value FROM conversation_adjustment
            WHERE kind='ambient' AND origin='manual' AND undone_at IS NULL
              AND \(ConversationRules.ambientCovers("?")) ORDER BY id DESC LIMIT 1
            """, arguments: [start, start, start])
        let ownerHidden = manual.map { $0["value"] as Bool }
        let modelCutoff: Int64 = manual?["id"] ?? Int64.max
        let model = try Row.fetchOne(db, sql: """
            SELECT value,reason FROM conversation_adjustment
            WHERE kind='ambient' AND origin='model' AND undone_at IS NULL
              AND \(ConversationRules.ambientCovers("?")) AND id<? ORDER BY id DESC LIMIT 1
            """, arguments: [start, start, start, modelCutoff])
        let classification: String?
        if let model {
            let hidden: Bool = model["value"]
            classification = hidden ? (model["reason"] as String? ?? "other") : ConversationRules.Reason.conversation
        } else if let manual, manual["previous_value"] as Bool == false {
            // A manual hide records that the model's effective decision immediately before it was visible.
            classification = ConversationRules.Reason.conversation
        } else if manual == nil {
            let ambient: Bool = row["ambient"]
            classification = ambient ? (row["hidden_reason"] as String? ?? "other") : ConversationRules.Reason.conversation
        } else {
            // A manual show proves only that the previous result was hidden; its reason is not recoverable.
            classification = nil
        }
        let items = try Row.fetchAll(db, sql: "SELECT kind,text,direction,due_date FROM item WHERE conversation_id=? AND owner_state!='dropped' ORDER BY id", arguments: [id]).map {
            OnDeviceTrialStored.Item(kind: $0["kind"], text: $0["text"], direction: $0["direction"], dueDate: $0["due_date"])
        }
        let stored = OnDeviceTrialStored(provider: row["provider"], model: row["model"],
                                         classification: classification,
                                         ownerHidden: ownerHidden,
                                         title: body?["title"] as? String ?? "", gist: body?["gist"] as? String ?? "",
                                         items: items, headings: RecapLayout.decode(summary["layout"])?.groups.map(\.heading) ?? [])
        let lines = try ConversationTranscript.pendantLines(db, start: start, end: end, store: store)
        guard !lines.isEmpty else { return nil }
        let outline = try RecapTemplates.conversationOutline(db, id: id)
        let current = try LocalExtractionInput.build(startTime: start, endTime: end, timeZone: store.timeZone, lines: lines, template: outline)
        let full = try LocalExtractionInput.build(startTime: start, endTime: end, timeZone: store.timeZone, lines: lines,
                                                  template: RecapTemplates.isAuto(outline) ? nil : outline)
        return OnDeviceTrialCase(conversationID: id, transcriptRev: row["transcript_rev"], start: start, end: end, stored: stored,
                                 currentInput: current, fullInput: full)
    }
}

/// The trial's own folder, inside the app's storage root so an account erase removes it with
/// everything else. Excluded from device backups and, on iOS, readable only while unlocked.
struct OnDeviceTrialFile: Sendable {
    let directory: URL

    init(root: URL) { directory = root.appendingPathComponent("ondevice-trial", isDirectory: true) }

    var stateURL: URL { directory.appendingPathComponent("trial.json") }
    var exportURL: URL { directory.appendingPathComponent("recap-ondevice-trial.json") }

    func load() throws -> OnDeviceTrialState? {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return nil }
        return try JSONDecoder().decode(OnDeviceTrialState.self, from: Data(contentsOf: stateURL))
    }

    func save(_ state: OnDeviceTrialState) throws {
        try write(try JSONEncoder().encode(state), to: stateURL)
    }

    /// Written only when the owner taps Export; replaced by the next export, removed by Delete.
    func writeExport(_ data: Data) throws -> URL {
        try write(data, to: exportURL)
        return exportURL
    }

    /// A saved export is a snapshot. Remove it whenever its source state loses private content.
    func removeExport() throws {
        guard FileManager.default.fileExists(atPath: exportURL.path) else { return }
        try FileManager.default.removeItem(at: exportURL)
    }

    func deleteAll() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    private func write(_ data: Data, to url: URL) throws {
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }
}

/// Runs both variants on one conversation. Never writes the database.
enum OnDeviceTrialWork {
    static func run(_ trialCase: OnDeviceTrialCase, variants: [OnDeviceTrialVariant], engine: any OnDeviceTrialEngine,
                    callTimeout: Double = OnDeviceTrialTimeout.callSeconds,
                    progress: (@Sendable (OnDeviceTrialCallProgress) -> Void)? = nil,
                    uptime: @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
                    now: @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }) async throws -> OnDeviceTrialResult {
        var runs: [OnDeviceTrialRun] = []
        for (index, variant) in variants.enumerated() {
            try Task.checkCancellation()
            var run = OnDeviceTrialRun(variant: variant, modelName: engine.modelName)
            let report = { @Sendable (call: Int, expected: Int?) -> Void in
                guard let progress else { return }
                progress(OnDeviceTrialCallProgress(variant: variant, variantNumber: index + 1, variantCount: variants.count, call: call, expected: expected))
            }
            let calls = OnDeviceTrialCalls(report: report)
            report(0, nil)
            run.thermalStart = OnDeviceTrial.thermal()
            let began = uptime()
            do {
                switch variant {
                case .current:
                    let session = try await engine.currentSession()
                    run.contextSize = session.contextSize
                    let output = try await LocalWindowing().run(trialCase.currentInput, session: OnDeviceTrialCountingSession(base: session, calls: calls, seconds: callTimeout))
                    if calls.containsFailure(OnDeviceTrialTimeout.timeoutCode) {
                        throw LocalModelError.failed(OnDeviceTrialTimeout.timeoutCode)
                    }
                    run.output = output.map(Self.converted)
                case .full:
                    let session = try await engine.fullSession()
                    run.contextSize = session.contextSize
                    let output = try await OnDeviceTrialRecap().run(trialCase.fullInput, session: OnDeviceTrialTimeoutSession(base: session, seconds: callTimeout), calls: calls)
                    if calls.containsFailure(OnDeviceTrialTimeout.timeoutCode) {
                        throw LocalModelError.failed(OnDeviceTrialTimeout.timeoutCode)
                    }
                    run.output = output
                }
            } catch {
                // A stop (the owner's Cancel, or Recap leaving the screen) saves nothing for this conversation.
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                run.error = OnDeviceTrial.code(error)
            }
            run.seconds = max(0, uptime() - began)
            run.thermalEnd = OnDeviceTrial.thermal()
            calls.fill(&run)
            runs.append(run)
        }
        let input = trialCase.fullInput
        return OnDeviceTrialResult(conversationID: trialCase.conversationID, transcriptRev: trialCase.transcriptRev,
                                   start: trialCase.start, end: trialCase.end, lines: input.lines.count, inputCharacters: input.text.count,
                                   stored: trialCase.stored, runs: runs, finishedAt: now())
    }

    /// The shipping output in the trial's shape (no labels or subpoints: prompt 6 has none).
    static func converted(_ output: LocalExtractionOutput) -> OnDeviceTrialOutput {
        OnDeviceTrialOutput(title: output.title, gist: output.gist, classification: output.classification,
                            items: output.items.map { .init(kind: $0.kind, text: $0.text, direction: $0.direction, dueDate: $0.dueDate,
                                                            confidence: $0.confidence, evidence: $0.evidence, label: "", subpoints: [], chunks: []) },
                            sections: output.sections.map { .init(heading: $0.heading, items: $0.items) })
    }
}

/// The model behind the trial (the Apple one is `AppleFMTrialEngine`; tests use a fake).
protocol OnDeviceTrialEngine: Sendable {
    var modelName: String { get }
    func isAvailable() async -> Bool
    /// Why the model is unavailable, as the system names it; nil when it is available.
    func unavailableReason() async -> String?
    /// The shipping fallback's session (`AppleFMSession`).
    func currentSession() async throws -> any LocalModelSession
    func fullSession() async throws -> any OnDeviceTrialSession
}
