import Foundation
import GRDB

/// Ask through Recap Cloud's hosted relay. Phone tools, confirmations, citations, history and persistence stay
/// exactly where they are on the personal-key path; the relay only returns each model round.
struct HostedAskLoop {
    let database: RecapDatabase
    let asks: AskStore
    let tools: AskTools
    let http: any AskHTTP
    let hosted: HostedAskContext
    var progress: @Sendable (AskToolLoop.Progress) async -> Void = { _ in }

    private static let maximumRounds = 12
    private static let hostedModel = "Recap Cloud"

    func run(exchangeID: Int64, exchangeUID: String, request: AskWireRequest, scope: AskStore.Scope,
             historySources: [AskStore.Anchor] = [],
             historyScopes: HostedAskScopes = .init(),
             hadAttachments: Bool = false,
             rebuildRequest: (() throws -> HostedAskRequest)? = nil) async -> AskToolLoop.Outcome {
        var prior: [ProviderToolTurn] = [], state = AskTools.State(), text = "", steps: [AskActivity.Step] = []
        var active: Int64?, activeReceipt: AskToolLoop.Receipt?
        var streaming = false, rounds = 0
        var currentRequest = request
        var historyAnchors: [AskStore.Anchor] = []
        var historyKeys = Set<AnchorKey>()
        var priorScopes = historyScopes
        var usedAttachments = hadAttachments
        func addHistoryAnchors(_ sources: [AskStore.Anchor]) {
            for source in sources where historyKeys.insert(AnchorKey(source)).inserted { historyAnchors.append(source) }
        }
        addHistoryAnchors(historySources)
        let toolDefinitions = tools.availableDefinitions
        let eligibility = HostedConversationEligibility(joinedAt: hosted.joinedAt)
        let hasOlderConversations = (try? read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM conversation WHERE start_time<=? AND state!='merged')",
                              arguments: [hosted.joinedAt])
        }) == true
        let isFirstAnswered = (try? read { db in
            try Bool.fetchOne(db, sql: """
                SELECT NOT EXISTS(SELECT 1 FROM ask_exchange e JOIN ask_exchange current ON current.id=?
                    WHERE e.thread_id=current.thread_id AND e.id<current.id AND e.hosted=1 AND e.state='answered')
                """, arguments: [exchangeID])
        }) == true
        let showOlderNotice = hasOlderConversations && isFirstAnswered

        func recheckEvidence() throws {
            try AskPrompt(database: database).checkHostedScope(scope, joinedAt: hosted.joinedAt)
            try read { db in
                let changed = HostedAskFailure(message: "A conversation changed. Your question was stopped.", notice: nil)
                let toolScopes = HostedAskScopes(conversations: state.hostedConversations, summaryRuns: state.hostedSummaryRuns)
                guard try toolScopes.eligible(db, eligibility), try priorScopes.eligible(db, eligibility) else { throw changed }
                for anchor in state.refs.values {
                    guard try eligibility.safeSpan(db, start: anchor.startTime, end: anchor.endTime, segment: anchor.segmentID) else { throw changed }
                }
                for anchor in historyAnchors {
                    guard try eligibility.safeSpan(db, start: anchor.startTime, end: anchor.endTime, segment: anchor.segmentID) else { throw changed }
                }
            }
        }
        let maxTokens = max(1, min(16_000, hosted.limit.maxOutputTokens))
        let hostedExchangeID = hosted.exchangeID

        func outcome(_ value: AskToolLoop.State, _ receipt: AskToolLoop.Receipt? = nil) -> AskToolLoop.Outcome {
            let displayed: String
            if case .answered = value, showOlderNotice {
                displayed = HostedConversationEligibility.beforeJoinNotice + "\n\n" + text
            } else { displayed = text }
            var scopes = priorScopes
            scopes.formUnion(.init(conversations: state.hostedConversations, summaryRuns: state.hostedSummaryRuns))
            return .init(state: value, text: displayed, refs: state.refs, finalAttempt: receipt, hostedExchangeID: hostedExchangeID,
                         historySources: historyAnchors + Array(state.refs.values), historyScopes: scopes,
                         hadHostedAttachments: usedAttachments)
        }
        func report(_ phrase: String) async {
            await progress(.init(phrase: phrase, costMicroUSD: 0, hasUnknownCost: false, steps: steps, isStreaming: streaming))
        }
        func exists(_ db: Database) throws -> Bool {
            try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true
        }
        func detail(_ message: String) -> String? {
            try? String(decoding: JSONSerialization.data(withJSONObject: ["type": "hosted", "message": message], options: [.sortedKeys]), as: UTF8.self)
        }
        func close(_ receipt: AskToolLoop.Receipt, _ result: AskStore.AttemptOutcome, detail: String? = nil) throws {
            _ = try write { db in
                try asks.closeAttempt(db, attemptID: receipt.id, outcome: result, usage: receipt.usage, cost: receipt.cost,
                                      responseID: receipt.responseID, errorDetail: detail)
            }
        }
        func failActive(_ failure: HostedAskFailure) {
            guard let id = active else { return }
            let receipt = activeReceipt ?? .init(id: id, usage: .init(), cost: .init(microUSD: 0, source: .priceTable), responseID: nil)
            try? close(receipt, .error, detail: detail(failure.message))
            active = nil; activeReceipt = nil
        }
        func recordFailureAttempt(_ failure: HostedAskFailure) {
            if active != nil { failActive(failure); return }
            guard let id = try? write({ db in
                try asks.beginAttempt(db, exchangeID: exchangeID, exchangeUID: exchangeUID, provider: "hosted", model: Self.hostedModel)
            }) else { return }
            try? close(.init(id: id, usage: .init(), cost: .init(microUSD: 0, source: .priceTable), responseID: nil),
                       .error, detail: detail(failure.message))
        }
        func stopActive(_ result: AskStore.AttemptOutcome) {
            guard let id = active else { return }
            let receipt = activeReceipt ?? .init(id: id, usage: .init(), cost: .init(microUSD: 0, source: .priceTable), responseID: nil)
            try? close(receipt, result, detail: nil)
            active = nil; activeReceipt = nil
        }

        /// Condense older tool results on the phone, never with a separate paid call, and never above the relay's limits.
        func preparedBody() throws -> Data {
            let functions = try HostedAskWire.functionTools(toolDefinitions)
            func check() throws -> (Bool, Data) {
                let messages = try HostedAskWire.messages(request: currentRequest, priorTurns: prior)
                let body = try HostedAskWire.body(request: currentRequest, priorTurns: prior, tools: toolDefinitions, maxTokens: maxTokens)
                return (HostedAskWire.fits(body: body, messages: messages, tools: functions, limit: hosted.limit), body)
            }
            var (fits, body) = try check()
            if fits { return body }
            for index in prior.indices where !prior[index].outputs.isEmpty {
                let outputs = prior[index].outputs.map { output -> ProviderToolTurn.Output in
                    guard output.output.count > 600, !output.output.hasPrefix("[Older tool evidence condensed locally") else { return output }
                    return .init(callID: output.callID, output: String(output.output.prefix(600)) + "\n[Older tool evidence condensed locally]")
                }
                prior[index] = .init(rawOutputs: prior[index].rawOutputs, outputs: outputs)
                (fits, body) = try check()
                if fits { return body }
            }
            while !prior.isEmpty {
                prior.removeFirst()
                (fits, body) = try check()
                if fits { return body }
            }
            throw HostedAskFailure(message: "This question is too long for Recap Cloud. Ask about a shorter span.", notice: nil)
        }

        do {
            while true {
                guard rounds < Self.maximumRounds else { return outcome(.incomplete) }
                let roundNumber = rounds
                rounds += 1
                try Task.checkCancellation()
                let sendGate = hosted.gate()
                guard case .proceed = sendGate else {
                    if case .stopped(let failure) = sendGate { throw failure }
                    throw HostedAskFailure(message: "Recap Cloud is off. Your question was stopped.", notice: nil)
                }
                guard try read(exists) else { return outcome(.exchangeGone) }
                if let rebuildRequest {
                    let rebuilt = try rebuildRequest()
                    currentRequest = rebuilt.request
                    addHistoryAnchors(rebuilt.historySources)
                    priorScopes.formUnion(rebuilt.historyScopes)
                    usedAttachments = usedAttachments || rebuilt.hadAttachments
                }
                let body = try preparedBody()
                active = try write { db in
                    guard try exists(db) else { throw AskStore.StoreError.notFound }
                    return try asks.beginAttempt(db, exchangeID: exchangeID, exchangeUID: exchangeUID, provider: "hosted", model: Self.hostedModel)
                }
                activeReceipt = nil
                await report("Thinking")
                try Task.checkCancellation()
                try recheckEvidence()
                let sendGateAgain = hosted.gate()
                guard case .proceed(let token) = sendGateAgain else {
                    if case .stopped(let failure) = sendGateAgain { throw failure }
                    throw HostedAskFailure(message: "Recap Cloud is off. Your question was stopped.", notice: nil)
                }
                let wire = HostedAskWire.request(context: hosted, token: token, round: roundNumber, body: body)
                let baseText = text
                var decoder = AskSSEDecoder(), stream = HostedChatStream(), data = Data()
                var lastUpdate = ContinuousClock.now - .seconds(1)
                func keepPartial() async throws {
                    text = baseText + (baseText.isEmpty || stream.text.isEmpty ? "" : "\n\n") + stream.text
                    try write { db in
                        guard try exists(db) else { throw AskStore.StoreError.notFound }
                        try AskService.keep(db, asks: asks, exchangeID: exchangeID, uid: exchangeUID, text: text, refs: state.refs)
                    }
                    await report("Writing the answer")
                }
                func consume(_ payload: Data) async throws {
                    try stream.accept(payload)
                    if !stream.text.isEmpty {
                        streaming = true
                        text = baseText + (baseText.isEmpty ? "" : "\n\n") + stream.text
                        if lastUpdate.duration(to: .now) >= .milliseconds(67) {
                            try await keepPartial(); lastUpdate = .now
                        }
                    }
                }
                let response: HTTPURLResponse
                var receivedResponse: HTTPURLResponse?
                do {
                    response = try await http.stream(wire) { response, chunk in
                        receivedResponse = response
                        try Task.checkCancellation()
                        if (200..<300).contains(response.statusCode),
                           response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true {
                            for payload in try decoder.append(chunk) {
                                try await consume(payload)
                                if decoder.done { throw AskStreamFinished() }
                            }
                        } else {
                            guard data.count <= URLSessionAskHTTP.maximumResponseBytes - chunk.count else { throw ProviderError.malformedResponse }
                            data.append(chunk)
                        }
                    }
                } catch is AskStreamFinished {
                    guard let receivedResponse else { throw ProviderError.malformedResponse }
                    response = receivedResponse
                }
                for payload in try decoder.finish() { try await consume(payload) }
                if !stream.text.isEmpty { try await keepPartial() }
                streaming = false
                if !(200..<300).contains(response.statusCode) {
                    throw HostedAskWire.failure(status: response.statusCode, body: data)
                }
                guard response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true else {
                    throw HostedAskFailure(message: "Recap Cloud sent an unreadable answer. Try again.", notice: nil)
                }
                if let code = stream.errorCode {
                    throw HostedAskWire.failure(status: 200, code: code)
                }
                guard decoder.done else {
                    throw HostedAskFailure(message: "The connection dropped before Recap Cloud finished. Try again.", notice: nil)
                }
                guard let finish = stream.finishReason, ["stop", "tool_calls", "length"].contains(finish) else {
                    throw HostedAskFailure(message: "Recap Cloud sent an unreadable answer. Try again.", notice: nil)
                }
                var calls: [ProviderToolCall] = []
                if finish == "tool_calls" {
                    do { calls = try stream.calls() } catch { throw HostedAskFailure(message: "Recap Cloud sent an unreadable answer. Try again.", notice: nil) }
                    if calls.isEmpty { throw HostedAskFailure(message: "Recap Cloud sent an unreadable answer. Try again.", notice: nil) }
                }
                let incomplete = finish == "length"
                if finish == "stop", stream.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw HostedAskFailure(message: "Recap Cloud sent an empty answer. Try again.", notice: nil)
                }
                text = baseText
                let raw: Data
                do { raw = try stream.assistantMessage(calls: incomplete ? [] : calls) }
                catch { throw HostedAskFailure(message: "Recap Cloud sent an unreadable answer. Try again.", notice: nil) }
                let receipt = AskToolLoop.Receipt(id: active!, usage: .init(), cost: .init(microUSD: 0, source: .priceTable), responseID: nil)
                activeReceipt = receipt
                text += (text.isEmpty ? "" : "\n\n") + stream.text
                try write { db in
                    guard try exists(db) else { throw AskStore.StoreError.notFound }
                    try AskService.keep(db, asks: asks, exchangeID: exchangeID, uid: exchangeUID, text: text, refs: state.refs)
                }
                await report("Thinking")
                if incomplete { return outcome(.incomplete, receipt) }
                if calls.isEmpty { return outcome(.answered, receipt) }
                var outputs: [ProviderToolTurn.Output] = []
                for call in calls {
                    try Task.checkCancellation()
                    let toolGate = hosted.gate()
                    guard case .proceed(_) = toolGate else {
                        if case .stopped(let failure) = toolGate { throw failure }
                        throw HostedAskFailure(message: "Recap Cloud is off. Your question was stopped.", notice: nil)
                    }
                    guard try read(exists) else { try close(receipt, .ok); active = nil; activeReceipt = nil; return outcome(.exchangeGone) }
                    await report(AskToolLoop.phrase(call.name))
                    let result: String
                    if call.name == AskWebSearch.name {
                        result = try AskTools.json(["error": "Web search isn’t available in Recap Cloud. Answer from the phone’s records."])
                    } else {
                        result = try await tools.runAsync(call: call, exchangeID: exchangeID, exchangeUID: exchangeUID, state: &state)
                    }
                    let answerGate = hosted.gate()
                    guard case .proceed(_) = answerGate else {
                        if case .stopped(let failure) = answerGate { throw failure }
                        throw HostedAskFailure(message: "Recap Cloud is off. Your question was stopped.", notice: nil)
                    }
                    try recheckEvidence()
                    outputs.append(.init(callID: call.callID, output: result))
                    if let step = AskActivity.step(call: call, output: result) { steps.append(step) }
                }
                await report(AskToolLoop.phrase(calls.last!.name))
                try close(receipt, .ok)
                active = nil; activeReceipt = nil
                prior.append(.init(rawOutputs: [raw], outputs: outputs))
            }
        } catch {
            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                stopActive(.cancelled); return outcome(.cancelled)
            }
            if let failure = error as? HostedAskFailure {
                recordFailureAttempt(failure)
                return outcome(.hostedFailed(failure))
            }
            if (error as? AskStore.StoreError) == .notFound { return outcome(.exchangeGone) }
            let message: String
            if error is URLError { message = "The connection dropped before Recap Cloud finished. Try again." }
            else { message = "Recap Cloud sent an unreadable answer. Try again." }
            let failure = HostedAskFailure(message: message, notice: nil)
            recordFailureAttempt(failure)
            return outcome(.hostedFailed(failure))
        }
    }

    private func read<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
    private func write<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.write(body) }
}

private struct AskStreamFinished: Error {}
