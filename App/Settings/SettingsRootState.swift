import Foundation

/// Settings redo, part 1: what each root row says, as plain values. The views in `SettingsRootRows.swift` read
/// the live objects and pass their state in here, so the rules are testable without a session, an archive or a window.
/// Nothing here changes how that state is produced.
enum SettingsTone: Equatable {
    case normal
    /// Working as it should (a backup today). Green glyph only; text stays secondary.
    case good
    /// Something needs the owner (backup paused, setup unfinished, a route that fell back). Orange.
    case attention
}

/// The account card's second line: the backup state, most important first.
enum SettingsAccountStatus: Equatable {
    case signedOut
    case hostedAccount(signedIn: Bool)
    case finishSetup(AccountSetupStep)
    case backupPaused(StoreStatus)
    case newRecoveryCode
    case backingUp
    case notBackedUp
    case backedUp(at: Int64)
    /// The last verified snapshot is more than a day old.
    case backupOld(at: Int64)
    /// Signed in, but this build has no backup runtime.
    case backupUnavailable

    struct Backup: Equatable {
        var status: StoreStatus
        var lastSnapshot: Int64?
        var backingUp = false
        var recodeNeeded = false
    }

    /// `backup` is nil when the account has no backup runtime. `now` is wall-clock milliseconds.
    static func make(signedIn: Bool, step: AccountSetupStep, backup: Backup?, now: Int64, hosted: Bool = false) -> SettingsAccountStatus {
        if hosted, !signedIn || step == .ready { return .hostedAccount(signedIn: signedIn) }
        guard signedIn else { return .signedOut }
        if step != .ready { return .finishSetup(step) }
        guard let backup else { return .backupUnavailable }
        if backup.status != .ready { return .backupPaused(backup.status) }
        if backup.recodeNeeded { return .newRecoveryCode }
        if backup.backingUp { return .backingUp }
        guard let last = backup.lastSnapshot else { return .notBackedUp }
        // The same one-day rule as Account & Backup's "Last snapshot is over a day old" warning.
        return now - last > SnapshotBackup.day ? .backupOld(at: last) : .backedUp(at: last)
    }

    var tone: SettingsTone {
        switch self {
        case .backedUp: return .good
        case .signedOut, .backingUp, .hostedAccount: return .normal
        case .finishSetup, .backupPaused, .newRecoveryCode, .notBackedUp, .backupOld, .backupUnavailable: return .attention
        }
    }

    @MainActor func text(now: Date = Date(), calendar: Calendar = .current) -> String {
        switch self {
        case .signedOut: return "Back up your history"
        case .hostedAccount(let signedIn): return signedIn ? "Signed In" : "Sign in to Recap Cloud"
        // Use the same title case and step names as Account & Backup.
        case .finishSetup(let step):
            switch step {
            case .keyAdoption, .recoveryCode: return "Save Your Recovery Code"
            case .restoreRequired: return "Restore Your History"
            case .signIn, .profileDetails, .ready: return "Finish Setting Up"
            }
        case .backupPaused(let status):
            switch status {
            case .keyUnavailable: return "Finish Setting Up Backup"
            case .proofRequired: return "Confirm Your Apple Account"
            case .signedOut: return "Sign In to Keep Backing Up"
            default: return "Backup Paused"
            }
        case .newRecoveryCode: return "New Recovery Code Needed"
        case .backingUp: return "Backing Up…"
        case .notBackedUp: return "Not Backed Up Yet"
        case .backedUp(let at): return "Backed up " + Self.when(at, now: now, calendar: calendar)
        case .backupOld(let at): return "Last backup " + Self.when(at, now: now, calendar: calendar)
        case .backupUnavailable: return "Backup Unavailable"
        }
    }

    /// The longer reason VoiceOver reads after the short line, when there is one.
    @MainActor var detail: String? {
        if case .backupPaused(let status) = self { return ArchiveRuntime.text(status: status) }
        return nil
    }

    /// "today at 9:41", "yesterday at 9:41", "Nov 12 at 9:41".
    static func when(_ milliseconds: Int64, now: Date, calendar: Calendar) -> String {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "today at " + time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday at " + time
        }
        return date.formatted(date: .abbreviated, time: .omitted) + " at " + time
    }
}

/// The pendant device row: state, last sync or last seen, battery and a waiting update.
struct SettingsPendantSummary: Equatable {
    enum Status: Equatable { case unavailable, notPaired, updating, paused, bluetoothOff, disconnected, attention, recording, connected }
    let status: Status
    /// Shown only while connected; an old reading is not the pendant's battery now.
    let battery: UInt8?
    let charging: Bool
    /// Wall-clock milliseconds of the last stored-audio sync; `lastSeen` is the last audio, kept only while not connected.
    let lastSync: UInt64?
    let lastSeen: UInt64?
    let updateAvailable: Bool
    /// The pause or warning words from the Pendant sheet's own model, so both say the same thing.
    let detail: String?

    /// No capture session on this iPhone (capture could not start).
    static let unavailable = SettingsPendantSummary(status: .unavailable, battery: nil, charging: false, lastSync: nil,
                                                    lastSeen: nil, updateAvailable: false, detail: nil)

    /// The same order as the Pendant sheet's title (`PendantStatusModel.title`): updating, paused, not paired,
    /// not connected, a warning, then recording.
    @MainActor static func make(_ model: PendantStatusModel, lastSync: UInt64?) -> SettingsPendantSummary {
        let status: Status
        var detail: String?
        if model.isUpdating { status = .updating }
        else if model.paused { status = .paused; detail = model.untilText() }
        else if !model.paired { status = .notPaired }
        else if !model.connected { status = model.state == "Bluetooth unavailable" ? .bluetoothOff : .disconnected }
        else if let warning = model.activeWarning { status = .attention; detail = warning.title }
        else { status = model.state == "Capturing" ? .recording : .connected }
        var available = false
        if case .available = model.firmwareState { available = true }
        return SettingsPendantSummary(status: status, battery: model.connected && model.paired ? model.battery : nil,
                                      charging: model.connected && model.charging == true,
                                      lastSync: model.paired ? lastSync : nil,
                                      lastSeen: !model.connected && model.paired ? model.lastPacket : nil,
                                      updateAvailable: available && model.paired, detail: detail)
    }

    var tone: SettingsTone {
        switch status {
        case .attention, .bluetoothOff: return .attention
        default: return .normal
        }
    }
    /// The red dot is only for recording (R176: red means recording or destructive).
    var showsRecordingDot: Bool { status == .recording }

    func text(now: Date) -> String {
        switch status {
        case .unavailable: return "Unavailable"
        case .notPaired: return "Not Paired"
        case .updating: return "Updating Firmware"
        case .paused:
            if detail == "Pendant charging" { return "Paused while charging" }
            return detail.map { "Paused · " + $0 } ?? "Paused"
        case .bluetoothOff: return "Bluetooth Is Off"
        case .disconnected:
            guard let lastSeen else { return "Not Connected" }
            return "Not Connected · last seen " + Self.clock(lastSeen, now: now)
        case .attention: return detail ?? "Needs Attention"
        case .recording: return "Recording" + syncSuffix(now: now)
        case .connected: return "Connected" + syncSuffix(now: now)
        }
    }
    private func syncSuffix(now: Date) -> String {
        lastSync.map { " · Synced " + SettingsAge.text(milliseconds: $0, now: now) } ?? ""
    }
    private static func clock(_ milliseconds: UInt64, now: Date) -> String {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        return Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }
}

enum SettingsAge {
    /// "just now", "4 min ago", "3 hr ago", then the date.
    static func text(milliseconds: UInt64, now: Date) -> String {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        let age = max(0, now.timeIntervalSince(date))
        if age < 60 { return "just now" }
        if age < 3600 { return "\(Int(age / 60)) min ago" }
        if age < 86400 { return "\(Int(age / 3600)) hr ago" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// The Transcription row: what transcribes new audio right now, not only what was chosen (audit: the root said
/// "Cloud" while the route ran on this iPhone for want of a key or network).
enum SettingsTranscriptionStatus: Equatable {
    case cloud
    case onPhone
    /// The chosen engine cannot run, so this iPhone transcribes; `reason` is the route's own words.
    case fellBack(reason: String)
    /// Cloud stage 1: the account's Recap server does the work; `waiting` when Server only waits for it.
    case recapServer(waiting: String?)

    /// `server`: the Recap server's Now line (`ServerProcessingWording.now`), nil when this iPhone does the work as today.
    static func make(route: TranscriberRoute, onDeviceOnly: Bool, server: ServerProcessingWording.Now? = nil) -> SettingsTranscriptionStatus {
        if let server, server.server { return .recapServer(waiting: server.attention ? server.text : nil) }
        if let server { return .fellBack(reason: server.text) }
        if let reason = route.reason, !onDeviceOnly { return .fellBack(reason: route.failureWords == nil ? reason : route.line) }
        if case .cloud = route.engine, !onDeviceOnly { return .cloud }
        return .onPhone
    }
    var text: String {
        switch self {
        case .cloud: return "Cloud"
        case .recapServer: return "Recap server"
        case .onPhone, .fellBack: return "On iPhone"
        }
    }
    var tone: SettingsTone {
        switch self {
        case .fellBack, .recapServer(waiting: .some): return .attention
        case .cloud, .onPhone, .recapServer(waiting: .none): return .normal
        }
    }
    var detail: String? {
        switch self {
        case .fellBack(let reason): return reason
        case .recapServer(let waiting): return waiting
        case .cloud, .onPhone: return nil
        }
    }
}

/// Spending: the month's total, and how far it is into the monthly limit.
struct SettingsSpendSummary: Equatable {
    let spentMicroUSD: Int64
    /// 0...1 of the limit; nil with no limit.
    let fraction: Double?
    /// From 80% of the limit, the same threshold Spending uses for its own meter.
    let nearLimit: Bool

    init(spentMicroUSD: Int64, thresholdMicroUSD: Int64) {
        self.spentMicroUSD = spentMicroUSD
        if thresholdMicroUSD == SpendThreshold.noLimit || thresholdMicroUSD <= 0 {
            fraction = nil; nearLimit = false
        } else {
            fraction = min(1, max(0, Double(spentMicroUSD) / Double(thresholdMicroUSD)))
            nearLimit = spentMicroUSD >= thresholdMicroUSD / 10 * 8
        }
    }
    var text: String { SpendOverview.dollars(spentMicroUSD) }
    var tone: SettingsTone { nearLimit ? .attention : .normal }
}

/// The plain counts and names the other root rows show.
enum SettingsRootValues {
    enum Rules: Equatable { case empty, off, on(Int) }
    static func rules(total: Int, enabled: Int) -> Rules {
        total == 0 ? .empty : enabled == 0 ? .off : .on(enabled)
    }
    static func text(_ rules: Rules) -> String {
        switch rules {
        case .empty: return "None"
        case .off: return "Off"
        case .on(let count): return "\(count) On"
        }
    }

    /// Reminders (commitments sent there): off when nothing is sent, else the list's name (nil until one is known).
    enum FollowUps: Equatable { case off, reminders(list: String?) }
    static func followUps(listID: String?, listTitle: String?) -> FollowUps {
        guard let listID, !listID.isEmpty else { return .off }
        let title = listTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .reminders(list: title.flatMap { $0.isEmpty || $0 == "None" ? nil : $0 })
    }
    static func text(_ followUps: FollowUps) -> String {
        switch followUps {
        case .off: return "None"
        // The row is titled Reminders, so its value names only the list.
        case .reminders(let list): return list ?? "On"
        }
    }

    /// Templates: how many the owner made; the two built-in defaults always exist.
    static func customTemplates(_ templates: [RecapTemplate]) -> Int { templates.filter { $0.role == nil }.count }
    static func templatesText(custom: Int) -> String { custom == 0 ? "Built In" : "\(custom) Custom" }

    /// Family: nil until the member list has loaded once, so the row never claims "None" before it knows.
    static func familyText(members: Int, loaded: Bool) -> String? {
        guard loaded else { return nil }
        return members == 0 ? "None" : members == 1 ? "1 Person" : "\(members) People"
    }

    /// The account card's title: the profile name, never a screen label (audit: "Account & Backup" twice).
    static func accountName(_ displayName: String?) -> String? {
        let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }
}

/// Sources (Settings redo, part 2): what Recap may read. A source counts as on only when its own switch shows on,
/// which for the permission-backed ones also needs iOS to allow it (each section's `isOn` rule).
struct SettingsSourcesState: Equatable {
    var calendar = false
    var contacts = false
    var photos = false
    var places = false
    var motion = false
    var sleep = false

    static func make(calendarEnabled: Bool, calendarAccess: CalendarAccessState,
                     contactsEnabled: Bool, contactsAccess: CalendarAccessState,
                     photosShown: Bool, photosAccess: CalendarAccessState,
                     placesOptedIn: Bool, motionEnabled: Bool,
                     sleepEnabled: Bool, healthAvailable: Bool) -> SettingsSourcesState {
        SettingsSourcesState(calendar: calendarEnabled && calendarAccess == .granted,
                             contacts: contactsEnabled && contactsAccess == .granted,
                             photos: photosShown && photosAccess == .granted,
                             places: placesOptedIn, motion: motionEnabled,
                             // Health is hidden where it does not exist, so it cannot be on there.
                             sleep: sleepEnabled && healthAvailable)
    }

    var onCount: Int { [calendar, contacts, photos, places, motion, sleep].filter { $0 }.count }
    var text: String { onCount == 0 ? "Off" : "\(onCount) On" }
}
