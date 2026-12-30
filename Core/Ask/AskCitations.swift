import Foundation

/// An anchor's identity for de-duplication: segment, start and end (the quote is not part of it).
struct AnchorKey: Hashable {
    let segmentID: Int64
    let start: Int64
    let end: Int64
    init(_ anchor: AskStore.Anchor) { segmentID = anchor.segmentID; start = anchor.startTime; end = anchor.endTime }
    init(segmentID: Int64, start: Int64, end: Int64) { self.segmentID = segmentID; self.start = start; self.end = end }
}

/// Citation markers in text, counted in Unicode scalars (decision 10). A marker is `[` then one or more refs
/// (the prefix letter and digits) separated by commas or spaces, then `]`: `[s3]`, `[s3, s7]`.
enum AskMarkers {
    struct Marker {
        let range: Range<Int>
        let ids: [String]
    }

    static func find(_ text: [Unicode.Scalar], prefix: Unicode.Scalar) -> [Marker] {
        var markers: [Marker] = []
        var index = 0
        while index < text.count {
            guard text[index] == "[", let marker = marker(in: text, at: index, prefix: prefix) else { index += 1; continue }
            markers.append(marker)
            index = marker.range.upperBound
        }
        return markers
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }

    private static func marker(in text: [Unicode.Scalar], at start: Int, prefix: Unicode.Scalar) -> Marker? {
        var index = start + 1
        var ids: [String] = []
        while true {
            guard index < text.count, text[index] == prefix else { return nil }
            var end = index + 1
            while end < text.count, isDigit(text[end]) { end += 1 }
            guard end > index + 1 else { return nil }
            ids.append(String(String.UnicodeScalarView(text[index..<end])))
            index = end
            while index < text.count, text[index] == " " { index += 1 }
            guard index < text.count else { return nil }
            if text[index] == "]" { return Marker(range: start..<(index + 1), ids: ids) }
            guard text[index] == "," else { return nil }
            index += 1
            while index < text.count, text[index] == " " { index += 1 }
        }
    }

    /// Every marker becomes one `[x]` per mapped ref (each once, in order). A marker with no mapped ref is
    /// removed with the one space directly before it, if there is one.
    static func rewrite(_ text: [Unicode.Scalar], prefix: Unicode.Scalar, map: (String) -> String?) -> [Unicode.Scalar] {
        var output: [Unicode.Scalar] = []
        var index = 0
        for marker in find(text, prefix: prefix) {
            output.append(contentsOf: text[index..<marker.range.lowerBound])
            var seen = Set<String>()
            let mapped = marker.ids.compactMap(map).filter { seen.insert($0).inserted }
            if mapped.isEmpty {
                if output.last == " " { output.removeLast() }
            } else {
                for ref in mapped { output.append(contentsOf: "[\(ref)]".unicodeScalars) }
            }
            index = marker.range.upperBound
        }
        output.append(contentsOf: text[index...])
        return output
    }

    static func string(_ scalars: [Unicode.Scalar]) -> String { String(String.UnicodeScalarView(scalars)) }
}

enum AskCitations {
    static func rewrite(_ text: String, refs: [String: AskStore.Anchor]) -> (text: String, sources: [AskStore.Anchor]) {
        var anchors: [AskStore.Anchor] = [], numbers: [AnchorKey: String] = [:]
        let output = AskMarkers.rewrite(Array(text.unicodeScalars), prefix: "s") { ref in
            guard let anchor = refs[ref] else { return nil }
            let key = AnchorKey(anchor)
            if let number = numbers[key] { return number }
            anchors.append(anchor)
            let number = "a\(anchors.count)"; numbers[key] = number
            return number
        }
        return (AskMarkers.string(output), anchors)
    }
    static func strip(_ text: String) -> String {
        var result = Array(text.unicodeScalars)
        for prefix: Unicode.Scalar in ["a", "s"] { result = AskMarkers.rewrite(result, prefix: prefix) { _ in nil } }
        return AskMarkers.string(result)
    }
}
