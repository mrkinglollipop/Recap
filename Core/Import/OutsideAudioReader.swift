import Foundation
import AVFoundation

/// This bridge is used exclusively on the import worker, never on the main actor.
func importAwait<T>(_ operation: @escaping () async throws -> T) throws -> T {
    let done = DispatchSemaphore(value: 0)
    var result: Result<T, Error>!
    Task.detached(priority: .userInitiated) { result = await Result(catchingAsync: operation); done.signal() }
    done.wait(); return try result.get()
}
private extension Result where Failure == Error {
    init(catchingAsync body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
struct OutsideAudioProbe {
    let duration: TimeInterval
    let bytes: Int64
    let modified: Date?
    let evidence: ImportTimeEvidence?
}

final class OutsideAudioReader {
    static func validate(readable: Bool, protected: Bool, audioTracks: Int, duration: TimeInterval) throws {
        guard readable else { throw OutsideImportError.unreadable }
        guard !protected else { throw OutsideImportError.protected }
        guard audioTracks > 0 else { throw OutsideImportError.noAudio }
        guard duration.isFinite, duration > 0 else { throw OutsideImportError.empty }
    }
    static func probe(_ session: OutsideFileSession, now: Date = .now) throws -> OutsideAudioProbe {
        try session.read {
            let url = session.url
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw OutsideImportError.unavailable }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            let asset = AVURLAsset(url: url)
            return try importAwait {
                let readable = try await asset.load(.isReadable), protected = try await asset.load(.hasProtectedContent)
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                let duration = try await asset.load(.duration).seconds
                try validate(readable: readable,protected: protected,audioTracks: audioTracks.count,duration: duration)
                let metadata = try await asset.load(.commonMetadata)
                var date: Date?, hasTime = false
                for item in metadata where item.commonKey == .commonKeyCreationDate {
                    let value = try await item.load(.dateValue)
                    let string = try await item.load(.stringValue)
                    if let value { date = value; hasTime = string?.contains(":") == true; if hasTime { break } }
                }
                return OutsideAudioProbe(duration: duration, bytes: Int64(values.fileSize ?? 0), modified: values.contentModificationDate,
                    evidence: ImportTimeEvidence.candidate(metadata: date, metadataHasTime: hasTime, created: values.creationDate,
                        modified: values.contentModificationDate, duration: duration, now: now))
            }
        }
    }
    /// At most one second of PCM per callback, including the video fallback.
    /// `preferFile: false` forces the `AVAssetReader` path even for one track (a test seam; production keeps the default).
    static func stream(url: URL, preferFile: Bool = true, consume: @escaping ([Int16]) throws -> Void) throws {
        let asset = AVURLAsset(url: url)
        let tracks = try importAwait { try await asset.loadTracks(withMediaType: .audio) }
        if preferFile, tracks.count == 1, let file = try? AVAudioFile(forReading: url) {
            try stream(file: file, consume: consume); return
        }
        guard !tracks.isEmpty else { throw OutsideImportError.noAudio }
        try importAwait {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false])
            let provider = reader.outputProvider(for: output)
            try reader.start()
            while let ready = try await provider.next() {
                try ready.withUnsafeSampleBuffer { sample in
                guard let block = CMSampleBufferGetDataBuffer(sample) else { throw OutsideImportError.unreadable }
                let count = CMBlockBufferGetDataLength(block) / 2
                var offset = 0
                while offset < count {
                    let size = min(16_000, count - offset)
                    var pcm = [Int16](repeating: 0, count: size)
                    let status = pcm.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: offset * 2, dataLength: size * 2, destination: $0.baseAddress!) }
                    guard status == kCMBlockBufferNoErr else { throw OutsideImportError.unreadable }
                    try consume(pcm); offset += size
                }
                }
            }
            if reader.status == .failed { throw OutsideImportError.unreadable }
        }
    }
    private static func stream(file: AVAudioFile, consume: ([Int16]) throws -> Void) throws {
        let inputFormat = file.processingFormat
        let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(ceil(inputFormat.sampleRate))),
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 16_000) else { throw OutsideImportError.unreadable }
        converter.downmix = true
        var ended = false
        while true {
            var readError: Error?, error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, outStatus in
                if ended || file.framePosition >= file.length { ended = true; outStatus.pointee = .endOfStream; return nil }
                do {
                    try file.read(into: input, frameCount: min(input.frameCapacity, requested))
                    if input.frameLength == 0 { ended = true; outStatus.pointee = .endOfStream; return nil }
                    outStatus.pointee = .haveData; return input
                } catch { readError = error; ended = true; outStatus.pointee = .endOfStream; return nil }
            }
            if let readError { throw readError }; if let error { throw error }
            if output.frameLength > 0 { try consume(Array(UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength)))) }
            if status == .endOfStream { break }
            if status == .error { throw OutsideImportError.unreadable }
        }
    }
}
