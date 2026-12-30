import Foundation
import GRDB

/// Audit 2 #19: Ask's web search, checked in code. The model never gets a hosted search tool on a
/// request that holds Recap's data. It calls this tool instead; Recap checks the query here and,
/// if it passes, sends it alone in a separate request that has the provider's hosted web search.
/// That request knows nothing but the query, so nothing else can reach a search engine.
enum AskWebSearch {
    static let name = "web_search"
    /// Hosted searches one checked query may run (Claude's `max_uses`).
    static let maxSearches = 3
    /// Requests one query may take when the provider pauses a long search (Claude's pause_turn).
    static let maxRounds = 3
    static let maxWords = 12
    static let maxCharacters = 120
    /// A run of this many words found in a transcript is transcript text, not a thing's name.
    static let transcriptRun = 6
    static let definition = ProviderToolDefinition(name: name,
        description: "Search the public web for one public thing (product, company, place, event, book, paper). query is its name only, at most \(maxWords) words: no transcript text, no names of people in Recap, no contact details or links. Recap refuses other queries.",
        parameters: .object(["type": .string("object"), "properties": .object(["query": .object(["type": .string("string")])]),
                             "required": .array([.string("query")]), "additionalProperties": .bool(false)]))
    static let instructions = """
        Search the web for the query below and report what you find in a few short factual lines, each \
        with its source link. You know nothing about who is asking; use only the query.
        """

    /// The query, when the arguments are exactly `{"query": string}`.
    static func query(from arguments: String) -> String? {
        guard let data = arguments.data(using: .utf8), ProviderRawJSON.isObject(data),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 1, let query = object["query"] as? String else { return nil }
        return query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// nil when the query may go to the web; otherwise the one-line reason it may not.
    static func refusal(_ query: String, db: Database) throws -> String? {
        let words = words(query)
        guard !words.isEmpty else { return "Empty query." }
        guard query.count <= maxCharacters, words.count <= maxWords else { return "Too long: search with the thing's name only." }
        let lower = query.lowercased()
        if lower.contains("@") || lower.contains("://") || lower.contains("www.") { return "No email addresses or links." }
        // Phone, account and card numbers: seven or more digits in one run (spaces and dashes allowed).
        if lower.range(of: #"\d(?:[\s().-]*\d){6,}"#, options: .regularExpression) != nil { return "No phone or account numbers." }
        // People in Recap are private, including small businesses named after one (AskPrompt).
        for name in try names(db) where contains(query, word: name) {
            return "No names of people in Recap."
        }
        if words.count >= transcriptRun {
            for start in 0...(words.count - transcriptRun) {
                let phrase = "\"" + words[start..<(start + transcriptRun)].joined(separator: " ") + "\""
                if try Bool.fetchOne(db, sql: "SELECT 1 FROM transcript_fts WHERE transcript_fts MATCH ? LIMIT 1", arguments: [phrase]) == true {
                    return "No transcript text: search with the thing's name only."
                }
            }
        }
        return nil
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }
    /// Each person's name and aliases, and each first name, of three letters or more.
    private static func names(_ db: Database) throws -> Set<String> {
        var names = Set<String>()
        for row in try Row.fetchAll(db, sql: "SELECT name,aliases FROM person") {
            var all = [row["name"] as String? ?? ""]
            if let aliases = (row["aliases"] as String?)?.data(using: .utf8),
               let list = try? JSONSerialization.jsonObject(with: aliases) as? [String] { all += list }
            for name in all {
                let parts = words(name)
                guard let first = parts.first else { continue }
                if parts.joined().count >= 3 { names.insert(parts.joined(separator: " ")) }
                if first.count >= 3 { names.insert(first) }
            }
        }
        return names
    }
    private static func contains(_ query: String, word phrase: String) -> Bool {
        (" " + words(query).joined(separator: " ") + " ").contains(" " + phrase + " ")
    }
}
