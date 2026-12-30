import XCTest
import AVFoundation
import GRDB
@testable import Recap

/// The existing account fake owns every wire request. This wrapper models only the audio cursor.
final class AudioMirrorHTTP: AccountHTTPTransport {
    let wire = FakeAccountHTTP()
    var progress: [String: Any]?
    var before: ((URLRequest) async throws -> Void)?
    var lostIndex: Int?
    var rejectIndex: Int?
    var conflictIndex: Int?
    var acceptedConflictIndex: Int?
    var quotaRejections = 0
    var attempts: [URLRequest] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        attempts.append(request)
        try await before?(request)
        let path = request.url!.path, method = request.httpMethod!
        var status = 200, result: [String: Any] = [:]
        if method == "DELETE" { progress = nil }
        else if path.hasSuffix("/audio"), method == "GET" { result = ["audio": progress as Any? ?? NSNull()] }
        else if path.hasSuffix("/audio"), method == "POST" {
            let manifest = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            if progress?["upload_id"] as? String != manifest["upload_id"] as? String {
                progress = manifest.merging(["uploaded_chunks": 0, "next_index": 0, "next_start_ms": 0, "complete": false, "max_chunk_bytes": 4194304]) { _, new in new }
            }
            result = progress!
        } else if path.contains("/chunks/") {
            let index = Int(path.split(separator: "/").last!)!
            if quotaRejections > 0 { quotaRejections -= 1; status = 507; result = ["error":"quota"] }
            else if rejectIndex == index { status = 422; result = ["error": "bounds"] }
            else if conflictIndex == index { status = 409; result = ["error": "conflict"] }
            else {
                progress?["next_index"] = index + 1; progress?["uploaded_chunks"] = index + 1
                progress?["next_start_ms"] = Int64(request.value(forHTTPHeaderField: "X-End-Ms")!)!
                let chunkCount = progress?["chunk_count"] as? Int
                progress?["complete"] = index + 1 == chunkCount
                result = progress!
                if acceptedConflictIndex == index { acceptedConflictIndex = nil; status = 409; result = ["error":"conflict"] }
                if lostIndex == index { lostIndex = nil; throw URLError(.networkConnectionLost) }
            }
        }
        wire.responses = [(status, String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))]
        return try await wire.data(for: request)
    }
}

final class MirrorAudioTests: XCTestCase {
    @MainActor final class Fixture {
        let local = try! QueueFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcp6p-" + UUID().uuidString)
        let defaults = UserDefaults(suiteName: "mcp6p-" + UUID().uuidString)!
        let http = AudioMirrorHTTP()
        let session = AccountSession(token: "fixture-session", accountID: "fixture-account", appleUser: "fixture", created: false)
        var uploader: MirrorUploader!
        var id: Int64 = 0
        var file: URL!
        var capture: CaptureStore?
        /// The uploader's own notification center, so a test's posts reach only its uploader.
        let notifications = NotificationCenter()
        private let conditions: @MainActor () -> MirrorExportPolicy.Conditions
        init(duration: Int64 = 1000, keepOpen: Bool = false,
             conditions: @escaping @MainActor () -> MirrorExportPolicy.Conditions = { .idle }) throws {
            self.conditions = conditions
            // Keep a sparse physical file for long-duration transport tests. Clock gaps must stay silence.
            let capture = try CaptureStore(directory: root.appendingPathComponent("audio/live"), now: { Date(timeIntervalSince1970: Double(t0) / 1000) })
            let encoder = try OpusFrameEncoder()
            for index in 0..<50 {
                let samples = (0..<320).map { Int16(9000 * sin(Double(index * 320 + $0) * 2 * .pi * 440 / 16000)) }
                try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(t0 + Int64(index * 20)), packetID: UInt16(index), source: .ring, opus: encoder.encode(samples)))
            }
            if keepOpen { try capture.flush(); self.capture = capture } else { try capture.close() }
            file = try XCTUnwrap(capture.segmentURLs().first)
            id = try local.conversation([("Keep this conversation", t0, t0 + duration)])
            // Mirror audio is intentionally restricted to durably processed conversations.
            try local.extract(id, extraction(title: "Conversation", gist: "", items: []))
            try local.database.queue.write { db in
                try db.execute(sql: "UPDATE segment SET audio_path=?,start_time=?,end_time=? WHERE id=1", arguments: ["audio/live/" + file.lastPathComponent, Double(t0)/1000, Double(t0+duration)/1000])
            }
            makeUploader()
        }
        func makeUploader() {
            uploader = MirrorUploader(database: local.database, http: http, readPriority: .userInitiated, baseURL: URL(string: "https://fixture.invalid")!, defaults: defaults, audioRoot: root,
                sleep: { _ in try await Task.sleep(for: .seconds(120)) }, exportConditions: conditions, notifications: notifications,
                // Background export starves on a loaded test host (MirrorAudio/SOESettings timeouts on Xcode Cloud).
                exportPriority: .userInitiated, changeDelay: 0.05)
        }
        func start() async { await uploader.bind(session); uploader.setEnabled(true) }
        func close() { uploader.stop(); try? capture?.close(); try? FileManager.default.removeItem(at: root) }
        func recording() throws -> MirrorAudio.Recording {
            let span = try duration()
            return try local.database.queue.read { try XCTUnwrap(MirrorAudio.read($0, start: t0, end: t0 + span, importID: nil, root: root)) }
        }
        func appendLaterAudio() async throws -> Int64 {
            let later = t0 + 6_000
            let capture = try XCTUnwrap(self.capture)
            try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(later), packetID: 50,
                                             source: .ring, opus: CaptureSilence.packet))
            try capture.close()
            try await local.database.queue.write { db in
                try db.execute(sql: "UPDATE segment SET end_time=? WHERE id=1", arguments: [Double(later + 20) / 1000])
            }
            return later
        }
        func duration() throws -> Int64 { try local.database.queue.read { try Int64.fetchOne($0, sql: "SELECT end_time-start_time FROM conversation WHERE id=?", arguments: [id])! } }
    }
    @MainActor func eventually(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<1000 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Audio worker did not reach expected state")
        throw NSError(domain: "MirrorAudioTests", code: 1)
    }
    @MainActor func testBadFirstAudioExportDoesNotBlockSecondRecapAndRemainsRetryable() async throws {
        let f = try Fixture(); defer { f.close() }
        let original = try Data(contentsOf: f.file)
        // Pass the source-size check but fail the real decoder/export path.
        try Data(repeating: 0, count: 64).write(to: f.file)
        // Keep this fixture beyond the model's ten-minute continuation window. Under v2 step 8
        // an already-published recap is protected rather than automatically regrouped.
        let secondStart = t0 + 601_000
        let capture = try CaptureStore(directory: f.root.appendingPathComponent("audio/second"), now: { Date(timeIntervalSince1970: Double(secondStart)/1000) })
        for index in 0..<50 {
            try capture.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(secondStart + Int64(index*20)), packetID: UInt16(index), source: .ring, opus: CaptureSilence.packet))
        }
        try capture.close()
        let file = try XCTUnwrap(capture.segmentURLs().first)
        let second = try f.local.conversation([("Second recap",secondStart,secondStart+1000)])
        try f.local.extract(second, extraction(title: "Second conversation", gist: "", items: []))
        try await f.local.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(id,uid,kind,audio_path,start_time,end_time) VALUES(2,?,'audio',?,?,?)", arguments: [UUID().uuidString,"audio/second/"+file.lastPathComponent,Double(secondStart)/1000,Double(secondStart+1000)/1000])
            try db.execute(sql: "UPDATE transcript_chunk SET segment_id=2 WHERE text='Second recap'")
        }
        await f.start()
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy && f.uploader.message != nil }
        XCTAssertEqual(f.uploader.total, 2)
        XCTAssertEqual(f.uploader.message, "Couldn't prepare audio for one recap. Other recaps keep uploading.")
        XCTAssertTrue(f.http.attempts.contains { $0.url!.path == "/v1/mirror/conversations/\(second)/audio/chunks/0" })
        XCTAssertFalse(f.http.attempts.contains { $0.url!.path == "/v1/mirror/conversations/\(f.id)/audio/chunks/0" })
        try original.write(to: f.file)
        f.uploader.retry()
        try await eventually { f.uploader.completed == 2 && !f.uploader.busy }
        XCTAssertNil(f.uploader.message)
        XCTAssertTrue(f.http.attempts.contains { $0.url!.path == "/v1/mirror/conversations/\(f.id)/audio/chunks/0" })
    }
    @MainActor func testPlayableBoundedAACSegmentsHaveIndependentHeadersAndExactClock() async throws {
        let f = try Fixture(duration: 121_000); defer { f.close() }
        let recording = try f.recording()
        XCTAssertEqual(recording.chunks.map(\.start), [0,120_000])
        XCTAssertEqual(recording.chunks.map(\.end), [120_000,121_000])
        for (index, range) in recording.chunks.enumerated() {
            let url = f.root.appendingPathComponent("exports/\(index).m4a")
            let data = try MirrorAudio.export(recording, range: range, root: f.root, destination: url)
            XCTAssertLessThan(data.count, 4*1024*1024); XCTAssertGreaterThan(data.count, 0)
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
            XCTAssertEqual(Double(file.length)/file.processingFormat.sampleRate, Double(range.end-range.start)/1000, accuracy: 0.07)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16000))
            try file.read(into: buffer)
            XCTAssertGreaterThan(buffer.frameLength, 0)
            if index == 0 { XCTAssertGreaterThan((0..<Int(buffer.frameLength)).map { abs(buffer.floatChannelData![0][$0]) }.max()!, 0.01) }
        }
    }
    @MainActor func testLateChunkDecodesOnlyWarmupAndRequestedFrames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mirror-skip-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CaptureStore(directory: root.appendingPathComponent("audio/live"))
        for index in 0..<3000 {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: UInt64(t0 + Int64(index * 20)),
                packetID: UInt16(index), source: .ring, opus: CaptureSilence.packet))
        }
        try store.close()
        let file = try XCTUnwrap(store.segmentURLs().first)
        let source = MirrorAudio.Source(id: 1, path: "audio/live/" + file.lastPathComponent,
            start: t0, end: t0 + 60_000, revision: 0, forgotten: [])
        let recording = MirrorAudio.Recording(start: t0, duration: 60_000, sources: [source])
        var decodes = 0
        _ = try MirrorAudio.export(recording, range: .init(start: 59_000, end: 60_000), root: root,
            destination: root.appendingPathComponent("late.m4a"), onDecode: { decodes += 1 })
        XCTAssertLessThanOrEqual(decodes, 55, "one second plus five 20ms warm-up frames")
    }
    @MainActor func testSkippedPayloadsStillAnchorFastLivePacketClock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mirror-skip-clock-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CaptureStore(directory: root.appendingPathComponent("audio/live"))
        for index in 0..<6 {
            try store.append(CapturedFrame(arrivalUnixMilliseconds: 1_000 + UInt64(index * 5),
                packetID: UInt16(index), source: .live, opus: CaptureSilence.packet))
        }
        try store.close()

        let reader = try SegmentAudioReader(url: try XCTUnwrap(store.segmentURLs().first), decodeFromMilliseconds: 1_020)
        XCTAssertEqual(try reader.next()?.wallMilliseconds, 1_080)
        XCTAssertEqual(try reader.next()?.wallMilliseconds, 1_100)
    }
    @MainActor func testTextKeepsUploadingWhileAudioWaitsForCaptureOnBattery() async throws {
        let f = try Fixture(conditions: {
            var onBattery = MirrorExportPolicy.Conditions.idle
            onBattery.power.charging = false; onBattery.recording = true
            return onBattery
        }); defer { f.close() }
        await f.start()
        try await eventually { !f.uploader.busy && f.http.wire.requests.recaps.map(\.httpMethod) == ["PUT"] }

        // Beyond the ten-minute continuation window, so it is a second conversation with its own
        // extraction rather than a continuation of the first (see the bad-first-export test).
        let next = try f.local.conversation([("New conversation", t0 + 601_000, t0 + 602_000)])
        try f.local.extract(next, extraction(title: "New conversation", gist: "", items: []))

        try await eventually {
            f.http.wire.requests.contains {
                $0.httpMethod == "PUT" && $0.url?.path == "/v1/mirror/conversations/\(next)"
            }
        }
        XCTAssertFalse(f.http.wire.requests.contains { $0.url?.path.contains("/audio") == true })
    }
    @MainActor func testTextFirstExactManifestChunkHeadersAndDurableCompletedRestart() async throws {
        let f = try Fixture(); defer { f.close() }; await f.start()
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let requests = f.http.wire.requests.recaps
        XCTAssertEqual(requests.map(\.httpMethod), ["PUT","GET","POST","PUT"])
        let manifestRequest = requests[2]
        let manifest = try JSONSerialization.jsonObject(with: manifestRequest.httpBody!) as! [String: Any]
        XCTAssertEqual(Set(manifest.keys), ["upload_id","content_type","duration_ms","chunk_count"])
        let uuid = try XCTUnwrap(manifest["upload_id"] as? String)
        XCTAssertEqual(UUID(uuidString: uuid)?.uuidString.lowercased(), uuid)
        XCTAssertEqual(manifest["content_type"] as? String, "audio/mp4")
        XCTAssertEqual(manifest["duration_ms"] as? Int, 1000); XCTAssertEqual(manifest["chunk_count"] as? Int, 1)
        let chunk = requests[3]
        XCTAssertEqual(chunk.url?.path, "/v1/mirror/conversations/\(f.id)/audio/chunks/0")
        XCTAssertEqual(chunk.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-session")
        XCTAssertEqual(chunk.value(forHTTPHeaderField: "Content-Type"), "audio/mp4")
        XCTAssertEqual(chunk.value(forHTTPHeaderField: "X-Upload-ID"), uuid)
        XCTAssertEqual(chunk.value(forHTTPHeaderField: "X-Start-Ms"), "0"); XCTAssertEqual(chunk.value(forHTTPHeaderField: "X-End-Ms"), "1000")
        f.uploader.stop(); f.makeUploader(); await f.uploader.bind(f.session)
        try await eventually { !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.count, 4)
        XCTAssertTrue(f.uploader.includeAudio)
    }
    @MainActor func testLostAcknowledgmentRestartQueriesCursorAndDoesNotRepeatChunk() async throws {
        let f = try Fixture(duration: 121_000); defer { f.close() }
        f.http.lostIndex = 0; await f.start()
        try await eventually { f.uploader.message != nil && !f.uploader.busy }
        let uuid = f.http.progress?["upload_id"] as? String
        f.uploader.stop(); f.makeUploader(); await f.uploader.bind(f.session)
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let chunks = f.http.attempts.filter { $0.url!.path.contains("/chunks/") }
        XCTAssertEqual(chunks.map { $0.url!.lastPathComponent }, ["0","1"])
        XCTAssertEqual(Set(chunks.compactMap { $0.value(forHTTPHeaderField: "X-Upload-ID") }), Set([uuid!]))
        XCTAssertEqual(f.http.attempts.filter { $0.httpMethod == "POST" }.count, 1)
    }
    @MainActor func testReplacementWriterReplacesPreviousPhonesAudioAndFinishes() async throws {
        let f = try Fixture(); defer { f.close() }
        let previousUpload = UUID().uuidString.lowercased()
        f.http.progress = ["upload_id": previousUpload, "content_type": "audio/mp4", "duration_ms": 1000,
            "chunk_count": 1, "uploaded_chunks": 1, "next_index": 1, "next_start_ms": 1000,
            "complete": true, "max_chunk_bytes": 4194304]
        await f.start()
        try await eventually { !f.uploader.busy && (f.uploader.completed == 1 || f.uploader.message != nil) }
        XCTAssertEqual(f.uploader.completed, 1)
        XCTAssertNil(f.uploader.message)
        XCTAssertNotEqual(f.http.progress?["upload_id"] as? String, previousUpload)
        XCTAssertEqual(f.http.attempts.recaps.map(\.httpMethod), ["PUT", "GET", "POST", "PUT"])
        XCTAssertEqual(f.http.progress?["complete"] as? Bool, true)
    }
    @MainActor func testAppendingAfterConversationDoesNotReplaceAlreadyUploadedAudio() async throws {
        let f = try Fixture(keepOpen: true); defer { f.close() }
        await f.start()
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let count = f.http.attempts.recaps.count
        let uploadID = f.http.progress?["upload_id"] as? String
        let before = try f.recording()
        try XCTUnwrap(f.capture).append(CapturedFrame(arrivalUnixMilliseconds: UInt64(t0 + 2000), packetID: 50,
            source: .ring, opus: CaptureSilence.packet))
        try f.capture?.flush()
        let after = try f.recording()
        XCTAssertEqual(before.start, after.start)
        XCTAssertEqual(before.duration, after.duration)
        XCTAssertEqual(before.sources.map(\.end), after.sources.map(\.end))
        await f.uploader.refresh()
        try await eventually { !f.uploader.busy && f.uploader.completed == 1 }
        XCTAssertEqual(f.http.attempts.recaps.count, count, "bytes beyond this conversation must not cause DELETE and re-upload")
        XCTAssertEqual(f.http.progress?["upload_id"] as? String, uploadID)
    }
    @MainActor func testForgettingLaterAudioInTheSameCaptureDoesNotReplaceUploadedAudio() async throws {
        let f = try Fixture(keepOpen: true); defer { f.close() }
        let later = try await f.appendLaterAudio()
        await f.start()
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let original = try f.recording().fingerprint
        let uploadID = try XCTUnwrap(f.http.progress?["upload_id"] as? String)
        let attempts = f.http.attempts.recaps.count

        let repository = try TranscriptRepository(database: f.local.database, root: f.root, rewriteAfterCommit: false)
        try await f.local.database.queue.write { db in
            try repository.forget(segmentID: 1, start: later, end: later + 20, in: db)
        }
        XCTAssertEqual(try f.recording().fingerprint, original)
        await f.uploader.refresh()
        await f.uploader.drained()
        XCTAssertFalse(f.http.attempts.recaps.dropFirst(attempts).contains {
            $0.httpMethod == "DELETE" || $0.url?.path.contains("/audio") == true
        })
        XCTAssertEqual(f.http.progress?["upload_id"] as? String, uploadID)
    }
    @MainActor func testUpgradeKeepsCompletedAudioWithALegacyFingerprint() async throws {
        try await checkLegacyAudioUpgrade(freed: false)
    }
    @MainActor func testUpgradeHandsOffFreedAudioWithoutDeletingTheMirroredCopy() async throws {
        try await checkLegacyAudioUpgrade(freed: true)
    }
    @MainActor private func checkLegacyAudioUpgrade(freed: Bool) async throws {
        let f = try Fixture(keepOpen: true); defer { f.close() }
        let later = try await f.appendLaterAudio()
        let repository = try TranscriptRepository(database: f.local.database, root: f.root, rewriteAfterCommit: false)
        try await f.local.database.queue.write { db in
            try repository.forget(segmentID: 1, start: later, end: later + 20, in: db)
        }
        await f.start()
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let uploadID = try XCTUnwrap(f.http.progress?["upload_id"] as? String)
        let key = "mirror.\(f.session.accountID)", id = String(f.id)
        func storedState() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(f.defaults.data(forKey: key))) as? [String: Any])
        }
        var state = try storedState()
        var audio = try XCTUnwrap(state["audio"] as? [String: [String: Any]])
        let recording = try f.recording()
        // The shipping build hashes the entire recording description, including the shared file's Forget state.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let legacy = MirrorAudio.digest(try encoder.encode(recording))
        XCTAssertNotEqual(legacy, recording.fingerprint)
        var receipt = try XCTUnwrap(audio[id])
        receipt["fingerprint"] = legacy
        audio[id] = receipt
        state["audio"] = audio
        f.uploader.stop()
        f.defaults.set(try JSONSerialization.data(withJSONObject: state), forKey: key)

        if freed {
            let path = try XCTUnwrap(recording.sources.first?.path)
            try await f.local.database.queue.write { db in
                try db.execute(sql: "UPDATE segment SET uid=?,audio_path=NULL,local_state='archived' WHERE id=1",
                               arguments: ["11111111-1111-1111-1111-111111111111"])
                try db.execute(sql: "INSERT INTO audio_offload(segment_id,audio_path,sha256,freed_at) VALUES(1,?,'fixture',0)",
                               arguments: [path])
                try db.execute(sql: "INSERT INTO server_processing(segment_id,state,upload_id,updated_at) VALUES(1,'applied','fixture',0)")
            }
            try FileManager.default.removeItem(at: f.file)
        }

        let before = f.http.attempts.recaps.count
        f.makeUploader()
        await f.uploader.bind(f.session)
        await f.uploader.drained()
        if freed {
            try await eventually {
                !f.uploader.busy && f.http.attempts.recaps.dropFirst(before).contains {
                    $0.httpMethod == "PUT" && $0.url?.path == "/v1/mirror/conversations/\(id)"
                }
            }
        }
        let requests = f.http.attempts.recaps.dropFirst(before)
        XCTAssertFalse(requests.contains { $0.httpMethod == "DELETE" || $0.url?.path.contains("/audio") == true })
        XCTAssertEqual(f.http.progress?["upload_id"] as? String, uploadID)
        let receipts = try storedState()["audio"] as? [String: [String: Any]]
        if freed {
            let documents = try requests.compactMap { request -> [String: Any]? in
                guard let body = request.httpBody else { return nil }
                return try JSONSerialization.jsonObject(with: body) as? [String: Any]
            }
            XCTAssertTrue(documents.contains { $0[MirrorDocument.serverAudioKey] != nil })
            XCTAssertNil(receipts?[id], "the acknowledged descriptor hands playback to the server")
        } else {
            XCTAssertEqual(receipts?[id]?["fingerprint"] as? String, recording.fingerprint)
            XCTAssertEqual(receipts?[id]?["uploadID"] as? String, uploadID)
            XCTAssertEqual(receipts?[id]?["complete"] as? Bool, true)
        }
    }
    @MainActor func testReturningWriterRestartsItsPartialReceiptAfterAnotherWriterReplacedAudio() async throws {
        let f = try Fixture(duration: 121_000); defer { f.close() }
        f.http.before = { request in
            if request.url!.path.hasSuffix("/chunks/1") { throw URLError(.notConnectedToInternet) }
        }
        await f.start()
        try await eventually { !f.uploader.busy && f.uploader.message != nil }
        XCTAssertEqual(f.http.progress?["next_index"] as? Int, 1)
        let uploadID = f.http.progress?["upload_id"] as? String
        f.http.progress?["upload_id"] = UUID().uuidString.lowercased()
        f.http.before = nil
        f.uploader.retry()
        try await eventually { !f.uploader.busy && (f.uploader.completed == 1 || f.uploader.message != nil) }
        XCTAssertEqual(f.uploader.completed, 1)
        XCTAssertNil(f.uploader.message)
        XCTAssertEqual(f.http.progress?["upload_id"] as? String, uploadID)
        XCTAssertEqual(f.http.progress?["complete"] as? Bool, true)
        let uploads = f.http.attempts.filter { $0.url!.path.contains("/chunks/") }
        XCTAssertEqual(uploads.map { $0.url!.lastPathComponent }, ["0", "1", "0", "1"])
    }
    @MainActor func testLostUnacceptedRequestRetriesIdenticalBytesAndUUIDAfterRestart() async throws {
        let f = try Fixture(); defer { f.close() }
        var fail = true
        f.http.before = { request in if fail && request.url!.path.contains("/chunks/") { throw URLError(.notConnectedToInternet) } }
        await f.start(); try await eventually { f.uploader.message != nil && !f.uploader.busy }
        let first = try XCTUnwrap(f.http.attempts.recaps.last)
        f.uploader.stop(); fail = false; f.makeUploader(); await f.uploader.bind(f.session)
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let last = try XCTUnwrap(f.http.attempts.recaps.last)
        XCTAssertEqual(first.httpBody, last.httpBody)
        XCTAssertEqual(first.value(forHTTPHeaderField: "X-Upload-ID"), last.value(forHTTPHeaderField: "X-Upload-ID"))
    }
    @MainActor func test422BacksOffAnd409ReconcilesWithStatusWithoutChangingUUID() async throws {
        for code in [422,409] {
            let f = try Fixture(); defer { f.close() }
            if code == 422 { f.http.rejectIndex = 0 } else { f.http.conflictIndex = 0 }
            await f.start(); try await eventually { f.uploader.message != nil && !f.uploader.busy }
            let count = f.http.attempts.recaps.count, uuid = f.http.progress?["upload_id"] as? String
            await f.uploader.refresh(); try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(f.http.attempts.recaps.count, count); XCTAssertEqual(f.uploader.completed, 0)
            f.http.rejectIndex = nil; f.http.conflictIndex = nil; f.uploader.retry()
            try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
            XCTAssertEqual(f.http.progress?["upload_id"] as? String, uuid)
            if code == 409 { XCTAssertEqual(f.http.attempts.recaps[count-1].httpMethod, "GET") }
        }
    }
    @MainActor func testIncludeOffStopsUploadingAndMirrorOffClearsAll() async throws {
        let f = try Fixture(); defer { f.close() }
        await f.uploader.bind(f.session); f.uploader.setIncludeAudio(false); f.uploader.setEnabled(true)
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        XCTAssertEqual(f.http.wire.requests.recaps.map(\.httpMethod), ["PUT"])
        f.uploader.setIncludeAudio(true)
        try await eventually { f.http.progress?["complete"] as? Bool == true && !f.uploader.busy }
        let count = f.http.attempts.recaps.count
        f.uploader.setIncludeAudio(false); try await eventually { !f.uploader.busy }
        XCTAssertEqual(f.http.attempts.recaps.count, count) // server has no audio-only delete
        f.uploader.setEnabled(false)
        try await eventually { !f.uploader.clearing && !f.uploader.busy }
        XCTAssertNil(f.http.progress); XCTAssertEqual(f.http.wire.requests.last?.url?.path, "/v1/mirror")
    }
    @MainActor func testAudioFileDeletionDeletesServerAudioAndRestoresTextEvenWhenAudioOff() async throws {
        let f = try Fixture(); defer { f.close() }; await f.start()
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        f.uploader.setIncludeAudio(false)
        try FileManager.default.removeItem(at: f.file)
        await f.uploader.refresh(); try await eventually { !f.uploader.busy && f.http.progress == nil }
        XCTAssertEqual(Array(f.http.wire.requests.recaps.suffix(2)).map(\.httpMethod), ["DELETE","PUT"])
        XCTAssertEqual(f.http.wire.requests.recaps.last?.url?.path, "/v1/mirror/conversations/\(f.id)")
    }
    @MainActor func testForgetReplacesAudioWithFreshUUIDAndSilencesRemovedRange() async throws {
        let f = try Fixture(); defer { f.close() }; await f.start()
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        let uuid = f.http.progress?["upload_id"] as? String
        let repository = try TranscriptRepository(database: f.local.database, root: f.root, rewriteAfterCommit: false)
        try await f.local.database.queue.write { db in try repository.forget(segmentID: 1, start: t0+200, end: t0+600, in: db) }
        // Keep text in this focused probe, as an audio-only removal with unchanged summary/text.
        try await f.local.database.queue.write { db in
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')", arguments: [Double(t0)/1000,Double(t0+1000)/1000,"Keep this conversation"])
        }
        try await eventually { f.uploader.completed == 1 && !f.uploader.busy && f.http.progress?["upload_id"] as? String != uuid }
        XCTAssertNotEqual(f.http.progress?["upload_id"] as? String, uuid)
        XCTAssertTrue(f.http.wire.requests.contains { $0.httpMethod == "DELETE" })
        let recording = try f.recording(), url = f.root.appendingPathComponent("probe/masked.m4a")
        _ = try MirrorAudio.export(recording, range: recording.chunks[0], root: f.root, destination: url)
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let peak = (4800..<8000).map { abs(buffer.floatChannelData![0][$0]) }.max()!
        XCTAssertLessThan(peak, 0.001)
    }
    @MainActor func testNoRetainedAudioSkipsSilentlyAndSignOutStopsAudioRequestChain() async throws {
        let f = try Fixture(); defer { f.close() }
        try FileManager.default.removeItem(at: f.file)
        await f.start(); try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        XCTAssertEqual(f.http.attempts.recaps.count, 1); XCTAssertNil(f.uploader.message)
        let g = try Fixture(); defer { g.close() }
        g.http.before = { request in if request.httpMethod == "POST" { await g.uploader.bind(nil) } }
        await g.start(); try await eventually { !g.uploader.enabled && !g.uploader.busy }
        XCTAssertFalse(g.http.attempts.contains { $0.url!.path.contains("/chunks/") })
    }
    @MainActor func test409AfterServerAcceptanceUsesStatusAndFinishesWithoutRepeat() async throws {
        let f = try Fixture(); defer { f.close() }; f.http.acceptedConflictIndex = 0
        await f.start(); try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        XCTAssertEqual(f.http.attempts.filter { $0.url!.path.contains("/chunks/") }.count, 1)
        XCTAssertEqual(f.http.attempts.recaps.last?.httpMethod, "GET"); XCTAssertNil(f.uploader.message)
    }
    @MainActor func testDeletionAfter422WhilePausedSurvivesOfflineRestart() async throws {
        let f = try Fixture(); defer { f.close() }; f.http.rejectIndex = 0
        await f.start(); try await eventually { f.uploader.message != nil && !f.uploader.busy }
        func cachedAudio() -> [URL] {
            let enumerator = FileManager.default.enumerator(at: f.root.appendingPathComponent("mirror-audio"), includingPropertiesForKeys: nil)
            return (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "m4a" }
        }
        XCTAssertEqual(cachedAudio().count, 1, "the rejected request keeps its exact retry bytes")
        f.uploader.cancelBackfill(); f.uploader.setIncludeAudio(false)
        f.http.before = { request in if request.httpMethod == "DELETE" { throw URLError(.notConnectedToInternet) } }
        try FileManager.default.removeItem(at: f.file)
        await f.uploader.refresh(); try await eventually { f.uploader.message != nil && !f.uploader.busy }
        XCTAssertTrue(f.http.attempts.contains { $0.httpMethod == "DELETE" })
        XCTAssertTrue(cachedAudio().isEmpty, "local deletion must discard staging bytes before the server is reachable")
        XCTAssertNotNil(f.http.progress, "the remote deletion is still pending, requiring its durable receipt")
        f.uploader.stop(); f.http.before = nil; f.makeUploader(); await f.uploader.bind(f.session)
        try await eventually { !f.uploader.busy && f.http.progress == nil }
        XCTAssertTrue(f.uploader.paused); XCTAssertFalse(f.uploader.includeAudio)
        XCTAssertEqual(Array(f.http.wire.requests.recaps.suffix(2)).map(\.httpMethod), ["DELETE","PUT"])
    }
    @MainActor func testSwitchOffDuringManifestAndDuringChunkSerializesDelete() async throws {
        for stage in ["POST","chunk"] {
            let f = try Fixture(); defer { f.close() }
            f.http.before = { request in
                if (stage == "POST" && request.httpMethod == "POST") || (stage == "chunk" && request.url!.path.contains("/chunks/")) { f.uploader.setEnabled(false) }
            }
            await f.start(); try await eventually { !f.uploader.enabled && !f.uploader.clearing && !f.uploader.busy }
            XCTAssertNil(f.http.progress); XCTAssertEqual(f.http.wire.requests.last?.url?.path, "/v1/mirror")
            XCTAssertEqual(f.http.wire.requests.last?.httpMethod, "DELETE")
            if stage == "POST" { XCTAssertFalse(f.http.attempts.contains { $0.url!.path.contains("/chunks/") }) }
        }
    }

    @MainActor func testEntirelyForgottenAudioSkipsAndMaximumManifestFitsServerLimit() async throws {
        let f = try Fixture(); defer { f.close() }
        try await f.local.database.queue.write { db in
            for range in [(t0,t0+500),(t0+500,t0+1000)] {
                try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(1,?,?,?,?,'none')", arguments: [range.0,range.1,range.0,range.1])
            }
        }
        await f.start(); try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        XCTAssertEqual(f.http.attempts.recaps.count, 1); XCTAssertNil(f.uploader.message)
        let recording = MirrorAudio.Recording(start: 0, duration: 31*86_400_000, sources: [])
        XCTAssertLessThanOrEqual(recording.chunks.count, 10_000)
        XCTAssertEqual(recording.chunks.first?.start, 0); XCTAssertEqual(recording.chunks.last?.end, recording.duration)
        for (a,b) in zip(recording.chunks,recording.chunks.dropFirst()) { XCTAssertEqual(a.end,b.start) }
    }

    @MainActor func testQuotaRetriesKeepExponentialBackoffAcrossSuccessfulStatusReads() async throws {
        let f = try Fixture(); defer { f.close() }
        let delays = Box<[TimeInterval]>([])
        f.uploader.stop()
        f.uploader = MirrorUploader(database: f.local.database, http: f.http, readPriority: .userInitiated, baseURL: URL(string: "https://fixture.invalid")!, defaults: f.defaults, audioRoot: f.root,
            sleep: { delay in delays.value.append(delay); try await Task.sleep(for: .milliseconds(20)) }, exportConditions: { .idle },
            exportPriority: .userInitiated)
        f.http.quotaRejections = 2
        await f.start(); try await eventually { f.uploader.completed == 1 && !f.uploader.busy }
        XCTAssertEqual(delays.value, [2,4], "a status GET without cursor progress must not reset backoff")
        let chunks = f.http.attempts.filter { $0.url!.path.contains("/chunks/") }
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(Set(chunks.compactMap { $0.value(forHTTPHeaderField: "X-Upload-ID") }).count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.httpBody == chunks[0].httpBody })
        XCTAssertEqual(f.http.attempts.filter { $0.httpMethod == "POST" }.count, 1)
    }

    // MARK: The check before each audio chunk reads one recap, not the library

    /// Changes that must stop audio already exported: each one changes what `readAll` holds for the recap.
    private static let exportChanges: [(name: String, change: (Database, Int64, TranscriptRepository) throws -> Void)] = [
        ("forget", { db, _, repository in
            try repository.forget(segmentID: 1, start: t0 + 200, end: t0 + 600, in: db)
            // Keep the text, so only the audio changes.
            try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,?,?,?,'fixture')",
                           arguments: [Double(t0) / 1000, Double(t0 + 1000) / 1000, "Keep this conversation"])
        }),
        ("private", { db, _, _ in
            try db.execute(sql: "INSERT INTO rule_processing_interval(rule_id,start_time,private_level,priority) VALUES('private',1,'noCloudAIOrClaude',0)")
        }),
        ("merged", { db, id, _ in try db.execute(sql: "UPDATE conversation SET state='merged' WHERE id=?", arguments: [id]) }),
        ("no transcript", { db, _, _ in try db.execute(sql: "DELETE FROM transcript_chunk") })
    ]

    /// `MirrorDocument.mirroredAudio` must give the answer `readAll` gives for that recap, or the chunk check would drift from
    /// the export policy the library read applies.
    @MainActor func testOneRecapAudioReadMatchesTheLibraryRead() throws {
        let none: (Database, Int64, TranscriptRepository) throws -> Void = { _, _, _ in }
        for (name, change) in [(name: "unchanged", change: none), (name: "audio file gone", change: none)] + Self.exportChanges {
            let f = try Fixture(); defer { f.close() }
            let key = String(f.id), store = ProcessingStore(database: f.local.database)
            func library() throws -> String? {
                try f.local.database.queue.read { db in
                    let snapshot = try MirrorDocument.readAll(db, store: store, audioRoot: f.root)
                    return snapshot.documents[key] == nil ? nil : snapshot.audio[key]?.fingerprint
                }
            }
            func oneRecap() throws -> String? {
                try f.local.database.queue.read { try MirrorDocument.mirroredAudio($0, conversationID: f.id, store: store, audioRoot: f.root)?.fingerprint }
            }
            let before = try XCTUnwrap(library(), name)
            XCTAssertEqual(try oneRecap(), before, name)
            let repository = try TranscriptRepository(database: f.local.database, root: f.root, rewriteAfterCommit: false)
            if name == "audio file gone" { try FileManager.default.removeItem(at: f.file) }
            try f.local.database.queue.write { db in try change(db, f.id, repository) }
            let after = try library()
            if name == "unchanged" { XCTAssertEqual(after, before) } else { XCTAssertNotEqual(after, before, name) }
            XCTAssertEqual(try oneRecap(), after, name)
        }
    }

    /// A change committed after a chunk is exported, before the change observation has delivered it, still stops that
    /// chunk: the older bytes (a forgotten range, a now-private or merged recap) are never sent.
    @MainActor func testChangeCommittedAfterExportStopsThatChunk() async throws {
        for (name, change) in Self.exportChanges {
            let f = try Fixture(); defer { f.close() }
            let repository = try TranscriptRepository(database: f.local.database, root: f.root, rewriteAfterCommit: false)
            let database = f.local.database, staged = f.root.appendingPathComponent("mirror-audio"), id = f.id
            let fired = Box(false), failure = Box<Error?>(nil)
            // The uploader reads the clock right after an export; the staged chunk on disk says the export has run.
            useClock(f) {
                if !fired.value, Self.stagedChunks(staged) > 0 {
                    fired.value = true
                    do { try database.queue.write { db in try change(db, id, repository) } } catch { failure.value = error }
                }
                return Date()
            }
            await f.start()
            if name == "forget" {
                // The forgotten range goes: the parent is replaced and the audio starts again under a new upload.
                try await eventually { fired.value && f.http.progress?["complete"] as? Bool == true && !f.uploader.busy }
            } else {
                try await eventually { fired.value && !f.uploader.busy && f.http.wire.requests.contains { $0.httpMethod == "DELETE" && $0.url!.path == "/v1/mirror/conversations/\(id)" } }
            }
            XCTAssertNil(failure.value, name)
            let manifests = f.http.attempts.filter { $0.httpMethod == "POST" }.compactMap { request in
                request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["upload_id"] as? String
            }
            let first = try XCTUnwrap(manifests.first, name)
            let chunks = f.http.attempts.filter { $0.url!.path.contains("/chunks/") }
            XCTAssertFalse(chunks.contains { $0.value(forHTTPHeaderField: "X-Upload-ID") == first }, "\(name): the exported chunk was sent")
            if name == "forget" {
                XCTAssertEqual(chunks.count, 1, name)
                XCTAssertNotEqual(f.http.progress?["upload_id"] as? String, first, name)
            } else {
                XCTAssertTrue(chunks.isEmpty, name)
            }
        }
    }

    /// Each chunk is checked against the database without reading the whole library again: three chunks, no library read.
    @MainActor func testChunksAreCheckedWithoutRereadingTheLibrary() async throws {
        let f = try Fixture(duration: 241_000); defer { f.close() }
        let baseline = Box<Int?>(nil)
        f.http.before = { request in
            guard request.httpMethod == "POST", baseline.value == nil else { return }
            // Let the change observation's starting read settle, so only the chunks' own reads are counted.
            for _ in 0..<500 where f.uploader.changeSignals == 0 || f.uploader.changePending || f.uploader.readsInFlight > 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            baseline.value = f.uploader.libraryReads
        }
        await f.start()
        try await eventually { f.http.progress?["complete"] as? Bool == true && !f.uploader.busy }
        XCTAssertEqual(f.http.attempts.filter { $0.url!.path.contains("/chunks/") }.map { $0.url!.lastPathComponent }, ["0", "1", "2"])
        XCTAssertEqual(f.uploader.libraryReads, try XCTUnwrap(baseline.value), "no library read while the three chunks upload")
        XCTAssertNil(f.uploader.message)
    }

    /// Battery: off screen inside the wait, a commit that leaves this recap as it was (the pendant registering a capture
    /// file, say) leaves the snapshot stale but does not stop its audio. Each chunk is checked against the database for
    /// this recap alone; the whole library is not read, and all three chunks go.
    @MainActor func testOffScreenStaleSnapshotSendsCheckedChunksWithoutReadingTheLibrary() async throws {
        let f = try Fixture(duration: 241_000); defer { f.close() }
        let screen = Box(true)
        useOffScreenReads(f, screen: screen)
        let database = f.local.database, id = f.id
        let baseline = Box<Int?>(nil)
        f.http.before = { request in
            guard request.httpMethod == "POST", baseline.value == nil else { return }
            for _ in 0..<500 where f.uploader.changeSignals == 0 || f.uploader.changePending || f.uploader.readsInFlight > 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            screen.value = false
            let signals = f.uploader.changeSignals
            try await database.queue.write { db in
                try db.execute(sql: "UPDATE conversation SET end_time=end_time WHERE id=?", arguments: [id])
            }
            for _ in 0..<500 where f.uploader.changeSignals == signals { try await Task.sleep(for: .milliseconds(10)) }
            baseline.value = f.uploader.libraryReads
        }
        await f.start()
        try await eventually { f.http.progress?["complete"] as? Bool == true && !f.uploader.busy }
        XCTAssertEqual(f.http.attempts.filter { $0.url!.path.contains("/chunks/") }.map { $0.url!.lastPathComponent }, ["0", "1", "2"])
        XCTAssertEqual(f.uploader.libraryReads, try XCTUnwrap(baseline.value), "no library read while the chunks upload off screen")
        XCTAssertTrue(f.uploader.changePending, "the stale snapshot is read again by the change wake, after the wait")
        XCTAssertFalse(f.uploader.audioHeldForRead)
        XCTAssertNil(f.uploader.message)
    }

    /// Off screen inside the wait, when the database disagrees with the snapshot about this recap's audio (a Forget here),
    /// nothing is sent from the older snapshot and the whole library is not read for it: audio holds until the next read.
    /// On screen that read comes at once and replaces the parent.
    @MainActor func testOffScreenDisagreementHoldsAudioUntilTheNextRead() async throws {
        let f = try Fixture(duration: 241_000); defer { f.close() }
        let screen = Box(true)
        useOffScreenReads(f, screen: screen)
        let repository = try TranscriptRepository(database: f.local.database, root: f.root, rewriteAfterCommit: false)
        let database = f.local.database
        let baseline = Box<Int?>(nil)
        f.http.before = { request in
            guard request.httpMethod == "POST", baseline.value == nil else { return }
            for _ in 0..<500 where f.uploader.changeSignals == 0 || f.uploader.changePending || f.uploader.readsInFlight > 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            screen.value = false
            let signals = f.uploader.changeSignals
            try await database.queue.write { db in try repository.forget(segmentID: 1, start: t0 + 200, end: t0 + 600, in: db) }
            for _ in 0..<500 where f.uploader.changeSignals == signals { try await Task.sleep(for: .milliseconds(10)) }
            baseline.value = f.uploader.libraryReads
        }
        await f.start()
        try await eventually { baseline.value != nil && f.uploader.audioHeldForRead && !f.uploader.busy }
        XCTAssertEqual(f.uploader.libraryReads, try XCTUnwrap(baseline.value), "no library read for the disagreement off screen")
        XCTAssertTrue(f.http.attempts.filter { $0.url!.path.contains("/chunks/") }.isEmpty, "no chunk from the older snapshot")
        screen.value = true
        f.uploader.cameOnScreen()
        try await eventually {
            !f.uploader.busy && f.http.wire.requests.contains { $0.httpMethod == "DELETE" && $0.url!.path == "/v1/mirror/conversations/\(f.id)" }
        }
        XCTAssertFalse(f.uploader.audioHeldForRead, "the read releases the hold")
    }

    @MainActor private func useOffScreenReads(_ f: Fixture, screen: Box<Bool>) {
        f.uploader.stop()
        f.uploader = MirrorUploader(database: f.local.database, http: f.http, readPriority: .userInitiated, baseURL: URL(string: "https://fixture.invalid")!, defaults: f.defaults,
            audioRoot: f.root, sleep: { _ in try await Task.sleep(for: .seconds(120)) }, exportConditions: {
                var conditions = MirrorExportPolicy.Conditions.idle
                conditions.onScreen = screen.value
                return conditions
            }, notifications: f.notifications, exportPriority: .userInitiated, changeDelay: 0.05, offScreenReadInterval: 600)
    }
    @MainActor private func useClock(_ f: Fixture, _ clock: @escaping () -> Date) {
        f.uploader.stop()
        f.uploader = MirrorUploader(database: f.local.database, http: f.http, readPriority: .userInitiated, baseURL: URL(string: "https://fixture.invalid")!, defaults: f.defaults,
            audioRoot: f.root, sleep: { _ in try await Task.sleep(for: .seconds(120)) }, exportConditions: { .idle }, clock: clock,
            notifications: f.notifications, exportPriority: .userInitiated, changeDelay: 0.05)
    }
    private static func stagedChunks(_ directory: URL) -> Int {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return files.filter { $0.pathExtension == "m4a" && !$0.lastPathComponent.contains("partial") }.count
    }
}
