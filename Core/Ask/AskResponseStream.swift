import Foundation

/// Frame SSE before decoding UTF-8: a scalar may span any number of network chunks.
struct AskSSEDecoder {
    private static let maximumLineBytes = 1 * 1024 * 1024
    private static let maximumEventBytes = 2 * 1024 * 1024
    private var line = Data()
    private var fields: [Data] = []
    private var eventBytes = 0
    private var afterCR = false
    private var firstLine = true
    private(set) var done = false
    mutating func append(_ bytes: Data) throws -> [Data] {
        var events: [Data] = []
        for byte in bytes where !done {
            if afterCR { afterCR = false; if byte == 10 { continue } }
            if byte == 10 || byte == 13 {
                try endLine(into: &events)
                afterCR = byte == 13
            } else {
                guard line.count < Self.maximumLineBytes else { throw ProviderError.malformedResponse }
                line.append(byte)
            }
        }
        return events
    }
    mutating func finish() throws -> [Data] {
        var events: [Data] = []
        if !line.isEmpty { try endLine(into: &events) }
        try dispatch(into: &events)
        return events
    }
    private mutating func endLine(into events: inout [Data]) throws {
        defer { line.removeAll(keepingCapacity: true); firstLine = false }
        if firstLine, line.starts(with: [0xEF, 0xBB, 0xBF]) { line.removeFirst(3) }
        guard String(data: line, encoding: .utf8) != nil else { throw ProviderError.malformedResponse }
        if line.isEmpty { try dispatch(into: &events) }
        else if line.starts(with: Data("data:".utf8)) {
            var value = Data(line.dropFirst(5))
            if value.first == 32 { value.removeFirst() }
            let separatorBytes = fields.isEmpty ? 0 : 1
            guard value.count <= Self.maximumEventBytes - separatorBytes else { throw ProviderError.malformedResponse }
            let addedBytes = value.count + separatorBytes
            guard eventBytes <= Self.maximumEventBytes - addedBytes else { throw ProviderError.malformedResponse }
            eventBytes += addedBytes
            fields.append(value)
        }
        // Comments, event/id/retry fields and keep-alives carry no JSON payload.
    }
    private mutating func dispatch(into events: inout [Data]) throws {
        guard !fields.isEmpty else { return }
        let payload = fields.enumerated().reduce(into: Data()) { result, item in
            if item.offset > 0 { result.append(10) }; result.append(item.element)
        }
        fields.removeAll(keepingCapacity: true)
        eventBytes = 0
        if payload == Data("[DONE]".utf8) { done = true }
        else { events.append(payload) }
    }
}

/// Responses events, including OpenRouter's response.done/content_part.delta aliases.
/// Completed raw items are retained byte-for-byte for reasoning/server-tool replay.
struct AskResponseStream {
    private static let maximumTextBytes = 4 * 1024 * 1024
    private static let maximumItems = 64
    private(set) var text = ""
    private(set) var response: Data?
    private var items: [Int: Data] = [:]
    private var arguments: [Int: String] = [:]
    private var started: [Int: [String: Any]] = [:]
    private var parts: [String: String] = [:]
    private var metadata: [String: Any] = [:]
    private var claude = ClaudeMessageStream()
    private(set) var terminal = false

    mutating func accept(_ payload: Data) throws {
        guard payload.count <= 2 * 1024 * 1024 else { throw ProviderError.malformedResponse }
        guard let event = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else { throw ProviderError.malformedResponse }
        let type = event["type"] as? String ?? ""
        if type.hasPrefix("message_") || type.hasPrefix("content_block_") || type == "ping" || type == "error" {
            try claude.accept(event); text = claude.text; response = claude.response; terminal = claude.terminal; return
        }
        let index = event["output_index"] as? Int ?? 0
        switch type {
        case "response.created", "response.in_progress":
            if let value = event["response"] as? [String: Any] { metadata = value }
        case "response.output_text.delta", "response.content_part.delta":
            guard let delta = event["delta"] as? String else { throw ProviderError.malformedResponse }
            let key = "\(index):\(event["content_index"] as? Int ?? 0)"
            parts[key, default: ""] += delta
            text += delta
            guard text.utf8.count <= Self.maximumTextBytes else { throw ProviderError.malformedResponse }
        case "response.output_item.added":
            guard started.count < Self.maximumItems || started[index] != nil else { throw ProviderError.malformedResponse }
            if let item = event["item"] as? [String: Any] { started[index] = item }
        case "response.function_call_arguments.delta":
            guard let delta = event["delta"] as? String else { throw ProviderError.malformedResponse }
            arguments[index, default: ""] += delta
        case "response.function_call_arguments.done":
            if let value = event["arguments"] as? String { arguments[index] = value }
        case "response.output_item.done":
            guard items.count < Self.maximumItems || items[index] != nil else { throw ProviderError.malformedResponse }
            guard let item = ProviderRawJSON.object(payload, key: "item") else { throw ProviderError.malformedResponse }
            items[index] = item
        case "response.completed", "response.done", "response.incomplete", "response.failed":
            guard let raw = ProviderRawJSON.object(payload, key: "response"),
                  let root = event["response"] as? [String: Any] else { throw ProviderError.malformedResponse }
            terminal = true
            if root["output"] != nil { response = raw }
            else {
                // Some Responses providers send only metadata at response.done.
                var root = root
                if root["status"] == nil { root["status"] = type == "response.incomplete" ? "incomplete" : type == "response.failed" ? "failed" : "completed" }
                for (i, var item) in started where items[i] == nil {
                    if item["type"] as? String == "function_call" {
                        item["arguments"] = arguments[i] ?? item["arguments"] ?? ""
                    } else if item["type"] as? String == "message" {
                        let prefix = "\(i):"
                        item["content"] = parts.keys.filter { $0.hasPrefix(prefix) }.sorted {
                            Int($0.split(separator: ":")[1])! < Int($1.split(separator: ":")[1])!
                        }.map { ["type": "output_text", "text": parts[$0]!] }
                    }
                    items[i] = try JSONSerialization.data(withJSONObject: item)
                }
                var head = try JSONSerialization.data(withJSONObject: root)
                head.removeLast()
                head.append(contentsOf: ",\"output\":[".utf8)
                for (offset, i) in items.keys.sorted().enumerated() {
                    if offset > 0 { head.append(44) }; head.append(items[i]!)
                }
                head.append(contentsOf: "]}".utf8)
                response = head
            }
        case "error":
            // Preserve any supplied usage on a provider's mid-stream error.
            var root = metadata
            root["error"] = event["error"] ?? event
            root["status"] = "failed"; root["output"] = []
            if let usage = event["usage"] { root["usage"] = usage }
            response = try JSONSerialization.data(withJSONObject: root)
            terminal = true
        default: break
        }
    }
    static func rejectsStreaming(status: Int, data: Data) -> Bool {
        guard [400, 422, 501].contains(status),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return false }
        let message = ((error["message"] as? String ?? "") + " " + (error["param"] as? String ?? "")).lowercased()
        return message.contains("stream") && ["unsupported", "not supported", "does not support", "not support", "reject", "not allowed"].contains(where: message.contains)
    }
}
