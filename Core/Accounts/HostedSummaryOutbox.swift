import Foundation
import GRDB

/// Summary writers share one discardable cache per library. Serialize its file writes with privacy
/// cleanup, and invalidate work that had already captured input before the cleanup started.
enum HostedSummaryOutbox {
    static let folder = "hosted-summary-jobs"
    private static let marker = "hosted-summary-erasure.pending"
    private static let lock = NSLock()
    private static var generations: [URL: UInt64] = [:]
    private static var fenced: Set<URL> = []

    enum Failure: Error { case erased }

    static func directory(in storageRoot: URL) -> URL {
        storageRoot.appendingPathComponent(folder, isDirectory: true).standardizedFileURL
    }

    static func generation(at directory: URL) throws -> UInt64 {
        try lock.withLock {
            try checkAvailable(directory)
            return generations[directory, default: 0]
        }
    }

    static func write<T>(at directory: URL, generation: UInt64? = nil, _ save: () throws -> T) throws -> T {
        try lock.withLock {
            try checkAvailable(directory)
            if let generation, generation != generations[directory, default: 0] { throw Failure.erased }
            return try save()
        }
    }

    private static func checkAvailable(_ directory: URL) throws {
        guard directory.lastPathComponent == folder else { return }
        guard !fenced.contains(directory) else { throw Failure.erased }
        let root = directory.deletingLastPathComponent()
        for name in [marker, ProcessingForget.markerName] {
            guard case .missing = ProcessingForget.pathSafety(base: root, components: [name], checkLast: true) else {
                throw Failure.erased
            }
        }
    }

    /// Forget uses its existing durable marker around this cleanup. Never follow a symlink to the
    /// outbox: the final item may be removed as a link, but an unsafe storage root is refused.
    static func erase(in storageRoot: URL) -> Bool {
        lock.withLock { eraseLocked(in: storageRoot.standardizedFileURL) }
    }

    private static func eraseLocked(in root: URL) -> Bool {
        let directory = directory(in: root)
        generations[directory, default: 0] &+= 1
        switch ProcessingForget.pathSafety(base: root, components: [], checkLast: true) {
        case .safe: return remove(directory)
        case .missing: return true
        case .unsafe: return false
        }
    }

    /// Import deletion and Keep Private do not go through ProcessingForget. Fence the cache before
    /// the transaction can commit and keep a launch-recoverable marker until cleanup succeeds.
    /// Clearing it on rollback is safe too: only the discardable summary cache is removed.
    static func eraseAfterTransaction(_ db: Database, in storageRoot: URL) {
        let root = storageRoot.standardizedFileURL
        let outbox = directory(in: root)
        lock.withLock {
            fenced.insert(outbox)
            generations[outbox, default: 0] &+= 1
            if case .safe = ProcessingForget.pathSafety(base: root, components: [], checkLast: true),
               case .missing = ProcessingForget.pathSafety(base: root, components: [marker], checkLast: true) {
                // ArchiveFiles.write would exclude the marker's parent from backup. The library
                // root must stay included; only the summary outbox itself is excluded.
                try? writeMarker(at: root.appendingPathComponent(marker), in: root)
            }
        }
        db.afterNextTransaction(onCommit: { _ in finishInterrupted(in: root) },
                                onRollback: { _ in finishInterrupted(in: root) })
    }

    static func finishInterrupted(in storageRoot: URL) {
        let root = storageRoot.standardizedFileURL
        let outbox = directory(in: root)
        lock.withLock {
            switch ProcessingForget.pathSafety(base: root, components: [marker], checkLast: false) {
            case .unsafe: return
            case .missing, .safe:
                let file = root.appendingPathComponent(marker)
                if !fenced.contains(outbox),
                   case .missing = ProcessingForget.pathSafety(base: root, components: [marker], checkLast: true) {
                    return
                }
                guard eraseLocked(in: root), remove(file) else { return }
                fenced.remove(outbox)
            }
        }
    }

    private static func remove(_ url: URL) -> Bool {
        do { try FileManager.default.removeItem(at: URL(fileURLWithPath: url.path, isDirectory: false)); return true }
        catch { return ProcessingForget.isMissing(error) }
    }

    private static func writeMarker(at url: URL, in root: URL) throws {
        try Data().write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
        let handle = try FileHandle(forWritingTo: url)
        try handle.synchronize()
        try handle.close()
        try CaptureFileRewriter.syncDirectory(root)
    }
}
