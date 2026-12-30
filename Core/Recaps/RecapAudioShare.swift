import Foundation
import CoreTransferable
import UniformTypeIdentifiers
import GRDB

/// The file offered to the system share sheet. The exporter owns its temporary directory and
/// removes it after the sheet finishes (or immediately on cancellation/failure).
struct RecapAudioShare: Transferable, Identifiable {
    let url: URL
    var id: URL { url }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Audio) { item in
            SentTransferredFile(item.url)
        }
    }
}

/// Reads the same durable capture manifest as Mirror and turns a conversation into one local file.
struct RecapAudioExportSource {
    let database: RecapDatabase
    let root: URL
    /// AUDKEEP1: downloads one recording that left this iPhone, the same way tapping play does. True when it is back;
    /// false when the server has none; throws what the server's answer means (`PlaybackAudioError`). Tests inject it.
    var bringBack: @Sendable (Int64) async throws -> Bool = { _ in false }

    static func live() -> RecapAudioExportSource? {
        guard let storage = try? RecapStorage.shared.get() else { return nil }
        let database = storage.database, root = storage.root
        var source = RecapAudioExportSource(database: database, root: root)
        source.bringBack = { id in
            let repository = try TranscriptRepository(database: database, root: root, rewriteAfterCommit: false)
            return try await TranscriptPlayback.bringBack(segment: id, repository: repository)
        }
        return source
    }

    func recording(for conversation: RecapConversation) async throws -> MirrorAudio.Recording? {
        try await database.queue.read { db in
            try MirrorAudio.read(db, start: conversation.startMilliseconds, end: conversation.endMilliseconds,
                                 importID: conversation.importID, root: root)
        }
    }

    func hasAudio(for conversation: RecapConversation) async -> Bool {
        (try? await recording(for: conversation)) != nil
    }

    func export(_ conversation: RecapConversation, progress: @escaping @Sendable (Double) -> Void) async throws -> RecapAudioShare {
        guard var recording = try await recording(for: conversation) else { throw MirrorAudio.ExportError.invalid }
        // AUDKEEP1: a recording older than 30 days may have left this iPhone. Download what is missing first (the first
        // half of the progress), one recording at a time through the path playback uses. Each arrives whole or not at
        // all, so a cancel or a failure never leaves a partial file; what was downloaded simply stays as after a play.
        let missing = recording.sources.filter { $0.freed == true }
        var share = 1.0, base = 0.0
        if !missing.isEmpty {
            share = 0.5
            for (index, source) in missing.enumerated() {
                try Task.checkCancellation()
                let back: Bool
                do { back = try await bringBack(source.id) }
                catch { throw Task.isCancelled ? CancellationError() : error }
                guard back else { throw MirrorAudio.ExportError.onServer }
                progress(0.5 * Double(index + 1) / Double(missing.count))
            }
            base = 0.5
            guard let again = try await self.recording(for: conversation),
                  !again.sources.contains(where: { $0.freed == true }) else { throw MirrorAudio.ExportError.onServer }
            recording = again
        }
        let scaled: @Sendable (Double) -> Void = { progress(base + share * $0) }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("recap-audio-share-" + UUID().uuidString, isDirectory: true)
        let name = Self.fileName(for: conversation)
        let destination = folder.appendingPathComponent(name)
        do {
            let worker = Task.detached(priority: .userInitiated) {
                try MirrorAudio.exportWhole(recording, root: root, destination: destination, progress: scaled)
            }
            try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            return RecapAudioShare(url: destination)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func fileName(for conversation: RecapConversation, timeZone: TimeZone = .current) -> String {
        if conversation.hasFinalRecap {
            let markdownName = RecapMarkdown.fileName(conversation.presentedTitle)
            return (markdownName as NSString).deletingPathExtension + ".m4a"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d h.mm a"
        return "Recap \(formatter.string(from: conversation.start)).m4a"
    }

    func cleanUp(_ share: RecapAudioShare) {
        try? FileManager.default.removeItem(at: share.url.deletingLastPathComponent())
    }
}
