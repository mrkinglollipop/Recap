import XCTest
@testable import Recap

/// Settings redo, part 1: what each root row reports for a given state. States and tones only, never wording.
@MainActor final class SettingsRootStateTests: XCTestCase {
    private let now: Int64 = 1_794_325_200_000
    private func backup(_ status: StoreStatus = .ready, last: Int64? = nil, busy: Bool = false, recode: Bool = false) -> SettingsAccountStatus.Backup {
        SettingsAccountStatus.Backup(status: status, lastSnapshot: last, backingUp: busy, recodeNeeded: recode)
    }

    // MARK: Account card

    func testAccountCardShowsTheBackupStateNotALabel() {
        let recent = SettingsAccountStatus.make(signedIn: true, step: .ready, backup: backup(last: now - 60_000), now: now)
        XCTAssertEqual(recent, .backedUp(at: now - 60_000))
        XCTAssertEqual(recent.tone, .good)
        let old = SettingsAccountStatus.make(signedIn: true, step: .ready, backup: backup(last: now - SnapshotBackup.day - 1), now: now)
        XCTAssertEqual(old, .backupOld(at: now - SnapshotBackup.day - 1))
        XCTAssertEqual(old.tone, .attention, "A snapshot over a day old is the same warning Account & Backup shows")
        let never = SettingsAccountStatus.make(signedIn: true, step: .ready, backup: backup(), now: now)
        XCTAssertEqual(never, .notBackedUp)
        XCTAssertEqual(never.tone, .attention)
    }

    func testAccountCardPutsTheMostUrgentStateFirst() {
        XCTAssertEqual(SettingsAccountStatus.make(signedIn: false, step: .signIn, backup: backup(.unreachable), now: now), .signedOut)
        XCTAssertEqual(SettingsAccountStatus.make(signedIn: true, step: .recoveryCode, backup: backup(.unreachable, recode: true), now: now),
                       .finishSetup(.recoveryCode), "Unfinished setup wins over a paused backup")
        XCTAssertEqual(SettingsAccountStatus.make(signedIn: true, step: .ready, backup: backup(.notWriter, last: now, recode: true), now: now),
                       .backupPaused(.notWriter), "A paused backup wins over a recovery-code prompt and a recent snapshot")
        XCTAssertEqual(SettingsAccountStatus.make(signedIn: true, step: .ready, backup: backup(last: now, busy: true, recode: true), now: now),
                       .newRecoveryCode)
        XCTAssertEqual(SettingsAccountStatus.make(signedIn: true, step: .ready, backup: backup(last: now, busy: true), now: now), .backingUp)
        XCTAssertEqual(SettingsAccountStatus.make(signedIn: true, step: .ready, backup: nil, now: now), .backupUnavailable)
    }

    func testEveryAccountStateOtherThanHealthyOrInProgressAsksForAttention() {
        let states: [SettingsAccountStatus] = [.finishSetup(.restoreRequired), .backupPaused(.full), .backupPaused(.keyUnavailable),
                                               .newRecoveryCode, .notBackedUp, .backupOld(at: now), .backupUnavailable]
        for state in states { XCTAssertEqual(state.tone, .attention, "\(state)") }
        XCTAssertNotEqual(SettingsAccountStatus.signedOut.tone, .attention)
        XCTAssertNotEqual(SettingsAccountStatus.backingUp.tone, .attention)
        XCTAssertNotNil(SettingsAccountStatus.backupPaused(.unreachable).detail, "VoiceOver hears why backup paused")
        XCTAssertNil(SettingsAccountStatus.backedUp(at: now).detail)
    }

    func testAccountNameNeverFallsBackToAScreenLabel() {
        XCTAssertEqual(SettingsRootValues.accountName(" Casey "), "Casey")
        XCTAssertNil(SettingsRootValues.accountName(""))
        XCTAssertNil(SettingsRootValues.accountName("   "))
        XCTAssertNil(SettingsRootValues.accountName(nil))
    }

    // MARK: Pendant

    private func pendant(state: String = "Capturing", connected: Bool = true, paired: Bool = true, battery: UInt8? = 82,
                         lastPacket: UInt64? = nil, warning: String? = nil, pause: CapturePauseStatus? = .recording,
                         updating: Bool = false, firmware: FirmwareUpdateState = .idle) -> PendantStatusModel {
        PendantStatusModel(state: state, connected: connected, battery: battery, lastPacket: lastPacket, storageStatus: "Up to date",
                           warning: warning, pause: pause, pauseLength: .oneHour, pauseOutcome: nil, now: UInt64(now),
                           paired: paired, updating: updating, firmwareState: firmware)
    }

    func testPendantRowFollowsTheSheetsOrderOfStates() {
        XCTAssertEqual(SettingsPendantSummary.make(pendant(), lastSync: nil).status, .recording)
        XCTAssertEqual(SettingsPendantSummary.make(pendant(state: "Connected"), lastSync: nil).status, .connected)
        XCTAssertEqual(SettingsPendantSummary.make(pendant(pause: .pausedUntil(UInt64(now) + 600_000)), lastSync: nil).status, .paused)
        XCTAssertEqual(SettingsPendantSummary.make(pendant(pause: .pausedUntilResumed, updating: true), lastSync: nil).status, .updating,
                       "Updating wins over paused, as on the Pendant sheet")
        XCTAssertEqual(SettingsPendantSummary.make(pendant(connected: false, paired: false), lastSync: nil).status, .notPaired,
                       "A pendant that was never paired is not called disconnected")
        XCTAssertEqual(SettingsPendantSummary.make(pendant(state: "Bluetooth unavailable", connected: false), lastSync: nil).status, .bluetoothOff)
        XCTAssertEqual(SettingsPendantSummary.make(pendant(connected: false), lastSync: nil).status, .disconnected)
        let warned = SettingsPendantSummary.make(pendant(warning: "Live storage failed: disk full"), lastSync: nil)
        XCTAssertEqual(warned.status, .attention)
        XCTAssertEqual(warned.tone, .attention)
        XCTAssertNotNil(warned.detail)
    }

    func testChargingPauseUsesSameWordingAsHomeAndHero() {
        let summary = SettingsPendantSummary(status: .paused, battery: 64, charging: true, lastSync: nil,
                                             lastSeen: nil, updateAvailable: false, detail: "Pendant charging")
        XCTAssertEqual(summary.text(now: Date(timeIntervalSince1970: 0)), "Paused while charging")
        XCTAssertEqual(HomeStatusWording.transcription(status: "Paused · Pendant charging", busy: false, seconds: nil),
                       "Paused while charging")
    }

    func testPendantRowShowsBatteryAndLastSeenOnlyWhenTheyAreCurrent() {
        let live = SettingsPendantSummary.make(pendant(lastPacket: UInt64(now) - 1_000), lastSync: UInt64(now) - 120_000)
        XCTAssertEqual(live.battery, 82)
        XCTAssertEqual(live.lastSync, UInt64(now) - 120_000)
        XCTAssertNil(live.lastSeen)
        XCTAssertTrue(live.showsRecordingDot)
        let offline = SettingsPendantSummary.make(pendant(connected: false, lastPacket: UInt64(now) - 600_000), lastSync: UInt64(now) - 900_000)
        XCTAssertNil(offline.battery, "An old reading is not the battery now")
        XCTAssertEqual(offline.lastSeen, UInt64(now) - 600_000)
        XCTAssertFalse(offline.showsRecordingDot)
        let unpaired = SettingsPendantSummary.make(pendant(connected: false, paired: false, lastPacket: UInt64(now)), lastSync: UInt64(now))
        XCTAssertNil(unpaired.lastSync)
        XCTAssertNil(unpaired.lastSeen)
        XCTAssertFalse(SettingsPendantSummary.make(pendant(state: "Connected"), lastSync: nil).showsRecordingDot,
                       "Red is only for recording")
    }

    func testPendantRowFlagsAWaitingUpdate() {
        XCTAssertTrue(SettingsPendantSummary.make(pendant(firmware: .available("3.0.24")), lastSync: nil).updateAvailable)
        XCTAssertFalse(SettingsPendantSummary.make(pendant(firmware: .upToDate("3.0.24")), lastSync: nil).updateAvailable)
        XCTAssertFalse(SettingsPendantSummary.make(pendant(connected: false, paired: false, firmware: .available("3.0.24")), lastSync: nil).updateAvailable)
    }

    func testRelativeAgeNeverGoesNegative() {
        let date = Date(timeIntervalSince1970: Double(now) / 1000)
        XCTAssertEqual(SettingsAge.text(milliseconds: UInt64(now) + 5_000, now: date), SettingsAge.text(milliseconds: UInt64(now), now: date))
    }

    // MARK: Transcription

    func testTranscriptionRowReportsTheRouteInUseNotTheChoice() {
        let cloud = TranscriberRoute(engine: .cloud(model: "x-ai/grok-stt-2.0"), wantedRank: 30, reason: nil, line: "")
        XCTAssertEqual(SettingsTranscriptionStatus.make(route: cloud, onDeviceOnly: false), .cloud)
        // Cloud chosen with no key: the route keeps Cloud as its engine but this iPhone transcribes.
        let noKey = TranscriberRoute.resolve(choice: .cloud, onDeviceOnly: false, hasNetwork: true, hasKey: false, parakeetCached: true,
                                             appleFallback: false, cloudFailure: nil, model: "m", modelName: "M")
        let status = SettingsTranscriptionStatus.make(route: noKey, onDeviceOnly: false)
        XCTAssertNotEqual(status, .cloud)
        XCTAssertEqual(status.tone, .attention)
        XCTAssertNotNil(status.detail)
        let offline = TranscriberRoute.resolve(choice: .cloud, onDeviceOnly: false, hasNetwork: false, hasKey: true, parakeetCached: true,
                                               appleFallback: false, cloudFailure: nil, model: "m", modelName: "M")
        XCTAssertEqual(SettingsTranscriptionStatus.make(route: offline, onDeviceOnly: false).tone, .attention)
        let phone = TranscriberRoute.resolve(choice: .parakeet, onDeviceOnly: false, hasNetwork: true, hasKey: true, parakeetCached: true,
                                             appleFallback: false, cloudFailure: nil, model: "m", modelName: "M")
        XCTAssertEqual(SettingsTranscriptionStatus.make(route: phone, onDeviceOnly: false), .onPhone)
        // On-Device Only is the owner's choice, not a fault.
        let local = TranscriberRoute.resolve(choice: .cloud, onDeviceOnly: true, hasNetwork: true, hasKey: true, parakeetCached: true,
                                             appleFallback: false, cloudFailure: nil, model: "m", modelName: "M")
        XCTAssertEqual(SettingsTranscriptionStatus.make(route: local, onDeviceOnly: true), .onPhone)
    }

    // MARK: Spending, rules, follow-ups, templates, family

    func testSpendingMeterAgainstTheMonthlyLimit() throws {
        let unlimited = SettingsSpendSummary(spentMicroUSD: 18_400_000, thresholdMicroUSD: SpendThreshold.noLimit)
        XCTAssertNil(unlimited.fraction)
        XCTAssertEqual(unlimited.tone, .normal)
        let low = SettingsSpendSummary(spentMicroUSD: 18_400_000, thresholdMicroUSD: 50_000_000)
        let fraction = try XCTUnwrap(low.fraction)
        XCTAssertEqual(fraction, 0.368, accuracy: 0.0001)
        XCTAssertEqual(low.tone, .normal)
        XCTAssertEqual(SettingsSpendSummary(spentMicroUSD: 40_000_000, thresholdMicroUSD: 50_000_000).tone, .attention, "Orange from 80%")
        let over = SettingsSpendSummary(spentMicroUSD: 70_000_000, thresholdMicroUSD: 50_000_000)
        XCTAssertEqual(over.fraction, 1)
        XCTAssertEqual(over.tone, .attention)
    }

    func testRecordingRulesCountsOnlyRulesThatAreOn() {
        XCTAssertEqual(SettingsRootValues.rules(total: 0, enabled: 0), .empty)
        XCTAssertEqual(SettingsRootValues.rules(total: 4, enabled: 0), .off)
        XCTAssertEqual(SettingsRootValues.rules(total: 4, enabled: 3), .on(3))
    }

    func testFollowUpsNamesTheListOnlyWhenOneIsChosen() {
        XCTAssertEqual(SettingsRootValues.followUps(listID: "", listTitle: "None"), .off)
        XCTAssertEqual(SettingsRootValues.followUps(listID: nil, listTitle: "Inbox"), .off)
        XCTAssertEqual(SettingsRootValues.followUps(listID: "abc", listTitle: "Inbox"), .reminders(list: "Inbox"))
        XCTAssertEqual(SettingsRootValues.followUps(listID: "abc", listTitle: "None"), .reminders(list: nil))
        XCTAssertEqual(SettingsRootValues.followUps(listID: "abc", listTitle: nil), .reminders(list: nil))
    }

    func testTemplatesCountsOnlyTheOwnersTemplates() {
        let templates = [RecapTemplate(uid: "a", name: "Conversation", outline: "", role: .conversation),
                         RecapTemplate(uid: "b", name: "Nightly", outline: "", role: .day),
                         RecapTemplate(uid: "c", name: "Studio Notes", outline: "", role: nil)]
        XCTAssertEqual(SettingsRootValues.customTemplates(templates), 1)
        XCTAssertEqual(SettingsRootValues.customTemplates(Array(templates.prefix(2))), 0)
    }

    func testFamilyWaitsForItsListBeforeSayingAnything() {
        XCTAssertNil(SettingsRootValues.familyText(members: 0, loaded: false))
        XCTAssertNotNil(SettingsRootValues.familyText(members: 0, loaded: true))
        XCTAssertNotEqual(SettingsRootValues.familyText(members: 1, loaded: true), SettingsRootValues.familyText(members: 2, loaded: true))
    }

    // MARK: Sources

    private func sources(calendar: Bool = false, calendarAccess: CalendarAccessState = .granted,
                         contacts: Bool = false, contactsAccess: CalendarAccessState = .granted,
                         photos: Bool = false, photosAccess: CalendarAccessState = .granted,
                         places: Bool = false, motion: Bool = false, sleep: Bool = false, health: Bool = true) -> SettingsSourcesState {
        SettingsSourcesState.make(calendarEnabled: calendar, calendarAccess: calendarAccess, contactsEnabled: contacts,
                                  contactsAccess: contactsAccess, photosShown: photos, photosAccess: photosAccess,
                                  placesOptedIn: places, motionEnabled: motion, sleepEnabled: sleep, healthAvailable: health)
    }

    func testSourcesCountsEverySourceThatIsOn() {
        XCTAssertEqual(sources().onCount, 0)
        let all = sources(calendar: true, contacts: true, photos: true, places: true, motion: true, sleep: true)
        XCTAssertEqual(all.onCount, 6)
        XCTAssertNotEqual(all.text, sources().text)
        XCTAssertNotEqual(sources(calendar: true).text, sources(calendar: true, places: true).text)
    }

    func testSourcesCountsASwitchOnlyWhenItsScreenShowsItOn() {
        // A stored "on" that iOS blocks shows off on Sources (each section's isOn), so the root must not count it.
        for blocked in [CalendarAccessState.denied, .notDetermined] {
            XCTAssertEqual(sources(calendar: true, calendarAccess: blocked).onCount, 0)
            XCTAssertEqual(sources(contacts: true, contactsAccess: blocked).onCount, 0)
            XCTAssertEqual(sources(photos: true, photosAccess: blocked).onCount, 0)
        }
        XCTAssertEqual(sources(sleep: true, health: false).onCount, 0, "Health is hidden where it does not exist")
        XCTAssertEqual(sources(sleep: true, health: true).onCount, 1)
    }

    // MARK: Search

    func testHostedSearchKeepsAccountAndUsageWithoutOrdinaryAccountFeatures() {
        let entries = SettingsSearchEntry.all(family: true, hosted: true, hostedOnly: true)
        XCTAssertEqual(entries.first { $0.page == .accountBackup }?.title, "Account")
        XCTAssertTrue(entries.contains { $0.page == .hostedUsage })
        XCTAssertFalse(entries.contains { $0.page == .family || $0.page == .recapInClaude })
        XCTAssertFalse(entries.contains { $0.matches("backup") || $0.matches("recovery code") })
    }

    func testSearchFindsRowsByTitleAndByWhatTheyHold() {
        let entries = SettingsSearchEntry.all(family: true)
        XCTAssertEqual(Set(entries.map(\.page)).count, entries.count, "One result per page")
        func pages(_ query: String) -> Set<SettingsPage> { Set(entries.filter { $0.matches(query) }.map(\.page)) }
        XCTAssertTrue(pages("battery").contains(.pendant))
        XCTAssertTrue(pages("opus").contains(.ai))
        XCTAssertTrue(pages("money").contains(.spending))
        XCTAssertTrue(pages("Transcription").contains(.transcription))
        // Settings redo, part 2: the moved switches are found under their new home.
        for query in ["calendar", "contacts", "photos", "places", "motion", "sleep"] {
            XCTAssertTrue(pages(query).contains(.sources), query)
        }
        XCTAssertFalse(pages("places").contains(.privacy), "Places left Privacy & Data")
        XCTAssertTrue(pages("name").contains(.accountBackup), "Your Name lives with the account")
        XCTAssertTrue(pages("share a copy").contains(.privacy))
        XCTAssertTrue(pages("switch automatically").contains(.ai))
        XCTAssertTrue(pages("record to pendant first").contains(.pendant))
        XCTAssertTrue(pages("battery saver").contains(.pendant))
        // Imports has no root row (Home's menu), but searching Settings still finds it.
        XCTAssertEqual(pages("import"), [.imports], "Searching for import opens Imports")
        XCTAssertTrue(pages("Transcript").contains(.imports))
        XCTAssertTrue(pages("   ").isEmpty)
        XCTAssertFalse(SettingsSearchEntry.all(family: false).contains { $0.page == .family }, "Family is searchable only when it is shown")
        // Every first-level page on the root can be found by its own title.
        for entry in entries { XCTAssertTrue(entry.matches(entry.title), entry.title) }
    }
}
