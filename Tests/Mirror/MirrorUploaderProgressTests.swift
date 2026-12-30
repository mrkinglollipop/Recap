import XCTest
import Combine
import CryptoKit
@testable import Recap

/// Focused tests for lightweight synchronous SHA-256 hex parity and single-pass backfill progress.
final class MirrorUploaderProgressTests: XCTestCase {
    private func recording(duration: Int64) -> MirrorAudio.Recording {
        MirrorAudio.Recording(start: 0, duration: duration, sources: [])
    }

    /// Lightweight hex encoding produces byte-identical 64-character lowercase SHA-256 digests to String(format: "%02x").
    func testDocumentDigestMatchesLowercaseSHA256Hex() {
        let samples: [Data] = [
            Data(),
            Data("hello mirror".utf8),
            Data((0...255).map { UInt8($0) }),
            Data("{\"id\":1,\"title\":\"Cedar Hill\"}".utf8),
        ]
        for sample in samples {
            let expected = SHA256.hash(data: sample).map { String(format: "%02x", $0) }.joined()
            let actual = MirrorUploader.documentDigest(sample)
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(actual.count, 64)
            XCTAssertEqual(actual, actual.lowercased())
        }
    }

    /// Synchronous updateDocumentDigests reuses byte-identical entries and computes lowercase SHA-256 hex for changes.
    @MainActor func testUpdateDocumentDigestsParityAndReuse() {
        let same = Data("{\"id\":1,\"title\":\"Cedar Hill\"}".utf8)
        let oldEdited = Data("{\"id\":2,\"title\":\"Old\"}".utf8)
        let newEdited = Data("{\"id\":2,\"title\":\"New\"}".utf8)
        let added = Data("{\"id\":3,\"title\":\"Added\"}".utf8)
        let sameDigest = SHA256.hash(data: same).map { String(format: "%02x", $0) }.joined()
        let oldDigest = SHA256.hash(data: oldEdited).map { String(format: "%02x", $0) }.joined()

        var hashed: [Data] = []
        let updated = MirrorUploader.updateDocumentDigests(
            ["1": same, "2": newEdited, "3": added],
            previous: ["1": same, "2": oldEdited, "4": Data([9])],
            digests: ["1": sameDigest, "2": oldDigest, "4": "removed"]
        ) { body in
            hashed.append(body)
            return MirrorUploader.documentDigest(body)
        }

        XCTAssertEqual(hashed.count, 2)
        XCTAssertEqual(Set(hashed), [newEdited, added])
        XCTAssertNil(updated["4"])
        XCTAssertEqual(updated["1"], sameDigest)
        XCTAssertEqual(updated["2"], SHA256.hash(data: newEdited).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(updated["3"], SHA256.hash(data: added).map { String(format: "%02x", $0) }.joined())
    }

    /// Empty and disjoint backfill/document sets return zero progress and nil ETA across both iteration branches.
    func testZeroAndDisjointSets() {
        let eta = MirrorUploader.BackfillETAState(textPace: 1.0, chunkPace: 2.0)

        let bothEmpty = MirrorUploader.backfillProgress(
            backfill: [], documents: [:], digests: [:], receipts: [:], audio: nil, eta: eta
        )
        XCTAssertEqual(bothEmpty, MirrorUploader.BackfillProgress(total: 0, completed: 0, fraction: 0, estimatedSecondsRemaining: nil))

        let emptyDocs = MirrorUploader.backfillProgress(
            backfill: ["1", "2"], documents: [:], digests: [:], receipts: [:], audio: nil, eta: eta
        )
        XCTAssertEqual(emptyDocs, MirrorUploader.BackfillProgress(total: 0, completed: 0, fraction: 0, estimatedSecondsRemaining: nil))

        let emptyBackfill = MirrorUploader.backfillProgress(
            backfill: [], documents: ["1": Data([1])], digests: ["1": "d1"], receipts: [:], audio: nil, eta: eta
        )
        XCTAssertEqual(emptyBackfill, MirrorUploader.BackfillProgress(total: 0, completed: 0, fraction: 0, estimatedSecondsRemaining: nil))

        // backfill.count <= documents.count branch with zero overlap
        let disjointSmallBackfill = MirrorUploader.backfillProgress(
            backfill: ["99"],
            documents: ["1": Data([1]), "2": Data([2])],
            digests: ["1": "d1", "2": "d2"],
            receipts: ["1": "d1"],
            audio: nil,
            eta: eta
        )
        XCTAssertEqual(disjointSmallBackfill, MirrorUploader.BackfillProgress(total: 0, completed: 0, fraction: 0, estimatedSecondsRemaining: nil))

        // documents.count < backfill.count branch with zero overlap
        let disjointSmallDocs = MirrorUploader.backfillProgress(
            backfill: ["98", "99", "100"],
            documents: ["1": Data([1])],
            digests: ["1": "d1"],
            receipts: ["1": "d1"],
            audio: nil,
            eta: eta
        )
        XCTAssertEqual(disjointSmallDocs, MirrorUploader.BackfillProgress(total: 0, completed: 0, fraction: 0, estimatedSecondsRemaining: nil))
    }

    /// Completed counts only fully finished recaps while backfillFraction counts acknowledged text + audio chunk units.
    func testRetainsCompletedSeparatelyFromAcknowledgedUnitsAndPartialAudio() throws {
        let recA = recording(duration: 480_000) // 4 chunks
        let recB = recording(duration: 240_000) // 2 chunks
        let documents: [String: Data] = [
            "a": Data([1]),
            "b": Data([2]),
            "c": Data([3]),
            "outside-backfill": Data([4]),
        ]
        let digests = ["a": "da", "b": "db", "c": "dc", "outside-backfill": "do"]
        let receipts = ["a": "da", "b": "db", "outside-backfill": "do"]
        let audio = MirrorUploader.BackfillAudioState(
            recordings: ["a": recA, "b": recB],
            fingerprints: ["a": "fp-a", "b": "fp-b"],
            receipts: [
                "a": MirrorAudio.Receipt(fingerprint: "fp-a", uploadID: "ua", duration: recA.duration, chunks: recA.chunks, next: 2, complete: false),
                "b": MirrorAudio.Receipt(fingerprint: "fp-b", uploadID: "ub", duration: recB.duration, chunks: recB.chunks, next: 2, complete: true),
            ]
        )

        // Test both membership-iteration branches: backfill smaller vs documents smaller.
        let backfills: [Set<String>] = [
            ["a", "b", "c"],                          // backfill.count (3) <= documents.count (4)
            ["a", "b", "c", "missing-1", "missing-2"] // documents.count (4) < backfill.count (5)
        ]

        for backfill in backfills {
            // Both paces present: 1 text remaining + 2 chunks remaining.
            let withBothPaces = MirrorUploader.backfillProgress(
                backfill: backfill, documents: documents, digests: digests, receipts: receipts,
                audio: audio, eta: .init(textPace: 1.5, chunkPace: 4.0)
            )
            XCTAssertEqual(withBothPaces.total, 3)
            XCTAssertEqual(withBothPaces.completed, 1, "partial audio recap A must not count as completed")
            XCTAssertEqual(withBothPaces.fraction, 6.0 / 9.0, accuracy: 0.0001, "done = 1+2 (A) + 1+2 (B) + 0 (C) out of 9 units")
            XCTAssertEqual(try XCTUnwrap(withBothPaces.estimatedSecondsRemaining), 9.5, accuracy: 0.0001)

            // Missing chunkPace while chunks remain -> nil ETA.
            let missingChunkPace = MirrorUploader.backfillProgress(
                backfill: backfill, documents: documents, digests: digests, receipts: receipts,
                audio: audio, eta: .init(textPace: 1.5, chunkPace: nil)
            )
            XCTAssertNil(missingChunkPace.estimatedSecondsRemaining)

            // Missing textPace while texts remain -> nil ETA.
            let missingTextPace = MirrorUploader.backfillProgress(
                backfill: backfill, documents: documents, digests: digests, receipts: receipts,
                audio: audio, eta: .init(textPace: nil, chunkPace: 4.0)
            )
            XCTAssertNil(missingTextPace.estimatedSecondsRemaining)

            // Paused / disabled / error (eta == nil) -> nil ETA, fraction and counts preserved.
            let paused = MirrorUploader.backfillProgress(
                backfill: backfill, documents: documents, digests: digests, receipts: receipts,
                audio: audio, eta: nil
            )
            XCTAssertEqual(paused.total, 3)
            XCTAssertEqual(paused.completed, 1)
            XCTAssertEqual(paused.fraction, 6.0 / 9.0, accuracy: 0.0001)
            XCTAssertNil(paused.estimatedSecondsRemaining)
        }
    }

    /// Mismatched audio fingerprints ignore stale chunk receipts, clamping keeps units bounded,
    /// and disabling includeAudio ignores audio chunks completely.
    func testAudioFingerprintMismatchClampingAndIncludeAudioOff() throws {
        let rec = recording(duration: 360_000) // 3 chunks
        let documents = ["a": Data([1])]
        let digests = ["a": "da"]
        let receipts = ["a": "da"]

        // Stale fingerprint even with complete == true must count 0 audio chunks and 0 completed.
        let mismatchedAudio = MirrorUploader.BackfillAudioState(
            recordings: ["a": rec],
            fingerprints: ["a": "fp-current"],
            receipts: [
                "a": MirrorAudio.Receipt(fingerprint: "fp-stale", uploadID: "u1", duration: rec.duration, chunks: rec.chunks, next: 3, complete: true)
            ]
        )
        let mismatched = MirrorUploader.backfillProgress(
            backfill: ["a"], documents: documents, digests: digests, receipts: receipts,
            audio: mismatchedAudio, eta: .init(textPace: nil, chunkPace: 2.5)
        )
        XCTAssertEqual(mismatched.total, 1)
        XCTAssertEqual(mismatched.completed, 0)
        XCTAssertEqual(mismatched.fraction, 1.0 / 4.0, accuracy: 0.0001)
        // texts == 0 so textPace is not required; 3 chunks remain at 2.5s each.
        XCTAssertEqual(try XCTUnwrap(mismatched.estimatedSecondsRemaining), 7.5, accuracy: 0.0001)

        // Include Audio off (audio == nil) counts text only, completes at 1.0, and clears ETA.
        let audioOff = MirrorUploader.backfillProgress(
            backfill: ["a"], documents: documents, digests: digests, receipts: receipts,
            audio: nil, eta: .init(textPace: 1.0, chunkPace: 2.5)
        )
        XCTAssertEqual(audioOff.total, 1)
        XCTAssertEqual(audioOff.completed, 1)
        XCTAssertEqual(audioOff.fraction, 1.0, accuracy: 0.0001)
        XCTAssertNil(audioOff.estimatedSecondsRemaining)

        // Defensive clamp when receipt.next exceeds chunkCount.
        let clampedAudio = MirrorUploader.BackfillAudioState(
            recordings: ["a": rec],
            fingerprints: ["a": "fp-current"],
            receipts: [
                "a": MirrorAudio.Receipt(fingerprint: "fp-current", uploadID: "u2", duration: rec.duration, chunks: rec.chunks, next: 99, complete: true)
            ]
        )
        let clamped = MirrorUploader.backfillProgress(
            backfill: ["a"], documents: documents, digests: digests, receipts: receipts,
            audio: clampedAudio, eta: .init(textPace: 1.0, chunkPace: 2.5)
        )
        XCTAssertEqual(clamped.total, 1)
        XCTAssertEqual(clamped.completed, 1)
        XCTAssertEqual(clamped.fraction, 1.0, accuracy: 0.0001)
        XCTAssertNil(clamped.estimatedSecondsRemaining)
    }

    /// Zero-duration audio recording without a complete receipt must not mark the recap completed.
    func testZeroChunkRecordingWithoutReceiptIsNotCompleted() {
        let zeroRec = recording(duration: 0)
        let audio = MirrorUploader.BackfillAudioState(
            recordings: ["a": zeroRec],
            fingerprints: ["a": "fp-0"],
            receipts: [:]
        )
        let progress = MirrorUploader.backfillProgress(
            backfill: ["a"], documents: ["a": Data([1])], digests: ["a": "da"], receipts: ["a": "da"],
            audio: audio, eta: .init(textPace: 1.0, chunkPace: 1.0)
        )
        XCTAssertEqual(progress.total, 1)
        XCTAssertEqual(progress.completed, 0)
        XCTAssertEqual(progress.fraction, 1.0, accuracy: 0.0001)
        XCTAssertNil(progress.estimatedSecondsRemaining)
    }

    /// Verify MirrorUploader.publish() emits its @Published properties in the exact established order.
    @MainActor func testPublishOrderPreserved() async throws {
        let f = try MirrorUploaderTests.Fixture(changeDelay: 60)
        defer { f.uploader.stop() }
        _ = try f.seed(0)
        await f.uploader.bind(f.session)

        var emitted: [String] = []
        var bag: Set<AnyCancellable> = []
        f.uploader.$includeAudio.dropFirst().sink { _ in emitted.append("includeAudio") }.store(in: &bag)
        f.uploader.$enabled.dropFirst().sink { _ in emitted.append("enabled") }.store(in: &bag)
        f.uploader.$clearing.dropFirst().sink { _ in emitted.append("clearing") }.store(in: &bag)
        f.uploader.$paused.dropFirst().sink { _ in emitted.append("paused") }.store(in: &bag)
        f.uploader.$total.dropFirst().sink { _ in emitted.append("total") }.store(in: &bag)
        f.uploader.$completed.dropFirst().sink { _ in emitted.append("completed") }.store(in: &bag)
        f.uploader.$backfillFraction.dropFirst().sink { _ in emitted.append("backfillFraction") }.store(in: &bag)
        f.uploader.$estimatedSecondsRemaining.dropFirst().sink { _ in emitted.append("estimatedSecondsRemaining") }.store(in: &bag)

        // setEnabled(true) calls save() -> publish() synchronously before async worker/observation tasks run.
        f.uploader.setEnabled(true)

        XCTAssertEqual(emitted, [
            "includeAudio",
            "enabled",
            "clearing",
            "paused",
            "total",
            "completed",
            "backfillFraction",
            "estimatedSecondsRemaining",
        ])
    }
}