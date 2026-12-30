import Foundation

/// BOLD1: the recap gist marks the few details a skimming reader needs with `**double asterisks**`.
/// The recap page shows them bold; every plain-text surface (Home rows, Versions, Siri, people and
/// topic lists) shows the words without the markers. A marker left unpaired (a gist cut at its
/// length limit) or wrapping nothing is dropped, so no surface ever shows stray asterisks.
enum RecapEmphasis {
    /// The text without markers, and the ranges in it that were marked bold.
    struct Parsed: Equatable {
        let text: String
        let bold: [Range<String.Index>]
    }

    static func parse(_ text: String) -> Parsed {
        guard text.contains("**") else { return Parsed(text: text, bold: []) }
        var plain = ""
        var bold: [Range<String.Index>] = []
        var spans: [(start: Int, end: Int)] = []
        var rest = text[...]
        while let open = rest.range(of: "**") {
            let afterOpen = rest[open.upperBound...]
            guard let close = afterOpen.range(of: "**") else { break }
            let inner = afterOpen[..<close.lowerBound]
            plain += rest[..<open.lowerBound]
            if inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || inner.contains("\n") {
                // Not emphasis: keep the words, drop the markers.
                plain += inner
            } else {
                let start = plain.utf16.count
                plain += inner
                spans.append((start, plain.utf16.count))
            }
            rest = afterOpen[close.upperBound...]
        }
        plain += rest.replacingOccurrences(of: "**", with: "")
        let length = plain.utf16.count
        for span in spans where span.start < span.end && span.end <= length {
            bold.append(String.Index(utf16Offset: span.start, in: plain)..<String.Index(utf16Offset: span.end, in: plain))
        }
        return Parsed(text: plain, bold: bold)
    }

    /// The words only, for any surface that does not show bold.
    static func plain(_ text: String) -> String { parse(text).text }

    /// A plain `AttributedString` with the marked ranges bold.
    static func attributed(_ text: String) -> AttributedString {
        let parsed = parse(text)
        var result = AttributedString()
        var cursor = parsed.text.startIndex
        for range in parsed.bold {
            result += AttributedString(String(parsed.text[cursor..<range.lowerBound]))
            result += strong(String(parsed.text[range]))
            cursor = range.upperBound
        }
        result += AttributedString(String(parsed.text[cursor...]))
        return result
    }

    static func strong(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        value.inlinePresentationIntent = .stronglyEmphasized
        return value
    }
}
