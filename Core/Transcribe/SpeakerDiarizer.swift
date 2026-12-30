import Foundation
import FluidAudio
import CoreML

/// One turn as the diarizer saw it, in seconds from the start of the samples it was given.
struct DiarizedTurn: Equatable {
    var label: String
    var start: Double
    var end: Double
}

/// A loaded diarization model. The pass loads one under the heavy-model lease, uses it for every
/// pending batch and releases it before giving the lease back (R29).
protocol SpeakerDiarizing: AnyObject {
    /// Loads (downloading once, on first use) the models. Throws when they cannot be had.
    func prepare() async throws
    /// Who spoke when, one speaker at a time, in 16 kHz mono samples.
    func turns(in samples: [Float]) async throws -> [DiarizedTurn]
    /// One speaker embedding per span (seconds), any length, in the same samples.
    func embeddings(in samples: [Float], spans: [Range<Double>]) async throws -> [[Float]]
    /// Drops the models' memory.
    func release()
}

/// FluidAudio's offline pipeline (pyannote community-1 segmentation, WeSpeaker v2 embeddings,
/// PLDA + VBx clustering) on Core ML. Models live in Application Support/FluidAudio/Models.
final class FluidSpeakerDiarizer: SpeakerDiarizing {
    private var manager: OfflineDiarizerManager?
    private let directory: URL?
    private let guardRail: ModelLoadGuard
    init(directory: URL? = nil, guardRail: ModelLoadGuard = .shared) { self.directory = directory; self.guardRail = guardRail }
    static var config: OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig()
        // Keep overlap evidence. Exclusive output hides simultaneous speakers and
        // makes mixed audio look like clean single-person training material.
        config.postProcessing.exclusiveSegments = false
        // 8 segmentation windows per call: about 100 MB at the peak instead of about 400 MB (FluidAudio's figures).
        config.segmentation.batchSize = 8
        config.embedding.batchSize = 8
        return config
    }
    /// SPK5: never use the GPU. FluidAudio defaults to `.all` for the segmentation, embedding and PLDA models,
    /// and iOS refuses GPU work in the background. The Neural Engine and CPU can run there, so recaps waiting
    /// for labels do not have to wait until Recap is on screen. With synthetic speech (FluidAudio 0.18.3, a Mac),
    /// the embeddings match `.all` closely enough for stored voice profiles to keep matching (PR notes).
    /// Fbank stays on the CPU, as FluidAudio pins it.
    static var modelConfiguration: MLModelConfiguration {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        return configuration
    }
    func prepare() async throws {
        guard manager == nil else { return }
        // Same Core ML crash risk as Parakeet (ModelLoadGuard): after one crash, diarization is off
        // until iOS changes, and recordings keep their transcripts without speaker turns.
        let directory = directory
        self.manager = try await guardRail.load("speaker-diarizer", steps: 1) { _ in
            let manager = OfflineDiarizerManager(config: Self.config)
            try await manager.prepareModels(directory: directory, configuration: Self.modelConfiguration)
            return manager
        }
    }
    func turns(in samples: [Float]) async throws -> [DiarizedTurn] {
        guard let manager else { throw OfflineDiarizationError.modelNotLoaded("offline-diarizer") }
        // The pipeline needs at least one 10 s window of audio; shorter batches are padded with silence.
        let padded = samples.count >= 160_000 ? samples : samples + [Float](repeating: 0, count: 160_000 - samples.count)
        let duration = Double(samples.count) / 16_000
        return try await manager.process(audio: padded).segments.compactMap { segment in
            let end = min(Double(segment.endTimeSeconds), duration)
            guard end > Double(segment.startTimeSeconds) else { return nil }
            return DiarizedTurn(label: segment.speakerId, start: Double(segment.startTimeSeconds), end: end)
        }
    }
    func embeddings(in samples: [Float], spans: [Range<Double>]) async throws -> [[Float]] {
        guard let manager else { throw OfflineDiarizationError.modelNotLoaded("offline-diarizer") }
        guard !spans.isEmpty else { return [] }
        return try await manager.embedSpans(audioSource: ArrayAudioSampleSource(samples: samples), spans: spans)
    }
    func release() { manager = nil }
}
