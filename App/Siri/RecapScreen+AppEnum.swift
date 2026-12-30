import AppIntents

/// Screens that Siri can open. Every case has a real route: a tab, Unknown Voices, or a Settings page.
/// Opening a screen never changes anything. Delete Account only shows its own screen, where the app's confirmation applies.
enum RecapScreen: String, CaseIterable {
    case today, people, topics, files, unknownVoices
    case settings, accountBackup, pendant, recordingRules, sources, ai, transcription, spending, recapInClaude
    case followUps, templates, imports, notifications, privacy, about, improve, firmware
    case passkeys, devices, recoveryCode, deleteAccount

    /// The tab that hosts the screen: 0 Recaps, 1 People, 2 Topics, 3 Files.
    var tab: Int {
        switch self {
        case .people, .unknownVoices: 1
        case .topics: 2
        case .files: 3
        default: 0
        }
    }

    /// Recaps (tab 0) owns Settings, so it presents these.
    var opensSettings: Bool {
        switch self {
        case .today, .people, .topics, .files, .unknownVoices: false
        default: true
        }
    }

    /// The Settings page to land on. Plain Settings has none and shows the Settings list.
    var settingsPage: SettingsPage? {
        switch self {
        case .accountBackup: .accountBackup
        case .pendant: .pendant
        case .recordingRules: .recordingRules
        case .sources: .sources
        case .ai: .ai
        case .transcription: .transcription
        case .spending: .spending
        case .recapInClaude: .recapInClaude
        case .followUps: .followUps
        case .templates: .templates
        case .imports: .imports
        case .notifications: .notifications
        case .privacy: .privacy
        case .about: .about
        case .improve: .improve
        case .firmware: .firmware
        case .passkeys: .passkeys
        case .devices: .devices
        case .recoveryCode: .recoveryCode
        case .deleteAccount: .deleteAccount
        default: nil
        }
    }
}

extension RecapScreen: AppEnum {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Screen"
    static var caseDisplayRepresentations: [RecapScreen: DisplayRepresentation] = [
        .today: "Today",
        .people: "People",
        .topics: "Topics",
        .files: "Files",
        .unknownVoices: "Unknown Voices",
        .settings: "Settings",
        .accountBackup: "Account and Backup",
        .pendant: "Pendant",
        .recordingRules: "Routines",
        .sources: "Sources",
        .ai: "AI",
        .transcription: "Transcription",
        .spending: "Spending",
        .recapInClaude: "Recap in Claude",
        .followUps: "Follow-Ups Settings",
        .templates: "Templates",
        .imports: "Imports",
        .notifications: "Notifications",
        .privacy: "Privacy",
        .about: "About",
        .improve: "Improve",
        .firmware: "Pendant Firmware",
        .passkeys: "Passkeys",
        .devices: "Signed-In Devices",
        .recoveryCode: "Recovery Code",
        .deleteAccount: "Delete Account"
    ]
}
