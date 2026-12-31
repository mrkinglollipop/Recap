import Foundation

/// The hosted relay accepts only Chat Completions messages, optional max_tokens and response_format.
/// The phone still chooses prompts and strict schemas; the server owns upstream model, reasoning_effort
/// and credentials. Never send reasoning_effort here: the relay rejects it as an unsupported field.
enum HostedChatWire {
    static func messages(system: String, input: String) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        if !system.isEmpty { messages.append(["role": "system", "content": system]) }
        // Hosted v1 is text only; photo identifiers are never expanded into image blocks here.
        messages.append(["role": "user", "content": input])
        return messages
    }

    static func responseFormat(schemaName: String, schema: ProviderJSON) throws -> [String: Any] {
        let jsonSchema = try ClaudeAPI.foundation(schema)
        return ["type": "json_schema", "json_schema": [
            "name": schemaName, "strict": true, "schema": jsonSchema
        ]]
    }

    static func encodedByteCount(_ value: Any) throws -> Int {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).count
    }

    /// The relay's published sizing rule: 256 + 16 per message + ceil((UTF-8 content bytes +
    /// encoded response_format bytes) / 3) tokens.
    static func inputTokenEstimate(system: String, input: String, responseFormatBytes: Int) -> Int {
        let messageCount = (system.isEmpty ? 0 : 1) + 1
        let bytes = system.utf8.count + input.utf8.count + responseFormatBytes
        return 256 + 16 * messageCount + (bytes + 2) / 3
    }

    static func inputTokenEstimate(system: String, input: String, schemaName: String,
                                   schema: ProviderJSON) throws -> Int {
        let format = try responseFormat(schemaName: schemaName, schema: schema)
        return inputTokenEstimate(system: system, input: input, responseFormatBytes: try encodedByteCount(format))
    }

    /// Fixed request tokens outside the user transcript (message framing, system message and
    /// response_format), for the splitter to reserve before budgeting transcript lines.
    static func framingTokens(system: String, responseFormatBytes: Int) -> Int {
        let messageCount = (system.isEmpty ? 0 : 1) + 1
        return 256 + 16 * messageCount + (system.utf8.count + responseFormatBytes + 2) / 3
    }

    static func framingTokens(system: String, schemaName: String, schema: ProviderJSON) throws -> Int {
        let format = try responseFormat(schemaName: schemaName, schema: schema)
        return framingTokens(system: system, responseFormatBytes: try encodedByteCount(format))
    }

    static func body(for request: StructuredRequest, maxOutputTokens: Int) throws -> Data {
        let messages = messages(system: request.system, input: request.input)
        let cap = min(request.effectiveOutputCap, maxOutputTokens)
        guard cap > 0 else { throw ProviderError.invalidRequest }
        let format = try responseFormat(schemaName: request.schemaName, schema: request.schema)
        let body: [String: Any] = [
            "messages": messages,
            "max_tokens": cap,
            "response_format": format
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    /// Wrap part request objects under the logical job's kind without re-encoding their bytes as strings.
    static func envelope(kind: HostedJobKind, requestBodies: [Data]) throws -> Data {
        let requests = try requestBodies.map { try JSONSerialization.jsonObject(with: $0, options: []) }
        return try JSONSerialization.data(withJSONObject: ["kind": kind.rawValue, "requests": requests], options: [.sortedKeys])
    }
}
