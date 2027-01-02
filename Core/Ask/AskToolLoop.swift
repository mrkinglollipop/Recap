import Foundation
import GRDB

protocol AskHTTP {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func stream(_ request: URLRequest, receive: (HTTPURLResponse, Data) async throws -> Void) async throws -> HTTPURLResponse
}
extension AskHTTP {
    // Existing non-streaming transports and fixtures retain their complete-response contract.
    func stream(_ request: URLRequest, receive: (HTTPURLResponse, Data) async throws -> Void) async throws -> HTTPURLResponse {
        let (data, response) = try await send(request)
        try await receive(response, data)
        return response
    }
}
final class URLSessionAskHTTP: AskHTTP, @unchecked Sendable {
    static let maximumResponseBytes = 16 * 1024 * 1024
    private let session: URLSession
    init(configuration: URLSessionConfiguration = .ephemeral) { session = ProviderHTTPSession.make(configuration: configuration) }
    deinit { session.invalidateAndCancel() }
    func stream(_ request: URLRequest, receive: (HTTPURLResponse, Data) async throws -> Void) async throws -> HTTPURLResponse {
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw ProviderError.malformedResponse }
        guard response.expectedContentLength < 0 || response.expectedContentLength <= Int64(Self.maximumResponseBytes) else { throw ProviderError.malformedResponse }
        // Throwing/cancelling the consumer also cancels this exact URLSession task.
        defer { bytes.task.cancel() }
        var chunk = Data()
        var received = 0
        for try await byte in bytes {
            try Task.checkCancellation()
            received += 1
            guard received <= Self.maximumResponseBytes else { throw ProviderError.malformedResponse }
            chunk.append(byte)
            if byte == 10 || chunk.count >= 4096 {
                try await receive(response, chunk); chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty { try await receive(response, chunk) }
        return response
    }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw ProviderError.malformedResponse }
        guard data.count <= Self.maximumResponseBytes else { throw ProviderError.malformedResponse }
        return (data, response)
    }
}

/// R65: replay every original output item, then the function results, without round/call caps.
struct AskToolLoop {
    struct Receipt {
        let id: Int64
        let usage: ProviderUsage
        let cost: ProviderCost
        let responseID: String?
    }
    enum State { case answered, incomplete, cancelled, failed(ProviderError), hostedFailed(HostedAskFailure), ownModelFailed(OwnModelError), exchangeGone }
    struct Outcome {
        let state: State
        let text: String
        let refs: [String: AskStore.Anchor]
        let finalAttempt: Receipt?
        /// Set for a Recap Cloud exchange so its receipt can be acknowledged after the phone saves the answer.
        var hostedExchangeID: UUID? = nil
        /// Inherited hosted history anchors carried by this request, kept for privacy checks without visible citations.
        var historySources: [AskStore.Anchor] = []
        var historyScopes = HostedAskScopes()
        var hadHostedAttachments = false
        var contextInputs: [AskContextInput] = []
    }
    struct Progress { let phrase: String; let costMicroUSD: Int64; let hasUnknownCost: Bool; var steps: [AskActivity.Step] = []; var isStreaming = false }
    let database: RecapDatabase
    let asks: AskStore
    let tools: AskTools
    let http: any AskHTTP
    let keys: any ProviderKeyStoring
    var defaults: AccountSettings = .standard
    var isOnDeviceOnly: @Sendable () -> Bool = { false }
    var progress: @Sendable (Progress) async -> Void = { _ in }

    func run(exchangeID: Int64, exchangeUID: String, request: AskWireRequest, initialInputs: [AskContextInput] = []) async -> Outcome {
        var request = request
        // R175: one exchange walks the Claude (or, GPT1, OpenAI; GEM2, Google) account list in order, each account at most once.
        let vendor: ProcessingProvider = [.openai, .google].contains(request.provider) ? request.provider : .anthropic
        let accounts = ClaudeAccounts(defaults: defaults, keys: keys, vendor: vendor)
        let claudeOrder = request.provider.hasAccounts ? accounts.sendOrder : []
        var claudeIndex = 0, claudeAccount = claudeOrder.first ?? accounts.active, usedFallback = false
        var rateLimitRetries = 0
        var prior: [ProviderToolTurn] = [], state = AskTools.State(), text = "", active: Int64?, cost: Int64 = 0, unknownCost = false
        var activeReceipt: Receipt?
        var answerRefs: [String: AskStore.Anchor] = [:]
        var answerInputs: [AskContextInput] = []
        var steps: [AskActivity.Step] = []
        var webSources = AskWebSources()
        var searchSources: [ProviderToolRound.Annotation] = []
        var streaming = false, allowsStreaming = true
        var contextRetryUsed = false, thinkingBindingRetryUsed = false
        func report(_ phrase: String) async { await progress(.init(phrase: phrase, costMicroUSD: cost, hasUnknownCost: unknownCost, steps: steps, isStreaming: streaming)) }
        var adapter: AskProviderAdapter { AskProviderAdapter(provider: request.provider) }
        func outcome(_ value: State, _ receipt: Receipt? = nil) -> Outcome {
            .init(state: value, text: text, refs: answerRefs, finalAttempt: receipt,
                  historySources: [], historyScopes: .init(), hadHostedAttachments: false, contextInputs: answerInputs)
        }
        func exists(_ db: Database) throws -> Bool {
            try Bool.fetchOne(db, sql: "SELECT 1 FROM ask_exchange WHERE id=? AND uid=? AND state='asking'", arguments: [exchangeID, exchangeUID]) == true
        }
        func close(_ receipt: Receipt, _ result: AskStore.AttemptOutcome, detail: String? = nil) throws {
            _ = try write { db in
                try asks.closeAttempt(db, attemptID: receipt.id, outcome: result, usage: receipt.usage, cost: receipt.cost, responseID: receipt.responseID, errorDetail: detail)
            }
        }
        func recordFailure(_ failure: ProviderFailure, attempt: Int64) throws {
            // Not every vendor supplies a Claude-style error payload. Store the known auth
            // category so Ask can explain a rejected key using this attempt's actual provider.
            let detail = failure.detail ?? (failure.error == .authentication ? #"{"type":"authentication_error"}"# : nil)
            try close(.init(id: attempt, usage: failure.usage, cost: failure.cost, responseID: failure.responseID), .error, detail: detail)
        }
        func stopActive(_ result: AskStore.AttemptOutcome) {
            if let id = active { try? close(activeReceipt ?? .init(id: id, usage: .init(), cost: .unknown, responseID: nil), activeReceipt == nil ? result : .ok) }
        }
        func condenseOldestToolResults() async throws -> Bool {
            guard request.provider == .anthropic,
                  let index = prior.firstIndex(where: { !$0.outputs.isEmpty && $0.outputs.contains { $0.output.count > 80 && !$0.output.hasPrefix("[Older tool evidence condensed") } }) else { return false }
            let old = prior[index]
            let evidence = old.outputs.map(\.output).joined(separator: "\n\n--- next tool result ---\n\n")
            var summaries: [String] = []
            // Each part is independently below the context window; the same selected
            // Claude model does all condensation, never a cheaper model.
            for start in stride(from: 0, to: evidence.count, by: 1_500_000) {
                let from = evidence.index(evidence.startIndex, offsetBy: start)
                let to = evidence.index(from, offsetBy: min(1_500_000, evidence.distance(from: from, to: evidence.endIndex)), limitedBy: evidence.endIndex) ?? evidence.endIndex
                var summaryRequest = request
                summaryRequest.instructions = "Condense this older Ask tool evidence faithfully. Preserve names, dates, claims, citations, and details needed to answer later. Return only the compact evidence summary."
                summaryRequest.input = String(evidence[from..<to]); summaryRequest.attachments = []
                guard let key = try keys.readClaude(account: claudeAccount) else { throw ProviderError.authentication }
                let wire = try adapter.request(for: summaryRequest, round: .init(tools: [], serverTools: [], priorTurns: []), key: key, streaming: false)
                let attempt = try write { db in
                    guard try exists(db) else { throw AskStore.StoreError.notFound }
                    return try asks.beginAttempt(db, exchangeID: exchangeID, exchangeUID: exchangeUID,
                                                 provider: request.provider.rawValue, model: request.model)
                }
                let (data, response) = try await http.send(wire)
                var headers = response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
                if request.provider.hasAccounts { headers["X-Recap-Account"] = claudeAccount }
                do {
                    let parsed = try adapter.parseToolRound(status: response.statusCode, data: data, headers: headers, request: summaryRequest)
                    let receipt = Receipt(id: attempt, usage: parsed.usage, cost: parsed.cost, responseID: parsed.responseID)
                    try close(receipt, .ok); summaries.append(parsed.text)
                } catch let failure as ProviderFailure {
                    try close(.init(id: attempt, usage: failure.usage, cost: failure.cost, responseID: failure.responseID), .error, detail: failure.detail)
                    throw failure
                }
            }
            let summary = "[Older tool evidence condensed by \(request.model)]\n" + summaries.joined(separator: "\n")
            let outputs = old.outputs.enumerated().map { offset, output in
                ProviderToolTurn.Output(callID: output.callID, output: offset == 0 ? summary : "Included in the condensed evidence in the preceding tool result.")
            }
            prior[index] = .init(rawOutputs: old.rawOutputs, outputs: outputs)
            // Condensation deliberately edits bytes that signed thinking was bound to.
            // Remove thinking from the edited turn onward rather than replaying invalid
            // signatures against the new history.
            for turnIndex in index..<prior.count {
                let turn = prior[turnIndex]
                let raw = try turn.rawOutputs.map(AskProviderAdapter.droppingThinking)
                prior[turnIndex] = .init(rawOutputs: raw, outputs: turn.outputs)
            }
            return true
        }
        func currentKey() throws -> String {
            do {
                guard let key = try (request.provider.hasAccounts ? keys.readAccountKey(account: claudeAccount, vendor: request.provider) : keys.read(for: request.provider)) else { throw ProviderError.authentication }
                return key
            } catch { throw ProviderError.authentication }
        }
        /// Audit 2 #19: the query is checked in code, then sent alone; that request is the only one with hosted web search.
        func webSearch(_ call: ProviderToolCall) async throws -> String {
            guard let query = AskWebSearch.query(from: call.arguments) else { return try AskTools.json(["error": "Bad arguments: pass exactly one key, query, a string."]) }
            if let refusal = try read({ try AskWebSearch.refusal(query, db: $0) }) { return try AskTools.json(["error": "Not searched. " + refusal]) }
            var searchRequest = request
            searchRequest.instructions = AskWebSearch.instructions
            searchRequest.input = query; searchRequest.attachments = []; searchRequest.cacheKey = "recap-ask-web-v1"
            let key = try currentKey()
            var turns: [ProviderToolTurn] = [], found = "", annotations: [ProviderToolRound.Annotation] = []
            // A paused hosted search (Claude's pause_turn) continues by replaying its turn, as the main loop does.
            for _ in 0..<AskWebSearch.maxRounds {
                try Task.checkCancellation()
                let wire = try adapter.request(for: searchRequest, round: .init(tools: [], serverTools: AskServerTools.web(model: request.model), priorTurns: turns), key: key, streaming: false)
                let attempt = try write { db in
                    guard try exists(db) else { throw AskStore.StoreError.notFound }
                    return try asks.beginAttempt(db, exchangeID: exchangeID, exchangeUID: exchangeUID,
                                                 provider: request.provider.rawValue, model: request.model)
                }
                let sent: (Data, HTTPURLResponse)
                do { sent = try await http.send(wire) } catch {
                    let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                    try? close(.init(id: attempt, usage: .init(), cost: .unknown, responseID: nil), cancelled ? .cancelled : .unknown)
                    unknownCost = true
                    throw error
                }
                let (data, response) = sent
                var headers = response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
                if request.provider.hasAccounts { headers["X-Recap-Account"] = claudeAccount }
                let parsed: ProviderToolRound
                do {
                    parsed = try adapter.parseToolRound(status: response.statusCode, data: data, headers: headers, request: searchRequest)
                } catch let failure as ProviderFailure {
                    try close(.init(id: attempt, usage: failure.usage, cost: failure.cost, responseID: failure.responseID), .error, detail: failure.detail)
                    if let amount = failure.cost.microUSD { cost += amount } else { unknownCost = true }
                    return try AskTools.json(["error": "The web search failed."])
                }
                try close(.init(id: attempt, usage: parsed.usage, cost: parsed.cost, responseID: parsed.responseID), .ok)
                if let amount = parsed.cost.microUSD { cost += amount } else { unknownCost = true }
                if !parsed.text.isEmpty { found += (found.isEmpty ? "" : "\n\n") + parsed.text }
                annotations += parsed.annotations
                guard parsed.continuation else { break }
                turns.append(.init(rawOutputs: parsed.rawOutputs, outputs: []))
            }
            // GEM2: Google names pages by its own redirects; the sources shown are the pages themselves.
            if request.provider == .google { annotations = await GeminiNative.resolved(annotations, send: http.send) }
            searchSources += annotations
            return try AskTools.json(["query": query, "results": found, "sources": annotations.map { ["title": $0.title, "url": $0.url] }])
        }
        do {
            // A provider repeatedly returning tools/continuations must not spend indefinitely.
            var rounds = 0
            while true {
                guard rounds < 12 else { return outcome(.incomplete) }
                rounds += 1
                try Task.checkCancellation()
                guard !isOnDeviceOnly() else { throw ProviderError.transport }
                guard try read(exists) else { return outcome(.exchangeGone) }
                while adapter.exceedsContext(request, prior: prior) {
                    await report("Condensing older evidence")
                    guard try await condenseOldestToolResults() else { break }
                }
                let wire: URLRequest
                do {
                    // This round's key has only one destination: the Authorization header.
                    guard let key = try (request.provider.hasAccounts ? keys.readAccountKey(account: claudeAccount, vendor: request.provider) : keys.read(for: request.provider)) else { throw ProviderError.authentication }
                    wire = try adapter.request(for: request, round: .init(tools: AskTools.cloudDefinitions, serverTools: AskServerTools.tools(model: request.model), priorTurns: prior), key: key, streaming: allowsStreaming,
                                               dropMismatchedThinking: thinkingBindingRetryUsed)
                } catch let error as ProviderError { throw error } catch { throw ProviderError.authentication }
                try Task.checkCancellation()
                guard !isOnDeviceOnly() else { throw ProviderError.transport }
                active = try write { db in
                    guard try exists(db) else { throw AskStore.StoreError.notFound }
                    return try asks.beginAttempt(db, exchangeID: exchangeID, exchangeUID: exchangeUID, provider: request.provider.rawValue, model: request.model)
                }
                await report("Thinking")
                try Task.checkCancellation()
                guard try read(exists) else { throw AskStore.StoreError.notFound }
                let baseText = text
                // Only evidence already sent with this request can support its text or files.
                let roundInputs = state.personalInputs(initial: initialInputs)
                let baseRefs = answerRefs, baseInputs = answerInputs
                var checkpointInputs: [Int64]? = nil
                func keepCheckpoint(_ db: Database, hasNewText: Bool) throws {
                    guard try exists(db) else { throw AskStore.StoreError.notFound }
                    if hasNewText {
                        answerRefs = state.refs
                        answerInputs = state.contextInputs
                    }
                    try AskService.keep(db, asks: asks, exchangeID: exchangeID, uid: exchangeUID, text: text, refs: answerRefs)
                    if hasNewText, checkpointInputs == nil {
                        checkpointInputs = try AskService.persistContextInputs(db, exchangeID: exchangeID, inputs: roundInputs)
                    }
                }
                var decoder = AskSSEDecoder(), events = AskResponseStream(), data = Data()
                var lastUpdate = ContinuousClock.now - .seconds(1)
                func keepPartial() async throws {
                    text = baseText + (baseText.isEmpty || events.text.isEmpty ? "" : "\n\n") + events.text
                    try write { try keepCheckpoint($0, hasNewText: true) }
                    await report("Writing the answer")
                }
                func consume(_ payload: Data) async throws {
                    try events.accept(payload)
                    if let final = events.response {
                        // Responses includes usage/cost in its terminal event (no chat stream_options).
                        if let parsed = try? adapter.parseToolRound(status: 200, data: final, request: request) {
                            activeReceipt = .init(id: active!, usage: parsed.usage, cost: parsed.cost, responseID: parsed.responseID)
                        }
                    }
                    if !events.text.isEmpty {
                        streaming = true
                        // Keep the latest text in memory even between the 15 Hz persistence/UI ticks.
                        text = baseText + (baseText.isEmpty ? "" : "\n\n") + events.text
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
                        if (200..<300).contains(response.statusCode), response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true {
                            for payload in try decoder.append(chunk) {
                                try await consume(payload)
                                if events.terminal { throw AskStreamFinished() }
                            }
                            if decoder.done { throw AskStreamFinished() }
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
                if !events.text.isEmpty { try await keepPartial() }
                streaming = false
                let headers = response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
                if allowsStreaming && AskResponseStream.rejectsStreaming(status: response.statusCode, data: data) {
                    // The rejected request generated no answer; retry this round once in legacy mode.
                    try close(.init(id: active!, usage: .init(), cost: .unknown, responseID: nil), .error)
                    active = nil; activeReceipt = nil; allowsStreaming = false
                    continue
                }
                var round: ProviderToolRound
                do {
                    var headers = headers
                    if request.provider.hasAccounts { headers["X-Recap-Account"] = claudeAccount }
                    round = try adapter.parseToolRound(status: response.statusCode, data: events.response ?? data, headers: headers, request: request)
                } catch let failure as ProviderFailure {
                    let invalidThinkingBinding = response.statusCode == 400
                        && (failure.detail ?? "").lowercased().contains("invalid signature in thinking block")
                    if request.provider == .anthropic && invalidThinkingBinding && !thinkingBindingRetryUsed {
                        try close(.init(id: active!, usage: failure.usage, cost: failure.cost, responseID: failure.responseID), .error, detail: failure.detail)
                        active = nil; activeReceipt = nil; thinkingBindingRetryUsed = true
                        await report("Retrying with changed thinking dropped"); continue
                    }
                    let tooLong = response.statusCode == 400 && (failure.detail ?? "").lowercased().contains("too long")
                        || (failure.detail ?? "").lowercased().contains("context window")
                    var condensedForError = false
                    if request.provider == .anthropic && tooLong && !contextRetryUsed {
                        condensedForError = try await condenseOldestToolResults()
                    }
                    if condensedForError {
                        try close(.init(id: active!, usage: failure.usage, cost: failure.cost, responseID: failure.responseID), .error, detail: failure.detail)
                        active = nil; activeReceipt = nil; contextRetryUsed = true
                        await report("Condensed older evidence; retrying"); continue
                    }
                    if request.provider.hasAccounts, response.statusCode == 429, failure.error != .credits, rateLimitRetries < 2 {
                        try close(.init(id: active!, usage: failure.usage, cost: failure.cost, responseID: failure.responseID), .error, detail: failure.detail)
                        active = nil; activeReceipt = nil; rateLimitRetries += 1
                        await report("\(AIModels.name(vendor)) is busy; waiting to retry")
                        let delay = ProviderErrorMapper.retryAfter(headers, now: Date()) ?? 1
                        try await Task.sleep(for: .seconds(max(0, delay))); continue
                    }
                    if request.provider == .anthropic, failure.error == .rejected(status: 200) {
                        text = baseText; answerRefs = baseRefs; answerInputs = baseInputs
                        try write { db in
                            try keepCheckpoint(db, hasNewText: false)
                            // Discard only inputs added for the rejected streaming text.
                            if let checkpointInputs, !checkpointInputs.isEmpty {
                                try db.execute(sql: """
                                    DELETE FROM ask_exchange_input WHERE exchange_id=? AND rowid IN (SELECT value FROM json_each(?))
                                    """, arguments: [exchangeID, ForgetSteps.jsonArray(Set(checkpointInputs))])
                            }
                        }
                    }
                    if request.provider.hasAccounts, failure.error == .credits || failure.error == .authentication {
                        try recordFailure(failure, attempt: active!)
                        active = nil; activeReceipt = nil
                        let marked = ClaudeAccountStatus.failure(status: response.statusCode, error: failure.error)
                        let changed = marked.map { accounts.setStatus($0, for: claudeAccount) } ?? false
                        if marked != nil, accounts.switchAutomatically,
                           let next = claudeOrder.indices.dropFirst(claudeIndex + 1).first(where: { (try? keys.containsAccountKey(account: claudeOrder[$0], vendor: vendor)) == true }) {
                            if changed { accounts.notice(ClaudeAccounts.switchNotice(from: accounts.name(claudeAccount), to: accounts.name(claudeOrder[next]), error: failure.error)) }
                            claudeIndex = next; claudeAccount = claudeOrder[next]
                            await report("Switched \(AIModels.name(vendor)) account"); continue
                        }
                        accounts.notice("\(AIModels.name(vendor)): \(accounts.name(claudeAccount)): \(failure.error.errorDescription!)")
                        let triedAllKeys = accounts.switchAutomatically || !accounts.ids.contains {
                            $0 != claudeAccount && (try? keys.containsAccountKey(account: $0, vendor: vendor)) != false
                        }
                        if triedAllKeys, !usedFallback, accounts.fallbackEnabled {
                            // The backup runs the same Claude model through OpenRouter (R175), never another model.
                            usedFallback = true; request.provider = .openrouter
                            request.model = ClaudeAPI.openRouterModel(request.model)
                            request.snapshot = ProviderModel.builtInSnapshot(for: request.model)
                            accounts.notice("Claude failed; used OpenRouter as requested.")
                            await report("Using OpenRouter"); continue
                        }
                    }
                    throw failure
                }
                // Prefer the model reported by the completed response (including provider-side fallback).
                if let root = try? JSONDecoder().decode(ProviderJSON.self, from: events.response ?? data),
                   let answeredModel = root["model"]?.string, !answeredModel.isEmpty {
                    try write { db in
                        try db.execute(sql: "UPDATE ask_attempt SET model=? WHERE id=? AND exchange_id=?", arguments: [answeredModel, active!, exchangeID])
                    }
                }
                rateLimitRetries = 0
                if request.provider.hasAccounts { accounts.setStatus(.working, for: claudeAccount) }
                text = baseText // The authoritative completed round replaces its live deltas below.
                for raw in round.rawOutputs {
                    if let item = try? JSONDecoder().decode(ProviderJSON.self, from: raw),
                       ["web_search_call", "x_search_call"].contains(item["type"]?.string ?? "") { steps.append(.init(kind: .web)) }
                }
                let receipt = Receipt(id: active!, usage: round.usage, cost: round.cost, responseID: round.responseID)
                activeReceipt = receipt
                if let amount = round.cost.microUSD { cost += amount } else { unknownCost = true }
                let sources = webSources.block(for: searchSources + round.annotations, answer: text + round.text)
                searchSources = []
                let answer = round.text + (sources.isEmpty ? "" : (round.text.isEmpty ? "" : "\n\n") + sources)
                if !answer.isEmpty { text += (text.isEmpty ? "" : "\n\n") + answer }
                // Persist text from every finished round so a later cancellation/kill keeps it.
                try write { try keepCheckpoint($0, hasNewText: !answer.isEmpty) }
                for (i, bytes) in round.images.enumerated() {
                    try save(bytes, filename: "image-\(receipt.id)-\(i + 1).png", title: round.imageTitles[i], exchangeID: exchangeID, uid: exchangeUID, inputs: roundInputs)
                    steps.append(.init(kind: .file))
                }
                for file in round.files {
                    try Task.checkCancellation()
                    await report("Preparing file")
                    let download: URLRequest
                    do {
                        guard let key = try keys.read(for: .openrouter) else { throw ProviderError.authentication }
                        download = try adapter.containerFileRequest(file, key: key)
                    } catch { throw ProviderError.authentication }
                    let (bytes, response) = try await http.send(download)
                    guard (200..<300).contains(response.statusCode), bytes.count <= 8 * 1024 * 1024 else { throw ProviderError.transport }
                    let name = URL(fileURLWithPath: file.path).lastPathComponent
                    try save(bytes, filename: name, title: name, exchangeID: exchangeID, uid: exchangeUID, inputs: roundInputs)
                    steps.append(.init(kind: .file))
                }
                await report("Thinking")
                if round.continuation {
                    try close(receipt, .ok); active = nil; activeReceipt = nil
                    prior.append(.init(rawOutputs: round.rawOutputs, outputs: [])); continue
                }
                var condensedForStop = false
                if round.contextWindowExceeded && !contextRetryUsed {
                    condensedForStop = try await condenseOldestToolResults()
                }
                if condensedForStop {
                    try close(receipt, .error); active = nil; activeReceipt = nil; contextRetryUsed = true
                    await report("Condensed older evidence; retrying"); continue
                }
                if round.incomplete { return outcome(.incomplete, receipt) }
                if round.calls.isEmpty { return outcome(.answered, receipt) }
                var outputs: [ProviderToolTurn.Output] = []
                state.fileInputs = roundInputs
                state.fileRefs = state.refs
                for call in round.calls {
                    try Task.checkCancellation()
                    guard try read(exists) else { try close(receipt, .ok); return outcome(.exchangeGone) }
                    await report(Self.phrase(call.name))
                    let result: String
                    if call.name == AskWebSearch.name { result = try await webSearch(call) }
                    else { result = try await tools.runAsync(call: call, exchangeID: exchangeID, exchangeUID: exchangeUID, state: &state) }
                    outputs.append(.init(callID: call.callID, output: result))
                    if let step = AskActivity.step(call: call, output: result) { steps.append(step) }
                }
                await report(Self.phrase(round.calls.last!.name))
                try close(receipt, .ok); active = nil; activeReceipt = nil
                prior.append(.init(rawOutputs: round.rawOutputs, outputs: outputs))
            }
        } catch {
            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                stopActive(.cancelled); return outcome(.cancelled)
            }
            if let failure = error as? ProviderFailure {
                if let id = active { try? recordFailure(failure, attempt: id) }
                return outcome(.failed(failure.error))
            }
            stopActive(.unknown)
            if (error as? AskStore.StoreError) == .notFound { return outcome(.exchangeGone) }
            return outcome(.failed(error as? ProviderError ?? .transport))
        }
    }
    private func read<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
    private func write<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.write(body) }
    private func save(_ bytes: Data, filename: String, title: String, exchangeID: Int64, uid: String, inputs: [AskContextInput]) throws {
        _ = try AskLocalActions(database: database).proposeFile(.init(kind: "file", title: title, spec: "", format: URL(fileURLWithPath: filename).pathExtension.lowercased(), filename: filename, bytes: bytes, sources: []), exchangeID: exchangeID, exchangeUID: uid, inputs: inputs)
    }
    static func phrase(_ name: String) -> String {
        switch name {
        case "search": return "Searching Recap"
        case "list": return "Finding records"
        case "read": return "Reading"
        case "sql": return "Checking records"
        case AskWebSearch.name: return "Searching the web"
        case "save_file": return "Preparing file"
        case "create_reminder": return "Proposing reminder"
        case "create_event": return "Proposing event"
        case "redo_recap": return "Planning recap redo"
        case "separate_conversation": return "Proposing split"
        case "combine_conversations": return "Proposing combine"
        default: return "Working"
        }
    }
}

private struct AskStreamFinished: Error {}
