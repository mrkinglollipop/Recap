import XCTest
import GRDB
@testable import Recap

/// SPIKE: the on-device recap trial (docs/handoff/briefs/ondevice-recap-trial.md). Deleted with
/// Core/Processing/OnDeviceTrial/. The model is always a fake: Foundation Models is unavailable in the test host.
final class OnDeviceTrialTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    private func input(_ count: Int, template: String? = nil) throws -> LocalExtractionInput {
        try LocalExtractionInput.build(startTime: t0, endTime: t0 + Int64(count) * 5_000, timeZone: utc, lines: (1...count).map {
            ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "seg-1", startTime: t0 + Int64($0 - 1) * 5_000, endTime: t0 + Int64($0 - 1) * 5_000 + 4_000, text: "line \($0)")
        }, template: template)
    }

    private func item(_ text: String, _ chunks: [String], kind: String = "fact", label: String = "", subpoints: [String] = []) -> OnDeviceTrialWindowReply.Item {
        .init(base: .init(evidence: "quoted", kind: kind, text: text, direction: kind == "promise" ? "owed_to_me" : "none", dueDate: "", chunks: chunks, confidence: "high"),
              label: label, subpoints: subpoints)
    }

    private func stored(_ classification: String? = "conversation", ownerHidden: Bool? = nil) -> OnDeviceTrialStored {
        OnDeviceTrialStored(provider: "anthropic", model: "claude-opus-5-5", classification: classification, ownerHidden: ownerHidden,
                            title: "Claude title", gist: "Claude gist", items: [], headings: [])
    }

    private func output(_ classification: String) -> OnDeviceTrialOutput {
        OnDeviceTrialOutput(title: "Device", gist: "Gist", classification: classification, items: [], sections: [])
    }

    private func result(_ id: Int64, stored: OnDeviceTrialStored, run: OnDeviceTrialRun, minutes: Int64 = 10) -> OnDeviceTrialResult {
        OnDeviceTrialResult(conversationID: id, transcriptRev: 1, start: 0, end: minutes * 60_000, lines: 3, inputCharacters: 30,
                            stored: stored, runs: [run], finishedAt: 1)
    }

    private func run(_ variant: OnDeviceTrialVariant = .full, seconds: Double, output: OnDeviceTrialOutput?, error: String? = nil, refused: Int = 0) -> OnDeviceTrialRun {
        var run = OnDeviceTrialRun(variant: variant, modelName: "system-coreAdvanced3", contextSize: 8192)
        run.seconds = seconds; run.output = output; run.error = error; run.refusedCalls = refused; run.windowCalls = 2; run.summaryCalls = 1
        return run
    }

    // MARK: - Selection

    /// Catches: the trial picking a device recap, an open conversation, one with no recap, the oldest
    /// first, or more than the cap.
    func testPlanTakesClosedConversationsWithAClaudeRecapNewestFirstAndCapped() throws {
        let f = try QueueFixture()
        try f.write { db in
            func conversation(_ id: Int64, end: Int64, state: String, origin: String?, summary: Bool) throws {
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'2026-11-20',?)", arguments: [id, end - 60_000, end, state])
                guard let origin else { return }
                try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,0,?,'fixture',1,1,?,1)",
                               arguments: [String(id), origin == "cloud" ? "xai" : "apple_fm", origin])
                let run = db.lastInsertedRowID
                try db.execute(sql: "UPDATE conversation SET run_id=? WHERE id=?", arguments: [run, id])
                if summary {
                    try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"T\",\"gist\":\"G\"}',0,?)", arguments: [String(id), run])
                }
            }
            try conversation(1, end: 1_000_000, state: "closed", origin: "cloud", summary: true)
            try conversation(2, end: 3_000_000, state: "closed", origin: "cloud", summary: true)
            try conversation(3, end: 4_000_000, state: "closed", origin: "device", summary: true)
            try conversation(4, end: 5_000_000, state: "open", origin: "cloud", summary: true)
            try conversation(5, end: 6_000_000, state: "closed", origin: "cloud", summary: false)
            try conversation(6, end: 7_000_000, state: "closed", origin: nil, summary: false)
        }
        XCTAssertEqual(try OnDeviceTrialSelection.plan(database: f.database, limit: 60), [2, 1])
        XCTAssertEqual(try OnDeviceTrialSelection.plan(database: f.database, limit: 1), [2])
        XCTAssertEqual(OnDeviceTrial.clampedLimit(0), 1)
        XCTAssertEqual(OnDeviceTrial.clampedLimit(10_000), OnDeviceTrial.maxLimit)
        XCTAssertEqual(try OnDeviceTrialSelection.current(database: f.database, ids: [1, 4, 9]), [1: 0])
    }

    /// Catches: the trial reading anything but the stored recap and the conversation's own lines, or
    /// sending the full variant a TEMPLATE line for the Auto outline (the cloud sends none).
    func testLoadReadsTheStoredRecapAndBothInputs() throws {
        let f = try QueueFixture()
        f.now = t0 + 10_000_000
        try f.chunk("We will fly to Lisbon in March", t0, t0 + 60_000)
        try f.builder.drain()
        let id = try XCTUnwrap(try f.rows("SELECT id FROM conversation WHERE state='closed'").first?["id"] as Int64?)
        try f.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,0,'xai','fixture',1,1,'cloud',1)", arguments: [String(id)])
            let run = db.lastInsertedRowID
            try db.execute(sql: "UPDATE conversation SET run_id=?,ambient=0,hidden_reason=NULL WHERE id=?", arguments: [run, id])
            try db.execute(sql: "INSERT OR REPLACE INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"March trip\",\"gist\":\"Lisbon first\"}',0,?)", arguments: [String(id), run])
        }
        let loaded = try XCTUnwrap(try OnDeviceTrialSelection.load(database: f.database, id: id, store: f.store))
        XCTAssertEqual(loaded.stored.title, "March trip")
        XCTAssertEqual(loaded.stored.gist, "Lisbon first")
        XCTAssertEqual(loaded.stored.classification, "conversation")
        XCTAssertNil(loaded.stored.ownerHidden)
        XCTAssertEqual(loaded.fullInput.lines.count, 1)
        XCTAssertTrue(loaded.fullInput.text.contains("We will fly to Lisbon in March"))
        let outline = try f.database.queue.read { try RecapTemplates.conversationOutline($0, id: id) }
        XCTAssertEqual(loaded.currentInput.template, outline)
        XCTAssertEqual(loaded.fullInput.template, RecapTemplates.isAuto(outline) ? nil : outline)
        XCTAssertEqual(loaded.currentInput.lines, loaded.fullInput.lines)
    }

    /// Catches: treating the owner's effective hide/show as Claude's own classification.
    func testLoadSeparatesCloudClassificationFromManualOverrides() throws {
        let f = try QueueFixture()
        f.now = t0 + 10_000_000
        try f.chunk("Remember the reservation", t0, t0 + 60_000)
        try f.builder.drain()
        let id = try XCTUnwrap(try f.rows("SELECT id FROM conversation WHERE state='closed'").first?["id"] as Int64?)
        try f.write { db in
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,0,'anthropic','fixture',1,1,'cloud',1)", arguments: [String(id)])
            let run = db.lastInsertedRowID
            try db.execute(sql: "UPDATE conversation SET run_id=?,ambient=1,hidden_reason='other' WHERE id=?", arguments: [run, id])
            try db.execute(sql: "INSERT OR REPLACE INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{}',0,?)", arguments: [String(id), run])
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at) VALUES('ambient','manual',?,?,1,0,'other',1)", arguments: [t0, t0 + 60_000])
        }
        let hidden = try XCTUnwrap(try OnDeviceTrialSelection.load(database: f.database, id: id, store: f.store))
        XCTAssertEqual(hidden.stored.classification, "conversation")
        XCTAssertEqual(hidden.stored.ownerHidden, true)

        try f.write { db in
            try db.execute(sql: "DELETE FROM conversation_adjustment")
            try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at) VALUES('ambient','manual',?,?,0,1,NULL,2)", arguments: [t0, t0 + 60_000])
            try db.execute(sql: "UPDATE conversation SET ambient=0,hidden_reason=NULL WHERE id=?", arguments: [id])
        }
        let shown = try XCTUnwrap(try OnDeviceTrialSelection.load(database: f.database, id: id, store: f.store))
        XCTAssertNil(shown.stored.classification)
        XCTAssertEqual(shown.stored.ownerHidden, false)
    }

    /// Catches: a result kept after its conversation was forgotten in part (rev moved) or deleted.
    func testKeepingDropsResultsWhoseConversationChanged() {
        var state = OnDeviceTrialState(createdAt: 0, limit: 60, variants: [.full], planned: [1, 2, 3, 4])
        state.results = [result(1, stored: stored(), run: run(seconds: 1, output: nil)), result(2, stored: stored(), run: run(seconds: 1, output: nil))]
        let kept = state.keeping(current: [1: 1, 2: 5, 4: 0])
        XCTAssertEqual(kept.results.map(\.conversationID), [1])
        XCTAssertEqual(kept.planned, [1, 2, 4])
        XCTAssertEqual(kept.remaining, [2, 4])
    }

    // MARK: - Comparison

    /// Catches: agreement counted over failed or empty runs, a real conversation the device would hide
    /// not counted, the owner's own hides ignored, or timing over failed runs.
    func testMetricsCountAgreementMissesAndTiming() {
        let results = [
            result(1, stored: stored(), run: run(seconds: 10, output: output("conversation"))),
            result(2, stored: stored(), run: run(seconds: 20, output: output("media")), minutes: 20),
            result(3, stored: stored("media", ownerHidden: true), run: run(seconds: 30, output: output("conversation"), refused: 1)),
            result(4, stored: stored("media"), run: run(seconds: 40, output: output("media"))),
            result(5, stored: stored(), run: run(seconds: 50, output: nil)),
            result(6, stored: stored(), run: run(seconds: 99, output: nil, error: "rate_limited")),
        ]
        let metrics = OnDeviceTrialMetrics.compute(results, variant: .full)
        XCTAssertEqual(metrics.conversations, 6)
        XCTAssertEqual(metrics.withOutput, 4)
        XCTAssertEqual(metrics.empty, 1)
        XCTAssertEqual(metrics.failed, 1)
        XCTAssertEqual(metrics.anyRefused, 1)
        XCTAssertEqual(metrics.classification.compared, 4)
        XCTAssertEqual(metrics.classification.agreed, 2)
        XCTAssertEqual(metrics.classification.agreementRate, 0.5)
        XCTAssertEqual(metrics.classification.realCalledNot, 1)
        XCTAssertEqual(metrics.classification.notCaught, 1)
        XCTAssertEqual(metrics.classification.disagreements, ["conversation>media": 1, "media>conversation": 1])
        XCTAssertEqual(metrics.classification.ownerCompared, 1)
        XCTAssertEqual(metrics.classification.ownerAgreed, 0)
        XCTAssertEqual(metrics.errorCodes, ["rate_limited": 1])
        XCTAssertEqual(metrics.timing.count, 5)
        XCTAssertEqual(metrics.timing.medianSeconds, 30)
        XCTAssertEqual(metrics.timing.p90Seconds, 50)
        XCTAssertEqual(metrics.timing.maxSeconds, 50)
        XCTAssertEqual(metrics.timing.medianSecondsPerMinute, 3)
        XCTAssertEqual(metrics.timing.medianCalls, 3)
        XCTAssertEqual(metrics.modelNames, ["system-coreAdvanced3": 6])
        XCTAssertEqual(OnDeviceTrialMetrics.compute(results, variant: .current).conversations, 0)
    }

    func testPercentileIsNearestRank() {
        XCTAssertNil(OnDeviceTrialMetrics.percentile([], 0.5))
        XCTAssertEqual(OnDeviceTrialMetrics.percentile([4, 1, 3, 2], 0.5), 2)
        XCTAssertEqual(OnDeviceTrialMetrics.percentile([4, 1, 3, 2], 0.9), 4)
        XCTAssertEqual(OnDeviceTrialMetrics.percentile([7], 0.9), 7)
    }

    // MARK: - Export

    /// Catches: an export that loses a field the comparison needs, or that cannot be read back.
    func testExportShapeRoundTrips() throws {
        var state = OnDeviceTrialState(createdAt: 5, limit: 60, variants: [.full, .current], planned: [1, 2])
        var item = OnDeviceTrialOutput.Item(kind: "decision", text: "Lisbon first", direction: "none", dueDate: "", confidence: "high",
                                            evidence: "Lisbon first", label: "Route", subpoints: ["Porto after"], chunks: ["c1"])
        item.dueDate = "2027-03-16"
        var full = run(seconds: 12, output: OnDeviceTrialOutput(title: "Trip", gist: "Gist", classification: "conversation", items: [item],
                                                               sections: [.init(heading: "Route", items: [0])]))
        full.thermalStart = "nominal"; full.thermalEnd = "fair"
        state.results = [OnDeviceTrialResult(conversationID: 1, transcriptRev: 2, start: 0, end: 600_000, lines: 3, inputCharacters: 40,
                                             stored: stored(), runs: [full, run(.current, seconds: 6, output: nil, error: "refused")], finishedAt: 9)]
        let export = OnDeviceTrialExport.make(state, device: .init(hardware: "iPhone18,2", system: "iOS 27.2", app: "0.1.0 (1)"), now: 10)
        let data = try export.encoded()
        XCTAssertEqual(try JSONDecoder().decode(OnDeviceTrialExport.self, from: data), export)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["format", "version", "exportedAt", "device", "createdAt", "limit", "planned", "metrics", "results"])
        XCTAssertEqual(object["format"] as? String, "recap-ondevice-trial")
        XCTAssertEqual(object["planned"] as? Int, 2)
        XCTAssertEqual((object["metrics"] as? [[String: Any]])?.compactMap { $0["variant"] as? String }, ["full", "current"])
        let first = try XCTUnwrap((object["results"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(first.keys), ["conversationID", "transcriptRev", "start", "end", "lines", "inputCharacters", "stored", "runs", "finishedAt"])
        let runs = try XCTUnwrap(first["runs"] as? [[String: Any]])
        XCTAssertEqual(runs.first?["modelName"] as? String, "system-coreAdvanced3")
        XCTAssertEqual(runs.first?["contextSize"] as? Int, 8192)
        XCTAssertEqual(runs.last?["error"] as? String, "refused")
        let written = try XCTUnwrap((runs.first?["output"] as? [String: Any])?["items"] as? [[String: Any]]).first
        XCTAssertEqual(written?["label"] as? String, "Route")
        XCTAssertEqual(written?["subpoints"] as? [String], ["Porto after"])
    }

    /// Catches: the trial file written somewhere Delete does not reach, or backed up.
    func testTrialFileSavesLoadsExportsAndDeletes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trial-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = OnDeviceTrialFile(root: root)
        XCTAssertNil(try file.load())
        let state = OnDeviceTrialState(createdAt: 1, limit: 60, variants: [.full], planned: [3])
        try file.save(state)
        XCTAssertEqual(try file.load(), state)
        XCTAssertEqual(try file.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let url = try file.writeExport(Data("{}".utf8))
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, file.directory.standardizedFileURL)
        try file.removeExport()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.exportURL.path))
        _ = try file.writeExport(Data("{}".utf8))
        try file.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.directory.path))
        XCTAssertNil(try file.load())
    }

    // MARK: - The full variant

    /// Catches: the trial's windows differing from the shipping fallback's for the same model and input.
    func testFullVariantWindowsMatchTheShippingWindowing() async throws {
        let built = try input(12)
        let shipping = P7FakeSession()
        _ = try await LocalWindowing().run(built, session: shipping)
        let trial = TrialFakeSession()
        let ranges = try await OnDeviceTrialRecap().windows(built, session: trial)
        XCTAssertEqual(ranges, [0..<5, 5..<10, 10..<12])
        XCTAssertEqual(ranges.map { ([built.header] + built.templateLine + built.lines[$0].map(\.rendered)).joined(separator: "\n") }, shipping.windowPrompts)
    }

    /// Catches: duplicates kept, same-named headings not merged, promises under Auto headings, an
    /// invalid item's heading position shifting onto the wrong item, the summary call skipped, or a
    /// conversation hidden when the windows disagree.
    func testFullVariantMergesWindowsIntoTheRecapLayout() async throws {
        let built = try input(12)
        let session = TrialFakeSession()
        session.windowReply = { prompt in
            if prompt.contains("[c1 ") {
                return .init(title: "First", gist: "First part", classification: "conversation", items: [
                    self.item("Flights compared", ["c1"]),
                    self.item("Bad item", ["c99"]),
                    self.item("Book the train", ["c2"], kind: "promise"),
                    self.item("Fare about $640", ["c3", "c3"], label: "  Price  ", subpoints: [" each ", "", "nonstop", "extra"]),
                ], sections: [.init(heading: "Flights", items: [1, 2, 4]), .init(heading: "Booking", items: [3])])
            }
            if prompt.contains("[c6 ") {
                return .init(title: "Second", gist: "Second part", classification: "media", items: [
                    self.item("Flights compared", ["c6"]),
                    self.item("Porto after Lisbon", ["c7"]),
                    self.item("Sintra for a night", ["c8"]),
                    self.item("Dana asks her sister", ["c9"]),
                ], sections: [.init(heading: "  flights ", items: [1, 2]), .init(heading: "Side trips", items: [3])])
            }
            return .init(title: "Third", gist: "Third part", classification: "conversation", items: [], sections: [])
        }
        let calls = OnDeviceTrialCalls()
        let generated = try await OnDeviceTrialRecap().run(built, session: session, calls: calls)
        let output = try XCTUnwrap(generated)
        XCTAssertEqual(output.title, "Whole title")
        XCTAssertEqual(output.gist, "Whole gist")
        XCTAssertEqual(output.classification, "conversation")
        XCTAssertEqual(output.items.map(\.text), ["Flights compared", "Book the train", "Fare about $640", "Porto after Lisbon", "Sintra for a night", "Dana asks her sister"])
        XCTAssertEqual(output.items[2].label, "Price")
        XCTAssertEqual(output.items[2].subpoints, ["each", "nonstop"])
        XCTAssertEqual(output.items[2].chunks, ["c3"])
        XCTAssertEqual(output.sections, [.init(heading: "Flights", items: [0, 2, 3]), .init(heading: "Side trips", items: [4])])
        var record = OnDeviceTrialRun(variant: .full, modelName: "fake")
        calls.fill(&record)
        XCTAssertEqual(record.windowCalls, 3)
        XCTAssertEqual(record.summaryCalls, 1)
    }

    /// Catches: a refused window still letting the other windows hide the conversation, or refusals not counted.
    func testFullVariantRefusedWindowKeepsTheConversationVisible() async throws {
        let built = try input(12)
        let session = TrialFakeSession()
        session.windowReply = { prompt in
            if prompt.contains("[c6 ") { throw LocalModelError.refused }
            return .init(title: "TV", gist: "A show", classification: "media", items: [self.item("Weather tomorrow is rain", ["c1"])], sections: [])
        }
        let calls = OnDeviceTrialCalls()
        let generated = try await OnDeviceTrialRecap().run(built, session: session, calls: calls)
        let output = try XCTUnwrap(generated)
        XCTAssertEqual(output.classification, "conversation")
        var record = OnDeviceTrialRun(variant: .full, modelName: "fake")
        calls.fill(&record)
        XCTAssertEqual(record.refusedCalls, 1)
        XCTAssertEqual(record.windowCalls, 3)
    }

    /// Catches: a template outline's headings lost, or Auto rules (no promises, none for 5 items or fewer) applied to a template.
    func testFullVariantKeepsTemplateHeadingsAndShortRecapsHaveNoneUnderAuto() {
        let window = OnDeviceTrialRecap.Window(title: "T", gist: "G", classification: "conversation", items: [
            .init(kind: "promise", text: "Call Dana", direction: "i_owe", dueDate: "", confidence: "high", evidence: "e", label: "", subpoints: [], chunks: ["c1"]),
            .init(kind: "fact", text: "Rent flat", direction: "none", dueDate: "", confidence: "high", evidence: "e", label: "", subpoints: [], chunks: ["c1"]),
        ], sections: [.init(heading: "Follow-ups", items: [0]), .init(heading: "Key points", items: [1])])
        XCTAssertEqual(OnDeviceTrialRecap.merge([window], auto: false).sections.map(\.heading), ["Follow-ups", "Key points"])
        XCTAssertEqual(OnDeviceTrialRecap.merge([window], auto: true).sections, [])
    }

    // MARK: - One conversation

    /// Catches: a failed pass losing its code or calls, a failure carrying text, timing not taken, or a
    /// stop saved as a result.
    func testWorkRecordsCallsTimingAndErrorCodes() async throws {
        let built = try input(3)
        let trialCase = OnDeviceTrialCase(conversationID: 7, transcriptRev: 2, start: t0, end: t0 + 15_000, stored: stored(),
                                          currentInput: built, fullInput: built)
        let engine = TrialFakeEngine()
        engine.full.windowReply = { _ in throw LocalModelError.failed("rate_limited") }
        let clock = Box(0.0)
        let result = try await OnDeviceTrialWork.run(trialCase, variants: [.full, .current], engine: engine,
                                                     uptime: { clock.value += 2; return clock.value }, now: { 42 })
        XCTAssertEqual(result.conversationID, 7)
        XCTAssertEqual(result.lines, 3)
        XCTAssertEqual(result.finishedAt, 42)
        XCTAssertEqual(result.runs.map(\.variant), [.full, .current])
        let full = result.runs[0], current = result.runs[1]
        XCTAssertEqual(full.error, "rate_limited")
        XCTAssertNil(full.output)
        XCTAssertEqual(full.failedCalls, ["rate_limited"])
        XCTAssertEqual(full.windowCalls, 1)
        XCTAssertEqual(full.seconds, 2)
        XCTAssertEqual(full.contextSize, 90)
        XCTAssertNil(current.error)
        XCTAssertEqual(current.output?.title, "T")
        XCTAssertEqual(current.windowCalls, 1)
        XCTAssertEqual(current.summaryCalls, 0)
        XCTAssertEqual(current.modelName, "fake-system")
        let metrics = OnDeviceTrialMetrics.compute([result], variant: .full)
        XCTAssertEqual(metrics.errorCodes, ["rate_limited": 1])

        engine.full.windowReply = { _ in throw CancellationError() }
        do {
            _ = try await OnDeviceTrialWork.run(trialCase, variants: [.full], engine: engine)
            XCTFail("a stop must not produce a result")
        } catch is CancellationError {}
    }

    // MARK: - Order, progress and timeouts

    /// Catches: the longest conversation running first (nothing to show for minutes), or equal sizes losing their newest-first order.
    func testShortestConversationsRunFirstAndTiesKeepTheirOrder() {
        XCTAssertEqual(OnDeviceTrialSelection.shortestFirst([(id: 9, size: 75_000), (id: 8, size: 400), (id: 7, size: 12_000), (id: 6, size: 400)]), [8, 6, 7, 9])
        XCTAssertEqual(OnDeviceTrialSelection.shortestFirst([]), [])
    }

    /// Catches: the progress line losing the case count, or showing a call count beyond what is expected.
    func testProgressLineNamesTheCaseAndTheCall() {
        var progress = OnDeviceTrialCallProgress(variant: .full, variantNumber: 1, variantCount: 1, call: 0, expected: nil)
        XCTAssertEqual(progress.text(caseNumber: 1, caseCount: 10), "Case 1 of 10 · starting")
        progress.call = 3; progress.expected = 22
        XCTAssertEqual(progress.text(caseNumber: 1, caseCount: 10), "Case 1 of 10 · call 3 of 22")
        progress.call = 24
        XCTAssertEqual(progress.text(caseNumber: 1, caseCount: 10), "Case 1 of 10 · call 24 of 24")
        progress.variantCount = 2; progress.variant = .current; progress.expected = nil
        XCTAssertEqual(progress.text(caseNumber: 2, caseCount: 10), "Case 2 of 10 · today's recap, call 24")
    }

    /// Catches: a hung model call stopping the trial, the timeout not being recorded for that variant, and
    /// the next variant or the call progress being lost.
    func testHungCallTimesOutRecordsItAndMovesOn() async throws {
        let built = try input(3)
        let trialCase = OnDeviceTrialCase(conversationID: 7, transcriptRev: 2, start: t0, end: t0 + 15_000, stored: stored(),
                                          currentInput: built, fullInput: built)
        let engine = TrialFakeEngine()
        engine.full.windowReply = { _ in try await Task.sleep(nanoseconds: 60_000_000_000); throw CancellationError() }
        let seen = Box([OnDeviceTrialCallProgress]())
        let result = try await OnDeviceTrialWork.run(trialCase, variants: [.full, .current], engine: engine, callTimeout: 0.05,
                                                     progress: { seen.value.append($0) })
        XCTAssertEqual(result.runs.map(\.variant), [.full, .current])
        XCTAssertEqual(result.runs[0].error, OnDeviceTrialTimeout.timeoutCode)
        XCTAssertEqual(result.runs[0].failedCalls, [OnDeviceTrialTimeout.timeoutCode])
        XCTAssertNil(result.runs[0].output)
        XCTAssertNil(result.runs[1].error)
        XCTAssertNotNil(result.runs[1].output)
        XCTAssertTrue(seen.value.contains { $0.variant == .full && $0.call == 1 })
        XCTAssertEqual(seen.value.last?.variant, .current)
    }

    /// Catches: LocalWindowing swallowing a summary timeout and the trial counting its partial recap
    /// as a successful, timed run.
    func testSummaryTimeoutMarksTheVariantFailed() async throws {
        let built = try input(12)
        let trialCase = OnDeviceTrialCase(conversationID: 7, transcriptRev: 2, start: t0, end: t0 + 60_000, stored: stored(),
                                          currentInput: built, fullInput: built)
        let engine = TrialFakeEngine()
        engine.current.summaryReply = { _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw CancellationError()
        }

        let result = try await OnDeviceTrialWork.run(trialCase, variants: [.current], engine: engine, callTimeout: 0.05)
        let recorded = try XCTUnwrap(result.runs.first)
        XCTAssertEqual(recorded.error, OnDeviceTrialTimeout.timeoutCode)
        XCTAssertEqual(recorded.failedCalls, [OnDeviceTrialTimeout.timeoutCode])
        XCTAssertNil(recorded.output)
        XCTAssertEqual(recorded.summaryCalls, 1)

        let metrics = OnDeviceTrialMetrics.compute([result], variant: .current)
        XCTAssertEqual(metrics.failed, 1)
        XCTAssertEqual(metrics.withOutput, 0)
        XCTAssertEqual(metrics.timing.count, 0)
    }

    /// Catches: the timeout cutting a call that finishes in time, and a stop being turned into a timeout.
    func testTimeoutPassesFastCallsAndKeepsCancellation() async throws {
        let value = try await OnDeviceTrialTimeout.run(seconds: 5) { 42 }
        XCTAssertEqual(value, 42)
        let task = Task { try await OnDeviceTrialTimeout.run(seconds: 30) { try await Task.sleep(nanoseconds: 60_000_000_000); return 1 } }
        task.cancel()
        do { _ = try await task.value; XCTFail("a stop must throw") } catch is CancellationError {}
    }

    /// Catches: the planned call count being wrong for a conversation of several windows (3 windows and the summary).
    func testFullVariantReportsExpectedCalls() async throws {
        let session = TrialFakeSession()
        let seen = Box([Int?]())
        let calls = OnDeviceTrialCalls(report: { _, expected in seen.value.append(expected) })
        _ = try await OnDeviceTrialRecap().run(try input(12), session: session, calls: calls)
        let windows = try await OnDeviceTrialRecap().windows(try input(12), session: session).count
        XCTAssertGreaterThan(windows, 1)
        XCTAssertEqual(seen.value.compactMap { $0 }.first, windows + 1)
    }

    // MARK: - Prompts

    /// Catches: the trial prompt drifting from the shipping device definitions, or a trial file naming
    /// the model that runs off the phone (it would send transcripts to Apple's servers).
    func testTrialPromptKeepsTheShippingDefinitionsAndStaysOnThePhone() throws {
        for rule in [LocalExtractionContract.dataRule, LocalExtractionContract.nonPersonRule, LocalExtractionContract.classificationRule,
                     LocalExtractionContract.notConversationRule] {
            XCTAssertTrue(LocalExtractionContract.windowInstructions.contains(rule), rule)
            XCTAssertTrue(OnDeviceTrialContract.windowInstructions.contains(rule), rule)
        }
        XCTAssertTrue(OnDeviceTrialContract.windowInstructions.contains(RecapNaming.privateDetails))
        XCTAssertEqual(OnDeviceTrialContract.windowInstructions.components(separatedBy: RecapNaming.naming).count - 1, 1, "the naming paragraph goes once")
        let root = RepoFile.url("")
        for name in ["OnDeviceTrialAppleFM", "OnDeviceTrialRecap", "OnDeviceTrialStore", "OnDeviceTrialModels"] {
            let source = try String(contentsOf: root.appendingPathComponent("Core/Processing/OnDeviceTrial/\(name).swift"), encoding: .utf8)
            XCTAssertFalse(source.contains("PrivateCloudCompute"), name)
        }
        let apple = try String(contentsOf: root.appendingPathComponent("Core/Processing/OnDeviceTrial/OnDeviceTrialAppleFM.swift"), encoding: .utf8)
        XCTAssertTrue(apple.contains("SystemLanguageModel.default"))
    }
}

/// A fake full-variant session, counting as `P7FakeSession` does (header 5 tokens, each line 10, context 90).
final class TrialFakeSession: OnDeviceTrialSession, @unchecked Sendable {
    let contextSize = 90
    var windowReply: (String) async throws -> OnDeviceTrialWindowReply = { _ in .init(title: "T", gist: "G", classification: "conversation", items: [], sections: []) }
    var summaryReply: (String) async throws -> LocalSummaryReply = { _ in LocalSummaryReply(title: "Whole title", gist: "Whole gist") }
    func overheadTokens(_ call: LocalModelCall) async throws -> Int { 0 }
    func tokenCount(_ text: String) async throws -> Int { text.hasPrefix("\n") ? 10 : 5 }
    func window(_ prompt: String) async throws -> OnDeviceTrialWindowReply { try await windowReply(prompt) }
    func summary(_ prompt: String) async throws -> LocalSummaryReply { try await summaryReply(prompt) }
}

final class TrialFakeEngine: OnDeviceTrialEngine, @unchecked Sendable {
    let current = P7FakeSession()
    let full = TrialFakeSession()
    var modelName: String { "fake-system" }
    func isAvailable() async -> Bool { true }
    func unavailableReason() async -> String? { nil }
    func currentSession() async throws -> any LocalModelSession { current }
    func fullSession() async throws -> any OnDeviceTrialSession { full }
}
