import Foundation

/// CV1 legacy READ and Omi 3.0.24 custody v1 (storage.c / custody.h).
/// Custody READ never reclaims; only an incarnation-scoped durable advance does.
enum RingProtocol {
    static func info() -> Data { Data([0x10]) }
    static func read(start: UInt64, count: UInt32? = nil) -> Data {
        var data = Data([0x11]); data.appendInteger(start, bigEndian: true)
        if let count { data.appendInteger(count, bigEndian: true) }; return data
    }
    static func advance(to sequence: UInt64) -> Data {
        var data = Data([0x12]); data.appendInteger(sequence, bigEndian: true); return data
    }
    static let custodyCapabilities: UInt8 = 0x0f
    static func enableCustody() -> Data { Data([0x14, 1, custodyCapabilities]) }
    static func confirm(ringID: UInt64, next: UInt64) -> Data {
        var data = Data([0x15]); data.appendInteger(ringID, bigEndian: true)
        data.appendInteger(next, bigEndian: true); return data
    }
    static func supportsCustody(firmware: String?) -> Bool {
        guard let firmware else { return false }
        let parts = firmware.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              let major = UInt(parts[0]), let minor = UInt(parts[1]), let patch = UInt(parts[2]) else { return false }
        return major > 3 || (major == 3 && (minor > 0 || patch >= 24))
    }
    static func clear() -> Data { Data([0x13]) }
    static func stop() -> Data { Data([0x03]) }

    struct Info: Equatable {
        let readSequence: UInt64
        let writeSequence: UInt64
        let capacity: UInt32
        let dropped: UInt64
        let packetSize: UInt16
        var capabilities: UInt8 = 0
        var custodyVersion: UInt8 = 0
        var ringID: UInt64? = nil
    }
    enum Response: Equatable {
        case ack(status: UInt8)
        case custodyEnabled(status: UInt8, capabilities: UInt8)
        case liveMark(ringID: UInt64, next: UInt64, liveIndex: UInt16)
        case info(Info)
        case readBegin(start: UInt64, count: UInt32)
        case data(Data)
        case done(status: UInt8, next: UInt64)
    }
    static func decode(_ data: Data, custody: Bool = false) throws -> Response {
        guard !data.isEmpty else { throw WireError.invalidLength }
        switch data.byte(0) {
        case 1:
            if custody && data.count == 3 { return .custodyEnabled(status: data.byte(1), capabilities: data.byte(2)) }
            guard data.count == 2 else { throw WireError.invalidLength }; return .ack(status: data.byte(1))
        case 2:
            guard data.count == (custody ? 41 : 31) else { throw WireError.invalidLength }
            var info = Info(readSequence: try data.integer(at: 1, bigEndian: true),
                            writeSequence: try data.integer(at: 9, bigEndian: true),
                            capacity: try data.integer(at: 17, bigEndian: true),
                            dropped: try data.integer(at: 21, bigEndian: true),
                            packetSize: try data.integer(at: 29, bigEndian: true))
            guard info.packetSize == 444, info.readSequence <= info.writeSequence else { throw WireError.invalidValue }
            if custody {
                info.capabilities = data.byte(31); info.custodyVersion = data.byte(32)
                info.ringID = try data.integer(at: 33, bigEndian: true)
                guard info.custodyVersion == 1, info.capabilities & custodyCapabilities == custodyCapabilities,
                      info.ringID != 0 else { throw WireError.invalidValue }
            }
            return .info(info)
        case 6:
            guard custody, data.count == 19 else { throw WireError.invalidLength }
            return .liveMark(ringID: try data.integer(at: 1, bigEndian: true), next: try data.integer(at: 9, bigEndian: true),
                             liveIndex: try data.integer(at: 17, bigEndian: true))
        case 5:
            guard data.count == 13 else { throw WireError.invalidLength }
            return .readBegin(start: try data.integer(at: 1, bigEndian: true), count: try data.integer(at: 9, bigEndian: true))
        case 3:
            guard data.count > 1 else { throw WireError.invalidLength }; return .data(Data(data.dropFirst()))
        case 4:
            guard data.count == 10 else { throw WireError.invalidLength }
            return .done(status: data.byte(1), next: try data.integer(at: 2, bigEndian: true))
        default: throw WireError.unknownOpcode(data.byte(0))
        }
    }
    struct Status: Equatable {
        let usedBytes: UInt32
        let unreadPackets: UInt32
        let freeBytes: UInt32
        let rtcValid: UInt32
        init(_ data: Data) throws {
            guard data.count == 16 else { throw WireError.invalidLength }
            usedBytes = try data.integer(at: 0); unreadPackets = try data.integer(at: 4)
            freeBytes = try data.integer(at: 8); rtcValid = try data.integer(at: 12)
        }
    }
}

struct RingRecord: Equatable {
    static let size = 444
    let epochSeconds: UInt32
    let frames: [Data]
    /// Firmware transport.c:1174-1205 writes a size byte without a frame at a boundary.
    /// Bytes after that marker may be stale; skip the entire record tail.
    /// The firmware packs at most 439 of the 440 payload bytes (custody.c `pack_emit`: "the app-side parser stops when a
    /// frame would reach the record end"), so a frame never ends on the record's last byte. A size byte that exactly
    /// reaches it is that boundary marker, not a frame. Decoding stale bytes as a frame can cause noise or concealment.
    init(_ bytes: Data) throws {
        guard bytes.count == Self.size else { throw WireError.invalidLength }
        epochSeconds = try bytes.integer(at: 0, bigEndian: true)
        var position = 4, frames: [Data] = []
        while position < Self.size {
            let length = Int(bytes.byte(position)); position += 1
            if length == 0 || position + length >= Self.size { break }
            frames.append(bytes.subdata(in: position..<(position + length))); position += length
        }
        self.frames = frames
    }
    /// The bytes after the 4-byte time. The firmware's frames, each with its size byte, fill at most `payloadBytes - 1`.
    static let payloadBytes = size - 4
}
/// Feed DATA payloads after removing the opcode. A READ_BEGIN starts a new parser;
/// finish() rejects partial records so a caller cannot advance past a truncated tail.
struct RingStreamParser {
    private var pending = Data()
    mutating func append(_ payload: Data) throws -> [RingRecord] {
        pending.append(payload)
        var records: [RingRecord] = []
        while pending.count >= 444 {
            records.append(try RingRecord(Data(pending.prefix(444)))); pending = Data(pending.dropFirst(444))
        }
        return records
    }
    func finish() throws { guard pending.isEmpty else { throw WireError.truncated } }
}
