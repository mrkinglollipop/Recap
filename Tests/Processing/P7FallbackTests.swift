import XCTest
import GRDB
@testable import Recap

/// Slice P7: the on-device fallback (flow 7). Every test names the failure it catches. The
/// language model is always a fake: Foundation Models is unavailable in the test host, and the
/// lease tests use a fake heavy engine because the Qwen engine is not built in this slice.
final class P7FallbackTests: XCTestCase {
    private func line(_ id: Int, _ text: String, at start: Int64, segment: Int64 = 1) -> ProcessingStore.TranscriptLine {
        .init(segmentID: segment, segmentUID: "seg-\(segment)", startTime: start, endTime: start + 4_000, text: text)
    }
    private func input(_ count: Int) throws -> LocalExtractionInput {
        try LocalExtractionInput.build(startTime: t0, endTime: t0 + Int64(count) * 5_000, timeZone: TimeZone(secondsFromGMT: 0)!,
                                       lines: (1...count).map { line($0, "line \($0)", at: t0 + Int64($0 - 1) * 5_000) })
    }
    private func item(_ text: String, _ chunks: [String], kind: String = "fact") -> LocalWindowReply.Item {
        .init(evidence: "quoted", kind: kind, text: text, direction: kind == "promise" ? "owed_to_me" : "none", dueDate: "", chunks: chunks, confidence: "high")
    }

    // MARK: - Device input (decision 1)

    /// Catches: device input carrying anything but the conversation's own header and lines
    /// (PREVIOUS, PEOPLE, THREADS, KEEP, DROPPED, a place label), or a source map not in
    /// milliseconds with its quotes. Golden.
    func testGoldenDeviceInputIsTheHeaderAndOwnLinesOnly() throws {
        let built = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 75_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: [
            .init(segmentID: 2, segmentUID: "b", startTime: t0 + 70_000, endTime: t0 + 75_000, text: "Second \"quoted\"\nline"),
            .init(segmentID: 1, segmentUID: "a", startTime: t0, endTime: t0 + 4_500, text: "We said Friday")])
        XCTAssertEqual(built.text, """
            CONVERSATION Wed 2026-11-11 2:02 PM-2:03 PM
            [c1 2:02:00 PM] We said Friday
            [c2 2:03:10 PM] Second \\"quoted\\"\\nline
            """)
        for word in ["PREVIOUS", "PEOPLE", "THREADS", "KEEP", "DROPPED", " at ", "TRANSCRIPT"] { XCTAssertFalse(built.text.contains(word), word) }
        XCTAssertEqual(built.sourceMap, [
            "c1": ExtractionSource(segmentID: 1, startTime: t0, endTime: t0 + 4_500, quote: "We said Friday"),
            "c2": ExtractionSource(segmentID: 2, startTime: t0 + 70_000, endTime: t0 + 75_000, quote: "Second \"quoted\"\nline")])
    }

    /// TIM1 (prompt 7). Catches: device lines whose speaker labels the prompt does not explain, so the
    /// model cannot tell that "Me" is the owner; a blank label sent as ": words" instead of a bare line;
    /// a device copy of the label sentence drifting from the cloud's; and an evening time in 24-hour form.
    func testDeviceLinesCarryLabelsThePromptDefines() throws {
        let built = try LocalExtractionInput.build(startTime: t0 + 25_200_000, endTime: t0 + 25_210_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: [
            .init(segmentID: 1, segmentUID: "a", startTime: t0 + 25_200_000, endTime: t0 + 25_202_000, text: "I'll call the vet.", speaker: "Me"),
            .init(segmentID: 1, segmentUID: "a", startTime: t0 + 25_203_000, endTime: t0 + 25_205_000, text: "Thanks.", speaker: " ")])
        XCTAssertEqual(built.text, """
            CONVERSATION Wed 2026-11-11 9:02 PM-9:02 PM
            [c1 9:02:00 PM] Me: I'll call the vet.
            [c2 9:02:03 PM] Thanks.
            """)
        XCTAssertTrue(LocalExtractionContract.windowInstructions.contains(RecapNaming.speakers + " " + RecapNaming.unlabelled))
        XCTAssertTrue(RecapNaming.rules.contains(RecapNaming.speakers + " " + RecapNaming.unlabelled), "the cloud reads the same sentences")
    }

    // MARK: - Windowing (flow 7, decisions 10 and 11)

    /// Catches: an extra title-and-gist call for a single window, or a budget that ignores the
    /// reply reserve (90 context: 30 reserve, 60 left, header 5 + five lines of 10). Six lines
    /// (65 tokens) fit one window only if the reserve is ignored (budget 90), so they must split.
    func testOneWindowMakesNoExtraCall() async throws {
        let session = P7FakeSession(windowReply: { _ in LocalWindowReply(title: "Only", gist: "One gist", items: [self.item("A fact", ["c1"])]) })
        let output = try await LocalWindowing().run(try input(5), session: session)
        XCTAssertEqual(session.windowPrompts.count, 1)
        XCTAssertEqual(session.summaryPrompts.count, 0)
        XCTAssertEqual(output?.title, "Only"); XCTAssertEqual(output?.gist, "One gist")
        let six = P7FakeSession()
        _ = try await LocalWindowing().run(try input(6), session: six)
        XCTAssertEqual(six.windowPrompts.map { $0.split(separator: "\n").count }, [6, 2], "the reserve is kept out of the window budget")
    }

    func testWholeConversationPlaceholderCannotEraseTheWindowTitle() async throws {
        for placeholder in ["Conversation", "  \n "] {
            let session = P7FakeSession(windowReply: { _ in
                LocalWindowReply(title: "Weekend plans with Dana", gist: "You planned Saturday's trip.", items: [])
            })
            session.summaryReply = { _ in LocalSummaryReply(title: placeholder, gist: "You planned Saturday's trip together.") }
            let output = try await LocalWindowing().run(try input(10), session: session)
            XCTAssertEqual(session.summaryPrompts.count, 1, "Exercise the long/combined conversation title step")
            XCTAssertEqual(output?.title, "Weekend plans with Dana")
            XCTAssertEqual(output?.gist, "You planned Saturday's trip together.")
        }
    }

    func testSingleWindowPlaceholderUsesItsGistWithoutAnotherModelCall() async throws {
        let session = P7FakeSession(windowReply: { _ in
            LocalWindowReply(title: "Conversation", gist: "Saturday trip with Dana. Pack lunch.", items: [])
        })
        let output = try await LocalWindowing().run(try input(3), session: session)
        XCTAssertEqual(output?.title, "Saturday trip with Dana")
        XCTAssertTrue(session.summaryPrompts.isEmpty)
    }

    /// Catches: windows out of order, a missing title-and-gist call, or one made from anything
    /// but the window gists.
    func testThreeWindowsMakeOneTitleCallFromThreeGists() async throws {
        let session = P7FakeSession(windowReply: { prompt in
            let first = prompt.split(separator: "\n")[1].prefix(4)  // "[c1 ", "[c6 ", "[c11"
            return LocalWindowReply(title: "W", gist: "gist of \(first)", items: [])
        })
        let output = try await LocalWindowing().run(try input(15), session: session)
        XCTAssertEqual(session.windowPrompts.map { $0.split(separator: "\n").count }, [6, 6, 6], "header plus five lines each")
        XCTAssertTrue(session.windowPrompts[1].contains("[c6 ")); XCTAssertTrue(session.windowPrompts[2].contains("[c15 "))
        XCTAssertEqual(session.summaryPrompts.count, 1)
        XCTAssertEqual(session.summaryPrompts[0], "CONVERSATION Wed 2026-11-11 2:02 PM-2:03 PM\nPART 1: gist of [c1 \nPART 2: gist of [c6 \nPART 3: gist of [c11")
        XCTAssertEqual(output?.title, "Whole title"); XCTAssertEqual(output?.gist, "Whole gist")
    }

    /// Catches: exact duplicates across windows kept twice, or a near duplicate (other kind,
    /// other words) wrongly removed. The first copy is kept.
    func testExactDuplicatesAcrossWindowsAreRemoved() async throws {
        let session = P7FakeSession(windowReply: { prompt in
            let second = prompt.contains("[c6 ")
            return LocalWindowReply(title: "W", gist: "G", items: [
                self.item(second ? "  Paint the shed " : "Paint the shed", [second ? "c6" : "c1"]),
                self.item("Paint the shed", [second ? "c7" : "c2"], kind: "decision"),
                self.item(second ? "paint the shed" : "Other", [second ? "c8" : "c3"])])
        })
        let output = try await LocalWindowing().run(try input(10), session: session)
        XCTAssertEqual(output?.items.map { "\($0.kind):\($0.text)" }, ["fact:Paint the shed", "decision:Paint the shed", "fact:Other", "fact:paint the shed"])
        XCTAssertEqual(output?.items.first?.sources.map(\.startTime), [t0], "the first copy is kept")
    }

    /// Catches: a refused window failing the pass, or its neighbours' output lost.
    func testARefusedWindowYieldsNothingWhileTheOthersApply() async throws {
        let session = P7FakeSession(windowReply: { prompt in
            if prompt.contains("[c6 ") { throw LocalModelError.refused }
            return LocalWindowReply(title: "W", gist: prompt.contains("[c1 ") ? "first" : "third", items: [self.item(prompt.contains("[c1 ") ? "One" : "Three", [prompt.contains("[c1 ") ? "c1" : "c11"])])
        })
        let output = try await LocalWindowing().run(try input(15), session: session)
        XCTAssertEqual(output?.items.map(\.text), ["One", "Three"])
        XCTAssertEqual(output?.readAllWindows, false)
        XCTAssertEqual(session.summaryPrompts.first?.components(separatedBy: "PART").count, 3, "two gists: the refused window gave none")
    }

    /// Catches (decision 7): a pass whose every window was refused producing output.
    func testAllWindowsRefusedProducesNothing() async throws {
        let session = P7FakeSession(windowReply: { _ in throw LocalModelError.refused })
        let output = try await LocalWindowing().run(try input(15), session: session)
        XCTAssertNil(output)
        XCTAssertEqual(session.summaryPrompts.count, 0)
    }

    /// Catches (decision 11): a context overflow failing the pass, a window not split in two,
    /// or a half retried more than once.
    func testContextOverflowSplitsInTwoAndEachHalfIsTriedOnce() async throws {
        let split = P7FakeSession(windowReply: { prompt in
            if prompt.split(separator: "\n").count > 3 { throw LocalModelError.contextExceeded }
            return LocalWindowReply(title: "W", gist: "G", items: [self.item(prompt.contains("[c1 ") ? "Left" : "Right", [prompt.contains("[c1 ") ? "c1" : "c3"])])
        })
        let output = try await LocalWindowing().run(try input(4), session: split)
        XCTAssertEqual(split.windowPrompts.map { $0.split(separator: "\n").count }, [5, 3, 3])
        XCTAssertEqual(output?.items.map(\.text), ["Left", "Right"])

        let always = P7FakeSession(windowReply: { _ in throw LocalModelError.contextExceeded })
        let none = try await LocalWindowing().run(try input(4), session: always)
        XCTAssertNil(none)
        XCTAssertEqual(always.windowPrompts.count, 3, "one try, then each half once; no further split")
    }

    /// Catches: a failed title-and-gist call losing the title, or any other model error not
    /// ending the pass.
    func testFallbackTitleWhenTheTitleCallFailsAndOtherErrorsThrow() async throws {
        let session = P7FakeSession(windowReply: { prompt in
            LocalWindowReply(title: prompt.contains("[c1 ") ? "First window" : "Later", gist: prompt.contains("[c1 ") ? "First gist" : "Later gist", items: [])
        })
        session.summaryReply = { _ in throw LocalModelError.refused }
        var output = try await LocalWindowing().run(try input(10), session: session)
        XCTAssertEqual(output?.title, "First window"); XCTAssertEqual(output?.gist, "First gist")
        session.summaryReply = { _ in throw LocalModelError.failed("timeout") }
        output = try await LocalWindowing().run(try input(10), session: session)
        XCTAssertEqual(output?.title, "First window")

        for code in ["rate_limited", "timeout"] {
            let failing = P7FakeSession(windowReply: { _ in throw LocalModelError.failed(code) })
            do { _ = try await LocalWindowing().run(try input(3), session: failing); XCTFail(code) }
            catch let error as LocalModelError { XCTAssertEqual(error, .failed(code)) }
        }
    }

    /// Catches (R110): a chunk id from another window kept as a citation (it was not in the
    /// request that was sent), an item with no source left kept, or the validator's enums, text
    /// limits and strict said date skipped. Line 7 says the day, so its item keeps the date
    /// (`LocalSaidDates`; 2026-11-14 is the Saturday after the conversation).
    func testValidationPrunesChunkIdsFromOtherWindowsAndAppliesTheCloudRules() async throws {
        let lines = (1...10).map { line($0, $0 == 7 ? "see you Saturday" : "line \($0)", at: t0 + Int64($0 - 1) * 5_000) }
        let saying = try LocalExtractionInput.build(startTime: t0, endTime: t0 + 50_000, timeZone: TimeZone(secondsFromGMT: 0)!, lines: lines)
        let session = P7FakeSession(windowReply: { prompt in
            guard prompt.contains("[c6 ") else { return LocalWindowReply(title: String(repeating: "t", count: 90), gist: "G", items: []) }
            var dated = self.item("Dated", ["c6"]); dated.dueDate = "2026-02-30"
            var good = self.item("Good", ["c7"]); good.dueDate = "2026-11-14"
            var badKind = self.item("Bad kind", ["c6"]); badKind.kind = "task"
            return LocalWindowReply(title: "W", gist: "G", items: [
                self.item("Mixed", ["c1", "c7", "c7", "x9", "c99"]), self.item("Elsewhere", ["c2"]), dated, good, badKind,
                self.item(String(repeating: "x", count: 2049), ["c6"]), self.item("   ", ["c6"])])
        })
        session.summaryReply = { _ in throw LocalModelError.refused }
        let ran = try await LocalWindowing().run(saying, session: session)
        let output = try XCTUnwrap(ran)
        XCTAssertEqual(output.items.map(\.text), ["Mixed", "Dated", "Good"])
        XCTAssertEqual(output.items[0].sources.map(\.startTime), [t0 + 30_000], "c1 belongs to the first window; c7 once; malformed and unknown ids pruned")
        XCTAssertEqual(output.items[1].dueDate, ""); XCTAssertEqual(output.items[2].dueDate, "2026-11-14")
        XCTAssertEqual(output.title.count, 80, "the first window's title, cut to 80")
    }

    /// Catches: the item and chunk caps not enforced on what the model returned.
    func testItemAndChunkCapsAreEnforced() async throws {
        let session = P7FakeSession(contextSize: 900, windowReply: { _ in
            LocalWindowReply(title: "W", gist: "G", items: (1...14).map { self.item("Fact \($0)", (1...10).map { "c\($0)" }) })
        })
        let ran = try await LocalWindowing().run(try input(10), session: session)
        let output = try XCTUnwrap(ran)
        XCTAssertEqual(output.items.count, LocalExtractionContract.maxItemsPerWindow)
        XCTAssertEqual(output.items[0].sources.count, LocalExtractionContract.maxChunksPerItem)
    }

    /// Catches: the window budget failing when the SDK cannot count tokens, instead of falling
    /// back to R109's estimate.
    /// Fix 1: the overhead's estimate is told apart from zero (an estimate of 15 gives six lines
    /// a window; a zero would give seven), and once one count fails the pass stays on the
    /// estimate even when the session could count again (here: one token a line, one window).
    func testTokenCountFailureFallsBackToTheEstimate() async throws {
        var windowing = LocalWindowing()
        windowing.estimate = { $0.hasPrefix("\n") ? 10 : ($0.hasPrefix("CONVERSATION") ? 5 : 15) }
        let session = P7FakeSession(contextSize: 120, tokens: { _ in throw LocalModelError.failed("count") })
        session.overhead = { _ in throw LocalModelError.failed("count") }
        _ = try await windowing.run(try input(15), session: session)
        // 120 context: 40 reserve; overhead estimated at 15; 65 left: header 5 + six lines of 10.
        XCTAssertEqual(session.windowPrompts.map { $0.split(separator: "\n").count }, [7, 7, 4], "overhead from the estimate")

        let counts = Box(0)
        let recovering = P7FakeSession(contextSize: 120, tokens: { _ in
            counts.value += 1
            if counts.value == 1 { throw LocalModelError.failed("count") }
            return 1
        })
        recovering.overhead = { _ in 15 }
        _ = try await windowing.run(try input(15), session: recovering)
        XCTAssertEqual(recovering.windowPrompts.map { $0.split(separator: "\n").count }, [7, 7, 4], "the estimate for the rest of the pass")
        XCTAssertEqual(counts.value, 1, "the session is not asked again after the first failure")
    }

    /// Catches (fix 1): a context too small for the overhead and the reply reserve not failing
    /// the pass, or the runner writing anything for it or running it again at the same revision.
    func testContextTooSmallFailsAndTheRunnerSkipsItWritingNothing() async throws {
        let tiny = P7FakeSession(contextSize: 30)
        tiny.overhead = { _ in 20 }  // 30 - 20 - reserve 10 = 0
        do {
            _ = try await LocalWindowing().run(try input(3), session: tiny)
            XCTFail("expected context_too_small")
        } catch LocalModelError.failed(let code) { XCTAssertEqual(code, "context_too_small") }
        XCTAssertTrue(tiny.windowPrompts.isEmpty)

        let fixture = try QueueFixture()
        let conversation = try fixture.p7Conversation([("hello there", t0, t0 + 5_000)])
        let engine = P7HeavyEngine(heavy: false, session: tiny)
        let onDevice = Flag(); onDevice.value = true
        let runner = fixture.p7Runner([LocalModelExtractor(model: engine)], onDevice: onDevice, clock: Box(fixture.now))
        var applied = await runner.pass()
        XCTAssertEqual(applied, 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 0)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM item"), 0)
        XCTAssertNil(try fixture.store.summary(scope: "conversation", key: String(conversation)))
        applied = await runner.pass()
        XCTAssertEqual(applied, 0)
        XCTAssertEqual(engine.loads.value, 1, "skipped in memory at this revision (decision 6)")
    }

    /// Catches (fix 1): the title-and-gist prompt sending gists past its own budget. Its overhead
    /// is 30 here (the window's is 0): 90 - 30 - reserve 30 leaves 30, so the header (5) and
    /// two parts (10 each) fit and the third is left off.
    func testSummaryPromptLeavesOffGistsPastItsBudget() async throws {
        let session = P7FakeSession(windowReply: { prompt in
            LocalWindowReply(title: "W", gist: "gist of \(prompt.split(separator: "\n")[1].prefix(4))", items: [])
        })
        session.overhead = { $0 == .summary ? 30 : 0 }
        _ = try await LocalWindowing().run(try input(15), session: session)
        XCTAssertEqual(session.windowPrompts.count, 3)
        XCTAssertEqual(session.summaryPrompts, ["CONVERSATION Wed 2026-11-11 2:02 PM-2:03 PM\nPART 1: gist of [c1 \nPART 2: gist of [c6 "])
    }

    /// Catches (fix 2, Muse P3): a stop that arrives while the pass counts tokens for a long
    /// conversation being ignored until every line is counted. `stopPass()` returns without the
    /// remaining lines being counted, no window is sent and nothing is written.
    func testStopPassDuringTokenCountingCountsNoMoreLines() async throws {
        let fixture = try QueueFixture()
        _ = try fixture.p7Conversation((0..<20).map { ("line \($0)", t0 + Int64($0) * 5_000, t0 + Int64($0) * 5_000 + 4_000) })
        let counted = Box(0), reached = Flag(), gate = P7Gate()
        let session = P7FakeSession(contextSize: 900, tokens: { _ in counted.value += 1; return 5 })
        // The third count (header, line 1, then line 2) is held; the SDK call does not observe the cancel.
        session.beforeCount = { _ in if counted.value == 2 { reached.value = true; await gate.wait() } }
        let engine = P7HeavyEngine(heavy: false, session: session)
        let onDevice = Flag(); onDevice.value = true
        let runner = fixture.p7Runner([LocalModelExtractor(model: engine)], onDevice: onDevice, clock: Box(fixture.now))
        let pass = Task { await runner.pass() }
        await p7WaitUntil("counting the second line") { reached.value }
        let stop = Task { await runner.stopPass() }
        try await Task.sleep(nanoseconds: 100_000_000)  // the stop has cancelled the pass
        gate.open()
        await stop.value
        let applied = await pass.value
        XCTAssertEqual(applied, 0)
        XCTAssertEqual(counted.value, 3, "no line counted after the stop")
        XCTAssertTrue(session.windowPrompts.isEmpty)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM run"), 0)
        XCTAssertEqual(engine.unloads.value, 1, "unloaded after the stop")
    }

    // MARK: - Heavy-model lease (R29), with a fake heavy engine

    /// Catches: the heavy extractor loading while another holder has the lease.
    func testHeavyExtractorWaitsWhileTheLeaseIsHeld() async throws {
        let lease = HeavyModelLease(), engine = P7HeavyEngine()
        let holder = try await lease.acquire()
        let task = Task { try await LocalModelExtractor(model: engine, lease: lease).extract(try self.input(3)) }
        try await p7WaitUntil("a waiter") { await lease.waitingCount == 1 }
        XCTAssertEqual(engine.loads.value, 0)
        await lease.release(holder)
        _ = try await task.value
        XCTAssertEqual(engine.loads.value, 1); XCTAssertEqual(engine.unloads.value, 1)
        let held = await lease.isHeld; XCTAssertFalse(held)
    }

    /// Catches (R29): the fallback loading after the upgrader's stop timed out but before its
    /// worker returned. A timeout releases nothing; only the worker's own release does.
    func testHeavyExtractorStillWaitsAfterAStopTimeoutUntilTheWorkerReturns() async throws {
        let lease = HeavyModelLease(), engine = P7HeavyEngine()
        let worker = try await lease.acquire()
        let workerReturned = P7Gate()
        let upgrader = Task { await workerReturned.wait(); await lease.release(worker) }
        // The upgrader's stop waits for its worker, gives up at its timeout and is reported;
        // the worker has not returned, so the lease stays held (R29).
        try await Task.sleep(nanoseconds: 50_000_000)
        let stillHeld = await lease.isHeld
        XCTAssertTrue(stillHeld, "a stop timeout releases nothing")
        let task = Task { try await LocalModelExtractor(model: engine, lease: lease).extract(try self.input(3)) }
        try await p7WaitUntil("a waiter") { await lease.waitingCount == 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(engine.loads.value, 0, "still waiting after the timeout")
        workerReturned.open()
        await upgrader.value
        _ = try await task.value
        XCTAssertEqual(engine.loads.value, 1)
    }

    /// Catches (R29): the lease released before unloading returned, or not released after a
    /// cancel during extraction.
    func testLeaseIsReleasedOnlyAfterUnloadReturnsAlsoAfterACancel() async throws {
        let lease = HeavyModelLease(), engine = P7HeavyEngine()
        let gate = P7Gate(); engine.unloadGate = gate
        let task = Task { try await LocalModelExtractor(model: engine, lease: lease).extract(try self.input(3)) }
        try await p7WaitUntil("unload started") { engine.unloadStarted.value == 1 }
        var held = await lease.isHeld; XCTAssertTrue(held, "held while unloading")
        gate.open()
        _ = try await task.value
        held = await lease.isHeld; XCTAssertFalse(held)

        let entered = expectation(description: "extracting")
        let slow = P7HeavyEngine(session: P7FakeSession(windowReply: { _ in
            entered.fulfill()
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return LocalWindowReply(title: "", gist: "", items: [])
        }))
        let unloadGate = P7Gate(); slow.unloadGate = unloadGate
        let cancelled = Task { try await LocalModelExtractor(model: slow, lease: lease).extract(try self.input(3)) }
        await fulfillment(of: [entered], timeout: 5)
        cancelled.cancel()
        try await p7WaitUntil("unload after cancel") { slow.unloadStarted.value == 1 }
        held = await lease.isHeld; XCTAssertTrue(held, "a cancelled extraction keeps the lease until unload returns")
        unloadGate.open()
        do { _ = try await cancelled.value; XCTFail("cancelled") } catch is CancellationError {}
        XCTAssertEqual(slow.unloads.value, 1)
        held = await lease.isHeld; XCTAssertFalse(held)
    }

    /// Catches (R29): a throwing unload releasing the lease. It stays held for the process.
    func testThrowingUnloadKeepsTheLeaseHeld() async throws {
        let lease = HeavyModelLease(), engine = P7HeavyEngine()
        engine.unloadThrows = true
        do { _ = try await LocalModelExtractor(model: engine, lease: lease).extract(try input(3)); XCTFail("throws") }
        catch let error as LocalExtractionError { XCTAssertEqual(error, .unloadFailed) }
        let held = await lease.isHeld; XCTAssertTrue(held)
        let next = Task { try await lease.acquire() }
        try await p7WaitUntil("next waits") { await lease.waitingCount == 1 }
        next.cancel()
        do { _ = try await next.value; XCTFail("must keep waiting") } catch is CancellationError {}
    }

    /// Catches: a cancelled wait for the lease loading the model anyway.
    func testCancelledLeaseWaitLoadsNothing() async throws {
        let lease = HeavyModelLease(), engine = P7HeavyEngine()
        let holder = try await lease.acquire()
        let task = Task { try await LocalModelExtractor(model: engine, lease: lease).extract(try self.input(3)) }
        try await p7WaitUntil("a waiter") { await lease.waitingCount == 1 }
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled") } catch is CancellationError {}
        XCTAssertEqual(engine.loads.value, 0); XCTAssertEqual(engine.unloadStarted.value, 0)
        await lease.release(holder)
    }

    /// Catches: an extractor that does not use the lease (Apple Foundation Models) waiting on it.
    func testExtractorWithoutTheLeaseRunsWhileItIsHeld() async throws {
        let lease = HeavyModelLease(), engine = P7HeavyEngine(heavy: false)
        let holder = try await lease.acquire()
        _ = try await LocalModelExtractor(model: engine, lease: lease).extract(try input(3))
        XCTAssertEqual(engine.loads.value, 1)
        let waiting = await lease.waitingCount; XCTAssertEqual(waiting, 0)
        await lease.release(holder)
        XCTAssertFalse(LocalModelExtractor(model: AppleFMEngine()).usesHeavyModelLease)
    }

    // MARK: - No off-phone model (precedent R119 d)

    /// Catches: the Apple engine reaching the model that runs on Apple's servers, which would
    /// send transcripts off the phone.
    func testAppleEngineSourceNamesNoOffPhoneModel() throws {
        let root = RepoFile.url("")
        for file in ["Core/Processing/LocalExtractorAppleFM.swift", "Core/Processing/LocalExtractor.swift", "Core/Processing/LocalExtractorRunner.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(source.contains("PrivateCloudCompute"), file)
        }
        let apple = try String(contentsOf: root.appendingPathComponent("Core/Processing/LocalExtractorAppleFM.swift"), encoding: .utf8)
        XCTAssertTrue(apple.contains("SystemLanguageModel.default"))
    }
}
