import Foundation
import opus

enum OpusDecodeError: Error, Equatable { case codec(Int32), unexpectedFrameSize(Int), emptyPacket }

/// Single-stream decoder, confined by its owner; 16 kHz mono, CV1 codec21 /20 ms.
final class OpusDecoder {
    private let state: OpaquePointer
    static let sampleRate = 16_000
    static let frameSamples = 320
    init() throws {
        var error: Int32 = 0
        guard let state = opus_decoder_create(Int32(Self.sampleRate), 1, &error), error == OPUS_OK else {
            throw OpusDecodeError.codec(error)
        }
        self.state = state
    }
    deinit { opus_decoder_destroy(state) }
    /// nil requests libopus packet-loss concealment for exactly one lost 20 ms frame.
    func decode(_ packet: Data?) throws -> [Int16] {
        if let packet {
            guard !packet.isEmpty else { throw OpusDecodeError.emptyPacket }
            let samples = try OpusTOC.sampleCount(packet)
            guard samples == Self.frameSamples else { throw OpusDecodeError.unexpectedFrameSize(samples) }
        }
        var pcm = [Int16](repeating: 0, count: Self.frameSamples)
        let decoded: Int32
        if let packet {
            decoded = packet.withUnsafeBytes { raw in
                opus_decode(state, raw.bindMemory(to: UInt8.self).baseAddress, Int32(packet.count), &pcm, Int32(Self.frameSamples), 0)
            }
        } else {
            decoded = opus_decode(state, nil, 0, &pcm, Int32(Self.frameSamples), 0)
        }
        guard decoded >= 0 else { throw OpusDecodeError.codec(decoded) }
        guard decoded == Self.frameSamples else { throw OpusDecodeError.unexpectedFrameSize(Int(decoded)) }
        return pcm
    }
}
