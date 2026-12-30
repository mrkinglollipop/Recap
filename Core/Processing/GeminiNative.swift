import Foundation

/// GEM2: questions and related links on Gemini use Google's own generateContent API, which has function
/// calling and Grounding with Google Search. Recaps and the other structured steps stay on the OpenAI-compatible
/// endpoint (`GoogleProviderAdapter`). Nothing is stored at Google between calls; each round sends its whole
/// history. The key goes only in `x-goog-api-key`.
enum GeminiNative {
    static let base = "https://generativelanguage.googleapis.com/v1beta/models/"
    /// Grounding with Google Search on Gemini 3 and newer: $14 per 1,000 search queries, after a monthly
    /// free allowance Recap does not count (so its estimate is never low).
    static let searchMicroUSD: Int64 = 14_000
    /// Grounding names each page by a Google redirect on this host; the page's own address is its Location.
    static let redirectHost = "vertexaisearch.cloud.google.com"

    static func url(model: String) throws -> URL {
        let id = GeminiAPI.canonical(model)
        guard !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || "-._".contains($0) }),
              let url = URL(string: base + id + ":generateContent") else { throw ProviderError.invalidRequest }
        return url
    }
    static func request(model: String, key: String, body: Data) throws -> URLRequest {
        guard let normalized = try? ProviderKeyValidation.normalized(key), normalized == key else { throw ProviderError.authentication }
        var wire = URLRequest(url: try url(model: model), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 900)
        wire.httpMethod = "POST"
        wire.setValue("application/json", forHTTPHeaderField: "Content-Type")
        wire.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        wire.httpBody = body
        return wire
    }
    /// generationConfig with the selected effort as Gemini's thinking level (the nearest one the model takes).
    static func generation(effort: ProcessingEffort, model: String, maxTokens: Int) -> [String: Any] {
        ["maxOutputTokens": min(maxTokens, AIModels.maxOutputTokens(model: model)),
         "thinkingConfig": ["thinkingLevel": GeminiAPI.effort(effort, model: model).rawValue]]
    }

    /// Thinking is billed as output. Search results the model read are not billed as tokens
    /// (Google Search is priced per query instead).
    static func usage(_ root: ProviderJSON, headers: [String: String] = [:]) -> ProviderUsage {
        let u = root["usageMetadata"]
        let candidates = u?["candidatesTokenCount"]?.integer, thoughts = u?["thoughtsTokenCount"]?.integer
        let output: Int64? = candidates == nil && thoughts == nil ? nil : (candidates ?? 0) + (thoughts ?? 0)
        return .init(inputTokens: u?["promptTokenCount"]?.integer, cachedTokens: u?["cachedContentTokenCount"]?.integer ?? 0,
                     outputTokens: output, reasoningTokens: thoughts, accountID: headers["X-Recap-Account"],
                     paidProvider: "google", paidModel: root["modelVersion"]?.string.map(GeminiAPI.canonical))
    }
    /// The search queries this reply ran (each billed). Google can bill more than it lists; this is a floor.
    static func searches(_ root: ProviderJSON) -> Int64 {
        var queries = Set<String>()
        for candidate in root["candidates"]?.array ?? [] {
            for query in candidate["groundingMetadata"]?["webSearchQueries"]?.array ?? [] {
                if let text = query.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { queries.insert(text) }
            }
        }
        return Int64(queries.count)
    }
    static func cost(_ root: ProviderJSON, model: String, usage: ProviderUsage, at date: Date = Date()) -> ProviderCost {
        let tokens = GeminiAPI.cost(model: model, usage: usage, at: date)
        guard let amount = tokens.microUSD else { return tokens }
        return .init(microUSD: amount + searches(root) * searchMicroUSD, source: .priceTable)
    }

    /// The pages Google Search returned for this reply, as (address, title), in order.
    static func pages(_ root: ProviderJSON) -> [(uri: String, title: String)] {
        var found: [(uri: String, title: String)] = [], seen = Set<String>()
        for candidate in root["candidates"]?.array ?? [] {
            for chunk in candidate["groundingMetadata"]?["groundingChunks"]?.array ?? [] {
                guard let uri = chunk["web"]?["uri"]?.string, seen.insert(uri).inserted else { continue }
                found.append((uri, chunk["web"]?["title"]?.string ?? ""))
            }
        }
        return found
    }

    /// Each Google redirect's real page address: one GET to Google with redirects refused
    /// (`ProviderRedirectRefusal`), reading Location. Nothing is fetched from the page's own site.
    /// An address that is not a Google redirect is its own page. A redirect that cannot be read is left out.
    static func resolve(_ uris: [String], send: (URLRequest) async throws -> (Data, HTTPURLResponse)) async -> [String: URL] {
        var pages: [String: URL] = [:]
        // One slow redirect must not hold the whole answer: each GET gets 8 s, and the lot gets 10 s in total.
        let deadline = Date().addingTimeInterval(10)
        for raw in uris.prefix(30) {
            guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            guard url.host?.lowercased() == redirectHost else { pages[raw] = url; continue }
            guard url.scheme?.lowercased() == "https", !Task.isCancelled, Date() < deadline else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            request.httpMethod = "GET"
            guard let sent = try? await send(request) else { continue }
            let response = sent.1
            guard (300..<400).contains(response.statusCode),
                  let location = response.value(forHTTPHeaderField: "Location"), let page = URL(string: location, relativeTo: url)?.absoluteURL,
                  ["http", "https"].contains(page.scheme?.lowercased() ?? ""), page.host?.lowercased() != redirectHost else { continue }
            pages[raw] = page
        }
        return pages
    }
    /// Search citations with Google's redirects replaced by the pages they lead to.
    static func resolved(_ annotations: [ProviderToolRound.Annotation],
                         send: (URLRequest) async throws -> (Data, HTTPURLResponse)) async -> [ProviderToolRound.Annotation] {
        let pages = await resolve(Array(Set(annotations.map(\.url))).sorted(), send: send)
        return annotations.compactMap { note in
            guard let page = pages[note.url] else { return nil }
            return .init(url: page.absoluteString, title: note.title, start: note.start, end: note.end)
        }
    }

    /// A finished reply's single candidate, or the failure it stands for.
    enum Finish { case done, incomplete }
    static func finish(_ root: ProviderJSON) throws -> (ProviderJSON, Finish) {
        guard let candidate = root["candidates"]?.array?.first else {
            if root["promptFeedback"]?["blockReason"]?.string != nil { throw ProviderError.rejected(status: 200) }
            throw ProviderError.malformedResponse
        }
        switch candidate["finishReason"]?.string {
        case "STOP", nil: return (candidate, .done)
        case "MAX_TOKENS": return (candidate, .incomplete)
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY", "LANGUAGE": throw ProviderError.rejected(status: 200)
        default: throw ProviderError.malformedResponse
        }
    }
}
