import XCTest
@testable import Recap

/// The on-device fallback fixes output in Swift without changing the prompt: a title repeating the TEMPLATE line,
/// voice labels in the recap, duplicate headings across windows and due dates nobody said. The model is a fake.
final class LocalRecapCleanupTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    /// One line every 5 s from `t0` (Wed 2026-11-11 14:02 UTC), with the built-in outline as TEMPLATE,
    /// as the runner sends it. With the fake's counts four lines fit a window.
    private func input(_ texts: [String], template: String? = RecapTemplates.conversationOutline,
                       timeZone: TimeZone? = nil) throws -> LocalExtractionInput {
        try LocalExtractionInput.build(startTime: t0, endTime: t0 + Int64(texts.count) * 5_000, timeZone: timeZone ?? utc,
                                       lines: texts.enumerated().map { index, text in
                                           ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "seg-1", startTime: t0 + Int64(index) * 5_000,
                                                                          endTime: t0 + Int64(index) * 5_000 + 4_000, text: text)
                                       }, template: template)
    }
    private func item(_ text: String, _ chunks: [String], kind: String = "promise", due: String = "") -> LocalWindowReply.Item {
        .init(evidence: "quoted", kind: kind, text: text, direction: kind == "promise" ? "owed_to_me" : "none", dueDate: due, chunks: chunks, confidence: "high")
    }

    // MARK: - Follow-ups (FUP1)

    /// Catches: a promise between other people, or one the model doubts, kept on the owner's follow-up list.
    func testAPromiseThatIsNotTheOwnersOrIsDoubtfulBecomesAFact() async throws {
        var theirs = item("Dana will email Sam", ["c1"]); theirs.direction = "none"
        var doubtful = item("Maybe call the plumber", ["c1"]); doubtful.confidence = "low"
        var mine = item("Call the plumber Friday", ["c1"]); mine.direction = "i_owe"
        let session = P7FakeSession(windowReply: { _ in LocalWindowReply(title: "Plumber", gist: "The sink leaks.", items: [mine, theirs, doubtful]) })
        let output = try await LocalWindowing().run(try input(["I'll call the plumber Friday"], template: nil), session: session)
        XCTAssertEqual(output?.items.map(\.kind), ["promise", "fact", "fact"])
        XCTAssertEqual(output?.items.map(\.direction), ["i_owe", "none", "none"])
    }

    func testNamedPendantSpeakerCannotInheritAnOwnerFollowUp() async throws {
        let speakers: [String?] = ["Nora", "Me", "Voice 3", nil]
        let lines = speakers.enumerated().map { index, speaker in
            let start = t0 + Int64(index) * 5_000
            return ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "seg-1", startTime: start,
                                                  endTime: start + 4_000, text: "I'll bring item \(index).", speaker: speaker)
        }
        let input = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 20_000, timeZone: utc, lines: lines)
        let reply = LocalWindowReply(title: "Packing", gist: "We prepared supplies.", items: lines.enumerated().map { index, line in
            .init(evidence: line.text, kind: "promise", text: "Bring item \(index).", direction: "i_owe",
                  dueDate: "", chunks: ["c\(index + 1)"], confidence: "high")
        })

        let output = LocalExtractionValidator.validate(reply, window: input.lines[...], day: nil, hasPossibleOwnerVoice: input.hasPossibleOwnerVoice)

        XCTAssertEqual(output.items.map(\.kind), ["fact", "promise", "promise", "promise"])
        XCTAssertEqual(output.items.map(\.direction), ["none", "i_owe", "i_owe", "i_owe"])
    }

    func testAColonInOtherwiseUnlabelledImportedTextIsNotASpeaker() throws {
        let texts = ["Note: I'll call the plumber.", "The sink has been leaking.", "The floor needs to dry."]
        let lines = texts.enumerated().map { index, text in
            let start = t0 + Int64(index) * 5_000
            return ProcessingStore.TranscriptLine(segmentID: 1, segmentUID: "seg-1", startTime: start, endTime: start + 4_000, text: text)
        }
        let built = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 15_000, timeZone: utc, lines: lines, isTextImport: true)
        var promise = item("Call the plumber.", ["c1"])
        promise.evidence = "I'll call the plumber."
        promise.direction = "i_owe"

        let output = LocalExtractionValidator.validate(.init(title: "A leak", gist: "The sink leaks.", items: [promise]), window: built.lines[...], day: nil, hasPossibleOwnerVoice: built.hasPossibleOwnerVoice)

        XCTAssertEqual(output.items.map(\.direction), ["i_owe"], "a note's prefix is not a known other speaker")
    }

    func testTheSpeakerOfTheEvidenceIsNotNecessarilyThePersonWhoOwesTheTask() async throws {
        let request = "Can you take the recycling out tonight?"
        let indirect = "Let me know if you can take it out tonight."
        let groupRequest = "Okay, I'll need you two to take it out tonight."
        let withLeadIn = "Okay, I'll take it out tonight."
        let mixed = "I'll get the paper sorted, and can you take the recycling out tonight?"
        let cases: [(nora: String, owner: String, evidence: (String, [String]), direction: String)] = [
            (request, "Sure.", (request, ["c1", "c2"]), "i_owe"),
            (request, "Sure.", ("Sure.", ["c1", "c2"]), "i_owe"),
            (request, "The bins are empty.", (request, ["c1"]), "i_owe"),
            (indirect, "Sure.", (indirect, ["c1"]), "i_owe"),
            (groupRequest, "Sure.", (groupRequest, ["c1"]), "i_owe"),
            (mixed, "Sure.", (mixed, ["c1"]), "i_owe"),
            (withLeadIn, "Thanks.", (withLeadIn, ["c1"]), "none"),
            ("I’ll take it out tonight.", "Thanks.", ("I'll take it out tonight.", ["c1", "c2"]), "none"),
            ("I will take it out tonight.", "Thanks.", ("I will take it out tonight.", ["c1"]), "none"),
            ("Let me take it out tonight.", "Thanks.", ("Let me take it out tonight.", ["c1"]), "none"),
        ]
        for (first, second, (evidence, chunks), direction) in cases {
            let built = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 10_000, timeZone: utc, lines: [
                .init(segmentID: 1, segmentUID: "seg-1", startTime: t0, endTime: t0 + 4_000, text: first, speaker: "Nora"),
                .init(segmentID: 1, segmentUID: "seg-1", startTime: t0 + 5_000, endTime: t0 + 9_000, text: second, speaker: "Me"),
            ])
            var promise = item("Take the recycling out tonight.", chunks)
            promise.evidence = evidence
            promise.direction = "i_owe"
            let session = P7FakeSession(windowReply: { _ in LocalWindowReply(title: "Recycling", gist: "Take the bins out.", items: [promise]) })
            let output = try await LocalWindowing().run(built, session: session)

            XCTAssertEqual(output?.items.map(\.direction), [direction], evidence)
            XCTAssertEqual(output?.items.map(\.kind), [direction == "i_owe" ? "promise" : "fact"], evidence)
        }
    }

    func testRequestKeepsOwnerAttributionWhenOwnerSpeaksInAnotherWindow() async throws {
        let request = "Can you take the recycling out tonight?"
        let lines: [ProcessingStore.TranscriptLine] = [
            .init(segmentID: 1, segmentUID: "seg-1", startTime: t0, endTime: t0 + 4_000, text: request, speaker: "Nora"),
            .init(segmentID: 1, segmentUID: "seg-1", startTime: t0 + 5_000, endTime: t0 + 9_000, text: "Sure.", speaker: "Me"),
        ]
        let built = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 10_000, timeZone: utc, lines: lines)
        var promise = item("Take the recycling out tonight.", ["c1"])
        promise.evidence = request
        promise.direction = "i_owe"
        let session = P7FakeSession(contextSize: 25, windowReply: { prompt in
            .init(title: "Recycling", gist: "Take the bins out.", items: prompt.contains("[c1 ") ? [promise] : [])
        })

        let output = try await LocalWindowing().run(built, session: session)

        XCTAssertEqual(session.windowPrompts.count, 2)
        XCTAssertEqual(output?.items.map(\.direction), ["i_owe"])
    }

    func testTwoNamedOtherSpeakersDoNotProduceOwnerPromises() throws {
        let lines: [ProcessingStore.TranscriptLine] = [
            .init(segmentID: 1, segmentUID: "seg-1", startTime: t0, endTime: t0 + 4_000, text: "I'll find a spot.", speaker: "Nora"),
            .init(segmentID: 1, segmentUID: "seg-1", startTime: t0 + 5_000, endTime: t0 + 9_000, text: "I'll bring the blanket.", speaker: "Kai"),
        ]
        let built = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 10_000, timeZone: utc, lines: lines)
        var promises = lines.enumerated().map { index, line in
            var promise = item(line.text, ["c\(index + 1)"])
            promise.evidence = line.text
            promise.direction = "i_owe"
            return promise
        }
        var offer = item("Kai will bring the blanket for Nora.", ["c2"])
        offer.evidence = lines[1].text
        offer.direction = "owed_to_me"
        promises.append(offer)

        let output = LocalExtractionValidator.validate(.init(title: "Picnic", gist: "Nora and Kai are planning a picnic.", items: promises),
                                                       window: built.lines[...], day: nil, hasPossibleOwnerVoice: built.hasPossibleOwnerVoice)

        XCTAssertEqual(output.items.map(\.direction), ["none", "none", "none"])
    }

    // MARK: - TEMPLATE titles

    /// Catches: a title that is only the TEMPLATE headings, however they are joined, kept as the
    /// recap's name instead of falling back as a placeholder title does; or a real title that
    /// starts with a heading word rejected with it.
    func testATitleThatOnlyRepeatsTheTemplateFallsBackLikeAPlaceholder() async throws {
        let cases: [(template: String, title: String)] = [
            (RecapTemplates.conversationOutline, RecapTemplates.conversationOutline),
            (RecapTemplates.conversationOutline, "Decisions, key points and follow ups"),
            (RecapTemplates.conversationOutline, "Key Points"),
            (RecapTemplates.conversationOutline, "TEMPLATE: Decisions / Follow-ups"),
            ("Wins: what went well\nRisks", "Wins: what went well · Risks"),
            ("Wins: what went well\nRisks", "Wins or risks"),
        ]
        for (template, echoed) in cases {
            let session = P7FakeSession(windowReply: { _ in LocalWindowReply(title: echoed, gist: "We chose oak for the floor. Dana orders it.", items: []) })
            let output = try await LocalWindowing().run(try input(["we chose oak"], template: template), session: session)
            XCTAssertEqual(output?.title, "We chose oak for the floor", echoed)
        }
        for real in ["Decisions on the kitchen floor", "Follow-ups for Dana's move"] {
            let session = P7FakeSession(windowReply: { _ in LocalWindowReply(title: real, gist: "We chose oak.", items: []) })
            let output = try await LocalWindowing().run(try input(["we chose oak"]), session: session)
            XCTAssertEqual(output?.title, real)
        }
    }

    /// Catches: a whole-conversation title that repeats the TEMPLATE replacing a window's real
    /// title, or an echo with no gist kept instead of the transcript's first line.
    func testATemplateSummaryTitleKeepsTheWindowTitleAndAnEchoWithNoGistUsesTheLines() async throws {
        let long = P7FakeSession(windowReply: { _ in LocalWindowReply(title: "Moving day plans", gist: "The van comes at nine.", items: []) })
        long.summaryReply = { _ in LocalSummaryReply(title: "Decisions · Follow-ups", gist: "The van comes at nine.") }
        let joined = try await LocalWindowing().run(try input((1...8).map { "line \($0)" }), session: long)
        XCTAssertEqual(long.summaryPrompts.count, 1)
        XCTAssertEqual(joined?.title, "Moving day plans")

        let blank = P7FakeSession(windowReply: { _ in LocalWindowReply(title: "Key points", gist: "", items: [self.item("Order the oak", ["c1"])]) })
        let output = try await LocalWindowing().run(try input(["we will order the oak tomorrow"]), session: blank)
        XCTAssertEqual(output?.title, "we will order the oak tomorrow")
    }

    // MARK: - Voice labels

    /// Catches: an unnamed speaker's label ("Voice 3", "Speaker 2") shown in the title, gist or an
    /// item as if it were a name, from a window or from the whole-conversation call, or passed on
    /// to the whole-conversation call in a window gist; or ordinary words ("voice", "speaker") changed.
    func testVoiceLabelsBecomeSomeoneInTitleGistAndItems() async throws {
        let session = P7FakeSession(windowReply: { prompt in
            let chunk = prompt.contains("[c5 ") ? "c5" : "c1"
            return LocalWindowReply(title: "Plans with Voice 2", gist: "Voice 2 will call speaker 3. They agreed. Keep your voice down.",
                                    items: [self.item("Voice 2's sister sends the deck to Speaker #3", [chunk]),
                                            self.item("Turn the speaker volume up", [chunk], kind: "fact")])
        })
        session.summaryReply = { _ in LocalSummaryReply(title: "Voice 1 and the move", gist: "Speaker 4 drives. Voice 1 packs.") }
        let single = try await LocalWindowing().run(try input(["one line"]), session: session)
        XCTAssertEqual(single?.title, "Plans with someone")
        XCTAssertEqual(single?.gist, "Someone will call someone. They agreed. Keep your voice down.")
        XCTAssertEqual(single?.items.map(\.text), ["Someone's sister sends the deck to someone", "Turn the speaker volume up"])
        XCTAssertEqual(single?.items.first?.evidence, "quoted", "evidence stays the quoted words")

        let joined = try await LocalWindowing().run(try input((1...8).map { "line \($0)" }), session: session)
        XCTAssertEqual(session.summaryPrompts.count, 1)
        XCTAssertFalse(session.summaryPrompts[0].contains("Voice 2"), "window gists reach the whole-conversation call without labels")
        XCTAssertEqual(joined?.title, "Someone and the move")
        XCTAssertEqual(joined?.gist, "Someone drives. Someone packs.")
        XCTAssertEqual(joined?.items.map(\.text), ["Someone's sister sends the deck to someone", "Turn the speaker volume up"],
                       "the same item from two windows is kept once")
    }

    /// Catches: cleaning labels before forming the cross-window de-duplication key merges two
    /// different unnamed speakers' otherwise identical facts and loses the second source.
    func testDifferentSpeakerLabelsRemainDistinctItemsAfterCleaning() async throws {
        let session = P7FakeSession(windowReply: { prompt in
            let second = prompt.contains("[c5 ")
            return LocalWindowReply(title: "T", gist: "G", items: [
                self.item(second ? "Voice 2 paid the deposit" : "Voice 1 paid the deposit", [second ? "c5" : "c1"], kind: "fact"),
            ])
        })

        let output = try await LocalWindowing().run(try input((1...8).map { "line \($0)" }), session: session)

        XCTAssertEqual(output?.items.map(\.text), ["Someone paid the deposit", "Someone paid the deposit"])
        XCTAssertEqual(output?.items.map { $0.sources.first?.startTime }, [t0, t0 + 20_000])
    }

    // MARK: - Sections

    /// Catches: each window's sections appended, so a long recording repeats every TEMPLATE heading
    /// once per window; headings that differ only in case or punctuation kept apart; an item listed
    /// twice under one heading; or the first-seen heading order and spelling lost.
    func testSectionsWithOneHeadingAcrossWindowsBecomeOneSection() async throws {
        let session = P7FakeSession(windowReply: { prompt in
            let chunk = ["c9", "c5", "c1"].first { prompt.contains("[\($0) ") } ?? "c1"
            let items = [self.item("Call Dana", [chunk]), self.item("Oak floor " + chunk, [chunk], kind: "decision")]
            let sections: [LocalWindowReply.Section] = chunk == "c9"
                ? [.init(heading: "KEY POINTS", items: [1, 2, 2]), .init(heading: "follow ups", items: [1]), .init(heading: "Decisions", items: [2])]
                : [.init(heading: "Decisions", items: [2]), .init(heading: "Key points", items: [1, 2]), .init(heading: "Follow-ups", items: [1])]
            return LocalWindowReply(title: "T", gist: "G", items: items, sections: sections)
        })
        let output = try await LocalWindowing().run(try input((1...12).map { "line \($0)" }), session: session)
        XCTAssertEqual(session.windowPrompts.count, 3)
        XCTAssertEqual(output?.items.map(\.text), ["Call Dana", "Oak floor c1", "Oak floor c5", "Oak floor c9"])
        XCTAssertEqual(output?.sections, [.init(heading: "Decisions", items: [1, 2, 3]),
                                          .init(heading: "Key points", items: [0, 1, 2, 3]),
                                          .init(heading: "Follow-ups", items: [0])])
    }

    // MARK: - Due dates

    /// Catches: a due date kept when no line the item cites says a date (the model's own
    /// "Friday", or the conversation date), a date the said words cannot mean, or one before the
    /// conversation; or a date that was said (relative or absolute, in any cited line) dropped.
    func testADueDateIsKeptOnlyWhenTheCitedLinesSayIt() async throws {
        let lines = ["I'll send the deck tomorrow", "we talked about the house", "pay the deposit by December 5th", "I'll call you next Friday"]
        let session = P7FakeSession(windowReply: { _ in
            LocalWindowReply(title: "T", gist: "G", items: [
                self.item("Send the deck", ["c1"], due: "2026-11-12"),
                self.item("Look at the house", ["c2"], due: "2026-11-13"),
                self.item("Pay the deposit", ["c3"], due: "2026-12-05"),
                self.item("Call back", ["c4"], due: "2026-11-11"),
                self.item("Send the photos", ["c1"], due: "2026-11-10"),
                self.item("Call about the house", ["c2", "c4"], due: "2026-11-20"),
            ])
        })
        let output = try await LocalWindowing().run(try input(lines), session: session)
        XCTAssertEqual(session.windowPrompts.count, 1)
        XCTAssertEqual(output?.items.map(\.dueDate), ["2026-11-12", "", "2026-12-05", "", "", "2026-11-20"])
    }

    /// Catches: relative words resolved against UTC or the phone's clock instead of the
    /// CONVERSATION date the model was given (here 02:02 on Thursday 12 November, local).
    func testRelativeWordsResolveAgainstTheConversationDate() async throws {
        let ahead = TimeZone(secondsFromGMT: 12 * 3_600)!
        let built = try input(["I'll send it tomorrow"], timeZone: ahead)
        XCTAssertTrue(built.header.hasPrefix("CONVERSATION Thu 2026-11-12 "))
        let session = P7FakeSession(windowReply: { _ in
            LocalWindowReply(title: "T", gist: "G", items: [self.item("Send it", ["c1"], due: "2026-11-12"), self.item("Send it again", ["c1"], due: "2026-11-13")])
        })
        let output = try await LocalWindowing().run(built, session: session)
        XCTAssertEqual(output?.items.map(\.dueDate), ["", "2026-11-13"])
    }

    /// Catches: common ways of saying a date not read, or words that say no date (or a past one)
    /// read as one. Said on Wednesday 2026-11-11.
    func testSaidDateWords() throws {
        let day = try XCTUnwrap(LocalSaidDates.conversationDay("CONVERSATION Wed 2026-11-11 2:02 PM-2:30 PM"))
        let kept: [(String, String)] = [
            ("today please", "2026-11-11"), ("by 5pm", "2026-11-11"), ("at 5 p.m.", "2026-11-11"),
            ("at 17:00", "2026-11-11"), ("at five o'clock", "2026-11-11"), ("tonight", "2026-11-11"),
            ("in an hour", "2026-11-11"), ("in thirty minutes", "2026-11-11"),
            ("tomorrow", "2026-11-12"), ("the day after tomorrow", "2026-11-13"),
            ("Friday", "2026-11-13"), ("next Friday", "2026-11-20"), ("this weekend", "2026-11-14"),
            ("next week", "2026-11-18"), ("in three days", "2026-11-14"), ("in 2 weeks", "2026-11-25"),
            ("in six months", "2027-05-11"), ("in twelve months", "2027-11-11"),
            ("in a couple of days", "2026-11-13"), ("by the end of the month", "2026-11-30"), ("next month", "2026-12-10"),
            ("on December 5th", "2026-12-05"), ("the 5th of Dec", "2026-12-05"), ("5 December 2026", "2026-12-05"),
            ("January 3", "2027-01-03"), ("in March", "2027-03-15"), ("by the 20th", "2026-11-20"), ("by the 2nd", "2026-12-02"),
            ("on 12/5", "2026-12-05"), ("2026-12-05", "2026-12-05"),
        ]
        for (words, due) in kept {
            XCTAssertEqual(LocalSaidDates.kept(due, cited: ["we said " + words], on: day), due, words)
        }
        let dropped: [(String, String)] = [
            ("we talked about the house", "2026-11-13"), ("send it Friday", "2026-11-12"), ("yesterday", "2026-11-10"),
            ("last Friday", "2026-11-13"), ("two days ago", "2026-11-13"), ("it may rain", "2026-11-11"),
            ("tomorrow", "2026-11-11"), ("December 5th", "2025-12-05"),
        ]
        for (words, due) in dropped {
            XCTAssertEqual(LocalSaidDates.kept(due, cited: [words], on: day), "", words)
        }
        XCTAssertEqual(LocalSaidDates.kept("2026-11-12", cited: ["tomorrow"], on: nil), "", "no conversation date, nothing to check against")
        XCTAssertNil(LocalSaidDates.conversationDay("PART 1: tomorrow 2026-11-12"))
    }

    /// Catches: treating months as fixed 30-day spans instead of calendar offsets, including when
    /// the same day does not exist in the target month.
    func testMonthAmountsUseCalendarArithmeticAndClampAtMonthEnd() throws {
        let day = try XCTUnwrap(LocalSaidDates.conversationDay("CONVERSATION Sat 2026-01-31 14:02-14:30"))
        XCTAssertEqual(LocalSaidDates.kept("2026-02-28", cited: ["in one month"], on: day), "2026-02-28")
        XCTAssertEqual(LocalSaidDates.kept("2026-03-02", cited: ["in one month"], on: day), "")
        XCTAssertEqual(LocalSaidDates.kept("2026-07-31", cited: ["in six months"], on: day), "2026-07-31")
        XCTAssertEqual(LocalSaidDates.kept("2027-01-31", cited: ["in twelve months"], on: day), "2027-01-31")
    }
}
