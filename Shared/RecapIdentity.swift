import Foundation

/// Recap's identity, set once in Config/Recap.xcconfig and read here from Info.plist, so no Swift file names an
/// owner's ids. The bundle id is also the URL scheme, the Logger subsystem and the prefix of every background task,
/// background session and activity type, as it always was; only where the value comes from changed.
///
/// Built into the app, the RecapWidgets extension and the macOS RecapLogic framework. The app's Info.plist always
/// carries every key (project.yml's Info.plist step stops the build when one is unset). The placeholders below are
/// only reached where no Recap Info.plist exists, such as the macOS logic tests.
enum RecapIdentity {
    /// The app's bundle id, e.g. com.example.recap. Never the extension's own id.
    static let bundleID = value("RecapBundleID") ?? "com.example.recap"
    /// The App Group the app shares with RecapWidgets.
    static let appGroup = value("RecapAppGroup") ?? "group." + bundleID
    /// The CloudKit container.
    static let iCloudContainer = value("RecapICloudContainer") ?? "iCloud." + bundleID
    /// The custom URL scheme the app registers (Config/Info.plist, CFBundleURLTypes) and the server links to.
    static var urlScheme: String { bundleID }
    /// The subsystem every Logger uses.
    static var logSubsystem: String { bundleID }

    /// The owner's Recap account id (RECAP_OWNER_ACCOUNT_ID), or nil when none is configured.
    static let ownerAccountID = value("RecapOwnerAccountID")

    static var privacyPolicyURL: URL? { privacyPolicyURL(info: Bundle.main.infoDictionary ?? [:]) }
    static func privacyPolicyURL(info: [String: Any]) -> URL? {
        guard let raw = info["RecapPrivacyPolicyURL"] as? String,
              let parts = URLComponents(string: raw), parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    /// `bundleID + "." + suffix`: background task, session and activity identifiers.
    static func id(_ suffix: String) -> String { bundleID + "." + suffix }

    private static func value(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }
}
