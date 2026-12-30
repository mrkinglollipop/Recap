import Foundation

enum TranscriptionSettingsChanges {
    static let transcriber = Notification.Name("recap.transcriber.changed")
    static let provider = Notification.Name("recap.processing.settingsDidChange")
}
