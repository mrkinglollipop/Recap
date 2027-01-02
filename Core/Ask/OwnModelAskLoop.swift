import Foundation
import GRDB

/// Own Model Ask uses the same on-phone tools, citations and exchange apply as other Ask routes.
struct OwnModelAskLoop {
    enum State: Equatable {
        case answered, incomplete, cancelled, exchangeGone, failed(OwnModelError)
    }
    struct Reply {
        let state: State
        let text: String
        let refs: [String: AskStore.Anchor]
        let receipt: AskToolLoop.Receipt?
        var contextInputs: [AskContextInput] = []
    }

    let database: RecapDatabase
    let asks: AskStore
    let tools: AskTools
    let profile: OwnModelProfile
    let client: OwnModelClient
    var permitsSend: @Sendable () throws -> Bool = { true }
    var progress: @Sendable (AskToolLoop.Progress) async -> Void = { _ in }

    static func errorDetail(_ error: OwnModelError) -> String? {
        let reason = switch error {
        case .doesNotUseTools: "tools"
        case .unreachable: "offline"
        default: "other"
        }
        guard let data = try? JSONSerialization.data(withJSONObject: [
            "type": "own_model", "reason": reason, "message": error.errorDescription ?? "Try again."
        ])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func run(exchangeID: Int64, exchangeUID: String, request: AskWireRequest, initialInputs: [AskContextInput] = []) async -> Reply {
        var state = AskTools.State(), text = "", steps: [AskActivity.Step] = []
        var prior: [OwnModelAskWire.Turn] = []
        var receipt: AskToolLoop.Receipt?
        let client = client.gated {
            guard try permitsSend() else { throw OwnModelError.selectionChanged }
            guard try database.queue.read({ db in
                try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'",
                                  arguments: [exchangeID, exchangeUID]) == true
            }) else { throw AskStore.StoreError.notFound }
            return true
        }

        func outcome(_ result: State, receipt finished: AskToolLoop.Receipt? = nil) -> Reply {
            .init(state: result, text: text, refs: state.refs, receipt: finished, contextInputs: state.contextInputs)
        }
        func checkGate() throws {
            try Task.checkCancellation()
            guard try permitsSend() else { throw OwnModelError.selectionChanged }
            let exists = try database.queue.read { db in
                try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'",
                                  arguments: [exchangeID, exchangeUID]) == true
            }
            guard exists else { throw AskStore.StoreError.notFound }
        }
        func report(_ phrase: String) async {
            await progress(.init(phrase: phrase, costMicroUSD: 0, hasUnknownCost: false, steps: steps))
        }
        func attempt() throws -> AskToolLoop.Receipt {
            let id = try database.queue.write { db in
                try asks.beginAttempt(db, exchangeID: exchangeID, exchangeUID: exchangeUID, provider: ProcessingProvider.ownModel.rawValue,
                                      model: "Your Own Model")
            }
            return .init(id: id, usage: ProviderUsage(), cost: .init(microUSD: 0, source: .provider), responseID: nil)
        }
        func close(_ attempt: AskToolLoop.Receipt, state: AskStore.AttemptOutcome, error: OwnModelError? = nil) {
            _ = try? database.queue.write { db in
                try asks.closeAttempt(db, attemptID: attempt.id, outcome: state, usage: attempt.usage, cost: attempt.cost,
                                      responseID: nil, errorDetail: error.flatMap(Self.errorDetail))
            }
        }
        do {
            try checkGate()
            guard request.attachments.allSatisfy({ $0.text != nil }) else { throw OwnModelError.textOnly }
            guard profile.model.toolCalls != false else { throw OwnModelError.doesNotUseTools }
            await report("Checking your model")
            try checkGate()
            let model = try await client.metadata(profile.model, endpoint: profile.endpoint, key: profile.key, allowWarmup: true)
            try checkGate()
            try await client.checkTools(profile.endpoint, key: profile.key, model: model)
            try checkGate()
            var definitions = AskTools.personalDefinitions
            func body() throws -> [String: Any] {
                try OwnModelAskWire.body(request: request, selectedModel: model.id, context: model.context, tools: definitions, prior: prior)
            }
            do { _ = try body() }
            catch OwnModelError.contextLimit {
                // A shorter tool catalogue leaves room for the original question on small models;
                // never silently lose the question or tool results. The read tools still work.
                definitions = definitions.filter { ["search", "read", "list"].contains($0.name) }
                _ = try body()
            }
            let offered = Set(definitions.map(\.name))
            for round in 0..<12 {
                try checkGate()
                let payload = try body()
                let current = try attempt()
                receipt = current
                await report("Thinking")
                try checkGate()
                let response = try await client.chat(profile.endpoint, key: profile.key, body: payload, runtime: model.runtime)
                try checkGate()
                try OwnModelClient.requireUnclippedPrompt(response, context: model.context, outputCap: payload["max_tokens"] as? Int ?? 0)
                let answer = response.message.content ?? ""
                let calls: [OwnModelClient.ChatChoice.ToolCall]
                let replayText: String?
                switch response.finishReason ?? "" {
                case "stop", "length":
                    if response.message.hasReasoning, answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw OwnModelError.thinkingOnly
                    }
                    switch OwnModelAskWire.textualCall(answer, offered: offered) {
                    case .leakage:
                        throw OwnModelError.invalidReply
                    case .call(let name, let arguments):
                        calls = [.init(id: "own-text-\(round + 1)", type: "function",
                                       function: .init(name: name, arguments: arguments))]
                        replayText = nil
                    case .none:
                        guard response.finishReason == "length" || !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw OwnModelError.invalidReply
                        }
                        text = answer
                        return outcome(response.finishReason == "stop" ? .answered : .incomplete, receipt: current)
                    }
                case "tool_calls":
                    guard let native = response.message.toolCalls, !native.isEmpty else { throw OwnModelError.invalidReply }
                    calls = native
                    replayText = response.message.content
                default:
                    throw OwnModelError.invalidReply
                }
                guard calls.allSatisfy({ $0.type == "function" && !$0.id.isEmpty && offered.contains($0.function.name) }),
                      Set(calls.map(\.id)).count == calls.count else { throw OwnModelError.invalidReply }
                var outputs: [ProviderToolTurn.Output] = []
                state.fileInputs = state.personalInputs(initial: initialInputs)
                state.fileRefs = state.refs
                for call in calls {
                    try checkGate()
                    let tool = AskTools.personalCall(ProviderToolCall(callID: call.id, name: call.function.name,
                                                                      arguments: call.function.arguments))
                    await report(AskToolLoop.phrase(tool.name))
                    try checkGate()
                    let result = try await tools.runAsync(call: tool, exchangeID: exchangeID, exchangeUID: exchangeUID, state: &state)
                    try checkGate()
                    outputs.append(.init(callID: call.id, output: result))
                    if let step = AskActivity.step(call: tool, output: result) { steps.append(step) }
                }
                prior.append(.init(text: replayText, calls: calls, outputs: outputs))
                close(current, state: .ok)
                receipt = nil
            }
            return outcome(.incomplete)
        } catch is CancellationError {
            if let receipt { close(receipt, state: .cancelled) }
            return outcome(.cancelled)
        } catch AskStore.StoreError.notFound {
            if let receipt { close(receipt, state: .cancelled) }
            return outcome(.exchangeGone)
        } catch {
            let failure = (error as? OwnModelError) ?? .invalidReply
            if let failed = receipt ?? (try? attempt()) { close(failed, state: .error, error: failure) }
            return outcome(.failed(failure))
        }
    }
}
