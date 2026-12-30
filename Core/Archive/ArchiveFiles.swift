import Foundation
import CryptoKit
import Compression

/// All staged bytes remain readable to the background daemon after the first unlock.
enum ArchiveFiles {
    static let protection = FileProtectionType.completeUntilFirstUserAuthentication
    static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: protection])
        try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
        var directory = url; var values = URLResourceValues(); values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }
    static func write(_ bytes: Data, to url: URL) throws {
        try directory(url.deletingLastPathComponent())
        let temp = url.appendingPathExtension("tmp")
        try bytes.write(to: temp, options: .completeFileProtectionUntilFirstUserAuthentication)
        let handle = try FileHandle(forWritingTo: temp); try handle.synchronize(); try handle.close()
        _ = try FileManager.default.replaceOrMove(temp, to: url)
    }
    static func seal(_ file: URL, into output: URL, objectKey: String, master: ArchiveMasterKey) throws -> (Int64, ObjectDigest) {
        let heatCost = HeatActivity.begin(); defer { HeatActivity.end("archive_seal", heatCost) } // CPU per step (cloud-only audit)
        HeatActivity.mark("archive_seal", started: true) // Heat telemetry: encrypting a backup object.
        defer { HeatActivity.mark("archive_seal", started: false) }
        try directory(output.deletingLastPathComponent())
        let size = (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let sealer = try RCA1Sealer(plaintextSize: UInt64(size), objectKey: objectKey, masterKey: master)
        let input = try FileHandle(forReadingFrom: file); defer { try? input.close() }
        let temp = output.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.protectionKey: protection])
        let out = try FileHandle(forWritingTo: temp); defer { try? out.close() }
        var sha = SHA256(), md5 = Insecure.MD5(), cipherSize: Int64 = 0
        func emit(_ data: Data) throws { try out.write(contentsOf: data); sha.update(data: data); md5.update(data: data); cipherSize += Int64(data.count) }
        while let data = try input.read(upToCount: 1 << 20), !data.isEmpty { try emit(sealer.update(data)) }
        try emit(sealer.finish()); try out.synchronize(); try out.close()
        _ = try FileManager.default.replaceOrMove(temp, to: output)
        return (Int64(size), ObjectDigest(size: cipherSize, sha256: sha.finalize().map { String(format: "%02x", $0) }.joined(), md5: md5.finalize().map { String(format: "%02x", $0) }.joined()))
    }
    static func digest(_ file: URL) throws -> ObjectDigest {
        let input = try FileHandle(forReadingFrom: file); defer { try? input.close() }
        var sha = SHA256(), size: Int64 = 0
        while let bytes = try input.read(upToCount: 1 << 20), !bytes.isEmpty { sha.update(data: bytes); size += Int64(bytes.count) }
        return ObjectDigest(size: size, sha256: sha.finalize().map { String(format: "%02x", $0) }.joined())
    }
    static func compress(_ input: URL, to output: URL) throws {
        let source = try FileHandle(forReadingFrom: input); defer { try? source.close() }
        FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.protectionKey: protection])
        let target = try FileHandle(forWritingTo: output); defer { try? target.close() }
        let filter = try OutputFilter(.compress, using: .lzfse) { bytes in if let bytes { try target.write(contentsOf: bytes) } }
        while let bytes = try source.read(upToCount: 1 << 20), !bytes.isEmpty { try filter.write(bytes) }
        try filter.finalize(); try target.synchronize()
    }
    static func stamp(_ milliseconds: Int64) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"; return formatter.string(from: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
    }
    static func prefix(_ kind: String, _ milliseconds: Int64) -> String {
        let stamp = stamp(milliseconds)
        let year = stamp.prefix(4), month = stamp.dropFirst(4).prefix(2), day = stamp.dropFirst(6).prefix(2)
        return kind == "db" ? "db/\(year)/\(month)/" : "\(kind)/\(year)/\(month)/\(day)/"
    }
    static func keyID(_ id: String) throws -> Data {
        guard ArchiveIdentity.isValidProfileID(id) else { throw ArchiveBackendError.response }
        return Data(stride(from: 0, to: id.count, by: 2).map { offset in
            let start = id.index(id.startIndex, offsetBy: offset); return UInt8(id[start..<id.index(start, offsetBy: 2)], radix: 16)!
        })
    }
}
private extension FileManager {
    func replaceOrMove(_ from: URL, to: URL) throws -> URL {
        // POSIX rename is atomic and replaces a stale stage from an interrupted attempt.
        guard rename(from.path, to.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }; return to
    }
}
