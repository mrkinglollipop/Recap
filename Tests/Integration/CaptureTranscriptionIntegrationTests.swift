import XCTest
import GRDB
import BackgroundTasks
@testable import Recap

private final class IntegrationSTT: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript, Error>
    private let continuation: AsyncThrowingStream<TimedTranscript, Error>.Continuation
    var samples: [Int16] = []
    var text = "integrated speech"
    var scripted: [TimedTranscript]?
    var finishError: Error?
    var resultError: Error?
    var onFinish: (() throws -> Void)?
    var suspendFinish: (() async -> Void)?
    init() {
        let pair = AsyncThrowingStream<TimedTranscript, Error>.makeStream()
        results = pair.stream; continuation = pair.continuation
    }
    func ingest(_ pcm: PCMChunk) async throws { samples.append(contentsOf: pcm.samples) }
    func finish() async throws {
        do {
            await suspendFinish?()
            try onFinish?()
            if let finishError { throw finishError }
            if let resultError { continuation.finish(throwing: resultError); return }
            if let scripted {
                for result in scripted { continuation.yield(result) }
            } else if !text.isEmpty {
                continuation.yield(TimedTranscript(startUnixMilliseconds: 0, endUnixMilliseconds: UInt64(samples.count / 16),
                    text: text, engine: "integration", isFinal: true))
            }
            continuation.finish()
        } catch { continuation.finish(throwing: error); throw error }
    }
}
private final class IntegrationFactory {
    var engines: [IntegrationSTT] = []
    var configure: ((IntegrationSTT, Int) -> Void)?
    func make() -> IntegrationSTT {
        let engine = IntegrationSTT(); configure?(engine, engines.count)
        engines.append(engine); return engine
    }
}
private final class IntegrationClock {
    var milliseconds: UInt64
    init(_ milliseconds: UInt64) { self.milliseconds = milliseconds }
    func now() -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }
}
private final class InstallationFailure: Error {}
private struct RegistrationFailure: LocalizedError {
    let errorDescription: String? = "Historical registration failed"
}

@MainActor
private final class ManualTranscriptScheduler: TranscriptCatchUpScheduling {
    var delays: [TimeInterval] = []
    var fire: (() -> Void)?
    var cancellations = 0
    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> () -> Void {
        delays.append(seconds); fire = action
        return { [weak self] in self?.fire = nil; self?.cancellations += 1 }
    }
    func advance() { let action = fire; fire = nil; action?() }
}
private final class FakeCatchUpScheduler: TranscriptionCatchUpScheduling {
    var requests: [BGProcessingTaskRequest] = []
    var refusal: Error?
    func submit(_ request: BGProcessingTaskRequest) throws { requests.append(request); if let refusal { throw refusal } }
}
@MainActor
private final class FinishGate {
    var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

final class CaptureTranscriptionIntegrationTests: XCTestCase {
    private let origin: UInt64 = 1_000_000
    private func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func packet() throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames"))
        let fixture = try Data(contentsOf: url)
        let count: UInt16 = try fixture.integer(at: 0)
        return fixture.subdata(in: 2..<(2 + Int(count)))
    }
    private func record(time: UInt64, id: UInt16, packet: Data) -> Data {
        var result = Data(); result.appendInteger(time); result.appendInteger(id); result.appendInteger(id)
        result.appendInteger(UInt64(1)); result.append(CaptureSource.live.rawValue)
        result.appendInteger(UInt32(packet.count)); result.append(packet)
        return result
    }
    @discardableResult
    private func write(_ storage: RecapStorage, directory: URL? = nil, frames: Int = 1, start: UInt64 = 1_000_000) throws -> URL {
        let store = try CaptureStore(directory: directory ?? storage.liveDirectory, rotationSeconds: 3600)
        let opus = try packet()
        for index in 0..<frames {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: start + UInt64(index * 20), packetID: UInt16(index),
                streamID: 1, source: .live, opus: opus))
        }
        try store.close(); return try XCTUnwrap(store.segmentURLs().first)
    }
    private func append(_ bytes: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: bytes); try handle.synchronize()
    }
    private func progress(_ repository: TranscriptRepository) throws -> (Int, UInt64?) {
        // S2 removes closed, consumed files from the pending list; durable
        // progress remains inspectable after sealing.
        let id = try repository.database.queue.read { try Int64.fetchOne($0, sql: "SELECT segment_id FROM transcription_progress ORDER BY segment_id LIMIT 1")! }
        let progress = try repository.progress(segment: id)
        return (progress.frames, progress.bytes)
    }
    private func chunks(_ repository: TranscriptRepository) throws -> [TranscriptChunk] {
        try repository.chunks(day: Date(timeIntervalSince1970: Double(origin) / 1000))
    }
    func testCaptureAndRepositoryShareDatabaseAndDiscoverAllAudioTrees() async throws {
        let storage = try RecapStorage(root: temporaryRoot())
        let disk = try DiskCapturePersistence(storage: storage)
        let repository = try TranscriptRepository(storage: storage)
        XCTAssertTrue(disk.database === storage.database)
        XCTAssertTrue(repository.database === disk.database)
        try disk.bookmark(at: origin)
        let bookmarks = try await repository.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM bookmark") }
        XCTAssertEqual(bookmarks, 1)
        for directory in [storage.liveDirectory, storage.ringDirectory, storage.importDirectory] {
            try write(storage, directory: directory.appendingPathComponent("nested"))
        }
        try storage.registerAudioFiles(in: repository)
        XCTAssertEqual(try repository.segments().count, 3)
        let paths = try await repository.database.queue.read { try String.fetchAll($0, sql: "SELECT audio_path FROM segment") }
        XCTAssertEqual(Set(paths.map { $0.split(separator: "/").prefix(2).joined(separator: "/") }), ["audio/live", "audio/ring", "audio/import"])
        XCTAssertTrue(paths.allSatisfy { !$0.hasPrefix("/") })
        let factory = IntegrationFactory()
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        XCTAssertEqual(factory.engines.count, 3)
        XCTAssertEqual(try chunks(repository).count, 3)
        XCTAssertTrue(factory.engines.allSatisfy { $0.samples.count == 320 })
    }
    func testDiskCaptureAudioIsImmediatelyDiscoveredAndTranscribed() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let disk = try DiskCapturePersistence(storage: storage)
        let repository = try TranscriptRepository(storage: storage)
        let opus = try packet()
        try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: origin, packetID: 0, source: .live, opus: opus))
        try disk.appendRing(CapturedFrame(arrivalUnixMilliseconds: origin + 10_000, packetID: 0, source: .ring, opus: opus))
        try disk.flushRing()
        try storage.registerAudioFiles(in: repository)
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [320, 320])
        XCTAssertEqual(try chunks(repository).count, 2)
    }
    #if DEBUG
    func testBundledReplayPrefixProducesSegmentAndTranscript() async throws {
        guard let soak = Bundle.main.url(forResource: "SyntheticSoak", withExtension: "opuslog") else {
            return XCTFail("SyntheticSoak.opuslog is missing from the app bundle")
        }
        let storage = try RecapStorage(root: temporaryRoot())
        let persistence = try DiskCapturePersistence(storage: storage)
        let frameCount = try await ReplayCapture.replay(soak, persistence: persistence, paced: false, frameLimit: 500)
        XCTAssertEqual(frameCount, 500)
        try persistence.closeLive()

        let repository = try TranscriptRepository(storage: storage)
        try storage.registerAudioFiles(in: repository)
        XCTAssertFalse(try repository.segments().isEmpty)
        try await TranscriptionCoordinator(repository: repository) { IntegrationSTT() }.catchUp()
        XCTAssertFalse(try repository.chunks(day: Date()).isEmpty)
    }
    #endif
    #if DEBUG
    func testSampleImporterWritesOnlyImportTreeUsingSharedDatabase() throws {
        let storage = try RecapStorage(root: temporaryRoot())
        let repository = try TranscriptRepository(storage: storage)
        try SampleAudioImporter.importSample(storage: storage, repository: repository, start: origin)
        let paths = try repository.segments().map { $0.1.path }
        XCTAssertFalse(paths.isEmpty)
        XCTAssertTrue(paths.allSatisfy { $0.hasPrefix(storage.importDirectory.path + "/") })
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storage.liveDirectory.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storage.ringDirectory.path).isEmpty)
    }
    #endif
    func testSharedStorageDoesNotConstructRealContainerInTestHost() {
        XCTAssertNotNil(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"])
        XCTAssertThrowsError(try RecapStorage.shared.get()) { error in
            guard case RecapStorage.StorageError.testHost = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }
    func testRelativePathsSurviveRootMoveForActualTranscriptionAndPlayback() async throws {
        let root = temporaryRoot(), moved = temporaryRoot()
        do {
            let storage = try RecapStorage(root: root)
            try write(storage, frames: 3)
            let repository = try TranscriptRepository(storage: storage)
            try storage.registerAudioFiles(in: repository)
        }
        try FileManager.default.moveItem(at: root, to: moved)
        let storage = try RecapStorage(root: moved)
        let repository = try TranscriptRepository(storage: storage)
        let factory = IntegrationFactory()
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        let chunk = try XCTUnwrap(chunks(repository).first)
        XCTAssertTrue(chunk.audioPath.hasPrefix("audio/live/"))
        XCTAssertEqual(repository.audioURL(path: chunk.audioPath), moved.appendingPathComponent(chunk.audioPath))
        XCTAssertEqual(TranscriptionAudio.process(try TranscriptPlayback.samples(for: chunk, root: moved)), factory.engines[0].samples)
        XCTAssertEqual(factory.engines[0].samples.count, 960)
    }
    func testUnchangedFinishedGarbageSkipsRegistrationReaderDecoderAndEngine() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        let url = try write(storage, frames: 2)
        try storage.registerAudioFiles(in: repository)
        let coordinator = TranscriptionCoordinator(repository: repository) { factory.make() }
        try await coordinator.catchUp()
        let size = try Data(contentsOf: url).count
        try Data(repeating: 0xFF, count: size).write(to: url)
        try storage.registerAudioFiles(in: repository)
        try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.count, 1)
        XCTAssertEqual(try progress(repository).1, UInt64(size))
    }
    func testTruncatedPayloadIsRetryableAndPlaybackUsesCompleteFrames() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { _ in true })
        let url = try write(storage)
        let initialSize = try Data(contentsOf: url).count
        let second = record(time: origin + 20, id: 1, packet: try packet())
        try append(second.dropLast(3), to: url)
        try storage.registerAudioFiles(in: repository)
        let strict = try CaptureFileReader(url: url)
        XCTAssertNotNil(try strict.next()); XCTAssertThrowsError(try strict.next())
        let coordinator = TranscriptionCoordinator(repository: repository) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertEqual(try progress(repository).0, 1)
        XCTAssertEqual(try progress(repository).1, UInt64(initialSize))
        let first = try XCTUnwrap(chunks(repository).first)
        XCTAssertEqual(try TranscriptPlayback.samples(for: first, root: storage.root).count, 320)
        try append(second.suffix(3), to: url)
        try await coordinator.catchUp()
        XCTAssertEqual(try progress(repository).0, 2)
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [320, 320])
        let full = try SegmentAudioReader(url: url)
        _ = try full.next()
        XCTAssertEqual(TranscriptionAudio.process(try XCTUnwrap(full.next()).samples), factory.engines[1].samples)
    }
    func testTruncatedMetadataIsRetryableAndHeaderRemainsStrict() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { _ in true })
        let url = try write(storage)
        let second = record(time: origin + 20, id: 1, packet: try packet())
        try append(second.prefix(8), to: url)
        try storage.registerAudioFiles(in: repository)
        let coordinator = TranscriptionCoordinator(repository: repository) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertEqual(try progress(repository).0, 1)
        try append(second.dropFirst(8), to: url)
        try await coordinator.catchUp()
        XCTAssertEqual(try progress(repository).0, 2)
        let bad = storage.importDirectory.appendingPathComponent("bad.opuslog")
        try Data([1,2,3]).write(to: bad)
        XCTAssertThrowsError(try CaptureFileReader(url: bad, tolerateTruncatedFinalRecord: true))
    }
    func testFreshTrailingBatchHeldUntilExactlyThreeSecondsWithoutFileGrowth() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        // The quiet-window hold applies to a capture that is still being written; a closed file's tail is complete (#116).
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { _ in true }), clock = IntegrationClock(origin + 2_999)
        try write(storage)
        try storage.registerAudioFiles(in: repository)
        let coordinator = TranscriptionCoordinator(repository: repository, now: clock.now) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertTrue(factory.engines.isEmpty)
        XCTAssertEqual(try progress(repository).0, 0); XCTAssertNil(try progress(repository).1)
        clock.milliseconds += 1
        try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.count, 1)
        XCTAssertNotNil(try progress(repository).1)
    }
    func testFullOlderBatchCommitsWhileFreshTailAndSilenceStayRetryable() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        // Open capture: only an open file's fresh tail waits for the quiet window (#116).
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { _ in true }), clock = IntegrationClock(origin + 1_000)
        factory.configure = { engine, _ in engine.text = "" }
        try write(storage, frames: 51)
        try storage.registerAudioFiles(in: repository)
        let coordinator = TranscriptionCoordinator(repository: repository, maxChunkSeconds: 1, now: clock.now) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [16_000])
        XCTAssertEqual(try progress(repository).0, 50); XCTAssertNil(try progress(repository).1)
        clock.milliseconds += 3_000
        try await coordinator.catchUp(); try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [16_000, 320])
        XCTAssertEqual(try progress(repository).0, 51); XCTAssertNotNil(try progress(repository).1)
        XCTAssertTrue(try chunks(repository).isEmpty)
    }
    func testGrowthDuringEngineFinishIsNotMarkedConsumedAndDecoderStateReplays() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        let url = try write(storage)
        let initialSize = try Data(contentsOf: url).count
        let second = record(time: origin + 20, id: 1, packet: try packet())
        factory.configure = { engine, index in if index == 0 { engine.onFinish = { try self.append(second, to: url) } } }
        try storage.registerAudioFiles(in: repository)
        let coordinator = TranscriptionCoordinator(repository: repository) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertEqual(try progress(repository).1, UInt64(initialSize))
        try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [320, 320])
        let reader = try SegmentAudioReader(url: url)
        _ = try reader.next()
        XCTAssertEqual(TranscriptionAudio.process(try XCTUnwrap(reader.next()).samples), factory.engines[1].samples)
    }
    func testLossConcealmentGroupRemainsAtomicAcrossCommittedCursor() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { _ in true }), clock = IntegrationClock(origin + 4_000)
        let url = try write(storage, frames: 50)
        try storage.registerAudioFiles(in: repository)
        let coordinator = TranscriptionCoordinator(repository: repository, maxChunkSeconds: 1, now: clock.now) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertEqual(try progress(repository).0, 50)
        try append(record(time: origin + 1_040, id: 52, packet: try packet()), to: url)
        clock.milliseconds += 3_000
        try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [16_000, 960])
        XCTAssertEqual(try progress(repository).0, 51)
        let chunk = try XCTUnwrap(chunks(repository).last)
        XCTAssertEqual(TranscriptionAudio.process(try TranscriptPlayback.samples(for: chunk, root: storage.root)), factory.engines[1].samples)
    }
    func testUnavailableAtFactoryAbortsBeforeSecondSegment() async throws {
        let storage = try RecapStorage(root: temporaryRoot())
        let repository = try TranscriptRepository(storage: storage)
        try write(storage); try write(storage, start: origin + 10_000)
        try storage.registerAudioFiles(in: repository)
        var calls = 0
        do {
            try await TranscriptionCoordinator(repository: repository) {
                calls += 1; throw TranscriptionError.unavailable
            }.catchUp()
            XCTFail("Expected unavailable")
        } catch TranscriptionError.unavailable { }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(try chunks(repository).isEmpty)
    }
    func testUnsupportedLocaleFromResultsAbortsBeforeSecondSegment() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        try write(storage); try write(storage, start: origin + 10_000)
        try storage.registerAudioFiles(in: repository)
        factory.configure = { engine, _ in engine.resultError = TranscriptionError.unsupportedLocale }
        do {
            try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
            XCTFail("Expected unsupported locale")
        } catch TranscriptionError.unsupportedLocale { }
        XCTAssertEqual(factory.engines.count, 1)
    }
    func testAssetInstallationFailureAbortsWithOriginalError() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage), failure = InstallationFailure()
        try write(storage); try write(storage, start: origin + 10_000)
        try storage.registerAudioFiles(in: repository)
        factory.configure = { engine, _ in engine.finishError = TranscriptionError.assetInstallationFailed(failure) }
        do {
            try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
            XCTFail("Expected installation error")
        } catch { XCTAssertTrue((error as? InstallationFailure) === failure) }
        XCTAssertEqual(factory.engines.count, 1)
    }
    func testOrdinaryFailureContinuesAndReturnsFirstError() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage), failure = InstallationFailure()
        try write(storage); try write(storage, start: origin + 10_000)
        try storage.registerAudioFiles(in: repository)
        factory.configure = { engine, index in if index == 0 { engine.finishError = failure } }
        do {
            try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
            XCTFail("Expected first error")
        } catch { XCTAssertTrue((error as? InstallationFailure) === failure) }
        XCTAssertEqual(factory.engines.count, 2)
        XCTAssertEqual(try chunks(repository).count, 1)
    }
    private func skipCount(_ repository: TranscriptRepository) throws -> Int {
        try repository.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM connection_event WHERE kind='transcription_skip'")! }
    }
    func testRingFramesFromSharedSecondTranscribeAsOneBatchAndPlayExactly() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        let store = try CaptureStore(directory: storage.ringDirectory)
        for i in 0..<4 {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: origin + UInt64(i * 20), packetID: UInt16(i / 2), streamID: 1, source: .ring, opus: try packet()))
        }
        try store.close(); try storage.registerAudioFiles(in: repository)
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [1_280])
        let chunk = try XCTUnwrap(chunks(repository).first)
        XCTAssertEqual(TranscriptionAudio.process(try TranscriptPlayback.samples(for: chunk, root: storage.root)), factory.engines[0].samples)
    }
    func testBadPayloadConcealsOneFrameAndLogsOnce() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        let url = try write(storage, frames: 3)
        for i in 3..<7 { try append(record(time: origin + UInt64(i * 20), id: UInt16(i), packet: i == 3 ? Data([0x10]) : try packet()), to: url) }
        try storage.registerAudioFiles(in: repository)
        let coordinator = TranscriptionCoordinator(repository: repository) { factory.make() }
        try await coordinator.catchUp(); try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [2_240])
        XCTAssertEqual(try progress(repository).0, 7)
        XCTAssertEqual(try skipCount(repository), 1)
        let chunk = try XCTUnwrap(chunks(repository).first)
        XCTAssertEqual(TranscriptionAudio.process(try TranscriptPlayback.samples(for: chunk, root: storage.root)), factory.engines[0].samples)
    }
    func testClosedInvalidRecordCommitsPrefixAndSealsAndEarlyPlaybackWorks() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        let url = try write(storage, frames: 3)
        var bad = record(time: origin + 60, id: 3, packet: try packet()); bad[20] = 255
        try append(bad, to: url); try storage.registerAudioFiles(in: repository)
        let coordinator = TranscriptionCoordinator(repository: repository) { factory.make() }
        for _ in 0..<2 {
            try await coordinator.catchUp()
        }
        XCTAssertEqual(try progress(repository).0, 3)
        XCTAssertEqual(try progress(repository).1, UInt64(try Data(contentsOf: url).count))
        XCTAssertTrue(try repository.segments().isEmpty)
        XCTAssertEqual(try skipCount(repository), 1)
        let chunk = try XCTUnwrap(chunks(repository).first)
        XCTAssertEqual(TranscriptionAudio.process(try TranscriptPlayback.samples(for: chunk, root: storage.root)), factory.engines[0].samples)
    }
    func testBunchedLiveTimesMapEachLineToItsOwnPCM() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        let url = try write(storage)
        for (i, offset) in [0, 0, 60, 60, 60].enumerated() {
            try append(record(time: origin + UInt64(offset), id: UInt16(i + 1), packet: try packet()), to: url)
        }
        factory.configure = { engine, _ in engine.scripted = [
            TimedTranscript(startUnixMilliseconds: 0, endUnixMilliseconds: 40, text: "alpha", engine: "test", isFinal: true),
            TimedTranscript(startUnixMilliseconds: 40, endUnixMilliseconds: 120, text: "beta", engine: "test", isFinal: true)] }
        try storage.registerAudioFiles(in: repository)
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        let lines = try chunks(repository); XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines.map(\.start), [1000, 1000.04])
        let reader = try SegmentAudioReader(url: url)
        var decoded: [Int16] = []
        while let frame = try reader.next() { decoded += frame.samples }
        // Playback keeps original PCM; ASR filters the whole chunk before slicing.
        XCTAssertEqual(try TranscriptPlayback.samples(for: lines[0], root: storage.root), Array(decoded[0..<640]))
        XCTAssertEqual(try TranscriptPlayback.samples(for: lines[1], root: storage.root), Array(decoded[640..<1920]))
        let prepared = TranscriptionAudio.process(decoded)
        XCTAssertEqual(Array(prepared[0..<640]), Array(factory.engines[0].samples[0..<640]))
        XCTAssertEqual(Array(prepared[640..<1920]), Array(factory.engines[0].samples[640..<1920]))
    }
    func testNotificationLossCapsConcealmentAfterCallbackStall() throws {
        let storage = try RecapStorage(root: temporaryRoot())
        let url = try write(storage)
        try append(record(time: origin + 1_000, id: 2, packet: try packet()), to: url)
        let reader = try SegmentAudioReader(url: url)
        _ = try reader.nextGroup()
        XCTAssertEqual(try reader.nextGroup()?.count, 2)
    }
    func testClockStepBackReopensFileAndPlaybackUsesOnlySecondFile() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let disk = try DiskCapturePersistence(storage: storage)
        for base in [origin, origin + 500] {
            for i in 0..<50 {
                try disk.appendLive(CapturedFrame(arrivalUnixMilliseconds: base + UInt64(i * 20), packetID: UInt16(i), streamID: 1, source: .live, opus: try packet()))
            }
        }
        try disk.flushLive()
        let repository = try TranscriptRepository(storage: storage)
        try storage.registerAudioFiles(in: repository)
        XCTAssertEqual(try repository.segments().count, 2)
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        let lines = try chunks(repository)
        XCTAssertEqual(lines.count, 2)
        guard lines.count == 2, factory.engines.count == 2 else { return }
        XCTAssertEqual(TranscriptionAudio.process(try TranscriptPlayback.samples(for: lines[1], root: storage.root)), factory.engines[1].samples)
        XCTAssertEqual(factory.engines[1].samples.count, 16_000)
    }
    func testEngineOverrunIsClampedAndLateStartsDropped() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        try write(storage, frames: 3); try storage.registerAudioFiles(in: repository)
        factory.configure = { engine, _ in engine.scripted = [
            TimedTranscript(startUnixMilliseconds: 0, endUnixMilliseconds: 80, text: "kept", engine: "test", isFinal: true),
            TimedTranscript(startUnixMilliseconds: 60, endUnixMilliseconds: 80, text: "edge", engine: "test", isFinal: true),
            TimedTranscript(startUnixMilliseconds: 100, endUnixMilliseconds: 120, text: "late", engine: "test", isFinal: true)] }
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        let lines = try chunks(repository)
        XCTAssertEqual(lines.map(\.text), ["kept"]); XCTAssertEqual(lines.first?.end, 1000.06)
        XCTAssertEqual(try progress(repository).0, 3)
    }
    func testReversedEngineResultStillFailsWithoutProgress() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        try write(storage, frames: 3); try storage.registerAudioFiles(in: repository)
        factory.configure = { engine, _ in engine.scripted = [TimedTranscript(startUnixMilliseconds: 40, endUnixMilliseconds: 20, text: "bad", engine: "test", isFinal: true)] }
        do { try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp(); XCTFail("Expected invalid range") }
        catch TranscriptionError.invalidResult { }
        XCTAssertEqual(try progress(repository).0, 0)
    }
    func testUnreadableFilesDoNotBlockGoodFileAndLogOnceAcrossRuns() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        try write(storage)
        try Data().write(to: storage.liveDirectory.appendingPathComponent("empty.opuslog"))
        try Data([1,2,3]).write(to: storage.ringDirectory.appendingPathComponent("bad.opuslog"))
        let coordinator = TranscriptionCoordinator(repository: repository) { factory.make() }
        for _ in 0..<2 { try storage.registerAudioFiles(in: repository); try await coordinator.catchUp() }
        XCTAssertEqual(factory.engines.count, 1); XCTAssertEqual(try skipCount(repository), 2)
        let details = try await repository.database.queue.read { try String.fetchAll($0, sql: "SELECT detail FROM connection_event WHERE kind='transcription_skip'") }
        XCTAssertTrue(details.contains { $0.contains("audio/live/empty.opuslog") })
        XCTAssertTrue(details.contains { $0.contains("audio/ring/bad.opuslog") })
    }

    func testHistoricalSegmentsIncludingCutTailSealAndNeverStatAgain() async throws {
        let root = temporaryRoot(), firstLaunch = try RecapStorage(root: root)
        var urls: [URL] = []
        for i in 0..<3 { urls.append(try write(firstLaunch, start: origin + UInt64(i * 10_000))) }
        try append(record(time: origin + 20, id: 1, packet: try packet()).prefix(8), to: urls[0])
        var listings = 0
        let storage = try RecapStorage(root: root, listAudioFiles: { directory in
            listings += 1; return try RecapStorage.audioFiles(directory)
        })
        let repository = try TranscriptRepository(storage: storage), factory = IntegrationFactory()
        let first = TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() }
        try await first.catchUp()
        XCTAssertTrue(try repository.segments().isEmpty)
        let sealed = try await repository.database.queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM transcription_progress WHERE sealed=1") }
        XCTAssertEqual(sealed, 3)
        var stats = 0
        let next = TranscriptionCoordinator(repository: repository, storage: storage, fileSize: { _ in stats += 1; throw WireError.invalidValue }) { factory.make() }
        try await next.catchUp(); try await next.catchUp()
        XCTAssertEqual(stats, 0); XCTAssertEqual(listings, 1)
        XCTAssertEqual(factory.engines.count, 3)
    }
    func testRelaunchDoesNotSealAudioAppendedAfterPreviousFinish() async throws {
        let root = temporaryRoot(), storage = try RecapStorage(root: root), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { _ in true })
        let url = try write(storage)
        try await TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() }.catchUp()
        try append(record(time: origin + 20, id: 1, packet: try packet()), to: url)
        let relaunched = try RecapStorage(root: root), replay = try TranscriptRepository(storage: relaunched)
        try await TranscriptionCoordinator(repository: replay, storage: relaunched) { factory.make() }.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [320, 320])
        XCTAssertTrue(try replay.segments().isEmpty)
        XCTAssertEqual(try chunks(replay).count, 2)
    }
    func testRegistrationCachesKnownFilesAndUsesUniqueIndex() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        let url = try write(storage)
        try storage.registerAudioFiles(in: repository)
        try Data().write(to: url)
        try storage.registerAudioFiles(in: repository)
        XCTAssertEqual(try skipCount(repository), 0)
        XCTAssertTrue(repository.isRegisteredThisProcess(url))
        try await repository.database.queue.write { db in
            let path = try String.fetchOne(db, sql: "SELECT audio_path FROM segment")!
            XCTAssertThrowsError(try db.execute(sql: "INSERT INTO segment(start_time,audio_path) VALUES(0,?)", arguments: [path]))
            let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + TranscriptRepository.pendingSegmentsSQL).map { (row: Row) -> String in row["detail"] }
            XCTAssertTrue(plan.contains { $0.contains("transcription_pending") }, "\(plan)")
            XCTAssertFalse(plan.contains { $0 == "SCAN s" }, "\(plan)")
            let indexes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='index'")
            XCTAssertTrue(indexes.contains("segment_start")); XCTAssertTrue(indexes.contains("segment_audio_path"))
        }
    }
    @MainActor
    private func settle(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        // The deadline only matters when the work never settles; passing runs return as soon as it does. The first
        // pass registers files, opens SQLite and starts the engine off the main actor, which took over 5 s on a loaded
        // Xcode Cloud simulator (pass 20261644), so allow 30 s.
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "Async work did not settle", file: file, line: line)
    }
    /// Cloud stage 1: a server result applied with its voices left to the phone starts the app's pass, which closes and
    /// labels the conversation (SPK5's after-close step). With recording stopped, nothing else would.
    @MainActor
    func testAServerResultLeavingVoicesToThePhoneStartsAPass() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        try write(storage)
        let factory = IntegrationFactory(), scheduler = ManualTranscriptScheduler()
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() },
            isActive: { active }, scheduler: scheduler)
        model.catchUp(); await settle { !model.busy && scheduler.delays.count == 1 }
        NotificationCenter.default.post(name: ServerProcessingEngine.voicesForPhone, object: nil)
        await settle { !model.busy && scheduler.delays.count == 2 }
        XCTAssertEqual(scheduler.delays, [30, 30], "a second pass ran")
        active = false; model.enteredBackground()
    }
    @MainActor
    func testForegroundDuringCancellationQueuesCatchUpInsteadOfLosingIt() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        try write(storage)
        let factory = IntegrationFactory(), gate = FinishGate(), scheduler = ManualTranscriptScheduler()
        factory.configure = { engine, i in if i == 0 { engine.suspendFinish = { await gate.wait() } } }
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() }
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { active }, scheduler: scheduler)
        model.catchUp(); await settle { gate.continuation != nil }
        active = false; model.enteredBackground()
        active = true; model.catchUp()
        gate.release()
        await settle { !model.busy && model.status == "Caught up" }
        XCTAssertEqual(factory.engines.count, 2)
        XCTAssertEqual(scheduler.delays, [30])
        active = false; model.enteredBackground()
    }
    @MainActor
    func testActivePollingStartsThirtySecondsAfterCompletionAndCancelsInBackground() async throws {
        var listings = 0, registrationOnMain = false
        let storage = try RecapStorage(root: temporaryRoot(), listAudioFiles: { directory in
            listings += 1; registrationOnMain = registrationOnMain || Thread.isMainThread
            return try RecapStorage.audioFiles(directory)
        })
        let repository = try TranscriptRepository(storage: storage), factory = IntegrationFactory()
        let scheduler = ManualTranscriptScheduler(), gate = FinishGate()
        try write(storage)
        factory.configure = { engine, i in if i == 0 { engine.suspendFinish = { await gate.wait() } } }
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() },
            isActive: { active }, scheduler: scheduler)
        model.catchUp(); await settle { gate.continuation != nil }
        XCTAssertTrue(scheduler.delays.isEmpty)
        gate.release(); await settle { !model.busy }
        XCTAssertEqual(scheduler.delays, [30])
        try write(storage, start: origin + 10_000)
        scheduler.advance(); await settle { !model.busy && factory.engines.count == 2 }
        XCTAssertEqual(scheduler.delays, [30,30]); XCTAssertEqual(listings, 1)
        XCTAssertFalse(registrationOnMain)
        active = false; model.enteredBackground(); scheduler.advance()
        XCTAssertNil(scheduler.fire); XCTAssertEqual(listings, 1)
    }
    /// A pass that runs for a long time on screen (a catch-up after hours off screen, diarization, a backlog of
    /// upgrades) still runs the close check every interval, so a settled conversation is not held "In progress" until
    /// the pass ends or Recap is relaunched. The ticker is not the retry timer: nothing is scheduled while the pass runs.
    @MainActor
    func testALongPassOnScreenStillDrainsEveryInterval() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        try write(storage)
        let factory = IntegrationFactory(), gate = FinishGate(), scheduler = ManualTranscriptScheduler()
        factory.configure = { engine, i in if i == 0 { engine.suspendFinish = { await gate.wait() } } }
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() },
            isActive: { active }, scheduler: scheduler)
        TranscriptsModel.passDrainInterval = .milliseconds(20)
        defer { TranscriptsModel.passDrainInterval = .seconds(30) }
        var drains = 0
        let token = NotificationCenter.default.addObserver(forName: TranscriptsModel.didDrain, object: model, queue: nil) { _ in drains += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        model.catchUp(); await settle { gate.continuation != nil }
        // The drain at the start of the pass; the engine now holds the pass open.
        await settle { drains >= 1 && !model.isDraining }
        let atStart = drains
        await settle { model.passDrains >= 2 && drains >= atStart + 2 }
        XCTAssertTrue(model.busy, "the drains ran while the pass was still running")
        XCTAssertTrue(scheduler.delays.isEmpty, "no retry timer is scheduled during a pass")
        gate.release(); await settle { !model.busy }
        XCTAssertEqual(scheduler.delays, [30], "the retry timer after the pass is unchanged")
        active = false; model.enteredBackground()
    }
    @MainActor
    func testReloadReadsOffMainAndPublishesLatestQueryOnly() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        let scheduler = ManualTranscriptScheduler()
        let started = expectation(description: "first query entered"), second = expectation(description: "second query entered")
        let release = DispatchSemaphore(value: 0), exited = expectation(description: "first query exited")
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository) { IntegrationSTT() }, isActive: { false }, scheduler: scheduler,
            readChunks: { _, query in
                XCTAssertFalse(Thread.isMainThread)
                if query == "old" {
                    started.fulfill(); _ = release.wait(timeout: .now() + 5); exited.fulfill()
                } else { second.fulfill() }
                return [TranscriptChunk(id: query == "old" ? 1 : 2, segmentID: 1, start: 0, end: 1, text: query, audioPath: "")]
            })
        model.query = "old"; model.reload(); await fulfillment(of: [started], timeout: 5)
        model.query = "new"; model.reload(); await fulfillment(of: [second], timeout: 5)
        await settle { model.chunks.first?.text == "new" }
        release.signal(); await fulfillment(of: [exited], timeout: 5)
        await Task.yield()
        XCTAssertEqual(model.chunks.map(\.text), ["new"])
    }

    func testCurrentLaunchFileWithOldCreationDateRemainsRetryable() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage, isFileOpen: { _ in true }), url = try write(storage)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: url.path)
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertEqual(try repository.segments().count, 1)
        try append(record(time: origin + 20, id: 1, packet: try packet()), to: url)
        try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [320,320])
    }
    func testZeroByteHeaderBeingWrittenIsRetriedWithoutSkip() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        let url = storage.liveDirectory.appendingPathComponent("opening.opuslog")
        try Data().write(to: url)
        CaptureStore.noteCreatedFile(url) // Simulate rotate between creation and header write.
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() }
        try await coordinator.catchUp()
        let good = try write(storage)
        try Data(contentsOf: good).write(to: url)
        try await coordinator.catchUp()
        XCTAssertEqual(factory.engines.count, 2)
        XCTAssertEqual(try skipCount(repository), 0)
    }
    func testSkipEventIsDeduplicatedAcrossRelaunch() async throws {
        let root = temporaryRoot(), storage = try RecapStorage(root: root)
        let url = storage.liveDirectory.appendingPathComponent("empty.opuslog")
        try Data().write(to: url)
        let repository = try TranscriptRepository(storage: storage)
        try await TranscriptionCoordinator(repository: repository, storage: storage) { IntegrationSTT() }.catchUp()
        let reopened = try RecapStorage(root: root), next = try TranscriptRepository(storage: reopened)
        let coordinator = TranscriptionCoordinator(repository: next, storage: reopened) { IntegrationSTT() }
        try await coordinator.catchUp(); try await coordinator.catchUp()
        XCTAssertEqual(try skipCount(next), 1)
        XCTAssertTrue(next.isRegisteredThisProcess(url))
    }

    func testWallsStayOrderedAcrossReconnectInsideOneLiveFile() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), factory = IntegrationFactory()
        let repository = try TranscriptRepository(storage: storage)
        let store = try CaptureStore(directory: storage.liveDirectory, rotationSeconds: 3600)
        let opus = try packet()
        // A 1 s main-thread stall stamps 50 stream-1 frames with one arrival time.
        for i in 0..<50 {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: origin, packetID: UInt16(i), streamID: 1, source: .live, opus: opus))
        }
        // Reconnect: stream 2 starts 500 ms later, in the same live file.
        for i in 0..<10 {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: origin + 500 + UInt64(i * 20), packetID: UInt16(i), streamID: 2, source: .live, opus: opus))
        }
        try store.close()
        let reader = try SegmentAudioReader(url: try XCTUnwrap(store.segmentURLs().first))
        var walls: [UInt64] = []
        while let frame = try reader.next() { walls.append(frame.wallMilliseconds) }
        XCTAssertEqual(walls, walls.sorted())
        try storage.registerAudioFiles(in: repository)
        try await TranscriptionCoordinator(repository: repository) { factory.make() }.catchUp()
        let last = try XCTUnwrap(chunks(repository).last), engine = try XCTUnwrap(factory.engines.last)
        XCTAssertEqual(TranscriptionAudio.process(try TranscriptPlayback.samples(for: last, root: storage.root)), engine.samples)
    }
    @MainActor
    func testHistoricalInvalidRecordSealsPrefixAndNextCatchUpDoesNoFileWork() async throws {
        let root = temporaryRoot(), original = try RecapStorage(root: root)
        let url = try write(original, frames: 60)
        var bad = record(time: origin + 1200, id: 60, packet: try packet()); bad[20] = 255
        try append(bad, to: url)
        var listings = 0, probes = 0
        let storage = try RecapStorage(root: root, listAudioFiles: { directory in
            listings += 1; return try RecapStorage.audioFiles(directory)
        })
        let repository = try TranscriptRepository(storage: storage), factory = IntegrationFactory()
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage, fileSize: { url in
            probes += 1; return UInt64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize!)
        }) { factory.make() }
        let scheduler = ManualTranscriptScheduler()
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator, isActive: { true }, scheduler: scheduler)
        model.catchUp(); await settle { !model.busy }
        XCTAssertEqual(model.status, "Caught up")
        XCTAssertEqual(factory.engines.map { $0.samples.count }, [19_200])
        XCTAssertTrue(try repository.segments().isEmpty)
        XCTAssertEqual(try skipCount(repository), 1)
        listings = 0; probes = 0
        model.catchUp(); await settle { !model.busy }
        XCTAssertEqual(model.status, "Caught up")
        XCTAssertEqual(listings, 0); XCTAssertEqual(probes, 0)
        XCTAssertEqual(factory.engines.count, 1)
        XCTAssertEqual(try skipCount(repository), 1)
        model.enteredBackground()
    }
    @MainActor
    func testStorageAndTranscriptConstructionDoNoHistoryEnumerationOrFullTableSQL() async throws {
        let root = temporaryRoot(), original = try RecapStorage(root: root)
        try write(original)
        var listings = 0, historyStatements: [String] = [], historyOnMain = false
        let storage = try RecapStorage(root: root, listAudioFiles: { directory in
            listings += 1; return try RecapStorage.audioFiles(directory)
        }, onStatement: { sql in
            let normalized = sql.lowercased()
            let fullPathScan = normalized.contains("select audio_path from segment") && !normalized.contains("where id=")
            if fullPathScan || normalized.contains("select id from segment where audio_path is not null") {
                historyStatements.append(sql); historyOnMain = historyOnMain || Thread.isMainThread
            }
        })
        let repository = try TranscriptRepository(storage: storage), scheduler = ManualTranscriptScheduler()
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, storage: storage) { IntegrationSTT() },
            isActive: { false }, scheduler: scheduler)
        XCTAssertEqual(listings, 0); XCTAssertEqual(historyStatements, [])
        XCTAssertFalse(model.busy)
        try await TranscriptionCoordinator(repository: repository, storage: storage) { IntegrationSTT() }.catchUp()
        XCTAssertEqual(historyStatements.count, 2)
        XCTAssertFalse(historyOnMain)
        XCTAssertEqual(listings, 1)
    }

    @MainActor
    func testHistoricalRegistrationFailureTranscribesOtherFilesAndRetriesUntilClean() async throws {
        let root = temporaryRoot(), original = try RecapStorage(root: root)
        var urls: [URL] = []
        for index in 0..<3 { urls.append(try write(original, start: origin + UInt64(index * 10_000))) }
        var listings = 0, onMain = false, shouldFail = true
        var attempts: [URL] = []
        let storage = try RecapStorage(root: root, listAudioFiles: { _ in
            listings += 1; onMain = onMain || Thread.isMainThread
            return urls
        }, registerAudioFile: { repository, url in
            onMain = onMain || Thread.isMainThread; attempts.append(url)
            if shouldFail && url == urls[1] { throw RegistrationFailure() }
            try repository.register(url: url)
        })
        let repository = try TranscriptRepository(storage: storage), factory = IntegrationFactory()
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() }
        let model = TranscriptsModel(storage: storage, repository: repository, coordinator: coordinator,
            isActive: { true }, scheduler: ManualTranscriptScheduler())
        defer { model.enteredBackground() }
        model.catchUp(); await settle { !model.busy }
        XCTAssertEqual(model.status, "Historical registration failed")
        XCTAssertEqual(attempts, urls)
        XCTAssertTrue(repository.isRegisteredThisProcess(urls[0]))
        XCTAssertFalse(repository.isRegisteredThisProcess(urls[1]))
        XCTAssertTrue(repository.isRegisteredThisProcess(urls[2]))
        XCTAssertEqual(factory.engines.count, 2)
        XCTAssertEqual(Set(try chunks(repository).map { $0.start }), [1000, 1020])
        XCTAssertEqual(try chunks(repository).count, 2)
        // Keep the fault for another poll: history and its error must remain retryable.
        model.catchUp(); await settle { !model.busy }
        XCTAssertEqual(model.status, "Historical registration failed")
        XCTAssertEqual(listings, 2)
        XCTAssertEqual(attempts, urls + [urls[1]])
        XCTAssertEqual(factory.engines.count, 2)
        shouldFail = false
        model.catchUp(); await settle { !model.busy }
        XCTAssertEqual(model.status, "Caught up")
        XCTAssertEqual(attempts, urls + [urls[1], urls[1]])
        XCTAssertEqual(listings, 3)
        XCTAssertEqual(factory.engines.count, 3)
        XCTAssertEqual(Set(try chunks(repository).map { $0.start }), [1000, 1010, 1020])
        XCTAssertTrue(try repository.segments().isEmpty)
        model.catchUp(); await settle { !model.busy }
        XCTAssertEqual(model.status, "Caught up")
        XCTAssertEqual(listings, 3); XCTAssertEqual(attempts.count, 5)
        XCTAssertEqual(factory.engines.count, 3)
        XCTAssertFalse(onMain)
        await settle { !model.isDraining } // P2's drain writes on this connection; the next launch below opens a second one
        var nextLaunchListings = 0
        let nextLaunch = try RecapStorage(root: root, listAudioFiles: { _ in
            nextLaunchListings += 1; return urls
        })
        let nextRepository = try TranscriptRepository(storage: nextLaunch)
        let nextCoordinator = TranscriptionCoordinator(repository: nextRepository, storage: nextLaunch) { factory.make() }
        try await nextCoordinator.catchUp(); try await nextCoordinator.catchUp()
        XCTAssertEqual(nextLaunchListings, 1)
        XCTAssertEqual(factory.engines.count, 3)
    }

    func testPartialCurrentLaunchHeadersRemainRetryableWithoutSkip() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        let factory = IntegrationFactory()
        let good = try write(storage), bytes = try Data(contentsOf: good)
        var opening: [URL] = []
        for size in [0, 8, 18] {
            let url = storage.liveDirectory.appendingPathComponent("opening-\(size).opuslog")
            try bytes.prefix(size).write(to: url); CaptureStore.noteCreatedFile(url)
            opening.append(url)
        }
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() }
        try await coordinator.catchUp()
        XCTAssertEqual(try skipCount(repository), 0); XCTAssertEqual(factory.engines.count, 1)
        for url in opening { XCTAssertFalse(repository.isRegisteredThisProcess(url)); try bytes.write(to: url) }
        try await coordinator.catchUp()
        XCTAssertEqual(try skipCount(repository), 0); XCTAssertEqual(factory.engines.count, 4)
        XCTAssertTrue(opening.allSatisfy(repository.isRegisteredThisProcess))
    }

    // MARK: TX1 overnight catch-up

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// Catches: a backlog read that disagrees with what catch-up would pick up.
    func testHasPendingAudioFollowsTheCatchUpQueue() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        let factory = IntegrationFactory()
        XCTAssertFalse(try repository.hasPendingAudio())
        try write(storage); try storage.registerAudioFiles(in: repository)
        XCTAssertTrue(try repository.hasPendingAudio())
        XCTAssertEqual(try repository.hasPendingAudio(), !(try repository.segments().isEmpty))
        try await TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() }.catchUp()
        XCTAssertFalse(try repository.hasPendingAudio(), "a sealed, fully transcribed file is not backlog")
        XCTAssertTrue(try repository.segments().isEmpty)
    }

    /// Catches: a file closed while backgrounded with no task starting SpeechAnalyzer work; a close
    /// while active or during the background task being ignored; explicit catch-up being gated.
    func testFileClosedStartsAPassOnlyWhenActiveOrTheBackgroundTaskRuns() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        let factory = IntegrationFactory(), active = TranscriptionBackgroundRun(), task = TranscriptionBackgroundRun()
        let coordinator = TranscriptionCoordinator(repository: repository, storage: storage, mayRun: { active.isRunning || task.isRunning }) { factory.make() }
        try await coordinator.catchUp() // registers the observer; nothing to transcribe yet
        XCTAssertEqual(factory.engines.count, 0)
        try write(storage, start: origin) // closing posts didCloseFile while "backgrounded"
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(factory.engines.count, 0, "backgrounded with no task: the file waits")
        try await coordinator.catchUp() // an explicit pass is not gated
        XCTAssertEqual(factory.engines.count, 1)
        active.set(true)
        try write(storage, start: origin + 10_000)
        await waitUntil { factory.engines.count == 2 }
        XCTAssertEqual(factory.engines.count, 2, "active: a close still starts a pass")
        active.set(false); task.set(true)
        try write(storage, start: origin + 20_000)
        await waitUntil { factory.engines.count == 3 }
        XCTAssertEqual(factory.engines.count, 3, "a running catch-up task allows it")
    }

    /// Catches: a request without external power, with network required, or under the wrong identifier,
    /// no request when audio waits, a request when nothing waits, and a refused submit crashing.
    @MainActor
    func testEnteringBackgroundRequestsAChargerOnlyProcessingTaskWhenAudioWaits() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        let fake = FakeCatchUpScheduler()
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, storage: storage) { IntegrationSTT() },
            isActive: { false }, scheduler: ManualTranscriptScheduler(), catchUpScheduler: fake)
        model.enteredBackground()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(fake.requests.isEmpty, "no backlog, no request")
        try write(storage); try storage.registerAudioFiles(in: repository)
        fake.refusal = NSError(domain: BGTaskScheduler.errorDomain, code: BGTaskScheduler.Error.unavailable.rawValue)
        let before = Date()
        model.enteredBackground()
        await waitUntil { !fake.requests.isEmpty }
        let request = try XCTUnwrap(fake.requests.first)
        XCTAssertEqual(request.identifier, RecapIdentity.id("transcription.catchup"))
        XCTAssertTrue(request.requiresExternalPower); XCTAssertFalse(request.requiresNetworkConnectivity)
        let wait = try XCTUnwrap(request.earliestBeginDate).timeIntervalSince(before)
        XCTAssertEqual(wait, 15 * 60, accuracy: 60)
    }

    /// Catches: the background pass not marking itself running (the observer gate), not stopping on
    /// cancel, not reporting leftover backlog.
    @MainActor
    func testBackgroundCatchUpRunsWhileInactiveAndStopsOnCancel() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        let factory = IntegrationFactory(), gate = FinishGate(), run = TranscriptionBackgroundRun()
        var sawRunning = false
        factory.configure = { engine, i in engine.suspendFinish = { sawRunning = run.isRunning; await gate.wait() } }
        try write(storage)
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() },
            isActive: { false }, scheduler: ManualTranscriptScheduler(), catchUpScheduler: FakeCatchUpScheduler(), backgroundRun: run)
        XCTAssertTrue(model.canTranscribe)
        let work = Task { await model.runBackgroundCatchUp() }
        await settle { gate.continuation != nil }
        XCTAssertTrue(sawRunning); XCTAssertTrue(run.isRunning)
        work.cancel(); gate.release()
        let remaining = await work.value
        XCTAssertFalse(run.isRunning, "the flag lasts exactly as long as the task")
        // Whatever the cancelled pass saved, a second task finishes the backlog and reports none left.
        factory.configure = nil
        let again = await model.runBackgroundCatchUp()
        XCTAssertFalse(again); _ = remaining
        XCTAssertFalse(try repository.hasPendingAudio())
    }

    /// Catches: the screen staying on with nothing to do, not staying on while a backlog pass runs,
    /// staying on after the pass or the app leaving the foreground.
    @MainActor
    func testScreenStaysOnOnlyWhileABacklogPassRunsInTheForeground() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        let factory = IntegrationFactory(), gate = FinishGate(), scheduler = ManualTranscriptScheduler()
        factory.configure = { engine, i in if i == 0 { engine.suspendFinish = { await gate.wait() } } }
        try write(storage); try storage.registerAudioFiles(in: repository)
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, storage: storage) { factory.make() },
            isActive: { active }, scheduler: scheduler, catchUpScheduler: FakeCatchUpScheduler())
        UIApplication.shared.isIdleTimerDisabled = false
        model.catchUp(); await settle { gate.continuation != nil }
        await settle { UIApplication.shared.isIdleTimerDisabled }
        gate.release(); await settle { !model.busy }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        // Nothing left: a pass over an empty backlog leaves the screen alone.
        scheduler.advance(); await settle { !model.busy }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        // Not while backgrounded, even mid-pass.
        try write(storage, start: origin + 10_000); try storage.registerAudioFiles(in: repository)
        factory.configure = { engine, _ in engine.suspendFinish = { await gate.wait() } }
        scheduler.advance(); model.catchUp(); await settle { gate.continuation != nil }
        await settle { UIApplication.shared.isIdleTimerDisabled }
        active = false; model.enteredBackground()
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        gate.release(); await settle { !model.busy }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }
    @MainActor
    func testTP1ContinuedAssertionKeepsRunningAfterBackgroundAndExpiryResumes() async throws {
        let storage = try RecapStorage(root: temporaryRoot()), repository = try TranscriptRepository(storage: storage)
        try write(storage, frames: 125)
        let factory = IntegrationFactory(), gate = FinishGate(), run = TranscriptionBackgroundRun()
        factory.configure = { engine, index in
            if index == 1 { engine.suspendFinish = { await gate.wait() } }
        }
        var launch: ContinuedTranscription.Launch?, expiry: (@Sendable () -> Void)?
        var completions: [Bool] = []
        let assertion = ContinuedTranscription(register: { _, body in launch = body; return true }, submit: { _ in
            launch?(.init(progress: Progress(totalUnitCount: 0), expiration: { expiry = $0 }, subtitle: { _ in }, complete: { completions.append($0) }))
        }, cancel: { _ in }, minimumBacklog: 0)
        let fallback = FakeCatchUpScheduler()
        var active = true
        let model = TranscriptsModel(storage: storage, repository: repository,
            coordinator: TranscriptionCoordinator(repository: repository, maxChunkSeconds: 1, storage: storage) { factory.make() },
            isActive: { active }, scheduler: ManualTranscriptScheduler(), catchUpScheduler: fallback, backgroundRun: run, continued: assertion)
        model.catchUp(); await settle { gate.continuation != nil }
        XCTAssertTrue(run.isRunning); XCTAssertTrue(model.continuationAvailable)
        active = false; model.enteredBackground()
        XCTAssertTrue(model.busy); XCTAssertTrue(run.isRunning, "Leaving Recap must keep the granted assertion")
        expiry?()
        await settle { !run.isRunning }
        gate.release(); await settle { !model.busy }
        XCTAssertEqual(completions,[true])
        XCTAssertTrue(try repository.hasPendingAudio())
        let checkpoint = try repository.progress(segment: 1)
        XCTAssertEqual(checkpoint.frames,50)
        await settle { !fallback.requests.isEmpty }
        active = true; factory.configure = nil
        let previous = factory.engines.count
        model.enteredForeground(); await settle { !model.busy }
        XCTAssertFalse(try repository.hasPendingAudio())
        XCTAssertEqual(factory.engines.dropFirst(previous).map { $0.samples.count },[16_000,8_000])
        // TSK1: the expired row may still be on screen, so the foreground retry finishes the work
        // without stacking a second Live Activity beside it: still only the expiry's completion,
        // which #118 reports as a successful handoff.
        XCTAssertEqual(completions,[true])
        active = false; model.enteredBackground()
    }

}
