import Foundation
import os

struct AskProviderAdapter {
    let provider: ProcessingProvider
    static func droppingThinking(from data: Data) throws -> Data {
        guard var message = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return data }
        message["content"] = content.filter {
            !["thinking", "redacted_thinking"].contains($0["type"] as? String ?? "")
        }
        return try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }
    /// Conservative four-UTF8-bytes-per-token estimate with room for output and
    /// Messages framing. Claude 5.5's context window is one million tokens.
    func exceedsContext(_ input: AskWireRequest, prior: [ProviderToolTurn]) -> Bool {
        guard provider == .anthropic else { return false }
        let bytes = input.instructions.utf8.count + input.inlinedInput.utf8.count + input.attachments.reduce(0) { $0 + $1.bytes.count }
            + prior.reduce(0) { total, turn in total + turn.rawOutputs.reduce(0) { $0 + $1.count } + turn.outputs.reduce(0) { $0 + $1.output.utf8.count } }
        return bytes / 4 + 128000 + 16000 > 1_000_000
    }
    func request(for input: AskWireRequest, round: ProviderToolRequest, key: String, streaming: Bool,
                 dropMismatchedThinking: Bool = false) throws -> URLRequest {
        if provider == .google { return try GeminiAskAdapter().request(for: input, round: round, key: key) }
        guard provider == .anthropic else {
            // After an opted-in fallback, retain local tool evidence from previous Claude turns.
            let turns = try round.priorTurns.map { turn -> ProviderToolTurn in
                var raw: [Data] = []
                for data in turn.rawOutputs {
                    let item = try JSONDecoder().decode(ProviderJSON.self, from: data)
                    if item["type"] == nil, let content = item["content"]?.array, item["role"]?.string == "assistant" {
                        for block in content {
                            if block["type"]?.string == "tool_use" {
                                let arguments = String(decoding: try JSONEncoder().encode(block["input"] ?? .object([:])), as: UTF8.self)
                                raw.append(try JSONSerialization.data(withJSONObject: ["type": "function_call", "call_id": block["id"]?.string ?? "", "name": block["name"]?.string ?? "", "arguments": arguments]))
                            } else if block["type"]?.string == "text" {
                                raw.append(try JSONSerialization.data(withJSONObject: ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": block["text"]?.string ?? ""]]]))
                            }
                        }
                    } else { raw.append(data) }
                }
                return .init(rawOutputs: raw, outputs: turn.outputs)
            }
            return try OpenRouterProviderAdapter().request(for: input, round: .init(tools: round.tools, serverTools: round.serverTools, priorTurns: turns), key: key, streaming: streaming)
        }
        // Claude 5's Messages maximum. Streaming is already used, so do not impose an
        // artificial Ask ceiling below the model's supported output.
        guard AIModels.vendor(of: input.model) == .anthropic else { throw ProviderError.invalidRequest }
        let declaredOutputTokens = AIModels.maxOutputTokens(model: input.model)
        // Catalog context metadata is also a hard upper bound for output. This keeps a
        // future 64K picker entry safe even before it gains a more specific table row.
        let maxOutputTokens = min(declaredOutputTokens, Int(input.snapshot?.contextLength ?? Int64(declaredOutputTokens)))
        var body = try ClaudeAPI.base(model: input.model, system: input.instructions, effort: input.effort, maxTokens: maxOutputTokens)
        if dropMismatchedThinking {
            // block_binding is accepted only with thinking on, so state the type explicitly.
            body["thinking"] = ["type": "adaptive", "block_binding": ["prefix_mismatch_behavior": "drop_block"]]
        }
        var first: [[String: Any]] = [["type": "text", "text": input.inlinedInput]]
        for file in input.attachments {
            if file.mimeType.hasPrefix("image/") {
                first.append(["type": "image", "source": ["type": "base64", "media_type": file.mimeType, "data": file.bytes.base64EncodedString()]])
            } else if file.mimeType == "application/pdf" {
                first.append(["type": "document", "source": ["type": "base64", "media_type": "application/pdf", "data": file.bytes.base64EncodedString()]])
            } else if file.text == nil { throw ProviderError.unsupportedAttachment }
        }
        var messages = [try JSONSerialization.data(withJSONObject: ["role": "user", "content": first], options: [.sortedKeys])]
        for turn in round.priorTurns {
            guard turn.rawOutputs.allSatisfy(ProviderRawJSON.isObject) else { throw ProviderError.invalidRequest }
            messages += turn.rawOutputs
            if !turn.outputs.isEmpty {
                messages.append(try JSONSerialization.data(withJSONObject: ["role": "user", "content": turn.outputs.map { ["type": "tool_result", "tool_use_id": $0.callID, "content": $0.output] }], options: [.sortedKeys]))
            }
        }
        // Keep the system breakpoint from ClaudeAPI.base and move the single message
        // breakpoint to the newest content block on every round. Thus everything before
        // the latest message (including large tool results) is eligible for a cache read.
        if let last = messages.indices.reversed().first(where: { index in
               guard let object = try? JSONSerialization.jsonObject(with: messages[index]),
                     let message = object as? [String: Any] else { return false }
               return message["role"] as? String == "user"
           }),
           var message = try JSONSerialization.jsonObject(with: messages[last]) as? [String: Any],
           var content = message["content"] as? [[String: Any]], !content.isEmpty {
            content[content.count - 1]["cache_control"] = ["type": "ephemeral"]
            message["content"] = content
            messages[last] = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        }
        let marker = "cla1-messages-" + UUID().uuidString
        body["messages"] = marker; body["stream"] = streaming
        // The Messages API accepts at most 20 strict tools per request and rejects the whole
        // request above that, so only the tools Ask uses on nearly every question are strict.
        // Every tool's arguments are still checked locally (exact keys and types) before it runs.
        var tools: [[String: Any]] = try round.tools.map { tool in
            var entry: [String: Any] = ["name": tool.name, "description": tool.description, "input_schema": try ClaudeAPI.foundation(tool.parameters)]
            if AskTools.strictTools.contains(tool.name) { entry["strict"] = true }
            return entry
        }
        // Hosted web search and fetch only on AskWebSearch's own request, whose input is one query
        // already checked in code (Audit 2 #19). Other providers' hosted tools have no Claude equivalent.
        if AskServerTools.includesWeb(round.serverTools) {
            tools += [["type": "web_search_20260209", "name": "web_search", "max_uses": AskWebSearch.maxSearches], ["type": "web_fetch_20260209", "name": "web_fetch"]]
        }
        body["tools"] = tools; body["tool_choice"] = ["type": "auto"]
        var wire = try ClaudeAPI.request(body: body, key: key)
        if dropMismatchedThinking {
            // Append, never replace: the server-side fallback beta must stay with `fallbacks`.
            wire.addValue("thinking-binding-controls-2026-08-01", forHTTPHeaderField: "anthropic-beta")
        }
        var replay = Data("[".utf8)
        for (index, message) in messages.enumerated() { if index > 0 { replay.append(44) }; replay.append(message) }
        replay.append(93)
        guard var bytes = wire.httpBody, let slot = bytes.range(of: Data("\"\(marker)\"".utf8)) else { throw ProviderError.invalidRequest }
        bytes.replaceSubrange(slot, with: replay); wire.httpBody = bytes
        return wire
    }
    func parseToolRound(status: Int, data: Data, headers: [String: String] = [:], request: AskWireRequest) throws -> ProviderToolRound {
        if provider == .google { return try GeminiAskAdapter().parseToolRound(status: status, data: data, headers: headers, request: request) }
        guard provider == .anthropic else { return try OpenRouterProviderAdapter().parseToolRound(status: status, data: data, headers: headers, request: request) }
        let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
        let (usage, tokenCost) = ClaudeAPI.metadata(root, headers: headers, model: request.model)
        var cost = tokenCost
        if let search = root["usage"]?["server_tool_use"]?["web_search_requests"]?.integer, let amount = cost.microUSD {
            cost = .init(microUSD: amount + search * 10000, source: .priceTable)
        }
        let requestID = headers.first { $0.key.lowercased() == "request-id" || $0.key.lowercased() == "x-request-id" }?.value
        let providerType = root["error"]?["type"]?.string ?? ""
        let providerMessage = root["error"]?["message"]?.string?.replacingOccurrences(of: "\n", with: " ") ?? ""
        func failure(_ error: ProviderError, refusal: Bool = false) -> ProviderFailure {
            let fields = ["type": refusal ? "refusal" : providerType, "message": providerMessage, "request_id": requestID ?? ""]
            let detail = try? String(decoding: JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
            if refusal || !providerType.isEmpty || !providerMessage.isEmpty || requestID != nil {
                Logger(subsystem: RecapIdentity.logSubsystem, category: "Ask").error("Claude error type=\(providerType, privacy: .public) message=\(providerMessage, privacy: .public) request-id=\(requestID ?? "", privacy: .public)")
            }
            return .init(error: error, usage: usage, cost: cost, responseID: root["id"]?.string, detail: detail)
        }
        if let error = ClaudeAPI.error(status: status, root: root, headers: headers) { throw failure(error) }
        let stop = root["stop_reason"]?.string
        if stop == "refusal" { throw failure(.rejected(status: 200), refusal: true) }
        guard ["end_turn", "tool_use", "max_tokens", "model_context_window_exceeded", "pause_turn"].contains(stop ?? ""), let blocks = root["content"]?.array else { throw failure(.malformedResponse) }
        var calls: [ProviderToolCall] = [], ids = Set<String>(), text = "", annotations: [ProviderToolRound.Annotation] = []
        let boundary = blocks.lastIndex { $0["type"]?.string == "fallback" }
        for (index, block) in blocks.enumerated() {
            if let boundary, index < boundary, block["type"]?.string == "tool_use" { continue }
            if block["type"]?.string == "text" {
                text += block["text"]?.string ?? ""
                for citation in block["citations"]?.array ?? [] {
                    if let url = citation["url"]?.string { annotations.append(.init(url: url, title: citation["title"]?.string ?? url, start: 0, end: 0)) }
                }
            }
            if block["type"]?.string == "tool_use", !["max_tokens", "model_context_window_exceeded"].contains(stop ?? "") {
                guard let id = block["id"]?.string, ids.insert(id).inserted, let name = block["name"]?.string, let input = block["input"] else { throw failure(.malformedResponse) }
                calls.append(.init(callID: id, name: name, arguments: String(decoding: try JSONEncoder().encode(input), as: UTF8.self)))
            }
        }
        // Keep all thinking/signature/server-tool blocks intact for the next Messages turn.
        let content = try ClaudeRawMessage.contentMessage(data, dropClientToolUses: ["max_tokens", "model_context_window_exceeded"].contains(stop ?? ""))
        var result = ProviderToolRound(calls: calls, text: text, incomplete: ["max_tokens", "model_context_window_exceeded"].contains(stop ?? ""), annotations: annotations,
            images: [], imageTitles: [], files: [], rawOutputs: [content], usage: usage, cost: cost, responseID: root["id"]?.string, continuation: stop == "pause_turn" && calls.isEmpty)
        result.contextWindowExceeded = stop == "model_context_window_exceeded"
        return result
    }
    func containerFileRequest(_ file: ProviderToolRound.ShellFile, key: String) throws -> URLRequest {
        try OpenRouterProviderAdapter().containerFileRequest(file, key: key)
    }
}
private enum ClaudeRawMessage {
    static func contentMessage(_ data: Data, dropClientToolUses: Bool = false) throws -> Data {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let content = root["content"] else { throw ProviderError.malformedResponse }
        // Preserve block bytes (especially thinking signatures), including order and escapes.
        guard let blocks = ProviderRawJSON.arrayElements(data, key: "content") else { throw ProviderError.malformedResponse }
        _ = content
        let decoded = try JSONDecoder().decode(ProviderJSON.self, from: data)["content"]?.array ?? []
        let replay = blocks.enumerated().filter { index, _ in
            let block = decoded[index], type = block["type"]?.string ?? ""
            if type == "text", (block["text"]?.string ?? "").isEmpty { return false }
            if dropClientToolUses, type == "tool_use" { return false }
            // A signed thinking block binds every preceding request byte and the complete
            // assistant turn. In particular, never rewrite the response at a fallback
            // boundary: doing so makes the next round fail deterministically.
            return true
        }.map(\.element)
        var result = Data("{\"role\":\"assistant\",\"content\":[".utf8)
        for (index, block) in replay.enumerated() { if index > 0 { result.append(44) }; result.append(block) }
        result.append(contentsOf: Data("]}".utf8)); return result
    }
}

/// Claude Messages SSE events share the existing byte-safe SSE framer.
struct ClaudeMessageStream {
    private var message: [String: Any] = [:]
    private var blocks: [Int: [String: Any]] = [:]
    private var json: [Int: String] = [:]
    private(set) var text = ""
    private(set) var response: Data?
    private(set) var terminal = false
    mutating func accept(_ event: [String: Any]) throws {
        let index = event["index"] as? Int ?? 0
        switch event["type"] as? String {
        case "message_start": message = event["message"] as? [String: Any] ?? [:]
        case "content_block_start":
            blocks[index] = event["content_block"] as? [String: Any]
            if blocks[index]?["type"] as? String == "fallback", let to = blocks[index]?["to"] as? [String: Any], let model = to["model"] { message["model"] = model }
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any] ?? [:]
            switch delta["type"] as? String {
            case "text_delta":
                let value = delta["text"] as? String ?? ""
                blocks[index, default: [:]]["text"] = (blocks[index]?["text"] as? String ?? "") + value; text += value
            case "input_json_delta": json[index, default: ""] += delta["partial_json"] as? String ?? ""
            case "thinking_delta": blocks[index, default: [:]]["thinking"] = (blocks[index]?["thinking"] as? String ?? "") + (delta["thinking"] as? String ?? "")
            case "signature_delta": blocks[index, default: [:]]["signature"] = (blocks[index]?["signature"] as? String ?? "") + (delta["signature"] as? String ?? "")
            default: break
            }
        case "content_block_stop":
            if let input = json[index] { blocks[index]?["input"] = try JSONSerialization.jsonObject(with: Data(input.utf8)) }
        case "message_delta":
            for (key, value) in event["delta"] as? [String: Any] ?? [:] { message[key] = value }
            var usage = message["usage"] as? [String: Any] ?? [:]
            for (key, value) in event["usage"] as? [String: Any] ?? [:] { usage[key] = value }
            message["usage"] = usage
        case "message_stop":
            message["content"] = blocks.keys.sorted().compactMap { blocks[$0] }
            if message["stop_reason"] as? String == "refusal" { text = "" }
            response = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]); terminal = true
        case "error":
            let root = ProviderJSON.object(["error": (try? JSONDecoder().decode(ProviderJSON.self, from: JSONSerialization.data(withJSONObject: event["error"] ?? [:]))) ?? .object([:])])
            throw ClaudeAPI.error(status: 500, root: root) ?? ProviderError.transport
        default: break
        }
    }
}
