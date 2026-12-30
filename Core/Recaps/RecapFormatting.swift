import Foundation

/// A position or length in a recording: "4:05", and "7:29:12" from an hour up (B5: a 7 h 29 min talk read "449:12").
/// Lengths in words use `DayLine.length` ("7 h 29 min"), the one duration format.
func recapClock(_ duration: TimeInterval) -> String {
    let seconds = max(0, Int(duration))
    guard seconds >= 3600 else { return String(format: "%d:%02d", seconds / 60, seconds % 60) }
    return String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
}
