import Foundation
import CoreGraphics

/// Small additions G: the layout decisions of the "Document" recap PDF, kept apart from drawing so they can be
/// tested without UIKit: the paper size for the iPhone's region, which parts a file has for each Share item, the
/// four-fact header, speaker turns for the transcript appendix, and pagination (no heading left alone at the foot
/// of a page, a table that continues on the next page repeats its header row, the appendix starts a page).
enum RecapPDFLayout {
    enum Paper: String, Equatable, CaseIterable {
        case letter, a4
        /// Points: US Letter is 8.5 × 11 in, A4 is 210 × 297 mm.
        var size: CGSize { self == .letter ? CGSize(width: 612, height: 792) : CGSize(width: 595.28, height: 841.89) }
        /// Regions whose standard paper is Letter, as the system's own print defaults follow (North America, the
        /// Philippines and the Letter-using parts of Central and South America). Everywhere else uses A4.
        static let letterRegions: Set<String> = ["US", "CA", "MX", "PH", "PR", "CL", "CO", "CR", "DO", "GT", "PA", "SV", "VE", "NI", "HN"]
        static func forRegion(_ code: String?) -> Paper {
            guard let code, !code.isEmpty else { return .a4 }
            return letterRegions.contains(code.uppercased()) ? .letter : .a4
        }
        static func forLocale(_ locale: Locale) -> Paper { forRegion(locale.region?.identifier) }
    }

    /// Page margins, in points, the same on both papers.
    static let side: CGFloat = 60, top: CGFloat = 64, bottom: CGFloat = 64
    static func contentSize(_ paper: Paper) -> CGSize {
        CGSize(width: paper.size.width - 2 * side, height: paper.size.height - top - bottom)
    }

    /// What one Share item asks for. The transcript is off unless "Recap with Transcript" was chosen; the paper
    /// follows the region of the locale the file is made in unless a caller sets it.
    struct Options: Equatable {
        var includeTranscript = false
        var paper: Paper? = nil
        func paper(for locale: Locale) -> Paper { paper ?? .forLocale(locale) }
    }

    /// The parts of the file, in the order they are set.
    enum Part: Equatable {
        case header, summary, sections, followUps, topics, disclaimer, transcript
    }
    static func parts(_ options: Options, hasSummary: Bool, sectionCount: Int, hasFollowUps: Bool, hasTopics: Bool, hasTranscript: Bool) -> [Part] {
        var parts: [Part] = [.header]
        if hasSummary { parts.append(.summary) }
        if sectionCount > 0 { parts.append(.sections) }
        if hasFollowUps { parts.append(.followUps) }
        if hasTopics { parts.append(.topics) }
        // The disclaimer belongs to what Claude wrote; a file with no recap text has nothing to qualify.
        if hasSummary || sectionCount > 0 || hasFollowUps { parts.append(.disclaimer) }
        if options.includeTranscript && hasTranscript { parts.append(.transcript) }
        return parts
    }

    /// One labelled column of the header.
    struct Fact: Equatable {
        let label: String
        let value: String
    }
    /// Date, time and length, place, people: whichever are known, in that order.
    static func facts(date: String, time: String?, place: String?, people: [String]) -> [Fact] {
        func clean(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        var result = [Fact(label: "Date", value: date)]
        if let time = clean(time) { result.append(Fact(label: "Time", value: time)) }
        if let place = clean(place) { result.append(Fact(label: "Place", value: place)) }
        let names = people.compactMap(clean)
        if !names.isEmpty { result.append(Fact(label: names.count == 1 ? "With" : "People", value: names.joined(separator: ", "))) }
        return result
    }

    /// A transcript line as the appendix reads it: who said it (nil when not known), when, and the words.
    struct Line: Equatable {
        var speaker: String?
        let start: Int64
        var text: String
    }
    /// One time per turn, not per line: consecutive lines by the same named speaker join. A line whose text carries
    /// an imported "Name: " label takes that name. Lines with no speaker stay one turn each.
    struct Turn: Equatable {
        let speaker: String?
        let start: Int64
        var text: String
    }
    static func turns(_ lines: [Line]) -> [Turn] {
        var result: [Turn] = []
        let unlabelled = lines.filter {
            $0.speaker == nil && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let labels = unlabelled.compactMap { SpeakerLabels.splitLabel($0.text) }
        let acceptsPrefixes = !unlabelled.isEmpty && !labels.isEmpty
            && labels.count * 10 >= unlabelled.count * SpeakerLabels.minShareTimesTen
            && Set(labels.map(\.name)).count <= SpeakerLabels.maxDistinctNames
        for raw in lines {
            var line = raw
            line.text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if acceptsPrefixes, line.speaker == nil, let label = SpeakerLabels.splitLabel(line.text) {
                line.speaker = label.name; line.text = label.rest
            }
            guard !line.text.isEmpty else { continue }
            if let speaker = line.speaker, let last = result.last, last.speaker == speaker {
                result[result.count - 1].text += " " + line.text
            } else {
                result.append(Turn(speaker: line.speaker, start: line.start, text: line.text))
            }
        }
        return result
    }

    // MARK: - Pagination

    /// One thing to set: a heading, a paragraph, a point, a table row, a transcript turn.
    struct Unit: Equatable {
        var height: CGFloat
        /// Space above it, dropped at the top of a page.
        var spaceBefore: CGFloat = 0
        /// A heading, a title or a table's header row: never the last thing on a page.
        var keepWithNext = false
        /// The transcript appendix starts a page.
        var pageBreakBefore = false
        /// A table row: the unit that heads its table, set again at the top of a page the table continues on.
        var tableHeader: Int? = nil
    }
    struct Placement: Equatable {
        let unit: Int
        /// From the top of the page's content area.
        let y: CGFloat
        /// A table header set again on a continuation page.
        var repeated = false
    }

    /// Pages of placements. Every unit is placed once, in order. A run of keep-with-next units moves to the next
    /// page together with the unit they lead when it would not fit; a unit taller than a page gets a page of its own
    /// (the renderer splits long text before it gets here).
    static func paginate(_ units: [Unit], pageHeight: CGFloat) -> [[Placement]] {
        var pages: [[Placement]] = [[]]
        var y: CGFloat = 0
        func newPage() { pages.append([]); y = 0 }
        var atTop: Bool { pages[pages.count - 1].isEmpty }
        func place(_ index: Int) {
            let unit = units[index]
            var space = atTop ? 0 : unit.spaceBefore
            if !atTop && y + space + unit.height > pageHeight { newPage(); space = 0 }
            if atTop, let header = unit.tableHeader, header != index {
                pages[pages.count - 1].append(Placement(unit: header, y: 0, repeated: true))
                y = units[header].height
            }
            pages[pages.count - 1].append(Placement(unit: index, y: y + space))
            y += space + unit.height
        }
        var index = 0
        while index < units.count {
            if units[index].pageBreakBefore && !atTop { newPage() }
            var last = index
            while last < units.count - 1 && units[last].keepWithNext { last += 1 }
            if !atTop {
                var needed: CGFloat = 0
                for member in index...last { needed += units[member].spaceBefore + units[member].height }
                if y + needed > pageHeight { newPage() }
            }
            for member in index...last { place(member) }
            index = last + 1
        }
        if pages.count > 1, pages[pages.count - 1].isEmpty { pages.removeLast() }
        return pages
    }
}
