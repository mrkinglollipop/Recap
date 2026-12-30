import UIKit
import CoreTransferable
import UniformTypeIdentifiers

/// PDF1: a serif title, a four-fact header (date, time and length, place, people), and the summary first. Sections
/// use numbered points with clock times, and follow-ups appear in a table. "Recap with Transcript" adds an appendix on
/// its own page with speaker names and one time per turn. Letter or A4 follows the region. Pagination is
/// `RecapPDFLayout.paginate`: no heading left at the foot of a page, a table that continues repeats its header row.
/// A running title from page 2 and "n of m" in the footer, as before. Colours are fixed, never dynamic, so the
/// file looks the same in any appearance.
enum RecapPDF {
    typealias Layout = RecapPDFLayout

    static func render(_ conversation: RecapConversation, detail: ProcessingStore.RecapDetail, options: RecapPDFLayout.Options = .init(),
                       transcript: [RecapPDFLayout.Line]? = nil, timeZone: TimeZone = .current, locale: Locale = .current) throws -> Data {
        let paper = options.paper(for: locale)
        let content = Layout.contentSize(paper)
        let title = oneLine(conversation.title)
        let builder = RecapPDFBuilder(conversation: conversation, detail: detail, options: options, transcript: transcript,
                              width: content.width, pageHeight: content.height, timeZone: timeZone, locale: locale)
        let blocks = builder.blocks()
        let pages = Layout.paginate(blocks.map(\.unit), pageHeight: content.height)
        guard !blocks.isEmpty, !pages.isEmpty else { throw MadeFileError.couldNotMake }
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [kCGPDFContextTitle as String: title.isEmpty ? "Recap" : title,
                               kCGPDFContextCreator as String: "Recap"]
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: paper.size), format: format)
        return renderer.pdfData { context in
            for (index, page) in pages.enumerated() {
                context.beginPage()
                drawChrome(page: index + 1, of: pages.count, title: title, size: paper.size)
                for placement in page {
                    blocks[placement.unit].draw(CGPoint(x: Layout.side, y: Layout.top + placement.y))
                }
            }
        }
    }

    /// A readable file name: the title with characters that file systems reject removed, never empty.
    static func fileName(_ title: String) -> String {
        let banned = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.newlines).union(.controlCharacters)
        let cleaned = title.components(separatedBy: banned).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return (cleaned.isEmpty ? "Recap" : String(cleaned.prefix(80))) + ".pdf"
    }

    // MARK: - Page chrome

    private static func drawChrome(page: Int, of count: Int, title: String, size: CGSize) {
        let small = UIFont.systemFont(ofSize: 8.5)
        let quietAttributes: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: quiet]
        let side = Layout.side, top = Layout.top, bottom = Layout.bottom
        let rule = UIBezierPath()
        rule.lineWidth = 0.5
        if page > 1 {
            let header = NSAttributedString(string: title, attributes: quietAttributes)
            header.draw(with: CGRect(x: side, y: top - 30, width: size.width - 2 * side, height: 12),
                        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
            rule.move(to: CGPoint(x: side, y: top - 14))
            rule.addLine(to: CGPoint(x: size.width - side, y: top - 14))
        }
        let footerY = size.height - bottom + 28
        rule.move(to: CGPoint(x: side, y: footerY - 10))
        rule.addLine(to: CGPoint(x: size.width - side, y: footerY - 10))
        hairline.setStroke()
        rule.stroke()
        let brand = NSAttributedString(string: "Recap", attributes: [.font: UIFont.systemFont(ofSize: 8.5, weight: .semibold), .foregroundColor: accent])
        brand.draw(at: CGPoint(x: side, y: footerY))
        let number = NSAttributedString(string: "\(page) of \(count)", attributes: quietAttributes)
        number.draw(at: CGPoint(x: size.width - side - number.size().width, y: footerY))
    }

    // MARK: - Shared drawing

    fileprivate static let ink = UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1)
    fileprivate static let quiet = UIColor(red: 0x5E / 255, green: 0x5E / 255, blue: 0x63 / 255, alpha: 1)
    fileprivate static let accent = UIColor(red: 0, green: 0x7A / 255, blue: 1, alpha: 1)
    fileprivate static let hairline = UIColor(white: 0.82, alpha: 1)
    fileprivate static let rowRule = UIColor(white: 0.9, alpha: 1)

    /// New York, Apple's system serif (no font file shipped); the system font if the design is unavailable.
    fileprivate static func serif(_ size: CGFloat, weight: UIFont.Weight = .regular) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = base.fontDescriptor.withDesign(.serif) else { return base }
        return UIFont(descriptor: descriptor, size: size)
    }
    fileprivate static func style(lineSpacing: CGFloat = 2, alignment: NSTextAlignment = .natural) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.lineBreakMode = .byWordWrapping
        style.alignment = alignment
        return style
    }
    fileprivate static func text(_ string: String, _ font: UIFont, _ color: UIColor = ink, lineSpacing: CGFloat = 2,
                                 kern: CGFloat = 0, alignment: NSTextAlignment = .natural) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .kern: kern,
                                                        .paragraphStyle: style(lineSpacing: lineSpacing, alignment: alignment)])
    }
    /// Text with `**bold**` marks shown bold, the way the recap page shows them.
    fileprivate static func emphasized(_ string: String, _ font: UIFont, bold: UIFont, _ color: UIColor = ink, lineSpacing: CGFloat = 2) -> NSMutableAttributedString {
        let parsed = RecapEmphasis.parse(string)
        let result = NSMutableAttributedString(string: parsed.text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style(lineSpacing: lineSpacing)])
        for range in parsed.bold { result.addAttribute(.font, value: bold, range: NSRange(range, in: parsed.text)) }
        return result
    }
    fileprivate static func height(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard text.length > 0 else { return 0 }
        return ceil(text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height)
    }
    fileprivate static func draw(_ text: NSAttributedString, x: CGFloat, y: CGFloat, width: CGFloat) {
        guard text.length > 0 else { return }
        text.draw(with: CGRect(x: x, y: y, width: width, height: height(text, width: width) + 2),
                  options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
    }
    fileprivate static func line(from start: CGPoint, to end: CGPoint, color: UIColor, width: CGFloat = 0.5) {
        let path = UIBezierPath()
        path.lineWidth = width
        path.move(to: start); path.addLine(to: end)
        color.setStroke(); path.stroke()
    }
    /// Long text in pieces no taller than `maxHeight`, cut between words, so a long turn or paragraph can flow
    /// across pages. Short text is one piece.
    fileprivate static func pieces(_ text: NSAttributedString, width: CGFloat, maxHeight: CGFloat) -> [NSAttributedString] {
        var result: [NSAttributedString] = []
        var rest = text
        while height(rest, width: width) > maxHeight {
            let string = rest.string as NSString
            var breaks: [Int] = []
            string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byWords) { _, range, _, _ in
                breaks.append(NSMaxRange(range))
            }
            guard breaks.count > 1 else { break }
            var low = 0, high = breaks.count - 2, best = 0
            while low <= high {
                let middle = (low + high) / 2
                if height(rest.attributedSubstring(from: NSRange(location: 0, length: breaks[middle])), width: width) <= maxHeight {
                    best = middle; low = middle + 1
                } else { high = middle - 1 }
            }
            let cut = breaks[best]
            guard cut > 0, cut < string.length else { break }
            result.append(rest.attributedSubstring(from: NSRange(location: 0, length: cut)))
            let tail = string.substring(from: cut) as NSString
            let first = tail.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted).location
            guard first != NSNotFound else { rest = NSAttributedString(); break }
            rest = rest.attributedSubstring(from: NSRange(location: cut + first, length: string.length - cut - first))
        }
        if rest.length > 0 { result.append(rest) }
        return result
    }
    fileprivate static func oneLine(_ s: String) -> String {
        s.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    /// A list item keeps its own line breaks, so a long point stays one hanging paragraph.
    fileprivate static func bullet(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\u{2028}")
    }
    fileprivate static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0.lowercased()).inserted }
    }
}

/// One unit of the page and how to draw it at its placed origin.
private struct RecapPDFBlock {
    var unit: RecapPDFLayout.Unit
    let draw: (CGPoint) -> Void
}

/// Builds the blocks of one file, measured at the content width. Drawing happens later, inside the PDF context.
private struct RecapPDFBuilder {
    typealias Block = RecapPDFBlock
    let conversation: RecapConversation
    let detail: ProcessingStore.RecapDetail
    let options: RecapPDFLayout.Options
    let transcript: [RecapPDFLayout.Line]?
    let width: CGFloat
    let pageHeight: CGFloat
    let timeZone: TimeZone
    let locale: Locale

    private var quiet: UIColor { RecapPDF.quiet }
    /// The tallest piece long text is cut into, so a page never ends far above its foot.
    private var pieceHeight: CGFloat { pageHeight * 0.4 }

    func blocks() -> [Block] {
        let content = RecapSummaryContent(detail: detail, conversation: conversation)
        let gist = content.gist?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let sections = content.sections.filter { !$0.points.isEmpty && !RecapSummaryContent.isFollowUps($0.id) }
        let followUps = content.sections.filter { !$0.points.isEmpty && RecapSummaryContent.isFollowUps($0.id) }
        let live = detail.items.filter { $0.ownerState != "dropped" && $0.dupOf == nil }
        let topics = RecapPDF.unique(live.compactMap { $0.threadTitle.map(RecapPDF.oneLine) }.filter { !$0.isEmpty })
        let turns = RecapPDFLayout.turns(transcriptLines())
        let parts = RecapPDFLayout.parts(options, hasSummary: gist != nil, sectionCount: sections.count, hasFollowUps: !followUps.isEmpty,
                                         hasTopics: !topics.isEmpty, hasTranscript: !turns.isEmpty)
        var blocks: [Block] = []
        for part in parts {
            switch part {
            case .header: blocks += header()
            case .summary:
                if let gist {
                    let lede = RecapPDF.emphasized(gist, RecapPDF.serif(13.5), bold: RecapPDF.serif(13.5, weight: .bold), lineSpacing: 4)
                    blocks += paragraph(lede, spaceBefore: 18)
                }
            case .sections: for section in sections { blocks += self.section(section) }
            case .followUps:
                for section in followUps {
                    var tableBlocks = table(section)
                    let offset = blocks.count
                    for index in tableBlocks.indices {
                        if let header = tableBlocks[index].unit.tableHeader {
                            tableBlocks[index].unit.tableHeader = header + offset
                        }
                    }
                    blocks += tableBlocks
                }
            case .topics:
                blocks += heading("Topics")
                blocks += paragraph(RecapPDF.text(topics.joined(separator: "  ·  "), .systemFont(ofSize: 11.5)), spaceBefore: 6)
            case .disclaimer:
                blocks += paragraph(RecapPDF.text("AI may misstate. Check the transcript.", .systemFont(ofSize: 8.5), quiet), spaceBefore: 22)
            case .transcript: blocks += appendix(turns)
            }
        }
        return blocks
    }

    // MARK: Header

    private func header() -> [Block] {
        let title = RecapPDF.text(RecapPDF.oneLine(conversation.title), RecapPDF.serif(26, weight: .bold), lineSpacing: 1)
        var blocks = paragraph(title, spaceBefore: 0)
        if let last = blocks.indices.last { blocks[last].unit.keepWithNext = true }
        let facts = RecapPDFLayout.facts(date: dateText(), time: timeText(), place: (detail.placeName ?? conversation.placeName).map(RecapPDF.oneLine),
                                         people: people())
        let gap: CGFloat = 16, column = (width - gap * CGFloat(max(0, facts.count - 1))) / CGFloat(max(1, facts.count))
        let cells = facts.map { fact in
            (label: RecapPDF.text(fact.label.uppercased(), .systemFont(ofSize: 7.5, weight: .semibold), quiet, kern: 0.4),
             value: RecapPDF.text(fact.value, .systemFont(ofSize: 10.5), lineSpacing: 1.5))
        }
        let tallest = cells.map { RecapPDF.height($0.label, width: column) + 3 + RecapPDF.height($0.value, width: column) }.max() ?? 0
        let inset: CGFloat = 9, width = self.width
        blocks.append(Block(unit: .init(height: tallest + 2 * inset, spaceBefore: 12)) { origin in
            RecapPDF.line(from: origin, to: CGPoint(x: origin.x + width, y: origin.y), color: RecapPDF.hairline)
            for (index, cell) in cells.enumerated() {
                let x = origin.x + CGFloat(index) * (column + gap)
                RecapPDF.draw(cell.label, x: x, y: origin.y + inset, width: column)
                RecapPDF.draw(cell.value, x: x, y: origin.y + inset + RecapPDF.height(cell.label, width: column) + 3, width: column)
            }
            let bottom = origin.y + tallest + 2 * inset
            RecapPDF.line(from: CGPoint(x: origin.x, y: bottom), to: CGPoint(x: origin.x + width, y: bottom), color: RecapPDF.hairline)
        })
        return blocks
    }
    private func dateText() -> String {
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEEdMMMMy")
        return formatter.string(from: conversation.start)
    }
    /// "2:14 – 2:52 PM · 38 min"; the length alone when the clock time is not known; nil for text.
    private func timeText() -> String? {
        let length = !conversation.estimated && !conversation.isText && conversation.length >= 60 ? duration(conversation.length) : nil
        guard conversation.timeKnown && !conversation.estimated else { return length }
        let formatter = DateIntervalFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.dateStyle = .none; formatter.timeStyle = .short
        let end = Date(timeIntervalSince1970: Double(conversation.endMilliseconds) / 1000)
        let span = formatter.string(from: conversation.start, to: max(end, conversation.start))
        return [span, length].compactMap { $0 }.joined(separator: " · ")
    }
    private func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? "\(minutes / 60) hr \(minutes % 60) min" : "\(minutes) min"
    }
    /// The people the recap names (never the owner), else the people its items name.
    private func people() -> [String] {
        let named = detail.people.map(\.name)
        let source = named.isEmpty ? detail.items.filter { $0.ownerState != "dropped" && $0.dupOf == nil }.compactMap(\.personName) : named
        return RecapPDF.unique(source.map(RecapPDF.oneLine).filter { !$0.isEmpty })
    }

    // MARK: Text

    private func paragraph(_ text: NSAttributedString, x: CGFloat = 0, spaceBefore: CGFloat) -> [Block] {
        let width = self.width - x
        return RecapPDF.pieces(text, width: width, maxHeight: pieceHeight).enumerated().map { index, piece in
            Block(unit: .init(height: RecapPDF.height(piece, width: width), spaceBefore: index == 0 ? spaceBefore : 0)) { origin in
                RecapPDF.draw(piece, x: origin.x + x, y: origin.y, width: width)
            }
        }
    }
    private func heading(_ title: String) -> [Block] {
        let text = RecapPDF.text(RecapPDF.oneLine(title), .systemFont(ofSize: 12.5, weight: .semibold))
        let width = self.width
        return [Block(unit: .init(height: RecapPDF.height(text, width: width), spaceBefore: 20, keepWithNext: true)) { origin in
            RecapPDF.draw(text, x: origin.x, y: origin.y, width: width)
        }]
    }

    /// A section: its heading (kept with its first point), then numbered points with their clock times at the right.
    private func section(_ section: RecapSummaryContent.Section) -> [Block] {
        var blocks = section.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : heading(section.title)
        // A section of one point (a heading Claude wrote with its paragraph) reads as a paragraph, not "1.".
        let numbered = section.points.count > 1
        let marker: CGFloat = numbered ? 22 : 0, timeColumn: CGFloat = 52
        let textWidth = width - marker - timeColumn, full = width
        for (index, point) in section.points.enumerated() {
            let body = NSMutableAttributedString()
            if let label = point.label.map(RecapPDF.oneLine), !label.isEmpty {
                body.append(RecapPDF.text(label + ": ", .systemFont(ofSize: 11.5, weight: .semibold), lineSpacing: 2.5))
            }
            body.append(RecapPDF.emphasized(RecapPDF.bullet(point.text), .systemFont(ofSize: 11.5), bold: .systemFont(ofSize: 11.5, weight: .semibold), lineSpacing: 2.5))
            if let note = point.attribution.map(RecapPDF.oneLine), !note.isEmpty {
                body.append(RecapPDF.text("  " + note, .systemFont(ofSize: 10), quiet, lineSpacing: 2.5))
            }
            let number = RecapPDF.text("\(index + 1).", .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold), quiet)
            let time = point.moment?.timestamp.map { RecapPDF.text($0, .monospacedDigitSystemFont(ofSize: 9, weight: .regular), quiet, alignment: .right) }
            for (piece, text) in RecapPDF.pieces(body, width: textWidth, maxHeight: pieceHeight).enumerated() {
                let first = piece == 0
                blocks.append(Block(unit: .init(height: RecapPDF.height(text, width: textWidth), spaceBefore: first ? (index == 0 ? 8 : 7) : 0)) { origin in
                    if first {
                        if numbered { RecapPDF.draw(number, x: origin.x, y: origin.y + 0.5, width: marker) }
                        if let time { RecapPDF.draw(time, x: origin.x + full - timeColumn, y: origin.y + 1.5, width: timeColumn) }
                    }
                    RecapPDF.draw(text, x: origin.x + marker, y: origin.y, width: textWidth)
                })
            }
            for sub in point.subpoints {
                let text = RecapPDF.text("–  " + RecapPDF.bullet(sub), .systemFont(ofSize: 10.5), quiet, lineSpacing: 2)
                blocks += paragraph(text, x: marker + 12, spaceBefore: 3)
            }
        }
        return blocks
    }

    // MARK: Commitments table (who said they would do what, no done state)

    private func table(_ section: RecapSummaryContent.Section) -> [Block] {
        var blocks = heading(section.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? RecapSummaryContent.commitments : section.title)
        let box: CGFloat = 0, who: CGFloat = 104, when: CGFloat = 80, gap: CGFloat = 10
        let task = width - box - who - when - 2 * gap, full = width
        let label = { (string: String) in RecapPDF.text(string.uppercased(), .systemFont(ofSize: 7.5, weight: .semibold), RecapPDF.quiet, kern: 0.4) }
        let labels = [label("Commitment"), label("Who"), label("When")]
        let headerHeight = (labels.map { RecapPDF.height($0, width: task) }.max() ?? 0) + 6
        let headerIndex = blocks.count
        blocks.append(Block(unit: .init(height: headerHeight + 1, spaceBefore: 8, keepWithNext: true)) { origin in
            RecapPDF.draw(labels[0], x: origin.x + box, y: origin.y, width: task)
            RecapPDF.draw(labels[1], x: origin.x + box + task + gap, y: origin.y, width: who)
            RecapPDF.draw(labels[2], x: origin.x + box + task + who + 2 * gap, y: origin.y, width: when)
            let y = origin.y + headerHeight
            RecapPDF.line(from: CGPoint(x: origin.x, y: y), to: CGPoint(x: origin.x + full, y: y), color: RecapPDF.quiet, width: 0.75)
        })
        let items = Dictionary(detail.items.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        for point in section.points {
            let item = items[point.id]
            let taskText = RecapPDF.emphasized(RecapPDF.bullet(point.text), .systemFont(ofSize: 11), bold: .systemFont(ofSize: 11, weight: .semibold))
            let whoText = RecapPDF.text(owner(item, point), .systemFont(ofSize: 10), RecapPDF.quiet)
            let whenText = RecapPDF.text(due(item), .systemFont(ofSize: 10), RecapPDF.quiet)
            let inset: CGFloat = 5
            let maximumCellHeight = pageHeight - headerHeight - 1 - 2 * inset
            let taskPieces = RecapPDF.pieces(taskText, width: task, maxHeight: maximumCellHeight)
            let whoPieces = RecapPDF.pieces(whoText, width: who, maxHeight: maximumCellHeight)
            let whenPieces = RecapPDF.pieces(whenText, width: when, maxHeight: maximumCellHeight)
            let pieceCount = max(taskPieces.count, whoPieces.count, whenPieces.count)
            for piece in 0..<pieceCount {
                let taskPiece = piece < taskPieces.count ? taskPieces[piece] : NSAttributedString()
                let whoPiece = piece < whoPieces.count ? whoPieces[piece] : NSAttributedString()
                let whenPiece = piece < whenPieces.count ? whenPieces[piece] : NSAttributedString()
                let cell = max(RecapPDF.height(taskPiece, width: task), RecapPDF.height(whoPiece, width: who),
                               RecapPDF.height(whenPiece, width: when), 12)
                blocks.append(Block(unit: .init(height: cell + 2 * inset, tableHeader: headerIndex)) { origin in
                    let top = origin.y + inset
                    RecapPDF.draw(taskPiece, x: origin.x + box, y: top, width: task)
                    RecapPDF.draw(whoPiece, x: origin.x + box + task + gap, y: top + 0.5, width: who)
                    RecapPDF.draw(whenPiece, x: origin.x + box + task + who + 2 * gap, y: top + 0.5, width: when)
                    let bottom = origin.y + cell + 2 * inset
                    RecapPDF.line(from: CGPoint(x: origin.x, y: bottom), to: CGPoint(x: origin.x + full, y: bottom), color: RecapPDF.rowRule)
                })
            }
        }
        return blocks
    }
    private func owner(_ item: ProcessingStore.Item?, _ point: RecapSummaryContent.Point) -> String {
        guard let item else { return point.attribution.map(RecapPDF.oneLine) ?? "" }
        if item.direction == "i_owe" { return "You" }
        return (item.followUpOwner ?? item.personName).map(RecapPDF.oneLine) ?? ""
    }
    /// The follow-up's own due date, shown as a short date when it is one; free text as it was said.
    private func due(_ item: ProcessingStore.Item?) -> String {
        guard let raw = item?.dueDate.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return "" }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX"); parser.timeZone = timeZone; parser.dateFormat = "yyyy-MM-dd"
        guard raw.count == 10, let date = parser.date(from: raw) else { return raw }
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("EEEdMMM")
        return formatter.string(from: date)
    }

    // MARK: Transcript appendix

    /// The lines with their speakers when the file was given them (read from the database by the share), else the
    /// card's own lines, whose imported "Name: " labels still name the speaker.
    private func transcriptLines() -> [RecapPDFLayout.Line] {
        if let transcript { return transcript }
        return conversation.lines.map { RecapPDFLayout.Line(speaker: nil, start: Int64(($0.start * 1000).rounded()), text: RecapPDF.oneLine($0.text)) }
    }
    private func clock(_ start: Int64) -> String? {
        guard !conversation.estimated else { return nil }
        guard conversation.timeKnown else {
            let seconds = max(0, Int((start - conversation.startMilliseconds) / 1000))
            return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
                : String(format: "%d:%02d", seconds / 60, seconds % 60)
        }
        return TranscriptTimestamp.clock(Date(timeIntervalSince1970: Double(start) / 1000), timeZone: timeZone, locale: locale)
    }
    private func appendix(_ turns: [RecapPDFLayout.Turn]) -> [Block] {
        let title = NSMutableAttributedString()
        title.append(RecapPDF.text("APPENDIX\n", .systemFont(ofSize: 7.5, weight: .semibold), quiet, kern: 0.4))
        title.append(RecapPDF.text("Transcript\n", RecapPDF.serif(20, weight: .bold), lineSpacing: 1))
        let subtitle = [RecapPDF.oneLine(conversation.title), dateText(), timeText()].compactMap { $0?.nilIfEmpty }.joined(separator: " · ")
        title.append(RecapPDF.text(subtitle, .systemFont(ofSize: 9.5), quiet))
        let width = self.width
        var blocks = [Block(unit: .init(height: RecapPDF.height(title, width: width), pageBreakBefore: true)) { origin in
            RecapPDF.draw(title, x: origin.x, y: origin.y, width: width)
        }]
        blocks[0].unit.keepWithNext = true
        let speakerColumn: CGFloat = 88, gap: CGFloat = 10
        let textWidth = width - speakerColumn - gap
        for (index, turn) in turns.enumerated() {
            let who = NSMutableAttributedString()
            if let speaker = turn.speaker.map(RecapPDF.oneLine), !speaker.isEmpty {
                who.append(RecapPDF.text(speaker, .systemFont(ofSize: 9.5, weight: .semibold)))
            }
            if let time = clock(turn.start) {
                who.append(RecapPDF.text((who.length > 0 ? "\n" : "") + time, .monospacedDigitSystemFont(ofSize: 8.5, weight: .regular), quiet))
            }
            let words = RecapPDF.text(turn.text, .systemFont(ofSize: 10.5), lineSpacing: 2.5)
            let whoHeight = RecapPDF.height(who, width: speakerColumn)
            for (piece, text) in RecapPDF.pieces(words, width: textWidth, maxHeight: pieceHeight).enumerated() {
                let first = piece == 0
                let height = max(RecapPDF.height(text, width: textWidth), first ? whoHeight : 0)
                blocks.append(Block(unit: .init(height: height, spaceBefore: first ? (index == 0 ? 14 : 9) : 2)) { origin in
                    if first { RecapPDF.draw(who, x: origin.x, y: origin.y + 1, width: speakerColumn) }
                    RecapPDF.draw(text, x: origin.x + speakerColumn + gap, y: origin.y, width: textWidth)
                })
            }
        }
        return blocks
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Cheap to construct in a menu. Lays out the PDF only when a share consumer asks for it, off main,
/// and writes it to a temporary folder under a readable name.
struct RecapPDFShare: Transferable {
    let conversation: RecapConversation
    let detail: ProcessingStore.RecapDetail
    /// Home's hold menu has no loaded recap: with a database the recap is read when the file is asked for.
    var database: RecapDatabase? = nil
    /// "Recap with Transcript": the transcript follows as an appendix, with the speakers' names.
    var includeTranscript = false

    func prepared() async throws -> URL {
        let conversation = conversation, detail = detail, database = database, includeTranscript = includeTranscript
        let data = try await Task.detached(priority: .userInitiated) {
            let loaded = try database.map { try ProcessingStore(database: $0).recapDetail(for: conversation) } ?? detail
            var transcriptDatabase = database
            if includeTranscript && transcriptDatabase == nil {
                transcriptDatabase = try? RecapStorage.shared.get().database
            }
            let lines = includeTranscript ? Self.speakerLines(conversation, database: transcriptDatabase) : nil
            return try RecapPDF.render(conversation, detail: loaded, options: .init(includeTranscript: includeTranscript), transcript: lines)
        }.value
        // Each share gets its own folder, so preparing another recap never deletes a file a share sheet or extension
        // is still reading. Folders older than an hour are swept, so shares do not pile up in temporary storage.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recap-share", isDirectory: true)
            .appendingPathComponent("pdf", isDirectory: true)
        let cutoff = Date().addingTimeInterval(-3600)
        for old in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let modified = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? FileManager.default.removeItem(at: old) }
        }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(RecapPDF.fileName(conversation.presentedTitle + (includeTranscript ? " with Transcript" : "")))
        try data.write(to: url, options: .atomic)
        return url
    }

    /// The conversation's lines as the recap page labels them (`SpeakerStore.label`: a name, "Me" or "Voice N").
    /// nil, so the card's own lines are used, for a folded ongoing talk or when the store cannot be read.
    static func speakerLines(_ conversation: RecapConversation, database: RecapDatabase?) -> [RecapPDFLayout.Line]? {
        guard let database, let id = conversation.conversationID, conversation.foldedConversationIDs.count < 2 else { return nil }
        do {
            let transcript = try database.queue.read { db in try ConversationTranscript.read(db, conversationID: id, store: ProcessingStore(database: database)) }
            guard let lines = transcript?.lines, !lines.isEmpty else { return nil }
            return lines.map { RecapPDFLayout.Line(speaker: $0.speaker, start: $0.startTime, text: $0.text) }
        } catch { return nil }
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .pdf) { item in
            let url = try await item.prepared()
            return SentTransferredFile(url)
        }
    }
}
