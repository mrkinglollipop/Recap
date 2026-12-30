import Foundation
import CryptoKit

enum MadeFormat: String, CaseIterable, Equatable {
    case pdf, csv, png, mmd, docx, xlsx, original
    var fileExtension: String { rawValue }
    /// The kind's formats, the first being the preview format (flow 3).
    static func formats(for kind: AskStore.MadeKind) -> [MadeFormat] {
        switch kind {
        case .file: return [.original]
        case .document: return [.pdf, .docx] // PDF preview; Word export is also offered.
        case .sheet: return [.xlsx, .csv]
        case .chart: return [.png, .pdf]
        case .diagram: return [.png, .pdf, .mmd]
        }
    }
}

enum MadeFileError: Error, Equatable {
    case notFound, badSpec, formatNotOffered, couldNotMake
    /// Mermaid's parser refused the text; carries its message. F6 shows "Couldn't draw this diagram".
    case diagramInvalid(String)
}

/// One version table. A renderer change bumps its entry, and the next open rebuilds (flow 4).
struct MadeRendererVersions: Equatable {
    var overrides: [String: Int] = [:]
    var base = 1
    static let current = MadeRendererVersions(overrides: ["diagram/png": 2, "diagram/pdf": 2])
    func version(_ kind: AskStore.MadeKind, _ format: MadeFormat) -> Int { overrides[Self.key(kind, format)] ?? base }
    func setting(_ version: Int, _ kind: AskStore.MadeKind, _ format: MadeFormat) -> MadeRendererVersions {
        var copy = self; copy.overrides[Self.key(kind, format)] = version; return copy
    }
    private static func key(_ kind: AskStore.MadeKind, _ format: MadeFormat) -> String { kind.rawValue + "/" + format.rawValue }
}

enum MadeNames {
    /// F1's `AskStore.isSafeUID` rule, copied (that one is private): anything that could leave `made/` as a
    /// path component is refused.
    static func isSafeUID(_ uid: String) -> Bool {
        !uid.isEmpty && uid != "." && uid != ".." && uid.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
        }
    }
    /// Every file name the item may have right now: one per offered format, for its current title, spec and versions.
    static func expectedNames(kind: AskStore.MadeKind, title: String, spec: String, versions: MadeRendererVersions) -> Set<String> {
        Set(MadeFormat.formats(for: kind).map { fileName(title: title, spec: spec, format: $0, version: versions.version(kind, $0)) })
    }
    static func fileName(title: String, spec: String, format: MadeFormat, version: Int) -> String {
        var hasher = SHA256()
        let titleBytes = Array(title.utf8)
        withUnsafeBytes(of: UInt64(titleBytes.count).bigEndian) { hasher.update(bufferPointer: $0) }
        hasher.update(data: Data(titleBytes))
        hasher.update(data: Data(spec.utf8))
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return "\(format.rawValue)-\(hex.prefix(16))-r\(version).\(format.fileExtension)"
    }
}
