import Foundation

struct AskAttachment: Identifiable, Equatable, Sendable {
    var id = UUID().uuidString.lowercased()
    let name: String
    let mimeType: String
    let bytes: Data

    var text: String? {
        guard !mimeType.lowercased().hasPrefix("image/") else { return nil }
        if mimeType.lowercased().hasPrefix("text/") { return String(decoding: bytes, as: UTF8.self) }
        return String(data: bytes, encoding: .utf8)
    }
    var dataURL: String { "data:\(mimeType);base64,\(bytes.base64EncodedString())" }
}

extension AskWireRequest {
    var inlinedInput: String {
        attachments.reduce(input) { text, file in
            guard let content = file.text else { return text }
            return text + "\n\nFile: \(file.name)\n" + content
        }
    }
    var contentParts: [[String: Any]] {
        var parts: [[String: Any]] = [["type": "input_text", "text": inlinedInput]]
        for file in attachments {
            if file.mimeType.lowercased().hasPrefix("image/") {
                parts.append(["type": "input_image", "image_url": file.dataURL])
            } else if file.text == nil {
                parts.append(["type": "input_file", "filename": file.name, "file_data": file.dataURL])
            }
        }
        return parts
    }
}
