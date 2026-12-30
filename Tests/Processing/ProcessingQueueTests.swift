import XCTest
import GRDB
@testable import Recap

/// Slice P6: queue, transport and apply. Every test says, in its name and first comment, the
/// failure it catches. No test reaches the network: sends go to `FakeProcessingHTTP`, and the
/// one real-session test answers from a `URLProtocol` stub. Keys are `TestProviderSecrets` only.
/// The fixture and fakes (`QueueFixture`, `FakeProcessingHTTP`, ...) live in `ProcessingTestSupport.swift` (P8).
final class ProcessingQueueTests: XCTestCase {
    private let one = extraction(items: [XItem(text: "The deck needs new footings")])
    /// Four long lines: the injected estimator makes each line 50K tokens, so the request splits in two parts.
    private let longLines: [(String, Int64, Int64)] = [("LONG alpha", t0, t0 + 5_000), ("LONG beta", t0 + 10_000, t0 + 15_000),
                                                       ("LONG gamma", t0 + 20_000, t0 + 25_000), ("LONG delta", t0 + 30_000, t0 + 35_000)]
    private func multipartFixture() throws -> (QueueFixture, Int64) {
        let fixture = try QueueFixture()
        fixture.estimate = { $0.contains("LONG") ? 50_000 : 1 }
        return (fixture, try fixture.conversation(longLines))
    }

    // MARK: - Crash windows

    /// Catches: a kill between any two state transitions (before the send, after the file, with
    /// the response in memory, after `received`, inside apply, after apply before the file
    /// cleanup) losing the result, applying it twice, or leaving the upload file behind.
    func testKillBetweenEveryTransitionThenRecoveryFinishesExactlyOnce() async throws {
        let points: [(String, Int, [String])] = [  // tag, uploads sent in all, attempt outcomes
            ("prepared", 1, ["unknown", "ok"]), ("fileWritten", 1, ["unknown", "ok"]), ("responded", 2, ["unknown", "ok"]),
            ("received", 1, ["ok"]), ("applying", 1, ["ok"]), ("applied", 1, ["ok"])]
        for (point, sends, outcomes) in points {
            let fixture = try QueueFixture(onDisk: true)
            let conversation = try fixture.conversation([("hello there", t0, t0 + 5_000)])
            let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
            let fired = Flag()
            let first = fixture.transport(http)
            await first.setHook { step in
                let tag: String
                switch step {
                case .prepared: tag = "prepared"; case .fileWritten: tag = "fileWritten"; case .responded: tag = "responded"
                case .received: tag = "received"; case .applying: tag = "applying"; case .applied: tag = "applied"
                }
                if tag == point && !fired.value { fired.value = true; throw SimulatedKill() }
            }
            do { try await first.launch(); XCTFail("\(point): the kill must fire") } catch is SimulatedKill {}
            if point == "applied" { XCTAssertEqual(fixture.uploadFiles().count, 1, "the file outlives a kill between commit and cleanup") }
            if point == "applying" { XCTAssertEqual(try fixture.jobs(conversation).first?.state, "received", "a kill inside apply rolls it back") }

            try fixture.reopen()  // relaunch: the database is reopened from disk, nothing in memory survives
            try await fixture.transport(http).launch()
            let jobs = try fixture.jobs(conversation)
            XCTAssertEqual(jobs.map(\.state), ["done"], point)
            XCTAssertNil(jobs[0].requestBody, point); XCTAssertNil(jobs[0].responseBody, point)
            XCTAssertEqual(try fixture.items(conversation).map(\.text), ["The deck needs new footings"], point)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 1, point)
            XCTAssertEqual(http.uploads.count, sends, point)
            XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt ORDER BY id").map { $0["outcome"] as String }, outcomes, point)
            XCTAssertEqual(fixture.uploadFiles(), [], "\(point): launch cleanup deletes the upload file")
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE ended_at IS NULL"), 0, point)
        }
    }

    /// Catches: a killed live call leaving an open attempt, a cost guessed, or the job stuck in `sending`.
    func testKilledLiveCallLeavesAnUnknownAttemptAndRequeues() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        _ = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        fixture.queue = fixture.makeQueue()
        try fixture.queue.recover()
        let attempt = try XCTUnwrap(fixture.rows("SELECT * FROM job_attempt").first)
        XCTAssertEqual(attempt["outcome"] as String?, "unknown")
        XCTAssertEqual(attempt["cost_source"] as String, "unknown")
        XCTAssertNil(attempt["cost_microusd"] as Int64?)
        XCTAssertNotNil(attempt["ended_at"] as Int64?)
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.attempts, 1); XCTAssertNotNil(job.requestBody, "every retry sends the stored bytes")
    }

    /// Catches: an `incomplete` attempt losing its cost, the retry not doubling the cap, or a
    /// kill between the two resending the original cap. The extraction input stays the same.
    func testIncompleteThenOkKeepsBothCostsAndAKillBetweenResendsTheDoubledCap() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let first = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.respond(first, "", status: "incomplete", ticks: 2_000_000_000), .requeued)
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(job.outputCap, 16_000)
        let original = try JSONSerialization.jsonObject(with: first.body) as! [String: Any]
        let doubled = try JSONSerialization.jsonObject(with: XCTUnwrap(job.requestBody)) as! [String: Any]
        XCTAssertEqual(original["max_output_tokens"] as? Int, 8_000); XCTAssertEqual(doubled["max_output_tokens"] as? Int, 16_000)
        XCTAssertEqual(input(of: first.body), input(of: try XCTUnwrap(job.requestBody)))

        fixture.queue = fixture.makeQueue()  // killed between the two attempts
        let http = FakeProcessingHTTP { _, _ in (xai(self.one, ticks: 3_000_000_000), 200, [:]) }
        try await fixture.transport(http).launch()
        let sent = try JSONSerialization.jsonObject(with: try XCTUnwrap(http.uploads.first?.body)) as! [String: Any]
        XCTAssertEqual(sent["max_output_tokens"] as? Int, 16_000)
        let attempts = try fixture.rows("SELECT outcome,cost_microusd,cost_source FROM job_attempt ORDER BY id")
        XCTAssertEqual(attempts.map { $0["outcome"] as String }, ["incomplete", "ok"])
        XCTAssertEqual(attempts.map { $0["cost_microusd"] as Int64 }, [200_000, 300_000])
        XCTAssertEqual(attempts.map { $0["cost_source"] as String }, ["provider", "provider"])
        XCTAssertEqual(try fixture.jobs(conversation).first?.state, "done")
    }

    /// The offsets of each name inside the item properties of the contract text found in `body`; nil when the
    /// contract text is not in the body exactly once.
    private func itemPropertyOffsets(_ body: Data) -> [Int]? {
        let text = String(decoding: body, as: UTF8.self)
        guard text.components(separatedBy: ExtractionContract.schema).count == 2, let schema = text.range(of: ExtractionContract.schema),
              let items = text.range(of: "\"items\":{\"type\":\"array\",\"maxItems\":120", range: schema),
              let properties = text.range(of: "\"properties\":{", range: items.upperBound..<schema.upperBound) else { return nil }
        let offsets = ["evidence", "kind", "text", "direction", "chunks", "confidence"].compactMap { name in
            text.range(of: "\"\(name)\":", range: properties.upperBound..<schema.upperBound).map { text.distance(from: text.startIndex, to: $0.lowerBound) }
        }
        return offsets.count == 6 ? offsets : nil
    }
    private func extractionStructured(_ provider: ProcessingProvider) throws -> StructuredRequest {
        StructuredRequest(model: provider.defaultModel, system: ExtractionContract.prompt, input: "Line one\nLine \"two\" / three",
                          schemaName: ProcessingQueue.schemaName, schema: try JSONDecoder().decode(ProviderJSON.self, from: Data(ExtractionContract.schema.utf8)),
                          kind: .extract, schemaText: ExtractionContract.schema)
    }

    /// Catches (R67): the doubled resend sorting the schema again or rewriting the input, a cap written with the wrong
    /// factor (xAI takes the cap, OpenRouter twice it), and a body with a missing, repeated or non-integer cap key
    /// being rewritten instead of refused.
    func testDoubledBodyChangesOnlyTheCapKeepsSchemaOrderAndRefusesOddBodies() throws {
        // These fixtures exercise the two legacy response formats; Claude Messages is covered in ClaudeProviderTests.
        for provider in [ProcessingProvider.xai, .openrouter] {
            let key = provider == .xai ? "max_output_tokens" : "max_tokens"
            let adapter: any ProviderAdapter = provider == .xai ? XAIProviderAdapter() : OpenRouterProviderAdapter()
            let body = try adapter.body(for: try extractionStructured(provider))
            let before = String(decoding: body, as: UTF8.self)
            XCTAssertTrue(before.contains("\"\(key)\":\(provider == .xai ? 8000 : 16000)"), "\(provider): built at 8000")
            let doubled = try ProcessingQueue.doubledBody(body, provider: provider, cap: 16_000)
            let after = String(decoding: doubled, as: UTF8.self)
            XCTAssertTrue(after.contains("\"\(key)\":\(provider == .xai ? 16000 : 32000)"), "\(provider): value rule")
            XCTAssertEqual(after.replacingOccurrences(of: "\"\(key)\":\(provider == .xai ? 16000 : 32000)", with: "\"\(key)\":\(provider == .xai ? 8000 : 16000)"), before,
                           "\(provider): every other byte is kept")
            let offsets = try XCTUnwrap(itemPropertyOffsets(doubled), "\(provider): the schema text is in the body, once")
            XCTAssertEqual(offsets, offsets.sorted())
            XCTAssertEqual(input(of: doubled), input(of: body)); XCTAssertEqual(input(of: doubled), "Line one\nLine \"two\" / three")
            // An old stored body (sorted schema, from before the fix) is doubled the same way and stays valid JSON.
            var old = try extractionStructured(provider); old.schemaText = nil
            let oldDoubled = try ProcessingQueue.doubledBody(try adapter.body(for: old), provider: provider, cap: 16_000)
            XCTAssertNoThrow(try JSONSerialization.jsonObject(with: oldDoubled))
            // Odd bodies throw, which `receive` turns into a failed job.
            let needle = "\"\(key)\":"
            XCTAssertThrowsError(try ProcessingQueue.doubledBody(Data(before.replacingOccurrences(of: needle, with: "\"other\":").utf8), provider: provider, cap: 16_000), "\(provider): missing")
            XCTAssertThrowsError(try ProcessingQueue.doubledBody(Data(before.replacingOccurrences(of: "\"stream\":false", with: "\"stream\":false,\(needle)1").utf8), provider: provider, cap: 16_000), "\(provider): twice")
            XCTAssertThrowsError(try ProcessingQueue.doubledBody(Data(before.replacingOccurrences(of: needle, with: needle + "\"8000\",\"x\":").utf8), provider: provider, cap: 16_000), "\(provider): not an integer")
            XCTAssertThrowsError(try ProcessingQueue.doubledBody(Data("[]".utf8), provider: provider, cap: 16_000))
        }
    }

    /// Catches `ProcessingQueue` building the request without the carrier: after prepare and the upload write, the
    /// stored row, the prepared body and the upload file all hold the ordered schema bytes (both providers).
    func testStoredBodyPreparedBodyAndUploadFileKeepTheOrderedSchema() throws {
        // These fixtures exercise the two legacy response formats; Claude Messages is covered in ClaudeProviderTests.
        for provider in [ProcessingProvider.xai, .openrouter] {
            let fixture = try QueueFixture()
            fixture.settings = provider == .xai ? fixture.settings : .init(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low")
            let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
            let prepared = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
            XCTAssertTrue(fixture.uploadFiles().isEmpty, "prepare alone writes no file")
            let file = try fixture.queue.writeUpload(prepared)
            XCTAssertEqual(file, fixture.queue.uploadFile(for: prepared.jobKey))
            let stored = try XCTUnwrap(try fixture.jobs(conversation).first?.requestBody)
            for (name, bytes) in [("job.request_body", stored), ("prepared.body", prepared.body), ("upload file", try Data(contentsOf: file))] {
                let offsets = itemPropertyOffsets(bytes)
                XCTAssertNotNil(offsets, "\(provider) \(name): ordered schema bytes present once")
                XCTAssertEqual(offsets, offsets?.sorted(), "\(provider) \(name)")
            }
            XCTAssertEqual(stored, prepared.body); XCTAssertEqual(try Data(contentsOf: file), stored)
        }
    }

    /// Catches an import's text leaking into a pendant conversation's extraction (R118): an imported recording that
    /// overlaps the conversation in time must reach neither the request body nor `job_input`.
    func testPendantExtractionInputExcludesAnOverlappingImport() throws {
        let fixture = try QueueFixture()
        try fixture.write { db in
            try db.execute(sql: "INSERT INTO outside_import(id,uid,kind,door,recorded_at,time_source,state,created_at) VALUES(7,'imp-7','audio','picker',0,'owner','ready',0)")
            try db.execute(sql: "INSERT INTO segment(id,start_time,uid,import_id) VALUES(2,0,'00000000-0000-0000-0000-000000000002',7)")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(2,?,?,'IMPORTTEXT secret words','fixture')", arguments: [Double(t0 + 2_000) / 1000, Double(t0 + 3_000) / 1000])
        }
        let conversation = try fixture.conversation([("pendant words", t0, t0 + 5_000)])
        let prepared = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertTrue(input(of: prepared.body).contains("pendant words"))
        XCTAssertFalse(String(decoding: prepared.body, as: UTF8.self).contains("IMPORTTEXT"))
        XCTAssertFalse(String(decoding: try XCTUnwrap(try fixture.jobs(conversation).first?.requestBody), as: UTF8.self).contains("IMPORTTEXT"))
        XCTAssertEqual(try fixture.inputs(prepared.jobID).spans, [[t0, t0 + 5_000]], "job_input holds only the pendant line's span")
        XCTAssertEqual(try fixture.store.transcriptLines(startTime: t0, endTime: t0 + 6_000).map(\.text), ["pendant words"])
    }

    /// Catches: a second `incomplete` retrying forever instead of failing plainly (R67).
    func testSecondIncompleteFails() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        XCTAssertEqual(try fixture.respond(try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first)), "", status: "incomplete"), .requeued)
        XCTAssertEqual(try fixture.respond(try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first)), "", status: "incomplete"), .failed)
        XCTAssertEqual(try fixture.jobs(conversation).first?.state, "failed")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE outcome='incomplete' AND cost_microusd IS NOT NULL"), 2)
    }

    // MARK: - Apply

    /// Catches: the same result applied twice (a duplicate delivery or a second run for one job).
    func testDuplicateResultIsRejected() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let prepared = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.respond(prepared, one), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        XCTAssertEqual(try fixture.respond(prepared, one), .ignored, "a second delivery of the same attempt changes nothing")
        XCTAssertEqual(try fixture.queue.applyReady(), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 1)
        XCTAssertEqual(try fixture.items(conversation).count, 1)
        XCTAssertThrowsError(try fixture.database.queue.write { db in
            try db.execute(sql: "INSERT INTO run(job_id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(?,'extract','x',0,'xai','m',1,1,'cloud',0)", arguments: [prepared.jobID])
        }, "run.job_id UNIQUE rejects a second run for the job")
    }

    /// Catches: re-extraction replacing or rewording owner-touched items, inserting a repeat of
    /// a KEEP item it was told about, or losing an item the new run no longer finds.
    func testFrozenItemsSurviveReExtraction() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("one", t0, t0 + 5_000), ("two", t0 + 10_000, t0 + 15_000), ("three", t0 + 20_000, t0 + 25_000)])
        try fixture.extract(conversation, extraction(items: [XItem(text: "Confirmed fact"), XItem(kind: "decision", text: "Edited decision", chunks: ["c2"]), XItem(text: "Untouched", chunks: ["c3"])]))
        let before = try fixture.items(conversation)
        try fixture.store.confirm(uid: before[0].uid)
        try fixture.store.edit(uid: before[1].uid, changes: .init(kind: "decision", text: "Owner's words", evidence: "", direction: "none", personID: nil, threadID: nil, dueDate: ""))
        try fixture.reextract(conversation, model: "grok-4.7-b")
        let job = try XCTUnwrap(fixture.desired(conversation).first)
        let prepared = try fixture.prepare(job)
        XCTAssertTrue(input(of: prepared.body).contains("KEEP (owner-confirmed; do not re-emit; set same_as if found again): i\(before[0].id) fact \"Confirmed fact\""))
        try fixture.respond(prepared, extraction(items: [XItem(text: "Confirmed fact again", sameAs: "i\(before[0].id)"), XItem(text: "Brand new", chunks: ["c3"])]))
        try fixture.queue.applyReady()
        let after = try fixture.items(conversation)
        XCTAssertEqual(after.map(\.text), ["Confirmed fact", "Owner's words", "Brand new"])
        XCTAssertEqual(after[0].uid, before[0].uid); XCTAssertEqual(after[0].ownerState, "confirmed"); XCTAssertEqual(after[0].runID, before[0].runID)
        XCTAssertEqual(after[0].lastSeenRunID, try fixture.rows("SELECT id FROM run WHERE job_id=?", [job.id]).first?["id"] as Int64?)
        XCTAssertEqual(after[1].ownerState, "edited"); XCTAssertEqual(after[1].sources, before[1].sources)
    }

    /// Catches: an owner action after the request went out being overridden by the result. A
    /// paraphrase of a now-confirmed or now-dropped item is held in Review with `dup_of`; a
    /// repeat of a dropped item's exact words is discarded.
    func testOwnerActsAfterSendThenParaphraseIsHeldWithDupOf() throws {
        for action in ["confirm", "drop"] {
            let fixture = try QueueFixture()
            let conversation = try fixture.conversation([("We will paint the shed", t0, t0 + 5_000)])
            try fixture.extract(conversation, extraction(items: [XItem(kind: "promise", text: "Paint the shed")]))
            let original = try XCTUnwrap(fixture.items(conversation).first)
            try fixture.reextract(conversation, model: "grok-4.7-b")
            let prepared = try fixture.prepare(try XCTUnwrap(fixture.desired(conversation).first))
            XCTAssertFalse(input(of: prepared.body).contains("KEEP"), "untouched when the request was built")
            if action == "confirm" { try fixture.store.confirm(uid: original.uid) } else { try fixture.store.drop(uid: original.uid) }
            try fixture.respond(prepared, extraction(items: [XItem(kind: "promise", text: "We'll get the shed painted"),
                                                              XItem(kind: "promise", text: "paint the SHED!")]))
            try fixture.queue.applyReady()
            let items = try fixture.items(conversation)
            let paraphrase = try XCTUnwrap(items.first { $0.text == "We'll get the shed painted" }, action)
            XCTAssertEqual(paraphrase.dupOf, original.id, action)
            XCTAssertEqual(items.first { $0.uid == original.uid }?.ownerState, action == "confirm" ? "confirmed" : "dropped")
            if action == "drop" { XCTAssertNil(items.first { $0.text == "paint the SHED!" }, "normalized text of a dropped item is discarded") }
        }
    }

    /// Catches: a result applied through today's transcript instead of the saved source map, so a
    /// replaced chunk would lose or move its citation (R1).
    func testResultAppliesThroughTheSavedMapAfterTheTranscriptWasReplaced() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Original words here", t0, t0 + 5_000)])
        let prepared = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        try fixture.database.queue.write { db in
            try db.execute(sql: "DELETE FROM transcript_chunk")
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,'original words here','upgrade')", arguments: [Double(t0) / 1000, Double(t0 + 5_000) / 1000])
            try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'replaced',?,?,0,0)", arguments: [t0, t0 + 5_000])
        }
        try fixture.builder.drain()
        XCTAssertEqual(try fixture.count("SELECT transcript_rev FROM conversation WHERE id=?", [conversation]), 0)
        XCTAssertEqual(try fixture.respond(prepared, one), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        let source = try XCTUnwrap(fixture.items(conversation).first?.sources.first)
        XCTAssertEqual(source.quote, "Original words here")
        XCTAssertEqual(source.startTime, t0); XCTAssertEqual(source.endTime, t0 + 5_000); XCTAssertEqual(source.segmentID, 1)
    }

    /// Catches: apply leaving bodies behind, or deleting the inputs Forget needs (R56 a).
    func testAfterApplyJobIsDoneBodiesClearedAndInputsKept() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        try fixture.extract(conversation, one)
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(job.state, "done")
        XCTAssertNil(job.requestBody); XCTAssertNil(job.sourceMap); XCTAssertNil(job.responseBody)
        XCTAssertEqual(try fixture.inputs(job.id).spans, [[t0, t0 + 5_000]])
        XCTAssertEqual(try fixture.inputs(job.id).people, [1])
        let summary = try XCTUnwrap(fixture.store.summary(scope: "conversation", key: String(conversation)))
        XCTAssertEqual(summary.body, "{\"continues_previous\":false,\"gist\":\"Gist\",\"looks_like_two\":false,\"title\":\"Title\"}")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM rollup_input"), 2, "the day and its week are bumped")
    }

    /// Catches: apply deleting a person a done job's `job_input` still names (Forget could then not
    /// find what named it, R57 d), or keeping it forever once nothing names it.
    func testPersonNamedOnlyByInputsSurvivesUntilNothingNamesIt() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Zed said hi", t0, t0 + 5_000)])
        try fixture.extract(conversation, extraction(people: [("np1", "Zed")], items: [XItem(text: "Zed said hi", person: "np1")]))
        let zed = try XCTUnwrap(fixture.rows("SELECT id FROM person WHERE name='Zed'").first?["id"] as Int64?)
        try fixture.reextract(conversation, model: "grok-4.7-b")
        try fixture.extract(conversation, extraction(items: [XItem(text: "Someone said hi")]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE person_id=?", [zed]), 0, "the apply removed its last link")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM person WHERE id=?", [zed]), 1, "a done job's job_input still names Zed")
        try fixture.reextract(conversation, model: "grok-4.7-c")
        let prepared = try fixture.prepare(try XCTUnwrap(fixture.desired(conversation).first))
        try fixture.database.queue.write { try $0.execute(sql: "DELETE FROM job_input WHERE person_id=?", arguments: [zed]) } // as a Forget would
        try fixture.respond(prepared, extraction(items: [XItem(text: "Someone said hi")]))
        try fixture.queue.applyReady()
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM person WHERE id=?", [zed]), 0, "deleted once no input names it")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM person WHERE is_self=1"), 1)
    }

    // MARK: - Generations and parts (R28, R53, R60)

    /// Catches: completion order overriding request order. The older generation finishing last is
    /// recorded with `applied = 0` and its cost, and does not replace the newer result.
    func testOlderGenerationFinishingLastGetsAppliedZero() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let older = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        try fixture.changeSettings(model: "grok-4.7-b")
        try fixture.extract(conversation, extraction(title: "Newer", items: [XItem(text: "Newer item")]))
        XCTAssertEqual(try fixture.respond(older, extraction(title: "Older", items: [XItem(text: "Older item")]), ticks: 5_000_000_000), .drained)
        let job = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == older.jobID })
        XCTAssertEqual(job.state, "superseded"); XCTAssertNil(job.responseBody); XCTAssertNil(job.requestBody); XCTAssertNil(job.sourceMap)
        XCTAssertEqual(try fixture.rows("SELECT applied FROM run WHERE job_id=?", [older.jobID]).map { $0["applied"] as Int }, [0])
        XCTAssertEqual(try fixture.rows("SELECT cost_microusd FROM job_attempt WHERE job_id=?", [older.jobID]).map { $0["cost_microusd"] as Int64 }, [500_000])
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["Newer item"])
        XCTAssertTrue(try XCTUnwrap(fixture.store.summary(scope: "conversation", key: String(conversation))).body.contains("Newer"))
    }

    /// Catches: building part 2 un-desiring part 1, or parts landing in different generations.
    func testQueuingPart2LeavesPart1Desired() throws {
        let (fixture, conversation) = try multipartFixture()
        let part1 = try XCTUnwrap(fixture.jobs(conversation).first)
        _ = try fixture.prepare(part1)
        let jobs = try fixture.jobs(conversation)
        XCTAssertEqual(jobs.map(\.part), [1, 2])
        XCTAssertEqual(jobs.map(\.parts), [2, 2])
        XCTAssertEqual(jobs.map(\.desired), [true, true])
        XCTAssertEqual(Set(jobs.map(\.generation)).count, 1)
        XCTAssertEqual(jobs.map(\.state), ["sending", "queued"])
        XCTAssertNotNil(jobs[1].requestBody, "every part is built in the transaction that freezes the generation")
        XCTAssertEqual(jobs[1].key, ConversationBuilder.jobKeys(target: String(conversation), part: 2, inputRev: 0, settings: fixture.settings).key)
        XCTAssertTrue(input(of: try XCTUnwrap(jobs[1].requestBody)).contains("LONG gamma"))
    }

    /// Catches: a split conversation applied before every part is in (flow 4 step 2).
    func testMultipartAppliesOnlyWhenAllPartsAreIn() throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let p2 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).last))
        XCTAssertEqual(try fixture.respond(p1, extraction(title: "Part one", people: [("np1", "Ann")], items: [XItem(text: "First half", person: "np1")])), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 0)
        XCTAssertEqual(try fixture.items(conversation).count, 0)
        XCTAssertEqual(try fixture.respond(p2, extraction(title: "Part two", people: [("np1", "ann")], items: [XItem(text: "Second half", chunks: ["c2"], person: "np1")])), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done", "done"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE applied=1"), 2)
        let items = try fixture.items(conversation)
        XCTAssertEqual(items.map(\.text), ["First half", "Second half"])
        XCTAssertEqual(items[1].sources.first?.quote, "LONG delta", "part 2's c2 resolves through part 2's own map")
        XCTAssertEqual(Set(items.compactMap(\.personID)).count, 1, "np refs with one name across parts are one new person")
        XCTAssertTrue(try XCTUnwrap(fixture.store.summary(scope: "conversation", key: String(conversation))).body.contains("Part one"))
    }

    /// Catches (R53, R60): a settings change re-keying one part, sending a superseded part, or
    /// holding part 1's late response until part 2 arrives. Part 2 is never sent; part 1's response
    /// is recorded with `applied = 0` and its cost in the receiving transaction, bodies gone.
    func testSettingsChangeWhilePart1SendingAndPart2Queued() throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let oldPart2 = try XCTUnwrap(fixture.jobs(conversation).last)
        try fixture.changeSettings(model: "grok-4.7-b")
        let jobs = try fixture.jobs(conversation)
        XCTAssertEqual(jobs.first { $0.id == oldPart2.id }?.state, "superseded")
        XCTAssertNil(jobs.first { $0.id == oldPart2.id }?.requestBody)
        XCTAssertNil(try fixture.queue.prepare(jobID: oldPart2.id, gate: { true }), "a superseded part is never sent")
        let fresh = try XCTUnwrap(jobs.first { $0.model == "grok-4.7-b" })
        XCTAssertEqual(fresh.state, "queued"); XCTAssertTrue(fresh.desired)
        XCTAssertEqual(try fixture.respond(p1, one, ticks: 7_000_000_000), .drained)
        let part1 = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == p1.jobID })
        XCTAssertEqual(part1.state, "superseded"); XCTAssertNil(part1.requestBody); XCTAssertNil(part1.sourceMap); XCTAssertNil(part1.responseBody)
        XCTAssertEqual(try fixture.rows("SELECT applied FROM run WHERE job_id=?", [p1.jobID]).map { $0["applied"] as Int }, [0])
        XCTAssertEqual(try fixture.rows("SELECT cost_microusd FROM job_attempt WHERE job_id=?", [p1.jobID]).map { $0["cost_microusd"] as Int64 }, [700_000])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [oldPart2.id]), 0)
        // The new generation goes out whole under the new settings.
        _ = try fixture.prepare(fresh)
        XCTAssertEqual(try fixture.jobs(conversation).filter { $0.model == "grok-4.7-b" }.map(\.part), [1, 2])
    }

    /// Catches: a part of a stale generation (its conversation's revision moved on) waiting for a
    /// sibling still in flight, instead of draining as soon as it lands (R60).
    func testStaleGenerationPartsDrainOnTheirOwn() throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let p2 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).last))
        try fixture.database.queue.write { try $0.execute(sql: "UPDATE conversation SET transcript_rev=transcript_rev+1 WHERE id=?", arguments: [conversation]) }
        XCTAssertEqual(try fixture.respond(p1, one), .drained)
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["superseded", "sending"])
        XCTAssertEqual(try fixture.respond(p2, one), .drained)
        XCTAssertEqual(try fixture.rows("SELECT applied FROM run ORDER BY id").map { $0["applied"] as Int }, [0, 0])
        XCTAssertEqual(try fixture.items(conversation).count, 0)
    }

    /// Catches: a received part of a superseded generation applying with (or waiting for) a part
    /// that lands after the settings change.
    func testSettingsChangeWhilePart1ReceivedAndPart2SendingAppliesNeither() throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let p2 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).last))
        XCTAssertEqual(try fixture.respond(p1, one), .received)
        try fixture.changeSettings(model: "grok-4.7-b")
        XCTAssertEqual(try fixture.queue.applyReady(), 1, "part 1 drains on its own")
        XCTAssertEqual(try fixture.respond(p2, one), .drained)
        XCTAssertEqual(try fixture.rows("SELECT applied FROM run ORDER BY id").map { $0["applied"] as Int }, [0, 0])
        XCTAssertNil(try fixture.store.summary(scope: "conversation", key: String(conversation)))
        XCTAssertEqual(try fixture.items(conversation).count, 0)
    }

    /// Catches: a settings change before any part reached the provider leaving an old part
    /// queued, or the new generation going out with fewer parts.
    func testSettingsChangeBeforeAnyPartIsSentSupersedesTheOldGenerationWhole() throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.queue.receive(p1, .offline, pauses: fixture.pauses), .requeued, "never reached the provider")
        let old = try fixture.jobs(conversation)
        XCTAssertEqual(old.map(\.state), ["queued", "queued"])
        try fixture.changeSettings(model: "grok-4.7-b")
        let after = try fixture.jobs(conversation)
        XCTAssertEqual(after.filter { $0.model == "grok-4.7" }.map(\.state), ["superseded", "superseded"])
        XCTAssertEqual(after.filter { $0.model == "grok-4.7" }.compactMap(\.requestBody).count, 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_input WHERE job_id IN (?,?)", [old[0].id, old[1].id]), 0)
        _ = try fixture.prepare(try XCTUnwrap(after.first { $0.model == "grok-4.7-b" }))
        XCTAssertEqual(try fixture.jobs(conversation).filter { $0.model == "grok-4.7-b" }.map(\.parts), [2, 2])
    }

    /// Catches: a settings change re-keying or re-queuing a single part. Going back to the first
    /// settings revives that generation whole (every part, rebuilt), with the same keys.
    func testNoSettingsChangeRekeysOrRequeuesASinglePart() throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        _ = try fixture.queue.receive(p1, .offline, pauses: fixture.pauses)
        let keys = Dictionary(uniqueKeysWithValues: try fixture.jobs(conversation).map { ($0.id, $0.key) })
        try fixture.changeSettings(model: "grok-4.7-b")
        try fixture.changeSettings(model: "grok-4.7")
        let jobs = try fixture.jobs(conversation)
        for job in jobs where keys[job.id] != nil { XCTAssertEqual(job.key, keys[job.id], "keys never change") }
        let first = jobs.filter { keys[$0.id] != nil }
        XCTAssertEqual(first.map(\.state), ["queued", "queued"], "both parts come back together")
        XCTAssertEqual(first.map(\.desired), [true, true])
        XCTAssertEqual(first.compactMap(\.requestBody).count, 0, "rebuilt whole before it is sent again")
        XCTAssertEqual(jobs.filter { $0.model == "grok-4.7-b" }.map(\.state), ["superseded"])
        XCTAssertEqual(jobs.count, 3, "no new row for an old part")
        for generation in Set(jobs.map(\.generation)) {
            let states = Set(jobs.filter { $0.generation == generation }.map(\.state))
            XCTAssertFalse(states.contains("superseded") && states.contains("queued"), "a generation is never split between states")
        }
    }

    /// Catches: "On-device only" turned on between part 1 and part 2 still sending part 2, or the
    /// in-flight part 1 not being cancelled (R53, flow 11).
    func testOnDeviceOnlyBetweenPartsSendsNoFurtherPart() async throws {
        let (fixture, conversation) = try multipartFixture()
        let started = expectation(description: "part 1 is in flight")
        let http = FakeProcessingHTTP { _, _ in
            started.fulfill()
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return (xai(self.one), 200, [:])
        }
        let onDevice = Flag()
        let transport = fixture.transport(http, onDevice: onDevice, maxLive: 1)
        let pass = Task { try await transport.run() }
        await fulfillment(of: [started], timeout: 10)
        onDevice.value = true
        await transport.onDeviceOnlyChanged()
        try await pass.value
        try await transport.run()
        XCTAssertEqual(http.uploads.count, 1)
        XCTAssertTrue(input(of: http.uploads[0].body).contains("LONG alpha"))
        let jobs = try fixture.jobs(conversation)
        XCTAssertEqual(jobs.map(\.state), ["queued", "queued"])
        XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt").map { $0["outcome"] as String }, ["unknown"])
        XCTAssertEqual(jobs[0].attempts, 0, "a cancel by the switch is not a counted attempt")
        XCTAssertNil(try fixture.queue.prepare(jobID: jobs[1].id, gate: { !onDevice.value }))
        XCTAssertEqual(fixture.uploadFiles(), [])
    }

    // MARK: - Input dependencies (R51 a, R57 a, R58)

    /// Catches: a request transaction missing an input dependency. Golden fixture: B's second
    /// extraction carries its own span, PREVIOUS A's span, every source of its KEEP and DROPPED
    /// items, every person and topic listed, and the inputs of the runs behind A's summary and
    /// behind the KEEP and DROPPED items; each written once.
    func testRequestTransactionWritesJobInputGolden() throws {
        let fixture = try QueueFixture()
        let a = try fixture.conversation([("Dan and the deck", t0, t0 + 5_000)])
        try fixture.extract(a, extraction(people: [("np1", "Dan")], threads: [("nt1", "Deck")], items: [XItem(text: "Deck talk", person: "np1", thread: "nt1")]))
        let b = try fixture.conversation([("keep this", t0 + 600_000, t0 + 605_000), ("drop this", t0 + 610_000, t0 + 615_000)])
        try fixture.extract(b, extraction(items: [XItem(text: "Keep me"), XItem(kind: "decision", text: "Drop me", chunks: ["c2"])]))
        let items = try fixture.items(b)
        try fixture.store.confirm(uid: items[0].uid); try fixture.store.drop(uid: items[1].uid)
        try fixture.reextract(b, model: "grok-4.7-b")
        let job = try XCTUnwrap(fixture.desired(b).first)
        let prepared = try fixture.prepare(job)
        let text = input(of: prepared.body)
        XCTAssertTrue(text.contains("PREVIOUS: 2:02 PM-2:02 PM \"Title\" | Gist"))
        XCTAssertTrue(text.contains("KEEP") && text.contains("DROPPED"))
        let dan = try XCTUnwrap(fixture.rows("SELECT id FROM person WHERE name='Dan'").first?["id"] as Int64?)
        let deck = try XCTUnwrap(fixture.rows("SELECT id FROM thread WHERE title='Deck'").first?["id"] as Int64?)
        let inputs = try fixture.inputs(job.id)
        XCTAssertEqual(inputs.spans, [[t0, t0 + 5_000], [t0 + 600_000, t0 + 605_000], [t0 + 600_000, t0 + 615_000], [t0 + 610_000, t0 + 615_000]])
        XCTAssertEqual(inputs.people, [1, dan].sorted())
        XCTAssertEqual(inputs.threads, [deck])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM (SELECT 1 FROM job_input WHERE job_id=? GROUP BY start_time,end_time,person_id,thread_id HAVING count(*)>1)", [job.id]), 0)
    }

    /// Catches: derived text losing its provenance (R57 a, c). A's span reaches B through B's
    /// PREVIOUS line; when B's applied gist is C's PREVIOUS, C carries B's and A's spans; and a
    /// run's inputs are read over every part of its generation (B here is split in two).
    func testInputsAreTransitiveAndReadOverEveryPartOfAGeneration() throws {
        let fixture = try QueueFixture()
        fixture.estimate = { $0.contains("LONG") ? 50_000 : 1 }
        let a = try fixture.conversation([("marker words", t0, t0 + 5_000)])
        try fixture.extract(a, extraction(title: "A", items: [XItem(text: "A item")]))
        let bLines = longLines.map { ($0.0, $0.1 + 600_000, $0.2 + 600_000) }
        let b = try fixture.conversation(bLines)
        let b1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(b).first))
        let b2 = try fixture.prepare(try XCTUnwrap(fixture.jobs(b).last))
        XCTAssertTrue(try fixture.inputs(b1.jobID).spans.contains([t0, t0 + 5_000]), "A's span through B's PREVIOUS line")
        try fixture.database.queue.write { try $0.execute(sql: "INSERT INTO job_input(job_id,start_time,end_time) VALUES(?,1,2)", arguments: [b2.jobID]) }
        try fixture.respond(b1, extraction(title: "B", items: [XItem(text: "B one")]))
        try fixture.respond(b2, extraction(title: "B", items: [XItem(text: "B two")]))
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        let c = try fixture.conversation([("later", t0 + 1_200_000, t0 + 1_205_000)])
        let job = try XCTUnwrap(fixture.jobs(c).first)
        let prepared = try fixture.prepare(job)
        XCTAssertTrue(input(of: prepared.body).contains("PREVIOUS: 2:12 PM-2:12 PM \"B\""))
        let spans = try fixture.inputs(job.id).spans
        XCTAssertTrue(spans.contains([t0 + 600_000, t0 + 635_000]), "B's span")
        XCTAssertTrue(spans.contains([t0, t0 + 5_000]), "A's span, through B's gist")
        XCTAssertTrue(spans.contains([1, 2]), "an input only part 2 of B's generation recorded")
    }

    /// Catches: a KEEP item's provenance lost on re-extraction (R57 a). The run that made the
    /// item carries a marker span nothing else names; the new request's inputs must hold it.
    func testKeepItemAddsTheInputsOfTheRunThatMadeIt() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("keep this", t0, t0 + 5_000)])
        try fixture.extract(conversation, extraction(items: [XItem(text: "Keep me")]))
        let first = try XCTUnwrap(fixture.jobs(conversation).first)
        try fixture.database.queue.write { try $0.execute(sql: "INSERT INTO job_input(job_id,start_time,end_time) VALUES(?,7,8)", arguments: [first.id]) }
        try fixture.store.confirm(uid: try XCTUnwrap(fixture.items(conversation).first).uid)
        try fixture.reextract(conversation, model: "grok-4.7-b")
        let job = try XCTUnwrap(fixture.desired(conversation).first)
        let prepared = try fixture.prepare(job)
        XCTAssertTrue(input(of: prepared.body).contains("KEEP"))
        XCTAssertTrue(try fixture.inputs(job.id).spans.contains([7, 8]), "the KEEP item's run inputs")
    }

    /// Catches: a PREVIOUS line built from a conversation with no summary (a changed group
    /// awaiting extraction, R58), or its span recorded though nothing of it went in.
    func testPreviousLineLeftOutWhenTheConversationBeforeHasNoSummary() throws {
        let fixture = try QueueFixture()
        _ = try fixture.conversation([("earlier", t0, t0 + 5_000)])
        let b = try fixture.conversation([("later", t0 + 600_000, t0 + 605_000)])
        let job = try XCTUnwrap(fixture.jobs(b).first)
        let prepared = try fixture.prepare(job)
        XCTAssertFalse(input(of: prepared.body).contains("PREVIOUS:"))
        // R173: a pause under 10 min is soft, so the earlier conversation's last lines go in as
        // BEFORE THE PAUSE context (its transcript, not a summary) and their span is recorded.
        XCTAssertTrue(input(of: prepared.body).contains("BEFORE THE PAUSE:"))
        XCTAssertEqual(try fixture.inputs(job.id).spans, [[t0, t0 + 5_000], [t0 + 600_000, t0 + 605_000]])
    }

    // MARK: - Transport, wire and provider rules

    /// Catches: the send-time request differing from what the adapter builds, the key reaching
    /// the stored body, the upload file or the URL, or the file holding other bytes than the row.
    func testSendTimeRequestMatchesAdapterAndKeyIsOnlyInAuthorization() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        var stored: Data?
        let transport = fixture.transport(http)
        await transport.setHook { step in
            if case .fileWritten = step { stored = try? fixture.jobs(conversation).first?.requestBody }
        }
        try await transport.run()
        let (request, body) = try XCTUnwrap(http.uploads.first)
        XCTAssertEqual(body, stored)
        XCTAssertEqual(request.url, URL(string: "https://api.x.ai/v1/responses"))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(TestProviderSecrets.value)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.timeoutInterval, 900)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(TestProviderSecrets.value))
        XCTAssertFalse(request.url!.absoluteString.contains(TestProviderSecrets.value))
        let structured = StructuredRequest(model: "grok-4.7", system: ExtractionContract.prompt, input: input(of: body), schemaName: ProcessingQueue.schemaName,
                                           schema: try JSONDecoder().decode(ProviderJSON.self, from: Data(ExtractionContract.schema.utf8)), kind: .extract,
                                           promptVersion: ExtractionContract.promptVersion, schemaVersion: ExtractionContract.schemaVersion, schemaText: ExtractionContract.schema)
        let adapter = try XAIProviderAdapter().request(for: structured, key: TestProviderSecrets.value)
        XCTAssertEqual(adapter.httpBody, body, "the stored bytes are the adapter's bytes")
        XCTAssertEqual(adapter.url, request.url); XCTAssertEqual(adapter.allHTTPHeaderFields, request.allHTTPHeaderFields)
        let everything = try fixture.rows("SELECT * FROM job").map { $0.description }.joined() + (try fixture.rows("SELECT * FROM job_attempt").map { $0.description }.joined())
        XCTAssertFalse(everything.contains(TestProviderSecrets.value))
    }

    /// Catches: the production transport session following a redirect with the bearer key
    /// (carried note: build it through `ProviderHTTPSession.make` from a configuration only).
    func testProductionTransportRefusesRedirects() async throws {
        let token = UUID().uuidString
        TransportRedirectStub.install(token: token)
        defer { TransportRedirectStub.remove(token: token) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransportRedirectStub.self]
        configuration.httpAdditionalHeaders = ["X-Recap-Test": token]
        let http = URLSessionProcessingHTTP(configuration: configuration)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("p6-redirect-\(token).json")
        try Data("{}".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let (data, response) = try await http.upload(ProcessingWire.request(provider: .openrouter, key: TestProviderSecrets.value), fromFile: file)
        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(data, TransportRedirectStub.body)
        XCTAssertEqual(TransportRedirectStub.hosts(token: token), ["openrouter.ai"], "no request reached the redirect target")
        let (_, probe) = try await http.get(OpenRouterRoutingPolicy.endpointRequest(model: "x-ai/grok-4.7", key: TestProviderSecrets.value))
        XCTAssertEqual(probe.statusCode, 302)
        XCTAssertEqual(TransportRedirectStub.hosts(token: token), ["openrouter.ai", "openrouter.ai"])
    }

    /// Catches (R78, carried note): a routing miss retried more than twice, the count lost across
    /// a relaunch, an inference resend after two retries, or the probe's pause not persisted.
    func testRoutingMissRetriesTwiceThenProbesAndPausesWithoutResending() async throws {
        let fixture = try QueueFixture()
        fixture.settings = .init(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low")
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in (Data("{\"error\":{\"code\":503}}".utf8), 503, ["Retry-After": "0"]) }
        http.probe = { _ in (Data("{\"data\":{\"endpoints\":[{\"provider_name\":\"collects\"}]}}".utf8), 200) }
        // One send, then a relaunch: the count survives in the row.
        let first = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.queue.receive(first, .response(status: 503, data: Data(), headers: ["Retry-After": "0"]), pauses: fixture.pauses), .requeued)
        XCTAssertEqual(ProcessingQueue.routing(try fixture.jobs(conversation).first?.error), .init(retries: 1, probe: false))
        fixture.queue = fixture.makeQueue()
        try await fixture.transport(http).run()
        XCTAssertEqual(http.uploads.count, 2, "two more sends: the second retry, then the miss that triggers the probe")
        XCTAssertEqual(http.probes.count, 1)
        XCTAssertEqual(http.probes.first?.url?.absoluteString, "https://openrouter.ai/api/v1/models/x-ai/grok-4.7/endpoints")
        XCTAssertEqual(fixture.pauses.pause(provider: .openrouter, model: "x-ai/grok-4.7"), .dataCollectionDenied)
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(ProcessingQueue.routing(job.error), .init(retries: 2, probe: true))
        for upload in http.uploads {
            let provider = (try JSONSerialization.jsonObject(with: upload.body) as! [String: Any])["provider"] as! [String: Any]
            XCTAssertEqual(provider["data_collection"] as? String, "deny")
        }
        try await fixture.transport(http).run()
        XCTAssertEqual(http.uploads.count, 3 - 1, "paused: nothing more is sent")
        // The owner chooses the model again: it is probed again, never resent first.
        fixture.pauses.clearModel(.openrouter, model: "x-ai/grok-4.7")
        http.probe = { _ in (Data(), 500) }
        try await fixture.transport(http).run()
        XCTAssertEqual(http.uploads.count, 2); XCTAssertEqual(http.probes.count, 2)
        XCTAssertNil(fixture.pauses.pause(provider: .openrouter, model: "x-ai/grok-4.7"), "another probe failure does not pause")
        XCTAssertEqual(try fixture.jobs(conversation).first?.nextAttemptAt, fixture.now + ProcessingQueue.reprobeDelay)
    }

    /// Catches: an endpoint probe 404 not pausing the model as unavailable.
    func testRoutingProbe404PausesModelUnavailable() async throws {
        let fixture = try QueueFixture()
        fixture.settings = .init(provider: "openrouter", model: "x-ai/grok-4.7", effort: "low")
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in (Data(), 503, ["Retry-After": "0"]) }
        http.probe = { _ in (Data(), 404) }
        try await fixture.transport(http).run()
        XCTAssertEqual(http.uploads.count, 3); XCTAssertEqual(http.probes.count, 1)
        XCTAssertEqual(fixture.pauses.pause(provider: .openrouter, model: "x-ai/grok-4.7"), .modelUnavailable)
        XCTAssertEqual(try fixture.jobs(conversation).first?.state, "queued")
    }

    /// Catches (carried note, R80): the stored snapshot's reasoning metadata not reaching the request.
    func testOpenRouterRequestCopiesSnapshotReasoningMetadata() throws {
        let fixture = try QueueFixture()
        fixture.settings = .init(provider: "openrouter", model: "vendor/reasoner", effort: "low")
        fixture.snapshot = { _, model in
            ProviderModel(id: model, name: model, supportedParameters: ["tools", "response_format", "reasoning"],
                          reasoning: ProviderReasoning(supportedEfforts: [.medium, .high], mandatory: true),
                          price: ProviderPriceSnapshot(prompt: nil, completion: nil, cached: nil, fetchedAt: Date(timeIntervalSince1970: 0)))
        }
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let prepared = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let body = try JSONSerialization.jsonObject(with: prepared.body) as! [String: Any]
        XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "medium")
        XCTAssertEqual(body["max_tokens"] as? Int, 16_000)
        XCTAssertEqual((body["provider"] as? [String: Any])?["data_collection"] as? String, "deny")
        let routed = try fixture.queue.receive(prepared, .response(status: 200, data: router(one), headers: [:]), pauses: fixture.pauses)
        XCTAssertEqual(routed, .received)
        XCTAssertEqual(try fixture.rows("SELECT cost_microusd,cost_source FROM job_attempt").first?["cost_microusd"] as Int64?, 10_000)
    }

    /// Catches: a 401 counting an attempt or leaving the provider unpaused (flow 6).
    func testAuthenticationFailurePausesProviderWithoutCounting() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let prepared = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.queue.receive(prepared, .response(status: 401, data: Data(), headers: [:]), pauses: fixture.pauses), .requeued)
        XCTAssertEqual(fixture.pauses.pause(provider: .xai, model: "grok-4.7"), .authentication)
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(job.attempts, 0); XCTAssertEqual(job.state, "queued")
    }
    // MARK: - Fix 1 (cross-family review findings)

    /// Finding 1. Catches: a replacement or Forget that committed its chunks and outbox row just
    /// before a kill, then a relaunch that applies the saved response or sends a stored retry body
    /// while `transcript_rev` still has the old value. The database is reopened from disk after the
    /// kill. For Forget, the outbox row is then lost without a revision bump, so only the forget's
    /// own mark (a forgotten range over a sent citation) can stop the apply and the retry.
    func testUndrainedTranscriptChangeHoldsApplyAndRetryAcrossAKill() async throws {
        for change in ["replace", "forget"] {
            let fixture = try QueueFixture(onDisk: true)
            let conversation = try fixture.conversation([("Original words here", t0, t0 + 5_000), ("Kept words", t0 + 10_000, t0 + 15_000)])
            let received = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
            XCTAssertEqual(try fixture.respond(received, one), .received, change)
            // A second conversation whose retry already holds its stored body (the first try was offline).
            let other = try fixture.conversation([("Second words", t0 + 600_000, t0 + 605_000), ("More second", t0 + 610_000, t0 + 615_000)])
            let retry = try fixture.prepare(try XCTUnwrap(fixture.jobs(other).first))
            XCTAssertEqual(try fixture.queue.receive(retry, .offline, pauses: fixture.pauses), .requeued, change)
            fixture.now += ProcessingQueue.offlineDelay
            try fixture.write { db in
                for (start, end) in [(t0, t0 + 5_000), (t0 + 600_000, t0 + 605_000)] {
                    try db.execute(sql: "DELETE FROM transcript_chunk WHERE start_time>=? AND end_time<=?", arguments: [Double(start) / 1000, Double(end) / 1000])
                    if change == "replace" {
                        try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,'Entirely different words','upgrade')",
                                       arguments: [Double(start) / 1000, Double(end) / 1000])
                        try db.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(1,'replaced',?,?,1,0)", arguments: [start, end])
                    } else {
                        try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)", arguments: [start, end])
                        try TranscriptRepository.signalForget(in: db, segmentID: 1, start: start, end: end, insertedRange: true)
                    }
                }
            }
            try fixture.reopen()  // killed before the builder drained the outbox
            let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
            try await fixture.transport(http).launch()
            XCTAssertEqual(http.uploads.count, 0, "\(change): no stored body goes out while its revision is pending")
            XCTAssertEqual(try fixture.items(conversation).count, 0, "\(change): nothing applies before the change is resolved")
            // A replacement waits for the drain; forgotten words are drained at once (the forget's mark).
            XCTAssertEqual(try fixture.jobs(conversation).first?.state, change == "replace" ? "received" : "superseded", change)
            XCTAssertEqual(try fixture.jobs(other).first?.state, "queued", change)
            if change == "replace" {
                try fixture.builder.drain()
                XCTAssertEqual(try fixture.count("SELECT transcript_rev FROM conversation WHERE id=?", [conversation]), 1)
            } else {
                try fixture.write { try $0.execute(sql: "DELETE FROM transcript_change") }
            }
            try fixture.queue.applyReady()
            XCTAssertNil(try fixture.queue.prepare(jobID: retry.jobID, gate: { true }), "\(change): the stale retry is never sent")
            let old = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == received.jobID })
            XCTAssertEqual(old.state, "superseded", change)
            XCTAssertEqual(try fixture.rows("SELECT applied FROM run WHERE job_id=?", [received.jobID]).map { $0["applied"] as Int }, [0], change)
            XCTAssertEqual(try fixture.jobs(other).first { $0.id == retry.jobID }?.state, "superseded", change)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [retry.jobID]), 1, change)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM item WHERE run_id IN (SELECT id FROM run WHERE job_id=?)", [received.jobID]), 0, change)
        }
    }

    /// Finding 2. Catches: A→B→A while A's part 1 is in flight leaving part 2 superseded, so the
    /// all-parts barrier never passes and the paid part 1 sits `received` forever.
    func testReturningToAGenerationWhilePart1IsInFlightRestoresEveryPart() throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let part2 = try XCTUnwrap(fixture.jobs(conversation).last)
        try fixture.changeSettings(model: "grok-4.7-b")
        XCTAssertEqual(try fixture.jobs(conversation).first { $0.id == part2.id }?.state, "superseded")
        try fixture.changeSettings(model: "grok-4.7")
        let restored = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == part2.id })
        XCTAssertEqual(restored.state, "queued"); XCTAssertTrue(restored.desired); XCTAssertEqual(restored.key, part2.key)
        XCTAssertEqual(try fixture.jobs(conversation).first { $0.id == p1.jobID }?.state, "sending", "part 1's open attempt is kept")
        XCTAssertEqual(try fixture.respond(p1, extraction(items: [XItem(text: "First half")])), .received)
        let p2 = try fixture.prepare(restored)
        XCTAssertEqual(try fixture.respond(p2, extraction(items: [XItem(text: "Second half")])), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        XCTAssertEqual(try fixture.jobs(conversation).filter { $0.model == "grok-4.7" }.map(\.state), ["done", "done"])
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["First half", "Second half"])
    }

    /// Fix 3, finding 7 (replaces Fix 1's `testReceivedPartOfAGenerationWithAFailedSiblingIsDrained`,
    /// which drained the paid part against the spec). Catches: a received part being drained when
    /// its sibling fails, so a Retry pays for it again. Spec, Failure cases: "The other parts wait
    /// as `received`; nothing is applied until every part succeeds or the failed part is retried."
    /// Part 2 fails through two real `incomplete` responses; a same-key queue (Retry) revives part
    /// 2 alone with its stored bytes; only part 2 is uploaded again, and the generation applies.
    func testReceivedPartWaitsForARetryOfItsFailedSibling() async throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.respond(p1, extraction(items: [XItem(text: "First half")])), .received)
        let part2 = try XCTUnwrap(fixture.jobs(conversation).last)
        XCTAssertEqual(try fixture.respond(try fixture.prepare(part2), "", status: "incomplete"), .requeued)
        XCTAssertEqual(try fixture.respond(try fixture.prepare(part2), "", status: "incomplete"), .failed)
        XCTAssertEqual(try fixture.queue.applyReady(), 0, "nothing is drained or applied while part 2 is failed")
        let waiting = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == p1.jobID })
        XCTAssertEqual(waiting.state, "received"); XCTAssertNotNil(waiting.responseBody)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 0)
        let stored = try XCTUnwrap(fixture.jobs(conversation).last?.requestBody)

        try fixture.write { db in  // Retry: the same key is queued again
            try ExtractionJobs.queue(db, target: String(conversation), rev: 0, reason: "new", settings: fixture.settings, now: fixture.now)
        }
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["received", "queued"], "only the failed part comes back")
        let http = FakeProcessingHTTP { _, _ in (xai(extraction(items: [XItem(text: "Second half")])), 200, [:]) }
        try await fixture.transport(http).run()
        XCTAssertEqual(http.uploads.map(\.body), [stored], "only part 2, with the bytes already built for this split")
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done", "done"])
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["First half", "Second half"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [p1.jobID]), 1, "part 1 is paid for once")
    }

    /// Finding 3. Catches: the launch task entering the transport while a drain kick's upload
    /// awaits HTTP, closing that live attempt as `unknown` and paying for a second send. Then a
    /// real kill with the response in memory, a reopen from disk, and the one recovery it needs.
    func testLaunchDuringALiveUploadNeverRecoversItButAKillIsRecoveredFromDisk() async throws {
        let fixture = try QueueFixture(onDisk: true)
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let started = expectation(description: "the kick's upload is in flight")
        started.assertForOverFulfill = false
        let release = Flag()
        let http = FakeProcessingHTTP { _, _ in
            started.fulfill()
            while !release.value { try await Task.sleep(nanoseconds: 5_000_000) }
            return (xai(self.one), 200, [:])
        }
        let transport = fixture.transport(http)
        let kick = Task { try await transport.run() }
        await fulfillment(of: [started], timeout: 10)
        try await transport.launch()
        release.value = true
        try await kick.value
        try await transport.run()
        XCTAssertEqual(http.uploads.count, 1, "the live upload is never recovered and resent")
        XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt ORDER BY id").map { $0["outcome"] as String }, ["ok"])
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done"])

        let later = try fixture.conversation([("later", t0 + 600_000, t0 + 605_000)])
        let killed = fixture.transport(http)
        await killed.setHook { step in if case .responded = step { throw SimulatedKill() } }
        do { try await killed.run(); XCTFail("the kill must fire") } catch is SimulatedKill {}
        XCTAssertEqual(try fixture.jobs(later).map(\.state), ["sending"])
        try fixture.reopen()
        try await fixture.transport(http).launch()
        XCTAssertEqual(http.uploads.count, 3, "one resend after the kill")
        let job = try XCTUnwrap(fixture.jobs(later).first)
        XCTAssertEqual(job.state, "done")
        XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt WHERE job_id=? ORDER BY id", [job.id]).map { $0["outcome"] as String }, ["unknown", "ok"])
    }

    /// Finding 4. Catches: a provider or model change saved to settings, then a kill before its
    /// generation replacement ran, and the relaunch spending money under the old choice.
    func testStartupReconcilesThePersistedSettingsBeforeSending() async throws {
        let fixture = try QueueFixture(onDisk: true)
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let old = try XCTUnwrap(fixture.jobs(conversation).first)
        fixture.settings.model = "grok-4.7-b"  // persisted; the replacement never ran
        try fixture.reopen()
        let persisted = Box(fixture.settings)
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        try await fixture.transport(http, settings: { persisted.value }).launch()
        XCTAssertEqual(http.uploads.count, 1)
        let sent = try JSONSerialization.jsonObject(with: try XCTUnwrap(http.uploads.first?.body)) as! [String: Any]
        XCTAssertEqual(sent["model"] as? String, "grok-4.7-b")
        XCTAssertEqual(try fixture.jobs(conversation).first { $0.id == old.id }?.state, "superseded")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [old.id]), 0)
    }

    /// Finding 5. Catches: an item naming a listed person and topic ("p<id>", "t<id>") without
    /// declaring them losing both associations and the conversation's links.
    func testUndeclaredExistingRefsOnItemsAreResolvedAndLinked() throws {
        let fixture = try QueueFixture()
        let a = try fixture.conversation([("Dan and the deck", t0, t0 + 5_000)])
        try fixture.extract(a, extraction(people: [("np1", "Dan")], threads: [("nt1", "Deck")], items: [XItem(text: "Deck talk", person: "np1", thread: "nt1")]))
        let dan = try XCTUnwrap(fixture.rows("SELECT id FROM person WHERE name='Dan'").first?["id"] as Int64?)
        let deck = try XCTUnwrap(fixture.rows("SELECT id FROM thread WHERE title='Deck'").first?["id"] as Int64?)
        let b = try fixture.conversation([("Dan again", t0 + 600_000, t0 + 605_000)])
        let job = try XCTUnwrap(fixture.jobs(b).first)
        let prepared = try fixture.prepare(job)
        XCTAssertTrue(try fixture.inputs(job.id).people.contains(dan)); XCTAssertTrue(try fixture.inputs(job.id).threads.contains(deck))
        XCTAssertEqual(try fixture.respond(prepared, extraction(items: [XItem(text: "Dan will fix the deck", person: "p\(dan)", thread: "t\(deck)")])), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        let item = try XCTUnwrap(fixture.rows("SELECT person_id,thread_id FROM item WHERE conversation_id=?", [b]).first)
        XCTAssertEqual(item["person_id"] as Int64?, dan)
        XCTAssertEqual(item["thread_id"] as Int64?, deck)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=?", [b, dan]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_thread WHERE conversation_id=? AND thread_id=?", [b, deck]), 1)
    }

    /// PPL3: a model declaration alone is a mention, not evidence that the person participated.
    func testDeclaredPersonWithoutVoiceOrItemIsNeitherCreatedNorLinked() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Someone mentioned Ivy", t0, t0 + 5_000)])
        try fixture.extract(conversation, extraction(people: [("np1", "Ivy")], items: [XItem(text: "A name was mentioned")]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM person WHERE name='Ivy'"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=?", [conversation]), 0)
    }

    /// PPL3: an item's person_ref is evidence even when that person has no assigned voice.
    func testPersonNamedByItemIsCreatedAndLinked() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Ivy will bring the notes", t0, t0 + 5_000)])
        try fixture.extract(conversation, extraction(people: [("np1", "Ivy")], items: [XItem(text: "Ivy will bring the notes", person: "np1")]))
        let ivy = try XCTUnwrap(fixture.rows("SELECT id FROM person WHERE name='Ivy'").first?["id"] as Int64?)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=?", [conversation, ivy]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item WHERE conversation_id=? AND person_id=?", [conversation, ivy]), 1)
    }

    /// PPL3: an assigned, unsuppressed, non-mixed voice is participation evidence without an item.
    func testPersonWhoseVoiceIsInConversationIsLinkedWithoutItem() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Dana spoke", t0, t0 + 5_000)])
        let dana = try fixture.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dana',1)")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)", arguments: [t0, t0 + 5_000, t0, id])
            return id
        }
        try fixture.extract(conversation, extraction(people: [("p\(dana)", "Dana")], items: [XItem(text: "A useful point")]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=?", [conversation, dana]), 1)
    }

    /// PPL4. Catches: a Redo whose write-up does not name someone silently dropping a person the
    /// owner or Claude added to the recap, or one voice ID tagged in it.
    func testRedoKeepsOwnerAddedAndVoiceTaggedPeopleItsWriteUpOmits() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Dana and Omar spoke", t0, t0 + 5_000)])
        let dana = try fixture.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dana',1)")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)", arguments: [t0, t0 + 5_000, t0, id])
            return id
        }
        try fixture.extract(conversation, extraction(people: [("p\(dana)", "Dana")], items: [XItem(text: "A useful point")]))
        // Added the way the Claude feed adds a person: an owner link on the conversation's run.
        let omar = try fixture.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Omar',1)")
            let id = db.lastInsertedRowID
            let run = try Int64.fetchOne(db, sql: "SELECT run_id FROM conversation WHERE id=?", arguments: [conversation])!
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id,owner_added) VALUES(?,?,?,1)", arguments: [conversation, id, run])
            return id
        }
        try fixture.reextract(conversation, model: "grok-4.7-b")
        try fixture.extract(conversation, extraction(items: [XItem(text: "Another useful point")]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=? AND owner_added=1", [conversation, omar]), 1, "the owner's person stays")
        let linked = "SELECT count(*) FROM conversation c, person p WHERE c.id=? AND p.id=? AND \(PersonConversationLinks.any())"
        XCTAssertEqual(try fixture.count(linked, [conversation, dana]), 1, "the voice-tagged person stays, through the turns")
        // A later speaker correction takes her off: the voice link follows the turns, not a stored row.
        try fixture.database.queue.write { try $0.execute(sql: "DELETE FROM speaker_turn WHERE person_id=?", arguments: [dana]) }
        XCTAssertEqual(try fixture.count(linked, [conversation, dana]), 0, "a corrected speaker leaves no stale link")
    }

    /// PPL4. Catches: the fix keeping every link, so a person only an earlier write-up named
    /// stays on the recap after a Redo that no longer names them.
    func testRedoRemovesAnExtractionPersonItsWriteUpOmits() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Zed said hi", t0, t0 + 5_000)])
        try fixture.extract(conversation, extraction(people: [("np1", "Zed")], items: [XItem(text: "Zed said hi", person: "np1")]))
        let zed = try XCTUnwrap(fixture.rows("SELECT id FROM person WHERE name='Zed'").first?["id"] as Int64?)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=? AND owner_added=0", [conversation, zed]), 1)
        try fixture.reextract(conversation, model: "grok-4.7-b")
        try fixture.extract(conversation, extraction(items: [XItem(text: "Someone said hi")]))
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=?", [conversation]), 0)
    }

    /// IPL1. Catches: an item the owner sets to name someone leaving the recap off that person's page, a Redo whose
    /// write-up does not name them dropping them, moving the item off them leaving a stale link, and either edit
    /// removing a person the owner or Claude added to the recap itself.
    func testOwnerItemPersonIsOnTheRecapThroughRedoAndMovingItLeavesNoStaleLink() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Omar will send the forms", t0, t0 + 5_000)])
        try fixture.extract(conversation, extraction(items: [XItem(text: "Omar will send the forms")]))
        let (omar, priya) = try fixture.database.queue.write { db -> (Int64, Int64) in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Omar',1)")
            let omar = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Priya',1)")
            let priya = db.lastInsertedRowID
            // Added the way the Claude feed adds a person to the recap itself.
            let run = try Int64.fetchOne(db, sql: "SELECT run_id FROM conversation WHERE id=?", arguments: [conversation])!
            try db.execute(sql: "INSERT INTO conversation_person(conversation_id,person_id,run_id,owner_added) VALUES(?,?,?,1)", arguments: [conversation, priya, run])
            return (omar, priya)
        }
        let people = PeopleTopicsStore(database: fixture.database)
        let item = try XCTUnwrap(fixture.items(conversation).first)
        func name(_ person: Int64?) throws {
            try fixture.store.edit(uid: item.uid, changes: .init(kind: item.kind, text: item.text, evidence: "", direction: "none", personID: person, threadID: nil, dueDate: ""))
        }
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [])
        try name(omar)
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [conversation], "the person page lists the recap")
        try fixture.reextract(conversation, model: "grok-4.7-b")
        try fixture.extract(conversation, extraction(items: [XItem(text: "Someone will send the forms")]))
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [conversation], "a Redo that does not name Omar keeps him")
        try name(priya)
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [], "moving the item off Omar leaves no stale link")
        try name(nil)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=? AND owner_added=1", [conversation, priya]), 1,
                       "clearing the item keeps the person Claude added to the recap")
        try name(omar)
        try fixture.store.drop(uid: item.uid)
        XCTAssertEqual(try people.conversations(person: omar).map(\.id), [], "dropping the only item naming Omar takes him off")
    }

    /// IPL1. Catches: an item link kept for a person whose voice is in the recap, which then outlives a speaker
    /// correction (PPL4: a voice is on the recap through its turns, not a stored row).
    func testItemPersonLinkDoesNotOutliveASpeakerCorrection() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Dana will call", t0, t0 + 5_000)])
        try fixture.extract(conversation, extraction(items: [XItem(text: "Dana will call")]))
        let dana = try fixture.database.queue.write { db -> Int64 in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dana',1)")
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)", arguments: [t0, t0 + 5_000, t0, id])
            return id
        }
        let people = PeopleTopicsStore(database: fixture.database)
        let item = try XCTUnwrap(fixture.items(conversation).first)
        func name(_ person: Int64?) throws {
            try fixture.store.edit(uid: item.uid, changes: .init(kind: item.kind, text: item.text, evidence: "", direction: "none", personID: person, threadID: nil, dueDate: ""))
        }
        try name(dana)
        try name(nil)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=?", [conversation, dana]), 0)
        XCTAssertEqual(try people.conversations(person: dana).map(\.id), [conversation], "her voice keeps her on the recap")
        try fixture.database.queue.write { try $0.execute(sql: "DELETE FROM speaker_turn WHERE person_id=?", arguments: [dana]) }
        XCTAssertEqual(try people.conversations(person: dana).map(\.id), [], "a corrected speaker leaves no stale link")
    }

    /// R177: names do not override the owner's person tag, including Grok.
    func testPersonNamedGrokIsCreatedLinkedAndAttributedNormally() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("Grok will send the file", t0, t0 + 5_000)])
        try fixture.extract(conversation, extraction(people: [("np1", "Grok")], items: [XItem(text: "Grok will send the file", person: "np1")]))
        let grok = try XCTUnwrap(fixture.rows("SELECT id FROM person WHERE name='Grok'").first?["id"] as Int64?)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation_person WHERE conversation_id=? AND person_id=?", [conversation, grok]), 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item WHERE conversation_id=? AND person_id=?", [conversation, grok]), 1)
    }

    /// Finding 6. Catches: an offline attempt and an interrupted call between two malformed
    /// responses erasing the malformed count, buying a third paid send past the single retry.
    func testMalformedRetryLimitSurvivesInterveningFailures() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        func next() throws -> ProcessingQueue.Prepared { try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first)) }
        XCTAssertEqual(try fixture.respond(try next(), "this is not json"), .requeued)
        XCTAssertEqual(try fixture.queue.receive(try next(), .offline, pauses: fixture.pauses), .requeued)
        fixture.now += ProcessingQueue.offlineDelay
        _ = try next()
        fixture.queue = fixture.makeQueue()
        try fixture.queue.recover()  // the call was killed: `interrupted`
        XCTAssertEqual(ProcessingQueue.marks(try fixture.jobs(conversation).first?.error).malformed, 1)
        XCTAssertEqual(try fixture.respond(try next(), "still not json"), .failed, "the second malformed response fails the job")
        XCTAssertEqual(try fixture.jobs(conversation).first?.state, "failed")
    }

    /// Finding 7. Catches: an upload file that cannot be written (storage full) leaving the job
    /// `sending` with an open attempt until the next launch.
    func testUploadFileFailureClosesTheAttemptAndRequeuesWithoutCounting() async throws {
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("p6-blocker-\(UUID().uuidString)")
        try Data("a file where the uploads folder should be".utf8).write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let fixture = try QueueFixture(uploads: blocker.appendingPathComponent("processing", isDirectory: true))
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        try await fixture.transport(http).run()
        XCTAssertEqual(http.uploads.count, 0)
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(job.state, "queued"); XCTAssertEqual(job.attempts, 0); XCTAssertEqual(job.error, "upload_file")
        XCTAssertEqual(job.nextAttemptAt, fixture.now + ProcessingQueue.offlineDelay)
        XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt").map { $0["outcome"] as String }, ["error"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE ended_at IS NULL"), 0)
    }

    /// Report gap 7. Catches: the runtime reading "On-device only" (and the provider choice) from
    /// `UserDefaults.standard` instead of the defaults it was given.
    @MainActor
    func testRuntimeReadsItsInjectedDefaults() async throws {
        let fixture = try QueueFixture()
        _ = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let suite = "p6-runtime-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("openrouter", forKey: "processing.provider")
        defaults.set("x-ai/grok-4.7", forKey: "processing.model.openrouter")
        defaults.set(true, forKey: "processing.onDeviceOnly")
        let http = FakeProcessingHTTP { _, _ in (router(self.one), 200, [:]) }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: defaults, http: http, keys: FakeKeys(), uploads: fixture.uploads, now: { fixture.now },
                                        jobSettings: { .init(provider: "openrouter", model: defaults.string(forKey: "processing.model.openrouter") ?? "x-ai/grok-4.7", effort: "low") })
        try await runtime.transport.run()
        XCTAssertEqual(http.uploads.count, 0, "on-device only is read from the injected defaults")
        defaults.set(false, forKey: "processing.onDeviceOnly")
        try await runtime.transport.run()
        XCTAssertEqual(http.uploads.count, 1)
        let sent = try JSONSerialization.jsonObject(with: try XCTUnwrap(http.uploads.first?.body)) as! [String: Any]
        XCTAssertEqual(sent["model"] as? String, "x-ai/grok-4.7")
    }
    // MARK: - Fix 2 (re-check findings)

    /// Fix 2, A. Catches: a received part that is both obsolete (its generation stopped being
    /// desired) and blocked (its sibling was superseded) being drained twice. The second insert
    /// breaks `run.job_id UNIQUE`, rolls the apply back, and every later apply fails the same way.
    func testObsoleteReceivedPartWithASupersededSiblingIsDrainedOnce() throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let part2 = try XCTUnwrap(fixture.jobs(conversation).last)
        XCTAssertEqual(try fixture.respond(p1, one), .received)
        try fixture.changeSettings(model: "grok-4.7-b")
        let jobs = try fixture.jobs(conversation)
        XCTAssertEqual(jobs.first { $0.id == p1.jobID }?.desired, false)
        XCTAssertEqual(jobs.first { $0.id == part2.id }?.state, "superseded")
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        XCTAssertEqual(try fixture.jobs(conversation).first { $0.id == p1.jobID }?.state, "superseded")
        XCTAssertEqual(try fixture.rows("SELECT applied FROM run WHERE job_id=?", [p1.jobID]).map { $0["applied"] as Int }, [0])
        // Processing is not blocked: the new generation still goes out whole and applies.
        let n1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first { $0.model == "grok-4.7-b" }))
        let n2 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).last { $0.model == "grok-4.7-b" }))
        XCTAssertEqual(try fixture.respond(n1, one), .received); XCTAssertEqual(try fixture.respond(n2, one), .received)
        XCTAssertEqual(try fixture.queue.applyReady(), 1)
        XCTAssertEqual(try fixture.jobs(conversation).filter { $0.model == "grok-4.7-b" }.map(\.state), ["done", "done"])
    }

    /// Fix 2, B. Catches: a settings task that runs late replacing generations with the choice it
    /// captured. B is chosen and C is chosen after it; through the runtime's own notification path
    /// B's task is held back and runs only while C's request awaits HTTP. B must never be sent,
    /// queued or applied, and C's result is the one that stands.
    @MainActor
    func testLateSettingsTaskNeverSendsOrAppliesAnOlderChoice() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])  // queued under x-ai/grok-4.7
        let suite = "p6-late-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(AccountSettings(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("openrouter", forKey: "processing.provider")
        defaults.set("x-ai/grok-4.7", forKey: "processing.model.openrouter")
        let held = Box<[@Sendable () async -> Void]>([])
        let started = expectation(description: "C's request awaits HTTP")
        started.assertForOverFulfill = false
        let release = Flag()
        let http = FakeProcessingHTTP { _, _ in
            started.fulfill()
            while !release.value { try await Task.sleep(nanoseconds: 5_000_000) }
            return (router(self.one), 200, [:])
        }
        let runtime = ProcessingRuntime(database: fixture.database, defaults: defaults, http: http, keys: FakeKeys(),
                                        uploads: fixture.uploads, schedule: { held.value.append($0) }, now: { fixture.now },
                                        jobSettings: { .init(provider: "openrouter", model: defaults.string(forKey: "processing.model.openrouter") ?? "x-ai/grok-4.7", effort: "low") })
        func choose(_ model: String) async throws {
            defaults.set(model, forKey: "processing.model.openrouter")  // persisted first, as ProviderSettings does
            let before = held.value.count
            NotificationCenter.default.post(name: ProviderSettings.didChange, object: nil,
                                            userInfo: ["change": "model", "provider": "openrouter", "model": model])
            for _ in 0..<1_000 where held.value.count == before { try await Task.sleep(nanoseconds: 2_000_000) }
            XCTAssertEqual(held.value.count, before + 1, "the runtime scheduled a task for \(model)")
        }
        try await choose("x-ai/grok-4.7-b")
        try await choose("x-ai/grok-4.7-c")
        let tasks = held.value
        XCTAssertEqual(tasks.count, 2)
        let taskC = Task { await tasks[1]() }
        await fulfillment(of: [started], timeout: 10)
        await tasks[0]()  // B's delayed task runs while C awaits HTTP
        release.value = true
        await taskC.value
        try await runtime.transport.run()
        let models = http.uploads.map { (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["model"] as? String }
        XCTAssertEqual(models, ["x-ai/grok-4.7-c"], "only the persisted choice is sent")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE model='x-ai/grok-4.7-b'"), 0, "the outdated choice is never queued")
        XCTAssertEqual(try fixture.rows("SELECT r.model FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?", [conversation]).first?["model"] as String?, "x-ai/grok-4.7-c")
        XCTAssertEqual(try fixture.jobs(conversation).filter { $0.state == "done" }.map(\.model), ["x-ai/grok-4.7-c"])
    }

    // MARK: - Fix 3 (generation invariants, settings inside apply)

    /// A conversation before the long one, extracted with a gist that the estimator charges
    /// 30,000 tokens for as part of the next request's header (its PREVIOUS line). Clearing that
    /// summary (an R58 group change) shrinks the header, so the same lines split differently.
    private func headerFixture(lineTokens: Int, onDisk: Bool = false) throws -> (QueueFixture, previous: Int64, conversation: Int64) {
        let fixture = try QueueFixture(onDisk: onDisk)
        fixture.estimate = { ($0.contains("LONG") ? lineTokens : 0) + ($0.contains("BIGHEADER") ? 30_000 : 0) + 1 }
        let previous = try fixture.conversation([("earlier words", t0 - 600_000, t0 - 595_000)])
        try fixture.extract(previous, extraction(title: "Earlier", gist: "BIGHEADER", items: [XItem(text: "Earlier item")]))
        return (fixture, previous, try fixture.conversation(longLines))
    }
    private func clearSummary(_ fixture: QueueFixture, _ conversation: Int64) throws {
        try fixture.write { try $0.execute(sql: "DELETE FROM summary WHERE scope='conversation' AND scope_key=?", arguments: [String(conversation)]) }
    }
    /// One item per transcript line of the request, cited through that part's own chunk ref.
    private func perLine(_ body: Data) -> String {
        let refs = input(of: body).split(separator: "\n").filter { $0.hasPrefix("[c") }.map { String($0.dropFirst().prefix { $0 != " " }) }
        return extraction(items: refs.map { XItem(text: "Line \($0)", chunks: [$0]) })
    }

    /// Fix 3, Claude finding 1 (invariant 1). Catches: a revived generation rebuilt into fewer
    /// parts leaving its extra rows queued and desired, so the all-parts barrier never passes and
    /// the paid parts sit `received` for ever. A was 4 parts; after A→B→A with a smaller header
    /// it is 2, and rows 3 and 4 are retired.
    func testReviveRebuiltIntoFewerPartsRetiresTheExtraRows() async throws {
        let (fixture, previous, conversation) = try headerFixture(lineTokens: 50_000)
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.jobs(conversation).map(\.parts), [4, 4, 4, 4])
        XCTAssertEqual(try fixture.respond(p1, one), .received)
        try fixture.changeSettings(model: "grok-4.7-b")
        try fixture.queue.applyReady()
        try clearSummary(fixture, previous)
        try fixture.changeSettings(model: "grok-4.7")
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        try await fixture.transport(http).run()
        let a = try fixture.jobs(conversation).filter { $0.model == "grok-4.7" }
        XCTAssertEqual(a.map(\.state), ["done", "done", "superseded", "superseded"])
        XCTAssertEqual(a.map(\.parts), [2, 2, 2, 2])
        XCTAssertEqual(a.suffix(2).map(\.desired), [false, false])
        XCTAssertEqual(a.suffix(2).compactMap(\.requestBody).count, 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_input WHERE job_id IN (?,?)", [a[2].id, a[3].id]), 0)
        XCTAssertEqual(http.uploads.count, 2, "the two parts of the new split, and nothing for the retired rows")
        XCTAssertEqual(try fixture.rows("SELECT r.model FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?", [conversation]).first?["model"] as String?, "grok-4.7")
    }

    /// Fix 3, Claude finding 2 (invariant 2). Catches: a part rebuilt next to a part already in
    /// flight under a different split with the same part count, so lines are sent twice or never
    /// (keys hash no content). Part 1 [alpha, beta] is in flight; after A→B→A with a smaller
    /// header the split is [alpha, beta, gamma] + [delta]. Part 2 waits while part 1 is out, then
    /// the generation is rebuilt whole, and every line is applied exactly once.
    func testRebuildNextToALivePartNeverOverlapsOrLeavesAGap() async throws {
        let (fixture, previous, conversation) = try headerFixture(lineTokens: 35_000)
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.jobs(conversation).map(\.parts), [2, 2])
        XCTAssertFalse(input(of: p1.body).contains("LONG gamma"))
        try fixture.changeSettings(model: "grok-4.7-b")
        try clearSummary(fixture, previous)
        try fixture.changeSettings(model: "grok-4.7")
        let part2 = try XCTUnwrap(fixture.jobs(conversation).first { $0.part == 2 && $0.model == "grok-4.7" })
        XCTAssertNil(try fixture.queue.prepare(jobID: part2.id, gate: { true }), "no fill-in against a part in flight with another split")
        XCTAssertNil(try fixture.jobs(conversation).first { $0.id == part2.id }?.requestBody)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [part2.id]), 0)
        XCTAssertEqual(try fixture.respond(p1, perLine(p1.body)), .received)

        let http = FakeProcessingHTTP { _, body in (xai(self.perLine(body)), 200, [:]) }
        try await fixture.transport(http).run()
        XCTAssertEqual(Set(http.uploads.map { input(of: $0.body).components(separatedBy: "LONG ").count - 1 }), [3, 1], "one split: three lines and one")
        let quotes = try fixture.items(conversation).flatMap { $0.sources.map(\.quote) }.sorted()
        XCTAssertEqual(quotes, ["LONG alpha", "LONG beta", "LONG delta", "LONG gamma"], "every line exactly once")
        XCTAssertEqual(try fixture.jobs(conversation).filter { $0.model == "grok-4.7" }.map(\.state), ["done", "done"])
    }

    /// Fix 3, Claude findings 3 and 5 (invariant 5). Catches: a part of a generation that stopped
    /// being desired while it was in flight going back to `queued` with its body and inputs when
    /// its call fails (here a 503) or the app is killed, where nothing will ever send, apply or
    /// clear it. It must be superseded with bodies and `job_input` gone, its attempt closed.
    func testUndesiredPartWhoseSendFailsOrIsKilledIsSupersededNotParked() throws {
        for ending in ["503", "kill"] {
            let fixture = try QueueFixture(onDisk: true)
            let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
            let old = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
            XCTAssertGreaterThan(try fixture.count("SELECT count(*) FROM job_input WHERE job_id=?", [old.jobID]), 0)
            try fixture.changeSettings(model: "grok-4.7-b")
            if ending == "503" {
                XCTAssertEqual(try fixture.queue.receive(old, .response(status: 503, data: Data(), headers: [:]), pauses: fixture.pauses), .superseded, ending)
            } else {
                try fixture.reopen()
                try fixture.queue.recover()
            }
            let job = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == old.jobID })
            XCTAssertEqual(job.state, "superseded", ending); XCTAssertFalse(job.desired, ending)
            XCTAssertNil(job.requestBody, ending); XCTAssertNil(job.sourceMap, ending); XCTAssertNil(job.responseBody, ending)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_input WHERE job_id=?", [old.jobID]), 0, ending)
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=? AND ended_at IS NULL", [old.jobID]), 0, ending)
            XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt WHERE job_id=?", [old.jobID]).map { $0["outcome"] as String },
                           [ending == "503" ? "error" : "unknown"], ending)
        }
    }

    /// Fix 3, Claude findings 4 and 6 (invariant 4). Catches: a queued part of a generation whose
    /// sibling has failed being sent (paid) when its backoff ends, although its result could not
    /// apply. Part 1 is backing off after a 429 when part 2 fails on two malformed responses:
    /// part 1 fails with it and is never uploaded; a Retry resends both parts' stored bytes.
    func testQueuedSiblingOfAFailedPartIsNeverSent() async throws {
        let (fixture, conversation) = try multipartFixture()
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let part2 = try XCTUnwrap(fixture.jobs(conversation).last)
        XCTAssertEqual(try fixture.queue.receive(p1, .response(status: 429, data: Data(), headers: [:]), pauses: fixture.pauses), .requeued)
        XCTAssertEqual(try fixture.respond(try fixture.prepare(part2), "this is not json"), .requeued)
        XCTAssertEqual(try fixture.respond(try fixture.prepare(part2), "still not json"), .failed)
        let part1 = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == p1.jobID })
        XCTAssertEqual(part1.state, "failed"); XCTAssertEqual(part1.error, "sibling_failed"); XCTAssertEqual(part1.requestBody, p1.body)
        fixture.now += ProcessingQueue.backoff[4]
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        try await fixture.transport(http).run()
        XCTAssertEqual(http.uploads.count, 0, "nothing of a generation with a failed part is paid for")
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [p1.jobID]), 1)

        try fixture.write { db in  // Retry
            try ExtractionJobs.queue(db, target: String(conversation), rev: 0, reason: "new", settings: fixture.settings, now: fixture.now)
        }
        try await fixture.transport(http).run()
        XCTAssertEqual(Set(http.uploads.map(\.body)), Set([p1.body, try XCTUnwrap(part2.requestBody)]), "the stored bytes of the one split")
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done", "done"])
    }

    /// Fix 3, Codex recheck P1 (L7). Catches: apply comparing every generation against settings
    /// sampled before its transaction. Two conversations are received under grok-4.7; the owner
    /// persists grok-4.7-c right after the first one's apply commits. The second one's apply
    /// transaction must read C and replace instead of applying the outdated choice.
    func testSettingsPersistedBetweenTwoApplyTransactionsAreReadByTheSecond() async throws {
        let fixture = try QueueFixture(onDisk: true)
        let first = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let second = try fixture.conversation([("later", t0 + 600_000, t0 + 605_000)])
        for conversation in [first, second] {
            XCTAssertEqual(try fixture.respond(try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first)), one), .received)
        }
        let old = try XCTUnwrap(fixture.jobs(second).first)
        try fixture.reopen()
        let persisted = Box(fixture.settings)
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        let transport = fixture.transport(http, settings: { persisted.value })
        await transport.setHook { step in
            if case .applied = step, persisted.value.model == "grok-4.7" { persisted.value.model = "grok-4.7-c" }
        }
        try await transport.launch()
        func applied(_ conversation: Int64) throws -> String? {
            try fixture.rows("SELECT r.model FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?", [conversation]).first?["model"] as String?
        }
        XCTAssertEqual(try applied(first), "grok-4.7", "applied before the change was persisted")
        XCTAssertEqual(try applied(second), "grok-4.7-c")
        XCTAssertEqual(try fixture.rows("SELECT applied FROM run WHERE job_id=?", [old.id]).map { $0["applied"] as Int }, [0])
        XCTAssertEqual(http.uploads.map { (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["model"] as? String }, ["grok-4.7-c"])
    }

    // MARK: - Fix 4 (recovery reloads siblings, apply inside the pass, sibling-failed requeue)

    /// Fix 4, C1 (invariants 5 and 8). Catches: launch recovery checking a second `sending` part
    /// against the snapshot it fetched before the first part retired the generation, so part 2 is
    /// parked `queued` with `desired = 0` and keeps its body, source map and `job_input`. Both
    /// parts are in flight; the owner Forgets words only part 1 cites; the app dies before the
    /// builder drains the outbox. Recovery must supersede both, with every body and input gone.
    func testRecoverySupersedesASendingSiblingOfAPartThatCitesForgottenWords() throws {
        let fixture = try QueueFixture(onDisk: true)
        fixture.estimate = { $0.contains("LONG") ? 50_000 : 1 }
        let conversation = try fixture.conversation(longLines)
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        let p2 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first { $0.part == 2 }))
        XCTAssertTrue(input(of: p1.body).contains("LONG alpha")); XCTAssertFalse(input(of: p2.body).contains("LONG alpha"))
        XCTAssertEqual(try fixture.jobs(conversation).filter { $0.state == "sending" }.map(\.id), [p1.jobID, p2.jobID])
        let rev = try fixture.count("SELECT transcript_rev FROM conversation WHERE id=?", [conversation])
        try fixture.write { db in  // Forget "LONG alpha" (part 1 only); killed before the drain
            try db.execute(sql: "DELETE FROM transcript_chunk WHERE start_time>=? AND end_time<=?", arguments: [Double(t0) / 1000, Double(t0 + 5_000) / 1000])
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time) VALUES(1,?,?)", arguments: [t0, t0 + 5_000])
            try TranscriptRepository.signalForget(in: db, segmentID: 1, start: t0, end: t0 + 5_000, insertedRange: true)
        }
        try fixture.reopen()
        try fixture.queue.recover()
        XCTAssertEqual(try fixture.count("SELECT transcript_rev FROM conversation WHERE id=?", [conversation]), rev, "the outbox was not drained")
        for id in [p1.jobID, p2.jobID] {
            let job = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == id })
            XCTAssertEqual(job.state, "superseded", "part \(job.part)"); XCTAssertFalse(job.desired, "part \(job.part)")
            XCTAssertNil(job.requestBody, "part \(job.part)"); XCTAssertNil(job.sourceMap, "part \(job.part)")
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_input WHERE job_id=?", [id]), 0, "part \(job.part)")
            XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt WHERE job_id=?", [id]).map { $0["outcome"] as String }, ["unknown"])
        }
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE target=? AND request_body IS NOT NULL", [String(conversation)]), 0,
                       "no stored body of this conversation keeps forgotten text or its neighbours")
    }

    /// Fix 4, C2 (L7, transport half). Catches: `applyCurrent` sampling the settings once and
    /// passing that value to every apply transaction of the pass. Unlike the Fix 3 test, both
    /// generations become `received` during a pass (sent and answered after recovery), so both
    /// applies run in `applyCurrent`, not in recovery. The owner persists grok-4.7-c right after
    /// the first apply commits; the second conversation must end under grok-4.7-c.
    func testSettingsPersistedBetweenTwoAppliesOfOnePassAreReadByTheSecond() async throws {
        let fixture = try QueueFixture()
        let first = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let second = try fixture.conversation([("later", t0 + 600_000, t0 + 605_000)])
        let old = try XCTUnwrap(fixture.jobs(second).first)
        let persisted = Box(fixture.settings)
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        let transport = fixture.transport(http, settings: { persisted.value })
        let appliedInRecovery = Flag(), recovering = Flag()
        recovering.value = true
        await transport.setHook { step in
            if case .prepared = step { recovering.value = false }
            if case .applied = step {
                if recovering.value { appliedInRecovery.value = true }
                if persisted.value.model == "grok-4.7" { persisted.value.model = "grok-4.7-c" }
            }
        }
        try await transport.run()
        XCTAssertFalse(appliedInRecovery.value, "both applies ran inside the pass, after a send")
        func applied(_ conversation: Int64) throws -> String? {
            try fixture.rows("SELECT r.model FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?", [conversation]).first?["model"] as String?
        }
        let models = http.uploads.map { (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["model"] as? String }
        XCTAssertEqual(models.filter { $0 == "grok-4.7" }.count, 2, "both sent under the old choice in one batch")
        let firstApplied = try XCTUnwrap(applied(first)), secondApplied = try XCTUnwrap(applied(second))
        XCTAssertEqual(Set([firstApplied, secondApplied]), ["grok-4.7", "grok-4.7-c"], "one applied before the change, the other after")
        let late = firstApplied == "grok-4.7" ? second : first
        let lateOld = late == second ? old : try XCTUnwrap(fixture.jobs(first).first)
        XCTAssertEqual(try fixture.rows("SELECT applied FROM run WHERE job_id=?", [lateOld.id]).map { $0["applied"] as Int }, [0],
                       "the outdated result is recorded, never applied")
        XCTAssertEqual(try fixture.jobs(late).filter { $0.state == "done" }.map(\.model), ["grok-4.7-c"])
        XCTAssertEqual(models.filter { $0 == "grok-4.7-c" }.count, 1)
    }

    /// Fix 4, C3 (invariants 4 and 8). Catches: a part in flight when its sibling fails going back
    /// to `queued` when its own send ends without a result, next to a failed sibling, through
    /// `requeue` (a 503) or launch recovery (a kill). The `fail` cascade cannot catch it, because
    /// the part was `sending`. It must fail with `sibling_failed`, nothing more is uploaded, and a
    /// Retry resends only the stored bytes.
    func testSendingPartWhoseSiblingFailedIsFailedWhenItsSendEnds() async throws {
        for ending in ["503", "kill"] {
            let fixture = try QueueFixture(onDisk: true)
            fixture.estimate = { $0.contains("LONG") ? 50_000 : 1 }
            let conversation = try fixture.conversation(longLines)
            let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
            let part2 = try XCTUnwrap(fixture.jobs(conversation).first { $0.part == 2 })
            XCTAssertEqual(try fixture.respond(try fixture.prepare(part2), "this is not json"), .requeued, ending)
            XCTAssertEqual(try fixture.respond(try fixture.prepare(part2), "still not json"), .failed, ending)
            XCTAssertEqual(try fixture.jobs(conversation).first { $0.id == p1.jobID }?.state, "sending", "\(ending): untouched by the cascade")
            if ending == "503" {
                XCTAssertEqual(try fixture.queue.receive(p1, .response(status: 503, data: Data(), headers: [:]), pauses: fixture.pauses), .failed, ending)
            } else {
                try fixture.reopen()
                try fixture.queue.recover()
            }
            let part1 = try XCTUnwrap(fixture.jobs(conversation).first { $0.id == p1.jobID })
            XCTAssertEqual(part1.state, "failed", ending); XCTAssertEqual(part1.error, "sibling_failed", ending)
            XCTAssertEqual(part1.requestBody, p1.body, "\(ending): the bytes already paid for are kept for a Retry")
            XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=? AND ended_at IS NULL", [p1.jobID]), 0, ending)

            fixture.now += ProcessingQueue.backoff[4]
            let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
            try await fixture.transport(http).run()
            XCTAssertEqual(http.uploads.count, 0, "\(ending): nothing of a generation with a failed part is paid for")

            let stored = Set(try fixture.jobs(conversation).filter { $0.part <= $0.parts }.compactMap(\.requestBody))
            XCTAssertEqual(stored.count, part1.parts, ending)
            try fixture.write { db in  // Retry
                try ExtractionJobs.queue(db, target: String(conversation), rev: 0, reason: "new", settings: fixture.settings, now: fixture.now)
            }
            try await fixture.transport(http).run()
            XCTAssertEqual(Set(http.uploads.map(\.body)), stored, "\(ending): only the stored bytes of the one split")
            XCTAssertEqual(http.uploads.count, part1.parts, ending)
            XCTAssertEqual(try fixture.jobs(conversation).filter { $0.part <= $0.parts }.map(\.state), Array(repeating: "done", count: part1.parts), ending)
        }
    }

    /// Fix 3, Claude finding 8 (6). Catches: the prepare gate not reading the persisted settings in
    /// its own transaction. Two jobs are picked together; the owner persists grok-4.7-c as soon as
    /// the first is prepared, so the second's prepare must refuse it (no attempt, no upload).
    func testPrepareGateRefusesAJobOfASettingChangedAfterPick() async throws {
        let fixture = try QueueFixture()
        let a = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let b = try fixture.conversation([("later", t0 + 600_000, t0 + 605_000)])
        let old = [try XCTUnwrap(fixture.jobs(a).first), try XCTUnwrap(fixture.jobs(b).first)]
        let persisted = Box(fixture.settings)
        let http = FakeProcessingHTTP { _, _ in (xai(self.one), 200, [:]) }
        let transport = fixture.transport(http, settings: { persisted.value })
        await transport.setHook { step in if case .prepared = step { persisted.value.model = "grok-4.7-c" } }
        try await transport.run()
        let models = http.uploads.map { (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["model"] as? String }
        XCTAssertEqual(models.filter { $0 == "grok-4.7" }.count, 1, "only the job prepared before the change")
        XCTAssertEqual(models.filter { $0 == "grok-4.7-c" }.count, 2)
        let attempts = try old.map { try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [$0.id]) }.sorted()
        XCTAssertEqual(attempts, [0, 1], "the job picked with it is refused inside its prepare transaction")
        for conversation in [a, b] {
            XCTAssertEqual(try fixture.rows("SELECT r.model FROM conversation c JOIN run r ON r.id=c.run_id WHERE c.id=?", [conversation]).first?["model"] as String?, "grok-4.7-c")
        }
    }

    /// Fix 3, Claude finding 8 (1, 2). Catches: the 5-attempt cap off by one (a sixth paid send),
    /// a timeout classified as offline (uncounted, retried every minute without limit), or the
    /// backoff table not being followed. Timeouts go through the production transport's classify.
    func testFiveTimeoutsFailTheJobWithTheBackoffTableAndNoSixthSend() async throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        let http = FakeProcessingHTTP { _, _ in throw URLError(.timedOut) }
        let transport = fixture.transport(http)
        var waits: [Int64] = []
        for _ in 0..<5 {
            try await transport.run()
            let job = try XCTUnwrap(fixture.jobs(conversation).first)
            if job.state == "queued" { waits.append(job.nextAttemptAt - fixture.now); fixture.now = job.nextAttemptAt }
        }
        XCTAssertEqual(waits, Array(ProcessingQueue.backoff.prefix(4)))
        let job = try XCTUnwrap(fixture.jobs(conversation).first)
        XCTAssertEqual(job.state, "failed"); XCTAssertEqual(job.attempts, 5)
        fixture.now += ProcessingQueue.backoff[4]
        try await transport.run()
        XCTAssertEqual(http.uploads.count, 5, "no sixth send")
        XCTAssertEqual(try fixture.rows("SELECT outcome,cost_source FROM job_attempt").map { "\($0["outcome"] as String)/\($0["cost_source"] as String)" },
                       Array(repeating: "unknown/unknown", count: 5))
    }

    /// Fix 3, Claude finding 8 (2). Catches: a transport error classified into the wrong ledger
    /// outcome (a dropped connection or timeout must count, cost unknown; no connection must not).
    func testTransportErrorsAreClassifiedForTheLedger() {
        let table: [(URLError.Code, ProcessingQueue.Outcome)] = [
            (.timedOut, .lost), (.networkConnectionLost, .lost), (.badServerResponse, .lost),
            (.notConnectedToInternet, .offline), (.cannotFindHost, .offline), (.cannotConnectToHost, .offline),
            (.dnsLookupFailed, .offline), (.dataNotAllowed, .offline), (.cancelled, .cancelled)]
        for (code, outcome) in table { XCTAssertEqual(ProcessingTransport.classify(URLError(code), cancelled: false), outcome, "\(code)") }
        XCTAssertEqual(ProcessingTransport.classify(CancellationError(), cancelled: false), .cancelled)
        XCTAssertEqual(ProcessingTransport.classify(URLError(.timedOut), cancelled: true), .cancelled, "the switch cancelled the task")
        XCTAssertEqual(ProcessingTransport.classify(SimulatedKill(), cancelled: false), .lost)
    }

    /// Fix 3, Claude finding 8 (3). Catches: a 429 Retry-After longer than the backoff being
    /// ignored, or a shorter one cutting the backoff.
    func testRetryAfterLongerThanTheBackoffIsHonoured() throws {
        let fixture = try QueueFixture()
        let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
        func send(retryAfter: String) throws -> ProcessingQueue.Job {
            let prepared = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
            XCTAssertEqual(try fixture.queue.receive(prepared, .response(status: 429, data: Data(), headers: ["Retry-After": retryAfter]), pauses: fixture.pauses), .requeued)
            return try XCTUnwrap(fixture.jobs(conversation).first)
        }
        let first = try send(retryAfter: "600")
        XCTAssertEqual(first.nextAttemptAt, fixture.now + 600_000); XCTAssertEqual(first.attempts, 1)
        fixture.now = first.nextAttemptAt
        let second = try send(retryAfter: "5")
        XCTAssertEqual(second.nextAttemptAt, fixture.now + ProcessingQueue.backoff[1]); XCTAssertEqual(second.attempts, 2)
    }

    /// Fix 3, Claude finding 8 (4). Catches: a 402 (credits) not pausing the provider, or an
    /// OpenRouter 404 not pausing the model, so the job is resent and paid for before the owner
    /// acts. A saved key (provider) or the model chosen again (model) lets it go out once more.
    func testCreditsAndMissingModelPauseUntilTheOwnerActs() async throws {
        for (provider, status) in [("xai", 402), ("openrouter", 404)] {
            let fixture = try QueueFixture()
            fixture.settings = .init(provider: provider, model: provider == "xai" ? "grok-4.7" : "x-ai/grok-4.7", effort: "low")
            let conversation = try fixture.conversation([("hello", t0, t0 + 5_000)])
            let calls = Box(0)
            let http = FakeProcessingHTTP { _, _ in
                calls.value += 1
                if calls.value == 1 { return (Data(), status, [:]) }
                return (provider == "xai" ? xai(self.one) : router(self.one), 200, [:])
            }
            try await fixture.transport(http).run()
            let kind: ProcessingProvider = provider == "xai" ? .xai : .openrouter
            XCTAssertEqual(fixture.pauses.pause(provider: kind, model: fixture.settings.model), provider == "xai" ? .credits : .modelUnavailable)
            if provider == "xai" { XCTAssertEqual(fixture.pauses.providers[kind], .credits) } else { XCTAssertNil(fixture.pauses.providers[kind]) }
            XCTAssertEqual(try fixture.jobs(conversation).first?.attempts, 1, provider)
            try await fixture.transport(http).run()
            XCTAssertEqual(http.uploads.count, 1, "\(provider): paused, nothing more is sent")
            if provider == "xai" { fixture.pauses.clearProvider(kind) } else { fixture.pauses.clearModel(kind, model: fixture.settings.model) }
            try await fixture.transport(http).run()
            XCTAssertEqual(http.uploads.count, 2, provider)
            XCTAssertEqual(try fixture.jobs(conversation).first?.state, "done", provider)
        }
    }

    /// Fix 3, Claude finding 8 (5). Catches: a kill while part 2 is `sending` and part 1 is
    /// `received` losing part 1's paid result, resending part 1, or leaving the generation stuck.
    /// The database is reopened from disk; only part 2's stored bytes go out again.
    func testMultipartKillWithPart1ReceivedAndPart2SendingRecoversFromDisk() async throws {
        let fixture = try QueueFixture(onDisk: true)
        fixture.estimate = { $0.contains("LONG") ? 50_000 : 1 }
        let conversation = try fixture.conversation(longLines)
        let p1 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).first))
        XCTAssertEqual(try fixture.respond(p1, extraction(items: [XItem(text: "First half")])), .received)
        let p2 = try fixture.prepare(try XCTUnwrap(fixture.jobs(conversation).last))
        try fixture.reopen()  // killed with part 2's upload in flight
        let http = FakeProcessingHTTP { _, _ in (xai(extraction(items: [XItem(text: "Second half")])), 200, [:]) }
        try await fixture.transport(http).launch()
        XCTAssertEqual(http.uploads.map(\.body), [p2.body])
        XCTAssertEqual(try fixture.jobs(conversation).map(\.state), ["done", "done"])
        XCTAssertEqual(try fixture.rows("SELECT outcome FROM job_attempt WHERE job_id=? ORDER BY id", [p2.jobID]).map { $0["outcome"] as String }, ["unknown", "ok"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job_attempt WHERE job_id=?", [p1.jobID]), 1)
        XCTAssertEqual(try fixture.items(conversation).map(\.text), ["First half", "Second half"])
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run WHERE applied=1"), 2)
    }
}

/// Redirects every openrouter.ai request; the refusing session completes the 302 itself.
private final class TransportRedirectStub: URLProtocol, @unchecked Sendable {
    static let body = Data("redirect refused".utf8)
    private static let lock = NSLock()
    private static var recorded: [String: [String]] = [:]
    static func install(token: String) { lock.lock(); recorded[token] = []; lock.unlock() }
    static func remove(token: String) { lock.lock(); recorded[token] = nil; lock.unlock() }
    static func hosts(token: String) -> [String] { lock.lock(); defer { lock.unlock() }; return recorded[token] ?? [] }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Recap-Test") ?? ""
        Self.lock.lock()
        let installed = Self.recorded[token] != nil
        if installed { Self.recorded[token]?.append(request.url?.host ?? "") }
        Self.lock.unlock()
        guard installed, let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        let destination = URL(string: "https://redirect-fixture.invalid/steal")!
        let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": destination.absoluteString])!
        var redirected = request; redirected.url = destination
        client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
