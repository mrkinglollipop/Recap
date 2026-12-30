import Foundation
import GRDB

/// WD1: decoding whole pendant recordings inside a write transaction can hold the writer long enough
/// for a synchronous write on the main thread to trigger the iOS scene-update watchdog (0x8BADF00D).
///
/// `ConversationBuilder.drain()` makes one of these active on the writer's thread for each attempt's transaction.
/// A reader that would decode audio there (`ConversationAudioSignals`, `ConversationLearningAudio`,
/// `BoundarySoundWindows`) instead asks for the decode and the attempt throws `Needed`: the transaction rolls
/// back, so nothing it did is kept. The drain runs the decodes with no transaction open and tries again, and each
/// reader takes what was decoded for it. The last attempt decodes what is still missing inline, as before, so
/// conversation building never stalls. With none active (every other caller: Forget and journal replay inside
/// their own transaction, edits, rebuilds) readers decode inline exactly as before.
///
/// A decode reads only files and the values it captured, never the database. Its result is taken only for the
/// same database inputs (segment paths, forgotten ranges), and only while each file is unchanged or has only
/// grown since: pendant audio is appended while it records, and a file that grew is the file as a drain a moment
/// earlier would have read it (audio on disk always trails the transcript a little). A file that shrank, was
/// rewritten (a new modification time at the same size, as Forget's masking) or appeared or vanished is decoded
/// again.
final class DrainAudio {
    /// An attempt asked for audio it may not decode inside its transaction.
    struct Needed: Error {}
    struct Stamp: Equatable { let size: Int; let modified: Date? }
    private struct Request { let key: String; let inputs: AnyHashable; let files: [URL]; let decode: () -> Any }
    private struct Entry { let inputs: AnyHashable; let stamps: [Stamp?]; let value: Any }

    /// The one in use on this thread, while an attempt's transaction runs.
    static var active: DrainAudio? {
        get { Thread.current.threadDictionary[key] as? DrainAudio }
        set { Thread.current.threadDictionary[key] = newValue }
    }
    private static let key = "recap.wd1.drainAudio"

    /// The last attempt: what is still missing is decoded inline, as before.
    var decodesInline = false
    private var requests: [Request] = []
    private var entries: [String: Entry] = [:]

    /// Runs `body` in one write transaction on `database`, with every audio decode it asks for done outside the
    /// transaction: an attempt that needs audio rolls back, the audio is decoded with no transaction open, and `body`
    /// runs again; the last attempt decodes what is still missing inline, so the work never stalls. `body` may run
    /// more than once, and only the attempt that commits is kept. Callers that may rebuild conversations in their
    /// own write use this to keep long decodes from blocking the writer (the drain and CRS1's calendar recompute).
    static func write<T>(_ database: RecapDatabase, _ body: (Database) throws -> T) throws -> T {
        let audio = DrainAudio()
        for _ in 1..<ConversationBuilder.audioAttempts {
            do {
                return try database.queue.write { db in try audio.activate { try body(db) } }
            } catch is Needed {
                audio.decodeRequested()
            }
        }
        audio.decodesInline = true
        return try database.queue.write { db in try audio.activate { try body(db) } }
    }

    /// Runs one attempt's body (inside its transaction) with `self` active. Throws `Needed` when any reader asked
    /// for audio, even if the reader's caller swallowed the error, so an attempt that ran on missing audio always
    /// rolls back.
    func activate<T>(_ body: () throws -> T) throws -> T {
        let previous = Self.active
        Self.active = self
        defer { Self.active = previous }
        requests = []
        let value: T
        do { value = try body() } catch {
            if !requests.isEmpty { throw Needed() }
            throw error
        }
        if !requests.isEmpty { throw Needed() }
        return value
    }

    /// Runs the decodes the last attempt asked for. Call with no transaction open.
    func decodeRequested() {
        let pending = requests
        requests = []
        var done: Set<String> = []
        for request in pending where done.insert(request.key).inserted {
            // Stamped before decoding: a file that grows during the decode still counts as grown, never as the same.
            let stamps = request.files.map(Self.stamp)
            entries[request.key] = Entry(inputs: request.inputs, stamps: stamps, value: request.decode())
        }
    }

    /// Read from the file system each time. `URL.resourceValues` answers from the URL's own cache once it has read a
    /// value, so a URL kept across a decode (a reader that holds one) would see the file as it was then and take a
    /// shrunk or rewritten file as unchanged.
    static func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue else { return nil }
        return Stamp(size: size, modified: attributes[.modificationDate] as? Date)
    }

    /// The value decoded outside the transaction for `key`, or nil after asking for it (the caller then stops with
    /// `checkpoint()` before using any result). With none active, or on the last attempt, `decode()` runs here.
    static func lookup<Inputs: Hashable, T>(_ key: String, inputs: Inputs, files: [URL],
                                            decode: @escaping () throws -> T) throws -> T? {
        guard let audio = active else { return try decode() }
        if let entry = audio.entries[key], entry.inputs == AnyHashable(inputs),
           entry.stamps.count == files.count, zip(entry.stamps, files).allSatisfy({ usable($0.0, now: stamp($0.1)) }),
           let result = entry.value as? Result<T, Error> {
            return try result.get()
        }
        if audio.decodesInline { return try decode() }
        audio.requests.append(Request(key: key, inputs: AnyHashable(inputs), files: files,
                                      decode: { Result<T, Error>(catching: decode) as Any }))
        return nil
    }
    /// Throws `Needed` when this attempt asked for any audio.
    static func checkpoint() throws {
        if let audio = active, !audio.requests.isEmpty { throw Needed() }
    }
    /// `lookup` for a reader that needs one decode. A miss is asked for and `placeholder` returned so the reader
    /// goes on and asks for every other decode of this attempt too (one retry then decodes them all); the attempt
    /// rolls back at the end of its body (`activate`), so the placeholder is never kept.
    static func value<Inputs: Hashable, T>(_ key: String, inputs: Inputs, files: [URL], placeholder: T,
                                           decode: @escaping () throws -> T) throws -> T {
        try lookup(key, inputs: inputs, files: files, decode: decode) ?? placeholder
    }

    private static func usable(_ decoded: Stamp?, now: Stamp?) -> Bool {
        switch (decoded, now) {
        case (nil, nil): return true
        case let (decoded?, now?): return now.size > decoded.size || now == decoded
        default: return false
        }
    }
}
