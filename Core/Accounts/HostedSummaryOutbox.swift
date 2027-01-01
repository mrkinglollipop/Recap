import Foundation
import GRDB

/// Summary writers share one discardable cache per library. Serialize its file writes with privacy
/// cleanup, and invalidate work that had already captured input before the cleanup started.
enum HostedSummaryOutbox {
    static let folder = "hosted-summary-jobs"
    static let recapFolder = "hosted-jobs"
    private static let marker = "hosted-summary-erasure.pending"
    private static let recapErasedPrefix = "hosted.erased."
    private static let lock = NSLock()
    private static var generations: [URL: UInt64] = [:]
    private static var fenced: Set<URL> = []
    private static var erasedRecaps: [URL: Set<String>] = [:]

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

    static func write<T>(_ job: HostedStoredJob, at directory: URL, new: Bool, generation: UInt64? = nil,
                         _ save: (HostedStoredJob) throws -> T) throws -> T {
        try lock.withLock {
            try checkAvailable(directory)
            if let generation, generation != generations[directory, default: 0] { throw Failure.erased }
            if erasedRecaps[directory]?.contains(job.target.version) == true {
                guard !new else { throw Failure.erased }
                return try save(withoutPayload(job))
            }
            return try save(job)
        }
    }

    private static func withoutPayload(_ original: HostedStoredJob) -> HostedStoredJob {
        var job = original
        job.body = nil
        job.summaryResult = nil
        return job
    }

    static func markRecapErased(_ db: Database, generation: String) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO setting(key,value)
            SELECT ?,'1'
            WHERE EXISTS(SELECT 1 FROM setting WHERE key=?)
               OR EXISTS(SELECT 1 FROM setting WHERE key>='hosted.id.' AND key<'hosted.id/' AND value=?)
            """, arguments: [recapErasedPrefix + generation, "hosted.current." + generation, generation])
    }

    static func recapWasErased(_ db: Database, generation: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM setting WHERE key=?)", arguments: [recapErasedPrefix + generation]) == true
    }

    private static func recapErasures(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT key FROM setting WHERE key >= 'hosted.erased.' AND key < 'hosted.erased/'")
            .map { String($0.dropFirst(recapErasedPrefix.count)) })
    }

    /// Discard only affected recap payloads. Keep their IDs and receipts for terminal reconciliation,
    /// and never rewrite the file or spend another allowance unit for an unrelated conversation.
    static func scrubRecaps(in storageRoot: URL, database: RecapDatabase) -> Bool {
        guard let generations = try? database.queue.read({ db in try recapErasures(db) }) else { return false }
        return scrubRecaps(in: storageRoot, generations: generations)
    }

    private static func scrubRecaps(in storageRoot: URL, generations: Set<String>) -> Bool {
        guard !generations.isEmpty else { return true }
        let root = storageRoot.standardizedFileURL
        let directory = root.appendingPathComponent(recapFolder, isDirectory: true).standardizedFileURL
        return lock.withLock {
            erasedRecaps[directory, default: []].formUnion(generations)
            switch ProcessingForget.pathSafety(base: root, components: [recapFolder], checkLast: true) {
            case .missing: return true
            case .unsafe: return false
            case .safe: break
            }
            do {
                let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                var ok = true
                for file in files where file.pathExtension == "json" {
                    guard case .safe = ProcessingForget.pathSafety(base: directory, components: [file.lastPathComponent], checkLast: true) else {
                        ok = false
                        continue
                    }
                    do {
                        let job = try JSONDecoder().decode(HostedStoredJob.self, from: Data(contentsOf: file))
                        if generations.contains(job.target.version), job.body != nil || job.summaryResult != nil {
                            try ArchiveFiles.write(JSONEncoder().encode(withoutPayload(job)), to: file)
                        }
                    } catch {
                        ok = false
                    }
                }
                // These are incomplete atomic writes, not distinct jobs or receipts. They never
                // participate in reconciliation, and on a killed write may contain old payload bytes.
                for file in files where file.lastPathComponent.hasSuffix(".json.tmp") {
                    if !remove(file) { ok = false }
                }
                return ok
            } catch {
                return false
            }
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
    static func eraseAfterTransaction(_ db: Database, in storageRoot: URL) throws {
        let root = storageRoot.standardizedFileURL
        let recaps = try recapErasures(db)
        let outbox = directory(in: root)
        lock.withLock {
            fenced.insert(outbox)
            generations[outbox, default: 0] &+= 1
            let summaryExists = ProcessingForget.pathSafety(base: root, components: [folder], checkLast: true) != .missing
            let recapsExist = ProcessingForget.pathSafety(base: root, components: [recapFolder], checkLast: true) != .missing
            if summaryExists || recapsExist,
               case .safe = ProcessingForget.pathSafety(base: root, components: [], checkLast: true),
               case .missing = ProcessingForget.pathSafety(base: root, components: [marker], checkLast: true) {
                // ArchiveFiles.write would exclude the marker's parent from backup. The library
                // root must stay included; only the summary outbox itself is excluded.
                try? writeMarker(at: root.appendingPathComponent(marker), in: root)
            }
        }
        db.afterNextTransaction(onCommit: { _ in
            _ = scrubRecaps(in: root, generations: recaps)
            finishInterrupted(in: root)
        },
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
