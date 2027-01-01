import SwiftUI

/// A cold launch can post before AskRoot exists. Busy sheets also retain the next request.
@MainActor
final class SiriAsking: ObservableObject {
    enum Pending { case question(String), running(SiriQuestionRun) }
    static let shared = SiriAsking()
    @Published private(set) var request = 0
    private(set) var pending: [Pending] = []
    func ask(_ question: String) { pending.append(.question(question)); request += 1 }
    func open(_ run: SiriQuestionRun) { pending.append(.running(run)); request += 1 }
    @discardableResult
    func deliver(to model: AskCoordinator?) -> Bool {
        guard let model, model.canReceiveSiriQuestion, let next = pending.first else { return false }
        pending.removeFirst()
        switch next {
        case .question(let question): model.open(); model.submit(question)
        case .running(let run): model.resumeSiriQuestion(run)
        }
        return true
    }
}

/// Used by AskRoot and mounted directly in tests with an injected coordinator.
struct SiriQuestionDelivery: ViewModifier {
    @ObservedObject var model: AskCoordinator
    @ObservedObject var inbox: SiriAsking
    func body(content: Content) -> some View {
        content.onAppear { inbox.deliver(to: model) }
            .onChange(of: inbox.request) { _, _ in inbox.deliver(to: model) }
            .onChange(of: model.running) { _, running in if !running { inbox.deliver(to: model) } }
    }
}

/// The unstructured task belongs to the question, not Siri's deadline waiter or the sheet.
/// Hand-off never cancels it; the sheet's existing Cancel cancels this very task (R150).
@MainActor
final class SiriQuestionRun {
    let exchange: AskService.ExchangeID
    private(set) var task: Task<Void, Never>!
    private(set) var progress = AskToolLoop.Progress(phrase: "Thinking", costMicroUSD: 0, hasUnknownCost: false)
    private(set) var answer: String?
    private(set) var failure: String?
    var onProgress: ((AskToolLoop.Progress) -> Void)?
    private var waiters: [UUID: (String?) -> Void] = [:]

    init(question: String, service: AskService, model: String, snapshot: ProviderModel?) throws {
        exchange = try service.start(question: question, scope: .everything, label: "")
        task = Task {
            let state = await service.run(exchange, question: question, scope: .everything, model: model, snapshot: snapshot) { value in
                await self.update(value)
            }
            switch state {
            case .failed(let error): failure = error.errorDescription
            case .ownModelFailed(let error): failure = error.errorDescription
            case .hostedFailed(let hosted): failure = hosted.message
            default: break
            }
            do {
                let text = try service.asks.exchanges(threadID: exchange.threadID).first { $0.uid == exchange.uid }?.answer ?? ""
                answer = failure ?? (text.isEmpty ? "No answer available." : text)
            } catch { answer = "Could not load this answer." }
            let completions = waiters.values; waiters.removeAll()
            for complete in completions { complete(answer) }
        }
    }
    private func update(_ value: AskToolLoop.Progress) { progress = value; onProgress?(value) }

    /// Timeout resolves only this continuation. It neither awaits nor cancels the service task.
    func answer(upTo seconds: TimeInterval) async -> String? {
        if let answer { return answer }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            let timer = Task {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                waiters.removeValue(forKey: id)?(nil)
            }
            waiters[id] = { answer in timer.cancel(); continuation.resume(returning: answer) }
        }
    }

    static func respond(question: String, service: AskService, choices: AskModelSettings,
                        seconds: TimeInterval = AskRecapIntent.handoffSeconds, inbox: SiriAsking,
                        handoff: () async throws -> Void) async throws -> String {
        let run = try SiriQuestionRun(question: question, service: service, model: choices.model, snapshot: choices.snapshot)
        if let answer = await run.answer(upTo: seconds) { return answer }
        inbox.open(run)
        try await handoff()
        return "Question is running in Recap."
    }
}
