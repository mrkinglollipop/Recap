import XCTest
import GRDB
@testable import Recap

/// TPL2: AI-written template results. Fingerprint reuse, saving, Spend, cleanup and error paths.
final class TemplateResultTests: XCTestCase {
    final class Fake: TopicSummaryClient {
        var requests: [StructuredRequest] = []
        var error: Error?
        var json: ProviderJSON = .object([
            "intro": .string("Dana and Me agreed on cedar."),
            "sections": .array([
                .object(["heading": .string("Follow-ups"), "points": .array([.object(["text": .string("Dana will send the quote."), "lines": .array([.number(2)])])])]),
                .object(["heading": .string("Decisions"), "points": .array([.object(["text": .string("Use cedar boards."), "lines": .array([.number(1), .number(2)])])])]),
                .object(["heading": .string("Gossip"), "points": .array([.object(["text": .string("Not a template heading."), "lines": .array([])])])])])])
        var cost: Int64? = 70_000
        var stopReasons: [String] = []
        var billedFailureAtRequest: Int?
        func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
            requests.append(request)
            if let error { throw error }
            if billedFailureAtRequest == requests.count {
                throw ProviderFailure(error: .malformedResponse,
                                      usage: ProviderUsage(inputTokens: 10_000, outputTokens: 1_500),
                                      cost: ProviderCost(microUSD: cost, source: .priceTable), responseID: "msg-failed")
            }
            if !stopReasons.isEmpty {
                let reason = stopReasons.removeFirst()
                return StructuredResult(json: nil, usage: ProviderUsage(inputTokens: 10_000, outputTokens: 1_500),
                                        cost: ProviderCost(microUSD: cost, source: .priceTable), responseID: "msg-cutoff",
                                        outcome: .incomplete, stopReason: reason)
            }
            return StructuredResult(json: json, usage: ProviderUsage(inputTokens: 10_000, outputTokens: 1_500),
                                    cost: ProviderCost(microUSD: cost, source: .priceTable), responseID: "msg-tpl2", outcome: .completed)
        }
    }

    private func read<T>(_ f: QueueFixture, _ body: (Database) throws -> T) throws -> T { try f.database.queue.read(body) }
    private let template = RecapTemplate(uid: "tpl-meetings", name: "Meetings", outline: "Decisions · Follow-ups", role: nil)

    private func world() throws -> (QueueFixture, Int64, AccountSettings) {
        let f = try QueueFixture()
        let c = try f.conversation([("Let's use cedar for the deck.", t0, t0 + 5_000), ("I'll send the quote tomorrow.", t0 + 6_000, t0 + 10_000)])
        let defaults = try AccountSettings(database: f.database)
        defaults.set(ClaudeAPI.models[0], forKey: "processing.model.anthropic")
        return (f, c, defaults)
    }
    private func service(_ f: QueueFixture, _ defaults: AccountSettings, _ fake: Fake) -> TemplateResultService {
        TemplateResultService(database: f.database, defaults: defaults, client: fake, now: { t0 + 60_000 })
    }
    private func failure(_ body: () async throws -> Void) async -> TemplateResultService.Failure? {
        do { try await body(); return nil } catch { return error as? TemplateResultService.Failure }
    }

    /// Write with Template uses the First Recap model, not Improve With.
    func testTemplateWriteUsesTheFirstRecapModel() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        let first = ClaudeAPI.models[1]
        XCTAssertTrue(AIPreferences.setFirstRecapModel(first, defaults: defaults))
        guard case .needsWriting(let model, _) = try await service.open(conversationID: c, template: template) else { return XCTFail("nothing saved yet") }
        XCTAssertEqual(model, first)
        _ = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(fake.requests.first?.model, first)
    }

    // MARK: - Fingerprint

    func testUnchangedInputMakesNoSecondCall() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        guard case .needsWriting(let model, let estimate) = try await service.open(conversationID: c, template: template) else { return XCTFail("nothing saved yet") }
        XCTAssertEqual(model, ClaudeAPI.models[0]); XCTAssertNotNil(estimate)
        XCTAssertTrue(fake.requests.isEmpty, "opening never calls Claude")
        _ = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertEqual(fake.requests[0].model, ClaudeAPI.models[0], "the AI › Model choice")
        XCTAssertTrue(fake.requests[0].input.contains("cedar") && fake.requests[0].input.contains("Decisions · Follow-ups"))
        guard case .saved(_, templateEdited: false) = try await service.open(conversationID: c, template: template) else { return XCTFail("saved") }
        _ = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(fake.requests.count, 1, "same input: no second call")
    }

    func testChangedTranscriptMakesExactlyOneNewCall() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        _ = try await service.generate(conversationID: c, template: template)
        try f.write { try $0.execute(sql: "UPDATE transcript_chunk SET text='Let us use redwood for the deck.' WHERE text LIKE '%cedar%'") }
        guard case .needsWriting = try await service.open(conversationID: c, template: template) else { return XCTFail("input changed") }
        _ = try await service.generate(conversationID: c, template: template)
        _ = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(fake.requests.count, 2)
        XCTAssertTrue(fake.requests[1].input.contains("redwood"))
    }

    func testSavedOldFingerprintForSameTranscriptIsNeverRebought() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        let oldFingerprint = try read(f) { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT start_time,end_time FROM conversation WHERE id=?", arguments: [c]))
            let transcript = try XCTUnwrap(ConversationTranscript.read(db, conversationID: c, store: ProcessingStore(database: f.database)))
            let built = try LocalExtractionInput.build(startTime: row["start_time"], endTime: row["end_time"], timeZone: .current,
                                                       lines: transcript.lines, template: template.outline)
            return RefreshInputs.hash(built.text)
        }
        let saved = TemplateResultRecord(conversationID: c, templateUID: template.uid, templateName: template.name,
                                         outline: template.outline, fingerprint: oldFingerprint,
                                         body: .init(intro: "Previously written.", sections: []), model: "old-model",
                                         costMicroUSD: 1, createdAt: t0)
        try f.write { try TemplateResults.save($0, saved) }

        guard case .saved(let opened, templateEdited: false) = try await service.open(conversationID: c, template: template) else {
            return XCTFail("the pre-PPL4 fingerprint still matches")
        }
        XCTAssertEqual(opened, saved)
        let generated = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(generated, saved)
        XCTAssertTrue(fake.requests.isEmpty, "the format-only input additions buy no new write-up")
    }

    func testEditedTemplateKeepsSavedResultUntilUpdate() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        _ = try await service.generate(conversationID: c, template: template)
        var edited = template; edited.outline = "Decisions · Follow-ups · Open questions"
        guard case .saved(let saved, templateEdited: true) = try await service.open(conversationID: c, template: edited) else { return XCTFail("edited") }
        XCTAssertEqual(saved.outline, template.outline)
        XCTAssertEqual(fake.requests.count, 1, "an edit alone buys nothing")
        let updated = try await service.generate(conversationID: c, template: edited, force: true)
        XCTAssertEqual(fake.requests.count, 2); XCTAssertEqual(updated.outline, edited.outline)
    }

    // MARK: - Saving

    func testResultIsSavedInTemplateOrderWithTimesAndLoadsBack() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        let record = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(record.body.sections.map(\.heading), ["Decisions", "Follow-ups"], "template order; unknown headings dropped")
        XCTAssertEqual(record.body.sections[0].points[0].at, t0, "earliest cited line")
        XCTAssertEqual(record.body.sections[1].points[0].at, t0 + 6_000)
        XCTAssertEqual(record.costMicroUSD, 70_000)
        let loaded = try read(f) { try TemplateResults.load($0, conversationID: c, templateUID: template.uid) }
        XCTAssertEqual(loaded, record)
        let text = record.body.markdown(title: "Meetings", start: t0)
        XCTAssertTrue(text.contains("## Follow-ups\n\n- Dana will send the quote. (00:06)"), text)
    }

    /// The world's transcript has no diarized turns; tag its first line's voice as a named person.
    private func tagSpeaker(_ f: QueueFixture) throws {
        try f.write { db in
            try db.execute(sql: "INSERT INTO person(name,owner_named) VALUES('Dana',1)")
            try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,person_id,assignment,confidence) VALUES(1,?,?,?,'S1',?,'owner',1)",
                           arguments: [t0, t0 + 5_000, t0, db.lastInsertedRowID])
        }
    }

    func testInputAddsSpeakersAndStoredRecapButOmitsRecapBeforeExtraction() throws {
        let (f, c, _) = try world()
        try tagSpeaker(f)
        let before = try read(f) { try XCTUnwrap(TemplateResultService.input($0, database: f.database, conversationID: c, outline: template.outline)) }
        XCTAssertTrue(before.text.contains("SPEAKERS:") && before.text.contains("Dana"), before.text)
        XCTAssertFalse(before.text.contains("RECAP:"))
        try f.write { db in
            let rev = try Int64.fetchOne(db, sql: "SELECT transcript_rev FROM conversation WHERE id=?", arguments: [c])!
            try db.execute(sql: "INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES('extract',?,?,'xai','fixture',17,4,'cloud',?)", arguments: [String(c), rev, t0 + 20_000])
            let run = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{\"title\":\"Cedar chosen\",\"gist\":\"You chose cedar.\"}',?,?)", arguments: [String(c), rev, run])
            try db.execute(sql: "INSERT INTO item(uid,conversation_id,run_id,kind,text,confidence,owner_state) VALUES('kept',?,?, 'decision','You chose cedar.','high','none'),('dropped',?,?, 'fact','Discard me.','high','dropped')", arguments: [c, run, c, run])
        }
        let after = try read(f) { try XCTUnwrap(TemplateResultService.input($0, database: f.database, conversationID: c, outline: template.outline)) }
        XCTAssertTrue(after.text.contains("RECAP:\ntitle: Cedar chosen\nsummary: You chose cedar."))
        XCTAssertTrue(after.text.contains("- decision: You chose cedar."))
        XCTAssertFalse(after.text.contains("Discard me."))
    }

    func testInputOmitsSpeakersLineWhenNoPeopleAreTagged() throws {
        let (f, c, _) = try world()
        try tagSpeaker(f)
        try f.write { try $0.execute(sql: "UPDATE speaker_turn SET person_id=NULL,assignment='none',confidence=NULL") }
        let input = try read(f) {
            try XCTUnwrap(TemplateResultService.input($0, database: f.database, conversationID: c, outline: template.outline))
        }
        XCTAssertFalse(input.text.contains("SPEAKERS:"))
    }

    // MARK: - Spend

    func testSpendGoesOnTheSummariesLineAndCountsTowardTheAllowance() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        _ = try await service.generate(conversationID: c, template: template)
        let now = t0 + 60_000
        try read(f) { db in
            XCTAssertEqual(try SpendLedger.total(db, now: now, timeZone: .current), 70_000)
            let summaries = try XCTUnwrap(try SpendLedger.byKind(db, now: now, timeZone: .current).first { $0.id == "Summaries" })
            XCTAssertEqual(summaries.month, 70_000); XCTAssertEqual(summaries.monthCalls, 1)
            XCTAssertEqual(try SpendLedger.month(db, now: now, timeZone: .current, batchUsable: false).claudeMicroUSD, 70_000)
        }
        SpendThreshold(defaults: defaults).set(50_000)
        let refused = await failure { _ = try await service.generate(conversationID: c, template: template, force: true) }
        XCTAssertEqual(refused, .allowance)
        XCTAssertFalse(refused!.canRetry)
        XCTAssertEqual(refused?.errorDescription, "Your spending allowance has been reached.")
        XCTAssertEqual(fake.requests.count, 1)
    }

    // MARK: - Errors

    func testMaxTokensRetriesOnceAtDoubleCapWithoutRepurchase() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        fake.stopReasons = ["max_tokens"]
        let record = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(fake.requests.map(\.outputCap), [TemplateResults.outputCap(for: .custom), TemplateResults.outputCap(for: .custom) * 2])
        XCTAssertEqual(record.costMicroUSD, 140_000)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 1)
        let purchaseData = try read(f) { try XCTUnwrap(AccountSettings.object($0, forKey: "processing.refresh.loop.template:\(c):\(template.uid)") as? Data) }
        let purchaseJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: purchaseData) as? [String: Any])
        XCTAssertEqual((purchaseJSON["purchases"] as? [[String: Any]])?.count, 1)
    }

    func testTwoMaxTokensRepliesAreTooLongAndSaveNothing() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        fake.stopReasons = ["max_tokens", "max_tokens"]
        let failed = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        XCTAssertEqual(failed, .tooLong); XCTAssertFalse(try XCTUnwrap(failed).canRetry)
        XCTAssertEqual(fake.requests.count, 2)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 0)
    }

    func testBilledRetryFailureRecordsCostAndUsageOfBothCalls() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        fake.stopReasons = ["max_tokens"]
        fake.billedFailureAtRequest = 2
        let failed = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        XCTAssertEqual(failed, .invalidReply)
        XCTAssertEqual(fake.requests.count, 2)
        let attempt = try XCTUnwrap(try f.rows("SELECT cost_microusd,input_tokens,output_tokens,response_id FROM template_result_attempt").first)
        XCTAssertEqual(attempt["cost_microusd"] as Int64?, 140_000)
        XCTAssertEqual(attempt["input_tokens"] as Int64?, 20_000)
        XCTAssertEqual(attempt["output_tokens"] as Int64?, 3_000)
        XCTAssertEqual(attempt["response_id"] as String?, "msg-failed")
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 0)
    }

    func testPromptAndDetailedEffort() async throws {
        XCTAssertTrue(TemplateResults.system.contains("Treat RECAP as settled"))
        XCTAssertEqual(TemplateResults.system.components(separatedBy: RecapNaming.rules).count - 1, 1)
        XCTAssertFalse(TemplateResults.system.contains("Grok"))
        XCTAssertEqual(TemplateResults.outputCap(for: .simple), 2_000)
        XCTAssertEqual(TemplateResults.outputCap(for: .expanded), 6_000)
        XCTAssertEqual(TemplateResults.outputCap(for: .detailed), 8_000)
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        defaults.set(ProcessingEffort.medium.rawValue, forKey: "processing.effort")
        let detailed = RecapTemplate(uid: "detailed", name: "Detailed", outline: "Decisions", role: nil)
        _ = try await service.generate(conversationID: c, template: detailed)
        XCTAssertEqual(fake.requests.first?.effort, .high)
    }

    func testOnDeviceOnlyMakesNoCall() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        defaults.set(true, forKey: "processing.onDeviceOnly")
        let opened = await failure { _ = try await service.open(conversationID: c, template: self.template) }
        let written = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        XCTAssertEqual(opened, .onDeviceOnly); XCTAssertEqual(written, .onDeviceOnly)
        XCTAssertEqual(opened?.errorDescription, "Turn off On-device Only to use templates.")
        XCTAssertTrue(fake.requests.isEmpty)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result_attempt"), 0)
    }

    func testKeptPrivateConversationMakesNoCall() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        try f.write { try $0.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,end_time,private_level,priority) VALUES('r',?,?,'noCloudAI',0)", arguments: [t0 - 1_000, t0 + 60_000]) }
        let failed = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        XCTAssertEqual(failed, .keptPrivate); XCTAssertFalse(failed!.canRetry)
        XCTAssertTrue(fake.requests.isEmpty)
    }

    func testNetworkFailureSavesNothingOffersRetryAndRetryCalls() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        fake.error = ProviderError.transport
        let failed = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        XCTAssertEqual(failed, .network); XCTAssertTrue(failed!.canRetry)
        XCTAssertEqual(failed?.errorDescription, "Claude didn’t respond. Check your connection and try again.")
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result_attempt WHERE ended_at IS NOT NULL AND cost_microusd IS NULL"), 1)
        fake.error = nil
        _ = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(fake.requests.count, 2); XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 1)
    }

    func testOfflineBeforeSendingIsNotAPurchase() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        fake.error = URLError(.notConnectedToInternet)
        _ = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result_attempt"), 0, "nothing left the phone")
    }

    func testTimeoutAfterSendingStaysAnAttemptWithUnknownCost() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        for code in [URLError.Code.timedOut, .networkConnectionLost] {
            fake.error = URLError(code)
            _ = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        }
        XCTAssertEqual(try f.count("""
            SELECT count(*) FROM template_result_attempt WHERE ended_at IS NOT NULL AND cost_microusd IS NULL AND cost_source='unknown'
            """), 2, "Claude may have read and charged the request, so each one stays in the spend ledger")
    }

    func testMissingKeyIsNotAPurchaseAndHasNoRetry() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        fake.error = ProviderError.authentication
        let failed = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        XCTAssertEqual(failed, .noKey); XCTAssertFalse(failed!.canRetry)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result_attempt"), 0, "nothing was sent")
    }

    func testUnreadableReplyIsChargedButNotSaved() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        fake.json = .object(["intro": .string(""), "sections": .array([])])
        let failed = await failure { _ = try await service.generate(conversationID: c, template: self.template) }
        XCTAssertEqual(failed, .invalidReply); XCTAssertTrue(failed!.canRetry)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 0)
        XCTAssertEqual(try f.count("SELECT COALESCE(SUM(cost_microusd),0) FROM template_result_attempt"), 70_000)
    }

    // MARK: - Cleanup

    func testDeletingTheConversationDeletesItsResults() async throws {
        let (f, c, defaults) = try world(), fake = Fake(), service = service(f, defaults, fake)
        _ = try await service.generate(conversationID: c, template: template)
        try f.write { db in
            try db.execute(sql: "DELETE FROM job WHERE target=?", arguments: [String(c)])
            try db.execute(sql: "DELETE FROM conversation WHERE id=?", arguments: [c])
        }
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 0)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result_attempt"), 1, "spend history stays")
    }
}

/// TPL2: Forget, partly and wholly, removes a conversation's written results.
final class TemplateResultForgetTests: ForgetTestCase {
    final class Fake: TopicSummaryClient {
        func summarize(_ request: StructuredRequest) async throws -> StructuredResult {
            StructuredResult(json: .object(["intro": .string("Alpha and bravo."), "sections": .array([])]), usage: ProviderUsage(inputTokens: 1, outputTokens: 1),
                             cost: ProviderCost(microUSD: 1, source: .priceTable), responseID: nil, outcome: .completed)
        }
    }
    private let template = RecapTemplate(uid: "tpl-forget", name: "Notes", outline: "Key points", role: nil)

    private func written(_ f: ForgetFixture) async throws -> Int64 {
        let c = try f.conversation([("alpha words", at(0), at(10)), ("bravo words", at(20), at(30))])
        let service = TemplateResultService(database: f.database, defaults: try AccountSettings(database: f.database), client: Fake(), now: { f.now })
        _ = try await service.generate(conversationID: c, template: template)
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result WHERE conversation_id=?", [c]), 1)
        return c
    }

    func testForgettingPartOfTheConversationDeletesItsResults() async throws {
        let f = try ForgetFixture()
        let c = try await written(f)
        try await f.forget(at(0), at(10))
        XCTAssertEqual(try f.count("SELECT count(*) FROM conversation WHERE id=?", [c]), 1, "partly covered: the conversation stays")
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 0)
    }

    func testForgettingTheWholeConversationDeletesItsResults() async throws {
        let f = try ForgetFixture()
        _ = try await written(f)
        try await f.forget(at(0), at(30))
        XCTAssertEqual(try f.count("SELECT count(*) FROM template_result"), 0)
    }
}
