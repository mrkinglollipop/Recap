import XCTest
import GRDB
@testable import Recap

final class AccountSettingsTests: XCTestCase {
    private func legacy(_ body: (UserDefaults) throws -> Void) throws {
        let name = "a7s-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }
    func testAllListedKeysCopyOnceAndSubsequentReadsIgnoreDefaults() throws {
        try legacy { defaults in
            let values: [String: Any] = [
                "spending.balance.warning": NSNumber(value: Int64(7_000_000)),
                "transcriber.choice": "apple", "transcriber.phoneModel": "ultra", "transcriber.model": "fixture/transcription",
                "processing.provider": "openrouter", "processing.model.openrouter": "fixture/model",
                "processing.model.xai": "legacy-model", "processing.modelSnapshot.openrouter": Data([0,1,255]),
                "processing.onDeviceOnly": true, "processing.liveExtraction": false,
                "processing.effort": "medium", "processing.spendThresholdMicroUSD": NSNumber(value: Int64(50_000_001)),
                "processing.batch.route": "verified", "processing.batch.pausedVersion": "1.0 (1)",
                "processing.pause.provider.openrouter": "credits", "processing.pause.model.openrouter.fixture/model": "model_unavailable",
                "ask.model": "fixture/tools", "ask.modelSnapshot": Data([2,3,254]),
                "pendant.button.tap": "newConversation", "pendant.button.double": "nothing",
                "capture.pauseLength": "15m", "handoff.reminders.listID": "list-1", "handoff.reminders.listTitle": "Personal",
                "notifications.eveningRecap.enabled": true
            ]
            for (key, value) in values { defaults.set(value, forKey: key) }
            for key in ["capture.device", "RecapSampleData", "RecapImportScreen", "siri.index.manifest", "account.recordNow"] { defaults.set("local", forKey: key) }
            let database = try RecapDatabase(path: ":memory:")
            let settings = try AccountSettings(database: database, legacy: defaults)
            for (key, value) in values {
                XCTAssertEqual(settings.object(forKey: key) as? NSObject, value as? NSObject, key)
                defaults.set("stale", forKey: key)
            }
            XCTAssertEqual(Set(settings.storedKeys), Set(values.keys).union([AccountSettings.copyMarker]))
            let reopened = try AccountSettings(database: database, legacy: defaults)
            XCTAssertEqual(reopened.string(forKey: "ask.model"), "fixture/tools")
            XCTAssertTrue(reopened.bool(forKey: "processing.onDeviceOnly"))
            XCTAssertEqual(reopened.data(forKey: "ask.modelSnapshot"), Data([2,3,254]))
            XCTAssertEqual((reopened.object(forKey: SpendThreshold.key) as? NSNumber)?.int64Value, 50_000_001)
            XCTAssertNil(reopened.object(forKey: "capture.device"))
            XCTAssertEqual(defaults.string(forKey: "capture.device"), "local")
            settings.removeObject(forKey: "ask.model")
            XCTAssertNil(try AccountSettings(database: database, legacy: defaults).object(forKey: "ask.model"))
        }
    }
    func testExistingRestoredRowsWinAndSnapshotReopensWithDifferentPhoneDefaults() throws {
        try legacy { defaults in
            defaults.set("stale-phone", forKey: "ask.model")
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = directory.appendingPathComponent("snapshot.sqlite").path
            let source = try RecapDatabase(path: path)
            let original = try AccountSettings(database: source)
            XCTAssertTrue(original.set("restored-model", forKey: "ask.model"))
            XCTAssertTrue(original.set(Data([4,5]), forKey: "ask.modelSnapshot"))
            let firstOpen = try AccountSettings(database: source, legacy: defaults)
            XCTAssertEqual(firstOpen.string(forKey: "ask.model"), "restored-model")
            try source.queue.close()
            let restored = try RecapDatabase(path: path)
            defaults.set("different-phone", forKey: "ask.model")
            let settings = try AccountSettings(database: restored, legacy: defaults)
            XCTAssertEqual(settings.string(forKey: "ask.model"), "restored-model")
            XCTAssertEqual(settings.data(forKey: "ask.modelSnapshot"), Data([4,5]))
        }
    }
    func testFailedCopyRollsBackMarkerAndEveryValueThenRetries() throws {
        try legacy { defaults in
            defaults.set("fixture", forKey: "ask.model")
            defaults.set(true, forKey: "processing.onDeviceOnly")
            let database = try RecapDatabase(path: ":memory:")
            try database.queue.write { db in
                try db.execute(sql: "CREATE TRIGGER fail_copy BEFORE INSERT ON setting WHEN new.key='a7s.userDefaultsCopied' BEGIN SELECT RAISE(ABORT,'fixture interruption'); END")
            }
            XCTAssertThrowsError(try AccountSettings(database: database, legacy: defaults))
            XCTAssertEqual(try database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM setting") }, 0)
            try database.queue.write { try $0.execute(sql: "DROP TRIGGER fail_copy") }
            let retry = try AccountSettings(database: database, legacy: defaults)
            XCTAssertEqual(retry.string(forKey: "ask.model"), "fixture")
            XCTAssertTrue(retry.bool(forKey: "processing.onDeviceOnly"))
        }
    }
    func testEveryMutationTicksSnapshotSequenceAndReadsInsideProcessingTransaction() throws {
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        func sequence() throws -> Int { try database.queue.read { try Int.fetchOne($0, sql: "SELECT value FROM change_seq")! } }
        let start = try sequence()
        XCTAssertTrue(settings.set(ClaudeAPI.models[1], forKey: "processing.model.anthropic"))
        XCTAssertEqual(try sequence(), start + 1)
        XCTAssertTrue(settings.set(ClaudeAPI.models[1], forKey: "processing.model.anthropic"))
        XCTAssertEqual(try sequence(), start + 1)
        try database.queue.write { _ in
            XCTAssertEqual(ConversationBuilder.JobSettings.current(defaults: settings).model, ClaudeAPI.models[1])
        }
        XCTAssertTrue(settings.set("other/model", forKey: "processing.model.openrouter"))
        XCTAssertEqual(try sequence(), start + 2)
        XCTAssertTrue(settings.removeObject(forKey: "processing.model.openrouter"))
        XCTAssertEqual(try sequence(), start + 3)
    }
    /// Catches: a setting saved from inside a write on the same queue (Ask's redo plan reading
    /// ClaudeAccounts for the first time) trapping on GRDB's reentrancy check.
    func testWriteInsideTransactionJoinsItAndCommitsOrRollsBackWithIt() throws {
        let database = try RecapDatabase(path: ":memory:")
        let settings = try AccountSettings(database: database)
        try database.queue.write { _ in
            XCTAssertEqual(ClaudeAccounts(defaults: settings, keys: Keys()).ids, ["1"])
        }
        XCTAssertEqual(settings.object(forKey: ClaudeAccounts.listKey) as? [String], ["1"])
        struct Rollback: Error {}
        XCTAssertThrowsError(try database.queue.write { _ in
            XCTAssertTrue(settings.set("kept only if committed", forKey: "processing.model.openrouter"))
            throw Rollback()
        })
        XCTAssertNil(settings.object(forKey: "processing.model.openrouter"))
    }
    private struct Keys: ProviderKeyStoring {
        func read(for provider: ProcessingProvider) throws -> String? { nil }
        func contains(_ provider: ProcessingProvider) throws -> Bool { false }
        func save(_ key: String, for provider: ProcessingProvider) throws {}
        func delete(for provider: ProcessingProvider) throws {}
        func containsClaude(account: String) throws -> Bool { account == "1" }
    }
    @MainActor func testStorageFailureDoesNotEnableCloudOrPretendChoiceWasSaved() throws {
        let database = try RecapDatabase(path: ":memory:")
        let store = try AccountSettings(database: database)
        XCTAssertTrue(store.set(true, forKey: "processing.onDeviceOnly"))
        let choices = ProviderSettings(defaults: store, keys: FakeProviderKeys())
        try database.queue.close()
        XCTAssertTrue(store.bool(forKey: "processing.onDeviceOnly"))
        choices.onDeviceOnly = false
        XCTAssertTrue(choices.onDeviceOnly)
        XCTAssertEqual(choices.status, "Couldn’t save settings. Try again.")
    }
    func testLegacyNotificationDefaultIsCopiedButPermissionPromptStaysOnPhone() throws {
        try legacy { defaults in
            defaults.set(true, forKey: "notifications.eveningRecap.asked")
            let settings = try AccountSettings(database: RecapDatabase(path: ":memory:"), legacy: defaults)
            XCTAssertTrue(settings.bool(forKey: "notifications.eveningRecap.enabled"))
            XCTAssertNil(settings.object(forKey: "notifications.eveningRecap.asked"))
        }
    }
    func testDefaultsRemainRestrictedToEnumeratedDeviceAndDebugKeys() throws {
        let root = RepoFile.url("")
        let allowedFiles: Set<String> = ["App/Notifications/EveningRecap.swift", "App/Accounts/AccountCoordinator.swift",
            "App/Capture/CaptureSession.swift", "App/Capture/CaptureTransport.swift", "App/Siri/SiriEntityIndexer.swift",
            "App/Search/SearchLaunch.swift", "App/Day/DaySample.swift", "Core/Recaps/ConversationGrouping.swift",
            // Optional background-location consent belongs to this phone and must not sync to another device.
            "App/Capture/BoundaryPlaceSource.swift",
            // Pendant gain is local hardware state, including its settings binding.
            "App/Capture/MicMonitor.swift", "App/Capture/MicDiagnosticsView.swift",
            // Balance cache, crossing latch and refresh time belong to this phone; warning preference uses AccountSettings.
            "App/Settings/OpenRouterBalance.swift",
            // Account deletion clears this app's local preferences after successful deletion.
            "App/Accounts/AccountDeletionModel.swift",
            // #210: an erase killed part-way finishes at the next launch, clearing the same local preferences.
            "Core/Storage/RecapStorage.swift",
            "Core/Import/ImportBench.swift", "Core/Import/NormalLaunch.swift", "Core/Capture/RecordingRuleController.swift",
            // Device-local: this phone's pendant firmware check, its debug fixture switch, and its upload cursor.
            "App/Firmware/FirmwareUpdater.swift", "App/RecapApp.swift", "Core/Mirror/MirrorUploader.swift",
            // Cloud stage 1 (#421): this phone's sync state with the Recap server, kept outside the account database a
            // Restore replaces: the job cursor (a Restore forgets it), reachability and capability answers, upload-probe
            // backoff, requeue times, and the voiceprint upload receipt (row ids, revisions and hashes; no names or audio).
            "Core/ServerProcessing/ServerJobPoller.swift", "Core/ServerProcessing/ServerProcessingEngine.swift",
            "Core/ServerProcessing/VoiceprintSync.swift", "Core/Archive/ArchiveRestore.swift",
            // AUDKEEP1 (#737): when this phone last ran its audio-keeping pass (a 6-hour spacing), like the probe backoff.
            "Core/ServerProcessing/AudioKeeping.swift",
            // Footnote voices (#1006): which voice links this phone last sent for this account, and when its last pass
            // ran. Per device, outside the account database, so a restore starts with nothing sent (`FootnotePeople.forget`).
            "Core/ServerProcessing/FootnotePeople.swift",
            // #493: when this phone saw its pendant's charging state, and which pauses a charging rule opened here.
            "App/Capture/ChargingSight.swift",
            // #674: the Lock Screen card switch belongs to this phone, since a Live Activity shows only on the phone it
            // runs on. Settings › Notifications › Lock Screen Card writes it, the controller reads it.
            "App/LockScreen/RecordingActivityController.swift",
            // The first diagnostic must be remembered even if the account database cannot open.
            "App/Performance/HeatTelemetry.swift"]
        let allowedExpressions: Set<String> = [
            // Pendant light is a preference for this phone’s connected hardware.
            // Device-local split-view layout, explicitly persisted by SB6.
            // Battery saver capture changes how this phone talks to its pendant, like the light.
            "\"recaps.sidebarShown\"", "PendantLight.preference", "SyncOnlyCapture.preference", "\"capture.device\"", "\"capture.intent\"", "key", "Self.manifestKey", "Self.askedKey",
            "\"account.recordNow\"", "\"RecapSampleSearch\"", "\"RecapSampleSearchOpen\"", "\"RecapSampleOpenDay\"",
            "\"RecapSampleData\"", "\"RecapImportScreen\"", "\"RecapSampleTranscribing\"", "\"RecapSampleOpen\"", "\"RecapImportBench\"",
            // DEBUG-only screen-tour launch argument for the First Recap wand (#397).
            "\"RecapWandFixture\"",
            // RING2 caches this pendant's firmware to select its transport protocol after relaunch.
            #""capture.firmware.\(device)""#, #""capture.firmware.\(id)""#,
            #""capture.lastSync.\(id)""#, #""capture.lastSync.\(device)""#,
            #""capture.frames.\(key)""#, #""capture.gaps.\(key)""#, #""capture.longest.\(key)""#,
            "\"firmware.check\"", "\"firmware.pending\"", "\"FW1State\"", #""mirror.\($0.accountID)""#, #""mirror.\(session.accountID)""#,
            #""capture.frames.\(self.dayKey)""#, #""capture.gaps.\(dayKey)""#, #""capture.longest.\(dayKey)""#
        ]
        let expressions = try NSRegularExpression(pattern: #"forKey:\s*("(?:\\.|[^"\\])*"|[A-Za-z.]+)"#)
        for tree in ["App", "Core"] {
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent(tree), includingPropertiesForKeys: nil))
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                let rootPath = root.standardizedFileURL.path
                let filePath = url.standardizedFileURL.path
                let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
                let relative = filePath.hasPrefix(prefix) ? String(filePath.dropFirst(prefix.count)) : filePath
                let source = try String(contentsOf: url)
                // The same device-local sidebar key now belongs to every split, through one wrapper.
                let accountStorageSource = relative == "App/Recaps/ToggleOnlySplitView.swift"
                    ? source.replacingOccurrences(of: "@AppStorage(\"recaps.sidebarShown\")", with: "") : source
                let lockScreenCard = relative == "App/Settings/LockScreenCardSection.swift"
                    && source.components(separatedBy: "@AppStorage").count == 2
                    && source.contains("@AppStorage(RecordingActivityController.enabledKey)")
                XCTAssertFalse(accountStorageSource.contains("@AppStorage") && relative != "App/Capture/MicDiagnosticsView.swift" && !lockScreenCard,
                               "Account preferences must use AccountSettings: \(relative)")
                guard source.contains("UserDefaults"), relative != "Core/Storage/AccountSettings.swift" else { continue }
                XCTAssertTrue(allowedFiles.contains(relative), "New defaults consumer must use AccountSettings: \(relative)")
                // EveningRecap has both stores. Check only the local prompt writes/reads there.
                let localSource = relative == "App/Notifications/EveningRecap.swift"
                    ? source.split(separator: "\n").filter { $0.contains("permissions.") }.joined(separator: "\n") : source
                for match in expressions.matches(in: localSource, range: NSRange(localSource.startIndex..., in: localSource)) {
                    let expression = (localSource as NSString).substring(with: match.range(at: 1))
                    // SCH deliberately stores phone-local recording rules and their pause-controller state in defaults.
                    // Limit these new expressions to that consumer, and pin their concrete keys below.
                    let micExpression = relative == "App/Capture/MicMonitor.swift"
                        && ["preference", "MicGain.preference", "id"].contains(expression)
                    let balanceExpression = relative == "App/Settings/OpenRouterBalance.swift"
                        && [#""spending.balance.cached""#, #""spending.balance.below""#, "Self.attemptKey", #""spending.balance.warning""#].contains(expression)
                    let contextExpression = relative == "App/Capture/BoundaryPlaceSource.swift"
                        && ["Self.enabledSinceKey", "Self.ownerTurnedOffKey"].contains(expression)
                    // `.pendantCharging` (#370), `.pendantConnected` (#642) and a batched signal's `change.key` (#819) are keys
                    // of the controller's in-memory `state.signals`, not defaults keys.
                    let schExpression = relative == "Core/Capture/RecordingRuleController.swift"
                        && ["Self.key", "Self.legacyKey", "Self.stateKey", ".pendantCharging", ".pendantConnected", "change.key"].contains(expression)
                    // #370: the pendant haptic switches are read from AccountSettings (`settings`), pinned below. Which
                    // low-battery buzzes this phone already gave this pendant is a per-device latch, kept in defaults.
                    let hapticExpression = relative == "App/Capture/CaptureSession.swift" && ["enabledKey", "lowBatteryHapticKey"].contains(expression)
                    // CC2: when this phone's link to its pendant dropped, kept per device across process death.
                    // #837: a Battery Saver rest's reconnect time belongs to this phone's link to its pendant, kept per
                    // device across process death. #939: a pendant loss warning found in the last hour is this phone's
                    // view of its pendant's ring, kept per device so a relaunch shows it again. #979: how far a pendant's
                    // stale clock (restarted away from this phone) stamped its stored audio, kept per device.
                    let disconnectExpression = relative == "App/Capture/CaptureSession.swift"
                        && ["Self.disconnectPreferenceKey", "restPreference", "Self.restPreference", "Self.lossWarningKey",
                            "Self.staleClockPreferenceKey"].contains(expression)
                    // #332: a restore the owner started on this phone, kept outside the account database the restore replaces,
                    // so a kill mid-restore starts it again by itself.
                    let restoreExpression = relative == "App/Accounts/AccountCoordinator.swift"
                        && expression == "Self.restoreRequestedKey"
                    // Cloud stage 1 (#421): the per-device server keys pinned below. `ServerProcessingMode.settingKey` is
                    // an AccountSettings read (the engine's and VoiceprintSync's), and so is VoiceprintSync's
                    // `ServerProcessingMode.onDeviceOnlyKey` (pinned below); the engine's `id` is a dictionary key.
                    let serverExpression = (relative == "Core/ServerProcessing/ServerJobPoller.swift"
                            && ["cursorKey", "Self.cursorKey"].contains(expression))
                        || (relative == "Core/ServerProcessing/ServerProcessingEngine.swift"
                            && ["requestKey", "uploadKey", "Self.availableKey", "Self.readyKey", "probeAtKey", "probeCountKey",
                                "ServerProcessingMode.settingKey", "id"].contains(expression))
                        || (relative == "Core/ServerProcessing/AudioKeeping.swift" && expression == "lastPassKey")
                        || (relative == "Core/ServerProcessing/FootnotePeople.swift" && ["sentKey", "lastPassKey"].contains(expression))
                        || (relative == "Core/ServerProcessing/VoiceprintSync.swift"
                            && [#""voiceprints.\(account)""#, "receiptKey", "Self.onServerKey", "ServerProcessingMode.settingKey",
                                "ServerProcessingMode.onDeviceOnlyKey"].contains(expression))
                    let chargingExpression = relative == "App/Capture/ChargingSight.swift"
                        && ["pausesKey", "spansKey"].contains(expression)
                    // #674: the Lock Screen card switch belongs to this phone, since a Live Activity shows only on the
                    // phone it runs on. Settings › Notifications › Lock Screen Card writes it through @AppStorage.
                    let lockScreenExpression = relative == "App/LockScreen/RecordingActivityController.swift"
                        && expression == "Self.enabledKey"
                    let firstRecapFixture = relative == "Core/Recaps/ConversationGrouping.swift"
                        && expression == #""RecapSampleFirstRecaps""#
                    let retryHistory = relative == "App/Performance/HeatTelemetry.swift" && expression == "Self.retryHistoryKey"
                    XCTAssertTrue(allowedExpressions.contains(expression) || schExpression || balanceExpression || micExpression || contextExpression
                        || disconnectExpression || restoreExpression || hapticExpression || serverExpression || chargingExpression
                        || lockScreenExpression || firstRecapFixture || retryHistory,
                        "New defaults key must use AccountSettings: \(relative): \(expression)")
                }
                if relative == "App/Performance/HeatTelemetry.swift" {
                    XCTAssertTrue(source.contains(#"static let retryHistoryKey = "diagnostics.backgroundRetryReported""#))
                }
                if relative == "Core/ServerProcessing/FootnotePeople.swift" {
                    XCTAssertTrue(source.contains(#""footnotePeople.lastPass." + account"#))
                    XCTAssertTrue(source.contains(#""footnotePeople.sent." + account"#))
                }
                if relative == "Core/ServerProcessing/AudioKeeping.swift" {
                    XCTAssertTrue(source.contains(#"static let lastPassKey = "audioKeeping.lastPass""#))
                }
                if relative == "App/LockScreen/RecordingActivityController.swift" {
                    XCTAssertTrue(source.contains(#"static let enabledKey = "lockScreen.card.enabled""#))
                }
                if relative == "App/Capture/CaptureSession.swift" {
                    XCTAssertTrue(source.contains(#"func disconnectPreferenceKey(_ id: UUID) -> String { "capture.disconnectTime.\(id)" }"#))
                    XCTAssertTrue(source.contains("private let settings: AccountSettings"))
                    XCTAssertTrue(source.contains("let stored = settings.object(forKey: enabledKey)"), "the haptic switches read AccountSettings")
                    XCTAssertEqual(source.components(separatedBy: "forKey: enabledKey").count, 2, "enabledKey is read in one place, from AccountSettings")
                    XCTAssertTrue(source.contains(#"func lowBatteryHapticKey(_ identifier: UUID) -> String { "pendant.lowBatteryHaptic.\(identifier.uuidString)" }"#))
                    XCTAssertTrue(source.contains(#"static func lossWarningKey(_ device: UUID) -> String { "capture.lossWarning.\(device)" }"#))
                    XCTAssertTrue(source.contains(#"static func staleClockPreferenceKey(_ id: UUID) -> String { "capture.staleClockThrough.\(id)" }"#))
                    XCTAssertTrue(source.contains(#"static func timeSyncPreferenceKey(_ id: UUID) -> String { "capture.timeSyncAt.\(id)" }"#))
                }
                if relative == "Core/Capture/RecordingRuleController.swift" {
                    XCTAssertTrue(source.contains("state.signals.removeValue(forKey: .pendantCharging)"))
                }
                if relative == "App/Capture/ChargingSight.swift" {
                    XCTAssertTrue(source.contains(#"static let pausesKey = "capture.chargingRulePauses""#))
                    XCTAssertTrue(source.contains(#"static let spansKey = "capture.chargingSeen""#))
                    // #819: the pendant-battery sight is the same per-device record under its own pinned keys.
                    XCTAssertTrue(source.contains(#"static let batteryPausesKey = "capture.batteryRulePauses""#))
                    XCTAssertTrue(source.contains(#"static let batterySpansKey = "capture.batterySeen""#))
                }
                if relative == "App/Capture/MicMonitor.swift" {
                    XCTAssertTrue(source.contains(#"static let preference = "capture.micGain""#))
                    XCTAssertTrue(source.contains(#"static let preference = "capture.pendantLight""#))
                }
                if relative == "Core/Capture/RecordingRuleController.swift" {
                    XCTAssertTrue(source.contains(#"static let key = "recording.rules.v2""#))
                    XCTAssertTrue(source.contains(#"static let legacyKey = "recording.rules""#))
                    XCTAssertTrue(source.contains(#"static let stateKey = "recording.rules.state""#))
                }
                if relative == "App/Capture/CaptureSession.swift" { XCTAssertTrue(source.contains("let key = \"capture.restorationIdentifier\"")) }
                if relative == "Core/ServerProcessing/ServerJobPoller.swift" {
                    XCTAssertTrue(source.contains(#"static func cursorKey(_ account: String) -> String { "serverProcessing.jobCursor." + account }"#))
                }
                if relative == "Core/ServerProcessing/ServerProcessingEngine.swift" {
                    XCTAssertTrue(source.contains(#"private var requestKey: String { "serverProcessing.unreachableSince." + account }"#))
                    XCTAssertTrue(source.contains(#"private var uploadKey: String { "serverProcessing.uploadUnavailableSince." + account }"#))
                    XCTAssertTrue(source.contains(#"static func availableKey(_ account: String) -> String { "serverProcessing.available." + account }"#))
                    XCTAssertTrue(source.contains(#"static func readyKey(_ account: String) -> String { "serverProcessing.ready." + account }"#))
                    XCTAssertTrue(source.contains(#"private func probeAtKey(_ account: String) -> String { "serverProcessing.uploadProbeAt." + account }"#))
                    XCTAssertTrue(source.contains(#"private func probeCountKey(_ account: String) -> String { "serverProcessing.uploadProbes." + account }"#))
                    // The setting itself is read from the account database, never from defaults.
                    XCTAssertTrue(source.contains("try database.queue.read { try AccountSettings.object($0, forKey: ServerProcessingMode.settingKey) as? String }"))
                    XCTAssertTrue(source.contains("try AccountSettings.object(db, forKey: ServerProcessingMode.settingKey) as? String"))
                    // The engine's bare `key` (allowed above for other files) is only these two device keys.
                    XCTAssertEqual(source.components(separatedBy: "let key = ").count, 3)
                    XCTAssertTrue(source.contains("let key = Self.availableKey(account.accountID)"))
                    XCTAssertTrue(source.contains("let key = Self.requeueKey(account, library, row.segment)"))
                    XCTAssertTrue(source.contains(#"private static let requeuePrefix = "serverProcessing.lastRequeue.""#))
                    XCTAssertTrue(source.contains(#"requeuePrefix + "\(account).\(library).\(segment)""#))
                }
                if relative == "Core/ServerProcessing/VoiceprintSync.swift" {
                    XCTAssertTrue(source.contains(#"private var receiptKey: String? { loadedAccount.map { "voiceprints.\($0)" } }"#))
                    XCTAssertTrue(source.contains(#"nonisolated static func onServerKey(_ account: String) -> String { "voiceprints.onServer.\(account)" }"#))
                    XCTAssertTrue(source.contains("AccountSettings.standard.string(forKey: ServerProcessingMode.settingKey)"))
                    XCTAssertTrue(source.contains("AccountSettings.standard.bool(forKey: ServerProcessingMode.onDeviceOnlyKey)"))
                    XCTAssertEqual(source.components(separatedBy: "forKey: ServerProcessingMode.onDeviceOnlyKey").count, 2,
                                   "On-Device Only is read in one place, from AccountSettings")
                }
            }
        }
    }
}
