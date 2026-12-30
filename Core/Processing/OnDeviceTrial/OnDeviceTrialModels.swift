import Foundation

// SPIKE: the on-device recap trial (docs/handoff/briefs/ondevice-recap-trial.md). Everything in
// Core/Processing/OnDeviceTrial/, App/Settings/OnDeviceTrial/ and Tests/Processing/OnDeviceTrialTests.swift
// is spike-only and is deleted with those folders and the one Diagnostics link in AboutSettingsScreen.
//
// The trial reads conversations that already have a Claude recap, writes the on-device model's
// recap of each into its own file, and never writes the database: no recap, summary, item, job,
// person, topic, day, mirror, sync or spend row changes, and nothing is uploaded.

enum OnDeviceTrial {
    static let defaultLimit = 60
    /// The most conversations one trial plans; a larger request is cut to this.
    static let maxLimit = 150
    static let formatVersion = 1
    static let exportFormat = "recap-ondevice-trial"

    static func clampedLimit(_ requested: Int) -> Int { min(max(requested, 1), maxLimit) }

    /// Dev installs only (the owner's dev builds and Debug), told apart as `CrashReporting` and
    /// `BoundaryObservation.Clips.standard` do: a Release dev install carries an embedded
    /// provisioning profile; TestFlight and App Store builds do not.
    static var isDevInstall: Bool {
        #if DEBUG
        return true
        #else
        return Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil
        #endif
    }

    static func thermal(_ state: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// A code for an error, never its text (model output or transcript words must not leak).
    static func code(_ error: Error) -> String {
        guard let error = error as? LocalModelError else { return "error_" + String(describing: type(of: error)) }
        switch error {
        case .refused: return "refused"
        case .contextExceeded: return "context_exceeded"
        case .failed(let code): return code
        }
    }
}

/// Which on-device recap a run is. `current` is the shipping fallback, byte for byte
/// (`LocalWindowing` with prompt 6); `full` is the trial's full-recap prompt (`OnDeviceTrialContract`).
enum OnDeviceTrialVariant: String, Codable, CaseIterable, Sendable {
    case current, full
}

/// The Claude recap as stored, for comparison. Read only.
struct OnDeviceTrialStored: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        var kind: String
        var text: String
        var direction: String
        var dueDate: String
    }
    var provider: String
    var model: String
    /// The cloud model's classification, when it can be recovered independently of an owner override.
    var classification: String?
    /// The owner's own hide or show choice, if they set one.
    var ownerHidden: Bool?
    var title: String
    var gist: String
    var items: [Item]
    var headings: [String]
}

/// One conversation to run, read in one transaction.
struct OnDeviceTrialCase: Equatable, Sendable {
    let conversationID: Int64
    let transcriptRev: Int64
    let start: Int64
    let end: Int64
    let stored: OnDeviceTrialStored
    /// The shipping fallback's input: the frozen outline always goes as a TEMPLATE line, as
    /// `LocalExtractorRunner` sends it.
    let currentInput: LocalExtractionInput
    /// The full variant's input: no TEMPLATE line when the outline is Auto (LAY1), as the cloud request.
    let fullInput: LocalExtractionInput
}

/// What the on-device model wrote, after validation.
struct OnDeviceTrialOutput: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        var kind: String
        var text: String
        var direction: String
        var dueDate: String
        var confidence: String
        var evidence: String
        var label: String
        var subpoints: [String]
        var chunks: [String]
    }
    struct Section: Codable, Equatable, Sendable {
        var heading: String
        /// 0-based positions into `items`.
        var items: [Int]
    }
    var title: String
    var gist: String
    var classification: String
    var items: [Item]
    var sections: [Section]
}

/// One variant on one conversation.
struct OnDeviceTrialRun: Codable, Equatable, Sendable {
    var variant: OnDeviceTrialVariant
    /// What the device reported (`system-coreAdvanced3`, `system-core3` or `system`).
    var modelName: String
    var contextSize: Int?
    var windowCalls = 0
    var summaryCalls = 0
    var refusedCalls = 0
    var contextExceededCalls = 0
    /// Codes of other failed calls.
    var failedCalls: [String] = []
    var seconds: Double = 0
    var thermalStart: String = ""
    var thermalEnd: String = ""
    /// The whole pass failed with this code; `output` is nil.
    var error: String?
    /// nil when nothing came out (every window refused, or nothing usable) or on `error`.
    var output: OnDeviceTrialOutput?
    var calls: Int { windowCalls + summaryCalls }
}

struct OnDeviceTrialResult: Codable, Equatable, Sendable {
    var conversationID: Int64
    var transcriptRev: Int64
    var start: Int64
    var end: Int64
    var lines: Int
    var inputCharacters: Int
    var stored: OnDeviceTrialStored
    var runs: [OnDeviceTrialRun]
    var finishedAt: Int64
    var minutes: Double { Double(max(0, end - start)) / 60_000 }
}

/// The trial file: the plan, made once, and the results so far. Resume runs what is left.
struct OnDeviceTrialState: Codable, Equatable, Sendable {
    var version = OnDeviceTrial.formatVersion
    var createdAt: Int64
    var limit: Int
    var variants: [OnDeviceTrialVariant]
    /// Conversation ids in the order they run: shortest first for a new trial (an older file's is newest first).
    var planned: [Int64]
    var results: [OnDeviceTrialResult] = []

    var remaining: [Int64] {
        let done = Set(results.map(\.conversationID))
        return planned.filter { !done.contains($0) }
    }

    /// Keeps only results and plans whose conversation is still the one that was read: a
    /// conversation that was forgotten in part (its `transcript_rev` moved), deleted, merged or
    /// reopened leaves the trial, so a Forget also reaches the trial's copy the next time it opens.
    func keeping(current: [Int64: Int64]) -> OnDeviceTrialState {
        var copy = self
        copy.results = results.filter { current[$0.conversationID] == $0.transcriptRev }
        let done = Set(copy.results.map(\.conversationID))
        copy.planned = planned.filter { current[$0] != nil || done.contains($0) }
        return copy
    }
}

// MARK: - Comparison

struct OnDeviceTrialMetrics: Codable, Equatable, Sendable {
    struct Classification: Codable, Equatable, Sendable {
        /// Runs with an output, compared with the stored recap's classification.
        var compared = 0
        var agreed = 0
        /// Stored as a conversation, called something else on the device (would wrongly lose its card).
        var realCalledNot = 0
        /// Stored as not a conversation, called a conversation on the device (would keep a card it should not).
        var notCaught = 0
        /// "stored>device" counts, for every disagreement.
        var disagreements: [String: Int] = [:]
        /// Against the owner's own hide or show choice, if they set one.
        var ownerCompared = 0
        var ownerAgreed = 0
        /// agreed / compared; nil with nothing compared.
        var agreementRate: Double?
    }
    struct Timing: Codable, Equatable, Sendable {
        var count = 0
        var medianSeconds: Double?
        var p90Seconds: Double?
        var maxSeconds: Double?
        /// Seconds of model time per minute of conversation, median.
        var medianSecondsPerMinute: Double?
        var medianCalls: Double?
    }
    var variant: OnDeviceTrialVariant
    var conversations = 0
    var withOutput = 0
    var empty = 0
    var failed = 0
    /// Conversations where at least one call was refused by the guardrails.
    var anyRefused = 0
    var classification = Classification()
    var timing = Timing()
    var errorCodes: [String: Int] = [:]
    var modelNames: [String: Int] = [:]
    var contextSizes: [String: Int] = [:]

    static func isConversation(_ classification: String) -> Bool { classification == ConversationRules.Reason.conversation }

    static func compute(_ results: [OnDeviceTrialResult], variant: OnDeviceTrialVariant) -> OnDeviceTrialMetrics {
        var metrics = OnDeviceTrialMetrics(variant: variant)
        var seconds: [Double] = [], perMinute: [Double] = [], calls: [Double] = []
        for result in results {
            guard let run = result.runs.first(where: { $0.variant == variant }) else { continue }
            metrics.conversations += 1
            metrics.modelNames[run.modelName, default: 0] += 1
            metrics.contextSizes[run.contextSize.map(String.init) ?? "unknown", default: 0] += 1
            if run.refusedCalls > 0 { metrics.anyRefused += 1 }
            for code in run.failedCalls { metrics.errorCodes[code, default: 0] += 1 }
            if let error = run.error {
                metrics.failed += 1
                // A model call already contributes its code through `failedCalls`. Keep startup
                // and other pre-call failures visible without counting a terminal call twice.
                if run.failedCalls.isEmpty { metrics.errorCodes[error, default: 0] += 1 }
                continue
            }
            seconds.append(run.seconds)
            calls.append(Double(run.calls))
            if result.minutes > 0 { perMinute.append(run.seconds / result.minutes) }
            guard let output = run.output else { metrics.empty += 1; continue }
            metrics.withOutput += 1
            let device = output.classification
            if let stored = result.stored.classification {
                metrics.classification.compared += 1
                if stored == device {
                    metrics.classification.agreed += 1
                } else {
                    metrics.classification.disagreements["\(stored)>\(device)", default: 0] += 1
                    if isConversation(stored) && !isConversation(device) { metrics.classification.realCalledNot += 1 }
                    if !isConversation(stored) && isConversation(device) { metrics.classification.notCaught += 1 }
                }
            }
            if let hidden = result.stored.ownerHidden {
                metrics.classification.ownerCompared += 1
                if hidden == !isConversation(device) { metrics.classification.ownerAgreed += 1 }
            }
        }
        let compared = metrics.classification.compared
        metrics.classification.agreementRate = compared == 0 ? nil : Double(metrics.classification.agreed) / Double(compared)
        metrics.timing = Timing(count: seconds.count, medianSeconds: percentile(seconds, 0.5), p90Seconds: percentile(seconds, 0.9),
                                maxSeconds: seconds.max(), medianSecondsPerMinute: percentile(perMinute, 0.5), medianCalls: percentile(calls, 0.5))
        return metrics
    }

    /// Nearest rank: the smallest value with at least `fraction` of the values at or below it.
    static func percentile(_ values: [Double], _ fraction: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = Int((fraction * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }
}

// MARK: - Export

/// The one file the owner may share. It holds their conversation content (titles, gists, items and
/// quoted evidence), so the app writes it only when they tap Export and sends it only where they choose.
struct OnDeviceTrialExport: Codable, Equatable, Sendable {
    struct Device: Codable, Equatable, Sendable {
        var hardware: String
        var system: String
        var app: String
    }
    var format = OnDeviceTrial.exportFormat
    var version = OnDeviceTrial.formatVersion
    var exportedAt: Int64
    var device: Device
    var createdAt: Int64
    var limit: Int
    var planned: Int
    var metrics: [OnDeviceTrialMetrics]
    var results: [OnDeviceTrialResult]

    static func make(_ state: OnDeviceTrialState, device: Device, now: Int64) -> OnDeviceTrialExport {
        OnDeviceTrialExport(exportedAt: now, device: device, createdAt: state.createdAt, limit: state.limit, planned: state.planned.count,
                            metrics: state.variants.map { OnDeviceTrialMetrics.compute(state.results, variant: $0) },
                            results: state.results)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

/// Where the conversation being run is, for the screen: the calls made so far in the current variant.
struct OnDeviceTrialCallProgress: Equatable, Sendable {
    var variant: OnDeviceTrialVariant
    /// 1-based position of the variant among the trial's variants, and how many there are.
    var variantNumber: Int
    var variantCount: Int
    /// Calls started so far; 0 while the pass is being set up.
    var call: Int
    /// Calls the pass plans; nil until its windows are known (and always for today's device recap).
    var expected: Int?

    /// "Case 1 of 10 · call 3 of 22"; with two variants the variant is named first.
    func text(caseNumber: Int, caseCount: Int) -> String {
        var line = "Case \(caseNumber) of \(caseCount) · "
        if variantCount > 1 { line += (variant == .full ? "full recap, " : "today's recap, ") }
        guard call > 0 else { return line + "starting" }
        if let expected { return line + "call \(call) of \(max(expected, call))" }
        return line + "call \(call)"
    }
}
