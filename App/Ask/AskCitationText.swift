import Foundation

/// Refs are transport/storage identifiers. Only human source labels enter rendered markdown.
struct AskCitationText {
    let markdown: String
    let sharingText: String
    let sources: [AskStore.Source]
    init(_ text: String, sources available: [AskStore.Source]) {
        var used: Set<String> = [], shown: [AskStore.Source] = []
        var shared = ""
        var output = text
        // Finished answers use aN; remove any unresolved sN marker as well.
        let scalars = Array(text.unicodeScalars)
        let markers = (AskMarkers.find(scalars, prefix: "a") + AskMarkers.find(scalars, prefix: "s")).sorted { $0.range.lowerBound < $1.range.lowerBound }
        var index = 0
        output = ""
        for marker in markers {
            let preceding = AskMarkers.string(Array(scalars[index..<marker.range.lowerBound]))
            output += preceding; shared += preceding
            for ref in marker.ids {
                guard let source = available.first(where: { $0.ref == ref }), let label = source.citationLabel else { continue }
                let identity = "\(source.segmentID):\(source.startTime):\(source.endTime)"
                guard used.insert(identity).inserted else { continue }
                let escaped = label.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
                output += "[\(escaped)](recap-source://moment/\(shown.count))"
                shared += label
                shown.append(source)
            }
            index = marker.range.upperBound
        }
        markdown = output + AskMarkers.string(Array(scalars[index...]))
        sharingText = shared + AskMarkers.string(Array(scalars[index...]))
        sources = shown
    }
    func source(for url: URL) -> AskStore.Source? {
        guard url.scheme == "recap-source", url.host == "moment", let index = Int(url.lastPathComponent), sources.indices.contains(index) else { return nil }
        return sources[index]
    }
}
