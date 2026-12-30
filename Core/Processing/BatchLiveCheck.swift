import Foundation
import os

/// Decision 1: the one check that may set the batch route to `verified`. Started explicitly from Settings (it sends three tiny requests and spends a fraction of a
/// cent); tests run it against a fake. It uploads a three-line
/// file (the third line with `max_output_tokens` 1), creates the batch, polls with the injected
/// wait until nothing is pending, reads every results page, and deletes the file. Verified only
/// with every piece of evidence (Codex 7), read through the same parser the worker uses:
/// - lines 1 and 2 completed, each exactly the check's schema (`{"ok": <boolean>}`, nothing else);
/// - xAI's cost field (`cost_in_usd_ticks`) on lines 1 and 2;
/// - line 3, sent with `max_output_tokens` 1, `incomplete` (the cap was honoured);
/// - any option the body echoes back matching what was sent (`max_output_tokens`, `store`,
///   `reasoning.effort`, `text.format.type`); an option not echoed is recorded, not required.
/// Anything else turns the route `off`. Logs and the result carry codes and key paths only.
struct BatchLiveCheck {
    enum Result: Equatable { case verified, off(String) }
    /// What the check saw, for the report: key paths of each result body (no values, no text).
    struct Evidence: Equatable {
        var keyPaths: [[String]] = []
        var costPresent: [Bool] = []
        var schemaValid: [Bool] = []
        var thirdIncomplete = false
    }
    static let caps = [256, 256, 1]
    static let effort = "low"

    let http: BatchHTTP
    let keys: ProviderKeyStoring
    let route: BatchRouteState
    let model: String
    /// The folder `batch/` is made in (the worker's `tmp`).
    let tmp: URL
    /// Waits between polls, in seconds; tests return at once.
    var wait: (Int) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0) * 1_000_000_000) }
    var allowed: @Sendable () async -> Bool = { true }
    var pollSeconds = 30
    var maxPolls = 120
    var makeName: () -> String = { "recap-check-" + UUID().uuidString.lowercased() }

    static let customIDs = ["check-1", "check-2", "check-3"]
    private struct Failed: Error { let code: String }

    func run() async -> Result { await runReporting().result }

    /// The check, with what it saw.
    func runReporting() async -> (result: Result, evidence: Evidence) {
        defer {
            for key in ["file", "batch", "name", "model"] { route.defaults.removeObject(forKey: "processing.batch.check." + key) }
        }
        let result: Result
        var seen = Evidence()
        do { try await check(&seen); result = .verified }
        catch is CancellationError { result = .off("check_cancelled") }
        catch let failed as Failed { result = .off(failed.code) }
        catch { result = .off("check_failed") }
        route.set(Task.isCancelled || result == .off("check_cancelled") ? .unverified : result == .verified ? .verified : .off)
        if case .off(let code) = result {
            Logger(subsystem: RecapIdentity.logSubsystem, category: "Batch").info("\(code, privacy: .public)")
        }
        return (result, seen)
    }

    /// A tiny Responses body built by the live adapter, so the check sends the production shape.
    static func body(model: String, key: String, cap: Int) throws -> Data {
        let schema: ProviderJSON = .object(["type": .string("object"), "properties": .object(["ok": .object(["type": .string("boolean")])]),
                                            "required": .array([.string("ok")]), "additionalProperties": .bool(false)])
        let request = StructuredRequest(model: model, system: "Reply with the JSON object {\"ok\": true}.", input: "Check.",
                                        schemaName: ProcessingQueue.schemaName, schema: schema, effort: .low, outputCap: cap)
        guard let body = try XAIProviderAdapter().request(for: request, key: key).httpBody else { throw Failed(code: "check_body") }
        return body
    }

    private func send(_ make: (String) throws -> URLRequest, file: URL? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard await allowed() else { throw CancellationError() }
        guard let key = try? keys.read(for: .xai), !key.isEmpty else { throw Failed(code: "check_no_key") }
        let request = try make(key)
        let data: Data, response: HTTPURLResponse
        if let file { (data, response) = try await http.upload(request, fromFile: file) } else { (data, response) = try await http.send(request) }
        guard (200..<300).contains(response.statusCode) else { throw Failed(code: "check_status_\(response.statusCode)") }
        return data
    }

    private func check(_ seen: inout Evidence) async throws {
        if route.defaults.string(forKey: "processing.batch.check.model") == model,
           let file = route.defaults.string(forKey: "processing.batch.check.file"),
           let batch = route.defaults.string(forKey: "processing.batch.check.batch"),
           let name = route.defaults.string(forKey: "processing.batch.check.name") {
            do { try await batchCheck(name: name, fileID: file, existingID: batch, &seen) }
            catch { await deleteFile(file); throw error }
            await deleteFile(file)
            return
        }
        guard let key = try? keys.read(for: .xai), !key.isEmpty else { throw Failed(code: "check_no_key") }
        var jsonl = Data()
        for (index, id) in Self.customIDs.enumerated() {
            jsonl.append(ProcessingQueue.batchLine(key: id, body: try Self.body(model: model, key: key, cap: Self.caps[index])))
        }
        let name = makeName(), boundary = "recap-" + UUID().uuidString.lowercased()
        guard XAIBatchWire.safeID(name) else { throw Failed(code: "check_name") }
        let folder = tmp.appendingPathComponent("batch", isDirectory: true)
        if ProcessingForget.pathSafety(base: tmp, components: ["batch"], checkLast: true) == .missing {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        guard ProcessingForget.pathSafety(base: tmp, components: ["batch"], checkLast: true) == .safe else { throw Failed(code: "check_path") }
        let file = folder.appendingPathComponent("\(name).jsonl")
        try XAIBatchWire.multipart(boundary: boundary, filename: "\(name).jsonl", jsonl: jsonl)
            .write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { try? FileManager.default.removeItem(at: file) }
        guard let fileID = XAIBatchWire.fileID(try await send({ try XAIBatchWire.upload(key: $0, boundary: boundary) }, file: file)) else {
            throw Failed(code: "check_upload")
        }
        route.defaults.set(fileID, forKey: "processing.batch.check.file")
        route.defaults.set(name, forKey: "processing.batch.check.name")
        route.defaults.set(model, forKey: "processing.batch.check.model")
        do {
            try await batchCheck(name: name, fileID: fileID, existingID: nil, &seen)
        } catch {
            await deleteFile(fileID)
            throw error
        }
        await deleteFile(fileID)
    }

    private func deleteFile(_ id: String) async {
        let http = http, keys = keys, allowed = allowed
        await Task.detached {
            guard await allowed(), let key = try? keys.read(for: .xai),
                  let request = try? XAIBatchWire.deleteFile(key: key, id: id) else { return }
            _ = try? await http.send(request)
        }.value
    }

    private func batchCheck(name: String, fileID: String, existingID: String?, _ seen: inout Evidence) async throws {
        let batchID: String
        if let existingID { batchID = existingID }
        else {
            guard let batch = XAIBatchWire.batch(try await send { try XAIBatchWire.createBatch(key: $0, name: name, fileID: fileID) }) else { throw Failed(code: "check_create") }
            batchID = batch.batchID
            route.defaults.set(batchID, forKey: "processing.batch.check.batch")
        }
        do {
        var finished = false
        for _ in 0..<maxPolls {
            try await wait(pollSeconds)
            guard let state = XAIBatchWire.batch(try await send { try XAIBatchWire.getBatch(key: $0, id: batchID) }) else { throw Failed(code: "check_poll") }
            if state.cancelledByXAI { throw Failed(code: "check_xai_cancelled") }
            if (state.numRequests ?? 0) > 0, state.numPending == 0 { finished = true; break }
        }
        guard finished else {
            _ = try? await send { try XAIBatchWire.cancel(key: $0, id: batchID) }
            throw Failed(code: "check_timeout")
        }
        var lines: [String: ProviderJSON] = [:]
        var token: String?
        repeat {
            guard let page = BatchResultParser.page(try await send { try XAIBatchWire.results(key: $0, id: batchID, token: token) }) else {
                throw Failed(code: "check_results")
            }
            for (id, line) in page.lines { lines[id] = line }
            token = page.next
        } while token != nil
        for (index, id) in Self.customIDs.enumerated() {
            guard let line = lines[id], case .body(.success(let result), _) = BatchResultParser.parse(line: line, model: model) else {
                throw Failed(code: "check_line_\(index + 1)")
            }
            let body = line["batch_result"]?["response"]?["chat_get_completion"] ?? .null
            seen.keyPaths.append(Self.keyPaths(body))
            let cost = body["usage"]?["cost_in_usd_ticks"]?.integer != nil
            seen.costPresent.append(cost)
            let valid = Self.exactSchema(result.json)
            seen.schemaValid.append(valid)
            if index == 2 { seen.thirdIncomplete = result.outcome == .incomplete }
            guard Self.optionsMatch(body, cap: Self.caps[index]) else { throw Failed(code: "check_options_\(index + 1)") }
            if index == 2 {
                guard result.outcome == .incomplete else { throw Failed(code: "check_line_3") }
            } else {
                guard result.outcome == .completed, valid else { throw Failed(code: "check_line_\(index + 1)") }
                guard cost else { throw Failed(code: "check_cost_\(index + 1)") }
            }
        }
        } catch {
            // Cancellation must still reach the remote batch, even though this task is cancelled.
            let http = http, keys = keys, id = batchID, allowed = allowed
            await Task.detached {
                guard await allowed() else { return }
                guard let key = try? keys.read(for: .xai), let request = try? XAIBatchWire.cancel(key: key, id: id) else { return }
                _ = try? await http.send(request)
            }.value
            throw error
        }
    }

    /// Exactly `{"ok": <boolean>}`.
    static func exactSchema(_ json: ProviderJSON?) -> Bool {
        guard case .object(let object)? = json, object.count == 1, case .bool? = object["ok"] else { return false }
        return true
    }
    /// Each option the body echoes back must be what was sent; an option not echoed passes.
    static func optionsMatch(_ body: ProviderJSON, cap: Int) -> Bool {
        if let echoed = body["max_output_tokens"], echoed != .null, echoed.integer != Int64(cap) { return false }
        if let store = body["store"], store != .null, store != .bool(false) { return false }
        if let sent = body["reasoning"]?["effort"], sent != .null, sent.string != Self.effort { return false }
        if let format = body["text"]?["format"]?["type"], format != .null, format.string != "json_schema" { return false }
        return true
    }
    /// Dotted key paths, sorted; array elements as `[]`. Values are never kept.
    static func keyPaths(_ json: ProviderJSON, prefix: String = "") -> [String] {
        switch json {
        case .object(let object):
            return object.keys.sorted().flatMap { key -> [String] in
                let path = prefix.isEmpty ? key : prefix + "." + key
                return [path] + keyPaths(object[key]!, prefix: path)
            }
        case .array(let items):
            return Array(Set(items.flatMap { keyPaths($0, prefix: prefix + "[]") })).sorted()
        default:
            return []
        }
    }
}
