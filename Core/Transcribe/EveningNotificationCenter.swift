import UserNotifications

/// The system boundary is injectable so permission and delivery tests never show a prompt.
protocol EveningNotificationCenter {
    func authorization() async -> UNAuthorizationStatus
    func requestAuthorization() async throws -> Bool
    func add(_ request: UNNotificationRequest) async throws
    func pendingRequests() async -> [UNNotificationRequest]
    func removePending(_ identifiers: [String])
}

struct SystemEveningNotificationCenter: EveningNotificationCenter {
    func authorization() async -> UNAuthorizationStatus { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
    func requestAuthorization() async throws -> Bool { try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    func add(_ request: UNNotificationRequest) async throws { try await UNUserNotificationCenter.current().add(request) }
    func pendingRequests() async -> [UNNotificationRequest] { await UNUserNotificationCenter.current().pendingNotificationRequests() }
    func removePending(_ identifiers: [String]) { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers) }
}

enum NotificationAuthorization {
    static func allowed(_ status: UNAuthorizationStatus) -> Bool {
        #if os(iOS)
        return status == .authorized || status == .provisional || status == .ephemeral
        #else
        return status == .authorized || status == .provisional
        #endif
    }
}
