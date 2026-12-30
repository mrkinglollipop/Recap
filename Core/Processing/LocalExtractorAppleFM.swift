#if os(iOS)
import Foundation
import FoundationModels

/// Apple Foundation Models behind `LocalModelEngine` (flow 7, OFL 6 and 7). It uses the
/// on-device system model, `SystemLanguageModel.default`, and nothing else: the SDK also has a
/// model that runs on Apple's servers, and using it would send transcripts off the phone. A
/// structural test reads this file and finds no name of that model.
///
/// Read from the iOS 27.2 SDK's FoundationModels interface: `availability` (`.available` or
/// `.unavailable(reason)`), `contextSize` (prompt plus reply per session), `variant` (`core3`,
/// `coreAdvanced3`), the async `tokenCount(for:)` overloads for a prompt, `Instructions` and a
/// `GenerationSchema`, `LanguageModelSession(model:instructions:)`, `respond(to:generating:)`
/// with `@Generable` and `@Guide` (`anyOf`, `maximumCount`), and `LanguageModelError`
/// (non-exhaustive; the older `LanguageModelSession.GenerationError` cases are deprecated in 27).
/// The session has no cancel method: cancellation reaches `respond` only as task cancellation.
/// No test calls this type, because the model is unavailable in the test host.
struct AppleFMEngine: LocalModelEngine {
    var engine: LocalEngine { .appleFM }
    var modelName: String {
        let variant = SystemLanguageModel.default.variant
        if variant == .coreAdvanced3 { return "system-coreAdvanced3" }
        if variant == .core3 { return "system-core3" }
        return "system"
    }
    var usesHeavyModelLease: Bool { false }
    func isAvailable() async -> Bool { SystemLanguageModel.default.availability == .available }
    func load() async throws -> any LocalModelSession { AppleFMSession(model: SystemLanguageModel.default) }
    func unload() async throws {}
}

@Generable
struct AppleFMItem {
    @Guide(description: "Quoted transcript words that support the item")
    var evidence: String
    @Guide(.anyOf(["promise", "decision", "fact"]))
    var kind: String
    var text: String
    @Guide(.anyOf(["i_owe", "owed_to_me", "none"]))
    var direction: String
    @Guide(description: "YYYY-MM-DD, or empty")
    var dueDate: String
    @Guide(description: "c ids of the supporting lines", .maximumCount(8))
    var chunks: [String]
    @Guide(.anyOf(["high", "medium", "low"]))
    var confidence: String
}

@Generable
struct AppleFMSection {
    @Guide(description: "A TEMPLATE heading, as written")
    var heading: String
    @Guide(description: "1-based positions of items under this heading", .maximumCount(10))
    var items: [Int]
}

@Generable
struct AppleFMWindow {
    var title: String
    var gist: String
    @Guide(.anyOf(["conversation", "background", "media", "brief", "alone"]))
    var classification: String
    @Guide(.maximumCount(10))
    var items: [AppleFMItem]
    @Guide(.maximumCount(5))
    var sections: [AppleFMSection]
}

@Generable
struct AppleFMSummary {
    var title: String
    var gist: String
}

struct AppleFMSession: LocalModelSession {
    let model: SystemLanguageModel

    var contextSize: Int { model.contextSize }

    /// Fix 2: counting errors go through `map` like `window` and `summary`, so a cancellation
    /// surfaced by the SDK reaches the windowing as `CancellationError`, not as a count failure.
    func overheadTokens(_ call: LocalModelCall) async throws -> Int {
        do {
            switch call {
            case .window:
                return try await model.tokenCount(for: Instructions(LocalExtractionContract.windowInstructions))
                    + model.tokenCount(for: AppleFMWindow.generationSchema)
            case .summary:
                return try await model.tokenCount(for: Instructions(LocalExtractionContract.summaryInstructions))
                    + model.tokenCount(for: AppleFMSummary.generationSchema)
            }
        } catch { throw Self.map(error) }
    }

    func tokenCount(_ text: String) async throws -> Int {
        do { return try await model.tokenCount(for: text) } catch { throw Self.map(error) }
    }

    func window(_ prompt: String) async throws -> LocalWindowReply {
        let session = LanguageModelSession(model: model, instructions: LocalExtractionContract.windowInstructions)
        do {
            let reply = try await session.respond(to: prompt, generating: AppleFMWindow.self, includeSchemaInPrompt: true).content
            return LocalWindowReply(title: reply.title, gist: reply.gist, items: reply.items.map {
                .init(evidence: $0.evidence, kind: $0.kind, text: $0.text, direction: $0.direction, dueDate: $0.dueDate, chunks: $0.chunks, confidence: $0.confidence)
            }, classification: reply.classification, sections: reply.sections.map { .init(heading: $0.heading, items: $0.items) })
        } catch { throw Self.map(error) }
    }

    func summary(_ prompt: String) async throws -> LocalSummaryReply {
        let session = LanguageModelSession(model: model, instructions: LocalExtractionContract.summaryInstructions)
        do {
            let reply = try await session.respond(to: prompt, generating: AppleFMSummary.self, includeSchemaInPrompt: true).content
            return LocalSummaryReply(title: reply.title, gist: reply.gist)
        } catch { throw Self.map(error) }
    }

    /// Codes only: no model or transcript text is carried in the error.
    static func map(_ error: Error) -> Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        guard let error = error as? LanguageModelError else { return LocalModelError.failed("apple_fm_error") }
        switch error {
        case .guardrailViolation, .refusal: return LocalModelError.refused
        case .contextSizeExceeded: return LocalModelError.contextExceeded
        case .rateLimited: return LocalModelError.failed("rate_limited")
        case .timeout: return LocalModelError.failed("timeout")
        case .unsupportedLanguageOrLocale: return LocalModelError.failed("unsupported_language")
        default: return LocalModelError.failed("apple_fm_error")
        }
    }
}

#endif
