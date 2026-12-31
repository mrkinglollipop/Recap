import XCTest
import GRDB
@testable import Recap

final class ConversationBoundarySignalsTests: XCTestCase {
    typealias VAD = ConversationBoundarySignals
    func testLongNonSpeechAndLowDensityBoundariesAreTunable() {
        let quiet = [VAD.Activity(start:0,end:60_000,speech:false)]
        XCTAssertTrue(VAD.shouldSplit(after:0,before:60_000,activity:quiet))
        var tuning = VAD.Tuning()
        tuning.minimumGap = 61_000
        XCTAssertFalse(VAD.shouldSplit(after:0,before:60_000,activity:quiet,tuning:tuning))
        let sparse = [VAD.Activity(start:0,end:10_000,speech:true),.init(start:10_000,end:60_000,speech:false)]
        XCTAssertTrue(VAD.shouldSplit(after:0,before:60_000,activity:sparse))
        tuning = .init(); tuning.lowSpeechDensity = 0.1
        XCTAssertFalse(VAD.shouldSplit(after:0,before:60_000,activity:sparse,tuning:tuning))
        let dense = [VAD.Activity(start:0,end:40_000,speech:true),.init(start:40_000,end:60_000,speech:false)]
        XCTAssertFalse(VAD.shouldSplit(after:0,before:60_000,activity:dense))
        XCTAssertFalse(VAD.shouldSplit(after:0,before:60_000,activity:[]))
        XCTAssertFalse(VAD.shouldSplit(after:0,before:60_000,activity:[.init(start:20,end:60_000,speech:false)]), "missing audio is unknown")
    }
    func testSpeechWinsOverlappingSilentStreamInEitherOrder() {
        let silence = VAD.Activity(start:0,end:60_000,speech:false)
        let speech = VAD.Activity(start:0,end:60_000,speech:true)
        XCTAssertFalse(VAD.shouldSplit(after:0,before:60_000,activity:[silence,speech]))
        XCTAssertFalse(VAD.shouldSplit(after:0,before:60_000,activity:[speech,silence]))
        let interrupted = VAD.Activity(start:20_000,end:40_000,speech:true)
        XCTAssertFalse(VAD.shouldSplit(after:0,before:60_000,activity:[silence,interrupted]))
    }
    func testEnergyThresholdIsTunableAndSilenceIsNotSpeech() {
        XCTAssertFalse(VAD.isSpeech(Array(repeating:0,count:320)))
        XCTAssertTrue(VAD.isSpeech(Array(repeating:300,count:320)))
        var tuning = VAD.Tuning(); tuning.speechRMS = 400
        XCTAssertFalse(VAD.isSpeech(Array(repeating:300,count:320),tuning:tuning))
    }
    func testRealCaptureDecoderFeedsSignalsAndMissingFileSuppliesNoEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let capture = try CaptureStore(directory:root)
        for index in 0..<3_000 {
            try capture.append(.init(arrivalUnixMilliseconds:100_000+UInt64(index*20),packetID:UInt16(index),source:.live,opus:CaptureSilence.packet))
        }
        try capture.close()
        let url = try XCTUnwrap(capture.segmentURLs().first)
        let db = try RecapDatabase(path:":memory:")
        try db.queue.write { try $0.execute(sql:"INSERT INTO segment(id,start_time,end_time,audio_path,uid) VALUES(1,100,160,?,'audio-test')",arguments:[url.lastPathComponent]) }
        let chunks = [ConversationBuilder.Chunk(id:1,segmentID:1,segmentUID:"audio-test",start:99_000,end:100_000), .init(id:2,segmentID:1,segmentUID:"audio-test",start:160_000,end:161_000)]
        let signals = ConversationAudioSignals(root:root)
        let activity = try db.queue.read { try signals.read($0,chunks:chunks) }
        XCTAssertTrue(VAD.shouldSplit(after:100_000,before:160_000,activity:activity))
        XCTAssertEqual(activity,[.init(start:100_000,end:160_000,speech:false)])
        // File removal invalidates the in-memory cache too.
        try FileManager.default.removeItem(at:url)
        XCTAssertTrue(try db.queue.read { try signals.read($0,chunks:chunks) }.isEmpty)
    }
    func testGrowingCaptureDoesNotDecodeThePrefixAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = try CaptureStore(directory: root, rotationSeconds: 3_600)
        let encoder = try OpusFrameEncoder()
        let wave: [Int16] = (0..<320).map { index in Int16(280 * sin(Double(index) * .pi / 20)) }
        let spoken = try encoder.encode(wave)
        let origin: UInt64 = 100_000
        // A sub-window of a long capture, with a true pause and a packet loss spanning a replay checkpoint.
        // Bursted arrival times require the wall clock, not just the last packet's arrival.
        func append(_ first: Int, _ limit: Int) throws {
            for index in first..<limit {
                if (9_001..<9_004).contains(index) { continue }
                let packet = (6_000..<9_000).contains(index) ? CaptureSilence.packet : spoken
                let arrival = origin + UInt64(index / 4 * 80)
                try capture.append(.init(arrivalUnixMilliseconds: arrival, packetID: UInt16(index),
                                         streamID: index < 12_000 ? 1 : 2, source: .live, opus: packet))
            }
        }
        try append(0, 9_001)
        let url = try XCTUnwrap(capture.segmentURLs().first)
        let database = try RecapDatabase(path: ":memory:")
        try database.queue.write {
            try $0.execute(sql: "INSERT INTO segment(id,start_time,audio_path,uid) VALUES(1,100,?,'growth-test')",
                           arguments: [url.lastPathComponent])
        }
        let chunks = [ConversationBuilder.Chunk(id: 1, segmentID: 1, segmentUID: "growth-test", start: 219_000, end: 220_000),
                      .init(id: 2, segmentID: 1, segmentUID: "growth-test", start: 280_000, end: 281_000)]
        let signals = ConversationAudioSignals(root: root)
        var decoded = 0
        signals.onDecodeFrame = { decoded += 1 }
        func read(_ signals: ConversationAudioSignals) throws -> [VAD.Activity] {
            try database.queue.read { try signals.read($0, chunks: chunks) }
        }
        let first = try read(signals)
        XCTAssertTrue(VAD.shouldSplit(after: 220_000, before: 280_000, activity: first))
        let prefix = decoded

        // Resume once while recording, then read more after a stream change.
        for (lo, hi) in [(9_001, 12_003), (12_003, 15_000)] {
            let before = decoded
            try append(lo, hi)
            let activity = try read(signals)
            let original = try read(ConversationAudioSignals(root: root))
            XCTAssertEqual(activity, original, "incremental decode must match a fresh stream, not a reset at the checkpoint")
            XCTAssertLessThanOrEqual(decoded - before, hi - lo + 1, "only new packets and their loss concealment")
        }
        XCTAssertEqual(prefix, 9_001)
        XCTAssertEqual(decoded, 15_000)

        // An unreadable new frame still invalidates the entire file as boundary evidence.
        try capture.append(.init(arrivalUnixMilliseconds: origin + 300_000, packetID: 15_000, streamID: 2,
                                 source: .live, opus: Data([0x00])))
        XCTAssertTrue(try read(signals).isEmpty)
        XCTAssertTrue(try read(ConversationAudioSignals(root: root)).isEmpty)
        try capture.close()
    }

    func testSignalSplitIsRecordedReversibleAndManualCombineWins() throws {
        let f = try QueueFixture()
        try f.chunk("a",t0,t0+10_000); try f.chunk("b",t0+70_000,t0+80_000)
        let builder = ConversationBuilder(store:f.store,coverage:{_ in nil},now:{f.now},settings:{f.settings},audioSignals:{_,_ in [.init(start:t0+10_000,end:t0+70_000,speech:false)]})
        try builder.drain()
        let op = ConversationOperations(store:f.store,settings:{f.settings},now:{f.now})
        let signal = try XCTUnwrap(op.history().first)
        XCTAssertEqual(signal["origin"] as String,"signal")
        XCTAssertEqual(try f.store.conversations().count,2)
        try op.undo(.init(id:signal["id"]))
        try builder.rebuildAll()
        XCTAssertEqual(try f.store.conversations().count,1,"Undo suppresses repeated signal splitting")
    }

    private struct Pause: Equatable {
        let end: Int64
        let start: Int64
        let split: Bool
    }

    func testIndexedGroupingMatchesOriginalOnSameRecordedAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = try CaptureStore(directory: root)
        for index in 0..<6_100 {
            try capture.append(.init(arrivalUnixMilliseconds: 100_000 + UInt64(index * 20),
                                     packetID: UInt16(index), source: .live, opus: CaptureSilence.packet))
        }
        try capture.close()
        let recording = try XCTUnwrap(capture.segmentURLs().first)

        func run(_ scorer: @escaping ([VAD.Activity], VAD.Tuning) -> VAD.PauseScorer) throws
            -> (conversations: [ProcessingStore.Conversation], boundaries: [Int64], pauses: [Pause]) {
            let f = try QueueFixture()
            try f.database.queue.write { db in
                try db.execute(sql: "INSERT INTO segment(id,start_time,end_time,audio_path,uid) VALUES(1,100,222,?,'00000000-0000-0000-0000-000000000001')",
                               arguments: [recording.lastPathComponent])
            }
            try f.chunk("a", 99_000, 100_000)
            try f.chunk("b", 160_000, 161_000)
            try f.chunk("c", 221_000, 222_000)
            try f.chunk("d", 282_000, 283_000)
            let signals = ConversationAudioSignals(root: root)
            var tuning = VAD.Tuning()
            tuning.settle = nil
            tuning.brief = nil
            var pauses: [Pause] = []
            let builder = ConversationBuilder(store: f.store, coverage: { _ in nil }, now: { f.now }, settings: { f.settings },
                                              tuning: tuning, audioSignals: { try signals.read($0, chunks: $1) },
                                              context: nil, makePauseScorer: { activity, tuning in
                let score = scorer(activity, tuning)
                return { end, start in
                    let split = score(end, start)
                    pauses.append(Pause(end: end, start: start, split: split))
                    return split
                }
            })
            // Use one writer pass so the recorded pause trace describes the committed rebuild.
            try f.database.queue.write { db in _ = try builder.drain(db) }
            let boundaries = try f.database.queue.read { db in
                try Int64.fetchAll(db, sql: "SELECT at_time FROM conversation_adjustment WHERE kind='split' ORDER BY id")
            }
            return (try f.store.conversations(), boundaries, pauses)
        }

        let original = try run { activity, tuning in
            { end, start in Self.originalSplit(after: end, before: start, activity: activity, tuning: tuning) }
        }
        let indexed = try run(VAD.pauseScorer)
        XCTAssertEqual(indexed.conversations, original.conversations)
        XCTAssertEqual(indexed.conversations.count, 3)
        XCTAssertEqual(indexed.boundaries, original.boundaries)
        XCTAssertEqual(indexed.boundaries, [160_000, 221_000])
        XCTAssertEqual(indexed.pauses, original.pauses)
        XCTAssertEqual(indexed.pauses, [
            Pause(end: 100_000, start: 160_000, split: true),
            Pause(end: 161_000, start: 221_000, split: true),
            Pause(end: 222_000, start: 282_000, split: false),
        ])
    }

    func testIndexedScoringMatchesOriginalWithOverlapsAndHoles() {
        let activity: [VAD.Activity] = [
            .init(start: 90_000, end: 120_000, speech: false),
            .init(start: 10_000, end: 40_000, speech: true),
            .init(start: 0, end: 90_000, speech: false),
            .init(start: 25_000, end: 41_000, speech: true),
            .init(start: 121_000, end: 160_000, speech: false),
            .init(start: 50_000, end: 60_000, speech: true),
            .init(start: 122_000, end: 122_000, speech: true),
        ]
        for window in [Int64(20_000), 60_000, 90_000] {
            var tuning = VAD.Tuning()
            tuning.densityWindow = window
            let indexed = VAD.pauseScorer(activity: activity, tuning: tuning)
            for end in stride(from: Int64(-1_000), through: 150_000, by: 1_000) {
                for start in stride(from: end + 29_000, through: 180_000, by: 1_000) {
                    XCTAssertEqual(indexed(end, start), Self.originalSplit(after: end, before: start, activity: activity, tuning: tuning),
                                   "pause \(end)..<\(start), density window \(window)")
                }
            }
        }
    }

    /// Before the index, each gap clipped, sorted and merged the same activity again.
    private static func originalSplit(after end: Int64, before start: Int64, activity: [VAD.Activity], tuning: VAD.Tuning) -> Bool {
        guard start > end, start - end >= tuning.minimumGap, tuning.densityWindow > 0 else { return false }
        let lo = max(end, start - max(tuning.densityWindow, tuning.longNonSpeech))
        let densityLo = max(end, start - tuning.densityWindow)
        func union(_ frames: [VAD.Activity]) -> [(lo: Int64, hi: Int64)] {
            var ranges: [(lo: Int64, hi: Int64)] = []
            for frame in frames.filter({ $0.end > lo && $0.start < start }).sorted(by: { $0.start < $1.start }) {
                let a = max(lo, frame.start), b = min(start, frame.end)
                guard b > a else { continue }
                if let last = ranges.last, a <= last.hi { ranges[ranges.count - 1].hi = max(last.hi, b) }
                else { ranges.append((a, b)) }
            }
            return ranges
        }
        let observed = union(activity)
        guard observed.count == 1, observed[0].lo == lo, observed[0].hi == start else { return false }
        let voiced = union(activity.filter(\.speech))
        var cursor = lo, speech: Int64 = 0, longest: Int64 = 0
        for range in voiced {
            longest = max(longest, range.lo - cursor)
            cursor = range.hi
            speech += max(0, range.hi - max(densityLo, range.lo))
        }
        longest = max(longest, start - cursor)
        return longest >= tuning.longNonSpeech || (longest >= tuning.minimumGap && Double(speech) / Double(start - densityLo) <= tuning.lowSpeechDensity)
    }

    // MARK: - WD1: no audio decode inside the drain's write transaction

    /// Two lines 60 s apart over one minute of recorded silence: the audio splits them into two conversations.
    private func silentGap() throws -> (fixture: QueueFixture, root: URL, file: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let capture = try CaptureStore(directory:root)
        for index in 0..<3_000 {
            try capture.append(.init(arrivalUnixMilliseconds:100_000+UInt64(index*20),packetID:UInt16(index),source:.live,opus:CaptureSilence.packet))
        }
        try capture.close()
        let url = try XCTUnwrap(capture.segmentURLs().first)
        let f = try QueueFixture()
        try f.database.queue.write { try $0.execute(sql:"INSERT INTO segment(id,start_time,end_time,audio_path,uid) VALUES(1,100,160,?,'00000000-0000-0000-0000-000000000001')",arguments:[url.lastPathComponent]) }
        try f.chunk("a",99_000,100_000); try f.chunk("b",160_000,161_000)
        return (f, root, url)
    }
    private func spans(_ f: QueueFixture) throws -> [String] {
        try f.store.conversations().map { "\($0.startTime)-\($0.endTime)-\($0.state)" }
    }

    func testDrainDecodesOutsideItsTransactionAndBuildsWhatAnInlineDrainBuilds() throws {
        let (f, root, _) = try silentGap()
        defer { try? FileManager.default.removeItem(at:root) }
        let signals = ConversationAudioSignals(root:root)
        var insideTransaction: [Bool] = []
        signals.onDecode = { insideTransaction.append(DrainAudio.active != nil) }
        let builder = ConversationBuilder(store:f.store,coverage:{_ in nil},now:{f.now},settings:{f.settings},audioSignals:{ try signals.read($0,chunks:$1) })
        try builder.drain()
        XCTAssertEqual(insideTransaction,[false],"the first attempt rolled back; the recording was decoded once, with no transaction open")
        let built = try spans(f)
        XCTAssertEqual(built.count,2,"the silence still splits")

        // The same inputs through the inline drain (a caller's transaction, as Forget and journal replay use).
        let (g, otherRoot, _) = try silentGap()
        defer { try? FileManager.default.removeItem(at:otherRoot) }
        let inline = ConversationAudioSignals(root:otherRoot)
        let reference = ConversationBuilder(store:g.store,coverage:{_ in nil},now:{g.now},settings:{g.settings},audioSignals:{ try inline.read($0,chunks:$1) })
        try g.database.queue.write { _ = try reference.drain($0) }
        let inlineBuilt = try spans(g)
        XCTAssertEqual(built,inlineBuilt,"where the decode happens never changes the conversations")

        // A later drain over the unchanged recording reads the cache: no decode at all.
        try f.chunk("c",161_000,162_000)
        try builder.drain()
        XCTAssertEqual(insideTransaction,[false])
    }

    func testDrainFallsBackToAnInlineDecodeAfterItsLastAttempt() throws {
        let (f, root, url) = try silentGap()
        defer { try? FileManager.default.removeItem(at:root) }
        let signals = ConversationAudioSignals(root:root)
        var insideTransaction: [Bool] = [], modified = 1_000_000.0
        // Every decode rewrites the recording's modification time, so no decode made outside is ever usable.
        signals.onDecode = {
            insideTransaction.append(DrainAudio.active != nil)
            modified += 1
            try? FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSince1970:modified)],ofItemAtPath:url.path)
        }
        let builder = ConversationBuilder(store:f.store,coverage:{_ in nil},now:{f.now},settings:{f.settings},audioSignals:{ try signals.read($0,chunks:$1) })
        try builder.drain()
        XCTAssertEqual(ConversationBuilder.audioAttempts,4)
        XCTAssertEqual(insideTransaction,[false,false,false,true],"three decodes outside, then the last attempt decodes inline")
        let built = try spans(f)
        XCTAssertEqual(built.count,2,"the drain still finishes with the audio's split")
    }

    /// CRS1: calendar sync must decode audio outside the write transaction. Decoding inside the write can block
    /// the main thread's next synchronous write of the pause high-water mark long enough for a watchdog kill.
    func testCalendarRefreshDecodesOutsideItsTransaction() throws {
        let (f, root, _) = try silentGap()
        defer { try? FileManager.default.removeItem(at:root) }
        f.now = 162_000 // a second after the last line: nothing has settled, so the conversations stay open
        try f.builder.drain() // grouped without audio
        XCTAssertGreaterThan(try f.count("SELECT count(*) FROM conversation WHERE state='open'"),0)
        let signals = ConversationAudioSignals(root:root)
        var insideTransaction: [Bool] = []
        signals.onDecode = { insideTransaction.append(DrainAudio.active != nil) }
        let builder = ConversationBuilder(store:f.store,coverage:{_ in nil},now:{f.now},settings:{f.settings},audioSignals:{ try signals.read($0,chunks:$1) })
        let calendar = CALB1Tests.FakeCalendar()
        calendar.events = [ConversationHints.CalendarRecord(id:"standup",occurrence:100_000,title:"Standup",start:100_000,end:160_000,others:1,attendees:["Dana Ruiz"])]
        let sync = CalendarSync(source:calendar,preference:{ true })
        try sync.refresh(database:f.database,builder:builder,now:161_000)
        XCTAssertEqual(try f.count("SELECT count(*) FROM calendar_event"),1,"the copy still commits")
        XCTAssertEqual(insideTransaction,[false],"the recompute's audio was decoded once, with no transaction open")
    }

    /// CRS1: only recordings that overlap a pause the builder may score are decoded, not every recording between
    /// the first such pause and the last. Six one-minute recordings; pauses at 100-160 s and 400-430 s.
    func testOnlyRecordingsOverlappingAScorablePauseAreDecoded() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let capture = try CaptureStore(directory:root,rotationSeconds:60)
        for index in 0..<16_500 {
            try capture.append(.init(arrivalUnixMilliseconds:100_000+UInt64(index*20),packetID:UInt16(truncatingIfNeeded:index),source:.live,opus:CaptureSilence.packet))
        }
        try capture.close()
        let urls = capture.segmentURLs()
        XCTAssertEqual(urls.count,6)
        let f = try QueueFixture()
        try f.database.queue.write { db in
            for (index, url) in urls.enumerated() {
                let start = 100 + 60 * index
                try db.execute(sql:"INSERT INTO segment(id,start_time,end_time,audio_path,uid) VALUES(?,?,?,?,?)",
                               arguments:[index + 1,Double(start),Double(min(start + 60, 430)),url.lastPathComponent,String(format:"00000000-0000-0000-0000-%012ld",index + 1)])
            }
        }
        try f.chunk("a",99_000,100_000); try f.chunk("b",160_000,400_000); try f.chunk("c",430_000,431_000)
        let signals = ConversationAudioSignals(root:root)
        var decodes = 0
        signals.onDecode = { decodes += 1 }
        let builder = ConversationBuilder(store:f.store,coverage:{_ in nil},now:{f.now},settings:{f.settings},audioSignals:{ try signals.read($0,chunks:$1) })
        try builder.drain()
        XCTAssertEqual(decodes,4,"the recordings touching 100-160 s and 400-430 s; 220-340 s holds no pause and is not read")
    }

    func testDrainAudioTakesAGrownFileAndDecodesAChangedOneAgain() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:url) }
        try Data("abcd".utf8).write(to:url)
        let audio = DrainAudio()
        var decodes = 0
        func read(_ inputs: String = "p") throws -> Int {
            try audio.activate {
                try DrainAudio.value("k",inputs:inputs,files:[url],placeholder:0) { () -> Int in
                    decodes += 1
                    return decodes
                }
            }
        }
        XCTAssertThrowsError(try read()) { XCTAssertTrue($0 is DrainAudio.Needed) }
        XCTAssertEqual(decodes,0,"never decoded inside an attempt")
        audio.decodeRequested()
        XCTAssertEqual(decodes,1)
        let decoded = try read()
        XCTAssertEqual(decoded,1)
        // Grown (a recording still being written): taken as decoded.
        let handle = try FileHandle(forWritingTo:url)
        handle.seekToEndOfFile(); handle.write(Data("efgh".utf8)); handle.closeFile()
        let grown = try read()
        XCTAssertEqual(grown,1)
        XCTAssertEqual(decodes,1)
        // Shrunk or rewritten: decoded again. Other database inputs: decoded again.
        try Data("a".utf8).write(to:url)
        XCTAssertThrowsError(try read())
        XCTAssertThrowsError(try read("q"))
        audio.decodeRequested()
        XCTAssertEqual(decodes,2,"only the last attempt's requests are decoded")
        let again = try read("q")
        XCTAssertEqual(again,2)
        // A request whose error the reader's caller swallowed still rolls the attempt back.
        func swallowed() throws -> Int {
            try audio.activate { () -> Int in
                _ = try? DrainAudio.value("s",inputs:"p",files:[url],placeholder:0) { 0 }
                return 1
            }
        }
        XCTAssertThrowsError(try swallowed()) { XCTAssertTrue($0 is DrainAudio.Needed) }
        // The last attempt, and any caller with none active, decode inline.
        audio.decodesInline = true
        let last = try read("r")
        XCTAssertEqual(last,3)
        let unmanaged = try DrainAudio.value("k",inputs:"z",files:[url],placeholder:0) { 7 }
        XCTAssertEqual(unmanaged,7)
    }

    /// Every decode one attempt needs is asked for at once, so one retry decodes them all (none left for the inline attempt).
    func testDrainAudioAsksForEveryMissingDecodeInOneAttempt() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:url) }
        try Data("abcd".utf8).write(to:url)
        let audio = DrainAudio()
        var decodes = 0
        func read() throws -> [Int] {
            try audio.activate {
                try ["a","b","c"].map { key in
                    try DrainAudio.value(key,inputs:key,files:[url],placeholder:0) { decodes += 1; return decodes }
                }
            }
        }
        XCTAssertThrowsError(try read()) { XCTAssertTrue($0 is DrainAudio.Needed) }
        XCTAssertEqual(decodes,0)
        audio.decodeRequested()
        XCTAssertEqual(decodes,3)
        XCTAssertEqual(try read(),[1,2,3])
    }
}
