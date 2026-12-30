import Foundation
import GRDB

/// UPG1: short, key-free reasons for a failed transcript upgrade. The detail is stored in the
/// failed `transcript_run.error` as `engine_error: <detail>`; refusal codes stay bare codes.
enum TranscriptionUpgradeFailure {
    /// Error type plus HTTP status/provider message where there is one. Never transcript text or keys.
    static func detail(_ error: Error) -> String {
        let text: String
        switch error {
        case let error as CloudTranscriptionError: text = error.errorDescription ?? "HTTP error"
        case ProviderError.authentication: text = "HTTP 401: the OpenRouter key was rejected"
        case ProviderError.malformedResponse: text = "The provider reply had no transcript text"
        case let error as ProviderError: text = "Provider error (\(error))"
        case let error as URLError: text = "Network error \(error.code.rawValue)" + (error.code == .timedOut ? " (timed out)" : error.code == .notConnectedToInternet ? " (offline)" : "")
        case TranscriptionError.unavailable: text = "The transcription model was unavailable"
        case TranscriptionError.invalidAudio: text = "The audio could not be read"
        case let error as TranscriptionError: text = "Transcription error (\(error))"
        case let error as TranscriptRepository.ReplacementError: text = describe(code: code(for: error))
        case let error as TranscriptRepository.WriteError: text = "Transcript changed while upgrading (\(error))"
        // LDB1: the database's own reason and the failing statement, so the next retry explains itself.
        case let error as DatabaseError: return databaseDetail(error)
        default:
            let type = String(describing: Swift.type(of: error))
            let nsError = error as NSError
            text = "\(type) (\(nsError.domain) \(nsError.code))"
        }
        return CloudTranscriptionError.sanitized(text) ?? "Unknown error"
    }
    /// Read GRDB's unexpanded SQL, never its description or arguments. Remove SQL literals and
    /// comments too: diagnostics must not store transcript text, even from an inline statement.
    static func databaseDetail(_ error: DatabaseError) -> String {
        func clean(_ text: String) -> String {
            withoutLiterals(text)
                .replacingOccurrences(of: #"(?i)(sk-[a-z0-9_\-]{6,}|bearer\s+\S+)"#, with: "[redacted]", options: .regularExpression)
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        var text = "SQLite \(error.resultCode.rawValue)/\(error.extendedResultCode.rawValue)"
        if let message = error.message.map(clean), !message.isEmpty { text += ": " + message }
        if let sql = error.sql.map(clean), !sql.isEmpty { text += " in: " + sql }
        return text
    }
    /// Double quotes can also delimit SQLite string values. Mask both kinds of quoted token;
    /// our replacement statements use bare identifiers, which remain readable.
    static func withoutLiterals(_ text: String) -> String {
        var result = "", quote: Character?
        var characters = Array(text)[...]
        while let character = characters.popFirst() {
            if let open = quote {
                if character == open {
                    if characters.first == open { characters.removeFirst() }
                    else { quote = nil }
                }
            } else if character == "'" || character == "\"" {
                quote = character; result += "?"
            } else if character == "-", characters.first == "-" {
                characters.removeFirst()
                while let next = characters.popFirst(), next != "\n" { }
                result += " "
            } else if character == "/", characters.first == "*" {
                characters.removeFirst()
                while let next = characters.popFirst() {
                    if next == "*", characters.first == "/" { characters.removeFirst(); break }
                }
                result += " "
            } else { result.append(character) }
        }
        return result.replacingOccurrences(of: #"(?i)\bx\?"#, with: "?", options: .regularExpression)
    }
    static func code(for error: TranscriptRepository.ReplacementError) -> String {
        switch error {
        case .rejectedPiece: return "rejected_piece"
        case .missingPiece: return "missing_piece"
        case .invalidPiece: return "invalid_piece"
        case .engineFailure: return "engine_error"
        case .emptyReplacement: return "empty_replacement"
        }
    }
    /// Turns a stored `transcript_run.error` into one sentence.
    static func describe(code stored: String?) -> String {
        guard let stored, !stored.isEmpty else { return "Stopped without a recorded reason" }
        if stored.hasPrefix("engine_error: ") { return String(stored.dropFirst("engine_error: ".count)) }
        switch stored {
        case "engine_error": return "The engine stopped with an error"
        case "missing_piece": return "The new transcript left out lines the draft had"
        case "rejected_piece": return "A new transcript line was rejected"
        case "invalid_piece": return "The new transcript had overlapping or out-of-range times"
        case "empty_replacement": return "The new transcript came back empty although the draft had words"
        default: return stored
        }
    }
    static func engineLabel(engine: String, model: String) -> String {
        switch engine {
        case "openrouter-stt": return "Cloud (\(model))"
        case "parakeet": return "Parakeet"
        case "apple-speech": return "Apple"
        case "recording-rules": return "Recording rule"
        default: return engine
        }
    }
    /// Latest failure per engine that is still above each segment's current transcript, newest first
    /// (at most two per segment: typically the cloud attempt and its on-iPhone fallback).
    static func latest(_ db: Database) throws -> [Int64: [String]] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT f.segment_id,fe.engine,fe.model,f.error,COALESCE(f.finished_at,f.started_at) AS at FROM transcript_run f
            JOIN stt_engine fe ON fe.id=f.engine_id
            WHERE f.state='failed' AND fe.rank > COALESCE((SELECT e.rank FROM transcript_run r JOIN stt_engine e ON e.id=r.engine_id
                                                          WHERE r.segment_id=f.segment_id AND r.state='current'),0)
            ORDER BY f.segment_id, at DESC, f.id DESC
            """)
        var result: [Int64: [String]] = [:], seen: Set<String> = []
        for row in rows {
            let segment: Int64 = row["segment_id"], engine: String = row["engine"], model: String = row["model"]
            guard seen.insert("\(segment)|\(engine)|\(model)").inserted, (result[segment]?.count ?? 0) < 2 else { continue }
            result[segment, default: []].append(engineLabel(engine: engine, model: model) + ": " + describe(code: row["error"]))
        }
        return result
    }
}
