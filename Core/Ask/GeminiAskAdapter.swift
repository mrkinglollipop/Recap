import Foundation

/// GEM2: questions on Gemini through generateContent (`GeminiNative`). Ask's local tools are function
/// declarations; AskWebSearch's own request is the only one sent with Google Search, as on the other
/// vendors (Audit 2 #19). Each model turn is kept as Google returned it, thought signatures included,
/// and replayed whole with the tool results on the next round; nothing is stored at Google.
struct GeminiAskAdapter {
    func request(for input: AskWireRequest, round: ProviderToolRequest, key: String) throws -> URLRequest {
        guard AIModels.vendor(of: input.model) == .google else { throw ProviderError.invalidRequest }
        var first: [[String: Any]] = [["text": input.inlinedInput]]
        for file in input.attachments where file.text == nil || file.mimeType.lowercased().hasPrefix("image/") {
            first.append(["inlineData": ["mimeType": file.mimeType, "data": file.bytes.base64EncodedString()]])
        }
        var contents = [try JSONSerialization.data(withJSONObject: ["role": "user", "parts": first], options: [.sortedKeys])]
        for turn in round.priorTurns {
            var names: [String: String] = [:]
            for raw in turn.rawOutputs {
                guard let content = try? JSONDecoder().decode(ProviderJSON.self, from: raw), content["role"]?.string == "model" else { throw ProviderError.invalidRequest }
                for part in content["parts"]?.array ?? [] {
                    if let id = part["functionCall"]?["id"]?.string, let name = part["functionCall"]?["name"]?.string { names[id] = name }
                }
                contents.append(raw)
            }
            guard !turn.outputs.isEmpty else { continue }
            let parts: [[String: Any]] = try turn.outputs.map { output -> [String: Any] in
                guard let name = names[output.callID] ?? Self.generatedName(output.callID) else { throw ProviderError.invalidRequest }
                var response: [String: Any] = ["name": name, "response": ["result": output.output]]
                if !output.callID.hasPrefix(Self.generatedPrefix) { response["id"] = output.callID }
                return ["functionResponse": response]
            }
            contents.append(try JSONSerialization.data(withJSONObject: ["role": "user", "parts": parts], options: [.sortedKeys]))
        }
        var tools: [[String: Any]] = []
        if !round.tools.isEmpty {
            var declarations: [[String: Any]] = []
            for tool in round.tools {
                let schema = try ClaudeAPI.foundation(tool.parameters)
                declarations.append(["name": tool.name, "description": tool.description, "parametersJsonSchema": schema])
            }
            tools.append(["functionDeclarations": declarations])
        }
        let web = AskServerTools.includesWeb(round.serverTools)
        if web { tools.append(["googleSearch": [String: Any]()]) }
        let marker = "gem2-contents-" + UUID().uuidString
        var body: [String: Any] = ["systemInstruction": ["parts": [["text": input.instructions]]], "contents": marker,
                                   "generationConfig": GeminiNative.generation(effort: input.effort, model: input.model, maxTokens: GeminiAPI.maxOutputTokens)]
        if !tools.isEmpty { body["tools"] = tools }
        // Google Search beside functions needs its calls kept in the history (tool context circulation).
        if web && !round.tools.isEmpty { body["toolConfig"] = ["includeServerSideToolInvocations": true] }
        var data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        var replay = Data("[".utf8)
        for (index, item) in contents.enumerated() { if index > 0 { replay.append(44) }; replay.append(item) }
        replay.append(93)
        guard let slot = data.range(of: Data("\"\(marker)\"".utf8)) else { throw ProviderError.invalidRequest }
        data.replaceSubrange(slot, with: replay)
        return try GeminiNative.request(model: input.model, key: key, body: data)
    }

    func parseToolRound(status: Int, data: Data, headers: [String: String] = [:], request: AskWireRequest, now: Date = Date()) throws -> ProviderToolRound {
        let root = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .object([:])
        let usage = GeminiNative.usage(root, headers: headers)
        let cost = GeminiNative.cost(root, model: request.model, usage: usage, at: now)
        let responseID = root["responseId"]?.string
        func failure(_ error: ProviderError) -> ProviderFailure { .init(error: error, usage: usage, cost: cost, responseID: responseID) }
        if let error = GeminiAPI.error(status: status, root: root, headers: headers) { throw failure(error) }
        let finished: (ProviderJSON, GeminiNative.Finish)
        do { finished = try GeminiNative.finish(root) } catch let error as ProviderError { throw failure(error) }
        let candidate = finished.0, finish = finished.1
        guard let content = candidate["content"], content["role"]?.string == "model" || content["role"] == nil else { throw failure(.malformedResponse) }
        var calls: [ProviderToolCall] = [], ids = Set<String>(), text = ""
        for (index, part) in (content["parts"]?.array ?? []).enumerated() {
            if let call = part["functionCall"] {
                guard let name = call["name"]?.string, !name.isEmpty else { throw failure(.malformedResponse) }
                let id = call["id"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? Self.generatedPrefix + "\(index)-" + name
                guard ids.insert(id).inserted else { throw failure(.malformedResponse) }
                let arguments = String(decoding: (try? JSONEncoder().encode(call["args"] ?? .object([:]))) ?? Data("{}".utf8), as: UTF8.self)
                calls.append(.init(callID: id, name: name, arguments: arguments))
            } else if let value = part["text"]?.string, part["thought"] != ProviderJSON.bool(true) {
                text += value
            }
        }
        // The turn as Google sent it (role model), so its thought signatures go back unchanged.
        var turn = content
        if case .object(var object) = turn, object["role"] == nil { object["role"] = .string("model"); turn = .object(object) }
        let raw = try JSONEncoder().encode(turn)
        var annotations: [ProviderToolRound.Annotation] = []
        let pages = GeminiNative.pages(root)
        // groundingChunkIndices point into this candidate's own groundingChunks, as Google sent them.
        let chunks = candidate["groundingMetadata"]?["groundingChunks"]?.array ?? []
        for support in candidate["groundingMetadata"]?["groundingSupports"]?.array ?? [] {
            let start = Int(support["segment"]?["startIndex"]?.integer ?? 0), end = Int(support["segment"]?["endIndex"]?.integer ?? 0)
            for index in support["groundingChunkIndices"]?.array ?? [] {
                guard let i = index.integer.map({ Int($0) }), chunks.indices.contains(i), let uri = chunks[i]["web"]?["uri"]?.string else { continue }
                annotations.append(.init(url: uri, title: chunks[i]["web"]?["title"]?.string ?? "", start: start, end: end))
            }
        }
        // A page the search returned but the answer did not cite is still a source of the answer.
        for page in pages where !annotations.contains(where: { $0.url == page.uri }) {
            annotations.append(.init(url: page.uri, title: page.title, start: 0, end: 0))
        }
        return .init(calls: calls, text: text, incomplete: finish == .incomplete, annotations: annotations, images: [], imageTitles: [],
                     files: [], rawOutputs: [raw], usage: usage, cost: cost, responseID: responseID)
    }

    /// A call Google sent without an id is answered by name only.
    static let generatedPrefix = "gem2-call-"
    static func generatedName(_ id: String) -> String? {
        guard id.hasPrefix(generatedPrefix) else { return nil }
        let rest = id.dropFirst(generatedPrefix.count)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        let name = String(rest[rest.index(after: dash)...])
        return name.isEmpty ? nil : name
    }
}
