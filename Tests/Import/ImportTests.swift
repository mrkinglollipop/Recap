import XCTest
import AVFoundation
import GRDB
import SwiftUI
import UIKit
@testable import Recap

@_silgen_name("recap_import_footprint") private func importFootprint() -> UInt64
private enum Injected: Error { case crash }
final class ImportFixture {
    let base: URL
    let storage: RecapStorage
    let repository: TranscriptRepository
    let temporary: URL
    var now = Date(timeIntervalSince1970: 1_794_600_000)
    var placement: OutsideAudioPlacement { makePlacement() }
    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        temporary = base.appendingPathComponent("tmp")
        storage = try RecapStorage(root: base.appendingPathComponent("Recap"))
        repository = try TranscriptRepository(storage: storage)
    }
    deinit { try? repository.rewriter.drain(); try? storage.database.queue.close(); try? FileManager.default.removeItem(at: base) }
    func makePlacement(_ checkpoint: @escaping (OutsideAudioPlacement.Stage) throws -> Void = { _ in }) -> OutsideAudioPlacement {
        OutsideAudioPlacement(repository: repository, temporaryRoot: temporary, now: { self.now }, checkpoint: checkpoint)
    }
    func scalar(_ sql: String) throws -> Int64 { try storage.database.queue.read { try Int64.fetchOne($0, sql: sql)! } }
    func source(seconds: Double = 1, rate: Double = 16_000, channels: AVAudioChannelCount = 1, name: String = "source.wav", frequency: Double = 440, rightOnly: Bool = false) throws -> URL {
        let url = base.appendingPathComponent(name)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate))!
        var offset = 0, remaining = Int((seconds * rate).rounded())
        while remaining > 0 {
            let n = min(remaining,Int(buffer.frameCapacity)); buffer.frameLength = AVAudioFrameCount(n)
            for channel in 0..<Int(channels) { for i in 0..<n {
                buffer.floatChannelData![channel][i] = rightOnly && channel == 0 ? 0 : Float(sin(2 * .pi * frequency * Double(offset+i)/rate) * 0.3)
            } }
            try file.write(from: buffer); remaining -= n; offset += n
        }
        return url
    }
    func session(_ url: URL) -> OutsideFileSession { OutsideFileAccess(start: { _ in true },stop: { _ in },coordinate: { _,body in try body() }).session(url) }
    @discardableResult func add(_ url: URL? = nil, timeKnown: Bool = true, control: ImportControl = ImportControl(), placement: OutsideAudioPlacement? = nil, probe override: OutsideAudioProbe? = nil) throws -> OutsideImport {
        let session = session(try url ?? source())
        let probe = try override ?? OutsideAudioReader.probe(session,now: now)
        return try (placement ?? self.placement).add(session: session, probe: probe, hash: session.hash(), evidence: timeKnown ? ImportTimeEvidence(start: now.addingTimeInterval(-4000), source: "owner") : nil, control: control, capacity: { 100_000_000_000 })
    }
    func pendingRow(uid: String = UUID().uuidString.lowercased(), state: String = "converting") throws -> (Int64,String) {
        try storage.database.queue.write { db in
            try db.execute(sql: "INSERT INTO outside_import(uid,kind,door,content_hash,recorded_at,time_source,duration_ms,state,created_at) VALUES(?,'audio','picker','hash',?,'owner',1000,?,?)", arguments: [uid,Int64(now.addingTimeInterval(-4000).timeIntervalSince1970*1000),state,Int64(now.timeIntervalSince1970*1000)])
            return (db.lastInsertedRowID,uid)
        }
    }
    func segment(_ importID: Int64? = nil, start: Double = 1000, end: Double = 1001, text: String? = nil) throws -> Int64 {
        try storage.database.queue.write { db in
            try db.execute(sql: "INSERT INTO segment(start_time,end_time,uid,import_id) VALUES(?,?,?,?)", arguments: [start,end,UUID().uuidString.lowercased(),importID])
            let id = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO transcription_progress(segment_id) VALUES(?)", arguments: [id])
            if let text { try db.execute(sql: "INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(?,?,?,?,'fixture')", arguments: [id,start,end,text]) }
            return id
        }
    }
    func forgotten(start: Int64, end: Int64) throws {
        let id = try segment(start: Double(start)/1000,end: Double(end)/1000)
        try storage.database.queue.write { db in
            try db.execute(sql: "INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end,local_audio) VALUES(?,?,?,?,?,'none')", arguments: [id,start,end,start,end])
            try TranscriptRepository.signalForget(in: db,segmentID: id,start: start,end: end,insertedRange: true)
        }
    }
    func packets(_ files: [URL]) throws -> [CapturedFrame] {
        try files.flatMap { file -> [CapturedFrame] in
            let reader = try CaptureFileReader(url: file); var frames: [CapturedFrame] = []
            while let frame = try reader.next() { frames.append(frame) }; return frames
        }
    }
    func convert(_ url: URL, start: Int64 = 1_000_000, thermal: @escaping () -> ProcessInfo.ThermalState = { .nominal }, pause: @escaping () -> Void = {}, progress: @escaping (Int64) -> Void = { _ in }) throws -> OutsideAudioConverter.Output {
        try OutsideAudioConverter.convert(directory: temporary.appendingPathComponent(UUID().uuidString),start: start,control: ImportControl(),streamID: 42,thermal: thermal,pause: pause,progress: progress) { consume in try OutsideAudioReader.stream(url: url,consume: consume) }
    }
}

final class ImportTests: XCTestCase {
    func testT01V2MigrationPreservesSegmentsChunksAndChosenRanges() throws {
        let f = try ImportFixture(), path = f.base.appendingPathComponent("v2.sqlite").path
        let old = try DatabaseQueue(path: path)
        try old.write { db in
            try db.execute(sql: S2SchemaTests.v1SQL + ProcessingSchemaTests.v2SQL)
            try db.execute(sql: "ALTER TABLE forgotten_range ADD COLUMN chosen_start INTEGER; ALTER TABLE forgotten_range ADD COLUMN chosen_end INTEGER; ALTER TABLE segment ADD COLUMN forget_mutations INTEGER NOT NULL DEFAULT 0; CREATE TABLE grdb_migrations(identifier TEXT PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1-capture-and-transcripts'),('v2-transcript-provenance'),('v2-forget-chosen-bounds'); INSERT INTO segment(id,start_time,uid) VALUES(1,100,'kept'); INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,100,101,'preserved','test'); INSERT INTO forgotten_range(segment_id,start_time,end_time,chosen_start,chosen_end) VALUES(1,100000,100020,100000,100020)")
        }
        try old.close()
        let current = try RecapDatabase(path: path)
        try current.queue.read { db in
            XCTAssertEqual(try String.fetchOne(db,sql: "SELECT text FROM transcript_chunk"),"preserved")
            XCTAssertEqual(try String.fetchOne(db,sql: "SELECT kind FROM segment"),"audio")
            XCTAssertNil(try Int64.fetchOne(db,sql: "SELECT import_id FROM segment"))
            XCTAssertEqual(try Int.fetchOne(db,sql: "SELECT chosen_end FROM forgotten_range"),100020)
        }
    }
    func testT02ShippedV1BridgeKeepsAudioWordsAndBookmark() throws {
        let f = try ImportFixture(), path = f.base.appendingPathComponent("v1.sqlite").path, old = try DatabaseQueue(path: path)
        try old.write { try $0.execute(sql: S2SchemaTests.shippedV1SQL + "CREATE TABLE grdb_migrations(identifier TEXT PRIMARY KEY); INSERT INTO grdb_migrations VALUES('v1'); INSERT INTO segment(id,start_time) VALUES(1,100); INSERT INTO transcript_chunk(segment_id,start_time,end_time,text,engine) VALUES(1,100,101,'bridge','test'); INSERT INTO bookmark(segment_id,time,label) VALUES(1,100,'saved')") }
        try old.close(); let current = try RecapDatabase(path: path)
        XCTAssertEqual(try current.search("bridge"),["bridge"])
        XCTAssertEqual(try current.queue.read { try String.fetchOne($0,sql: "SELECT label FROM bookmark") },"saved")
    }
    func testT03FullDesignChecksAcceptAllFutureDoorsAndRejectInvalidValues() throws {
        let f = try ImportFixture()
        for (column,values) in [("kind",["audio","text"]),("door",["picker","paste","open_in","photos","share"]),("time_source",["metadata","file_created","file_modified","front_matter","now","owner"]),("state",["converting","ready","failed"])] {
            let (id,_) = try f.pendingRow()
            try f.storage.database.queue.write { db in
                for value in values { try db.execute(sql: "UPDATE outside_import SET \(column)=? WHERE id=?",arguments: [value,id]) }
                XCTAssertThrowsError(try db.execute(sql: "UPDATE outside_import SET \(column)='invalid' WHERE id=?",arguments: [id]))
            }
        }
    }
    func testT04MigrationIsAppendedAfterEveryPredecessor() throws {
        let f = try ImportFixture()
        XCTAssertEqual(try f.storage.database.queue.read { try String.fetchAll($0,sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") },["v1-capture-and-transcripts", "v2-transcript-provenance", "v2-forget-chosen-bounds", "v3-processing", "v4-archive", "imports", "v5-ask", "capture-pause", "imports-lanes", "ask-provenance", "batch-members", "ask-agent", "ask-attachments", "ask-actions", "accounts-and-stores", "claude-feed", "account-key-proof-k2a", "dz1-speaker-diarization", "conversation-adjustments", "mic1-arrival-sleep-spans", "archive-runtime-a4", "sp1-improve-runs", "claude-feed-edits", "people-topics-edit", "snapshot-schedule-a7", "passkey-prompt-k5", "asr2-upgrade-requests", "bm1-conversation-bookmark-owner-override", "cs2-not-conversation", "topic-summary-pt1c", "spk1-voice-clusters", "tp1-transcription-checkpoint", "cst1-spend-and-topic-inputs", "cla1-claude-provider", "rule1-processing-intervals", "stc1-provider-speaker-hints", "aiq2-word-timings", "nc1-owner-labels", "np1-non-person-voices", "org1-collections", "bnds2-place-context", "calb1-calendar-events", "ctx1-transcription-pass", "askr-recap-actions", "aska1-screen-routes", "aska4-people-actions", "tpla-recap-templates", "aska5-topic-actions", "aska6-local-preferences", "aska7-capture-actions", "aska8-local-imports-files", "aska9-people-deletion", "tplb-rule-templates", "tplc-ask-template", "edt1-owner-corrections", "ppl3-voice-evidence", "tpl2-template-results", "enr1-voice-enrollment", "cel1-cellular-backup-default-on", "nx6-grok-voice-assistant", "tpl3-template-management", "aiq3-ask-edit-kinds", "aiq1-final-recaps", "aiq1-write-once", "aiq1-day-recap-dirty", "enr2-journal-voice-sample-deletes", "ask1-error-detail", "rv1-recap-versions", "map1-places", "gpt1-openai-runs", "ppl4-owner-person-links", "rv2-recap-version-snapshot-seq", "rv3-recap-version-regroup", "rel1-related-links", "ctx2-link-anchors", "prf1-profiles", "prf1-learning-jobs", "ctxi1-person-contact", "ctxi2-photos", "siri273-ask-action-applied-at", "ctxi1-reminders-completion-synced", "loc6-place-business-checked", "ce0-boundary-observation", "ce1-close-timing", "spk4-speaker-hold", "spk4-diarization-failures-reset", "ctf1-cloud-failure-detail", "spk5-speaker-hold-job-span", "cor1-transcript-corrections", "rn1-recap-version-rename", "srv1-server-processing", "srv2-enrollment-forget", "srv3-hosted-audio", "srv4-hosted-upload-conflicts", "lcl2-cloud-retry-after-offline", "vf1-voice-fill", "rule2-backed-up-rules", "rule3-durable-defaults-marker", "org2-color-tags", "perf1-job-input-job-index", "imp1-owner-importance", "pph1-person-photos", "calu2-calendar-place-and-all-day", "rout4-routine-recap-model", "rout5-routine-filing", "tgrp1-topic-groups", "tpl4-default-is-the-format", "prf3-pet-suggestions", "rel2-link-taps", "audkeep1-audio-offload", "fgt1-hold-forget-sweep-rewrites", "fgt4-rehold-older-sweep-rewrites", "fgt5-recovery-gate", "fgt6-rematch-regrouped-recaps", "fgt8-recover-split-recaps", "fgt9-pin-backup-boundaries", "server-first-recap-handoff", "server-first-recap-expiry-authentication", "server-first-recap-cancellations", "server-first-recap-provider-refusal", "server-first-recap-batch", "server-first-recap-batch-origin", "server-first-recap-seal-intent", "server-first-recap-routine-window", "gem1-google-runs", "server-first-recap-late-audio-repair", "first-recap-attempt-route", "scan1-rollup-touch", "fn1-footnote-links", "ast1-person-assistant", "server-first-recap-incomplete-repair", "connector-recording-evidence", "pendant-rest-tail", "hosted-ask-exchanges", "ring-custody-recording-uid", "own-model-run-provider", "own-model-ask-exchanges"])
    }
    func testT05SimulatorMigrationAndEveryConnectionSecureDelete() throws {
        let f = try ImportFixture(); XCTAssertEqual(try f.scalar("PRAGMA secure_delete"),1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM sqlite_master WHERE name='outside_import'"),1)
    }
    func testT06PacketsAreTwentyMillisecondsAndBounded() throws {
        let encoder = try OpusFrameEncoder(), decoder = try OpusDecoder()
        for i in 0..<20 {
            let packet = try encoder.encode((0..<320).map { Int16(sin(Double($0+i*320)/12)*8000) })
            XCTAssertLessThanOrEqual(packet.count,1275); XCTAssertEqual(try decoder.decode(packet).count,320)
        }
    }
    func testT07FrameCountFlushWallTimesAndNoConcealment() throws {
        let f = try ImportFixture(), output = try f.convert(f.source(seconds: 1.01))
        XCTAssertEqual(output.frames,52)
        let reader = try SegmentAudioReader(url: output.files[0]); var n = 0
        while let group = try reader.nextGroup() { XCTAssertEqual(group.count,1); XCTAssertEqual(group[0].wallMilliseconds,1_000_000 + UInt64(n*20)); n += 1 }
        XCTAssertEqual(n,output.frames)
        XCTAssertTrue(try f.packets(output.files).allSatisfy { $0.source == .ring })
    }
    func testT08RotationBoundHeadersAndEncoderReset() throws {
        let f = try ImportFixture(), url = try f.source(seconds: 601), output = try f.convert(url)
        XCTAssertEqual(output.files.count,2)
        for file in output.files {
            let reader = try CaptureFileReader(url: file); var count = 0
            let decoder = try OpusDecoder()
            while let frame = try reader.next() { if count == 0 { XCTAssertEqual(reader.startUnixMilliseconds,frame.arrivalUnixMilliseconds) }; XCTAssertEqual(try decoder.decode(frame.opus).count,320); count += 1 }
            XCTAssertLessThanOrEqual(count,30_000)
        }
        // A freshly reset encoder has identical first output independent of its preceding file.
        let a = try OpusFrameEncoder(), b = try OpusFrameEncoder(), tone = (0..<320).map { Int16(sin(Double($0)/10)*6000) }
        _ = try a.encode(tone); try a.reset(); XCTAssertEqual(try a.encode(tone),try b.encode(tone))
    }
    func testT09RightOnlyStereoSurvivesDownmix() throws {
        let f = try ImportFixture(), output = try f.convert(f.source(channels: 2,rightOnly: true)), decoder = try OpusDecoder()
        let pcm = try f.packets(output.files).flatMap { try decoder.decode($0.opus) }
        XCTAssertGreaterThan(pcm.map { abs(Int($0)) }.max()!,1000)
    }
    func testT10EightFortyFourAndFortyEightKHzKeepDuration() throws {
        let f = try ImportFixture()
        for rate in [8000.0,44100,48000] { XCTAssertEqual(try f.convert(f.source(seconds: 2,rate: rate,name: "\(rate).wav")).frames,101) }
    }
    func testT11MovieMixContainsBothAudioTracks() async throws {
        let f = try ImportFixture(), a = AVURLAsset(url: try f.source(seconds: 2,name: "a.wav",frequency: 400)), b = AVURLAsset(url: try f.source(seconds: 2,name: "b.wav",frequency: 1000))
        let composition = AVMutableComposition()
        for asset in [a,b] {
            let track = try await asset.loadTracks(withMediaType: .audio)[0]
            try composition.addMutableTrack(withMediaType: .audio,preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(CMTimeRange(start: .zero,duration: CMTime(seconds: 2,preferredTimescale: 16000)),of: track,at: .zero)
        }
        let url = f.base.appendingPathComponent("two.mov"), export = AVAssetExportSession(asset: composition,presetName: AVAssetExportPresetPassthrough)!
        try await export.export(to: url,as: .mov)
        let output = try f.convert(url), decoder = try OpusDecoder(), pcm = try f.packets(output.files).flatMap { try decoder.decode($0.opus) }
        func energy(_ hz: Double) -> Double {
            let samples = Array(pcm.dropFirst(1000).prefix(16000))
            let re = samples.enumerated().reduce(0.0) { $0 + Double($1.element)*cos(2 * .pi * hz * Double($1.offset)/16000) }
            let im = samples.enumerated().reduce(0.0) { $0 + Double($1.element)*sin(2 * .pi * hz * Double($1.offset)/16000) }
            return hypot(re,im)/Double(samples.count)
        }
        XCTAssertGreaterThan(energy(400),500); XCTAssertGreaterThan(energy(1000),500)
    }
    func testT12InvalidSourcesRefuseBeforeStaging() throws {
        let f = try ImportFixture(), empty = f.base.appendingPathComponent("empty.wav")
        try Data().write(to: empty)
        for url in [empty,f.base.appendingPathComponent("absent.wav")] { XCTAssertThrowsError(try OutsideAudioReader.probe(f.session(url))) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.placement.stagingRoot.path))
        for (readable,protected,tracks,duration) in [(false,false,1,1.0),(true,true,1,1.0),(true,false,0,1.0),(true,false,1,0.0)] {
            XCTAssertThrowsError(try OutsideAudioReader.validate(readable: readable,protected: protected,audioTracks: tracks,duration: duration))
        }
        // DRM metadata is injected; a protected production asset is never needed by the suite.
        XCTAssertEqual(OutsideImportError.protected.localizedDescription,"This recording is protected and can't be added.")
        XCTAssertEqual(OutsideImportError.noAudio.localizedDescription,"This file has no audio track.")
    }
    func testT13NinetySecondThermalPausePreservesPacketsAndRotation() throws {
        let f = try ImportFixture(), url = try f.source(seconds: 2), normal = try f.convert(url)
        var polls = 0, pauses = 0
        let paused = try f.convert(url,thermal: { polls += 1; return polls < 4 ? .serious : .fair },pause: { pauses += 1 })
        XCTAssertEqual(pauses * 45,90)
        XCTAssertEqual(try normal.files.map { try Data(contentsOf: $0) },try paused.files.map { try Data(contentsOf: $0) })
        XCTAssertEqual(normal.files.count,paused.files.count)
    }
    func testT14R150CancelBeforeProgressCleansAndConvertedProgressFinishes() throws {
        for stage in [OutsideAudioPlacement.Stage.rowWritten,.converted,.filtered,.renamed] {
            let f = try ImportFixture(), token = ImportControl(), placement = f.makePlacement { if $0 == stage { token.cancel() } }
            if stage != .rowWritten { XCTAssertEqual(try f.add(control: token,placement: placement).state,"ready") }
            else {
                XCTAssertThrowsError(try f.add(control: token,placement: placement))
                XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE state='failed' AND content_hash IS NULL"),1)
                XCTAssertEqual(try f.scalar("SELECT count(*) FROM segment"),0)
                XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: placement.externalRoot.path)) ?? [],[])
                XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: placement.stagingRoot.path)) ?? [],[])
            }
        }
    }
    func testT15ChosenRangesAtEveryPlacementWindowAreSilentBeforeReady() throws {
        for stage in [OutsideAudioPlacement.Stage.rowWritten,.filtered,.renamed,.registered] {
            let f = try ImportFixture(), start = Int64(f.now.addingTimeInterval(-4000).timeIntervalSince1970*1000)
            var inserted = false
            let placement = f.makePlacement { if $0 == stage && !inserted { inserted = true; try f.forgotten(start: start+200,end: start+400) } }
            let row = try f.add(placement: placement)
            let files = try RecapStorage.audioFiles(placement.externalRoot.appendingPathComponent(row.uid)).filter { $0.pathExtension == "opuslog" }
            for frame in try f.packets(files) where frame.arrivalUnixMilliseconds >= UInt64(start+200) && frame.arrivalUnixMilliseconds < UInt64(start+400) { XCTAssertEqual(frame.opus,CaptureSilence.packet) }
            XCTAssertGreaterThan(try f.scalar("SELECT count(*) FROM forgotten_range WHERE local_audio='removed'"),0)
        }
    }
    func testT16TenAndThirtyMinuteFilesHaveFlatPeakFootprint() throws {
        let f = try ImportFixture()
        // Generating the second WAV between samples changes the whole test
        // host's footprint. Finish both inputs before measuring either import.
        let inputs = try [10, 30].map { minutes in
            try autoreleasepool {
                (minutes, try f.source(seconds: Double(minutes * 60), name: "\(minutes).wav"))
            }
        }
        var peaks: [UInt64] = []
        for (minutes, url) in inputs {
            try autoreleasepool {
                let baseline = importFootprint()
                XCTAssertGreaterThan(baseline, 0)
                var peak = baseline
                let result = try f.convert(url, progress: { _ in peak = max(peak, importFootprint()) })
                XCTAssertEqual(result.frames, minutes * 3000 + 1)
                print("IM-E T16 \(minutes) min baseline \(baseline) peak \(peak)")
                peaks.append(peak)
            }
        }
        print("IM-E T16 phys_footprint peaks (10 min, 30 min): \(peaks)")
        XCTAssertLessThanOrEqual(abs(Int64(peaks[1])-Int64(peaks[0])),25*1024*1024,"Peak must be independent of length: \(peaks)")
    }
    func testT17RegistrationTagsAtInsertWithClosedEndAndNoLaneUpdate() throws {
        let f = try ImportFixture(), row = try f.add()
        let path = f.base.appendingPathComponent("trace.sqlite").path
        var statements: [String] = []
        let database = try RecapDatabase(path: path,onStatement: { statements.append($0) })
        let repository = try TranscriptRepository(database: database,root: f.storage.root)
        try database.queue.write { db in try db.execute(sql: "INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,state,created_at) VALUES(?,'audio','picker',0,'owner','converting',0)",arguments: [row.uid]) }
        let files = try RecapStorage.audioFiles(f.placement.externalRoot).filter { $0.pathExtension == "opuslog" }
        for file in files { try repository.register(url: file) }
        XCTAssertEqual(try database.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM segment WHERE import_id IS NOT NULL AND end_time IS NOT NULL") },files.count)
        XCTAssertTrue(statements.contains { $0.contains("INSERT OR IGNORE INTO segment(start_time,end_time,audio_path,import_id)") })
        XCTAssertFalse(statements.contains { $0.contains("UPDATE segment SET import_id") })
    }
    func testT18UnknownAndFailedFoldersRemainUnregisteredAndSteadyState() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        var listings = 0
        let storage = try RecapStorage(root: base,listAudioFiles: { listings += 1; return try RecapStorage.audioFiles($0) })
        let repo = try TranscriptRepository(storage: storage), uid = UUID().uuidString.lowercased()
        let writer = try CaptureStore(directory: storage.externalDirectory.appendingPathComponent(uid))
        try writer.append(CapturedFrame(arrivalUnixMilliseconds: 1_000_000,packetID: 0,source: .ring,opus: CaptureSilence.packet)); try writer.close()
        try storage.registerAudioFiles(in: repo); try storage.registerAudioFiles(in: repo)
        XCTAssertEqual(listings,1)
        try storage.database.queue.write { try $0.execute(sql: "INSERT INTO outside_import(uid,kind,door,recorded_at,time_source,state,created_at) VALUES(?,'audio','picker',0,'owner','failed',0)",arguments: [uid]) }
        for file in writer.segmentURLs() { try repo.register(url: file); XCTAssertFalse(repo.isRegisteredThisProcess(file)); XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
        XCTAssertEqual(try storage.database.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM segment") },0)
        XCTAssertEqual(try storage.database.queue.read { try Int.fetchOne($0,sql: "SELECT count(*) FROM transcription_skip_file") },0)
    }
    func testT19RegisteredConvertingImportIsInvisibleToCardsAndDrafts() throws {
        let f = try ImportFixture()
        let placement = f.makePlacement { stage in
            if stage == .registered {
                XCTAssertTrue(try f.repository.recapConversations().isEmpty)
                XCTAssertTrue(try f.repository.segments().isEmpty)
            }
        }
        _ = try f.add(placement: placement)
        XCTAssertTrue(try f.repository.recapConversations().isEmpty, "FIX1: even ready audio waits for transcript words")
        XCTAssertEqual(try f.repository.segments().count, 1, "The ready audio still enters transcription")
    }
    func testT20EveryCheckpointRecoversToFailedOrFullyTaggedReady() throws {
        for stage in OutsideAudioPlacement.Stage.allCases {
            let f = try ImportFixture(), placement = f.makePlacement { if $0 == stage { throw Injected.crash } }
            XCTAssertThrowsError(try f.add(placement: placement))
            _ = try f.placement.recover()
            let row = try f.placement.imports()[0]
            if [.renamed,.registered,.ready].contains(stage) {
                XCTAssertEqual(row.state,"ready"); XCTAssertGreaterThan(try f.scalar("SELECT count(*) FROM segment WHERE import_id IS NOT NULL"),0)
            } else {
                XCTAssertEqual(row.state,"failed"); XCTAssertEqual(try f.scalar("SELECT count(*) FROM segment"),0)
                XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE content_hash IS NULL"),1)
            }
        }
        let f = try ImportFixture(); _ = try f.pendingRow(); _ = try f.placement.recover()
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE state='failed' AND content_hash IS NULL"),1)
    }
    func testT21RecoverySkipsLiveConversionInSameProcess() throws {
        let f = try ImportFixture(), placement = f.makePlacement { stage in
            if stage == .converted { _ = try f.placement.recover(); XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE state='converting'"),1) }
        }
        XCTAssertEqual(try f.add(placement: placement).state,"ready")
    }
    func testT22PlacementSetsProtectionBackupFlagAndEmbargoDate() throws {
        let f = try ImportFixture(), row = try f.add(), folder = f.placement.externalRoot.appendingPathComponent(row.uid)
        for url in [folder] + (try RecapStorage.audioFiles(folder)) {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attributes[.modificationDate] as! Date).timeIntervalSince1970,f.now.timeIntervalSince1970,accuracy: 1)
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,true)
        }
    }
    func testT22PhysicalDeviceFileProtectionIsStrict() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Simulator does not expose iOS Data Protection attributes; strict import protection check requires a physical device.")
        #else
        let f = try ImportFixture(), row = try f.add(), folder = f.placement.externalRoot.appendingPathComponent(row.uid)
        for url in [folder] + (try RecapStorage.audioFiles(folder)) {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType,.completeUntilFirstUserAuthentication)
        }
        #endif
    }
    func testT23DecodedDurationWinsAndFutureDecodedEndRefusesBeforeRename() throws {
        let f = try ImportFixture(), url = try f.source(seconds: 2), original = try OutsideAudioReader.probe(f.session(url),now: f.now)
        let short = OutsideAudioProbe(duration: 0.5,bytes: original.bytes,modified: original.modified,evidence: nil)
        XCTAssertEqual(try f.add(url,probe: short).duration,2020)
        let session = f.session(url), token = ImportControl()
        XCTAssertThrowsError(try f.placement.add(session: session,probe: short,hash: "different",evidence: ImportTimeEvidence(start: f.now.addingTimeInterval(-1),source: "owner"),control: token,capacity: { 100_000_000_000 }))
        XCTAssertFalse(token.finishing)
    }
    func testT24DateCandidateOrderValidationFallthroughAndFreshCopy() {
        let now = Date(timeIntervalSince1970: 1_794_600_000), meta = now.addingTimeInterval(-1000), created = now.addingTimeInterval(-2000), modified = now.addingTimeInterval(-100)
        func candidate(_ date: Date?, _ hasTime: Bool = true, _ creation: Date? = nil, _ modification: Date? = nil) -> ImportTimeEvidence? {
            ImportTimeEvidence.candidate(metadata: date,metadataHasTime: hasTime,created: creation,modified: modification,duration: 50,now: now)
        }
        XCTAssertEqual(candidate(meta,true,created,modified)?.source,"metadata")
        for invalid in [Date(timeIntervalSince1970: -2_082_844_800),Date(timeIntervalSince1970: 0),now] { XCTAssertEqual(candidate(invalid,true,created,modified)?.source,"file_created") }
        XCTAssertEqual(candidate(meta,false,created,modified)?.source,"file_created")
        XCTAssertEqual(candidate(nil,true,nil,modified)?.start,modified.addingTimeInterval(-50))
        XCTAssertEqual(candidate(nil,true,nil,modified)?.label,"From when the file was last changed, minus its length.")
        XCTAssertNil(candidate(nil,true,created,created.addingTimeInterval(5)))
        XCTAssertNil(candidate(nil))
    }
    func testT25SpaceNamesNeededAmountAndTenHoursIsAccepted() {
        let needed = ImportTimeEvidence.neededBytes(duration: 36_000)
        XCTAssertNotNil(ImportTimeEvidence.spaceMessage(duration: 36_000,available: needed-1))
        XCTAssertTrue(ImportTimeEvidence.spaceMessage(duration: 36_000,available: 0)!.contains("GB"))
        XCTAssertNil(ImportTimeEvidence.spaceMessage(duration: 36_000,available: needed))
        XCTAssertEqual(ImportTimeEvidence.earliest,Calendar.current.date(from: DateComponents(year: 2001, month: 1, day: 1)))
    }
    func testT27DuplicateHashDisappearsAfterDelete() throws {
        let f = try ImportFixture(), url = try f.source(), hash = try f.session(url).hash(), row = try f.add(url)
        XCTAssertEqual(try f.placement.duplicate(hash: hash)?.id,row.id)
        try f.placement.delete(id: row.id); XCTAssertNil(try f.placement.duplicate(hash: hash))
    }
    func testT28ImportsNeverSplitOrJoinAnyOtherLaneInAnyOrder() {
        let chunks = [TranscriptChunk(id: 1,segmentID: 1,start: 0,end: 10,text: "one",audioPath: "",importID: 1),
                      TranscriptChunk(id: 2,segmentID: 2,start: 310,end: 320,text: "two",audioPath: "",importID: 1),
                      TranscriptChunk(id: 3,segmentID: 3,start: 0,end: 20,text: "pendant",audioPath: ""),
                      TranscriptChunk(id: 4,segmentID: 4,start: 30,end: 40,text: "other",audioPath: "",importID: 2)]
        let lanes = [RecapImportLane(id: 1,uid: "a",start: 0,duration: 320000,allSealed: false,timeKnown: true),RecapImportLane(id: 2,uid: "b",start: 30000,duration: 10000,allSealed: false,timeKnown: true)]
        for order in [chunks,Array(chunks.reversed()),[chunks[2],chunks[0],chunks[3],chunks[1]]] {
            let groups = ConversationGrouping.group(chunks: order,imports: lanes)
            XCTAssertEqual(groups.count,3); XCTAssertEqual(groups.first { $0.importID == 1 }?.lines.map(\.id),[1,2])
            XCTAssertEqual(TranscriptConversation.group(order).count,3)
        }
    }
    func testT29ImportSpanAndUIDStayStableFromEmptyToTranscribed() throws {
        let f = try ImportFixture(), row = try f.add()
        XCTAssertTrue(try f.repository.recapConversations().isEmpty, "FIX1: no Home card before words")
        let sid = try f.scalar("SELECT id FROM segment")
        try f.repository.commit(segment: sid,frameCount: 1,results: [TimedTranscript(startUnixMilliseconds: UInt64(row.start+400),endUnixMilliseconds: UInt64(row.start+800),text: "late speech",engine: "test",isFinal: true)])
        let after = try f.repository.recapConversations()[0]
        XCTAssertEqual(after.id,"import-"+row.uid)
        XCTAssertEqual(after.startMilliseconds,row.start); XCTAssertEqual(after.length,Double(row.duration)/1000)
    }
    func testT30SealedSilenceAndNoFileOpenInSnapshot() throws {
        let f = try ImportFixture(), row = try f.add()
        XCTAssertTrue(try f.repository.recapConversations().isEmpty)
        try f.storage.database.queue.write { try $0.execute(sql: "UPDATE transcription_progress SET sealed=1") }
        try FileManager.default.removeItem(at: f.placement.externalRoot.appendingPathComponent(row.uid))
        let snapshot = try f.repository.recapSnapshot()
        XCTAssertNil(snapshot.warning); XCTAssertTrue(snapshot.conversations.isEmpty)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"), 1, "Silence remains retained without a Home card")
    }
    func testT31UnsealedAncientImportNeverHoldsPendantCoverage() throws {
        let f = try ImportFixture(); _ = try f.add()
        XCTAssertNil(try f.repository.coverage())
        // FXA: NULL-path audio is unavailable. Use recoverable pendant bytes to prove
        // that an ancient import does not replace the real pendant coverage barrier.
        let bytes = try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames")))
        let length: UInt16 = try bytes.integer(at: 0)
        let packet = bytes.subdata(in: 2..<(2 + Int(length)))
        let capture = try CaptureStore(directory: f.storage.audioDirectory)
        try capture.append(.init(arrivalUnixMilliseconds: 2_000_000, packetID: 0, source: .ring, opus: packet))
        try capture.close()
        try f.repository.register(url: XCTUnwrap(capture.segmentURLs().first))
        XCTAssertEqual(try f.repository.coverage(),2_000_000)
    }
    func testT32DeleteScrubsRowsFTSRawDatabaseAndPreservesPendantAndIDReuse() throws {
        let f = try ImportFixture(), marker = "imemarkerorchidprivate"
        let pendant = try f.segment(start: f.now.addingTimeInterval(-3910).timeIntervalSince1970,end: f.now.addingTimeInterval(-3909).timeIntervalSince1970,text: "pendant kept")
        let row = try f.add(), sid = try f.scalar("SELECT id FROM segment WHERE import_id IS NOT NULL")
        try f.repository.commit(segment: sid,frameCount: 1,results: [TimedTranscript(startUnixMilliseconds: UInt64(row.start),endUnixMilliseconds: UInt64(row.start+20),text: marker,engine: "test",isFinal: true)])
        f.repository.rewriter.schedule(segmentID: sid)
        try f.placement.delete(id: row.id)
        XCTAssertTrue(try f.storage.database.search(marker).isEmpty)
        let data = try Data(contentsOf: f.storage.root.appendingPathComponent("recap.sqlite"))
        XCTAssertNil(data.range(of: Data(marker.utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.storage.root.appendingPathComponent("recap.sqlite-journal").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.placement.externalRoot.appendingPathComponent(row.uid).path))
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk WHERE segment_id=\(pendant)"),1)
        let reused = try f.segment(start: 3000,end: 3001,text: "new kept"); XCTAssertEqual(reused,sid)
        try f.repository.rewriter.drain(); XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk"),2)
    }
    func testT33DeleteRecoveryRestoresBeforeCommitAndRemovesAfterCommit() throws {
        for committed in [false,true] {
            let f = try ImportFixture(), row = try f.add()
            XCTAssertThrowsError(try f.placement.delete(id: row.id,afterRename: { if !committed { throw Injected.crash } },afterCommit: { if committed { throw Injected.crash } }))
            _ = try f.placement.recover()
            XCTAssertEqual(FileManager.default.fileExists(atPath: f.placement.externalRoot.appendingPathComponent(row.uid).path),!committed)
            XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"),committed ? 0 : 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.placement.deletingRoot.path),[])
        }
    }
    /// Catches a deleted import whose original recording lives on in the audio a restore moved
    /// aside: Delete takes the quarantined copy with it, and a delete that never commits puts the
    /// copy back where the restore left it.
    func testDeleteTakesTheImportsCopyARestoreMovedAside() throws {
        let f0 = try ImportFixture(), row0 = try f0.add()
        let copy0 = f0.placement.quarantineRoot.appendingPathComponent("0123456789abcdef/external/" + row0.uid, isDirectory: true)
        let other = f0.placement.quarantineRoot.appendingPathComponent("0123456789abcdef/live/kept.opuslog")
        try FileManager.default.createDirectory(at: copy0, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("imported before the restore".utf8).write(to: copy0.appendingPathComponent("audio.opuslog"))
        try Data("pendant audio".utf8).write(to: other)
        XCTAssertThrowsError(try f0.placement.delete(id: row0.id, afterRename: { throw Injected.crash }))
        _ = try f0.placement.recover()
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy0.appendingPathComponent("audio.opuslog").path), "a delete that never commits keeps the copy")
        try f0.placement.delete(id: row0.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy0.path))
        XCTAssertEqual(try Data(contentsOf: other), Data("pendant audio".utf8), "other moved-aside audio is never touched")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f0.placement.deletingRoot.path), [])
        // A crash after the commit: launch recovery finishes the removal.
        let f = try ImportFixture(), row = try f.add()
        let copy = f.placement.quarantineRoot.appendingPathComponent("0123456789abcdef/external/" + row.uid, isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try Data("imported before the restore".utf8).write(to: copy.appendingPathComponent("audio.opuslog"))
        XCTAssertThrowsError(try f.placement.delete(id: row.id, afterCommit: { throw Injected.crash }))
        _ = try f.placement.recover()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.placement.deletingRoot.path), [])
    }
    func testT34DeleteWaitsForSuspendedDraftAndStaleCommitSkipsMissingSegment() async throws {
        let f = try ImportFixture(), row = try f.add(), sid = try f.scalar("SELECT id FROM segment"), gate = ImportEngineGate()
        let entered = expectation(description: "engine suspended"), deleted = expectation(description: "delete completed")
        let engine = ImportSuspendedEngine(gate: gate,entered: { entered.fulfill() })
        let coordinator = TranscriptionCoordinator(repository: f.repository,now: { f.now }) { engine }
        let pass = Task { try await coordinator.catchUp() }
        await fulfillment(of: [entered],timeout: 5)
        let deletion = Task { try await coordinator.deleteImport(id: row.id); deleted.fulfill() }
        // Wait until the actor has accepted a message while ingestion is suspended.
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import"),1)
        await gate.release()
        try await pass.value; try await deletion.value
        await fulfillment(of: [deleted],timeout: 5)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_chunk"),0)
        XCTAssertThrowsError(try f.repository.commit(segment: sid,frameCount: 1,results: [])) { error in
            guard case TranscriptRepository.WriteError.missingSegment = error else { return XCTFail("\(error)") }
        }
    }
    @MainActor func testT34PlaybackCancellationReleasesReadBeforeDelete() async throws {
        let f = try ImportFixture(), row = try f.add(), sid = try f.scalar("SELECT id FROM segment")
        let entered = expectation(description: "decoder holds local lease"), releaseGate = DispatchSemaphore(value: 0)
        let playback = TranscriptPlayback(); playback.repository = f.repository
        var first = true
        playback.onDecodeFrame = { if first { first = false; entered.fulfill(); releaseGate.wait() } }
        let path = try await f.storage.database.queue.read { try String.fetchOne($0,sql: "SELECT audio_path FROM segment WHERE id=?",arguments: [sid])! }
        let chunk = TranscriptChunk(id: 1,segmentID: sid,start: Double(row.start)/1000,end: Double(row.start)/1000+1,text: "fixture",audioPath: path,importID: row.id)
        let playing = Task { try await playback.play(chunk) }
        await fulfillment(of: [entered],timeout: 5)
        var didStop = false
        let stopping = Task { await playback.stopAndWait(); didStop = true }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(didStop,"Delete must wait while the decoder owns a local read hold")
        releaseGate.signal(); await stopping.value; _ = try? await playing.value
        XCTAssertTrue(didStop)
        try f.placement.delete(id: row.id)
        try f.repository.rewriter.drain()
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM segment"),0)
    }
    func testT35EveryTableIsHandledOrHasAReasonAndJournalsAndClockTick() throws {
        let f = try ImportFixture()
        // IM3: Delete now removes the import's conversation, its jobs' inputs, summary and links, and refuses
        // (fails closed) while any other derived row exists, until IM6 replaces it.
        let handled: Set<String> = ["outside_import","segment","bookmark","transcript_chunk","transcript_fts","transcript_fts_data","transcript_fts_idx","transcript_fts_docsize","transcript_fts_config","transcript_run","transcription_progress","transcription_upgrade_request","transcription_checkpoint","transcript_change","forgotten_range","transcription_skip_file","connection_event","owner_action","forget_clock",
            "conversation","job","job_input","summary","conversation_person","conversation_thread",
            "speaker_turn","diarization_progress",  // DZ1: cascade with their segment
            "cloud_offline_retry"]  // LCL2: cascades with its segment; imports never fall back from Cloud
        let refuses = "IM3's Delete refuses while derived rows exist (fails closed until IM6)"
        let reasons: [String:String] = [
            "claude_feed_application":"Claude delivery receipt; its import foreign key clears on deletion and the receipt prevents replay from recreating the addition",
            "claude_feed_cursor":"account-scoped delivery cursor; no import content","mic1_sleep_span":"pendant arrival-clock gaps only; no words or import content",
            "capture_progress":"pendant transport cursor only","pendant_backlog":"pendant sync marker only; imports never hold close","capture_overflow":"pendant transport dropped counts only","capture_pause":"pendant pause times only; no words; imports are never paused","rule_processing_interval":"rule processing intervals; no words","grdb_migrations":"schema only","sqlite_sequence":"non-reused ids","stt_engine":"engine catalog",
            "boundary_place_observation":"phone sensor context only; imports do not ingest location evidence",
            "routine_filed":"ROUT5: which filing routine ran on a conversation; cascades with it",
            "pet_mention":"PRF3: pet names the profile job heard; imports get a job like any recap, and a row cascades with its conversation",
            "pet_dismissed":"PRF3: names the owner said are not pets; no import content",
            "rollup_touch":"SCAN1: day and week keys the rollup scan should look at again; no words or import content",
            "footnote_link":"Footnote voices: which person a voice named in Footnote belongs to; no import content, cascades with its person, and person refuses",
            "boundary_observation":"pendant minute labels and counts only; no words; imports are never observed",
            "speaker_hold":"SPK4: job generation and a time only; imports are never held for speaker labels",
            "speaker_hold_job_span":"SPK5: a job id and the span it was queued with only; never written for an import conversation",
            "server_processing":"cloud stage 1: Recap server state per segment; imports are never uploaded, and a row cascades with its segment",
            "hosted_audio_copy":"hosted audio upload ledger for audio segments only; imports are never uploaded, so no import row is written",
            "hosted_audio_forget":"hosted audio forget ledger for uploaded audio only; its triggers read only segments listed in hosted_audio_copy",
            "server_forget_outbox":"cloud stage 1: forgets owed to the Recap server; import ranges are never copied (imports never go up)",
            "server_library":"cloud stage 1: one library id for the voiceprint sync; no import content",
            "server_first_recap_handoff":"first-recap live request reservations and digests; a missing conversation invalidates the handoff",
            "server_first_recap_cancellation":"remote cancellation IDs and expiry only; no import content",
            "server_first_recap_batch":"first-recap batch reservations and digests; invalidated batch members go through server reconciliation",
            "routine_server_recap_commit":"first-recap time for routine delivery; cascades with its conversation",
            "audio_offload":"AUDKEEP1: where a recording that left this iPhone was; imports never leave, and a row cascades with its segment",
            "rule":"owner-authored recording policy; imports neither create nor change rules",
            "rule_store_state":"rule defaults migration bookkeeping only; no import content",
            "calendar_event":"CALB1: the device calendar's kept events (times, titles, attendee names); imports are never matched to the calendar",
            "calendar_all_day":"CALU2: the device calendar's all-day entries (titles and days); imports are never given calendar context",
            "place":"imports never get a place","place_fix":"pendant location only","place_visit":"pendant location only","conversation_join":"P2 pendant lane only","conversation_separation":"P2 pendant lane only","conversation_adjustment":"CS1 pendant-only boundary/classification ledger; imports cannot create entries",
            "batch_submission":"P5 schema only; no import uploads","batch_member":"P9 batch membership; job and attempt ids only, no words","batch_duplicate":"P9 duplicate batch ids to cancel; no words","batch_duplicate_line":"P9 duplicate batch charges; tokens and cost only, no words","topic_summary_attempt":"topic summary cost and tokens only","template_result_attempt":"TPL2 template result cost and tokens only","profile_learning_job":"PRF1 profile job queue; revision and attempt bookkeeping only, no words; cascades with its conversation","template_result":"TPL2 written results; cascade with their conversation",
            "recap_link":"CTX2 link cards found for a recap; cascade with their conversation","recap_link_state":"CTX2 link search bookkeeping; cascades with its conversation",
            "voice_fill":"VF1 gist and item text templates; cascade with their conversation and item, and a deleted summary takes its gist row",
            "profile_fact":"PRF1 details belong to a person, not an import; a learned detail goes when its last sentence goes, and person refuses",
            "profile_fact_evidence":"PRF1 cited sentences; cascade with their conversation","profile_learning_run":"PRF1 applied-revision marks; cascade with their conversation",
            "profile_owner_rule":"PRF1 the owner's remove/stop-learning/move rules for a person; no import content","person_photo":"PPH1 the owner's photo for a person or pet; no import content, cascades with its person, and person refuses","recap_version":"RV1 kept recap versions; cascade with their conversation","transcription_attempt":"cloud transcription response ids, cost and tokens only; no audio or transcript text","job_attempt":"cost and tokens only","run":refuses,"person":refuses,"thread":refuses,"item":refuses,"item_source":refuses,"rollup_input":refuses,"item_input":"a restored item's own provenance (R140); cascades with its item, and item refuses","handoff":refuses,"handoff_source":refuses,
            "snapshot_a7":"snapshot sequences, sizes and server lock evidence only; no import content or segment foreign key",
            "change_seq":"snapshot change counter; no import content","setting":"account configuration; no import content","profile":"profile config, no import data","archive_object":"A2 schema only; no import data until A3 uploads","archive_delete":"A2 schema only; no import data until A3 uploads",
            "ask_action":"phone proposals and status belong to Ask exchanges; no import foreign key",
            "improve_run":"Improve progress and cancellation times only; no words","improve_member":"run and generation ids only; no words",
            "ask_thread":refuses,"ask_exchange":refuses,"ask_attachment":"owner-supplied files; cascades with its exchange","ask_exchange_input":"segment_id column, written by F2","ask_attempt":"Ask spend ledger; tokens and cost only",
            "ask_exchange_source":refuses,"made_item_source":refuses,
            "made_item":refuses,"made_item_input":"segment_id column, written by F2","made_purge":"directory paths under made/ and tmp/made-share/ only",
            "voice_profile":"one per person, not per import; its samples from an import cascade with their turns","voice_sample":"cascades with its turn, which cascades with its segment","voice_rejection":"cascades with its turn, which cascades with its segment",
            "collection":"owner-made names; no copied import content","collection_item":"membership cascades with its conversation",
            "color_tag_name":"ORG2 the owner's names for the seven colors; no import content","conversation_color":"ORG2 color tags cascade with their conversation","collection_color":"ORG2 a folder's color cascades with its folder; no import content",
            "transcript_correction":"COR1 owner corrections; deleted with their chunk (trigger) and their conversation, and Delete blanks the journal's copies",
            "entity_block":"PT1a: names the owner deleted; no import content","recap_template":"TPL-A: owner-authored outlines; an import conversation keeps only a frozen copy on its own row","topic_membership":"PT1a: the owner's topic moves; cascades with its conversation"]
        let tables = try f.storage.database.queue.read { try String.fetchAll($0,sql: "SELECT name FROM sqlite_master WHERE type='table'") }
        XCTAssertEqual(Set(tables).subtracting(handled).subtracting(reasons.keys),[])
        XCTAssertTrue(reasons.values.allSatisfy { !$0.isEmpty })
        let row = try f.add(); XCTAssertEqual(try f.scalar("SELECT count(*) FROM owner_action WHERE kind='import'"),1)
        // The durable upgrade request follows its segment through the real import deletion path.
        try f.storage.database.queue.write { db in
            try db.execute(sql: "INSERT INTO transcription_upgrade_request(segment_id,requested_at) SELECT id,1 FROM segment WHERE import_id=?", arguments: [row.id])
            try db.execute(sql: "INSERT INTO transcription_checkpoint(segment_id,identity,frames,body) SELECT id,'fixture',1,? FROM segment WHERE import_id=?",arguments: [Data("staged transcript".utf8),row.id])
        }
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcription_upgrade_request"),1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcription_checkpoint"),1)
        let clock = try f.scalar("SELECT value FROM forget_clock")
        try f.placement.delete(id: row.id)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcription_upgrade_request"),0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcription_checkpoint"),0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM owner_action WHERE kind='forget'"),1)
        XCTAssertEqual(try f.scalar("SELECT value FROM forget_clock"),clock+1)
        let json = try f.storage.database.queue.read { try String.fetchOne($0,sql: "SELECT payload FROM owner_action WHERE kind='forget'")! }
        XCTAssertTrue(json.contains("segment_uid")); XCTAssertTrue(json.contains("start_time")); XCTAssertTrue(json.contains("end_time"))
    }
    func testT36PickPlaceDeleteMakesZeroNetworkRequests() throws {
        ImportURLProtocol.requests = 0
        URLProtocol.registerClass(ImportURLProtocol.self); defer { URLProtocol.unregisterClass(ImportURLProtocol.self) }
        let f = try ImportFixture(), row = try f.add(); try f.placement.delete(id: row.id)
        XCTAssertEqual(ImportURLProtocol.requests,0)
    }
    func testT37SourceFilenameNeverEntersRowsDatabaseOrEvents() throws {
        let f = try ImportFixture(), marker = "sourceprivategoldenmarker", row = try f.add(f.source(name: marker+".wav"))
        _ = row
        let bytes = try Data(contentsOf: f.storage.root.appendingPathComponent("recap.sqlite"))
        XCTAssertNil(bytes.range(of: Data(marker.utf8)))
        let events = try f.storage.database.queue.read { try String.fetchAll($0,sql: "SELECT detail FROM connection_event") }
        XCTAssertFalse(events.joined().contains(marker))
    }
    func testT38ScopeBalancesAllOutcomesAndThreeReadsAreCoordinated() throws {
        let f = try ImportFixture(), url = try f.source()
        for outcome in ["success","error","cancel"] {
            var starts = 0, stops = 0, reads = 0
            let access = OutsideFileAccess(start: { _ in starts += 1; return true },stop: { _ in stops += 1 },coordinate: { _,body in reads += 1; try body() })
            let session = access.session(url), probe = try OutsideAudioReader.probe(session,now: f.now), hash = try session.hash(), token = ImportControl()
            if outcome == "cancel" { token.cancel() }
            if outcome == "error" { try Data("changed".utf8).write(to: url) }
            do { let row = try f.placement.add(session: session,probe: probe,hash: hash,evidence: ImportTimeEvidence(start: f.now.addingTimeInterval(-4000),source: "owner"),control: token,capacity: { 100_000_000_000 }); try f.placement.delete(id: row.id) }
            catch { session.close() }
            XCTAssertEqual(starts,1); XCTAssertEqual(stops,1)
            if outcome == "success" { XCTAssertEqual(reads,3) }
            if outcome == "error" { _ = try f.source() }
        }
    }
    /// IM3: the builder now builds both lanes from a mixed outbox: one pendant conversation of its own
    /// line, one import conversation from `outside_import`, and the outbox is emptied.
    func testT41BuilderConsumesMixedOutboxAndBuildsBothLanes() throws {
        let f = try ImportFixture(), row = try f.add(), sid = try f.scalar("SELECT id FROM segment")
        try f.repository.commit(segment: sid,frameCount: 1,results: [TimedTranscript(startUnixMilliseconds: UInt64(row.start),endUnixMilliseconds: UInt64(row.start+20),text: "import words",engine: "test",isFinal: true)])
        let pendant = try f.segment(start: Double(row.start)/1000,end: Double(row.start)/1000+1,text: "pendant")
        try f.storage.database.queue.write { try $0.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) VALUES(?,'added',?,?,0)",arguments: [pendant,row.start,row.start+1000]) }
        let builder = ConversationBuilder(store: ProcessingStore(database: f.storage.database),coverage: { _ in nil },now: { Int64(f.now.timeIntervalSince1970*1000) })
        XCTAssertEqual(try builder.drain(),2)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation"),2)
        XCTAssertEqual(try f.scalar("SELECT end_time-start_time FROM conversation WHERE import_id IS NULL"),1000)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE import_id=\(row.id)"),1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_change"),0)
    }
    /// FIX1: the retained import lane stays stable across drains; Home shows it only after words arrive.
    func testT42ReadyImportRemainsOneRecapBeforeAndAfterTheLaneDrainAndWords() throws {
        let f = try ImportFixture(), row = try f.add(), builder = ConversationBuilder(store: ProcessingStore(database: f.storage.database, now: { Int64(f.now.timeIntervalSince1970*1000) }),coverage: { _ in nil },now: { Int64(f.now.timeIntervalSince1970*1000) })
        XCTAssertTrue(try f.repository.recapConversations().isEmpty, "FIX1: pending import is progress until words arrive")
        _ = try builder.drain(); XCTAssertTrue(try f.repository.recapConversations().isEmpty, "FIX1: pending import is progress until words arrive")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE import_id=\(row.id)"),1)
        let sid = try f.scalar("SELECT id FROM segment")
        try f.repository.commit(segment: sid,frameCount: 1,results: [TimedTranscript(startUnixMilliseconds: UInt64(row.start),endUnixMilliseconds: UInt64(row.start+20),text: "import text",engine: "test",isFinal: true)])
        _ = try builder.drain()
        let groups = try f.repository.recapConversations(); XCTAssertEqual(groups.count,1); XCTAssertEqual(groups[0].id,"import-"+row.uid); XCTAssertEqual(groups[0].lines[0].text,"import text")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation"),1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM conversation WHERE import_id=\(row.id)"),1)
    }
    /// REVIEW-HOME: an imported recording's card and recap page take its own recap's title and gist once
    /// extraction writes them (Search already did); before that, and for a blank title, the first sentence.
    func testImportCardShowsItsRecapTitleOnceWritten() throws {
        let f = try ImportFixture(), row = try f.add(), builder = ConversationBuilder(store: ProcessingStore(database: f.storage.database, now: { Int64(f.now.timeIntervalSince1970*1000) }),coverage: { _ in nil },now: { Int64(f.now.timeIntervalSince1970*1000) })
        let sid = try f.scalar("SELECT id FROM segment")
        try f.repository.commit(segment: sid,frameCount: 1,results: [TimedTranscript(startUnixMilliseconds: UInt64(row.start),endUnixMilliseconds: UInt64(row.start+20),text: "So we were saying. More words",engine: "test",isFinal: true)])
        _ = try builder.drain()
        XCTAssertEqual(try XCTUnwrap(f.repository.recapConversations().first).title, "Writing recap…")
        let conversation = try f.scalar("SELECT id FROM conversation WHERE import_id=\(row.id)")
        func summarize(_ body: String) throws {
            try f.storage.database.queue.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract',?,0,'xai','fixture',1,1,'cloud',1)", arguments: [String(conversation)])
                try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,?,0,1) ON CONFLICT(scope,scope_key) DO UPDATE SET body=excluded.body", arguments: [String(conversation), body])
            }
        }
        try summarize(#"{"title":"Budget review with Sam","gist":"The budget holds."}"#)
        var card = try XCTUnwrap(f.repository.recapConversations().first)
        XCTAssertEqual(card.title, "Budget review with Sam"); XCTAssertEqual(card.preview, "The budget holds.")
        try summarize(#"{"title":"","gist":""}"#)
        card = try XCTUnwrap(f.repository.recapConversations().first)
        XCTAssertEqual(card.title, "Writing recap…"); XCTAssertEqual(card.preview, "")
    }
    @MainActor func testT43OptionalAndClearedTimeKeepAddEnabledAndPersistUnknownPlacement() throws {
        let f = try ImportFixture(), row = try f.add(timeKnown: false)
        XCTAssertFalse(row.timeKnown); XCTAssertEqual(row.start,Int64(f.now.timeIntervalSince1970*1000)-1000)
        XCTAssertEqual(try f.storage.database.queue.read { try String.fetchOne($0,sql: "SELECT time_source FROM outside_import") },"now")
        XCTAssertTrue(try f.repository.recapConversations().isEmpty)
        let sid = try f.scalar("SELECT id FROM segment")
        try f.repository.commit(segment: sid, frameCount: 1, results: [TimedTranscript(startUnixMilliseconds: UInt64(row.start), endUnixMilliseconds: UInt64(row.start + 20), text: "Imported words", engine: "test", isFinal: true)])
        let card = try XCTUnwrap(f.repository.recapConversations().first)
        XCTAssertEqual(card.timeLabel,"Time unknown"); XCTAssertEqual(card.title,"Writing recap…")
        for state in ["check-nodate","check-time-cleared"] { XCTAssertTrue(ImportsModel.fixture(state).canAdd) }
        let found = ImportsModel.fixture("check-found"); found.clearTime(); XCTAssertTrue(found.canAdd); XCTAssertNil(found.evidence)
    }
    func testFix1UnknownTimeAllowsDecodeOverrunAndFractionalAddClock() throws {
        for duration in [10.0000625, 0.5] {
            let f = try ImportFixture(); f.now = f.now.addingTimeInterval(0.0007)
            let url = try f.source(seconds: 10.0000625), original = try OutsideAudioReader.probe(f.session(url), now: f.now)
            let probe = OutsideAudioProbe(duration: duration, bytes: original.bytes, modified: original.modified, evidence: nil)
            let row = try f.add(url, timeKnown: false, probe: probe)
            XCTAssertEqual(row.state, "ready"); XCTAssertFalse(row.timeKnown)
            XCTAssertEqual(row.duration, 10_040)
            XCTAssertEqual(row.start, Int64(((f.now.timeIntervalSince1970-duration)*1000).rounded()))
        }
    }
    func testFix1FloorIsLocalMidnightOnBothSidesOfUTC() {
        for zone in ["America/Los_Angeles", "Asia/Tokyo"] {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: zone)!
            let floor = ImportTimeEvidence.floor(calendar: calendar)
            let parts = calendar.dateComponents([.year,.month,.day,.hour,.minute], from: floor)
            XCTAssertEqual(parts.year, 2001); XCTAssertEqual(parts.month, 1); XCTAssertEqual(parts.day, 1)
            XCTAssertEqual(parts.hour, 0); XCTAssertEqual(parts.minute, 0)
        }
    }
    func testFix1ShortDateHeadingsUseLocalDayAndOmitCurrentYear() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 14, minute: 10))!
        let now = calendar.date(byAdding: .day, value: 8, to: date)!, locale = Locale(identifier: "en_US")
        XCTAssertEqual(ImportDateText.heading(date, now: now, calendar: calendar, locale: locale).replacingOccurrences(of: "\u{202f}", with: " "), "Nov 3, 2:10 PM")
        XCTAssertEqual(ImportDateText.heading(now, now: now, calendar: calendar, locale: locale).replacingOccurrences(of: "\u{202f}", with: " "), "Today, 2:10 PM")
        XCTAssertEqual(ImportDateText.day(now.addingTimeInterval(-86400), now: now, calendar: calendar, locale: locale), "Yesterday")
        XCTAssertTrue(ImportDateText.day(calendar.date(byAdding: .year, value: -1, to: date)!, now: now, calendar: calendar, locale: locale).contains("2025"))
    }
    @MainActor func testPickerOpeningChoosesTheShownTimeAndClearTimeReturnsToUnknown() {
        // With no date, the date and time the picker shows on opening are already the chosen ones.
        for state in ["check-no-date", "check-time-cleared"] {
            let model = ImportsModel.fixture(state)
            XCTAssertNil(model.evidence)
            model.togglePicker()
            XCTAssertTrue(model.pickerOpen)
            let chosen = model.evidence
            XCTAssertEqual(chosen?.source, "owner")
            XCTAssertEqual(chosen?.start, model.pickerDraft)
            model.togglePicker(); XCTAssertFalse(model.pickerOpen); XCTAssertEqual(model.evidence, chosen)
            model.togglePicker(); XCTAssertEqual(model.evidence?.start, chosen?.start)
            model.clearTime()
            XCTAssertNil(model.evidence); XCTAssertFalse(model.pickerOpen); XCTAssertTrue(model.canAdd)
        }
        // A date found in the file stays as found when the picker opens.
        let found = ImportsModel.fixture("check-found"), original = found.evidence
        XCTAssertNotNil(original)
        found.togglePicker()
        XCTAssertTrue(found.pickerOpen)
        XCTAssertEqual(found.evidence, original)
        XCTAssertEqual(found.pickerDraft, original?.start)
        found.clearTime(); XCTAssertNil(found.evidence); XCTAssertTrue(found.canAdd)
    }
    func testFix1ImportReplacementOutboxLeavesClosedPendantRevisionAndSummaryUntouched() throws {
        let f = try ImportFixture(), store = ProcessingStore(database: f.storage.database)
        let sid = try f.segment(start: 1000, end: 1060, text: "pendant words")
        try f.storage.database.queue.write { try $0.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,created_at) VALUES(?,'added',1000000,1060000,0)", arguments: [sid]) }
        let builder = ConversationBuilder(store: store, coverage: { _ in nil }, now: { 9_000_000_000 })
        _ = try builder.drain()
        let before = try store.conversations()
        let jobs = try f.scalar("SELECT count(*) FROM job")
        try f.storage.database.queue.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO run(id,kind,target,input_rev,provider,model,prompt_version,schema_version,origin,finished_at) VALUES(1,'extract','x',0,'xai','fixture',1,1,'cloud',1)")
            try db.execute(sql: "INSERT INTO summary(scope,scope_key,body,input_rev,run_id) VALUES('conversation',?,'{}',0,1)", arguments: [String(before[0].id)])
        }
        let (iid, _) = try f.pendingRow(state: "ready")
        let imported = try f.segment(iid, start: 1000, end: 1060)
        try f.storage.database.queue.write { try $0.execute(sql: "INSERT INTO transcript_change(segment_id,kind,start_time,end_time,words_changed,created_at) VALUES(?,'replaced',1000000,1060000,1,0)", arguments: [imported]) }
        XCTAssertEqual(try builder.drain(), 1)
        // IM3: only the pendant lane is compared; the drain also built the import's own conversation.
        XCTAssertEqual(try store.conversations().filter { $0.importID == nil }, before)
        let lane = try store.conversations().filter { $0.importID == iid }
        XCTAssertEqual(lane.count, 1); XCTAssertEqual(lane.first?.state, "open", "an unsealed audio import stays open")
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job WHERE target='\(lane.first?.id ?? -1)'"), 0)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM summary"), 1)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM job"), jobs)
        XCTAssertEqual(try f.scalar("SELECT count(*) FROM transcript_change"), 0)
    }
    @MainActor private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 { if condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("Import operation did not reach expected state within 5 seconds")
    }
    @MainActor func testFix1SystemErrorsNeverExposeSourceNamesFromProbeHashOrAdd() async throws {
        let marker = "PRIVATE_SOURCE_MARKER"
        for read in [1, 2, 3] {
            let f = try ImportFixture(), url = try f.source(name: marker + ".wav")
            var count = 0
            let access = OutsideFileAccess(start: { _ in true }, stop: { _ in }, coordinate: { _, body in
                count += 1
                if count == read { throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError, userInfo: [NSFilePathErrorKey: url.path]) }
                try body()
            })
            let model = ImportsModel(placement: f.placement, fileAccess: access); model.ready = true
            model.pick(url)
            if read == 3 {
                try await waitFor { model.canAdd }
                model.clearTime(); model.add()
            }
            try await waitFor { model.screen == .failed }
            XCTAssertFalse(model.failure.contains(marker))
            XCTAssertEqual(model.failure, "Recap couldn't open that file. Nothing was added.")
            XCTAssertFalse(model.failure.contains(url.path))
        }
        XCTAssertEqual(OutsideImportError.failureText(NSError(domain: "AVFoundation", code: -1, userInfo: [NSLocalizedDescriptionKey: marker])), "Recap couldn't open that file. Nothing was added.")
        XCTAssertEqual(OutsideImportError.failureText(OutsideImportError.changed), "Recap couldn't open that file. Nothing was added.")
    }
    @MainActor func testFix1DismissDuringHashCannotPublishStaleDuplicate() async throws {
        let f = try ImportFixture(), url = try f.source(), row = try f.add(url)
        let entered = expectation(description: "hash entered"), released = DispatchSemaphore(value: 0)
        var reads = 0
        let access = OutsideFileAccess(start: { _ in true }, stop: { _ in }, coordinate: { _, body in
            reads += 1
            if reads == 2 { entered.fulfill(); _ = released.wait(timeout: .now()+5) }
            try body()
        })
        let model = ImportsModel(placement: f.placement, fileAccess: access); model.ready = true
        model.pick(url); await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(model.screen, .check)
        model.close(); released.signal()
        let other = try f.source(name: "second.wav", frequency: 880)
        model.pick(other); try await waitFor { model.canAdd }
        XCTAssertNil(model.duplicate); XCTAssertFalse(model.showDuplicate); XCTAssertEqual(model.screen, .check)
        model.close(); XCTAssertNil(model.screen)
        XCTAssertEqual(try f.placement.imports().first?.id, row.id)
    }
    @MainActor func testR150CancelConvertedImportKeepsAudioAndShowsAdded() async throws {
        let f = try ImportFixture(), url = try f.source()
        let entered = expectation(description: "conversion entered"), released = DispatchSemaphore(value: 0)
        let placement = f.makePlacement { stage in
            if stage == .converted { entered.fulfill(); _ = released.wait(timeout: .now()+5) }
        }
        let model = ImportsModel(placement: placement, fileAccess: OutsideFileAccess(start: { _ in true }, stop: { _ in }, coordinate: { _, body in try body() }))
        model.ready = true; model.pick(url); try await waitFor { model.canAdd }; model.clearTime(); model.add()
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertTrue(model.adding)
        model.close(); XCTAssertEqual(model.screen, .progress) // A presentation closing cannot orphan conversion.
        model.cancel(); released.signal()
        try await waitFor { model.screen == .added && model.rows.first?.state == "ready" }
        XCTAssertGreaterThan(try f.scalar("SELECT count(*) FROM segment"), 0)
    }
    @MainActor func testFix1LoadingAndDeletingHaveSeparateErrorsAndProgressFixtureMatchesList() async throws {
        let owner = TranscriptsModel(), model = owner.importsModel
        XCTAssertNil(model.loadError)
        await model.load(); XCTAssertEqual(model.loadError, "Recordings couldn't be loaded.")
        model.screen = .progress; model.doneMilliseconds = 1000
        XCTAssertTrue(owner.importsModel === model); XCTAssertEqual(owner.importsModel.screen, .progress)
        XCTAssertEqual(owner.importsModel.doneMilliseconds, 1000)
        model.askDelete(ImportsModel.fixture("imports").rows[0]); model.delete()
        XCTAssertNil(model.loadError)
        try await waitFor { model.screen == .deleteFailed }
        XCTAssertEqual(model.failure, "This import couldn’t be deleted.")
        for state in ["progress", "finishing"] {
            let fixture = ImportsModel.fixture(state)
            XCTAssertEqual(fixture.rows.map(\.id), [4, 1, 3])
            XCTAssertEqual(fixture.rows.map(\.state), ["converting", "ready", "failed"])
            XCTAssertEqual(fixture.rows[1].duration, 1_080_000)
            XCTAssertTrue(fixture.rows[1].timeKnown)
            XCTAssertNil(fixture.loadError); XCTAssertFalse(fixture.canAdd)
        }
    }

    func testFix2DownloadAndMissingErrorsUseTheirApprovedCopy() {
        let marker = "PRIVATE_SOURCE_MARKER"
        let details = [NSLocalizedDescriptionKey: marker, NSFilePathErrorKey: "/private/" + marker]
        for code in [NSUbiquitousFileUnavailableError, NSUbiquitousFileNotUploadedDueToQuotaError, NSUbiquitousFileUbiquityServerNotAvailable] {
            let download = NSError(domain: NSCocoaErrorDomain, code: code, userInfo: details)
            let coordinated = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [NSUnderlyingErrorKey: download])
            for error in [download, coordinated] {
                guard case .unavailable = OutsideImportError.failureReason(error) else { return XCTFail("Download failures must be unavailable") }
                XCTAssertEqual(OutsideImportError.failureText(error), "This file isn't on this iPhone yet. Nothing was added.")
            }
        }
        for code in [NSFileNoSuchFileError, NSFileReadNoSuchFileError] {
            let missing = NSError(domain: NSCocoaErrorDomain, code: code, userInfo: details)
            let coordinated = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [NSUnderlyingErrorKey: missing])
            for error in [missing, coordinated] {
                guard case .changed = OutsideImportError.failureReason(error) else { return XCTFail("Missing files must be changed") }
                XCTAssertEqual(OutsideImportError.failureText(error), "Recap couldn't open that file. Nothing was added.")
            }
        }
        XCTAssertEqual(OutsideImportError.failureText(NSError(domain: "OtherDomain", code: NSUbiquitousFileUnavailableError, userInfo: details)), "Recap couldn't open that file. Nothing was added.")
    }

    @MainActor func testFix2CloseReleasesCheckedFileAndClearsFinishedFlows() async throws {
        let f = try ImportFixture(), url = try f.source()
        var stops = 0
        let access = OutsideFileAccess(start: { _ in true }, stop: { _ in stops += 1 }, coordinate: { _, body in try body() })
        let model = ImportsModel(placement: f.placement, fileAccess: access); model.ready = true
        model.pick(url); try await waitFor { model.canAdd }
        XCTAssertEqual(model.screen, .check); XCTAssertEqual(stops, 0)
        model.close()
        XCTAssertNil(model.screen); XCTAssertEqual(stops, 1)
        model.close(); XCTAssertEqual(stops, 1)
        for screen in [ImportsModel.Screen.added, .failed, .delete, .deleteFailed] {
            model.screen = screen; model.close(); XCTAssertNil(model.screen)
        }
        // Closing during "Getting the file" releases the file and the stale pick never brings Check back.
        model.pick(url); XCTAssertEqual(model.screen, .getting)
        model.close(); XCTAssertNil(model.screen)
        try await waitFor { stops == 2 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(model.screen); XCTAssertNil(model.probe); XCTAssertEqual(stops, 2)
    }

    private func incomingSource(_ f: ImportFixture, name: String = "PRIVATE_HANDOFF.wav") throws -> URL {
        let inbox = f.base.appendingPathComponent("Documents/Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let source = try f.source(name: name), destination = inbox.appendingPathComponent(name)
        try FileManager.default.moveItem(at: source, to: destination)
        return destination
    }
    private func incomingFiles(_ f: ImportFixture) throws -> [String] {
        let root = f.temporary.appendingPathComponent("incoming")
        return (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    }
    @MainActor func testIM8RoutingIgnoresLinksAndSampleAndRefusesExternalCopy() async throws {
        let f = try ImportFixture(), model = ImportsModel(placement: f.placement)
        let stage = ImportStaging(container: f.base), router = ImportURLRouter(staging: stage, model: { model }, sample: { false })
        for url in [URL(string: "https://example.org/recording.wav")!, URL(string: "recap://imports")!] {
            XCTAssertFalse(router.open(url)); XCTAssertNil(model.screen); XCTAssertEqual(router.request, 0)
        }
        let external = try ImportFixture(), source = try external.source(name: "PRIVATE_EXTERNAL.wav")
        XCTAssertTrue(router.open(source, openInPlace: false))
        XCTAssertEqual(model.screen, .failed)
        XCTAssertEqual(model.failure, "Recap couldn't open that file. Nothing was added.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path)); XCTAssertEqual(try incomingFiles(f), [])
        let sample = ImportURLRouter(staging: stage, model: { model }, sample: { true })
        let own = try incomingSource(f)
        XCTAssertFalse(sample.open(own, openInPlace: false)); XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
        XCTAssertEqual(sample.request, 0)
    }
    @MainActor func testIM8OwnedCopyCommitCancelAndFailureCleanGeneratedStage() async throws {
        for outcome in ["commit", "cancel", "failure"] {
            let f = try ImportFixture(), source = try incomingSource(f)
            if outcome == "failure" { try Data("invalid media".utf8).write(to: source) }
            let model = ImportsModel(placement: f.placement); model.ready = true
            let router = ImportURLRouter(staging: ImportStaging(container: f.base), model: { model }, sample: { false })
            XCTAssertTrue(router.open(source, openInPlace: false)); XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
            if outcome == "failure" {
                try await waitFor { model.screen == .failed }
            } else {
                try await waitFor { model.canAdd }
                XCTAssertEqual(model.screen, .check)
                let directories = try incomingFiles(f); XCTAssertEqual(directories.count, 1)
                let directory = f.temporary.appendingPathComponent("incoming").appendingPathComponent(try XCTUnwrap(directories.first))
                XCTAssertNotNil(UUID(uuidString: directory.lastPathComponent))
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["recording.wav"])
                XCTAssertTrue(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
                if outcome == "commit" {
                    model.clearTime(); model.add(); try await waitFor { model.screen == .added || model.screen == .failed }
                    XCTAssertEqual(model.screen, .added)
                    XCTAssertEqual(try f.scalar("SELECT count(*) FROM outside_import WHERE state='ready' AND door='open_in'"), 1)
                    XCTAssertGreaterThan(try f.scalar("SELECT count(*) FROM segment"), 0)
                } else { model.cancel(); XCTAssertNil(model.screen) }
            }
            XCTAssertEqual(try incomingFiles(f), [])
            XCTAssertFalse(model.failure.contains("PRIVATE_HANDOFF"))
        }
    }
    @MainActor func testIM8UnknownInboxStagesWhileInPlaceOriginalSurvivesAndDeduplicates() async throws {
        let f = try ImportFixture(), model = ImportsModel(placement: f.placement); model.ready = true
        let router = ImportURLRouter(staging: ImportStaging(container: f.base), model: { model }, sample: { false })
        let source = try incomingSource(f)
        router.open(source) // SwiftUI has no openInPlace metadata; own Inbox is an owned copy.
        router.open(source, openInPlace: false) // The same scene/SwiftUI delivery must not replace it.
        XCTAssertEqual(router.request, 1)
        try await waitFor { model.canAdd }; XCTAssertEqual(try incomingFiles(f).count, 1)
        model.close(); XCTAssertEqual(try incomingFiles(f), [])
        let external = try ImportFixture(), original = try external.source()
        router.open(original, openInPlace: true); try await waitFor { model.canAdd }; model.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path)); XCTAssertEqual(try incomingFiles(f), [])
    }
    @MainActor func testIM8BusyHandoffPreservesRealConversionAndReleasesIncomingCopy() async throws {
        let f = try ImportFixture(), source = try incomingSource(f, name: "first.wav")
        let entered = expectation(description: "real conversion reached checkpoint"), released = DispatchSemaphore(value: 0)
        let placement = f.makePlacement { stage in
            if stage == .converted { entered.fulfill(); _ = released.wait(timeout: .now()+5) }
        }
        let model = ImportsModel(placement: placement); model.ready = true
        let router = ImportURLRouter(staging: ImportStaging(container: f.base), model: { model }, sample: { false })
        router.open(source, openInPlace: false); try await waitFor { model.canAdd }; model.clearTime(); model.add()
        await fulfillment(of: [entered], timeout: 5)
        let before = model.probe, second = try incomingSource(f, name: "second.wav")
        router.open(second, openInPlace: false)
        XCTAssertEqual(model.screen, .progress); XCTAssertEqual(model.probe?.duration, before?.duration)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path)); XCTAssertEqual(try incomingFiles(f).count, 1)
        XCTAssertEqual(model.incomingNotice, "You can add another when this one finishes.")
        model.cancel(); released.signal()
        try await waitFor { model.screen == .added && model.rows.first?.state == "ready" }
        XCTAssertEqual(try incomingFiles(f), [])
    }
    @MainActor func testIM8ReplacementBalancesAccessAndDefersCleanupThroughActiveHash() async throws {
        let f = try ImportFixture(), source = try incomingSource(f, name: "first.wav")
        let entered = expectation(description: "hash reading staged audio"), released = DispatchSemaphore(value: 0)
        let lock = NSLock(); var reads = 0, stops = 0
        let access = OutsideFileAccess(start: { _ in true }, stop: { _ in lock.lock(); stops += 1; lock.unlock() }, coordinate: { _, body in
            lock.lock(); reads += 1; let read = reads; lock.unlock()
            if read == 2 { entered.fulfill(); _ = released.wait(timeout: .now()+5) }
            try body()
        })
        let model = ImportsModel(placement: f.placement, fileAccess: access); model.ready = true
        let router = ImportURLRouter(staging: ImportStaging(container: f.base), model: { model }, sample: { false })
        router.open(source, openInPlace: false); await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(model.screen, .check)
        let second = try incomingSource(f, name: "second.wav")
        router.open(second, openInPlace: false)
        XCTAssertEqual(try incomingFiles(f).count, 2) // Cancel cannot unlink the first file while the hash still reads it.
        XCTAssertEqual(stops, 0)
        released.signal(); try await waitFor { model.canAdd }
        try await waitFor { (try? self.incomingFiles(f).count) == 1 }
        XCTAssertEqual(stops, 1); model.close(); XCTAssertEqual(stops, 2)
        model.close(); XCTAssertEqual(stops, 2); XCTAssertEqual(try incomingFiles(f), [])
    }
    func testIM8SweepOnlyStaleOwnedIncomingAndInboxAndRejectsSymlinkEscape() throws {
        let f = try ImportFixture(), external = try ImportFixture(), files = FileManager.default
        let stage = ImportStaging(container: f.base, now: { f.now })
        let old = try incomingSource(f, name: "old.wav"), recent = try incomingSource(f, name: "recent.wav")
        let staged = try stage.stage(old), stagedDirectory = staged.url.deletingLastPathComponent()
        let oldInbox = try incomingSource(f, name: "old-inbox.wav"), survivor = try external.source()
        for url in [stagedDirectory, oldInbox] { try files.setAttributes([.modificationDate: f.now.addingTimeInterval(-86401)], ofItemAtPath: url.path) }
        try files.setAttributes([.modificationDate: f.now.addingTimeInterval(-86399)], ofItemAtPath: recent.path)
        let link = stage.inbox.appendingPathComponent("escape.wav")
        try files.createSymbolicLink(at: link, withDestinationURL: survivor)
        XCTAssertThrowsError(try stage.stage(link))
        XCTAssertThrowsError(try stage.stage(survivor))
        stage.sweep()
        XCTAssertFalse(files.fileExists(atPath: stagedDirectory.path)); XCTAssertFalse(files.fileExists(atPath: oldInbox.path))
        XCTAssertFalse(files.fileExists(atPath: recent.path)); XCTAssertTrue(files.fileExists(atPath: survivor.path))
    }
    @MainActor func testIM8ColdOldInboxHandoffSurvivesSweepAndStageFailureDiscardsOwnedCopy() async throws {
        let f = try ImportFixture(), source = try incomingSource(f), abandoned = try incomingSource(f, name: "abandoned.wav")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: source.path)
        let model = ImportsModel(placement: f.placement); model.ready = true
        let router = ImportURLRouter(staging: ImportStaging(container: f.base), model: { model }, sample: { false })
        router.connect([(source, false)])
        try await waitFor { model.canAdd }; XCTAssertEqual(model.screen, .check)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path)); model.close()
        let broken = try incomingSource(f, name: "stage-failure.wav")
        let stageRoot = f.temporary.appendingPathComponent("incoming")
        try FileManager.default.removeItem(at: stageRoot)
        try Data("blocks directory creation".utf8).write(to: stageRoot)
        router.open(broken, openInPlace: false)
        XCTAssertEqual(model.screen, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: broken.path))
        XCTAssertEqual(model.failure, "Recap couldn't open that file. Nothing was added.")
    }
    @MainActor func testIM8SwiftUIFirstDefersToSceneCopyMetadataExactlyOnce() async throws {
        let f = try ImportFixture(), model = ImportsModel(placement: f.placement); model.ready = true
        try FileManager.default.createDirectory(at: f.temporary, withIntermediateDirectories: true)
        let source = f.temporary.appendingPathComponent("PRIVATE_WARM_COPY.wav")
        try FileManager.default.moveItem(at: f.source(), to: source)
        let router = ImportURLRouter(staging: ImportStaging(container: f.base), model: { model }, sample: { false })
        XCTAssertTrue(router.openFromSwiftUI(source))
        try await Task.sleep(for: .milliseconds(5))
        XCTAssertEqual(router.request, 0); XCTAssertNil(model.screen)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(router.open(source, openInPlace: false))
        XCTAssertEqual(router.request, 1); XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        try await waitFor { model.canAdd }
        XCTAssertEqual(model.screen, .check); XCTAssertEqual(try incomingFiles(f).count, 1)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(router.request, 1); XCTAssertEqual(model.screen, .check)
        model.close(); XCTAssertEqual(try incomingFiles(f), [])
    }
    @MainActor func testIM8SwiftUIOnlyFallbackStillImportsAndIgnoresNonFiles() async throws {
        let f = try ImportFixture(), model = ImportsModel(placement: f.placement); model.ready = true
        let source = try incomingSource(f)
        let router = ImportURLRouter(staging: ImportStaging(container: f.base), model: { model }, sample: { false })
        for url in [URL(string: "https://example.org/recording.wav")!, URL(string: "recap://imports")!] {
            XCTAssertFalse(router.openFromSwiftUI(url))
        }
        XCTAssertEqual(router.request, 0)
        XCTAssertTrue(router.openFromSwiftUI(source)); XCTAssertTrue(router.openFromSwiftUI(source))
        XCTAssertEqual(router.request, 0)
        try await waitFor { model.canAdd }
        XCTAssertEqual(model.screen, .check); XCTAssertEqual(router.request, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try incomingFiles(f).count, 1)
        model.close(); XCTAssertEqual(try incomingFiles(f), [])
    }
    func testIM8SourceAndBuiltPlistsDeclareExactlyAudioMovieAndTextAlternateViewer() throws {
        let source = RepoFile.url("Config/Info.plist")
        let built = try XCTUnwrap(Bundle.main.infoDictionary)
        let authored = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: source), format: nil) as? [String: Any])
        for info in [authored, built] {
            XCTAssertEqual(info["LSSupportsOpeningDocumentsInPlace"] as? Bool, true)
            let imported = try XCTUnwrap(info["UTImportedTypeDeclarations"] as? [[String: Any]])
            XCTAssertEqual(imported.count, 2)
            XCTAssertEqual(imported.compactMap { $0["UTTypeIdentifier"] as? String }, ["org.w3.webvtt", "org.matroska.subrip"])
            XCTAssertEqual(imported.compactMap { $0["UTTypeConformsTo"] as? [String] }, [["public.plain-text"], ["public.plain-text"]])
            let tags = imported.compactMap { $0["UTTypeTagSpecification"] as? [String: Any] }
            XCTAssertEqual(tags.compactMap { $0["public.filename-extension"] as? [String] }, [["vtt"], ["srt"]])
            XCTAssertEqual(tags.compactMap { $0["public.mime-type"] as? String }, ["text/vtt", "application/x-subrip"])
            let types = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]])
            XCTAssertEqual(types.count, 3)
            XCTAssertEqual(types.compactMap { $0["LSItemContentTypes"] as? [String] }, [["public.audio"], ["public.movie"], ["public.plain-text", "net.daringfireball.markdown", "org.w3.webvtt", "org.matroska.subrip"]])
            for type in types {
                XCTAssertEqual(type["CFBundleTypeRole"] as? String, "Viewer")
                XCTAssertEqual(type["LSHandlerRank"] as? String, "Alternate")
            }
        }
    }

}

private final class ImportURLProtocol: URLProtocol {
    static var requests = 0
    override class func canInit(with request: URLRequest) -> Bool { requests += 1; return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self,didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
private actor ImportEngineGate {
    private var continuation: CheckedContinuation<Void,Never>?
    private var released = false
    func wait() async { if released { return }; await withCheckedContinuation { continuation = $0 } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
private final class ImportSuspendedEngine: STTEngine {
    let results: AsyncThrowingStream<TimedTranscript,Error>
    private let continuation: AsyncThrowingStream<TimedTranscript,Error>.Continuation
    let gate: ImportEngineGate
    let entered: () -> Void
    init(gate: ImportEngineGate,entered: @escaping () -> Void) {
        self.gate = gate; self.entered = entered
        let stream = AsyncThrowingStream<TimedTranscript,Error>.makeStream(); results = stream.stream; continuation = stream.continuation
    }
    func ingest(_ chunk: PCMChunk) async throws { entered(); await gate.wait() }
    func finish() async throws { continuation.finish() }
}
