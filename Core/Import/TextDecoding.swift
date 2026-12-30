import Foundation

/// Slice IM1. Bytes to clean text. Pure: no file, network or clock access.
///
/// Encoding order (IM1 fix3). Each step is tried in turn and the first plausible reading wins; when none is
/// plausible the bytes are refused ("This file isn't text Recap can read."), never guessed:
/// 1. A byte-order mark (UTF-32 LE/BE, UTF-8, UTF-16 LE/BE) decides alone: strict decoding in that encoding, or refusal.
/// 2. No mark and a NUL byte: refused (BOM-less UTF-16/32, or binary).
/// 3. Strict UTF-8.
/// 4. Windows-1252, plausible only when every byte is assigned (not 81, 8D, 8F, 90, 9D) and the bytes hold no
///    mojibake signature (`hasMojibakeSignature`).
/// Every reading must then pass `looksLikeText` (not plainly binary).
/// Mac Roman, Latin-1 as C1 controls, Shift-JIS and the other legacy encodings are not candidates.
enum TextDecoding {
    enum Reading: Equatable { case utf32LE, utf32BE, utf8BOM, utf16LE, utf16BE, utf8, windows1252 }

    /// Decodes `data` to a string with no cleaning applied. Throws `.notReadableText` when no supported reading is
    /// plausible. Empty data decodes to an empty string.
    static func decode(_ data: Data) throws -> String { try decodeReporting(data).text }

    /// `decode`, also naming the reading that won (for tests of the order).
    static func decodeReporting(_ data: Data) throws -> (text: String, reading: Reading) {
        if data.isEmpty { return ("", .utf8) }
        let bytes = [UInt8](data)
        let result: (text: String, reading: Reading)
        if let bomDecoded = try decodeWithBOM(bytes) {
            result = bomDecoded
        } else if bytes.contains(0) {
            throw ImportTextError.notReadableText
        } else if let strict = String(validating: bytes, as: UTF8.self) {
            result = (strict, .utf8)
        } else if let legacy = windows1252(bytes) {
            result = (legacy, .windows1252)
        } else {
            throw ImportTextError.notReadableText
        }
        guard looksLikeText(result.text) else { throw ImportTextError.notReadableText }
        return result
    }

    /// The Windows-1252 reading, or nil when it is not plausible: an unassigned byte, or a mojibake signature.
    static func windows1252(_ bytes: [UInt8]) -> String? {
        guard !hasMojibakeSignature(bytes) else { return nil }
        var scalars = String.UnicodeScalarView()
        for byte in bytes {
            if (0x80...0x9F).contains(byte) {
                let value = cp1252High[Int(byte - 0x80)]
                guard value != 0, let scalar = Unicode.Scalar(value) else { return nil }
                scalars.append(scalar)
            } else {
                scalars.append(Unicode.Scalar(byte))
            }
        }
        return String(scalars)
    }

    /// Windows-1252 bytes 0x80...0x9F; 0 marks the five unassigned bytes. 0xA0...0xFF equal Latin-1.
    private static let cp1252High: [UInt32] = [
        0x20AC, 0, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017D, 0,
        0, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0, 0x017E, 0x0178,
    ]

    /// Closing punctuation that real Windows-1252 text writes straight after a letter: … ’ ” › » – — and NBSP.
    private static let closingAfterLetter: Set<UInt8> = [0x85, 0x92, 0x94, 0x9B, 0xBB, 0x96, 0x97, 0xA0]

    /// True when `bytes` hold a well-formed UTF-8 multibyte sequence (RFC 3629) whose Windows-1252 reading is not
    /// "an accented letter followed by closing punctuation". That is how UTF-8 looks when read as Windows-1252
    /// ("Ã©" for é, "â€™" for ’, "ðŸ˜€" for an emoji), and real Windows-1252 text does not write it. One such
    /// sequence decides; sequences that do read as letter-plus-punctuation ("É…" is C9 85, "Ü’" is DC 92) are no
    /// evidence either way, however many there are. Ã (C3) is a letter like any other ("AMANHÃ…" is real
    /// Portuguese), so "Ã©" is caught by its © and "Ã…" passes. The lead is not a letter-plus-punctuation start when
    /// it is Â (C2), which no Windows-1252 language writes before punctuation and whose UTF-8 "Â " is the commonest
    /// NBSP mojibake, or × (D7) / ÷ (F7).
    static func hasMojibakeSignature(_ bytes: [UInt8]) -> Bool {
        let n = bytes.count
        func continuation(_ index: Int, _ range: ClosedRange<UInt8> = 0x80...0xBF) -> Bool { index < n && range.contains(bytes[index]) }
        func sequenceLength(at i: Int) -> Int {
            switch bytes[i] {
            case 0xC2...0xDF: return continuation(i + 1) ? 2 : 0
            case 0xE0: return continuation(i + 1, 0xA0...0xBF) && continuation(i + 2) ? 3 : 0
            case 0xE1...0xEC, 0xEE...0xEF: return continuation(i + 1) && continuation(i + 2) ? 3 : 0
            case 0xED: return continuation(i + 1, 0x80...0x9F) && continuation(i + 2) ? 3 : 0
            case 0xF0: return continuation(i + 1, 0x90...0xBF) && continuation(i + 2) && continuation(i + 3) ? 4 : 0
            case 0xF1...0xF3: return continuation(i + 1) && continuation(i + 2) && continuation(i + 3) ? 4 : 0
            case 0xF4: return continuation(i + 1, 0x80...0x8F) && continuation(i + 2) && continuation(i + 3) ? 4 : 0
            default: return 0
            }
        }
        var i = 0
        while i < n {
            guard bytes[i] >= 0xC2, case let length = sequenceLength(at: i), length > 0 else { i += 1; continue }
            let lead = bytes[i]
            let leadIsLetter = lead != 0xC2 && lead != 0xD7 && lead != 0xF7
            if !leadIsLetter || !bytes[(i + 1)..<(i + length)].allSatisfy(closingAfterLetter.contains) { return true }
            i += length
        }
        return false
    }

    /// Hygiene for decoded text: LF line endings, NFC, non-breaking and other Unicode spaces replaced by a plain
    /// space, invisible formatting and control characters dropped (ZWNJ and ZWJ kept unless between two ASCII
    /// characters), trailing and leading spaces trimmed on each line, runs of
    /// blank lines collapsed to one, and leading and trailing blank lines removed.
    static func clean(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var previousWasCR = false
        let input = Array(text.unicodeScalars)
        for (position, scalar) in input.enumerated() {
            let value = scalar.value
            if previousWasCR {
                previousWasCR = false
                if value == 0x0A { continue }
            }
            switch value {
            case 0x0D:
                scalars.append("\n"); previousWasCR = true
            case 0x0A, 0x2028, 0x2029, 0x85:
                scalars.append("\n")
            case 0x09, 0x0B, 0x0C, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000:
                scalars.append(" ")
            case 0x200C, 0x200D:
                // ZWNJ and ZWJ carry meaning in Persian, Indic scripts and emoji sequences, so they stay. They are
                // dropped only between two ASCII characters, where they can only be copy-and-paste debris.
                let beforeIsASCII = position > 0 && input[position - 1].isASCII
                let afterIsASCII = position + 1 < input.count && input[position + 1].isASCII
                if !(beforeIsASCII && afterIsASCII) { scalars.append(scalar) }
            case 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF, 0xAD, 0x61C:
                continue
            case 0x00...0x1F, 0x7F...0x9F:
                continue
            default:
                scalars.append(scalar)
            }
        }
        let normalized = String(scalars).precomposedStringWithCanonicalMapping
        var output: [String] = []
        var lastBlank = true // swallows leading blank lines
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = trimSpaces(rawLine)
            if line.isEmpty {
                if !lastBlank { output.append("") }
                lastBlank = true
            } else {
                output.append(line)
                lastBlank = false
            }
        }
        while output.last == "" { output.removeLast() }
        return output.joined(separator: "\n")
    }

    // MARK: Encoding

    private static func decodeWithBOM(_ bytes: [UInt8]) throws -> (text: String, reading: Reading)? {
        func hasPrefix(_ prefix: [UInt8]) -> Bool { bytes.count >= prefix.count && Array(bytes[0..<prefix.count]) == prefix }
        // UTF-32 LE starts with the UTF-16 LE mark, so it is checked first.
        if hasPrefix([0xFF, 0xFE, 0x00, 0x00]) { return (try utf32(bytes.dropFirst(4), bigEndian: false), .utf32LE) }
        if hasPrefix([0x00, 0x00, 0xFE, 0xFF]) { return (try utf32(bytes.dropFirst(4), bigEndian: true), .utf32BE) }
        if hasPrefix([0xEF, 0xBB, 0xBF]) {
            guard let s = String(validating: bytes.dropFirst(3), as: UTF8.self) else { throw ImportTextError.notReadableText }
            return (s, .utf8BOM)
        }
        if hasPrefix([0xFF, 0xFE]) { return (try utf16(bytes.dropFirst(2), bigEndian: false), .utf16LE) }
        if hasPrefix([0xFE, 0xFF]) { return (try utf16(bytes.dropFirst(2), bigEndian: true), .utf16BE) }
        return nil
    }

    private static func utf16(_ body: ArraySlice<UInt8>, bigEndian: Bool) throws -> String {
        guard body.count % 2 == 0 else { throw ImportTextError.notReadableText }
        var units: [UInt16] = []
        units.reserveCapacity(body.count / 2)
        var index = body.startIndex
        while index < body.endIndex {
            let a = UInt16(body[index]), b = UInt16(body[index + 1])
            units.append(bigEndian ? (a << 8 | b) : (b << 8 | a))
            index += 2
        }
        guard let s = String(validating: units, as: UTF16.self) else { throw ImportTextError.notReadableText }
        return s
    }

    private static func utf32(_ body: ArraySlice<UInt8>, bigEndian: Bool) throws -> String {
        guard body.count % 4 == 0 else { throw ImportTextError.notReadableText }
        var units: [UInt32] = []
        units.reserveCapacity(body.count / 4)
        var index = body.startIndex
        while index < body.endIndex {
            let b0 = UInt32(body[index]), b1 = UInt32(body[index + 1]), b2 = UInt32(body[index + 2]), b3 = UInt32(body[index + 3])
            units.append(bigEndian ? (b0 << 24 | b1 << 16 | b2 << 8 | b3) : (b3 << 24 | b2 << 16 | b1 << 8 | b0))
            index += 4
        }
        guard let s = String(validating: units, as: UTF32.self) else { throw ImportTextError.notReadableText }
        return s
    }

    /// Plainly binary data decoded "successfully" by a permissive single-byte encoding is still not text. A
    /// literal U+FFFD in text that was valid UTF-8 (or BOM-marked Unicode) is a character the file holds, not a
    /// lossy conversion by us, so it is allowed. The Windows-1252 reading never produces one.
    private static func looksLikeText(_ text: String) -> Bool {
        var total = 0, controls = 0
        for scalar in text.unicodeScalars {
            total += 1
            let v = scalar.value
            if v == 0 { return false }
            if (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || (0x7F...0x9F).contains(v) { controls += 1 }
        }
        return controls == 0 || controls * 20 <= total
    }

    private static func trimSpaces(_ line: Substring) -> String {
        var slice = line
        while slice.first == " " { slice.removeFirst() }
        while slice.last == " " { slice.removeLast() }
        return String(slice)
    }
}
