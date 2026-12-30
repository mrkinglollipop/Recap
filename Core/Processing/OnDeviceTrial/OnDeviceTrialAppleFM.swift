#if os(iOS)
import Foundation
import FoundationModels

// SPIKE: the on-device recap trial's model, Apple Foundation Models on the phone only
// (`SystemLanguageModel.default`), as `AppleFMEngine` uses it. Nothing here names or reaches a model
// that runs off the phone; a test reads this file to check. No test calls these types: the model is
// unavailable in the test host.

struct AppleFMTrialEngine: OnDeviceTrialEngine {
    var modelName: String { AppleFMEngine().modelName }
    func isAvailable() async -> Bool { await AppleFMEngine().isAvailable() }
    func unavailableReason() async -> String? {
        let availability = SystemLanguageModel.default.availability
        return availability == .available ? nil : String(describing: availability)
    }
    func currentSession() async throws -> any LocalModelSession { try await AppleFMEngine().load() }
    func fullSession() async throws -> any OnDeviceTrialSession { AppleFMTrialSession(model: SystemLanguageModel.default) }
}

@Generable
struct AppleFMTrialItem {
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
    @Guide(description: "A short lead-in for a parallel set, or empty")
    var label: String
    @Guide(description: "Short lines that belong under the item, usually none", .maximumCount(3))
    var subpoints: [String]
}

@Generable
struct AppleFMTrialSection {
    @Guide(description: "A heading specific to this conversation, or a TEMPLATE heading as written")
    var heading: String
    @Guide(description: "1-based positions of items under this heading", .maximumCount(12))
    var items: [Int]
}

@Generable
struct AppleFMTrialWindow {
    var title: String
    var gist: String
    @Guide(.anyOf(["conversation", "background", "media", "brief", "alone"]))
    var classification: String
    @Guide(.maximumCount(12))
    var items: [AppleFMTrialItem]
    @Guide(.maximumCount(5))
    var sections: [AppleFMTrialSection]
}

struct AppleFMTrialSession: OnDeviceTrialSession {
    let model: SystemLanguageModel

    var contextSize: Int { model.contextSize }

    func overheadTokens(_ call: LocalModelCall) async throws -> Int {
        do {
            switch call {
            case .window:
                return try await model.tokenCount(for: Instructions(OnDeviceTrialContract.windowInstructions))
                    + model.tokenCount(for: AppleFMTrialWindow.generationSchema)
            case .summary:
                return try await model.tokenCount(for: Instructions(OnDeviceTrialContract.summaryInstructions))
                    + model.tokenCount(for: AppleFMSummary.generationSchema)
            }
        } catch { throw AppleFMSession.map(error) }
    }

    func tokenCount(_ text: String) async throws -> Int {
        do { return try await model.tokenCount(for: text) } catch { throw AppleFMSession.map(error) }
    }

    func window(_ prompt: String) async throws -> OnDeviceTrialWindowReply {
        let session = LanguageModelSession(model: model, instructions: OnDeviceTrialContract.windowInstructions)
        do {
            let reply = try await session.respond(to: prompt, generating: AppleFMTrialWindow.self, includeSchemaInPrompt: true).content
            let items = reply.items.map { item -> OnDeviceTrialWindowReply.Item in
                let base = LocalWindowReply.Item(evidence: item.evidence, kind: item.kind, text: item.text, direction: item.direction,
                                                 dueDate: item.dueDate, chunks: item.chunks, confidence: item.confidence)
                return OnDeviceTrialWindowReply.Item(base: base, label: item.label, subpoints: item.subpoints)
            }
            let sections = reply.sections.map { LocalWindowReply.Section(heading: $0.heading, items: $0.items) }
            return OnDeviceTrialWindowReply(title: reply.title, gist: reply.gist, classification: reply.classification, items: items, sections: sections)
        } catch { throw AppleFMSession.map(error) }
    }

    func summary(_ prompt: String) async throws -> LocalSummaryReply {
        let session = LanguageModelSession(model: model, instructions: OnDeviceTrialContract.summaryInstructions)
        do {
            let reply = try await session.respond(to: prompt, generating: AppleFMSummary.self, includeSchemaInPrompt: true).content
            return LocalSummaryReply(title: reply.title, gist: reply.gist)
        } catch { throw AppleFMSession.map(error) }
    }
}

#endif
