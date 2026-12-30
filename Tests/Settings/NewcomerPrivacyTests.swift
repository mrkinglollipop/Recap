import FoundationModels
import GRDB
import Security
import SwiftUI
import XCTest
@testable import Recap

final class NewcomerPrivacyTests: XCTestCase {
    @MainActor private struct Fixture {
        let database: RecapDatabase
        let defaults: AccountSettings
        let items = FakeArchiveSecItems()
        let keys: KeyStore
        let provider: ProviderSettings
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        init() throws {
            database = try RecapStorage(root: root, temporaryDirectory: root.appendingPathComponent("tmp"), markNewcomer: true).database
            defaults = try AccountSettings(database: database)
            keys = KeyStore(secItems: items)
            provider = ProviderSettings(defaults: defaults, keys: keys)
        }

        func open(ready: Bool = true) {
            provider.offerNewcomerDefault(database: database, root: root, items: items, appleReady: ready)
        }

        func registerGroqKey() {
            XCTAssertEqual(items.add([kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: DictationKeyStore.service, kSecAttrAccount as String: "groq",
                kSecValueData as String: Data(TestProviderSecrets.value.utf8)]), errSecSuccess)
        }
    }

    @MainActor private func fixture() throws -> Fixture {
        let fixture = try Fixture()
        let root = fixture.root
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return fixture
    }

    @MainActor func testAppleNotReadyCanRetryButManualTouchConsumesAutomaticPreference() throws {
        let f = try fixture()
        f.open(ready: false)
        XCTAssertNil(f.defaults.object(forKey: ServerProcessingMode.onDeviceOnlyKey))
        AIPreferences.settleFirstRecap(defaults: f.defaults, existingData: false)
        f.open()
        XCTAssertTrue(f.provider.onDeviceOnly)
        XCTAssertTrue(f.provider.automaticOnDeviceOnly)
        let reopened = ProviderSettings(defaults: f.defaults, keys: f.keys)
        XCTAssertTrue(reopened.automaticOnDeviceOnly)
        reopened.onDeviceOnly = true
        ProviderSettings.cloudSetupSaved(f.defaults)
        XCTAssertTrue(reopened.onDeviceOnly)
        XCTAssertFalse(reopened.automaticOnDeviceOnly)
        reopened.onDeviceOnly = false
        f.open()
        XCTAssertFalse(f.defaults.bool(forKey: ServerProcessingMode.onDeviceOnlyKey))
    }

    @MainActor func testAnyProviderKeyOrKeychainErrorBlocksAutomaticPreference() throws {
        for vendor in ProcessingProvider.allCases {
            let f = try fixture()
            try f.keys.save(TestProviderSecrets.value, for: vendor)
            f.open()
            XCTAssertFalse(f.provider.onDeviceOnly, vendor.rawValue)
        }
        let checks: [(Fixture) throws -> Void] = [
            { (f: Fixture) in try f.keys.saveGoogle(TestProviderSecrets.value, account: "secondary") },
            { (f: Fixture) in f.registerGroqKey() },
            { (f: Fixture) in f.items.statuses["copyMatching"] = [errSecInteractionNotAllowed] }
        ]
        for prepare in checks {
            let f = try fixture()
            try prepare(f)
            f.open()
            XCTAssertFalse(f.provider.onDeviceOnly)
        }
    }

    @MainActor func testExistingRecapAccountRestoreRouteOrSwitchNeverOptsIn() throws {
        let blockers: [(Fixture) throws -> Void] = [
            { try $0.database.queue.write { db in
                try db.execute(sql: """
                    INSERT INTO run(kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at)
                    VALUES('day','2026-11-11',0,'xai','fixture',1,1,'device',0)
                    """)
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('day','2026-11-11','{}',0,?)",
                               arguments: [db.lastInsertedRowID])
            } },
            { try AccountSessionStore(items: $0.items).save(AccountSession(token: TestProviderSecrets.value,
                accountID: "nova", appleUser: "local", created: false)) },
            { try RecapServerChoiceStore(items: $0.items).save("recap.example.test") },
            { f in
                let pending = f.root.appendingPathComponent("archive/restore/pending")
                try FileManager.default.createDirectory(at: pending.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: pending)
            },
            { XCTAssertTrue($0.defaults.set(ServerProcessingMode.serverOnly.rawValue, forKey: ServerProcessingMode.settingKey)) },
            { XCTAssertTrue($0.defaults.set(AIPreferences.defaultFirstRecapModel, forKey: AIPreferences.firstRecapModelKey)) },
            { XCTAssertTrue(AIPreferences.setFirstRecapModel(AIPreferences.defaultFirstRecapModel, defaults: $0.defaults)) },
            { XCTAssertTrue(AIPreferences.setModel(OpenAIAPI.models[0], defaults: $0.defaults)) },
            { $0.provider.onDeviceOnly = false }
        ]
        for prepare in blockers {
            let f = try fixture()
            try prepare(f)
            f.open()
            XCTAssertFalse(f.provider.onDeviceOnly)
        }
    }

    @MainActor func testNewStorageCanRetryButEmptyOlderStorageNeverOptsIn() throws {
        for existing in [false, true] {
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let root = parent.appendingPathComponent("store")
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            addTeardownBlock { try FileManager.default.removeItem(at: parent) }
            if existing { _ = try RecapStorage(root: root, temporaryDirectory: parent) }
            let storage = try RecapStorage(root: root, temporaryDirectory: parent, markNewcomer: true)
            let keys = KeyStore(secItems: FakeArchiveSecItems())
            let defaults = try AccountSettings(database: storage.database)
            let provider = ProviderSettings(defaults: defaults, keys: keys)
            AIPreferences.settleFirstRecap(defaults: defaults, existingData: false)
            provider.offerNewcomerDefault(database: storage.database, root: root, items: FakeArchiveSecItems(), appleReady: false)
            XCTAssertFalse(provider.onDeviceOnly)
            let reopened = try RecapStorage(root: root, temporaryDirectory: parent, markNewcomer: true)
            provider.offerNewcomerDefault(database: reopened.database, root: root, items: FakeArchiveSecItems(), appleReady: true)
            XCTAssertEqual(provider.automaticOnDeviceOnly, !existing)
        }
    }

    @MainActor private func waits(_ f: Fixture, _ apple: SystemLanguageModel.Availability) -> RecapWait {
        RecapWait.current(database: f.database, root: f.root, defaults: f.defaults, keys: f.keys, items: f.items, apple: apple)
    }
    /// What a conversation the phone could still write is waiting for.
    @MainActor private func waiting(_ f: Fixture, _ apple: SystemLanguageModel.Availability) -> String? { waits(f, apple).recent }

    @MainActor func testWaitingReasonWhenNothingCanWriteTheRecap() throws {
        let needsKey = HomeStatusWording.missingKey(.anthropic)
        let notReady = SystemLanguageModel.Availability.unavailable(.modelNotReady)
        let noModel = SystemLanguageModel.Availability.unavailable(.deviceNotEligible)

        // A newcomer whose switch is still to be turned on waits for the model, if the phone has one.
        let newcomer = try fixture()
        XCTAssertEqual(waiting(newcomer, notReady), RecapWait.gettingReady)
        XCTAssertEqual(waiting(newcomer, noModel), needsKey)

        for apple in [SystemLanguageModel.Availability.available, notReady] {
            XCTAssertEqual(waits(newcomer, apple).older, RecapWait.gettingReady, "the switch Recap sets writes any age")
        }
        XCTAssertEqual(waits(newcomer, noModel).older, needsKey)

        newcomer.provider.onDeviceOnly = true
        XCTAssertNil(waiting(newcomer, .available), "the phone can write it: the normal state returns")
        XCTAssertEqual(waits(newcomer, .available).older, needsKey, "set by hand, so only recent ones")
        XCTAssertEqual(waits(newcomer, notReady), RecapWait(recent: RecapWait.gettingReady, older: needsKey))
        XCTAssertEqual(waiting(newcomer, noModel), needsKey)

        let automatic = try fixture()
        automatic.open()
        XCTAssertEqual(waits(automatic, .available), RecapWait(), "set by Recap: nothing to wait for at any age")
        XCTAssertEqual(waits(automatic, notReady), RecapWait(recent: RecapWait.gettingReady, older: RecapWait.gettingReady))
        XCTAssertEqual(waits(automatic, noModel), RecapWait(recent: needsKey, older: needsKey))

        // Switched off by hand: a model that becomes ready would not write it, so it needs a key.
        newcomer.provider.onDeviceOnly = false
        XCTAssertEqual(waiting(newcomer, notReady), needsKey)
        XCTAssertEqual(waiting(newcomer, .available), needsKey)
    }

    @MainActor func testWaitingReasonNeverAppearsWithAKeyAccountOrServer() throws {
        let routes: [(Fixture) throws -> Void] = [
            { try $0.keys.save(TestProviderSecrets.value, for: .anthropic) },
            { try $0.keys.save(TestProviderSecrets.value, for: .openai) },
            { (f: Fixture) in f.items.statuses["copyMatching"] = [errSecInteractionNotAllowed] },
            { try AccountSessionStore(items: $0.items).save(AccountSession(token: TestProviderSecrets.value,
                accountID: "nova", appleUser: "local", created: false)) },
            { try RecapServerChoiceStore(items: $0.items).save("recap.example.test") }
        ]
        for prepare in routes {
            for apple in [SystemLanguageModel.Availability.available, .unavailable(.modelNotReady), .unavailable(.deviceNotEligible)] {
                let f = try fixture()
                try prepare(f)
                XCTAssertEqual(waits(f, apple), RecapWait())
            }
        }
    }

    @MainActor func testAWaitingConversationOpensOnItsTranscriptWithNoPlaceholderBars() async throws {
        let line = TranscriptChunk(id: 1, segmentID: 1, start: 1_794_000_000, end: 1_794_000_030,
                                   text: "Bring the picnic blanket.", audioPath: "")
        let card = RecapConversation(id: "wait", startMilliseconds: 1_794_000_000_000, endMilliseconds: 1_794_000_060_000,
                                     lines: [line], conversationID: 1)
        var waiting = card; waiting.wait(for: HomeStatusWording.missingKey(.anthropic))
        for (conversation, isWaiting) in [(card, false), (waiting, true)] {
            try await LiveAccessibility.host(NavigationStack { RecapView(conversation: conversation, playback: nil) },
                                             size: CGSize(width: 402, height: 874)) { view in
                @MainActor func elements() -> [LiveAccessibility.Node] { LiveAccessibility.elements(in: view) }
                @MainActor func shows(_ text: String) -> Bool { elements().contains { $0.label.contains(text) } }
                @MainActor func keepPicture(_ name: String) {
                    let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                        view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
                    }
                    let attachment = XCTAttachment(image: image)
                    attachment.name = name; attachment.lifetime = .keepAlways
                    add(attachment)
                }
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(shows("Bring the picnic blanket."), isWaiting, "a waiting one opens on its transcript")
                XCTAssertEqual(shows("Summary not written yet."), !isWaiting)
                guard isWaiting else { return }
                keepPicture("recap-waiting-transcript")
                let summary = try XCTUnwrap(elements().first { $0.label == "Summary" && $0.isButton })
                XCTAssertTrue(summary.object.accessibilityActivate())
                try await Task.sleep(for: .milliseconds(400))
                XCTAssertFalse(shows("Summary not written yet."), "no placeholder bars while nothing can write it")
                XCTAssertTrue(shows("Add it in Settings"))
                keepPicture("recap-waiting-summary")
            }
        }
    }

    func testOnlyAConversationOlderThanTheDeviceWindowIsLeftToAKey() {
        let waits = RecapWait(recent: nil, older: "key"), now: Int64 = 1_800_000_000_000
        let edge = now - LocalExtractorRunner.recencyWindow
        XCTAssertNil(waits.reason(endMilliseconds: edge, now: now))
        XCTAssertEqual(waits.reason(endMilliseconds: edge - 1, now: now), "key")
    }

    /// The way out offered when the phone cannot write a recap, here an old import in a language Apple's model refuses.
    @MainActor func testAKeyAddedLaterWritesWhatThePhoneCouldNot() async throws {
        let fixture = try QueueFixture()
        let database = fixture.database, now = fixture.now
        let defaults = try AccountSettings(database: database)
        let keys = KeyStore(secItems: FakeArchiveSecItems())
        AIPreferences.settleFirstRecap(defaults: defaults, existingData: false)
        // Reopen Settings with the automatic choice already persisted.
        XCTAssertTrue(defaults.set(NSNumber(value: 2), forKey: ServerProcessingMode.onDeviceOnlyKey))
        let provider = ProviderSettings(defaults: defaults, keys: keys)
        XCTAssertTrue(provider.automaticOnDeviceOnly)
        fixture.settings = ConversationBuilder.JobSettings.current(defaults: defaults)

        let parsed = try TranscriptParser.parse(pastedText: "Nora: We will bring the picnic blanket.")
        let repository = try TranscriptRepository(database: database, root: fixture.uploads,
                                                  isFileOpen: { _ in false }, rewriteAfterCommit: false)
        _ = try ImportStore(repository: repository, now: { Date(timeIntervalSince1970: Double(now) / 1000) })
            .commitText(parsed, confirmedTime: Date(timeIntervalSince1970: Double(t0) / 1000), door: "paste",
                        contentHash: "old-picnic", bytes: 40)
        try fixture.builder.drain()
        XCTAssertGreaterThan(now - t0, LocalExtractorRunner.recencyWindow)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM job WHERE kind='extract' AND desired=1 AND state='queued'"), 1)

        let onDevice = Flag(); onDevice.value = true
        let extractor = P7FakeExtractor(run: { _ in throw LocalModelError.failed("unsupported_language") })
        let phone = await fixture.p7Runner([extractor], onDevice: onDevice, clock: Box(now)).pass()
        XCTAssertEqual(phone, 0)
        XCTAssertEqual(extractor.inputs.count, 1, "older than 48 hours, but nothing else would write it")
        XCTAssertEqual(try repository.recapSnapshot().conversations.first?.recapFailed, true)

        let accepted = ClaudeStatusHTTP([(ClaudeProviderTests.response(model: ClaudeAPI.models[2]), 200)])
        let claude = ClaudeSettings(defaults: defaults, keys: keys, http: accepted, database: { database }, vendor: .anthropic)
        let problem = await claude.addAccount(name: "Work", key: TestProviderSecrets.value)
        XCTAssertNil(problem)
        XCTAssertFalse(provider.onDeviceOnly)
        XCTAssertFalse(defaults.bool(forKey: ServerProcessingMode.onDeviceOnlyKey))

        let http = FakeProcessingHTTP { _, _ in
            XCTFail("Claude sends through the Messages transport")
            return (Data(), 500, [:])
        }
        http.probe = { request in
            let body = try XCTUnwrap(request.httpBody)
            let model = (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["model"] as? String
            let text = extraction(title: "Cloud title", items: [])
            return (ClaudeProviderTests.response(content: [["type": "text", "text": text]], model: try XCTUnwrap(model)), 200)
        }
        let transport = ProcessingTransport(queue: fixture.queue, http: http, keys: keys, pauses: fixture.pauses,
            isOnDeviceOnly: { defaults.bool(forKey: ServerProcessingMode.onDeviceOnlyKey) },
            settings: { ConversationBuilder.JobSettings.current(defaults: defaults) }, now: { now }, defaults: defaults)
        // What the app runs when the switch turns off.
        await transport.onDeviceOnlyChanged()
        await transport.idle()

        XCTAssertEqual(http.probes.count, 1)
        XCTAssertEqual(try fixture.count("SELECT count(*) FROM conversation c JOIN run r ON r.id=c.run_id WHERE r.origin='cloud'"), 1)
        XCTAssertGreaterThan(try fixture.count("SELECT count(*) FROM summary WHERE scope='conversation'"), 0)
        XCTAssertEqual(try repository.recapSnapshot().conversations.first?.recapFailed, false)
    }

    func testOnlyAnUnwrittenRecapShowsTheWaitingReason() {
        let line = TranscriptChunk(id: 1, segmentID: 1, start: 10, end: 40, text: "Picnic Saturday.", audioPath: "")
        let card = RecapConversation(id: "c", startMilliseconds: 10_000, endMilliseconds: 70_000, lines: [line], conversationID: 1)
        let reason = HomeStatusWording.missingKey(.anthropic)
        var waiting = card; waiting.wait(for: reason)
        XCTAssertEqual(waiting.writingNote, reason)
        XCTAssertEqual(waiting.homeGist, reason)
        XCTAssertTrue(waiting.accessibilityLabel.contains(reason))
        XCTAssertFalse(ProcessingConversations.isProcessing(waiting))
        waiting.wait(for: nil)
        XCTAssertEqual(waiting.writingNote, RecapConversation.writingRecapNote)
        XCTAssertTrue(ProcessingConversations.isProcessing(waiting))

        var onServer = card; onServer.waitingOnRecapServer = true; onServer.wait(for: reason)
        XCTAssertEqual(onServer.writingNote, RecapConversation.waitingForServerNote)
        var updating = card; updating.isUpdating = true; updating.wait(for: reason)
        XCTAssertEqual(updating.writingNote, RecapConversation.writingRecapNote)
        var failed = card; failed.recapFailed = true; failed.wait(for: reason)
        XCTAssertEqual(failed.writingNote, RecapConversation.recapFailedNote)
        let written = RecapConversation(id: "w", startMilliseconds: 10_000, endMilliseconds: 70_000, lines: [line],
                                        conversationID: 1, aiTitle: "Picnic plans", aiGist: "A picnic on Saturday.")
        var done = written; done.wait(for: reason)
        XCTAssertNil(done.recapWait)
    }

    @MainActor func testOnlyAnEnabledCloudRoutineBlocksAutomaticPrivacy() throws {
        let model = try XCTUnwrap(RoutineRecapModels.choices.first)
        let cases: [(Bool, [RuleAction], Bool)] = [
            (true, [.recapModel(model)], true), (true, [.transcribeWith("cloud")], true),
            (false, [.recapModel(model)], false), (true, [.dontRecord], false)
        ]
        for (enabled, actions, blocked) in cases {
            let f = try fixture()
            let rule = RecordingRule(enabled: enabled, trigger: .init(thing: .charging, moment: .while), actions: actions)
            let data = try JSONEncoder().encode(rule)
            try f.database.queue.write { db in
                try db.execute(sql: "INSERT INTO rule(id, position, enabled, body, created_at, updated_at) VALUES(?,0,?,?,0,0)",
                               arguments: [rule.id.uuidString, enabled, data])
            }
            f.open()
            XCTAssertEqual(f.provider.automaticOnDeviceOnly, !blocked)
        }
    }

    @MainActor func testDisabledRoutineStillProtectsCloudModelChosenForAnUnwrittenConversation() throws {
        let f = try fixture()
        f.open(ready: false)
        let model = ProcessingProvider.openai.defaultModel
        try f.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO conversation(id,start_time,end_time,day,state) VALUES(7,10,20,'2026-11-11','closed')
                """)
            try db.execute(sql: """
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,priority,until_conversation_end,recap_model)
                VALUES('former-routine',0,15,0,0,?)
                """, arguments: [model])
        }
        let resolved = try f.database.queue.read { try RuleProcessingIntervals.recapModel($0, conversation: "7") }
        XCTAssertEqual(resolved, model)
        f.open()
        XCTAssertFalse(f.provider.onDeviceOnly)
    }

    @MainActor func testDisabledCloudTranscriptionRuleStillProtectsOverlappingAudio() throws {
        let f = try fixture()
        f.open(ready: false)
        try f.database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO segment(id,uid,start_time,end_time,audio_path) VALUES(7,'test-audio',10,20,'audio/live/fixture.opuslog');
                INSERT INTO rule_processing_interval(rule_id,start_time,end_time,priority,until_conversation_end,transcriber)
                VALUES('former-routine',12000,15000,0,0,'cloud');
                """)
        }
        let route = try f.database.queue.read { try RuleProcessingIntervals.segment($0, id: 7).transcriber }
        XCTAssertEqual(route, "cloud")
        f.open()
        XCTAssertFalse(f.provider.onDeviceOnly)
    }

    @MainActor func testSavingCloudTranscriptionReleasesOnlyAutomaticPrivacy() throws {
        for automatic in [true, false] {
            let f = try fixture()
            if automatic { f.open() } else { f.provider.onDeviceOnly = true }
            let transcriber = TranscriberSettings(defaults: f.defaults, keys: f.keys)
            transcriber.choice = .cloud
            XCTAssertEqual(f.defaults.string(forKey: "transcriber.choice"), "cloud")
            XCTAssertEqual(f.provider.onDeviceOnly, !automatic)
        }
    }

    @MainActor func testFailedCloudChoiceSaveKeepsAutomaticPrivacy() throws {
        let f = try fixture()
        f.open()
        try f.database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_cloud_choice BEFORE INSERT ON setting
                WHEN NEW.key = 'transcriber.choice' BEGIN SELECT RAISE(ABORT, 'fixture: write failed'); END
                """)
        }
        let transcriber = TranscriberSettings(defaults: f.defaults, keys: f.keys)
        let prior = transcriber.choice
        let changed = expectation(description: "a failed setting write does not announce a route")
        changed.isInverted = true
        let observer = NotificationCenter.default.addObserver(forName: TranscriberSettings.didChange, object: nil, queue: nil) { _ in changed.fulfill() }
        defer { NotificationCenter.default.removeObserver(observer) }
        transcriber.choice = .cloud
        XCTAssertEqual(transcriber.choice, prior)
        XCTAssertTrue(f.provider.automaticOnDeviceOnly)
        XCTAssertNil(f.defaults.string(forKey: "transcriber.choice"))
        wait(for: [changed], timeout: 0.05)
    }

    @MainActor func testAskUndoBeforeModelReadinessKeepsTheOwnersChoice() throws {
        let f = try fixture()
        let exchange = try f.database.queue.write { db in
            try AskStore(database: f.database).beginExchange(db, threadID: nil, question: "Keep work on this phone", scope: .everything, scopeLabel: "")
        }
        let actions = AskLocalSettingsActions(database: f.database)
        let uid = try actions.propose(arguments: ["setting": "on_device_only", "target": "", "value": "true"],
                                      exchangeID: exchange.exchangeID, exchangeUID: exchange.exchangeUID)
        try actions.apply(uid: uid)
        try actions.undo(uid: uid)
        f.open()
        XCTAssertEqual(f.defaults.object(forKey: ServerProcessingMode.onDeviceOnlyKey) as? Bool, false)
    }

    @MainActor func testExplicitKeyProbeDoesNotChangePrivacyUntilSaveSucceeds() async throws {
        let f = try fixture()
        AIPreferences.settleFirstRecap(defaults: f.defaults, existingData: false)
        f.open()
        let http = ClaudeStatusHTTP([(Data(#"{"error":{"type":"authentication_error"}}"#.utf8), 401),
                                     (xai(extraction(items: [])), 200)])
        let settings = ClaudeSettings(defaults: f.defaults, keys: f.keys, http: http, database: { f.database }, vendor: .openai)
        let backgroundCheck = await settings.probe(TestProviderSecrets.value, account: "1")
        guard case .problem = backgroundCheck else { return XCTFail("An automatic switch must still block ordinary probes.") }
        let refused = await settings.addAccount(name: "Work", key: TestProviderSecrets.value)
        XCTAssertNotNil(refused)
        XCTAssertTrue(f.provider.automaticOnDeviceOnly)
        XCTAssertEqual(AIPreferences.firstRecapModel(f.defaults, keys: f.keys), AIPreferences.defaultFirstRecapModel)
        let accepted = await settings.addAccount(name: "Work", key: TestProviderSecrets.value)
        XCTAssertNil(accepted)
        XCTAssertFalse(f.provider.onDeviceOnly)
        XCTAssertEqual(f.defaults.string(forKey: AIPreferences.firstRecapModelKey), AIPreferences.firstRecapFollowsImprove)
        XCTAssertEqual(AIPreferences.firstRecapModel(f.defaults, keys: f.keys), ProcessingProvider.openai.defaultModel)
    }

    @MainActor func testManualOnDeviceOnlyStillBlocksAnExplicitKeyProbe() async throws {
        let f = try fixture()
        f.provider.onDeviceOnly = true
        let http = ClaudeStatusHTTP([])
        let settings = ClaudeSettings(defaults: f.defaults, keys: f.keys, http: http, database: { f.database })
        let result = await settings.addAccount(name: "Work", key: TestProviderSecrets.value)
        XCTAssertNotNil(result)
        let requests = await http.all()
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(f.provider.manualOnDeviceOnly)
    }

    @MainActor func testFirstGeminiKeyHandsOffOnlyAnUntouchedDefault() async throws {
        for explicit in [false, true] {
            let f = try fixture()
            AIPreferences.settleFirstRecap(defaults: f.defaults, existingData: false)
            f.open()
            let page = Data(#"{"models":[{"name":"models/gemini-4-xenon","displayName":"Gemini 4 Xenon","thinking":true,"supportedGenerationMethods":["generateContent"]}]}"#.utf8)
            let settings = ClaudeSettings(defaults: f.defaults, keys: f.keys, http: ClaudeStatusHTTP([(page, 200)]),
                                          database: { f.database }, vendor: .google)
            if explicit { settings.chooseFirstRecap(model: AIPreferences.defaultFirstRecapModel) }
            let result = await settings.addAccount(name: "Work", key: TestProviderSecrets.value)
            XCTAssertNil(result)
            XCTAssertFalse(f.provider.onDeviceOnly)
            XCTAssertEqual(AIPreferences.firstRecapModel(f.defaults, keys: f.keys),
                           explicit ? AIPreferences.defaultFirstRecapModel : ProcessingProvider.google.defaultModel)
        }
    }

    @MainActor func testChoosingAServerOnlyRetiresTheAutomaticPreference() throws {
        let f = try fixture()
        f.open()
        let server = ServerProcessingSettings(settings: f.defaults,
            read: { (false, ServerProcessingSettings.defaultPresence) }, readFirstRecapsEnabled: { false }, kick: {})
        server.choose(.serverOnly)
        XCTAssertFalse(f.provider.onDeviceOnly)
        XCTAssertEqual(f.defaults.string(forKey: ServerProcessingMode.settingKey), ServerProcessingMode.serverOnly.rawValue)
        f.provider.onDeviceOnly = true
        server.choose(.serverFallback)
        XCTAssertTrue(f.provider.manualOnDeviceOnly)
    }
}
