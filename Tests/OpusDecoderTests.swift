import XCTest
@testable import Recap

final class OpusDecoderTests: XCTestCase {
    func testKnownLocalSpeechDecodesTo320SampleNonSilentFramesAndPLC() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "known-speech", withExtension: "frames"))
        let fixture = try Data(contentsOf: url), decoder = try OpusDecoder()
        var position = 0, frameCount = 0, energy: Double = 0
        while position < fixture.count {
            let length: UInt16 = try fixture.integer(at: position); position += 2
            XCTAssertGreaterThan(length, 0); XCTAssertLessThanOrEqual(position + Int(length), fixture.count)
            let packet = fixture.subdata(in: position..<(position + Int(length))); position += Int(length)
            XCTAssertEqual(try OpusTOC.sampleCount(packet), 320)
            let pcm = try decoder.decode(packet)
            XCTAssertEqual(pcm.count, 320)
            energy += pcm.reduce(0) { $0 + Double($1) * Double($1) }; frameCount += 1
        }
        XCTAssertGreaterThan(frameCount, 50)
        XCTAssertGreaterThan(sqrt(energy / Double(frameCount * 320)), 100)
        XCTAssertEqual(try decoder.decode(nil).count, 320)
        XCTAssertThrowsError(try decoder.decode(Data()))
        XCTAssertThrowsError(try decoder.decode(Data([0x80, 0]))) //2.5ms rejected
    }
}
