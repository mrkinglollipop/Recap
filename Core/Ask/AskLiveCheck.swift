#if DEBUG
import Foundation
import os

/// Hand-run only with the owner's yes. Never called by the app. R161 supersedes the design's
/// xAI-direct checks: all cloud evidence comes from the OpenRouter Responses route.
struct AskLiveCheck {
    enum Check: String, CaseIterable { case replay, shellFiles, toolFees, citations, image }
    struct Evidence {
        let check: Check
        var statuses: [Int] = []
        var keyPaths: [[String]] = []
        var itemTypes: [[String]] = []
        var costMicroUSD: [Int64?] = []
        var priceTableMicroUSD: [Int64?] = []
        var tokenOnlyMicroUSD: [Int64?] = []
        var downloadedFiles = 0
        var succeeded = false
    }
    let http: any AskHTTP
    let keys: any ProviderKeyStoring
    var model = "x-ai/grok-4.7"
    func run(_ check: Check) async -> Evidence {
        var seen = Evidence(check: check)
        let question: String
        switch check {
        case .replay: question = "Search the web for Apple's website, then call read with what conversation, id 0, parts [], page empty. Summarize the result."
        case .shellFiles: question = "Use the hosted shell to make /workspace/home/check.png using Matplotlib, and return that file."
        case .toolFees: question = "Run exactly one web search for Apple's website and report its URL."
        case .citations: question = "Search the web for Apple's website and cite the result."
        case .image: question = "Generate a small image of a blue circle."
        }
        let input = AskWireRequest(model: model, instructions: "Run this integration check. Use the requested tools.", input: question)
        let adapter = OpenRouterProviderAdapter()
        var turns: [ProviderToolTurn] = []
        do {
            while true {
                try Task.checkCancellation()
                let request: URLRequest
                do { guard let key = try keys.read(for: .openrouter) else { return seen }; request = try adapter.request(for: input, round: .init(tools: AskTools.definitions, serverTools: AskServerTools.tools(model: model) + AskServerTools.web(model: model), priorTurns: turns), key: key) }
                let (data, response) = try await http.send(request)
                let json = (try? JSONDecoder().decode(ProviderJSON.self, from: data)) ?? .null
                let paths = BatchLiveCheck.keyPaths(json)
                let types = json["output"]?.array?.compactMap { $0["type"]?.string } ?? []
                seen.statuses.append(response.statusCode); seen.keyPaths.append(paths); seen.itemTypes.append(types)
                Logger(subsystem: RecapIdentity.logSubsystem, category: "AskCheck").info("status \(response.statusCode) paths \(paths.joined(separator: ","), privacy: .public) types \(types.joined(separator: ","), privacy: .public)")
                let round = try adapter.parseToolRound(status: response.statusCode, data: data, request: input)
                seen.costMicroUSD.append(round.cost.microUSD)
                if case .object(var root) = json, case .object(var usage)? = root["usage"] {
                    usage["cost"] = .null; root["usage"] = .object(usage)
                    seen.priceTableMicroUSD.append(ProviderCostParser.askCost(root: .object(root), model: model, tokens: round.usage, snapshot: nil).microUSD)
                    usage["server_tool_use_details"] = nil; root["server_side_tool_usage"] = nil; root["usage"] = .object(usage)
                    seen.tokenOnlyMicroUSD.append(ProviderCostParser.askCost(root: .object(root), model: model, tokens: round.usage, snapshot: nil).microUSD)
                }
                for file in round.files {
                    let download: URLRequest
                    do { guard let key = try keys.read(for: .openrouter) else { return seen }; download = try adapter.containerFileRequest(file, key: key) }
                    let (_, response) = try await http.send(download)
                    seen.statuses.append(response.statusCode)
                    if (200..<300).contains(response.statusCode) { seen.downloadedFiles += 1 }
                }
                if round.calls.isEmpty {
                    switch check {
                    case .replay: seen.succeeded = turns.count > 0 && seen.statuses.allSatisfy { (200..<300).contains($0) }
                    case .shellFiles: seen.succeeded = seen.downloadedFiles > 0
                    case .toolFees: seen.succeeded = round.cost.microUSD != nil && seen.itemTypes.flatMap { $0 }.contains("web_search_call")
                    case .citations: seen.succeeded = !round.annotations.isEmpty
                    case .image: seen.succeeded = !round.images.isEmpty
                    }
                    return seen
                }
                turns.append(.init(rawOutputs: round.rawOutputs, outputs: round.calls.map { .init(callID: $0.callID, output: "{\"error\":\"Integration check fixture: no conversation 0\"}") }))
            }
        } catch { return seen }
    }
    struct DeviceEvidence { var called: [String] = []; var completed = false }
    /// Hand-run on the phone only; no database content or network is needed to exercise all provided tools.
    static func runOnDevice(engine: any AskDeviceEngine = AppleAskDeviceEngine()) async -> DeviceEvidence {
        let calls = DeviceCalls()
        do {
            let request = AskWireRequest(model: "device", instructions: "Exercise every provided tool once. This is a capability check; every tool returns a fixture result.", input: "Call search for check, list conversations, read conversation 0, sql SELECT 1, save_file a text file check.txt, create_reminder titled Check with empty due and list, and create_event titled Check starting 2030-01-01T09:00 with empty end. Use all seven tools, then say Done.")
            _ = try await engine.respond(request: request, tools: AskTools.definitions) { call in
                await calls.add(call.name)
                return "{\"ok\":true}"
            }
            let names = await calls.names()
            return .init(called: names, completed: Set(names) == Set(AskTools.definitions.map(\.name)))
        } catch { return .init(called: await calls.names()) }
    }
    private actor DeviceCalls {
        var values: [String] = []
        func add(_ name: String) { values.append(name) }
        func names() -> [String] { values }
    }

}
#endif
