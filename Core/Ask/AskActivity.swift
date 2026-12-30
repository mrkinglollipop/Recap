import Foundation

/// Presentation metadata only: successful tool steps, without tool arguments or response content.
enum AskActivity {
    struct Step: Codable, Equatable {
        enum Kind: String, Codable { case conversation, web, file, search, list, read, sql }
        let kind: Kind
        var conversationID: String? = nil
        var label: String {
            switch kind {
            case .conversation: return "Read a conversation"
            case .web: return "Searched the web"
            case .file: return "Prepared a file"
            case .search: return "Searched Recap"
            case .list: return "Listed records"
            case .read: return "Read records"
            case .sql: return "Queried records"
            }
        }
    }
    static func summary(_ steps: [Step]) -> String {
        let conversations = Set(steps.filter { $0.kind == .conversation }.compactMap(\.conversationID)).count
        let files = steps.filter { $0.kind == .file }.count
        var parts: [String] = []
        if conversations > 0 { parts.append("Read \(conversations) conversation\(conversations == 1 ? "" : "s")") }
        if steps.contains(where: { $0.kind == .web }) { parts.append("Searched the web") }
        if files > 0 { parts.append("Prepared \(files) file\(files == 1 ? "" : "s")") }
        // Other tools still have an honest activity line and appear in the disclosure.
        if parts.isEmpty { var seen: Set<String> = []; parts = steps.map(\.label).filter { seen.insert($0).inserted } }
        return parts.joined(separator: " · ")
    }
    static func step(call: ProviderToolCall, output: String) -> Step? {
        guard let result = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any], result["error"] == nil,
              let args = try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: Any] else { return nil }
        switch call.name {
        case "read" where args["what"] as? String == "conversation": return .init(kind: .conversation, conversationID: args["id"] as? String)
        case "read": return .init(kind: .read)
        case "save_file": return .init(kind: .file)
        case "search": return .init(kind: .search)
        case "list": return .init(kind: .list)
        case "sql": return .init(kind: .sql)
        case AskWebSearch.name: return .init(kind: .web)
        default: return nil
        }
    }
}
