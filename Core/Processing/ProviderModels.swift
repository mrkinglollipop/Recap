import Foundation

struct ProviderPriceSnapshot: Codable, Equatable {
    // USD per token as decimal strings; estimates only, never an actual charge.
    let prompt: String?
    let completion: String?
    let cached: String?
    let fetchedAt: Date
}
struct ProviderReasoning: Codable, Equatable {
    let supportedEfforts: [ProcessingEffort]?
    let mandatory: Bool
    func effort(for configured: ProcessingEffort) -> ProcessingEffort? {
        let order = ProcessingEffort.allCases
        let supported = Set(supportedEfforts ?? order).subtracting(mandatory ? [.none] : [])
        let available = order.filter { supported.contains($0) }
        if supported.contains(configured) { return configured }
        guard let index = order.firstIndex(of: configured) else { return available.first }
        return order[..<index].last(where: { supported.contains($0) }) ?? available.first
    }
}
struct ProviderModel: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let supportedParameters: Set<String>
    var reasoning: ProviderReasoning? = nil
    let price: ProviderPriceSnapshot
    var contextLength: Int64? = nil
    static let claudePrices: [String: (input: String, output: String, cached: String)] = [
        "claude-opus-5-5": ("0.000004", "0.000020", "0.0000002"),
        "claude-sonnet-5-5": ("0.000002", "0.000010", "0.0000001"),
        "claude-haiku-5-5": ("0.0000001", "0.0000005", "0.00000001"),
        "claude-fable-5-2": ("0.000008", "0.000040", "0.0000002")]
    static func builtInSnapshot(for id: String) -> ProviderModel? {
        if let index = ClaudeAPI.models.firstIndex(of: id) {
            // Per-token USD (input, output, cache read), keyed by id: a model added to ClaudeAPI.models
            // without prices gets none here instead of crashing on an index (FABLE1 added a 4th model).
            let prices = Self.claudePrices[id]
            return ProviderModel(id: id, name: index < ClaudeAPI.titles.count ? ClaudeAPI.titles[index] : id,
                supportedParameters: ["tools", "response_format", "reasoning"],
                reasoning: .init(supportedEfforts: ClaudeAPI.efforts, mandatory: true),
                price: .init(prompt: prices?.input, completion: prices?.output, cached: prices?.cached,
                             fetchedAt: prices == nil ? Date(timeIntervalSince1970: 0) : Date(timeIntervalSince1970: 1794528000)))
        }
        // R175: the OpenRouter backup sends the same Claude model; OpenRouter reports what it charged.
        guard id == ProcessingProvider.openrouter.defaultModel || id == ProcessingProvider.xai.defaultModel || ClaudeAPI.openRouterModels.contains(id) else { return nil }
        // Capabilities only: no fabricated catalog prices or fetch date.
        return ProviderModel(id: id, name: id, supportedParameters: ["tools", "response_format", "reasoning"],
            reasoning: ProviderReasoning(supportedEfforts: [.low, .medium, .high, .xhigh], mandatory: true), price: ProviderPriceSnapshot(prompt: nil, completion: nil, cached: nil, fetchedAt: Date(timeIntervalSince1970: 0)))
    }
}
protocol ProviderModelLoading: Sendable {
    @concurrent nonisolated func models(key: String, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [ProviderModel]
}

/// Only the model catalog performs I/O in P4. ProcessingTransport belongs to P6.
/// The key is local to this call and goes only in Authorization. No persistent cache, cookies, logging or automatic retries.
final class ProviderModelCatalog: ProviderModelLoading, Sendable {
    private let session: URLSession
    private let decoder: JSONDecoder
    private let requiresStructuredOutput: Bool
    init(configuration: URLSessionConfiguration = .ephemeral, decoder: JSONDecoder = JSONDecoder(), requiresStructuredOutput: Bool = true) {
        self.decoder = decoder; self.requiresStructuredOutput = requiresStructuredOutput
        session = ProviderHTTPSession.make(configuration: configuration)
    }
    deinit { session.invalidateAndCancel() }
    @concurrent nonisolated func models(key: String, shouldContinue: @escaping @MainActor () -> Bool) async throws -> [ProviderModel] {
        guard let normalized = try? ProviderKeyValidation.normalized(key), normalized == key else { throw ProviderError.authentication }
        var offset = 0, models: [String: ProviderModel] = [:]
        for _ in 0..<1000 {
            try Task.checkCancellation()
            var url = URLComponents(string: "https://openrouter.ai/api/v1/models")!
            url.queryItems = [URLQueryItem(name: "supported_parameters", value: "tools"), URLQueryItem(name: "limit", value: "1000"), URLQueryItem(name: "offset", value: String(offset))]
            var request = URLRequest(url: url.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            request.httpMethod = "GET"
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let data: Data, response: URLResponse
            // Only the permission gate touches Settings on the main actor. The owned task's
            // cancellation covers a settings change after the gate and during the request.
            guard await shouldContinue() else { throw CancellationError() }
            try Task.checkCancellation()
            do { (data, response) = try await session.data(for: request) }
            catch is CancellationError { throw CancellationError() }
            catch let error as URLError where error.code == .cancelled { throw CancellationError() }
            catch { throw ProviderError.transport }
            guard let http = response as? HTTPURLResponse else { throw ProviderError.malformedResponse }
            let root = (try? decoder.decode(ProviderJSON.self, from: data)) ?? .object([:])
            let headers = http.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
            if let error = ProviderErrorMapper.map(status: http.statusCode, root: root, provider: .openrouter, headers: headers, now: Date()) { throw error }
            guard let entries = root["data"]?.array else { throw ProviderError.malformedResponse }
            for entry in entries {
                let parameters = Set(entry["supported_parameters"]?.array?.compactMap(\.string) ?? [])
                guard parameters.contains("tools"), (!requiresStructuredOutput || parameters.contains("response_format")), let id = entry["id"]?.string, !id.isEmpty, !id.lowercased().contains("fable"), !id.lowercased().contains("mythos") else { continue }
                let pricing = entry["pricing"]
                models[id] = ProviderModel(id: id, name: entry["name"]?.string ?? id, supportedParameters: parameters,
                    reasoning: reasoningMetadata(entry["reasoning"], modelID: id),
                    price: ProviderPriceSnapshot(prompt: validPrice(pricing?["prompt"]), completion: validPrice(pricing?["completion"]), cached: validPrice(pricing?["input_cache_read"]), fetchedAt: Date()),
                    contextLength: entry["context_length"]?.integer.flatMap { $0 > 0 ? $0 : nil })
            }
            offset += entries.count
            let next = root["links"]?["next"]?.string
            let more = next != nil || (root["total_count"]?.integer.map { Int64(offset) < $0 } ?? false)
            if !more { return models.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
            guard !entries.isEmpty else { throw ProviderError.malformedResponse }
            // Rebuild each page at the fixed host, preserving the tools filter; never follow arbitrary links.
        }
        throw ProviderError.malformedResponse
    }
    private func reasoningMetadata(_ metadata: ProviderJSON?, modelID: String) -> ProviderReasoning? {
        guard let metadata, case .object = metadata else { return nil }
        let builtIn = ProviderModel.builtInSnapshot(for: modelID)?.reasoning
        let efforts: [ProcessingEffort]?
        if let field = metadata["supported_efforts"], field != .null {
            guard let values = field.array else { return builtIn }
            efforts = values.compactMap { $0.string.flatMap(ProcessingEffort.init(rawValue:)) }
        } else { efforts = nil }
        return ProviderReasoning(supportedEfforts: efforts,
                                 mandatory: metadata["mandatory"] == .bool(true) || builtIn?.mandatory == true)
    }
    private func validPrice(_ value: ProviderJSON?) -> String? {
        guard let text = value?.string, let number = try? JSONDecoder().decode(Decimal.self, from: Data(text.utf8)), !number.isNaN, number >= 0 else { return nil }
        return text
    }
}

/// Shared catalog/P6 transport factory. Never forward a bearer request through a redirect.
enum ProviderHTTPSession {
    static func make(configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: ProviderRedirectRefusal(), delegateQueue: nil)
    }
}
final class ProviderRedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
