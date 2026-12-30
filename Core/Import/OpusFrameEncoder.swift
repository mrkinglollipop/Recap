import Foundation
import opus

@_silgen_name("recap_opus_configure") private func configureOpus(_ state: OpaquePointer) -> Int32
@_silgen_name("recap_opus_reset") private func resetOpus(_ state: OpaquePointer) -> Int32
@_silgen_name("recap_opus_read_settings") private func readOpusSettings(_ state: OpaquePointer, _ out: UnsafeMutablePointer<Int32>) -> Int32
struct OpusEncoderSettings: Equatable {
    var bitrate: Int32, vbr: Int32, vbrConstraint: Int32, complexity: Int32, signal: Int32
    var dtx: Int32, inbandFEC: Int32, application: Int32, lookahead: Int32
}
final class OpusFrameEncoder {
    private let state: OpaquePointer
    init() throws {
        var error: Int32 = 0
        guard let state = opus_encoder_create(16_000, 1, OPUS_APPLICATION_VOIP, &error), error == OPUS_OK else { throw OpusDecodeError.codec(error) }
        self.state = state
        let status = configureOpus(state)
        guard status == OPUS_OK else { opus_encoder_destroy(state); throw OpusDecodeError.codec(status) }
    }
    deinit { opus_encoder_destroy(state) }
    func reset() throws { let status = resetOpus(state); if status != OPUS_OK { throw OpusDecodeError.codec(status) } }
    /// Reads the live encoder's settings back (tests only; changes nothing).
    func settings() throws -> OpusEncoderSettings {
        var values = [Int32](repeating: -1, count: 9)
        let status = values.withUnsafeMutableBufferPointer { readOpusSettings(state, $0.baseAddress!) }
        guard status == OPUS_OK else { throw OpusDecodeError.codec(status) }
        return OpusEncoderSettings(bitrate: values[0], vbr: values[1], vbrConstraint: values[2], complexity: values[3], signal: values[4],
                                   dtx: values[5], inbandFEC: values[6], application: values[7], lookahead: values[8])
    }
    func encode(_ samples: [Int16]) throws -> Data {
        guard samples.count == 320 else { throw TranscriptionError.invalidAudio }
        var packet = [UInt8](repeating: 0, count: 1275)
        let count = samples.withUnsafeBufferPointer { opus_encode(state, $0.baseAddress!, 320, &packet, 1275) }
        guard count > 0 else { throw OpusDecodeError.codec(count) }
        return Data(packet.prefix(Int(count)))
    }
}
