import XCTest
import GRDB
@testable import Recap

final class NC1Tests: XCTestCase {
    private func operations(_ f: QueueFixture) -> ConversationOperations {
        ConversationOperations(store: f.store, settings: { f.settings }, now: { f.now })
    }
    private let words = "we should keep this discussion because the owner made a useful decision and wants to remember every detail of the next steps"
    private func hidden(_ f: QueueFixture, _ id: Int64) throws -> Bool {
        try f.database.queue.read { try Bool.fetchOne($0, sql: "SELECT ambient FROM conversation WHERE id=?", arguments: [id])! }
    }
    func testEachReasonIsDurableAndUndoRemovesTrainingExample() throws {
        let f = try QueueFixture(onDisk: true)
        let id = try f.conversation([(words, t0, t0 + 60_000)])
        for reason in ConversationLearning.Reason.allCases {
            let token = try operations(f).markNotConversation(id, reason: reason)
            XCTAssertTrue(try hidden(f, id))
            try f.database.queue.read { db in
                XCTAssertEqual(try String.fetchOne(db, sql: "SELECT hidden_reason FROM conversation WHERE id=?", arguments: [id]), reason.rawValue)
                let labels = try ConversationLearning.examples(db)
                XCTAssertEqual(labels.count, 1); XCTAssertEqual(labels.first?.reason, reason.rawValue)
                XCTAssertEqual(try ConversationLearning.model(db)?.revision, [token.id])
                XCTAssertFalse(try XCTUnwrap(ConversationLearning.model(db)).enabled, "Insufficient labels must abstain")
            }
            try operations(f).undo(token)
            XCTAssertFalse(try hidden(f, id))
            XCTAssertTrue(try f.database.queue.read { try ConversationLearning.examples($0).isEmpty })
        }
        try f.reopen()
        XCTAssertFalse(try hidden(f, id))
        XCTAssertEqual(try f.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM conversation_adjustment WHERE nc1_features IS NOT NULL") }, 5)
    }
    func testSplitAndCombinedLabelsCannotLeakOverlappingAudioAcrossHeldOutSplit() throws {
        let f = try QueueFixture()
        let original = try f.conversation([(words, t0, t0 + 60_000), (words, t0 + 80_000, t0 + 140_000)])
        let op = operations(f)
        let first = try op.markNotConversation(original, reason: .media)
        try op.separate(original, at: 2)
        let right = try XCTUnwrap(f.store.conversations().first { $0.startTime == t0 + 80_000 }).id
        let positive = try op.markNotConversation(right, false)
        var examples = try f.database.queue.read { try ConversationLearning.examples($0) }
        XCTAssertEqual(examples.map(\.id), [positive.id], "The old full-window snapshot overlaps the corrected right half")
        try op.undo(positive)
        examples = try f.database.queue.read { try ConversationLearning.examples($0) }
        XCTAssertEqual(examples.map(\.id), [first.id], "Undo restores the original labelled snapshot")
        try op.markNotConversation(right, false)
        try op.combine(original, right)
        let combined = try op.markNotConversation(original, reason: .alone)
        examples = try f.database.queue.read { try ConversationLearning.examples($0) }
        XCTAssertEqual(examples.map(\.id), [combined.id], "The new combined label retires both overlapping old snapshots, even with different source ids")
    }
    func testShowAgainIsPositiveLabelUndoRestoresPreviousLabelAndOwnerWins() throws {
        let f = try QueueFixture()
        let id = try f.conversation([(words, t0, t0 + 60_000)])
        let op = operations(f)
        try op.markNotConversation(id, reason: .media)
        let shown = try op.markNotConversation(id, false)
        XCTAssertFalse(try hidden(f, id))
        XCTAssertEqual(try f.database.queue.read { try ConversationLearning.examples($0).map(\.reason) }, ["conversation"])
        try f.write { try ConversationOperations.applyDeviceClassification($0, conversation: id, reason: "background", now: f.now) }
        XCTAssertFalse(try hidden(f, id))
        try op.undo(shown)
        XCTAssertTrue(try hidden(f, id))
        XCTAssertEqual(try f.database.queue.read { try ConversationLearning.examples($0).map(\.reason) }, ["media"])
    }
    func testFeaturesUseSpeechUnionAndRealSpeakerTurnsAndUnknownAudio() throws {
        let f = try QueueFixture()
        let id = try f.conversation([("one two three four", t0, t0 + 10_000), ("five six", t0 + 5_000, t0 + 15_000), ("seven eight", t0 + 50_000, t0 + 60_000)])
        try f.write { db in
            for (lo, hi, voice) in [(t0, t0 + 10_000, 1), (t0 + 10_000, t0 + 30_000, 2), (t0 + 30_000, t0 + 60_000, 1)] {
                try db.execute(sql: "INSERT INTO speaker_turn(segment_id,start_time,end_time,batch_start,batch_label,voice_cluster) VALUES(1,?,?,?,?,?)", arguments: [lo, hi, t0, "S\(voice)", voice])
            }
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=?", arguments: [id]))
            let result = try ConversationLearning.features(db, conversation: row, root: nil, timeZone: f.store.timeZone)
            XCTAssertEqual(result.speechFraction, 25.0 / 60, accuracy: 0.00001)
            XCTAssertEqual(result.wordsPerMinute, 8)
            XCTAssertEqual(result.speakerCount, 2); XCTAssertEqual(result.turnsPerMinute, 2)
            XCTAssertEqual(result.monologueShare, 0.5)
            XCTAssertNil(result.loudness); XCTAssertNil(result.musicLikelihood); XCTAssertNil(result.spectralFlatness)
        }
    }
    func testAdjacentSplitDoesNotBorrowTheNextConversationsWordsOrSpeech() throws {
        let f = try QueueFixture()
        let left = try f.conversation([("call tomorrow", t0, t0 + 2_000), (words, t0 + 2_000, t0 + 62_000)])
        try operations(f).separate(left, at: 2)
        try f.write { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id=?", arguments: [left]))
            let features = try ConversationLearning.features(db, conversation: row, root: nil, timeZone: f.store.timeZone)
            XCTAssertEqual(features.speechSeconds, 2); XCTAssertEqual(features.words, 2)
            XCTAssertEqual(features.wordsPerMinute, 60)
            // The length baseline now counts the lines the extraction reads (`ConversationRules.stats` ends where
            // `ConversationTranscript.pendantEndExclusive` does), so it no longer borrows the next part either:
            // two words in two seconds is under the legacy 15 s / 20 word bar.
            XCTAssertTrue(features.baselineHidden, "The CS2 length baseline counts only this part's own lines")
        }
    }
    /// Artificial feature-labelled examples, distinct conversations, deterministic perturbations.
    /// This measures the algorithm and cold-start rule; it is not owner/provider accuracy.
    static var syntheticLabels: [ConversationLearning.Example] {
        (1...200).map { index in
            let hidden = (index / 5) % 2 == 0
            let jitter = Double(index % 7) / 500
            let features = ConversationLearning.Features(speechFraction: 0.8 + jitter, wordsPerMinute: 125 + Double(index % 9),
                speakerCount: 2, turnsPerMinute: 8 + jitter, monologueShare: 0.5,
                loudness: hidden ? -15 : -35, spectralFlatness: hidden ? 0.8 : 0.05,
                musicLikelihood: hidden ? 0.99 : 0.01, hour: 12)
            return .init(id: Int64(index), conversation: Int64(index), reason: hidden ? "media" : "conversation", features: features)
        }
    }
    func testMeasuredClassifierUsesHeldOutSplitAndImprovesHiddenRecallWithoutFalseHides() throws {
        let model = ConversationLearning.train(Self.syntheticLabels)
        XCTAssertEqual(model.trainingCount, 160); XCTAssertEqual(model.heldOutCount, 40)
        XCTAssertEqual(model.baseline.fp, 0); XCTAssertEqual(model.candidate.fp, 0)
        XCTAssertGreaterThan(model.candidate.recall, model.baseline.recall)
        XCTAssertEqual(model.candidate.precision, 1)
        XCTAssertTrue(model.enabled)
        let positive = try XCTUnwrap(Self.syntheticLabels.first { $0.hidden })
        XCTAssertEqual(ConversationLearning.reason(for: positive.features, model: model, examples: Self.syntheticLabels), "media")
        for example in Self.syntheticLabels where !example.hidden {
            XCTAssertNil(ConversationLearning.reason(for: example.features, model: model, examples: Self.syntheticLabels))
        }
        for example in ConversationLearning.challenges where !example.hidden {
            XCTAssertNil(ConversationLearning.reason(for: example.features, model: model, examples: Self.syntheticLabels))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        print("NC1_MEASUREMENT " + String(decoding: try encoder.encode(model), as: UTF8.self))
    }
    func testAdverseHeldOutLabelDisablesGateAndColdStartNeverHides() throws {
        var examples = Self.syntheticLabels
        let idx = try XCTUnwrap(examples.firstIndex { $0.conversation % 5 == 0 && $0.hidden })
        examples[idx].reason = "conversation"
        XCTAssertFalse(ConversationLearning.train(examples).enabled, "A false hide in holdout rejects the candidate")
        XCTAssertFalse(ConversationLearning.train(Array(examples.prefix(10))).enabled)
        XCTAssertNil(ConversationLearning.reason(for: examples[0].features, model: ConversationLearning.train([]), examples: []))
    }
    func testClassifierFalseHideRejectsEvenWhenTheBriefBaselineAlreadyHidesIt() throws {
        var examples = Self.syntheticLabels
        let idx = try XCTUnwrap(examples.firstIndex { $0.conversation % 5 == 0 && $0.hidden })
        examples[idx].reason = "conversation"
        examples[idx].features.speechSeconds = 1; examples[idx].features.words = 1
        XCTAssertTrue(examples[idx].features.baselineHidden)
        XCTAssertFalse(ConversationLearning.train(examples).enabled, "An existing baseline mistake cannot excuse a confident classifier mistake")
    }
    func testAmbiguousSingleSpeakerSpeechCannotLearnToHideUsefulDictation() {
        let f = ConversationLearning.challenges[0].features
        let labels = (1...100).map { ConversationLearning.Example(id: Int64($0), conversation: Int64($0), reason: $0 % 2 == 0 ? "alone" : "conversation", features: f) }
        let model = ConversationLearning.train(labels)
        XCTAssertFalse(model.enabled)
        XCTAssertNil(ConversationLearning.reason(for: f, model: model, examples: labels))
    }
    func testFewShotIncludesRecentAndSimilarFeaturesOnlyAndExcludesTarget() throws {
        let labels = Self.syntheticLabels
        let block = try XCTUnwrap(ConversationLearning.fewShot(labels, for: labels[0].features, excluding: 200))
        XCTAssertEqual(block.components(separatedBy: "\n").count, 7)
        XCTAssertTrue(block.contains("label=media")); XCTAssertTrue(block.contains("label=conversation"))
        XCTAssertTrue(block.contains("spectral_flatness=")); XCTAssertFalse(block.contains("TRANSCRIPT"))
        XCTAssertNil(ConversationLearning.fewShot([labels[0]], for: labels[0].features, excluding: 1))
        var context = ExtractionInputBuilder.Context(startTime: t0, endTime: t0 + 60_000, timeZone: TimeZone(secondsFromGMT: 0)!, placeName: nil,
            previous: nil, people: [], threads: [], keep: [], dropped: [], lines: [.init(segmentID: 1, segmentUID: "one", startTime: t0, endTime: t0 + 60_000, text: "current conversation")])
        context.ownerLabels = block; context.classificationFeatures = labels[0].features
        let identity = ExtractionInputBuilder.Identity(target: "999", inputRevision: 1, provider: "fixture", model: "fake", effort: "low")
        let input = try XCTUnwrap(ExtractionInputBuilder().build(context, identity: identity).first?.input)
        XCTAssertTrue(input.contains(block)); XCTAssertTrue(input.contains("CURRENT CLASSIFICATION FEATURES"))
        context.source = .init(kind: .text, timed: false, timeKnown: false, ownerIsMe: false)
        let imported = try XCTUnwrap(ExtractionInputBuilder().build(context, identity: identity).first?.input)
        XCTAssertFalse(imported.contains("OWNER LABEL EXAMPLES")); XCTAssertFalse(imported.contains("CURRENT CLASSIFICATION FEATURES"))
        XCTAssertFalse(ConversationLearning.fewShotEnabled, "No provider accuracy measurement yet; do not ship unmeasured intervention")
        XCTAssertFalse(ExtractionContract.prompt.contains("OWNER LABEL EXAMPLES"), "Disabled few-shot instructions must not change baseline model behavior")
    }
    func testLearnedGateStopsUnsentJobsPreservesOwnerChoiceAndWithdrawsAfterRetrain() throws {
        let f = try QueueFixture()
        let target = try f.conversation([(words, t0, t0 + 60_000)])
        let labels = Self.syntheticLabels.map { e -> ConversationLearning.Example in
            var e = e; e.conversation += 100; return e
        }
        let encoded = JSONEncoder()
        try f.write { db in
            for e in labels {
                let start = t0 + e.conversation * 1_000_000
                try db.execute(sql: "INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(?,?,?,'2026-11-11','closed')", arguments: [e.conversation, start, start + 60_000])
                try db.execute(sql: "INSERT INTO conversation_adjustment(kind,origin,start_time,end_time,value,previous_value,reason,created_at,nc1_features,nc1_conversation_id) VALUES('ambient','manual',?,?,?,0,?,0,?,?)",
                    arguments: [start, start + 60_000, e.hidden, e.hidden ? e.reason : nil, String(decoding: try encoded.encode(e.features), as: UTF8.self), e.conversation])
            }
            try ConversationLearning.retrain(db)
            XCTAssertTrue(try XCTUnwrap(ConversationLearning.model(db)).enabled)
            let media = try XCTUnwrap(labels.first { $0.hidden }).features
            XCTAssertTrue(try ConversationOperations.learnedPrefilter(db, conversation: target, store: f.store, now: f.now, measure: { _, _ in media }))
            XCTAssertTrue(try Bool.fetchOne(db, sql: "SELECT ambient FROM conversation WHERE id=?", arguments: [target])!)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM job WHERE target=? AND desired=1", arguments: [String(target)]), 0)
            // Remove enough active labels to invalidate the held-out release decision.
            try db.execute(sql: "UPDATE conversation_adjustment SET undone_at=1 WHERE origin='manual'")
            try ConversationLearning.retrain(db, store: f.store, settings: f.settings, now: f.now)
            XCTAssertFalse(try XCTUnwrap(ConversationLearning.model(db)).enabled)
            XCTAssertFalse(try Bool.fetchOne(db, sql: "SELECT ambient FROM conversation WHERE id=?", arguments: [target])!)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM job WHERE target=? AND desired=1 AND state='queued'", arguments: [String(target)]), 1)
        }
        try operations(f).markNotConversation(target, false)
        try f.write { db in
            let media = try XCTUnwrap(labels.first { $0.hidden }).features
            XCTAssertFalse(try ConversationOperations.learnedPrefilter(db, conversation: target, store: f.store, now: f.now, measure: { _, _ in media }))
        }
        XCTAssertFalse(try hidden(f, target))
    }

    func testRawAudioLoudnessAndFlatnessSeparateToneFromNoise() {
        let tone = (0..<16_000).map { Int16(8_000 * sin(2 * .pi * 1_000 * Double($0) / 16_000)) }
        var state: UInt64 = 12
        let noise: [Int16] = (0..<16_000).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int16(Int((state >> 32) % 16_000) - 8_000)
        }
        let a = ConversationLearningAudio.measure(tone), b = ConversationLearningAudio.measure(noise)
        XCTAssertEqual(a.0, -15.26, accuracy: 0.2)
        XCTAssertLessThan(a.1, 0.01); XCTAssertGreaterThan(b.1, 0.3)
        XCTAssertEqual(ConversationLearningAudio.measure(Array(repeating: 0, count: 16_000)).0, -100)
    }
    func testAppleSoundAnalysisRunsWhenBuiltInClassifierIsAvailable() throws {
        let pcm = (0..<32_000).map { Int16(8_000 * sin(2 * .pi * 1_000 * Double($0) / 16_000)) }
        guard let probability = ConversationLearningAudio.soundLikelihood(pcm) else {
            throw XCTSkip("Apple built-in sound classifier unavailable in this simulator")
        }
        XCTAssertTrue((0...1).contains(probability))
        print("NC1_SOUNDANALYSIS probability=\(probability)")
    }
    func testFixedSyntheticChallengesAddNoFalseHides() {
        let examples = Self.syntheticLabels
        let model = ConversationLearning.train(examples)
        var baseline = ConversationLearning.Counts(), candidate = ConversationLearning.Counts()
        for e in ConversationLearning.challenges {
            baseline.add(hidden: e.hidden, predicted: e.features.baselineHidden)
            candidate.add(hidden: e.hidden, predicted: e.features.baselineHidden || ConversationLearning.reason(for: e.features, model: model, examples: examples) != nil)
        }
        XCTAssertLessThanOrEqual(candidate.fp, baseline.fp)
        XCTAssertGreaterThanOrEqual(candidate.precision, baseline.precision)
        XCTAssertGreaterThanOrEqual(candidate.recall, baseline.recall)
        print("NC1_CHALLENGES baseline=\(baseline) candidate=\(candidate)")
    }
    func testLabelledConversationCannotBeItsOwnTrainingAndHeldOutExample() throws {
        let f = try QueueFixture()
        let id = try f.conversation([(words, t0, t0 + 60_000)])
        let op = operations(f)
        try op.markNotConversation(id, reason: .background)
        try op.markNotConversation(id, reason: .media)
        try op.markNotConversation(id, false)
        let labels = try f.database.queue.read { try ConversationLearning.examples($0) }
        XCTAssertEqual(labels.count, 1); XCTAssertEqual(labels[0].reason, "conversation")
        XCTAssertEqual(ConversationLearning.train(labels).trainingCount + ConversationLearning.train(labels).heldOutCount, 1)
    }
}

@MainActor
final class NC1FixerTests: XCTestCase {
    func testSelectedReasonUndoAndShowAgainTravelThroughFixer() async throws {
        var selected: [ConversationLearning.Reason] = [], shown: [Bool] = [], undone: [Int64] = []
        let actions = ConversationFixer.Actions(combine: { _, _ in .init(id: 1) }, separate: { _, _ in .init(id: 1) },
            markNotConversation: { _, hidden in shown.append(hidden); return .init(id: 2) }, undo: { undone.append($0.id) }, joins: { _, _ in [] },
            labelReason: { _, reason in selected.append(reason); return .init(id: 3) })
        let fixer = ConversationFixer(actions: actions, toasts: FixToasts())
        let conversation = RecapConversation(id: "nc1", startMilliseconds: t0, endMilliseconds: t0 + 60_000, lines: [], conversationID: 4)
        await fixer.markNotConversation(conversation, reason: .media)
        XCTAssertEqual(selected, [.media]); XCTAssertEqual(fixer.toasts.current?.title, "Hidden from Recaps")
        try await XCTUnwrap(fixer.toasts.current?.undo)()
        XCTAssertEqual(undone, [3])
        await fixer.markNotConversation(conversation, false)
        XCTAssertEqual(shown, [false]); XCTAssertEqual(fixer.toasts.current?.title, "Back in Recaps")
        try await XCTUnwrap(fixer.toasts.current?.undo)()
        XCTAssertEqual(undone, [3, 2])
        fixer.toasts.dismiss()
    }
}
