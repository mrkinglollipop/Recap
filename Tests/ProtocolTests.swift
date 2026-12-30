import XCTest
@testable import Recap

final class ProtocolTests: XCTestCase {
    private func notification(_ id: UInt16, _ index: UInt8, _ bytes: [UInt8]) throws -> LiveNotification {
        var data = Data(); data.appendInteger(id); data.append(index); data.append(contentsOf: bytes)
        return try LiveNotification(data)
    }
    func testLiveNotificationHeaderAndTruncation() throws {
        let packet = try LiveNotification(Data([0x34, 0x12, 2, 0xaa]))
        XCTAssertEqual(packet.id, 0x1234); XCTAssertEqual(packet.fragmentIndex, 2); XCTAssertEqual(packet.opus, Data([0xaa]))
        for n in 0...3 { XCTAssertThrowsError(try LiveNotification(Data(repeating: 0, count: n))) }
    }
    func testReassemblyUsesNotificationIDsAndWrap() throws {
        var a = FrameAssembler()
        XCTAssertTrue(a.append(try notification(65535, 0, [1,2])).frames.isEmpty)
        XCTAssertTrue(a.append(try notification(0, 1, [3])).frames.isEmpty)
        let result = a.append(try notification(1, 0, [4]))
        XCTAssertEqual(result.missingNotifications, 0)
        XCTAssertEqual(result.frames, [AssembledFrame(firstNotificationID: 65535, lastNotificationID: 0, opus: Data([1,2,3]))])
        XCTAssertEqual(a.finishCleanly()?.opus, Data([4]))
        XCTAssertNil(a.finishCleanly())
    }
    func testMissingNotificationDiscardsPartialAndRejectsOrphan() throws {
        var a = FrameAssembler()
        _ = a.append(try notification(9, 0, [1]))
        _ = a.append(try notification(10, 1, [1]))
        let lost = a.append(try notification(12, 2, [2]))
        XCTAssertEqual(lost.missingNotifications, 1); XCTAssertTrue(lost.discardedPartialFrame)
        XCTAssertTrue(lost.rejectedFragment); XCTAssertTrue(lost.frames.isEmpty)
        XCTAssertNil(a.finishCleanly())
        _ = a.append(try notification(13, 0, [3]))
        XCTAssertTrue(a.append(try notification(13, 0, [99])).rejectedFragment)
        XCTAssertEqual(a.append(try notification(14, 0, [4])).frames.first?.opus, Data([3]))
        a.discardPending(); XCTAssertNil(a.finishCleanly())
    }
    func testWrongFragmentIndexDiscardsAndCleanBoundaryCannotResurrect() throws {
        var a = FrameAssembler(); _ = a.append(try notification(1, 0, [1]))
        XCTAssertTrue(a.append(try notification(2, 2, [2])).rejectedFragment)
        XCTAssertNil(a.finishCleanly())
        XCTAssertTrue(a.append(try notification(3, 0, [3])).frames.isEmpty)
    }
    func testTOCDuration() throws {
        XCTAssertEqual(try OpusTOC.sampleCount(Data([0x98])), 320) // CELT20ms
        XCTAssertEqual(try OpusTOC.duration(Data([0x98])), 0.020)
        XCTAssertEqual(try OpusTOC.sampleCount(Data([0x08])), 320) // SILK20ms
        XCTAssertEqual(try OpusTOC.sampleCount(Data([0x83, 3])), 120) // 3 x2.5ms
        XCTAssertThrowsError(try OpusTOC.sampleCount(Data()))
        XCTAssertThrowsError(try OpusTOC.sampleCount(Data([0x9b, 0])))
        XCTAssertThrowsError(try OpusTOC.sampleCount(Data([0x9b, 7])))
        XCTAssertThrowsError(try OpusTOC.sampleCount(Data([0x9b])))
    }
    func testSmallValueParsersAndFirmwareGate() throws {
        XCTAssertEqual(OmiValues.timeSync(epochSeconds: 0x12345678), Data([0x78,0x56,0x34,0x12]))
        XCTAssertEqual(try OmiValues.deviceTime(Data([1,2,3,4])), 0x04030201)
        XCTAssertThrowsError(try OmiValues.deviceTime(Data([1,2,3,4,5])))
        XCTAssertEqual(try OmiValues.button(Data([0xff,0xff,0xff,0xff,0,0,0,0])), -1)
        XCTAssertThrowsError(try OmiValues.button(Data([1])))
        // Omi's next firmware appends a 4-byte marker to a double tap: still a double tap.
        XCTAssertEqual(try OmiValues.button(Data([2,0,0,0,0,0,0,0,9,0,0,0])), 2)
        XCTAssertTrue(try OmiValues.captureMuted(Data([1])))
        XCTAssertFalse(try OmiValues.captureMuted(Data([0])))
        XCTAssertThrowsError(try OmiValues.captureMuted(Data([0, 0])))
        XCTAssertEqual(try OmiValues.battery(Data([100])), 100)
        XCTAssertThrowsError(try OmiValues.battery(Data([101])))
        for v in ["3.0.20", "3.0.21", "3.1.0", "4.0.0"] { XCTAssertTrue(OmiValues.supportsRing(firmware: v)) }
        for v in ["3.0.19", "2.9.99", "3.0", "garbage", "3.0.20beta", "3.-1.20", "3.0.20.1"] { XCTAssertFalse(OmiValues.supportsRing(firmware: v)) }
        XCTAssertEqual(OmiGATT.cv1Codec, 21)
        XCTAssertEqual(OmiGATT.audioService.uuidString, "19B10000-E8F2-537E-4F6C-D104768A1214")
    }
    func testRingCommandBytes() {
        XCTAssertEqual(RingProtocol.info(), Data([0x10])); XCTAssertEqual(RingProtocol.clear(), Data([0x13])); XCTAssertEqual(RingProtocol.stop(), Data([3]))
        XCTAssertEqual(RingProtocol.advance(to: 0x0102030405060708), Data([0x12,1,2,3,4,5,6,7,8]))
        XCTAssertEqual(RingProtocol.read(start: 0x0102030405060708), Data([0x11,1,2,3,4,5,6,7,8]))
        XCTAssertEqual(RingProtocol.read(start: 1, count: 0x12345678), Data([0x11,0,0,0,0,0,0,0,1,0x12,0x34,0x56,0x78]))
        XCTAssertEqual(RingProtocol.read(start: 0, count: 0).count, 13)
    }
    func testRingResponseDecodersAndExactLengths() throws {
        var info = Data([2]); info.appendInteger(UInt64(1), bigEndian: true); info.appendInteger(UInt64(3), bigEndian: true)
        info.appendInteger(UInt32(100), bigEndian: true); info.appendInteger(UInt64(5), bigEndian: true); info.appendInteger(UInt16(444), bigEndian: true)
        XCTAssertEqual(info.count, 31)
        XCTAssertEqual(try RingProtocol.decode(info), .info(.init(readSequence: 1, writeSequence: 3, capacity: 100, dropped: 5, packetSize: 444)))
        var begin = Data([5]); begin.appendInteger(UInt64(3), bigEndian: true); begin.appendInteger(UInt32(2), bigEndian: true)
        var done = Data([4,0]); done.appendInteger(UInt64(5), bigEndian: true)
        XCTAssertEqual(try RingProtocol.decode(begin), .readBegin(start: 3, count: 2))
        XCTAssertEqual(try RingProtocol.decode(done), .done(status: 0, next: 5))
        XCTAssertEqual(try RingProtocol.decode(Data([1,9])), .ack(status: 9))
        XCTAssertEqual(try RingProtocol.decode(Data([3,0xaa])), .data(Data([0xaa])))
        for response in [info, begin, done, Data([1,0])] {
            for count in 0..<response.count { XCTAssertThrowsError(try RingProtocol.decode(Data(response.prefix(count)))) }
            XCTAssertThrowsError(try RingProtocol.decode(response + Data([0])))
        }
        var wrong = info; wrong[30] = 0; XCTAssertThrowsError(try RingProtocol.decode(wrong))
        XCTAssertThrowsError(try RingProtocol.decode(Data([3])))
        XCTAssertThrowsError(try RingProtocol.decode(Data([0xff])))
    }
    func testRingStatusLittleEndian() throws {
        var bytes = Data(); for n in [UInt32(444),2,1000,1] { bytes.appendInteger(n) }
        let status = try RingProtocol.Status(bytes)
        XCTAssertEqual(status.usedBytes, 444); XCTAssertEqual(status.unreadPackets, 2)
        XCTAssertEqual(status.freeBytes, 1000); XCTAssertEqual(status.rtcValid, 1)
        XCTAssertThrowsError(try RingProtocol.Status(Data(bytes.dropLast())))
    }
    func testRingStraddleAndTrailingSizeMarker() throws {
        var record = Data(); record.appendInteger(UInt32(1_800_000_000), bigEndian: true)
        for _ in 0..<5 { record.append(80); record.append(Data(repeating: 0x98, count: 80)) }
        record.append(80) // only34 bytes remain: incomplete frame marker, ignore stale tail
        record.append(Data(repeating: 0xff, count: 444 - record.count))
        var parser = RingStreamParser(), decoded: [RingRecord] = []
        let all = record + record
        for chunk in stride(from: 0, to: all.count, by: 17) {
            decoded += try parser.append(all.subdata(in: chunk..<min(chunk+17, all.count)))
        }
        try parser.finish(); XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].epochSeconds, 1_800_000_000); XCTAssertEqual(decoded[0].frames.count, 5)
        _ = try parser.append(Data([0])); XCTAssertThrowsError(try parser.finish())
        var padded = Data(repeating: 0, count: 444); padded[4] = 1; padded[5] = 0x98
        XCTAssertEqual(try RingRecord(padded).frames, [Data([0x98])])
    }
    /// Omi 3.0.21 can leave a size byte for a frame that does not fit. The size byte and stale bytes after it
    /// can appear to reach the exact record end, but do not form a frame. A later record may open with that size.
    func testRingSizeMarkerReachingTheRecordEndIsNotAFrame() throws {
        var record = Data(); record.appendInteger(UInt32(1_795_444_292), bigEndian: true)
        for size in [100, 110, 105] { record.append(UInt8(size)); record.append(0xb8); record.append(Data(repeating: 0x11, count: size - 1)) }
        let marker = RingRecord.size - record.count - 1
        record.append(UInt8(marker)); record.append(0xb4); record.append(Data(repeating: 0x5a, count: marker - 1))
        XCTAssertEqual(record.count, RingRecord.size)
        XCTAssertEqual(try RingRecord(record).frames.map(\.count), [100, 110, 105])
        // The firmware's fullest record: frames end on the byte before the last, which stays zero. Every frame is kept.
        var full = Data(); full.appendInteger(UInt32(1_795_444_292), bigEndian: true)
        for size in [200, 237] { full.append(UInt8(size)); full.append(0xb8); full.append(Data(repeating: 0x22, count: size - 1)) }
        full.append(0)
        XCTAssertEqual(full.count, RingRecord.size)
        XCTAssertEqual(try RingRecord(full).frames.map(\.count), [200, 237])
    }
}
