import XCTest
import SwiftUI
import GRDB
@testable import Recap

@MainActor final class AskUIModelTests: XCTestCase {
    private func choices() -> AskModelSettings {
        let name = "f5.tests." + UUID().uuidString, defaults = AccountSettings(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys(), catalog: Catalog())
    }
    func testQuestionsUseClaudeSameAsRecapsByDefaultAndPersistSelection() async throws {
        let name = "f5.models." + UUID().uuidString, defaults = AccountSettings(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(ClaudeAPI.models[1], forKey: "processing.model.anthropic")
        let models = AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys(), catalog: Catalog())
        XCTAssertEqual(models.provider, .anthropic)
        XCTAssertEqual(models.model, ClaudeAPI.models[1], "Same as Recaps")
        await models.load()
        XCTAssertEqual(models.models.map(\.id), ClaudeAPI.models)
        models.select("fixture/tools"); XCTAssertEqual(models.model, ClaudeAPI.models[1], "only Claude models")
        models.select(ClaudeAPI.models[2]); XCTAssertEqual(models.model, ClaudeAPI.models[2])
        let again = AskModelSettings(defaults: defaults, keys: AskToolFixture.Keys(), catalog: Catalog())
        XCTAssertEqual(again.model, models.model); XCTAssertEqual(again.snapshot, models.snapshot)
    }
    func testSheetQuestionRunsServiceAndKeepsMarkdownFileAndPlayableSource() async throws {
        let f = try AskToolFixture(), playback = Playback()
        let http = AskFakeHTTP([AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)]), AskToolFixture.response(calls: [AskToolFixture.function("save_file", AskToolFixture.save)]), AskToolFixture.response(text: "## Deck\n\n| Item | Count |\n| --- | ---: |\n| Cedar | 4 |\n\nQuoted [s1].")])
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices(), madeFiles: f.made.files(), playback: playback)
        model.open(scope: .conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000), hint: "Deck planning")
        model.draft = "Make a plan"; model.submit(); await model.settle()
        XCTAssertFalse(model.running); XCTAssertEqual(model.exchanges.last?.state, "answered"); XCTAssertEqual(model.files.count, 0)
        let proposal = try XCTUnwrap(model.actions.first { $0.kind == "save_file" })
        await model.addAction(proposal)
        XCTAssertEqual(model.files.count, 1)
        XCTAssertTrue(model.exchanges.last?.answer.contains("| Cedar | 4 |") == true)
        let exchange = try XCTUnwrap(model.exchanges.last), source = try XCTUnwrap(exchange.sources.first)
        model.play(source, exchange: exchange); await model.settlePlayback()
        XCTAssertEqual(playback.segments, [1]); XCTAssertEqual(playback.ranges.first?.0, MadeFixture.t1)
        XCTAssertEqual(AskCitationText("Read [a1].", sources: [source]).sources.count, 1)
        XCTAssertEqual(AskActivity.summary(model.steps(for: exchange)), "Read 1 conversation · Prepared 1 file")
        let reopened = AskCoordinator(database: f.database, service: f.service(http), choices: choices(), madeFiles: f.made.files())
        reopened.select(try XCTUnwrap(model.threads.first))
        XCTAssertEqual(reopened.steps(for: exchange), model.steps(for: exchange))
        model.clearHint(); XCTAssertEqual(model.hint, ""); XCTAssertEqual(model.scope, .everything)
        model.recent(); XCTAssertNil(model.threadID); XCTAssertEqual(model.threads.first?.title, "Make a plan")
    }
    func testDayPageOpensAndSavesReadableScopeLabel() async throws {
        let fixture = try AskToolFixture()
        let http = AskFakeHTTP([AskToolFixture.response(text: "Answer")])
        let model = AskCoordinator(database: fixture.database,
                                   service: fixture.service(http),
                                   choices: choices())
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 19, hour: 12))!
        let hint = RecapsList.dayTitle("2026-11-19", now: now, calendar: calendar, locale: Locale(identifier: "en_US"))

        model.open(hint: hint, contextHint: "2026-11-19")
        XCTAssertEqual(model.scope, .everything)
        XCTAssertEqual(model.hint, "Today")
        XCTAssertNotEqual(model.hint, "2026-11-19")
        model.draft = "What happened?"
        model.submit()
        await model.settle()

        let scopeLabel: String? = try await fixture.database.queue.read { database in
            return try String.fetchOne(database, sql: "SELECT scope_label FROM ask_exchange ORDER BY id DESC LIMIT 1")
        }
        XCTAssertEqual(scopeLabel, model.hint)
        let requests = await http.all()
        let request = try XCTUnwrap(requests.first)
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("2026-11-19"), "The AI context keeps the absolute day when a relative display label can age")
        XCTAssertFalse(body.contains("Screen hint: Everything Today"))
    }
    func testAnswerClipPausesResumesAndStopsWhenLeavingAsk() async throws {
        let f = try AskToolFixture(), playback = Playback()
        let http = AskFakeHTTP([AskToolFixture.response(calls: [AskToolFixture.function("read", AskToolFixture.read)]), AskToolFixture.response(text: "Quoted [s1].")])
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices(), madeFiles: f.made.files(), playback: playback)
        model.open(scope: .conversation(start: MadeFixture.t1 - 60_000, end: MadeFixture.t1 + 1_200_000), hint: "Deck planning")
        model.draft = "What was said?"; model.submit(); await model.settle()
        let exchange = try XCTUnwrap(model.exchanges.last), source = try XCTUnwrap(exchange.sources.first)
        model.stopClip()
        XCTAssertEqual(playback.stops, 0, "with no Ask clip, leaving Ask leaves other playback alone")
        model.play(source, exchange: exchange); await model.settlePlayback()
        XCTAssertEqual(model.clip?.state, .playing)
        model.toggleClip()
        XCTAssertEqual(model.clip?.state, .paused); XCTAssertEqual(playback.pauses, 1)
        model.toggleClip(); await model.settlePlayback()
        XCTAssertEqual(model.clip?.state, .playing); XCTAssertEqual(playback.resumes, 1)
        model.stopClip()
        XCTAssertNil(model.clip); XCTAssertEqual(playback.stops, 1)
        model.play(source, exchange: exchange); await model.settlePlayback()
        model.recent()
        XCTAssertNil(model.clip, "leaving the conversation stops its clip"); XCTAssertEqual(playback.stops, 2)
    }
    func testCancelKeepsFileAndDraftAndAllowsAnotherQuestion() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP([AskToolFixture.response(text: "Kept", calls: [AskToolFixture.function("save_file", AskToolFixture.save)])], waitAtEnd: true)
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices())
        model.open(); model.draft = "Make it"; model.submit()
        while !(await http.isWaiting()) { try await Task.sleep(for: .milliseconds(1)) }
        model.draft = "A follow-up draft"; model.cancel(); await model.settle()
        XCTAssertEqual(model.exchanges.last?.state, "cancelled"); XCTAssertEqual(model.exchanges.last?.answer, "Kept")
        XCTAssertEqual(model.files.count, 0); XCTAssertEqual(model.draft, "A follow-up draft"); XCTAssertFalse(model.running)
    }
    func testUnrenderableFileKeepsAndOpensItsSource() async throws {
        let f = try AskToolFixture()
        let uid = try f.made.add(.diagram, spec: MadeFixture.simpleDiagram)
        let item = try XCTUnwrap(f.asks.madeItem(uid: uid))
        let model = AskCoordinator(database: f.database, service: f.service(AskFakeHTTP()), choices: choices(), madeFiles: f.made.files())
        model.openFile(item); await model.settleFile()
        XCTAssertEqual(model.sourcePreview?.content, item.spec); XCTAssertNil(model.preview)
        XCTAssertEqual(try f.asks.madeItem(uid: uid), item)
    }
    func testCitationLabelsAndRenderedAnswerNeverExposeRefs() throws {
        let f = try AskToolFixture()
        try f.database.queue.write { db in
            try db.execute(sql: "UPDATE conversation SET start_time=? WHERE id=1", arguments: [MadeFixture.t1])
            try db.execute(sql: "UPDATE summary SET body='{\"title\":\"Deck: planning and costs\"}' WHERE scope='conversation' AND scope_key='1'")
            try f.asks.finishExchange(db, exchangeID: f.exchange.id, exchangeUID: f.exchange.uid, answer: "Quoted [a1].", sources: [.init(segmentID: 1, startTime: MadeFixture.t1 + 178_000, endTime: MadeFixture.t1 + 180_000, quote: "")], engine: "cloud")
        }
        let source = try XCTUnwrap(try f.asks.exchanges(threadID: f.exchange.threadID).last?.sources.first)
        let expected = "Deck · " + Date(timeIntervalSince1970: Double(source.startTime) / 1000).formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(source.citationLabel, expected)
        var twin = source; twin = .init(ref: "a2", segmentID: source.segmentID, segmentUID: source.segmentUID, startTime: source.startTime, endTime: source.endTime, quote: source.quote, conversationID: source.conversationID, conversationTitle: source.conversationTitle, conversationStart: source.conversationStart)
        let answer = AskCitationText("👋 Quoted [a1, a2]. Again [a1]. Missing [a99] [s1]. [web](https://example.test)", sources: [source, twin])
        XCTAssertEqual(answer.sources.count, 1)
        XCTAssertEqual(answer.markdown, "👋 Quoted [\(expected)](recap-source://moment/0). Again . Missing  . [web](https://example.test)")
        XCTAssertTrue(answer.markdown.contains(expected)); XCTAssertTrue(answer.markdown.contains("https://example.test"))
        XCTAssertFalse(answer.sharingText.contains("a1")); XCTAssertFalse(answer.sharingText.contains("recap-source")); XCTAssertTrue(answer.sharingText.contains(expected))
        XCTAssertFalse(answer.markdown.contains("a1")); XCTAssertFalse(answer.markdown.contains("a2")); XCTAssertFalse(answer.markdown.contains("a99")); XCTAssertFalse(answer.markdown.contains("s1"))
        XCTAssertEqual(answer.source(for: URL(string: "recap-source://moment/0")!), source)
        XCTAssertEqual(AskStore.Source.shortHeading("Website launch plan"), "Website launch…")
        XCTAssertEqual(AskStore.Source.shortHeading("Kitchen remodel"), "Kitchen remodel")
        XCTAssertEqual(AskStore.Source.shortHeading("Supercalifragilistic"), "Supercalifragil…")
        try f.database.queue.write { try $0.execute(sql: "DELETE FROM conversation WHERE id=1") }
        let gone = try XCTUnwrap(try f.asks.exchanges(threadID: f.exchange.threadID).last?.sources.first)
        XCTAssertNil(gone.citationLabel)
        XCTAssertEqual(AskCitationText("Quote [a1]", sources: [gone]).markdown, "Quote ")
    }
    func testActivityTextUsesOnlyCompletedStepsAndCountsDistinctConversations() {
        let steps: [AskActivity.Step] = [.init(kind: .conversation, conversationID: "1"), .init(kind: .conversation, conversationID: "1"), .init(kind: .conversation, conversationID: "2"), .init(kind: .web), .init(kind: .file), .init(kind: .file)]
        XCTAssertEqual(AskActivity.summary(steps), "Read 2 conversations · Searched the web · Prepared 2 files")
        XCTAssertEqual(AskActivity.summary([.init(kind: .conversation, conversationID: "1"), .init(kind: .file)]), "Read 1 conversation · Prepared 1 file")
        XCTAssertEqual(AskActivity.summary([]), "")
    }
    func testMountedCitationTextNeverRendersARef() async throws {
        let source = AskStore.Source(ref: "a1", segmentID: 1, segmentUID: "fixture", startTime: 178_000, endTime: 179_000, quote: "", conversationID: 1, conversationTitle: "Deck and stairs", conversationStart: 0)
        let presentation = AskCitationText("> Quoted [a1]. More [a1]. Missing [a99] [s1].", sources: [source])
        let host = UIHostingController(rootView: AskMarkdown(text: presentation.markdown))
        LiveAccessibility.enable()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene); window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(200))
        let labels = LiveAccessibility.elements(in: host.view).map(\.label).joined(separator: " ")
        XCTAssertTrue(labels.contains("Deck · " + Date(timeIntervalSince1970: 178).formatted(date: .omitted, time: .shortened)), labels)
        XCTAssertFalse(labels.contains("> Quoted"), "Quote markers are layout, not rendered text")
        XCTAssertNil(labels.range(of: #"(?:^|\s)[as][0-9]+(?:$|[\s.])"#, options: .regularExpression), labels)
        XCTAssertFalse(labels.contains("a1")); XCTAssertFalse(labels.contains("s1"))
    }
    func testDeviceLiveCheckHelperUsesAllToolsWithFake() async {
        let result = await AskLiveCheck.runOnDevice(engine: Device())
        XCTAssertTrue(result.completed); XCTAssertEqual(result.called.count, AskTools.definitions.count)
    }
    func testAttachmentChipsAddRemoveSendAndOpen() async throws {
        let f = try AskToolFixture(), http = AskFakeHTTP([AskToolFixture.response(text: "Read it")])
        let model = AskCoordinator(database: f.database, service: f.service(http), choices: choices())
        let first = AskAttachmentTests.text, second = AskAttachmentTests.pdf
        model.addAttachment(first); model.addAttachment(second)
        XCTAssertEqual(model.attachments, [first, second])
        model.removeAttachment(first.id); XCTAssertEqual(model.attachments, [second])
        model.draft = "Read"; model.submit()
        XCTAssertTrue(model.attachments.isEmpty)
        XCTAssertEqual(model.exchanges.last?.attachments, [second])
        await model.settle()
        model.openAttachment(second)
        let url = try XCTUnwrap(model.preview)
        XCTAssertEqual(url.lastPathComponent, "plan.pdf"); XCTAssertEqual(try Data(contentsOf: url), second.bytes)
        try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        model.openAttachment(.init(name: "Photo", mimeType: "image/png", bytes: AskAttachmentTests.image.bytes))
        let photoURL = try XCTUnwrap(model.preview)
        XCTAssertEqual(photoURL.lastPathComponent, "Photo.png")
        XCTAssertEqual(try Data(contentsOf: photoURL), AskAttachmentTests.image.bytes)
        try FileManager.default.removeItem(at: photoURL.deletingLastPathComponent())
    }
    func testFakeDictationReplacesVolatileTextAppendsFinalAndCancelKeepsDraft() async throws {
        let dictation = AskDictationFake()
        let model = AskCoordinator(database: nil, service: nil, choices: choices(), dictation: dictation)
        model.draft = "Compare"; model.toggleDictation()
        for _ in 0..<100 { if dictation.output != nil { break }; await Task.yield() }
        dictation.say("the de")
        for _ in 0..<100 { if model.draft.hasSuffix("the de") { break }; await Task.yield() }
        XCTAssertEqual(model.draft, "Compare the de")
        dictation.say("the deck", final: true)
        for _ in 0..<100 { if model.draft.hasSuffix("the deck") { break }; await Task.yield() }
        dictation.say("tomorrow")
        for _ in 0..<100 { if model.draft.hasSuffix("tomorrow") { break }; await Task.yield() }
        XCTAssertEqual(model.draft, "Compare the deck tomorrow")
        model.cancel(); await model.settleDictation()
        XCTAssertFalse(model.dictating); XCTAssertEqual(model.draft, "Compare the deck tomorrow")
        XCTAssertEqual(dictation.starts, 1); XCTAssertGreaterThanOrEqual(dictation.stops, 1)
        dictation.say("late text", final: true); await Task.yield()
        XCTAssertEqual(model.draft, "Compare the deck tomorrow")
    }
    func testSecondMicTapStopsAndUnavailableDictationDoesNotStart() async throws {
        let dictation = AskDictationFake()
        let model = AskCoordinator(database: nil, service: nil, choices: choices(), dictation: dictation)
        model.toggleDictation()
        for _ in 0..<100 { if dictation.output != nil { break }; await Task.yield() }
        dictation.say("Keep me", final: true)
        for _ in 0..<100 { if model.draft == "Keep me" { break }; await Task.yield() }
        model.toggleDictation(); await model.settleDictation()
        XCTAssertFalse(model.dictating); XCTAssertEqual(model.draft, "Keep me")
        dictation.available = false; model.toggleDictation()
        XCTAssertFalse(model.dictationAvailable); XCTAssertEqual(dictation.starts, 1)
    }
    struct Catalog: ProviderModelLoading {
        func models(key: String, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [ProviderModel] {
            [.init(id: "fixture/tools", name: "Tools", supportedParameters: ["tools"], price: .init(prompt: "0.000002", completion: "0.000006", cached: nil, fetchedAt: .now)),
             .init(id: "fixture/no-tools", name: "No tools", supportedParameters: ["response_format"], price: .init(prompt: nil, completion: nil, cached: nil, fetchedAt: .now))]
        }
    }
    final class Playback: DayMomentPlayback {
        var segments: [Int64] = [], ranges: [(Int64, Int64)] = []
        var stops = 0, pauses = 0, resumes = 0
        func stop() { stops += 1 }
        func pause() { pauses += 1 }
        func resume() -> Bool { resumes += 1; return true }
        func play(segment: Int64, start: Int64, end: Int64, offset: TimeInterval, rate: Float, gate: (@MainActor () async -> Bool)?) async throws {
            guard await gate?() != false else { return }; segments.append(segment); ranges.append((start, end))
        }
    }
    struct Device: AskDeviceEngine {
        func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
            for tool in tools { _ = try await call(.init(callID: tool.name, name: tool.name, arguments: "{}")) }
            return "Done"
        }
    }
}
