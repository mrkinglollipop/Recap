import Foundation
import CryptoKit
import ZIPFoundation

struct FirmwareVersion: Comparable, Hashable, Codable, CustomStringConvertible {
    let major: UInt; let minor: UInt; let patch: UInt
    init?(_ text: String) {
        let p = text.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 3, p.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let a = UInt(p[0]), let b = UInt(p[1]), let c = UInt(p[2]) else { return nil }
        major = a; minor = b; patch = c
    }
    var description: String { "\(major).\(minor).\(patch)" }
    static func < (l: Self, r: Self) -> Bool { (l.major, l.minor, l.patch) < (r.major, r.minor, r.patch) }
}

struct FirmwareRelease: Equatable, Codable {
    let version: FirmwareVersion
    let url: URL
    let sha256: String
    let notes: String
}

enum FirmwareProblem: Error, LocalizedError, Equatable {
    case source, download, invalidImage, battery, disconnected, unknownVersion, unsupportedDevice, storage, releaseLink, install, confirmation, notInstalled
    var errorDescription: String? {
        switch self {
        case .source: return "Couldn't check for updates. Connect to the internet and try again."
        case .download: return "Couldn't download the update. Check your connection and try again."
        case .invalidImage: return "The update file couldn't be verified. Download it again."
        case .battery: return "Charge the pendant to at least 30%, or keep it on its charger."
        case .disconnected: return "Connect your pendant and keep it near your phone."
        case .unknownVersion: return "Couldn't read the firmware version. Reconnect the pendant and try again."
        case .unsupportedDevice: return "This update is for the Omi CV1 pendant."
        case .storage: return "Couldn't finish saving the pendant's audio. Keep it nearby and try again."
        case .releaseLink: return "Couldn't pause the pendant connection. Reconnect and try again."
        case .install: return "The update stopped. Keep the pendant nearby and try again."
        case .notInstalled: return "The update didn't finish. Try installing it again."
        case .confirmation: return "Couldn't confirm the update. Keep the pendant nearby and try again."
        }
    }
}

protocol FirmwareHTTP {
    func data(from url: URL) async throws -> Data
    func download(from url: URL, progress: @escaping (Double) -> Void) async throws -> Data
}
struct GitHubFirmwareHTTP: FirmwareHTTP {
    static let maximumDownloadBytes = 32 * 1024 * 1024
    private func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url); r.timeoutInterval = 60
        r.setValue("Recap-Firmware", forHTTPHeaderField: "User-Agent")
        return r
    }
    func data(from url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request(url))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw FirmwareProblem.source }
        return data
    }
    func download(from url: URL, progress: @escaping (Double) -> Void) async throws -> Data {
        let (bytes, response) = try await URLSession.shared.bytes(for: request(url))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw FirmwareProblem.download }
        let length = response.expectedContentLength
        guard length < 0 || length <= Int64(Self.maximumDownloadBytes) else { throw FirmwareProblem.download }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation(); data.append(byte)
            guard data.count <= Self.maximumDownloadBytes else { throw FirmwareProblem.download }
            if data.count % 16384 == 0 { progress(length > 0 ? min(0.99, Double(data.count) / Double(length)) : 0) }
        }
        progress(1); return data
    }
}

protocol FirmwareProviding {
    func latest(installed: FirmwareVersion) async throws -> FirmwareRelease?
    func download(_ release: FirmwareRelease, progress: @escaping (Double) -> Void) async throws -> URL
}

struct FirmwareCatalog: FirmwareProviding {
    static let maximumArchiveBytes = 32 * 1024 * 1024
    static let maximumEntryBytes = 16 * 1024 * 1024
    static let maximumExpandedBytes = 24 * 1024 * 1024
    static let maximumEntries = 8
    static let maximumCompressionRatio: UInt64 = 200
    let http: FirmwareHTTP
    let cache: URL
    init(http: FirmwareHTTP = GitHubFirmwareHTTP(), cache: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Firmware", isDirectory: true)) {
        self.http = http; self.cache = cache
    }
    private struct Ref: Decodable { let ref: String }
    struct ReleaseJSON: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: URL; let digest: String? }
        let tag_name: String; let draft: Bool; let prerelease: Bool; let body: String?; let assets: [Asset]
    }
    static func metadata(_ body: String) -> [String: String]? {
        guard let start = body.range(of: "KEY_VALUE_START"), let end = body.range(of: "KEY_VALUE_END", range: start.upperBound..<body.endIndex) else { return nil }
        var result: [String: String] = [:]
        for line in body[start.upperBound..<end.lowerBound].split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard result[key] == nil else { return nil }
            result[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return result
    }
    static func publicRelease(_ json: ReleaseJSON, installed: FirmwareVersion) -> FirmwareRelease? {
        let prefix = "Omi_CV1_v"
        guard !json.draft, !json.prerelease, json.tag_name.hasPrefix(prefix),
              let version = FirmwareVersion(String(json.tag_name.dropFirst(prefix.count))), version > installed,
              let m = metadata(json.body ?? ""), m["release_firmware_version"] == version.description,
              let minimum = m["minimum_firmware_required"].flatMap(FirmwareVersion.init), installed >= minimum,
              m["blocked"] == nil || m["blocked"]?.lowercased() == "false",
              m["rollout_percent"] == nil || Double(m["rollout_percent"]!) == 100,
              !m.keys.contains(where: { $0.hasPrefix("allow_") || $0 == "channels" || $0.hasPrefix("deny_") }),
              m["is_legacy_secure_dfu"]?.lowercased() == "false",
              let asset = json.assets.first(where: { $0.name == "Omi_CV1_OTA_v\(version).zip" }),
              let digest = asset.digest, digest.hasPrefix("sha256:"),
              asset.browser_download_url.scheme == "https", asset.browser_download_url.host == "github.com",
              asset.browser_download_url.path == "/BasedHardware/omi/releases/download/\(json.tag_name)/\(asset.name)" else { return nil }
        let hash = String(digest.dropFirst(7)).lowercased()
        guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
        return FirmwareRelease(version: version, url: asset.browser_download_url, sha256: hash, notes: m["changelog"] ?? "")
    }
    func latest(installed: FirmwareVersion) async throws -> FirmwareRelease? {
        do {
            let base = "https://api.github.com/repos/BasedHardware/omi"
            let refs = try JSONDecoder().decode([Ref].self, from: await http.data(from: URL(string: base + "/git/matching-refs/tags/Omi_CV1_v")!))
            let tags = refs.compactMap { ref -> (FirmwareVersion, String)? in
                let tag = String(ref.ref.split(separator: "/").last ?? "")
                guard tag.hasPrefix("Omi_CV1_v"), let v = FirmwareVersion(String(tag.dropFirst(9))), v > installed else { return nil }
                return (v, tag)
            }.sorted { $0.0 > $1.0 }
            for (_, tag) in tags {
                try Task.checkCancellation()
                let data = try await http.data(from: URL(string: base + "/releases/tags/" + tag)!)
                let json = try JSONDecoder().decode(ReleaseJSON.self, from: data)
                guard json.tag_name == tag else { throw FirmwareProblem.source }
                if let release = Self.publicRelease(json, installed: installed) { return release }
            }
            return nil
        } catch is CancellationError { throw CancellationError() }
        catch { throw FirmwareProblem.source }
    }
    func download(_ release: FirmwareRelease, progress: @escaping (Double) -> Void) async throws -> URL {
        let path = cache.appendingPathComponent("\(release.version)-\(release.sha256).zip")
        if let data = try? Data(contentsOf: path), (try? Self.validate(data, release: release)) != nil { progress(1); return path }
        let data: Data
        do { data = try await http.download(from: release.url, progress: progress) }
        catch is CancellationError { throw CancellationError() }
        catch { throw FirmwareProblem.download }
        try Task.checkCancellation()
        try Self.validate(data, release: release)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try data.write(to: path, options: .atomic)
        return path
    }
    /// Validate the verified ZIP in memory, including both cores. Old public builds legitimately have a zero header version.
    static func validate(_ data: Data, release: FirmwareRelease) throws {
        guard data.count <= maximumArchiveBytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == release.sha256 else { throw FirmwareProblem.invalidImage }
        do {
            let archive = try Archive(data: data, accessMode: .read)
            let entries = Array(archive)
            guard entries.count <= maximumEntries else { throw FirmwareProblem.invalidImage }
            var expanded = 0
            func extract(_ name: String) throws -> Data {
                guard let entry = archive[name] else { throw FirmwareProblem.invalidImage }
                let size = Int(entry.uncompressedSize), compressed = UInt64(entry.compressedSize)
                guard size <= maximumEntryBytes, expanded <= maximumExpandedBytes - size,
                      compressed > 0 || size == 0,
                      compressed == 0 || UInt64(size) <= compressed * maximumCompressionRatio else { throw FirmwareProblem.invalidImage }
                expanded += size
                var result = Data(); result.reserveCapacity(size)
                _ = try archive.extract(entry) {
                    guard result.count <= maximumEntryBytes - $0.count else { throw FirmwareProblem.invalidImage }
                    result.append($0)
                }
                return result
            }
            struct Manifest: Decodable {
                struct File: Decodable { let file: String; let board: String; let soc: String; let image_index: String; let size: Int; let version_MCUBOOT: String? }
                let formatVersion: Int; let files: [File]
                enum CodingKeys: String, CodingKey { case formatVersion = "format-version", files }
            }
            let m = try JSONDecoder().decode(Manifest.self, from: extract("manifest.json"))
            guard m.formatVersion == 1, m.files.count >= 1, m.files.count <= 2,
                  Set(m.files.map(\.image_index)).count == m.files.count,
                  m.files.contains(where: { $0.image_index == "0" && $0.file == "omi.signed.bin" && $0.board == "omi" }) else { throw FirmwareProblem.invalidImage }
            for f in m.files {
                guard ["0", "1"].contains(f.image_index), f.soc == "nrf5340", !f.file.contains("/"), !f.file.contains("..") else { throw FirmwareProblem.invalidImage }
                let image = try extract(f.file)
                guard image.count == f.size, image.count >= 32, Array(image.prefix(4)) == [0x3d, 0xb8, 0xf3, 0x96] else { throw FirmwareProblem.invalidImage }
                if f.image_index == "0" {
                    let a = UInt(image[20]), b = UInt(image[21]), c = UInt(image[22]) | UInt(image[23]) << 8
                    let build = image[24..<28].contains { $0 != 0 }
                    let zero = a == 0 && b == 0 && c == 0 && !build
                    let legacyZero = zero && release.version <= FirmwareVersion("3.0.21")! && f.version_MCUBOOT == "0.0.0+0"
                    guard legacyZero || (!zero && a == release.version.major && b == release.version.minor && c == release.version.patch) else { throw FirmwareProblem.invalidImage }
                }
            }
        } catch { throw FirmwareProblem.invalidImage }
    }
}
