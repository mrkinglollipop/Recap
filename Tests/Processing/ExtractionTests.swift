import XCTest
import CryptoKit
@testable import Recap

final class ExtractionTests: XCTestCase {
    private let start: Int64 = 1_794_405_720_000 // 2026-11-11 14:02 UTC
    private var utc: TimeZone { TimeZone(secondsFromGMT: 0)! }

    func testValidatorTrimsTitlesAndGistsAtSentenceOrWordBoundaries() {
        let sentence = String(repeating: "A complete sentence has useful words. ", count: 12)
        let gist = ExtractionValidator.trimmed(sentence + "unfinished", limit: 300)
        XCTAssertLessThanOrEqual(gist.unicodeScalars.count, 300)
        XCTAssertTrue(gist.hasSuffix("."))

        let words = String(repeating: "boundary ", count: 50) + "partialword"
        let clipped = ExtractionValidator.trimmed(words, limit: 80)
        XCTAssertLessThanOrEqual(clipped.unicodeScalars.count, 80)
        XCTAssertTrue(clipped.hasSuffix("…"))
        XCTAssertFalse(clipped.hasSuffix("part…"))

        let price = ExtractionValidator.trimmed("Budget $3.50 " + String(repeating: "supports the complete project ", count: 20), limit: 80)
        XCTAssertTrue(price.contains("$3.50"), "a decimal point is not a sentence boundary")
        XCTAssertTrue(price.hasSuffix("…"))

        let doctor = ExtractionValidator.trimmed("Dr. Lang " + String(repeating: "explained the detailed findings ", count: 20), limit: 80)
        XCTAssertTrue(doctor.contains("Lang"), "an early abbreviation must not discard most of the gist")
        XCTAssertTrue(doctor.hasSuffix("…"))

        let originalTitle = "A specific title made from several complete words that continues well beyond the title limit"
        let title = ExtractionValidator.trimmed(originalTitle, limit: 80)
        XCTAssertLessThanOrEqual(title.unicodeScalars.count, 80)
        XCTAssertTrue(title.hasSuffix("…"))
        let next = originalTitle.unicodeScalars.dropFirst(title.dropLast().unicodeScalars.count).first
        XCTAssertTrue(next.map { CharacterSet.whitespacesAndNewlines.contains($0) } == true,
                      "the ellipsis replaces text at a word boundary")
    }

    private func context(lines: [ProcessingStore.TranscriptLine]? = nil) -> ExtractionInputBuilder.Context {
        .init(startTime: start, endTime: start + 1_740_000, timeZone: utc, placeName: "Home",
              previous: .init(startTime: start - 2_520_000, endTime: start - 840_000,
                              title: "Deck footing plan", gist: "Dan and I agreed to check the footings."),
              people: [.init(id: 2, name: "Dan", aliases: ["Daniel", "contractor"], lastSeen: start),
                       .init(id: 1, name: "Me", aliases: [], lastSeen: start + 1)],
              threads: [.init(id: 4, title: "Deck rebuild", lastSeen: start)],
              keep: [.init(id: 88, kind: "promise", text: "Send Dan deck photos by Fri")],
              dropped: [.init(id: 91, kind: "fact", text: "Lumber is $4 a board")],
              lines: lines ?? [line(2, offset: 31_000, text: "I'll send the photos by Friday."),
                               line(1, offset: 10_001, text: "Let's rebuild the deck.")])
    }

    private func line(_ segment: Int64, offset: Int64, text: String) -> ProcessingStore.TranscriptLine {
        .init(segmentID: segment, segmentUID: "segment-\(segment)", startTime: start + offset,
              endTime: start + offset + 2_345, text: text)
    }

    private var identity: ExtractionInputBuilder.Identity {
        .init(target: "7", inputRevision: 9, provider: "xai", model: "grok-4.7", effort: "low")
    }

    func testPersonMatchingKeepsFuzzySuggestionsButExtractionRequiresExactName() {
        for (a, b) in [("Ky Demarko", "Kai DeMarco"), ("Jon", "John"), ("Liam O’Brien", "liam obrien"), ("José Diaz", "Jose Diaz"), ("Alan", "Allan"), ("Sara", "Sarah"), ("Philip Reyes", "Phillip Reyes")] {
            XCTAssertTrue(PersonNameMatcher.likelySame(a, b), "\(a) / \(b)")
        }
        for (a, b) in [("Jay DeMarco", "Kai DeMarco"), ("Dan", "Daniel"), ("Jan", "Jon"), ("Mary", "Mark"), ("John Smith", "Jane Smith"), ("Kai Smith", "Kai Demarko"), ("Person1", "Person2"),
                       // AUD-PPL2: clearly different first names, not spellings of one.
                       ("Paul", "Paula"), ("Eric Jones", "Erica Jones"), ("Ryan", "Bryan"), ("Dana", "Diana"), ("Carl", "Carol"), ("Hannah", "Anna"), ("Hal", "Al")] {
            XCTAssertFalse(PersonNameMatcher.likelySame(a, b), "\(a) / \(b)")
        }
        let ai = ExtractionPerson(id: 1, name: "Ky Demarko", aliases: [], lastSeen: start)
        let owner = ExtractionPerson(id: 2, name: "Kai DeMarco", aliases: [], lastSeen: nil, ownerNamed: true, voiceTagged: true)
        XCTAssertEqual(PersonNameMatcher.match("Ky Demarko", among: [ai, owner])?.id, 1)
        XCTAssertNil(PersonNameMatcher.match("Ky", among: [owner]))
    }

    func testVoiceTaggedPeopleSurviveContextCapAndOwnerMapIsExplicit() throws {
        var value = context()
        value.people = (1...160).map { .init(id: Int64($0), name: "Person\($0)", aliases: [], lastSeen: start + Int64($0)) }
        value.people.append(.init(id: 999, name: "Kai DeMarco", aliases: [], lastSeen: nil, ownerNamed: true, voiceTagged: true))
        value.speakers = [.init(number: 2, personID: 999, name: "Kai DeMarco", ownerNamed: true)]
        let part = try XCTUnwrap(ExtractionInputBuilder().build(value, identity: identity).first)
        XCTAssertEqual(part.people.first?.id, 999)
        XCTAssertTrue(part.input.contains("SPEAKERS: Speaker 2 = Kai DeMarco (owner-named), p999"))
        XCTAssertTrue(ExtractionContract.prompt.contains("A SPEAKERS name marked (owner-named) is final")) // PPL4 (#111) reworded "assignment is authoritative"
        XCTAssertGreaterThan(ExtractionContract.refreshPromptVersion, 0)
        XCTAssertGreaterThan(ExtractionContract.refreshSchemaVersion, 0)
    }

    /// TOP1: THREADS offers the owner's own topics whatever their age, then broad topics before one-offs, then the most
    /// recent; a topic nobody touched in a year is left out.
    func testThreadsOfferOwnerTopicsThenBroadTopicsBeforeOneOffs() throws {
        let day: Int64 = 86_400_000
        var value = context()
        value.threads = [
            .init(id: 1, title: "Yesterday's one-off", lastSeen: start - day, conversations: 1),
            .init(id: 2, title: "Kitchen remodel", lastSeen: start - 200 * day, conversations: 9),
            .init(id: 3, title: "Pottery club", lastSeen: start - 900 * day, conversations: 2, ownerNamed: true),
            .init(id: 4, title: "Forgotten trip", lastSeen: start - 400 * day, conversations: 5),
        ]
        let part = try XCTUnwrap(ExtractionInputBuilder().build(value, identity: identity).first)
        XCTAssertTrue(part.input.contains("THREADS: t3 Pottery club | t2 Kitchen remodel | t1 Yesterday's one-off\n"), part.input)
    }

    /// TOP1: topics are broad, short and reused loosely.
    func testPromptAsksForBroadReusedTopics() {
        XCTAssertTrue(ExtractionContract.prompt.contains("titled in one to four plain words"))
        XCTAssertTrue(ExtractionContract.prompt.contains("Reuse a t ref from THREADS whenever one covers the subject, even loosely"))
    }

    func testGoldenInputText() throws {
        let part = try XCTUnwrap(ExtractionInputBuilder().build(context(), identity: identity).first)
        // ULB1: no line has a voice label, so the VOICES line says so.
        XCTAssertEqual(part.input, """
        CONVERSATION Wed 2026-11-11 2:02 PM-2:31 PM at Home
        VOICES: The transcript has no speaker labels.
        PREVIOUS: 1:20 PM-1:48 PM "Deck footing plan" | Dan and I agreed to check the footings.
        PEOPLE: p1 Me | p2 Dan (Daniel; contractor)
        THREADS: t4 Deck rebuild
        KEEP (owner-confirmed; do not re-emit; set same_as if found again): i88 promise "Send Dan deck photos by Fri"
        DROPPED (owner rejected; never re-emit): i91 fact "Lumber is $4 a board"
        TRANSCRIPT:
        [c1 2:02:10 PM] Let's rebuild the deck.
        [c2 2:02:31 PM] I'll send the photos by Friday.
        """)
    }

    /// ULB1: a pendant transcript with no voice label at all says so in one VOICES line under the
    /// CONVERSATION line; one labelled person line is enough to leave it out. A blank label is no label.
    func testUnlabelledPendantInputSaysTheTranscriptHasNoSpeakerLabels() throws {
        func labelled(_ speaker: String?, _ offset: Int64, _ text: String) -> ProcessingStore.TranscriptLine {
            var value = line(1, offset: offset, text: text); value.speaker = speaker; return value
        }
        func input(_ lines: [ProcessingStore.TranscriptLine]) throws -> String {
            try XCTUnwrap(ExtractionInputBuilder().build(context(lines: lines), identity: identity).first).input
        }
        let bare = try input([labelled(nil, 10_001, "I'm working Wednesday and Friday."), labelled(nil, 31_000, "Okay.")])
        XCTAssertEqual(Array(bare.components(separatedBy: "\n").prefix(2)),
                       ["CONVERSATION Wed 2026-11-11 2:02 PM-2:31 PM at Home", ExtractionInputBuilder.unlabelledLine])
        XCTAssertEqual(ExtractionInputBuilder.unlabelledLine, "VOICES: The transcript has no speaker labels.")
        XCTAssertTrue(bare.hasSuffix("[c1 2:02:10 PM] I'm working Wednesday and Friday.\n[c2 2:02:31 PM] Okay."), bare)

        let blank = try input([labelled("", 10_001, "I'm working Wednesday and Friday."), labelled(" ", 31_000, "Okay.")])
        XCTAssertTrue(blank.contains("\n\(ExtractionInputBuilder.unlabelledLine)\n"), blank)
        XCTAssertTrue(blank.hasSuffix("[c1 2:02:10 PM] I'm working Wednesday and Friday.\n[c2 2:02:31 PM] Okay."), "a blank label goes out bare")

        let partly = try input([labelled("Voice 2", 10_001, "I'm working Wednesday and Friday."), labelled(nil, 31_000, "Okay.")])
        XCTAssertFalse(partly.contains("VOICES:"), partly)
        XCTAssertTrue(partly.hasSuffix("[c1 2:02:10 PM] Voice 2: I'm working Wednesday and Friday.\n[c2 2:02:31 PM] Okay."), partly)

        let all = try input([labelled("Me", 10_001, "Let's rebuild the deck."), labelled("Dan", 31_000, "Sure.")])
        XCTAssertFalse(all.contains("VOICES:"), all)

        // Only sound marked as not a person: there is no voice to label, so no note.
        var media = labelled(nil, 10_001, "Previously on the show.")
        media.nonPersonReason = .media
        XCTAssertFalse(try input([media]).contains("VOICES:"))
        XCTAssertFalse(try input([]).contains("VOICES:"))

        // An import says it in its SOURCE line instead, with the same words.
        var imported = context(lines: [labelled(nil, 10_001, "Let's rebuild the deck.")])
        imported.source = .init(kind: .audio, timed: true, timeKnown: true, ownerIsMe: false)
        let importInput = try XCTUnwrap(ExtractionInputBuilder().build(imported, identity: identity).first).input
        XCTAssertFalse(importInput.contains("VOICES:"))
        XCTAssertTrue(importInput.contains("SOURCE: imported audio, not from the owner's pendant. " + ExtractionInputBuilder.noSpeakerLabels))
    }

    /// ULB1: what a bare line means is said once, in the shared WHO IS SPEAKING block, and reaches every
    /// prompt that uses it; the block no longer claims every line starts with who spoke.
    func testUnlabelledLineDefinitionIsSharedOnce() {
        XCTAssertEqual(RecapNaming.rules.components(separatedBy: RecapNaming.unlabelled).count - 1, 1)
        XCTAssertFalse(RecapNaming.rules.contains("Each transcript line starts with who spoke"))
        XCTAssertTrue(RecapNaming.unlabelled.contains("do not assume it is the owner"))
        XCTAssertFalse(RecapNaming.unlabelled.contains("\n"))
        for prompt in [ExtractionContract.prompt, ProfileExtractionContract.prompt, TemplateResults.system] {
            XCTAssertEqual(prompt.components(separatedBy: RecapNaming.unlabelled).count - 1, 1)
        }
    }

    func testSourceMapHasMillisecondAnchorsAndOriginalQuotesAndRoundTrips() throws {
        let part = try XCTUnwrap(ExtractionInputBuilder().build(context(), identity: identity).first)
        XCTAssertEqual(part.sourceMap["c1"], .init(segmentID: 1, startTime: start + 10_001,
                                                 endTime: start + 12_346, quote: "Let's rebuild the deck."))
        XCTAssertEqual(part.sourceMap["c2"]?.quote, "I'll send the photos by Friday.")
        let data = try JSONEncoder().encode(part.sourceMap)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [Any]])
        XCTAssertEqual(json["c1"]?.count, 4)
        XCTAssertEqual(json["c1"]?[0] as? Int, 1)
        XCTAssertEqual(json["c1"]?[1] as? Int64, start + 10_001)
        XCTAssertEqual(try JSONDecoder().decode([String: ExtractionSource].self, from: data), part.sourceMap)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("chunk"))
    }

    func testSourceTupleWithWrongArityFailsToDecode() {
        let long = Data(#"{"c1":[9,1,2,"q","extra"]}"#.utf8)
        let short = Data(#"{"c1":[9,1,2]}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode([String: ExtractionSource].self, from: long))
        XCTAssertThrowsError(try JSONDecoder().decode([String: ExtractionSource].self, from: short))
    }

    func testOptionalContextAndRecentEntityCaps() throws {
        var value = context()
        value.previous = nil
        value.placeName = nil
        value.people = (1...160).map { .init(id: Int64($0), name: "Person\($0)", aliases: [], lastSeen: start + Int64($0)) }
        value.threads = (1...130).map { .init(id: Int64($0), title: "Topic\($0)", lastSeen: start + Int64($0)) }
        let part = try XCTUnwrap(ExtractionInputBuilder().build(value, identity: identity).first)
        XCTAssertFalse(part.input.contains("PREVIOUS:"))
        XCTAssertFalse(part.input.contains(" at "))
        XCTAssertEqual(part.people.count, 150)
        XCTAssertEqual(part.people.first?.id, 160)
        XCTAssertEqual(part.people.last?.id, 11)
        XCTAssertEqual(part.threads.count, ExtractionInputBuilder.topicLimit)
        XCTAssertEqual(part.threads.first?.id, 130)
        XCTAssertEqual(part.threads.last?.id, 11)
    }

    private func payload(items: [[String: Any]], people: [[String: Any]] = [], threads: [[String: Any]] = []) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["title": "Deck", "gist": "We planned the deck.", "ambient": false,
            "continues_previous": true, "looks_like_two": false, "people": people, "threads": threads, "items": items])
    }

    private func item(chunks: [String] = ["c1"], person: String = "p2", thread: String = "t4", sameAs: String = "") -> [String: Any] {
        ["evidence": "I'll send the photos by Friday.", "kind": "promise", "text": "Send photos by Friday",
         "direction": "i_owe", "person_ref": person, "thread_ref": thread, "due_date": "2026-11-13",
         "chunks": chunks, "confidence": "high", "same_as": sameAs]
    }

    private var map: [String: ExtractionSource] {
        ["c1": .init(segmentID: 9, startTime: start + 123, endTime: start + 456, quote: "saved original")]
    }

    func testCloudPlaceholderTitleUsesADeclaredTopicOrItsOwnSummary() throws {
        for placeholder in ["Conversation", " \n "] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload(items: [], threads: [["ref": "nt1", "title": "Saturday trip"]])) as? [String: Any])
            object["title"] = placeholder
            var data = try JSONSerialization.data(withJSONObject: object)
            var result = try ExtractionValidator().validate(data, sourceMap: map, people: [], threads: [], existingPeople: [])
            XCTAssertEqual(result.title, "Saturday trip")
            object["threads"] = [] as [[String: Any]]
            data = try JSONSerialization.data(withJSONObject: object)
            result = try ExtractionValidator().validate(data, sourceMap: map, people: [], threads: [], existingPeople: [])
            XCTAssertEqual(result.title, "We planned the deck")
        }
    }

    func testValidatorPrunesUnknownAndMalformedLocalIDsKeepingOrderAndValidSiblings() throws {
        let savedMap = map.merging(["c2": ExtractionSource(segmentID: 10, startTime: start, endTime: start + 1, quote: "second"),
                                    "c01": ExtractionSource(segmentID: 11, startTime: start, endTime: start + 1, quote: "malformed saved key")]) { first, _ in first }
        let result = try ExtractionValidator().validate(payload(items: [item(), item(chunks: ["c999"]),
            item(chunks: ["c1", "c999"]), item(chunks: ["c2", "c999", "c01", "bad", "c1", "c2"]),
            item(chunks: ["c2", "c1", "c2"]), item(chunks: ["c01"]), item(chunks: [])]), sourceMap: savedMap,
            people: context().people, threads: context().threads, existingPeople: context().people)
        XCTAssertEqual(result.items.count, 4)
        XCTAssertEqual(result.items.first?.sources, [map["c1"]!])
        XCTAssertEqual(result.items.dropFirst().first?.sources, [map["c1"]!])
        XCTAssertEqual(result.items.dropFirst(2).first?.sources.map(\.segmentID), [10, 9])
        XCTAssertEqual(result.items.last?.sources.map(\.segmentID), [10, 9])
        XCTAssertTrue(result.continuesPrevious)
    }

    func testValidatorClearsBadRefsAndDropsUnknownDeclarations() throws {
        let result = try ExtractionValidator().validate(payload(items: [item(person: "p999", thread: "nt99"),
            item(person: "np999", thread: "t999"), item(person: "garbage", thread: "t4")],
            people: [["ref": "p999", "name": "Imaginary"], ["ref": "np1", "name": "New Person"]],
            threads: [["ref": "t999", "title": "Imaginary"], ["ref": "nt1", "title": "New topic"]]),
            sourceMap: map, people: context().people, threads: context().threads, existingPeople: context().people)
        XCTAssertEqual(result.items.count, 3)
        XCTAssertTrue(result.items.allSatisfy { $0.personRef.isEmpty })
        XCTAssertEqual(result.items.map(\.threadRef), ["", "", "t4"])
        XCTAssertEqual(result.people.map(\.ref), ["np1"])
        XCTAssertEqual(result.threads.map(\.ref), ["nt1"])
    }

    func testNPMatchesExistingNameOrAliasCaseInsensitivelyAndRemapsItems() throws {
        let result = try ExtractionValidator().validate(payload(items: [item(person: "np1"), item(person: "np2"), item(person: "np3")],
            people: [["ref": "np1", "name": "dAn"], ["ref": "np2", "name": "DANIEL"], ["ref": "np3", "name": "Nora"]]),
            sourceMap: map, people: context().people, threads: context().threads, existingPeople: context().people)
        XCTAssertEqual(result.items.map(\.personRef), ["p2", "p2", "np3"])
        XCTAssertEqual(result.people.map(\.ref), ["p2", "np3"])
        XCTAssertEqual(result.people.first?.name, "Dan")
    }

    func testValidatorEnforcesEnumsDatesLengthsAndArrayLimitsWithoutRejectingValidSiblings() throws {
        var badKind = item(); badKind["kind"] = "task"
        var badDirection = item(); badDirection["direction"] = "outgoing"
        var badConfidence = item(); badConfidence["confidence"] = "certain"
        var longText = item(); longText["text"] = String(repeating: "x", count: 2049)
        var badDate = item(); badDate["due_date"] = "2026-02-30"
        let result = try ExtractionValidator().validate(payload(items: [badKind, badDirection, badConfidence, longText, badDate, item(sameAs: "i88")]),
            sourceMap: map, people: context().people, threads: context().threads, existingPeople: context().people)
        XCTAssertEqual(result.items.count, 2)
        XCTAssertEqual(result.items.first?.dueDate, "")
        XCTAssertEqual(result.items.last?.sameAs, "i88") // reconciliation belongs to P6, at apply time
        let capped = try ExtractionValidator().validate(payload(items: Array(repeating: item(), count: 121)), sourceMap: map,
            people: context().people, threads: context().threads, existingPeople: context().people)
        XCTAssertEqual(capped.items.count, 120)
    }

    /// FUP1: only a promise that involves the owner, and that the model is sure of, becomes a follow-up.
    func testPromiseThatIsNotTheOwnersOrIsDoubtfulBecomesAFact() throws {
        var theirs = item(); theirs["direction"] = "none"
        var doubtful = item(); doubtful["confidence"] = "low"
        var owed = item(); owed["direction"] = "owed_to_me"
        let result = try ExtractionValidator().validate(payload(items: [item(), owed, theirs, doubtful]),
            sourceMap: map, people: context().people, threads: context().threads, existingPeople: context().people)
        XCTAssertEqual(result.items.map(\.kind), ["promise", "promise", "fact", "fact"])
        XCTAssertEqual(result.items.map(\.direction), ["i_owe", "owed_to_me", "none", "none"])
        XCTAssertEqual(result.items.last?.text, "Send photos by Friday", "a demoted promise keeps its words and its citation")
        XCTAssertEqual(result.items.last?.sources, [map["c1"]!])
    }

    func testUnparseableOrIncompleteResultThrows() throws {
        for data in [Data("{".utf8), Data("{}".utf8), Data("null".utf8), Data("{\"title\":42}".utf8)] {
            XCTAssertThrowsError(try ExtractionValidator().validate(data, sourceMap: map, people: [], threads: [], existingPeople: []))
        }
    }

    func test130KTokenFixtureSplitsAtLargestGapWithDistinctStableKeysAndFullKeepLists() throws {
        // The fixture has exactly 130,000 transcript word tokens; the injected counter also counts all static/context text.
        let lines = (0..<130).map { index in
            line(1, offset: Int64(index * 3_000 + (index >= 40 ? 90_000 : 0)), text: Array(repeating: "word", count: 1000).joined(separator: " "))
        }
        let builder = ExtractionInputBuilder(estimateTokens: { $0.split(whereSeparator: { $0.isWhitespace }).count })
        let parts = try builder.build(context(lines: lines), identity: identity)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.map(\.part), [1, 2])
        XCTAssertEqual(parts.map(\.parts), [2, 2])
        XCTAssertEqual(parts.map { $0.sourceMap.count }, [40, 90])
        XCTAssertTrue(parts.allSatisfy { $0.estimatedTokens < 120_000 })
        for part in parts {
            let request = ExtractionContract.prompt + "\n" + ExtractionContract.schema + "\n" + part.input
            XCTAssertEqual(part.estimatedTokens, builder.estimateTokens(request))
        }
        XCTAssertEqual(Set(parts.map(\.key)).count, 2)
        XCTAssertEqual(Set(parts.map(\.generation)).count, 1)
        XCTAssertTrue(parts.allSatisfy { $0.input.contains("i88 promise") && $0.input.contains("i91 fact") })
        XCTAssertEqual(parts.flatMap { $0.sourceMap.values }.count, 130)
        XCTAssertEqual(parts[1].sourceMap["c1"]?.startTime, lines[40].startTime)
        XCTAssertEqual(try builder.build(context(lines: lines.reversed()), identity: identity).map(\.key), parts.map(\.key))
        XCTAssertNotEqual(parts[0].key, parts[1].key)
        var changed = identity; changed.model = "other"
        XCTAssertNotEqual(try builder.build(context(lines: lines), identity: changed).first?.generation, parts[0].generation)
    }

    func testBudgetIncludesRepeatedContextAndRefusesUnsplittableInput() throws {
        let builder = ExtractionInputBuilder(estimateTokens: { $0.utf8.count })
        XCTAssertThrowsError(try builder.build(context(lines: [line(1, offset: 0, text: String(repeating: "x", count: 120_000))]), identity: identity)) {
            guard case ExtractionInputBuilder.BuildError.unsplittableLine = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        var oversized = context()
        oversized.keep = [.init(id: 1, kind: "fact", text: String(repeating: "x", count: 120_000))]
        XCTAssertThrowsError(try builder.build(oversized, identity: identity)) {
            guard case ExtractionInputBuilder.BuildError.contextTooLarge = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        let parts = try builder.build(context(), identity: identity)
        XCTAssertGreaterThan(parts[0].estimatedTokens, parts[0].input.utf8.count)
    }

    func testSchemaUsesOnlyGuaranteedSubsetAndEvidencePrecedesLabels() throws {
        let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ExtractionContract.schema.utf8)) as? [String: Any])
        let allowed: Set<String> = ["type", "properties", "required", "additionalProperties", "items", "maxItems", "minItems", "maxLength", "enum", "pattern"]
        func inspect(_ object: [String: Any]) {
            XCTAssertTrue(Set(object.keys).isSubset(of: allowed), "\(object.keys)")
            if let properties = object["properties"] as? [String: [String: Any]] {
                XCTAssertEqual(Set(object["required"] as? [String] ?? []), Set(properties.keys))
                XCTAssertEqual(object["additionalProperties"] as? Bool, false)
                properties.values.forEach(inspect)
            }
            if let items = object["items"] as? [String: Any] { inspect(items) }
            if let max = object["maxItems"] as? Int { XCTAssertLessThanOrEqual(max, 256) }
            if let max = object["maxLength"] as? Int { XCTAssertLessThanOrEqual(max, 2048) }
        }
        inspect(schema)
        let props = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(props["items"]?["maxItems"] as? Int, 120)
        XCTAssertEqual(props["people"]?["maxItems"] as? Int, 40)
        XCTAssertEqual(props["threads"]?["maxItems"] as? Int, 8)
        XCTAssertEqual(props["title"]?["maxLength"] as? Int, 80)
        XCTAssertEqual(props["gist"]?["maxLength"] as? Int, 1000)
        let itemsStart = try XCTUnwrap(ExtractionContract.schema.range(of: "\"items\":{\"type\":\"array\",\"maxItems\":120"))
        let propertiesStart = try XCTUnwrap(ExtractionContract.schema.range(of: "\"properties\":{", range: itemsStart.upperBound..<ExtractionContract.schema.endIndex))
        let itemProperties = ExtractionContract.schema[propertiesStart.upperBound...]
        let evidence = try XCTUnwrap(itemProperties.range(of: "\"evidence\""))
        let kind = try XCTUnwrap(itemProperties.range(of: "\"kind\""))
        XCTAssertLessThan(evidence.lowerBound, kind.lowerBound)
        XCTAssertEqual(ExtractionContract.promptVersion, 48)
        XCTAssertEqual(ExtractionContract.prompt.components(separatedBy: RecapNaming.rules).count - 1, 1)
        XCTAssertTrue(ExtractionContract.prompt.contains("as many as the substance warrants"))
        XCTAssertEqual(ExtractionContract.prompt.components(separatedBy: RecapNaming.audience).count - 1, 1)
        XCTAssertEqual(TemplateResults.system.components(separatedBy: RecapNaming.audience).count - 1, 1)
        XCTAssertTrue(ExtractionContract.prompt.contains("Start with what was decided or learned"))
        XCTAssertTrue(ExtractionContract.prompt.contains("recognized by voice"))
        XCTAssertFalse(ExtractionContract.prompt.contains("Grok"))
        XCTAssertEqual(ExtractionContract.schemaVersion, 9)
        XCTAssertTrue(ExtractionContract.prompt.contains("by Friday"))
        XCTAssertTrue(ExtractionContract.prompt.contains("DROPPED"))
        XCTAssertTrue(ExtractionContract.prompt.contains("PAUSE BEFORE"))
        XCTAssertTrue(ExtractionContract.prompt.contains("mic was asleep"))
        XCTAssertEqual(props["classification"]?["enum"] as? [String], ["conversation", "background", "media", "brief", "alone"])
        // SPL1: one read names every part, each with its own recap fields; the single split line is gone.
        XCTAssertTrue(ExtractionContract.prompt.contains("parts divides this request into all of its separate parts at once"))
        XCTAssertFalse(ExtractionContract.prompt.contains("each part is checked again on its own"))
        XCTAssertFalse(ExtractionContract.prompt.contains("split_at_line"))
        XCTAssertNil(props["split_at_line"]); XCTAssertNil(props["looks_like_two"]); XCTAssertNil(props["topic_shift"])
        let part = try XCTUnwrap(props["parts"]?["items"] as? [String: Any])
        let partProps = try XCTUnwrap(part["properties"] as? [String: [String: Any]])
        XCTAssertEqual(Set(partProps.keys), ["start_line", "title", "gist", "classification", "signal", "signal_confidence"])
        XCTAssertEqual(partProps["start_line"]?["type"] as? String, "integer")
        XCTAssertEqual(partProps["classification"]?["enum"] as? [String], ["conversation", "background", "media", "brief", "alone"])
        let required = try XCTUnwrap(schema["required"] as? [String])
        XCTAssertTrue(required.contains("parts"))
    }

    func testTwoLargeGapsChooseTheLargerOffCentreGap() throws {
        let words = Array(repeating: "word", count: 1000).joined(separator: " ")
        let lines: [ProcessingStore.TranscriptLine] = (0..<130).map { index in
            let firstGap = index >= 40 ? 90_000 : 0
            let secondGap = index >= 65 ? 30_000 : 0
            let offset = Int64(index * 3_000 + firstGap + secondGap)
            return line(1, offset: offset, text: words)
        }
        let builder = ExtractionInputBuilder(estimateTokens: { $0.split(whereSeparator: { $0.isWhitespace }).count })
        let parts = try builder.build(context(lines: lines), identity: identity)
        for part in parts {
            let request = ExtractionContract.prompt + "\n" + ExtractionContract.schema + "\n" + part.input
            XCTAssertEqual(part.estimatedTokens, builder.estimateTokens(request))
        }
        XCTAssertEqual(parts.map { $0.sourceMap.count }, [40, 90])
        XCTAssertEqual(parts.last?.sourceMap["c1"]?.startTime, lines[40].startTime)
    }

    func testEqualGapsFillPartsInsteadOfPeelingOffOneLine() throws {
        let lines = (0..<420).map { line(1, offset: Int64($0 * 3_000), text: Array(repeating: "word", count: 1000).joined(separator: " ")) }
        let builder = ExtractionInputBuilder(estimateTokens: { $0.split(whereSeparator: { $0.isWhitespace }).count })
        let parts = try builder.build(context(lines: lines), identity: identity)
        let header = try XCTUnwrap(builder.build(context(lines: []), identity: identity).first)
        let total = header.estimatedTokens + lines.count * 1002
        let minimum = Int(ceil(Double(total) / Double(ExtractionInputBuilder.tokenLimit)))
        XCTAssertGreaterThanOrEqual(parts.count, minimum)
        XCTAssertLessThanOrEqual(parts.count, minimum + 1)
        XCTAssertTrue(parts.allSatisfy { $0.estimatedTokens < ExtractionInputBuilder.tokenLimit })
        for part in parts {
            let request = ExtractionContract.prompt + "\n" + ExtractionContract.schema + "\n" + part.input
            XCTAssertEqual(part.estimatedTokens, builder.estimateTokens(request))
        }
        XCTAssertEqual(parts.first?.sourceMap.count, 115) // equal gaps choose the latest fitting cut (LAY1, TPLCTX, FUP1 and FMT2 made the prompt longer)
        XCTAssertEqual(parts.reduce(0) { $0 + $1.sourceMap.count }, lines.count)
    }

    func testBudgetIncludesStaticPromptAndSchema() throws {
        let builder = ExtractionInputBuilder(estimateTokens: { $0.utf8.count })
        let lines = (0..<2).map { line(1, offset: Int64($0 * 3_000), text: String(repeating: "x", count: 59_000)) }
        let parts = try builder.build(context(lines: lines), identity: identity)
        let header = try XCTUnwrap(builder.build(context(lines: []), identity: identity).first)
        let variableBytes = parts.reduce(0) { $0 + $1.input.utf8.count } - (parts.count - 1) * header.input.utf8.count
        XCTAssertLessThan(variableBytes, 120_000)
        XCTAssertGreaterThanOrEqual(variableBytes + ExtractionContract.prompt.utf8.count + ExtractionContract.schema.utf8.count + 2, 120_000)
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts.allSatisfy { $0.estimatedTokens < 120_000 })
        for part in parts {
            let request = ExtractionContract.prompt + "\n" + ExtractionContract.schema + "\n" + part.input
            XCTAssertGreaterThanOrEqual(part.estimatedTokens, builder.estimateTokens(request))
        }
    }

    func testDefaultEstimatorKeeps200KBEnglishInOnePartAndSplits130KWords() throws {
        let builder = ExtractionInputBuilder()
        XCTAssertEqual(builder.estimateTokens("four"), 2)
        XCTAssertEqual(builder.estimateTokens("é"), 1)
        XCTAssertEqual(builder.estimateTokens("éé"), 2) // distinguishes UTF-8 bytes from Character count
        XCTAssertEqual(builder.estimateTokens(""), 0)
        let english = String(repeating: "The deck needs new boards. ", count: 8_000)
        XCTAssertGreaterThan(english.utf8.count, 200_000)
        XCTAssertEqual(try builder.build(context(lines: [line(1, offset: 0, text: english)]), identity: identity).count, 1)
        let lines = (0..<130).map { line(1, offset: Int64($0 * 3_000), text: Array(repeating: "word", count: 1000).joined(separator: " ")) }
        let parts = try builder.build(context(lines: lines), identity: identity)
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts.allSatisfy { $0.estimatedTokens < 120_000 })
        for part in parts {
            let request = ExtractionContract.prompt + "\n" + ExtractionContract.schema + "\n" + part.input
            XCTAssertGreaterThanOrEqual(part.estimatedTokens, builder.estimateTokens(request))
        }
    }

    func testSizingEstimatesEachLineOnceWithoutRenderingCandidates() throws {
        let lines = (0..<130).map { line(1, offset: Int64($0 * 3_000), text: String(repeating: "word ", count: 1000)) }
        var calls = 0
        let builder = ExtractionInputBuilder(estimateTokens: { text in
            calls += 1
            return text.split(whereSeparator: { $0.isWhitespace }).count
        })
        let parts = try builder.build(context(lines: lines), identity: identity)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(calls, lines.count + 1)
        for part in parts {
            let request = ExtractionContract.prompt + "\n" + ExtractionContract.schema + "\n" + part.input
            XCTAssertEqual(part.estimatedTokens, builder.estimateTokens(request))
        }
    }

    func testThreadsUseOneYearWindowBelowTheCap() throws {
        var value = context()
        value.threads = [.init(id: 1, title: "Recent", lastSeen: start - 364 * 86_400_000),
                         .init(id: 2, title: "Expired", lastSeen: start - 366 * 86_400_000),
                         .init(id: 3, title: "Unseen", lastSeen: nil)]
        XCTAssertEqual(try ExtractionInputBuilder().build(value, identity: identity).first?.threads.map(\.id), [1])
    }

    /// A line with no segment, or one that ends before it starts, still fails the build, in the cloud and on device.
    /// A line with no length is not invalid (EX-1, below).
    func testInvalidSourceThrowsSpecificError() throws {
        for invalid in [line(0, offset: 0, text: "bad"),
                        ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "bad", startTime: start, endTime: start - 1, text: "bad")] {
            XCTAssertThrowsError(try ExtractionInputBuilder().build(context(lines: [invalid]), identity: identity)) {
                guard case ExtractionInputBuilder.BuildError.invalidSource = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
            XCTAssertThrowsError(try LocalExtractionInput.build(startTime: start, endTime: start + 1_740_000, timeZone: utc, lines: [invalid])) {
                guard case LocalExtractionInput.BuildError.invalidSource = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
        }
    }

    /// EX-1: an imported line with no length (two cues stamped in the same second) no longer fails the whole recap. It
    /// goes out exactly as a 1 ms line would, and a citation of it keeps that span, in the cloud and on device.
    func testALineWithNoLengthIsKeptWithAOneMillisecondSpan() throws {
        let instant = ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "segment-1", startTime: start + 31_000, endTime: start + 31_000, text: "Okay.")
        let lines = [line(1, offset: 10_001, text: "Let's rebuild the deck."), instant, line(2, offset: 31_000, text: "I'll send the photos by Friday.")]
        let part = try XCTUnwrap(try ExtractionInputBuilder().build(context(lines: lines), identity: identity).first)
        let cited = try XCTUnwrap(part.sourceMap.first { $0.value.quote == "Okay." })
        XCTAssertEqual(cited.value.startTime, start + 31_000)
        XCTAssertEqual(cited.value.endTime, start + 31_001)
        var widened = lines
        widened[1] = ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "segment-1", startTime: start + 31_000, endTime: start + 31_001, text: "Okay.")
        let same = try XCTUnwrap(try ExtractionInputBuilder().build(context(lines: widened), identity: identity).first)
        XCTAssertEqual(part.input, same.input)
        XCTAssertEqual(part.sourceMap, same.sourceMap)
        let result = try ExtractionValidator().validate(payload(items: [item(chunks: [cited.key])]), sourceMap: part.sourceMap,
                                                        people: context().people, threads: context().threads, existingPeople: context().people)
        XCTAssertEqual(result.items.first?.sources, [cited.value], "the validator keeps the citation")
        let local = try LocalExtractionInput.build(startTime: start, endTime: start + 1_740_000, timeZone: utc, lines: lines)
        XCTAssertEqual(local.sourceMap, part.sourceMap, "on device, the same lines and spans")
    }

    func testEscapedContextStaysOnOneLineAndSourceQuoteIsOriginal() throws {
        let original = "hello\n\"quoted\" \\ path"
        let escaped = "hello\\n\\\"quoted\\\" \\\\ path"
        var value = context(lines: [line(1, offset: 0, text: original)])
        value.people = [.init(id: 2, name: original, aliases: [], lastSeen: start)]
        value.keep = [.init(id: 88, kind: "fact", text: original)]
        let part = try XCTUnwrap(ExtractionInputBuilder().build(value, identity: identity).first)
        let rendered = part.input.components(separatedBy: "\n")
        // ULB1: the line has no speaker label, so the header also carries the VOICES line.
        XCTAssertEqual(rendered.count, 9)
        XCTAssertEqual(rendered.filter { $0 == ExtractionInputBuilder.unlabelledLine }.count, 1)
        XCTAssertEqual(rendered.filter { $0.contains(escaped) }.count, 3)
        XCTAssertEqual(part.sourceMap["c1"]?.quote, original)
    }

    func testConversationHeaderUsesLocalDayDateAndClockNearMidnight() throws {
        var value = context()
        value.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        // 2026-11-12 04:55 UTC is still Wednesday 23:55 in New York.
        value.startTime = 1_794_459_300_000
        value.endTime = value.startTime + 10 * 60_000
        let part = try XCTUnwrap(ExtractionInputBuilder().build(value, identity: identity).first)
        XCTAssertTrue(part.input.hasPrefix("CONVERSATION Wed 2026-11-11 11:55 PM-12:05 AM at Home\n"))
    }

    func testValidatorKeepsExistingPersonAndDeclaredNewThreadAndNormalizesDates() throws {
        let entries = ["2026-11-13", "2026-1-5", "Friday"].map { date -> [String: Any] in
            var entry = item(thread: "nt1"); entry["due_date"] = date; return entry
        }
        let result = try ExtractionValidator().validate(payload(items: entries,
            threads: [["ref": "nt1", "title": "New topic"]]), sourceMap: map,
            people: context().people, threads: context().threads, existingPeople: context().people)
        XCTAssertEqual(result.items.map(\.dueDate), ["2026-11-13", "", ""])
        XCTAssertEqual(result.items.map(\.personRef), ["p2", "p2", "p2"])
        XCTAssertEqual(result.items.map(\.threadRef), ["nt1", "nt1", "nt1"])
    }

    func testNPResolvesAgainstAllExistingPeopleEvenOutsideSentList() throws {
        let result = try ExtractionValidator().validate(payload(items: [item(person: "np1"), item(person: "np2")],
            people: [["ref": "np1", "name": "dan"], ["ref": "np2", "name": "DANIEL"]]), sourceMap: map,
            people: [], threads: [], existingPeople: context().people)
        XCTAssertEqual(result.items.map(\.personRef), ["p2", "p2"])
        XCTAssertEqual(result.people.map(\.ref), ["p2"])
        let noMatch = try ExtractionValidator().validate(payload(items: [item(person: "np1")],
            people: [["ref": "np1", "name": "Dan"]]), sourceMap: map,
            people: context().people, threads: [], existingPeople: [])
        XCTAssertEqual(noMatch.items.first?.personRef, "np1")
    }

    func testValidatorScalarLimitsCapsBlankTextAndInvalidSourceEntries() throws {
        var longEvidence = item(); longEvidence["evidence"] = String(repeating: "😀", count: 2049)
        var boundary = item(sameAs: "x"); boundary["text"] = String(repeating: "😀", count: 2048)
        boundary["evidence"] = String(repeating: "😀", count: 2048)
        var blank = item(); blank["text"] = "   "
        let people = (1...41).map { ["ref": "np\($0)", "name": "Person \($0)"] }
        let threads = (1...9).map { ["ref": "nt\($0)", "title": "Topic \($0)"] }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: payload(items: [longEvidence, boundary, blank], people: people, threads: threads)) as? [String: Any])
        json["title"] = String(repeating: "😀", count: 81)
        json["gist"] = String(repeating: "😀", count: 1001)
        let result = try ExtractionValidator().validate(JSONSerialization.data(withJSONObject: json), sourceMap: map,
            people: [], threads: [], existingPeople: [])
        XCTAssertEqual(result.items.count, 1)
        XCTAssertEqual(result.items.first?.text.unicodeScalars.count, 2048)
        XCTAssertEqual(result.items.first?.evidence, String(repeating: "😀", count: 2048))
        XCTAssertEqual(result.items.first?.sameAs, "")
        XCTAssertEqual(result.title.unicodeScalars.count, 80)
        XCTAssertEqual(result.gist.unicodeScalars.count, 1000)
        XCTAssertEqual(result.people.count, 40)
        XCTAssertEqual(result.threads.count, 8)
        let invalid: [String: ExtractionSource] = ["c1": .init(segmentID: 0, startTime: start, endTime: start + 1, quote: "bad")]
        let rejected = try ExtractionValidator().validate(payload(items: [item()]), sourceMap: invalid,
            people: [], threads: [], existingPeople: [])
        XCTAssertTrue(rejected.items.isEmpty)
    }
}
