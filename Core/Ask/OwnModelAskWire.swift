import Foundation

/// The OpenAI-compatible version of Ask's history. Only text attachments are inlined; images
/// and other binary files will be refused before a personal-model question is sent.
enum OwnModelAskWire {
    struct Turn {
        let text: String?
        let calls: [OwnModelClient.ChatChoice.ToolCall]
        let outputs: [ProviderToolTurn.Output]
    }

    /// A complete standalone textual read call in message.content, malformed/embedded call-like
    /// text that must not be shown as an answer, or ordinary answer text.
    enum TextualCall: Equatable {
        case none
        case call(name: String, arguments: String)
        case leakage
    }

    /// Recover only a complete standalone call to an offered reader with arguments or parameters.
    /// One outer bare or json fence wrapping the whole reply is still one call. Writes are never
    /// synthesized; unknown, embedded, malformed or multiple calls are leakage.
    static func textualCall(_ content: String, offered: Set<String>) -> TextualCall {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }
        if let inner = fencedContent(trimmed) { return classifyUnfenced(inner, offered: offered) }
        return classifyUnfenced(trimmed, offered: offered)
    }

    private static func classifyUnfenced(_ text: String, offered: Set<String>) -> TextualCall {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }
        if let data = trimmed.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let call = completeReadCall(object, offered: offered) { return .call(name: call.name, arguments: call.arguments) }
            let name = object["name"] as? String
            let hasPayload = object["arguments"] != nil || object["parameters"] != nil
            let known = name.map { offered.contains($0) || AskTools.personalReaderDefaults.keys.contains($0) } ?? false
            if hasPayload || known { return .leakage }
            return .none
        }
        return looksToolLike(trimmed, offered: offered) ? .leakage : .none
    }

    /// One outer bare or json fence wrapping the whole reply is still one textual call.
    private static func fencedContent(_ text: String) -> String? {
        guard text.hasPrefix("```"), text.hasSuffix("```") else { return nil }
        let lines = text.components(separatedBy: "\n")
        guard lines.count >= 2 else { return nil }
        let opening = lines[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard opening == "```" || opening == "```json" else { return nil }
        guard lines[lines.count - 1].trimmingCharacters(in: .whitespacesAndNewlines) == "```" else { return nil }
        let inner = lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty, !inner.contains("```") else { return nil }
        return inner
    }

    private static func looksToolLike(_ text: String, offered: Set<String>) -> Bool {
        let nameKey = text.range(of: #"["']name["']\s*:"#, options: .regularExpression) != nil
        let payloadKey = text.range(of: #"["'](arguments|parameters)["']\s*:"#, options: .regularExpression) != nil
        if nameKey && payloadKey { return true }
        if (text.hasPrefix("{") || text.hasPrefix("```")) && nameKey { return true }
        if nameKey {
            for name in offered.union(AskTools.personalReaderDefaults.keys) {
                let escaped = NSRegularExpression.escapedPattern(for: name)
                if text.range(of: #"["']name["']\s*:\s*["']"# + escaped + #"["']"#, options: .regularExpression) != nil {
                    return true
                }
            }
        }
        return false
    }

    private static func completeReadCall(_ object: [String: Any], offered: Set<String>) -> (name: String, arguments: String)? {
        guard object.count == 2, let name = object["name"] as? String, !name.isEmpty,
              offered.contains(name), AskTools.personalReaderDefaults[name] != nil,
              (object["arguments"] == nil) != (object["parameters"] == nil) else { return nil }
        let payload = object["arguments"] ?? object["parameters"]
        if let dictionary = payload as? [String: Any], JSONSerialization.isValidJSONObject(dictionary),
           let encoded = try? JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys]),
           let arguments = String(data: encoded, encoding: .utf8) {
            return (name, arguments)
        }
        if let string = payload as? String, let data = string.data(using: .utf8),
           ProviderRawJSON.isObject(data), (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
            return (name, string)
        }
        return nil
    }

    /// Own-model only: the shared Ask prompt still describes immediate edits, phone actions and web lookup.
    private static let personalInstructions = """
    Personal-model rules (these override conflicting guidance above): Only the tools in this request are offered.
    For a question about Recap, search one distinctive name or short exact phrase from the question (not the whole question).
    Start with query alone. Omit date filters unless the owner asked for a date, and omit kinds to search every source.
    If search finds nothing, try a shorter exact phrase or list conversations and read a relevant one before saying there is no record.
    When a hit has a conversation_id but no transcript ref, read that conversation using its id to get a citeable line.
    Immediate edits and phone actions are not offered, and confirmation-backed tools only propose a card until the owner confirms it.
    Do not search or imply web lookup. For facts about the owner's library, answer from tool evidence, not guesses.
    Cite a supporting transcript line using the ref in brackets, for example: "It starts at seven [s1]."
    Only cite refs a tool actually returned; never invent one.
    """

    static func body(request: AskWireRequest, selectedModel: String, context: Int?, tools: [ProviderToolDefinition],
                     prior: [Turn]) throws -> [String: Any] {
        let encoder = JSONEncoder()
        let definitions: [[String: Any]] = try tools.map { tool in
            ["type": "function", "function": [
                "name": tool.name,
                "description": tool.description,
                "parameters": try JSONSerialization.jsonObject(with: encoder.encode(tool.parameters))
            ]]
        }
        var messages: [[String: Any]] = [
            ["role": "system", "content": request.instructions + "\n\n" + personalInstructions],
            ["role": "user", "content": request.inlinedInput]
        ]
        for turn in prior {
            let ids = turn.calls.map(\.id)
            guard Set(ids).count == ids.count, ids == turn.outputs.map(\.callID) else { throw OwnModelError.invalidReply }
            messages.append([
                "role": "assistant",
                "content": turn.text.map { $0 as Any } ?? NSNull(),
                "tool_calls": try JSONSerialization.jsonObject(with: encoder.encode(turn.calls))
            ])
            for output in turn.outputs {
                messages.append(["role": "tool", "tool_call_id": output.callID, "content": output.output])
            }
        }
        let counted = try JSONSerialization.data(withJSONObject: ["messages": messages, "tools": definitions],
                                                  options: [.withoutEscapingSlashes])
        let cap = try OwnModelClient.outputBudget(context: context, requested: 2048,
                                                  inputTokens: OwnModelClient.tokenEstimate(String(decoding: counted, as: UTF8.self)))
        return ["model": selectedModel, "stream": false, "max_tokens": cap, "messages": messages,
                "tools": definitions, "tool_choice": "auto"]
    }
}
