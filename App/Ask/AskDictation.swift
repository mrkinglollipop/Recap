import Foundation

struct AskDictationResult: Sendable {
    let text: String
    let isFinal: Bool
}

@MainActor protocol AskDictation: AnyObject {
    var available: Bool { get }
    func start() async throws -> AsyncThrowingStream<AskDictationResult, Error>
    func stop() async
}

/// ASK2's stop condition: the pinned Duo reports SpeechTranscriber unavailable and no assets.
/// Keep the live mic hidden until on-device SpeechAnalyzer dictation can be exercised.
@MainActor final class UnavailableAskDictation: AskDictation {
    let available = false
    enum Failure: Error { case unavailable }
    func start() async throws -> AsyncThrowingStream<AskDictationResult, Error> { throw Failure.unavailable }
    func stop() async {}
}
