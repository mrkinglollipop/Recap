import Foundation
import FluidAudio

/// All choices share a rank: changing weights never automatically replays completed upgrades.
enum ParakeetModel: String, CaseIterable, Identifiable, Sendable {
    case standard, ultra, bark3Clean
    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: return "Parakeet"
        case .ultra: return "Parakeet Ultra"
        case .bark3Clean: return "Bark 3 Clean"
        }
    }
    var purpose: String {
        switch self {
        case .standard: return "Everyday transcription"
        case .ultra: return "Higher accuracy"
        case .bark3Clean: return "English without filler words"
        }
    }
    // Approximate complete download sizes from the repositories; progress uses the live manifest.
    var size: String { switch self { case .standard: return "483 MB"; case .ultra: return "632 MB"; case .bark3Clean: return "447 MB" } }
    var version: AsrModelVersion { switch self { case .standard: return .v3; case .ultra: return .ultra; case .bark3Clean: return .bark3Clean } }
    var repo: Repo { switch self { case .standard: return .parakeetV3; case .ultra: return .parakeetUltra; case .bark3Clean: return .bark3Clean } }
    var provenance: STTProvenance {
        .init(engine: "parakeet", model: self == .standard ? "parakeet-tdt-0.6b-v3" : (self == .ultra ? "parakeet-ultra" : "bark-3.0-clean"),
              quantization: self == .bark3Clean ? "sparse-lut" : "int8", version: "FluidAudio 0.18.3", rank: 20)
    }
    func directory(in root: URL) -> URL { root.appendingPathComponent(repo.folderName) }
    func isCached(in root: URL) -> Bool { AsrModels.modelsExist(at: directory(in: root), version: version) }
    func hasFiles(in root: URL) -> Bool { FileManager.default.fileExists(atPath: directory(in: root).path) }
    /// ModelLoadGuard's name for this model. Removing the model forgets any crash it had.
    var loadGuardKey: String { "parakeet-" + rawValue }
    func remove(in root: URL, guardRail: ModelLoadGuard = .shared) throws {
        let directory = directory(in: root)
        if hasFiles(in: root) { try FileManager.default.removeItem(at: directory) }
        guardRail.reset(loadGuardKey)
    }
    func clean(_ text: String) -> String {
        // Bark uses id 0 for quotation marks. FluidAudio drops it after decode;
        // never expose it or guess a quotation mark if an upstream path leaks one.
        guard self == .bark3Clean else { return text }
        return text.replacingOccurrences(of: "<unk>", with: "")
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
