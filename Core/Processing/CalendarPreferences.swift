import Foundation

/// CALS3's switch, owned by Core so processing builds for the Mac logic lane. `CalendarSync.enabledKey`
/// aliases it with the same string.
enum CalendarPreferences {
    static let enabledKey = "calendar.useForConversations"
}
