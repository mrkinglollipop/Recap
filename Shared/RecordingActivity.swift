import ActivityKit
import Foundation

/// The Lock Screen card's data. Built into the app and the RecapWidgets extension, so it holds plain values only.
/// R94: capture status, times and the pendant battery. Never words, titles, people, places or counts.
struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Status: String, Codable, Hashable {
            /// Connected and recording.
            case listening
            /// A pause from the app, a recording rule, Siri or the control.
            case paused
            /// The pendant is paired but not connected.
            case notConnected
            /// Connected, but audio is not being recorded (a stopping warning or a firmware update).
            case notRecording
        }
        var status: Status
        /// When this status began.
        var since: Date
        /// The end of a timed pause; nil for "until you resume" and every other status.
        var until: Date?
        /// Pendant battery, 0 to 100, when known.
        var battery: Int?
        /// When the app last confirmed this state; shown once the card goes stale.
        var updated: Date
    }
    /// When this card was requested, so the app can replace it before iOS ends it at about 8 hours.
    var started: Date
}
