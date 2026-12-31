import Foundation

/// The OpenAI-compatible version of Ask's history. Only text attachments are inlined; images
/// and other binary files will be refused before a personal-model question is sent.
enum OwnModelAskWire {
    struct Turn {
        let text: String?
        let calls: [OwnModelClient.ChatChoice.ToolCall]
        let outputs: [ProviderToolTurn.Output]
    }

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
            ["role": "system", "content": request.instructions], ["role": "user", "content": request.inlinedInput]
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