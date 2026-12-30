import Foundation

/// CTXI2: photos in a recap request.
///
/// A stored request body (`job.request_body`, a batch line) never holds a photo: each image block carries a
/// marker naming the photo's `localIdentifier` where its base64 data goes. `expand` swaps every marker for the
/// photo's JPEG (long edge 1568 px, no EXIF or GPS) just before the request leaves the phone, so the bytes exist
/// only in memory for that one send. A photo that can't be read then (deleted, access off) is left out.
///
/// With no photos the user content stays the plain string it always was, so the request is byte for byte
/// today's. The image blocks go before the text, on the routes that take images: Claude's Messages API
/// (direct and batch), OpenRouter (chat completions live, Responses in a batch), and the Responses APIs of OpenAI
/// and xAI: every cloud route, so the switch means the same with whichever model is chosen.
enum PhotoAttachments {
    static let longEdge = 1568
    static let prefix = "recap-photo-"

    enum Format { case anthropic, chat, responses }

    static func marker(_ id: String) -> String { prefix + id.utf8.map { String(format: "%02x", $0) }.joined() }

    static func block(_ format: Format, photo id: String) -> [String: Any] {
        switch format {
        case .anthropic:
            return ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": marker(id)]]
        case .chat:
            return ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + marker(id)]]
        case .responses:
            return ["type": "input_image", "image_url": "data:image/jpeg;base64," + marker(id), "detail": "auto"]
        }
    }

    /// The user message's content: the input as it always was, or with photos the image blocks then the text.
    static func content(_ format: Format, photos: [String], input: String) -> Any {
        guard !photos.isEmpty else { return input }
        let text: [String: Any] = format == .responses ? ["type": "input_text", "text": input] : ["type": "text", "text": input]
        return photos.map { block(format, photo: $0) } + [text]
    }

    /// The photos a stored body names, in order, each once.
    static func identifiers(in body: Data) -> [String] {
        var ids: [String] = []
        for (_, id) in markers(in: body) where !ids.contains(id) { ids.append(id) }
        return ids
    }

    /// The body with each photo's JPEG in place of its marker. A photo `library` can't read is left out
    /// (its block removed). A body with no marker comes back unchanged.
    static func expand(_ body: Data, library: PhotoLibraryReading?) async -> Data {
        await expandReporting(body, library: library).body
    }

    /// `expand`, plus the photos left out, so the caller can drop them from the stored body: a recap then
    /// records only the photos Claude actually saw, and a retry doesn't try them again. With `library` nil
    /// (access off, or the owner turned a photo switch off since the body was built) every photo is left out.
    static func expandReporting(_ body: Data, library: PhotoLibraryReading?) async -> (body: Data, missing: [String]) {
        let ids = identifiers(in: body)
        guard !ids.isEmpty else { return (body, []) }
        var expanded = body
        var missing: [String] = []
        for id in ids {
            var jpeg: Data?
            if let library, library.canRead { jpeg = await library.jpeg(for: id, longEdge: longEdge) }
            if let jpeg {
                replace(Data((marker(id) + "\"").utf8), with: Data((jpeg.base64EncodedString() + "\"").utf8), in: &expanded)
            } else {
                missing.append(id)
                removeBlocks(of: id, from: &expanded)
            }
        }
        return (expanded, missing)
    }

    /// A stored body without these photos' blocks (markers only, so the same edit as at send).
    static func removing(_ ids: [String], from body: Data) -> Data {
        var stripped = body
        for id in ids { removeBlocks(of: id, from: &stripped) }
        return stripped
    }

    private static func removeBlocks(of id: String, from data: inout Data) {
        for format in [Format.anthropic, .chat, .responses] {
            guard let bytes = try? JSONSerialization.data(withJSONObject: block(format, photo: id), options: [.sortedKeys]) else { continue }
            replace(bytes + Data(",".utf8), with: Data(), in: &data)
        }
    }

    private static func replace(_ needle: Data, with value: Data, in data: inout Data) {
        var from = data.startIndex
        while let found = data.range(of: needle, in: from..<data.endIndex) {
            data.replaceSubrange(found, with: value)
            from = found.lowerBound + value.count
        }
    }

    /// Markers only where an image block puts them: after `"data":"` or `;base64,`.
    private static func markers(in body: Data) -> [(Range<Data.Index>, String)] {
        var found: [(Range<Data.Index>, String)] = []
        let needle = Data(prefix.utf8)
        var from = body.startIndex
        while let hit = body.range(of: needle, in: from..<body.endIndex) {
            from = hit.upperBound
            let before = body[body.startIndex..<hit.lowerBound]
            guard before.suffix(8) == Data("\"data\":\"".utf8) || before.suffix(8) == Data(";base64,".utf8) else { continue }
            var end = hit.upperBound
            while end < body.endIndex, isHex(body[end]) { end += 1 }
            let hex = body[hit.upperBound..<end]
            guard !hex.isEmpty, hex.count % 2 == 0, end < body.endIndex, body[end] == UInt8(ascii: "\"") else { continue }
            var bytes: [UInt8] = []
            var index = hex.startIndex
            while index < hex.endIndex {
                guard let value = UInt8(String(decoding: hex[index..<(index + 2)], as: UTF8.self), radix: 16) else { break }
                bytes.append(value); index += 2
            }
            guard bytes.count * 2 == hex.count, let id = String(bytes: bytes, encoding: .utf8) else { continue }
            found.append((hit.lowerBound..<end, id))
        }
        return found
    }
    private static func isHex(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
    }
}
