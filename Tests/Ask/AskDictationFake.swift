import Foundation
@testable import Recap

@MainActor final class AskDictationFake: AskDictation {
    var available = true
    var starts = 0, stops = 0
    var output: AsyncThrowingStream<AskDictationResult, Error>.Continuation?
    func start() async throws -> AsyncThrowingStream<AskDictationResult, Error> {
        starts += 1
        let stream = AsyncThrowingStream<AskDictationResult, Error>.makeStream()
        output = stream.continuation
        return stream.stream
    }
    func stop() async { stops += 1; output?.finish(); output = nil }
    func say(_ text: String, final: Bool = false) { output?.yield(.init(text: text, isFinal: final)) }
}
