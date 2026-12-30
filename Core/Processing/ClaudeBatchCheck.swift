import Foundation
import os

/// SO-F: the one-time Cheaper Route test on Claude's Message Batches, the Claude twin of
/// `BatchLiveCheck` and the only thing that sets Claude's route to `verified`. It runs when the
/// owner first turns Cheaper Route on. It sends three tiny requests (a fraction of a cent at the
/// half batch price) through the live adapter's body, as one batch, polls until it ended, reads
/// the results and checks every piece of evidence through the parser the worker uses:
/// - requests 1 and 2 completed, each exactly `{"ok": <boolean>}`, each with a priced cost;
/// - request 3, sent with an output cap of 1, came back cut off (the cap was honoured).
/// Anything else turns the route `off`. A relaunch resumes the checkpointed batch.
struct ClaudeBatchCheck {
    enum Result: Equatable { case verified, off(String) }
    static let caps = [256, 256, 1]
    static let customIDs = ["check-1", "check-2", "check-3"]
    static let checkpoint = "processing.batch.check.claude."

    let http: BatchHTTP
    let keys: ProviderKeyStoring
    let route: BatchRouteState
    let model: String
    let account: String
    var wait: (Int) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0) * 1_000_000_000) }
    var allowed: @Sendable () async -> Bool = { true }
    var pollSeconds = 30
    var maxPolls = 120
    private struct Failed: Error { let code: String }

    func run() async -> Result {
        let result: Result
        do { try await check(); result = .verified }
        catch is CancellationError { result = .off("check_cancelled") }
        catch let failed as Failed { result = .off(failed.code) }
        catch { result = .off("check_failed") }
        for key in ["batch", "model", "account"] { route.defaults.removeObject(forKey: Self.checkpoint + key) }
        route.set(Task.isCancelled || result == .off("check_cancelled") ? .unverified : result == .verified ? .verified : .off)
        if case .off(let code) = result { Logger(subsystem: RecapIdentity.logSubsystem, category: "Batch").info("\(code, privacy: .public)") }
        return result
    }

    /// A tiny Messages body built by the live adapter, so the check sends the production shape.
    static func body(model: String, cap: Int) throws -> Data {
        let schema: ProviderJSON = .object(["type": .string("object"), "properties": .object(["ok": .object(["type": .string("boolean")])]),
                                            "required": .array([.string("ok")]), "additionalProperties": .bool(false)])
        let request = StructuredRequest(model: model, system: "Reply with the JSON object {\"ok\": true}.", input: "Check.",
                                        schemaName: ProcessingQueue.schemaName, schema: schema, effort: .low, outputCap: cap)
        return try ClaudeProviderAdapter().body(for: request)
    }

    private func send(_ make: (String) throws -> URLRequest) async throws -> Data {
        try Task.checkCancellation()
        guard await allowed() else { throw CancellationError() }
        guard let key = try? keys.readClaude(account: account), !key.isEmpty else { throw Failed(code: "check_no_key") }
        let (data, response) = try await http.send(try make(key))
        guard (200..<300).contains(response.statusCode) else { throw Failed(code: "check_status_\(response.statusCode)") }
        return data
    }

    private func check() async throws {
        let defaults = route.defaults
        var batchID: String
        if defaults.string(forKey: Self.checkpoint + "model") == model, defaults.string(forKey: Self.checkpoint + "account") == account,
           let saved = defaults.string(forKey: Self.checkpoint + "batch") {
            batchID = saved
        } else {
            let lines = try Self.customIDs.enumerated().map { ProcessingQueue.batchLine(key: $1, body: try Self.body(model: model, cap: Self.caps[$0])) }
            guard let batch = AnthropicBatchWire.batch(try await send { try AnthropicBatchWire.create(key: $0, lines: lines) }) else { throw Failed(code: "check_create") }
            batchID = batch.batchID
            defaults.set(batchID, forKey: Self.checkpoint + "batch")
            defaults.set(model, forKey: Self.checkpoint + "model")
            defaults.set(account, forKey: Self.checkpoint + "account")
        }
        do {
            var ended = false
            for _ in 0..<maxPolls {
                try await wait(pollSeconds)
                guard let root = XAIBatchWire.json(try await send { try AnthropicBatchWire.get(key: $0, id: batchID) }),
                      AnthropicBatchWire.batch(root) != nil else { throw Failed(code: "check_poll") }
                if AnthropicBatchWire.ended(root) { ended = true; break }
            }
            guard ended else { throw Failed(code: "check_timeout") }
            guard let page = AnthropicBatchWire.page(try await send { try AnthropicBatchWire.results(key: $0, id: batchID) }) else { throw Failed(code: "check_results") }
            let lines = Dictionary(page.lines.map { ($0.customID, $0.line) }, uniquingKeysWith: { first, _ in first })
            for (index, id) in Self.customIDs.enumerated() {
                guard let line = lines[id], case .body(.success(let result), _) = AnthropicBatchWire.parse(line, model: model, kind: .extract) else {
                    throw Failed(code: "check_line_\(index + 1)")
                }
                if index == 2 {
                    guard result.outcome == .incomplete else { throw Failed(code: "check_line_3") }
                } else {
                    guard result.outcome == .completed, BatchLiveCheck.exactSchema(result.json) else { throw Failed(code: "check_line_\(index + 1)") }
                    guard result.cost.microUSD != nil else { throw Failed(code: "check_cost_\(index + 1)") }
                }
            }
        } catch {
            // A failed or cancelled check still stops the remote batch.
            let http = http, keys = keys, id = batchID, account = account, allowed = allowed
            await Task.detached {
                guard await allowed(), let key = try? keys.readClaude(account: account),
                      let request = try? AnthropicBatchWire.cancel(key: key, id: id) else { return }
                _ = try? await http.send(request)
            }.value
            throw error
        }
    }
}
