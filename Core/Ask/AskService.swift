import Foundation
import FoundationModels
import GRDB

protocol AskDeviceEngine {
    func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String
}
struct AppleAskDeviceEngine: AskDeviceEngine {
    func respond(request: AskWireRequest, tools: [ProviderToolDefinition], call: @escaping @Sendable (ProviderToolCall) async throws -> String) async throws -> String {
        let model = SystemLanguageModel.default
        guard model.availability == .available else { throw ProviderError.modelUnavailable }
        let bridge = try tools.map { definition -> AppleAskTool in
            let properties = definition.parameters["properties"]!
            let names = definition.parameters["required"]!.array!.compactMap(\.string)
            let schema = DynamicGenerationSchema(name: definition.name, properties: names.map { name in
                let value = properties[name]?["type"]?.string == "array" ? DynamicGenerationSchema(arrayOf: .init(type: String.self)) : .init(type: String.self)
                return .init(name: name, schema: value)
            })
            return AppleAskTool(name: definition.name, description: definition.description, parameters: try GenerationSchema(root: schema, dependencies: []), handler: call)
        }
        let session = LanguageModelSession(model: model, tools: bridge, instructions: request.instructions)
        return try await session.respond(to: request.input).content
    }
}
private struct AppleAskTool: Tool {
    typealias Arguments = GeneratedContent
    let name: String
    let description: String
    let parameters: GenerationSchema
    let handler: @Sendable (ProviderToolCall) async throws -> String
    func call(arguments: GeneratedContent) async throws -> String {
        try await handler(.init(callID: UUID().uuidString, name: name, arguments: arguments.jsonString))
    }
}
private actor AskDeviceTools {
    let tools: AskTools
    let exchangeID: Int64
    let uid: String
    let initialInputs: [AskContextInput]
    var state = AskTools.State()
    var steps: [AskActivity.Step] = []
    private var toolIsRunning = false
    private var toolWaiters: [CheckedContinuation<Void, Never>] = []
    init(tools: AskTools, exchangeID: Int64, uid: String, initialInputs: [AskContextInput]) {
        self.tools = tools; self.exchangeID = exchangeID; self.uid = uid; self.initialInputs = initialInputs
    }
    func run(_ call: ProviderToolCall) async throws -> String {
        await acquireTool()
        defer { releaseTool() }
        try Task.checkCancellation()
        var nextState = state
        nextState.fileInputs = state.personalInputs(initial: initialInputs)
        nextState.fileRefs = state.refs
        let output = try await tools.runAsync(call: call, exchangeID: exchangeID, exchangeUID: uid, state: &nextState)
        state = nextState
        if let step = AskActivity.step(call: call, output: output) { steps.append(step) }
        return output
    }
    func refs() -> [String: AskStore.Anchor] { state.refs }
    func inputs() -> [AskContextInput] { state.contextInputs }
    func activity() -> [AskActivity.Step] { steps }
    private func acquireTool() async {
        if !toolIsRunning {
            toolIsRunning = true
            return
        }
        await withCheckedContinuation { toolWaiters.append($0) }
    }
    private func releaseTool() {
        if toolWaiters.isEmpty {
            toolIsRunning = false
        } else {
            toolWaiters.removeFirst().resume()
        }
    }
}

struct AskService {
    struct ExchangeID {
        let threadID: Int64
        let id: Int64
        let uid: String
        var membership: HostedCloudMembership? = nil
        var submittedOnDevice: Bool? = nil
        var conversationIDs: [Int64] = []
    }
    let database: RecapDatabase
    let asks: AskStore
    let http: any AskHTTP
    let keys: any ProviderKeyStoring
    var defaults: AccountSettings = .standard
    /// Claude in the app. Tests of the OpenRouter Responses wire (still used by the backup) inject `.openrouter`.
    var provider: ProcessingProvider = .anthropic
    var device: any AskDeviceEngine = AppleAskDeviceEngine()
    var phoneActions: (any PhoneActionStore)? = nil
    var isOnDeviceOnly: @Sendable () -> Bool = { false }
    var isOffline: @Sendable () -> Bool = { false }
    var semanticSearch: AskSemanticSearch? = nil
    /// Configured only in builds with a hosted address; nil keeps the existing phone/own-key paths.
    var hosted: HostedAskRoute? = nil
    var ownModel: OwnModelSelection? = nil
    var ownModelClient = OwnModelClient()
    private func read<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.read(body) }
    private func write<T>(_ body: (Database) throws -> T) throws -> T { try database.queue.write(body) }
    func start(question: String, scope: AskStore.Scope, label: String, threadID: Int64? = nil,
               attachments: [AskAttachment] = [], conversationIDs: [Int64] = []) throws -> ExchangeID {
        let onDevice = isOnDeviceOnly()
        let personalID = onDevice ? nil : (ownModel ?? OwnModelSelection(defaults: defaults)).id
        var membership: HostedCloudMembership?
        if !onDevice, personalID == nil, let hosted, let current = try hosted.membershipStore.read(),
           current.active, current.origin == hosted.configuration.origin {
            membership = current
        }
        return try database.queue.write { db in
            let ids = try asks.beginExchange(db, threadID: threadID, question: question, scope: scope, scopeLabel: label,
                                             engine: onDevice ? "device" : "cloud", attachments: attachments, hosted: membership != nil,
                                             ownModelSelection: personalID)
            return .init(threadID: ids.threadID, id: ids.exchangeID, uid: ids.exchangeUID, membership: membership,
                         submittedOnDevice: onDevice, conversationIDs: personalID == nil ? [] : conversationIDs)
        }
    }
    func run(_ exchange: ExchangeID, question: String, scope: AskStore.Scope, model: String = "x-ai/grok-4.7", snapshot: ProviderModel? = nil,
             screenHint: String? = nil,
             progress: @escaping @Sendable (AskToolLoop.Progress) async -> Void = { _ in }) async -> AskToolLoop.State {
        var hostedAccountID: String?
        var hostedExchangeID: UUID?
        do {
            guard let row = try read({
                try Row.fetchOne($0, sql: "SELECT scope_label,question,own_model_selection FROM ask_exchange WHERE id=? AND uid=? AND state='asking'",
                                 arguments: [exchange.id, exchange.uid])
            }) else { return .exchangeGone }
            let label: String = row["scope_label"]
            let selection = ownModel ?? OwnModelSelection(defaults: defaults)
            if let selected: String = row["own_model_selection"] {
                return try await runOwnModel(exchange, selectionID: selected, selection: selection,
                                             question: row["question"], scope: scope, progress: progress)
            }
            let onDevice = exchange.submittedOnDevice == true || isOnDeviceOnly()
            if !onDevice, selection.id != nil {
                // This exchange was started before the owner chose a different destination.
                return try failOwnModel(exchange, error: .selectionChanged)
            }
            var hostedContext: HostedAskContext?
            if let membership = exchange.membership, let hosted {
                if let uuid = UUID(uuidString: exchange.uid), uuid.uuidString.lowercased() == exchange.uid {
                    do {
                        guard !onDevice, (try? hosted.membershipStore.read()) == membership else {
                            let message = onDevice ? "On-Device Only was turned on. Your question was stopped."
                                : "Recap Cloud is off. Your question was stopped."
                            throw HostedAskFailure(message: message, notice: nil)
                        }
                        try AskPrompt(database: database).checkHostedScope(scope, joinedAt: membership.joinedAt)
                        if let context = try await HostedAskWire.route(configuration: hosted.configuration, membershipStore: hosted.membershipStore,
                                                                        http: http, exchangeID: uuid, onDeviceOnly: isOnDeviceOnly, claimed: membership) {
                            hostedContext = context
                            hostedAccountID = context.accountID
                            hostedExchangeID = uuid
                        } else {
                            throw HostedAskFailure(message: "Recap Cloud is off. Your question was stopped.", notice: nil)
                        }
                    } catch let failure as HostedAskFailure {
                        let result = recordHostedFailure(failure, exchange: exchange, hostedExchangeID: uuid)
                        _ = try apply(result, exchange: exchange, engine: "cloud")
                        return result.state
                    } catch is CancellationError {
                        let result = AskToolLoop.Outcome(state: .cancelled, text: "", refs: [:], finalAttempt: nil, hostedExchangeID: uuid)
                        _ = try apply(result, exchange: exchange, engine: "cloud")
                        return .cancelled
                    }
                } else {
                    let failure = HostedAskFailure(message: "Recap Cloud couldn’t start this question. Try again.", notice: nil)
                    let result = recordHostedFailure(failure, exchange: exchange, hostedExchangeID: nil)
                    _ = try apply(result, exchange: exchange, engine: "cloud")
                    return result.state
                }
            }
            func makeRequest() throws -> HostedAskRequest {
                if let hostedContext {
                    let built = try AskPrompt(database: database).hostedRequest(question: question, scope: scope, threadID: exchange.threadID,
                                                                                excluding: exchange.id, model: model, screenHint: screenHint ?? label,
                                                                                joinedAt: hostedContext.joinedAt)
                    var request = built.request
                    request.snapshot = snapshot
                    request.instructions += HostedAskWire.note
                    // Hosted v1 is text only: text attachments inline, photos and audio stay on the phone.
                    request.input = request.inlinedInput
                    request.attachments = []
                    return .init(request: request, historySources: built.historySources, historyScopes: built.historyScopes,
                                 hadAttachments: !built.request.attachments.isEmpty)
                }
                var built = try AskPrompt(database: database).personalRequest(question: question, scope: scope, threadID: exchange.threadID,
                                                                              excluding: exchange.id, model: model, screenHint: screenHint ?? label)
                var request = built.request
                request.snapshot = snapshot
                if provider == .anthropic {
                    // R175 + GPT1 + GEM2: questions use Claude, OpenAI or Gemini, with their own model ("Same as Recaps" by
                    // default) and effort.
                    request.model = AIPreferences.askModel(defaults, keys: keys)
                    request.provider = AIModels.vendor(of: request.model, defaults: defaults) ?? .anthropic
                    request.effort = AIModels.effort(ClaudePreferences.effort(defaults, ask: true), for: request.model)
                    if request.provider != .anthropic { request.snapshot = nil }
                }
                built.request = request
                return built
            }
            let initialRequest = try makeRequest()
            let request = initialRequest.request
            let recapActions = AskRecapActions(database: database, defaults: defaults, keys: keys, onDeviceOnly: { isOnDeviceOnly() })
            var tools = AskTools(database: database, asks: asks, recapActions: recapActions, phoneActions: phoneActions, defaults: defaults)
            let result: AskToolLoop.Outcome
            if !onDevice, hostedContext == nil, let semanticSearch {
                tools.semanticSearch = .init(client: semanticSearch, question: question, scope: scope,
                    permitsNetwork: { [isOnDeviceOnly, isOffline] in !isOnDeviceOnly() && !isOffline() })
            }
            if let hostedContext {
                tools.hostedEligibility = .init(joinedAt: hostedContext.joinedAt)
                result = await HostedAskLoop(database: database, asks: asks, tools: tools, http: http, hosted: hostedContext, progress: progress)
                    .run(exchangeID: exchange.id, exchangeUID: exchange.uid, request: request, scope: scope,
                         historySources: initialRequest.historySources, historyScopes: initialRequest.historyScopes,
                         hadAttachments: initialRequest.hadAttachments, rebuildRequest: { try makeRequest() })
            } else if onDevice {
                let context = AskDeviceTools(tools: tools, exchangeID: exchange.id, uid: exchange.uid, initialInputs: initialRequest.contextInputs)
                do {
                    var deviceRequest = request
                    deviceRequest.input = request.inlinedInput; deviceRequest.attachments = []
                    let text = try await device.respond(request: deviceRequest, tools: AskTools.definitions) { call in
                        let output = try await context.run(call)
                        await progress(.init(phrase: AskToolLoop.phrase(call.name), costMicroUSD: 0, hasUnknownCost: false, steps: await context.activity()))
                        return output
                    }
                    result = .init(state: Task.isCancelled ? .cancelled : .answered, text: Self.deviceDisclosure + (text.isEmpty ? "" : "\n\n" + text), refs: await context.refs(), finalAttempt: nil,
                                   contextInputs: await context.inputs())
                } catch {
                    result = .init(state: Task.isCancelled || error is CancellationError ? .cancelled : .failed(.transport), text: "", refs: await context.refs(), finalAttempt: nil,
                                   contextInputs: await context.inputs())
                }
            } else {
                result = await AskToolLoop(database: database, asks: asks, tools: tools, http: http, keys: keys, defaults: defaults, isOnDeviceOnly: isOnDeviceOnly, progress: progress)
                    .run(exchangeID: exchange.id, exchangeUID: exchange.uid, request: request, initialInputs: initialRequest.contextInputs)
            }
            let saved = try apply(result, exchange: exchange, engine: onDevice ? "device" : "cloud",
                                  inputs: initialRequest.contextInputs)
            if let id = result.hostedExchangeID, let hosted = hosted, let accountID = hostedAccountID {
                var answered = false
                if case .answered = result.state { answered = true }
                let outcome: HostedJobOutcome = saved && answered ? .applied : .discarded
                await HostedAskWire.acknowledge(http: http, configuration: hosted.configuration, membershipStore: hosted.membershipStore,
                                                exchangeID: id, accountID: accountID, outcome: outcome)
            }
            return result.state
        } catch {
            _ = try? write { try asks.failExchange($0, exchangeID: exchange.id, exchangeUID: exchange.uid) }
            if let id = hostedExchangeID, let hosted = hosted, let accountID = hostedAccountID {
                await HostedAskWire.acknowledge(http: http, configuration: hosted.configuration, membershipStore: hosted.membershipStore,
                                                exchangeID: id, accountID: accountID, outcome: .discarded)
            }
            return .failed(.transport)
        }
    }
    private func runOwnModel(_ exchange: ExchangeID, selectionID: String, selection: OwnModelSelection,
                             question: String, scope: AskStore.Scope,
                             progress: @escaping @Sendable (AskToolLoop.Progress) async -> Void) async throws -> AskToolLoop.State {
        var attempt: Int64?
        let free = ProviderCost(microUSD: 0, source: .provider)
        do {
            guard let id = UUID(uuidString: selectionID), !isOnDeviceOnly(), selection.id == id,
                  let profile = try? selection.profile(), profile.id == id else { throw OwnModelError.selectionChanged }

            let evidence = OwnModelAskEvidence(database: database)
            let timeZone = TimeZone.current
            let prepared = try read { db in
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ask_attachment WHERE exchange_id=?)",
                                         arguments: [exchange.id]) == false else { throw OwnModelError.askAttachments }
                return try OwnModelAskContext.prepare(db, exchange: exchange, selectionID: selectionID,
                                                      question: question, scope: scope, timeZone: timeZone, evidence: evidence)
            }
            let permitted: @Sendable () throws -> Bool = { [isOnDeviceOnly] in
                try Task.checkCancellation()
                guard !isOnDeviceOnly(), selection.id == id, (try? selection.profile()?.id) == id else {
                    throw OwnModelError.selectionChanged
                }
                return true
            }

            var answer: OwnModelAskAnswerWire.Answer = .notFound
            var sent = prepared.passages
            if !sent.isEmpty {
                let metadataClient = ownModelClient.gated(by: permitted)
                await progress(.init(phrase: "Checking your model", costMicroUSD: 0, hasUnknownCost: false, steps: []))
                _ = try permitted()
                let model = try await metadataClient.metadata(profile.model, endpoint: profile.endpoint, key: profile.key, allowWarmup: true)
                _ = try permitted()
                let history = prepared.history.map { [OwnModelAskAnswerWire.Turn(question: $0.question, answer: $0.answer)] } ?? []
                let payload: [String: Any] = try {
                    while true {
                        do {
                            return try OwnModelAskAnswerWire.body(model: model.id, context: model.context, question: question,
                                                                  history: history, evidence: sent.map { .init(label: $0.label, quote: $0.anchor.quote) })
                        } catch OwnModelError.contextLimit {
                            // Trim only uncited candidates, before assigning wire numbers. Keep the question and its history.
                            let prior = prepared.history?.sources ?? []
                            guard sent.count > 1, let extra = sent.lastIndex(where: { !prior.contains($0.anchor) }) else {
                                throw OwnModelError.contextLimit
                            }
                            sent.remove(at: extra)
                        }
                    }
                }()
                let sentPassages = sent
                let client = ownModelClient.gated { [database] in
                    _ = try permitted()
                    try database.queue.read { db in
                        try prepared.check(db, exchange: exchange, sent: sentPassages, evidence: evidence)
                    }
                    return true
                }
                attempt = try write { db in
                    try asks.beginAttempt(db, exchangeID: exchange.id, exchangeUID: exchange.uid,
                                          provider: ProcessingProvider.ownModel.rawValue, model: "Your Own Model")
                }
                await progress(.init(phrase: "Thinking", costMicroUSD: 0, hasUnknownCost: false, steps: []))
                let reply = try await client.chat(profile.endpoint, key: profile.key, body: payload, runtime: model.runtime)
                try OwnModelClient.requireUnclippedPrompt(reply, context: model.context, outputCap: payload["max_tokens"] as? Int ?? 0)
                let text = reply.message.content ?? ""
                if reply.message.hasReasoning, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw OwnModelError.thinkingOnly
                }
                if reply.finishReason == "length" { throw OwnModelError.outputLimit }
                guard reply.finishReason == "stop", reply.message.toolCalls?.isEmpty ?? true else { throw OwnModelError.invalidReply }
                answer = try OwnModelAskAnswerWire.answer(text, evidenceCount: sent.count)
            }
            let text: String
            let sources: [AskStore.Anchor]
            switch answer {
            case .notFound:
                text = "I couldn’t find an answer in the available recordings."
                sources = []
            case .supported(let body, let ids):
                sources = ids.map { sent[$0 - 1].anchor }
                text = body + " " + sources.indices.map { "[a\($0 + 1)]" }.joined()
            }

            try write { db in
                try Task.checkCancellation()
                guard !isOnDeviceOnly(), selection.id == id, (try? selection.profile()?.id) == id else {
                    throw OwnModelError.selectionChanged
                }
                try prepared.check(db, exchange: exchange, sent: sent, evidence: evidence)
                // Persist every passage the answer could derive from, including earlier turns' inputs.
                // `sent_lines` also detects input rows removed by import deletion. Old tool answers have no marker.
                var seen = Set<AnchorKey>()
                let inputs = (sent.map(\.anchor) + (prepared.history?.inputs ?? [])).filter { seen.insert(AnchorKey($0)).inserted }
                guard try asks.finishExchange(db, exchangeID: exchange.id, exchangeUID: exchange.uid, answer: text,
                                              sources: sources, engine: "cloud") else { throw AskStore.StoreError.notFound }
                for anchor in inputs {
                    try db.execute(sql: "INSERT INTO ask_exchange_input(exchange_id,kind,start_time,end_time,segment_id) VALUES(?,'context',?,?,?)",
                                   arguments: [exchange.id, anchor.startTime, anchor.endTime, anchor.segmentID])
                }
                try db.execute(sql: "UPDATE ask_exchange SET sent_lines=? WHERE id=?", arguments: [inputs.count, exchange.id])
                if let attempt { try asks.closeAttempt(db, attemptID: attempt, outcome: .ok, usage: .init(), cost: free, responseID: nil) }
            }
            return .answered
        } catch is CancellationError {
            _ = try apply(.init(state: .cancelled, text: "", refs: [:],
                                finalAttempt: attempt.map { .init(id: $0, usage: .init(), cost: free, responseID: nil) }),
                          exchange: exchange, engine: "cloud")
            return .cancelled
        } catch AskStore.StoreError.notFound {
            if let attempt {
                _ = try? write { db in
                    try asks.closeAttempt(db, attemptID: attempt, outcome: .cancelled, usage: .init(), cost: free, responseID: nil)
                }
            }
            return .exchangeGone
        } catch {
            return try failOwnModel(exchange, error: (error as? OwnModelError) ?? .invalidReply, attempt: attempt)
        }
    }
    private func failOwnModel(_ exchange: ExchangeID, error: OwnModelError, attempt: Int64? = nil) throws -> AskToolLoop.State {
        try write { db in
            let id = try attempt ?? asks.beginAttempt(db, exchangeID: exchange.id, exchangeUID: exchange.uid,
                                           provider: ProcessingProvider.ownModel.rawValue, model: "Your Own Model")
            try asks.closeAttempt(db, attemptID: id, outcome: .error, usage: ProviderUsage(),
                                  cost: .init(microUSD: 0, source: .provider), responseID: nil,
                                  errorDetail: OwnModelAskLoop.errorDetail(error))
        }
        _ = try apply(.init(state: .ownModelFailed(error), text: "", refs: [:], finalAttempt: nil),
                      exchange: exchange, engine: "cloud")
        return .ownModelFailed(error)
    }
    static let deviceDisclosure = "Answered on this iPhone with its smaller on-device model. Complex diagrams, documents and sheets may be less detailed."

    private func recordHostedFailure(_ failure: HostedAskFailure, exchange: ExchangeID, hostedExchangeID: UUID?) -> AskToolLoop.Outcome {
        let detail = try? String(decoding: JSONSerialization.data(withJSONObject: ["type": "hosted", "message": failure.message], options: [.sortedKeys]), as: UTF8.self)
        let receipt: AskToolLoop.Receipt? = try? write { db in
            let id = try asks.beginAttempt(db, exchangeID: exchange.id, exchangeUID: exchange.uid, provider: "hosted", model: "Recap Cloud")
            try asks.closeAttempt(db, attemptID: id, outcome: .error, usage: ProviderUsage(),
                                  cost: .init(microUSD: 0, source: .priceTable), responseID: nil, errorDetail: detail)
            return .init(id: id, usage: ProviderUsage(), cost: .init(microUSD: 0, source: .priceTable), responseID: nil)
        }
        return .init(state: .hostedFailed(failure), text: "", refs: [:], finalAttempt: receipt, hostedExchangeID: hostedExchangeID)
    }

    /// The final write: identity re-read, citations, file links, paid receipt and state share one commit.
    @discardableResult
    func apply(_ result: AskToolLoop.Outcome, exchange: ExchangeID, engine: String, inputs: [AskContextInput] = []) throws -> Bool {
        try database.queue.write { db in
            guard let existing = try Row.fetchOne(db, sql: "SELECT hosted FROM ask_exchange WHERE id=? AND uid=? AND state='asking'",
                                                  arguments: [exchange.id, exchange.uid]) else {
                if let receipt = result.finalAttempt { try asks.closeAttempt(db, attemptID: receipt.id, outcome: .ok, usage: receipt.usage, cost: receipt.cost, responseID: receipt.responseID) }
                return false
            }
            let hostedExchange = existing.hasColumn("hosted") && (existing["hosted"] as Int64) == 1
            let rewritten = AskCitations.rewrite(result.text, refs: result.refs)
            try db.execute(sql: "DELETE FROM ask_exchange_source WHERE exchange_id=?", arguments: [exchange.id])
            try asks.finishExchange(db, exchangeID: exchange.id, exchangeUID: exchange.uid, answer: rewritten.text, sources: rewritten.sources, engine: engine)
            if result.hostedExchangeID != nil {
                try Self.persistHistoryInputs(db, exchange: exchange, anchors: result.historySources,
                                              scopes: result.historyScopes, visibleSourceCount: rewritten.sources.count,
                                              hadAttachments: result.hadHostedAttachments)
            } else if !hostedExchange {
                var context = inputs
                context.append(contentsOf: result.contextInputs)
                context.append(contentsOf: result.refs.values.map(AskContextInput.init(anchor:)))
                try Self.persistContextInputs(db, exchangeID: exchange.id, inputs: context)
            }
            let state: String, outcome: AskStore.AttemptOutcome
            switch result.state {
            case .answered: state = "answered"; outcome = .ok
            case .incomplete: state = "incomplete"; outcome = .incomplete
            case .cancelled: state = "cancelled"; outcome = .cancelled
            case .failed, .hostedFailed, .ownModelFailed, .exchangeGone: state = "failed"; outcome = .error
            }
            try db.execute(sql: "UPDATE ask_exchange SET state=? WHERE id=? AND uid=?", arguments: [state, exchange.id, exchange.uid])
            // save_file and generated files already point at this exchange, including those kept on Cancel.
            if let receipt = result.finalAttempt {
                try asks.closeAttempt(db, attemptID: receipt.id, outcome: outcome, usage: receipt.usage, cost: receipt.cost, responseID: receipt.responseID)
            }
            return true
        }
    }
    /// Store every known input of a personal, on-device or own-model exchange as context rows.
    @discardableResult
    static func persistContextInputs(_ db: Database, exchangeID: Int64, inputs: [AskContextInput]) throws -> [Int64] {
        guard !inputs.isEmpty else { return [] }
        let rows = try Row.fetchAll(db, sql: """
            SELECT start_time,end_time,segment_id,person_id,topic_id FROM ask_exchange_input
            WHERE exchange_id=? AND kind='context'
            """, arguments: [exchangeID])
        var seen = Set(rows.map {
            AskContextInput(startTime: $0["start_time"], endTime: $0["end_time"], segmentID: $0["segment_id"],
                            personID: $0["person_id"], topicID: $0["topic_id"])
        })
        var inserted: [Int64] = []
        for input in inputs where seen.insert(input).inserted {
            // A person/topic/import can be edited away by actions outside the Forget flow
            // while the request runs. Do not let a missing metadata FK discard the answer.
            if let id = input.personID, try Bool.fetchOne(db, sql: "SELECT 1 FROM person WHERE id=?", arguments: [id]) != true { continue }
            if let id = input.topicID, try Bool.fetchOne(db, sql: "SELECT 1 FROM thread WHERE id=?", arguments: [id]) != true { continue }
            if let id = input.segmentID, try Bool.fetchOne(db, sql: "SELECT 1 FROM segment WHERE id=?", arguments: [id]) != true { continue }
            try db.execute(sql: "INSERT INTO ask_exchange_input(exchange_id,kind,start_time,end_time,segment_id,person_id,topic_id) VALUES(?,'context',?,?,?,?,?)",
                           arguments: [exchangeID, input.startTime, input.endTime, input.segmentID, input.personID, input.topicID])
            inserted.append(db.lastInsertedRowID)
        }
        return inserted
    }
    /// Store inherited history spans as exchange inputs (not visible citations), with a count marker so import
    /// deletion that removes segment-linked rows is detected instead of silently making the derivative look safe.
    static func persistHistoryInputs(_ db: Database, exchange: ExchangeID, anchors: [AskStore.Anchor],
                                     scopes: HostedAskScopes, visibleSourceCount: Int, hadAttachments: Bool) throws {
        var keys = Set<AnchorKey>()
        let unique = anchors.filter { keys.insert(AnchorKey($0)).inserted }
        for anchor in unique {
            try db.execute(sql: "INSERT INTO ask_exchange_input(exchange_id,kind,start_time,end_time,segment_id) VALUES(?,'context',?,?,?)",
                           arguments: [exchange.id, anchor.startTime, anchor.endTime, anchor.segmentID])
        }
        let provenance = HostedAskProvenance(visibleCount: visibleSourceCount, inputCount: unique.count,
                                            scopes: scopes, hadAttachments: hadAttachments)
        let encoded = String(decoding: try JSONEncoder().encode(provenance), as: UTF8.self)
        try db.execute(sql: "INSERT INTO setting(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       arguments: [HostedAskProvenance.key(exchange.uid), encoded])
    }
    static func keep(_ db: Database, asks: AskStore, exchangeID: Int64, uid: String, text: String, refs: [String: AskStore.Anchor]) throws {
        let rewritten = AskCitations.rewrite(text, refs: refs)
        try db.execute(sql: "UPDATE ask_exchange SET answer=? WHERE id=? AND uid=? AND state='asking'", arguments: [rewritten.text, exchangeID, uid])
        guard db.changesCount > 0 else { return }
        try db.execute(sql: "DELETE FROM ask_exchange_source WHERE exchange_id=?", arguments: [exchangeID])
        for (index, anchor) in rewritten.sources.enumerated() {
            try db.execute(sql: "INSERT INTO ask_exchange_source(exchange_id,ref,segment_id,start_time,end_time,quote) VALUES(?,?,?,?,?,?)",
                           arguments: [exchangeID, "a\(index + 1)", anchor.segmentID, anchor.startTime, anchor.endTime, anchor.quote])
        }
    }
    func recoverAtLaunch() throws { try Self.recoverAtLaunch(database: database) }
    static func recoverAtLaunch(database: RecapDatabase) throws {
        try database.queue.write { db in
            try db.execute(sql: "UPDATE ask_attempt SET outcome='unknown',ended_at=? WHERE ended_at IS NULL", arguments: [Int64(Date().timeIntervalSince1970 * 1000)])
            try db.execute(sql: "UPDATE ask_exchange SET state='failed' WHERE state='asking'")
        }
    }
}
