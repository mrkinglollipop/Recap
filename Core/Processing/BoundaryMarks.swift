import CryptoKit
import Foundation

/// SRV-BRK: saved speech-or-quiet marks for a recording, so `ConversationAudioSignals` decodes each
/// recording at most once, and not at all when the server sent its marks with the transcript (result format 1
/// `activity`, server `result.speech_activity`). The marks are derived data: they live in Caches (not backed up,
/// iOS may clear them, and then the phone simply decodes again), one small file per recording, valid only while the
/// recording keeps the size and modification time it had when they were made.
struct BoundaryMarks {
    typealias Activity = ConversationBoundarySignals.Activity
    let directory: URL

    /// One directory per library root, so a test library or a restored one never reads another's marks.
    init(root: URL, caches: URL? = nil) {
        let base = caches ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        directory = base.appendingPathComponent("boundary-marks", isDirectory: true).appendingPathComponent(digest, isDirectory: true)
    }

    private func file(_ path: String) -> URL {
        directory.appendingPathComponent(path.replacingOccurrences(of: "/", with: "_") + ".marks")
    }

    /// The marks for `path` when they were made from the file as it is now (`size`, `modified`).
    func load(_ path: String, size: Int, modified: Date?) -> [Activity]? {
        guard let data = try? Data(contentsOf: file(path)) else { return nil }
        return Self.decode(data, size: size, modified: modified)
    }

    /// Best effort: a mark that cannot be saved is decoded again next time.
    func save(_ path: String, size: Int, modified: Date?, activity: [Activity]) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            try Self.encode(activity, size: size, modified: modified).write(to: file(path), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {}
    }

    func remove(_ path: String) { try? FileManager.default.removeItem(at: file(path)) }

    /// Marks outlive their recordings only briefly: the phone keeps audio 30 days (`AudioKeeping`), so a file not
    /// written for 45 days belongs to audio that is gone. Runs once per launch, off the main thread.
    func prune(olderThan age: TimeInterval = 45 * 86_400, now: Date = Date()) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where file.pathExtension == "marks" {
            if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Server blocks (`{start_ms, speech, frames}`, runs alternating) as the phone's own runs.
    static func runs(_ blocks: [ServerProcessingResult.ActivityBlock]) -> [Activity] {
        var out: [Activity] = []
        // The server never sends a run shorter than one frame (`result.validate`); a block that does is dropped whole,
        // since the runs after it would take the wrong speech value. Wrapping arithmetic: a bad block never traps.
        for block in blocks where block.frames.allSatisfy({ $0 > 0 }) {
            var start = block.startMs, speech = block.speech
            for frames in block.frames {
                let end = start &+ Int64(frames) &* 20
                guard end > start else { break } // only a malformed block wraps; its runs stop there
                out.append(Activity(start: start, end: end, speech: speech))
                start = end; speech.toggle()
            }
        }
        return out
    }

    // MARK: File format: "RBM1", size i64, modified (bit pattern of the reference-date seconds, or all ones) u64, run
    // count u32, then per run: zigzag varint of start minus the previous end, varint of length in ms / 20, speech u8.

    private static let magic = Data("RBM1".utf8)
    private static let noDate = UInt64.max

    static func encode(_ activity: [Activity], size: Int, modified: Date?) -> Data {
        var out = magic
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) } }
        func varint(_ value: UInt64) { var v = value; while v >= 0x80 { out.append(UInt8(v & 0x7f) | 0x80); v >>= 7 }; out.append(UInt8(v)) }
        put(Int64(size)); put(modified.map { $0.timeIntervalSinceReferenceDate.bitPattern } ?? noDate); put(UInt32(activity.count))
        var previous: Int64 = 0
        for run in activity {
            let delta = run.start &- previous
            varint(UInt64(bitPattern: (delta << 1) ^ (delta >> 63)))
            varint(UInt64(max(0, run.end &- run.start) / 20))
            out.append(run.speech ? 1 : 0)
            previous = run.end
        }
        return out
    }

    static func decode(_ data: Data, size: Int, modified: Date?) -> [Activity]? {
        let bytes = [UInt8](data)
        guard bytes.count >= 24, Data(bytes[0..<4]) == magic else { return nil }
        var index = 4
        func fixed<T: FixedWidthInteger>(_: T.Type) -> T? {
            let width = MemoryLayout<T>.size
            guard index + width <= bytes.count else { return nil }
            var value: T = 0
            for offset in 0..<width { value |= T(truncatingIfNeeded: bytes[index + offset]) << (8 * offset) }
            index += width
            return value
        }
        func varint() -> UInt64? {
            var value: UInt64 = 0, shift: UInt64 = 0
            while index < bytes.count, shift < 64 {
                let byte = bytes[index]; index += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            return nil
        }
        guard let savedSize = fixed(Int64.self), let savedDate = fixed(UInt64.self), let count = fixed(UInt32.self),
              savedSize == Int64(size), savedDate == (modified.map { $0.timeIntervalSinceReferenceDate.bitPattern } ?? noDate) else { return nil }
        var out: [Activity] = [], previous: Int64 = 0
        out.reserveCapacity(Int(min(count, 1_000_000)))
        for _ in 0..<count {
            guard let zigzag = varint(), let frames = varint(), index < bytes.count else { return nil }
            let delta = Int64(bitPattern: zigzag >> 1) ^ -Int64(bitPattern: zigzag & 1)
            let start = previous &+ delta, end = start &+ Int64(truncatingIfNeeded: frames) &* 20
            out.append(Activity(start: start, end: end, speech: bytes[index] == 1)); index += 1
            previous = end
        }
        return index == bytes.count ? out : nil
    }
}
