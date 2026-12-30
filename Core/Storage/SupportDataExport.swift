import Foundation
import GRDB

/// A consistent database-only snapshot. Credentials live in Keychain, not this database.
struct SupportDataExport: Identifiable {
    let url: URL
    var id: URL { url }

    static func create(database: RecapDatabase, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                       date: Date = Date()) throws -> Self {
        // A private directory avoids collisions between exports made in the same minute.
        let directory = temporaryDirectory.appendingPathComponent("recap-support-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd-HHmm"
            let url = directory.appendingPathComponent("Recap-data-" + formatter.string(from: date) + ".sqlite")
            // A separate read connection keeps the app's writer queue available. SQLite's
            // backup API includes committed WAL pages in a consistent snapshot.
            var configuration = Configuration()
            configuration.readonly = true
            configuration.busyMode = .timeout(5)
            let source = database.queue.path == ":memory:"
                ? database.queue : try DatabaseQueue(path: database.queue.path, configuration: configuration)
            defer { if source !== database.queue { try? source.close() } }
            let destination = try DatabaseQueue(path: url.path)
            defer { try? destination.close() }
            try source.backup(to: destination, pagesPerStep: 128)
            // Voice ID stays on the device: a shared export carries no voiceprints or voice recordings.
            try VoicePrivacy.strip(destination)
            // Finalize as a standalone file, even when the source uses WAL mode.
            try destination.writeWithoutTransaction { db in
                _ = try String.fetchOne(db, sql: "PRAGMA journal_mode=DELETE")
            }
            try destination.close()
            // SQLite can leave an unused shared-memory sidecar after leaving WAL mode.
            let sharedMemory = URL(fileURLWithPath: url.path + "-shm")
            if FileManager.default.fileExists(atPath: sharedMemory.path) {
                try FileManager.default.removeItem(at: sharedMemory)
            }
            return Self(url: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
