import SwiftUI

/// FMT1: a prose section follows the owner's Recap Style. Paragraphs use the full width.
/// Each citation links to audio: a raised timestamp in Turabian or a parenthetical timestamp in APA.
struct RecapProseView: View {
    let blocks: [RecapProseText.Block]
    let style: RecapWritingStyle

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.medium) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let text):
                    Text(text).font(.body).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .quote(let text):
                    // A block quotation: set in from the left, a step smaller, no quotation marks.
                    Text(text).font(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, RecapSpacing.large).frame(maxWidth: .infinity, alignment: .leading)
                case .list(let entries):
                    VStack(alignment: .leading, spacing: RecapSpacing.xSmall + 2) {
                        ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                            HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
                                Text("\(index + 1).").monospacedDigit().foregroundStyle(.recapQuiet).accessibilityHidden(true)
                                Text(entry).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.font(.body).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// FMT1: builds a prose section's attributed text. Not a view, so the recap can build it off the main actor.
enum RecapProseText {
    enum Block: Hashable {
        case paragraph(AttributedString)
        case quote(AttributedString)
        case list([AttributedString])
    }

    static let citeScheme = "recap-cite"
    static func citeURL(_ uid: String) -> URL? {
        URL(string: citeScheme + "://" + (uid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? uid))
    }
    /// The item a citation link names, or nil for any other link.
    static func citedID(_ url: URL) -> String? {
        guard url.scheme == citeScheme, let host = url.host(percentEncoded: true) else { return nil }
        return host.removingPercentEncoding ?? host
    }

    /// A stored body as blocks ready to draw. `render` turns plain text into the recap's attributed text (names, bold).
    static func blocks(_ body: String, style: RecapWritingStyle, linked: Bool,
                       moments: [String: RecapSummaryContent.Moment?],
                       render: (String) -> AttributedString) -> [Block] {
        RecapProse.blocks(body).compactMap { block -> Block? in
            switch block {
            case .paragraph(let lead, let text):
                var value = lead.map { runIn($0, style: style) } ?? AttributedString()
                value += inline(text, style: style, moments: moments, render: render)
                return value.characters.isEmpty ? nil : .paragraph(value)
            case .quote(let text):
                let value = inline(text, style: style, moments: moments, render: render)
                return value.characters.isEmpty ? nil : .quote(value)
            case .list(let entries):
                let values = entries.map { inline($0, style: style, moments: moments, render: render) }.filter { !$0.characters.isEmpty }
                return values.isEmpty ? nil : .list(values)
            }
        }
    }

    /// A run-in heading: bold italic in Turabian, bold in APA, closed with a period.
    static func runIn(_ lead: String, style: RecapWritingStyle) -> AttributedString {
        var text = lead.trimmingCharacters(in: .whitespaces)
        if let last = text.last, !".?!".contains(last) { text = (last == ":" ? String(text.dropLast()) : text) + "." }
        var value = AttributedString(text + " ")
        value.inlinePresentationIntent = style == .turabian ? [.stronglyEmphasized, .emphasized] : .stronglyEmphasized
        return value
    }

    /// Text with its citations as links. Turabian puts the mark after the sentence's punctuation; APA puts the
    /// parenthetical before it, as each style does. The space before a mark never breaks, so a mark stays on the line
    /// of the words it cites instead of starting the next line.
    static func inline(_ raw: String, style: RecapWritingStyle, moments: [String: RecapSummaryContent.Moment?],
                       render: (String) -> AttributedString) -> AttributedString {
        let text = RecapProse.placingPunctuation(raw, before: style == .turabian)
        var result = AttributedString()
        var pending: [String] = []
        func flush() {
            let cited = pending.compactMap { uid in (moments[uid] ?? nil).map { (uid, citeTime($0)) } }
            pending = []
            guard !cited.isEmpty else { return }
            switch style {
            case .turabian:
                for (index, cite) in cited.enumerated() {
                    result += mark((index == 0 ? "\u{202F}" : ",\u{202F}"), link: nil)
                    result += mark(cite.1, link: citeURL(cite.0))
                }
            case .apa:
                let space = (result.characters.last.map { $0.isWhitespace } ?? true) ? "" : "\u{00A0}"
                result += AttributedString(space + "(")
                for (index, cite) in cited.enumerated() {
                    if index > 0 { result += AttributedString(", ") }
                    var time = AttributedString(cite.1)
                    time.link = citeURL(cite.0)
                    result += time
                }
                result += AttributedString(")")
            }
        }
        for run in RecapProse.runs(text) {
            switch run {
            case .cite(let uid): pending.append(uid)
            case .text(let piece):
                flush()
                result += render(piece)
            }
        }
        flush()
        return result
    }

    /// Turabian's footnote-style mark: small tinted digits raised off the baseline.
    private static func mark(_ text: String, link: URL?) -> AttributedString {
        var value = AttributedString(text)
        value.font = .caption.weight(.medium).monospacedDigit()
        value.baselineOffset = 6
        value.foregroundColor = .accentColor
        value.link = link
        return value
    }

    /// The mark's text: the clock time without AM or PM ("11:22"), or the place in the recording.
    static func citeTime(_ moment: RecapSummaryContent.Moment) -> String {
        let time = moment.timestamp ?? recapClock(moment.offset)
        for suffix in [" AM", " PM", "\u{202F}AM", "\u{202F}PM"] where time.hasSuffix(suffix) { return String(time.dropLast(suffix.count)) }
        return time
    }
    /// A list entry's time mark: footnote-style in Turabian, a parenthetical "(11:22)" in APA.
    /// `link` plays the moment from the mark itself, on a line whose words hold their own links (NAME1).
    static func citeMark(_ time: String?, style: RecapWritingStyle, link: URL? = nil) -> AttributedString {
        guard let time, !time.isEmpty else { return AttributedString() }
        if style == .turabian {
            var value = mark("\u{202F}", link: nil)
            value += mark(time, link: link)
            return value
        }
        var value = AttributedString("\u{00A0}(")
        var digits = AttributedString(time)
        digits.link = link
        value += digits + AttributedString(")")
        value.foregroundColor = .accentColor
        return value
    }
}

/// FMT1: a recap section's heading in the owner's Recap Style. Turabian: a plain sentence-case heading at the left.
/// APA: centered, bold, Title Case. Either is larger than the text under it, never small capitals.
struct RecapArticleHeading: View {
    let title: String
    let style: RecapWritingStyle
    init(_ title: String, style: RecapWritingStyle) { self.title = title; self.style = style }
    var body: some View {
        Group {
            if style == .apa {
                Text(RecapWritingStyle.titleCase(title)).font(.title3.bold()).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                Text(title).font(.title3.weight(.semibold))
            }
        }
        .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(title).accessibilityAddTraits(.isHeader)
    }
}
