import Foundation
import CoreTransferable
import UniformTypeIdentifiers

/// Builds clean Markdown from a recap or a day, for the share sheet (EX1). Pure text: no I/O, no stored state.
enum RecapMarkdown {
    /// One recap: title, date and time, gist, summary sections, follow-ups, people, topics, and the transcript with timestamps.
    static func recap(_ conversation: RecapConversation, detail: ProcessingStore.RecapDetail,
                      timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        var out = ["# \(oneLine(conversation.title))"]
        out.append("*\(dateLine(conversation, timeZone: timeZone, locale: locale))*")
        let content = RecapSummaryContent(detail: detail, conversation: conversation)
        if let gist = content.gist?.trimmed, !gist.isEmpty { out.append(gist) }
        for section in content.sections where !section.points.isEmpty {
            if !section.title.trimmed.isEmpty { out.append("## \(oneLine(section.title))") }
            // LAY1: a bold lead-in and indented sub-lines when the recap has them.
            // Key details: a commitment says who made it, since one list holds everyone's.
            let commitments = RecapSummaryContent.isFollowUps(section.id)
            out.append(section.points.map { point in
                let lead = point.label.map { "**\(oneLine($0)):** " } ?? ""
                let who = commitments ? point.attribution.map { $0 == RecapSummaryContent.ownCommitment ? " (you)" : " (\(oneLine($0)))" } ?? "" : ""
                return (["- \(lead)\(bullet(point.text))\(who)"] + point.subpoints.map { "  - \(oneLine($0))" }).joined(separator: "\n")
            }.joined(separator: "\n"))
        }
        let live = detail.items.filter { $0.ownerState != "dropped" && $0.dupOf == nil }
        let people = unique(live.compactMap { $0.personName?.trimmed }.filter { !$0.isEmpty })
        let topics = unique(live.compactMap { $0.threadTitle?.trimmed }.filter { !$0.isEmpty })
        if !people.isEmpty { out.append("## People\n\n" + people.map { "- \(oneLine($0))" }.joined(separator: "\n")) }
        if !topics.isEmpty { out.append("## Topics\n\n" + topics.map { "- \(oneLine($0))" }.joined(separator: "\n")) }
        let lines = conversation.lines.filter { !$0.text.trimmed.isEmpty }
        if !lines.isEmpty {
            out.append("## Transcript")
            out.append(lines.map { line in
                let text = oneLine(line.text)
                guard let timestamp = TranscriptTimestamp.label(for: line, in: conversation, timeZone: timeZone, locale: locale) else { return text }
                return "**\(timestamp)** \(text)"
            }.joined(separator: "\n\n"))
        }
        return out.joined(separator: "\n\n") + "\n"
    }

    /// One day: its title, the counts line, the rollup paragraph, Things to Remember, Also noted and its sections.
    static func day(_ page: DayPageContent) -> String {
        var out = ["# \(oneLine(page.title))"]
        if !page.meta.trimmed.isEmpty { out.append("*\(oneLine(page.meta))*") }
        if let paragraph = page.paragraph?.trimmed, !paragraph.isEmpty { out.append(paragraph) }
        if !page.remember.isEmpty {
            out.append("## Things to Remember")
            out.append(page.remember.map { "- \(bullet($0.line.text))" }.joined(separator: "\n"))
        }
        if !page.alsoNoted.isEmpty {
            out.append("## Also noted")
            out.append(page.alsoNoted.map { "- \(bullet($0.line.text))" }.joined(separator: "\n"))
        }
        for section in page.sections where !section.lines.isEmpty {
            out.append("## \(oneLine(section.title))")
            out.append(section.lines.map { "- \(bullet($0.text))" }.joined(separator: "\n"))
        }
        return out.joined(separator: "\n\n") + "\n"
    }

    /// A safe file name ending in .md: letters and digits joined by hyphens, never empty.
    static func fileName(_ title: String, suffix: String? = nil) -> String {
        let parts = (title + " " + (suffix ?? "")).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let stem = parts.joined(separator: "-")
        return (stem.isEmpty ? "recap" : String(stem.prefix(60))) + ".md"
    }

    private static func dateLine(_ c: RecapConversation, timeZone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.dateStyle = .full
        formatter.timeStyle = c.timeKnown && !c.estimated ? .short : .none
        let when = formatter.string(from: c.start)
        return c.estimated || c.isText ? when : "\(when) · \(clock(c.length))"
    }
    private static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
    private static func oneLine(_ s: String) -> String {
        s.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }.joined(separator: " ")
    }
    /// A list item keeps its continuation lines indented so it stays one bullet.
    private static func bullet(_ s: String) -> String {
        s.trimmed.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }.joined(separator: "\n  ")
    }
    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0.lowercased()).inserted }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// What the share sheet carries: a .md file for apps that take files, the same text for apps that take text.
struct MarkdownShare: Transferable {
    let text: String
    let fileName: String
    /// Writes the file into its own folder, so two shares with the same title (the same file name) never overwrite each other.
    func writeTemporaryFile(in root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let dir = root.appendingPathComponent("recap-share", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName)
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }
    static var mdType: UTType { UTType(filenameExtension: "md") ?? .plainText }
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: mdType) { item in
            SentTransferredFile(try item.writeTemporaryFile())
        }
        ProxyRepresentation(exporting: \.text)
    }
}

/// Cheap to construct in a menu/body. Build the long transcript only when a share consumer
/// requests it, off main, then use the same Markdown file and plain-text representations.
struct RecapMarkdownShare: Transferable {
    let conversation: RecapConversation
    let detail: ProcessingStore.RecapDetail
    /// Home's hold menu has no loaded recap: with a database the recap is read when the file is asked for.
    var database: RecapDatabase? = nil
    func prepared() async throws -> MarkdownShare {
        let conversation = conversation, detail = detail, database = database
        return try await Task.detached(priority: .userInitiated) {
            let loaded = try database.map { try ProcessingStore(database: $0).recapDetail(for: conversation) } ?? detail
            return MarkdownShare(text: RecapMarkdown.recap(conversation, detail: loaded),
                                 fileName: RecapMarkdown.fileName(conversation.title))
        }.value
    }
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation { (item: RecapMarkdownShare) in try await item.prepared() }
    }
}
