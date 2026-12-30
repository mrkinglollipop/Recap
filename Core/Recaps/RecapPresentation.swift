import Foundation

/// Presentation-only state: capture ownership and packet clocks stay in CaptureSession.
struct PendantPresentation: Equatable {
    let text: String
    let accessibilityLabel: String
    let battery: UInt8?
    let recording: Bool

    static let unavailable = PendantPresentation(text: "Unavailable", accessibilityLabel: "Pendant, unavailable", battery: nil, recording: false)
    static let sample = PendantPresentation(text: "Sample", accessibilityLabel: "Pendant, sample", battery: nil, recording: false)

    /// Paused wins over Rec, Ready and Offline (decision 7); the battery still follows `connected`.
    /// SCH: `pauseReason` ("Paused: Home") replaces "paused" in the label when a recording rule paused.
    /// `recentWindow`: how fresh the last audio must be to read as Rec (longer when audio only arrives by storage sync).
    static func live(connected: Bool, secondsSinceLastAudio: TimeInterval?, battery: UInt8?, paused: Bool = false, paired: Bool = true,
                     pauseReason: String? = nil, recentWindow: TimeInterval = 3) -> PendantPresentation {
        guard paired else { return PendantPresentation(text: "Not paired", accessibilityLabel: "Pendant, not paired", battery: nil, recording: false) }
        if paused {
            let visibleBattery = connected ? battery : nil
            return PendantPresentation(text: "Paused", accessibilityLabel: "Pendant, \(pauseReason?.lowercasedFirst ?? "paused")\(visibleBattery.map { ", battery \($0) percent" } ?? "")",
                                       battery: visibleBattery, recording: false)
        }
        let recording = connected && secondsSinceLastAudio.map { $0 >= 0 && $0 < recentWindow } == true
        let state = recording ? "recording" : connected ? "connected" : "disconnected"
        let visibleBattery = connected ? battery : nil
        return PendantPresentation(text: recording ? "Rec" : connected ? "Ready" : "Offline",
            accessibilityLabel: "Pendant, \(state)\(visibleBattery.map { ", battery \($0) percent" } ?? "")",
            battery: visibleBattery, recording: recording)
    }
}

enum RecapUpdateWording {
    static func text(updatedAt: Date?, now: Date, sample: Bool = false, incomplete: Bool = false,
                     locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        if incomplete { return "Update incomplete" }
        if sample { return "Sample day" }
        guard let updatedAt else { return "Updating…" }
        let age = max(0, now.timeIntervalSince(updatedAt))
        if age < 60 { return "Updated just now" }
        if age < 3600 { return "Updated \(Int(age / 60)) min ago" }
        if age < 86400 { return "Updated \(Int(age / 3600)) hr ago" }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return "Updated \(formatter.string(from: updatedAt))"
    }
}

private extension String {
    /// "Paused: Home" reads "paused: Home" after "Pendant, ".
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
