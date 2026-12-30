import Foundation

/// The hosted relay accepts only Chat Completions messages, optional max_tokens and response_format.
/// The phone still chooses prompts and strict schemas; the server owns upstream model and credentials.
enum HostedChatWire {
    static func body(for request: StructuredRequest, maxOutputTokens: Int) throws -> Data {
        var messages: [[String: Any]] = []
        if !request.system.isEmpty { messages.append(["role": "system", "content": request.system]) }
        // Hosted v1 is text only; photo identifiers are never expanded into image blocks here.
        messages.append(["role": "user", "content": request.input])
        let cap = min(request.effectiveOutputCap, maxOutputTokens)
        guard cap > 0 else { throw ProviderError.invalidRequest }
        let schema = try ClaudeAPI.foundation(request.schema)
        let body: [String: Any] = [
            "messages": messages,
            "max_tokens": cap,
            "response_format": ["type": "json_schema", "json_schema": [
                "name": request.schemaName, "strict": true, "schema": schema
            ]]
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    /// Wrap part request objects under the logical job's kind without re-encoding their bytes as strings.
    static func envelope(kind: HostedJobKind, requestBodies: [Data]) throws -> Data {
        let requests = try requestBodies.map { try JSONSerialization.jsonObject(with: $0, options: []) }
        return try JSONSerialization.data(withJSONObject: ["kind": kind.rawValue, "requests": requests], options: [.sortedKeys])
    }
}
