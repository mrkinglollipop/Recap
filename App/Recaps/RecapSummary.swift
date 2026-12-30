import SwiftUI
import AppIntents

struct RecapSummary: View {
    let content: RecapSummaryContent
    let emptyText: String
    let play: (RecapSummaryContent.Moment) -> Void
    @Environment(\.askCoordinator) private var asks
    @AccountSetting(RemindersPreferences.listID) private var listID = ""
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Set by the recap screen: scrolls its page to a section's heading. Elsewhere (a person's page) there is no menu.
    @Environment(\.recapJumpToSection) private var jumpToSection
    /// Where each titled section starts in the recap screen's scroll content (`scrollSpace`), for the Sections menu.
    @State private var sectionTops: [String: CGFloat] = [:]
    /// Set by the recap screen when its Summary / Transcript row holds the Sections menu; this view
    /// then fills the index and shows no menu of its own.
    @Environment(\.recapSectionIndex) private var sectionIndex
    @StateObject private var handoff: RemindersHandoffModel
    @State private var openPerson: PersonLink?
    /// FIXL1: the line (or summary) open in the edit sheet.
    @State private var editing: RecapLineEditSheet.Target?
    /// FIXL1: set by the recap screen once the recap is written: its lines can be edited, asked about or removed.
    private var editableConversation: Int64?
    @Environment(\.askWithDraft) private var askWithDraft
    @State private var rendering: SummaryRendering?
    /// NAME1: set by the recap screen: a "someone" or a name in the recap can be tapped to say who it is.
    private var nameContext: RecapNameContext?
    /// NAME1: the word open in "Who is this?", and the person its Show button opens once the sheet is gone.
    @State private var naming: RecapNameFix.Target?
    @State private var showAfterNaming: PersonLink?
    /// FMT1: the owner's Recap Style. `AccountText`, so a settings write elsewhere never closes a point's hold menu.
    @AccountText(RecapWritingStyle.key) private var styleRaw = RecapWritingStyle.standard.rawValue
    private var style: RecapWritingStyle {
        #if DEBUG
        // The screen tour's prose stops pick a style without an account (`-RecapStyleFixture apa`).
        let arguments = ProcessInfo.processInfo.arguments
        if let flag = arguments.firstIndex(of: "-RecapStyleFixture"), arguments.indices.contains(flag + 1) {
            return RecapWritingStyle(stored: arguments[flag + 1])
        }
        #endif
        return RecapWritingStyle(stored: styleRaw)
    }
    /// CTX2: links under the item they explain (by item uid), and a partial stop's map under its section.
    private var inlineLinks: [String: [RelatedLinks.Link]] = [:]
    private var placeSection: String?
    private var sectionPlace: PlaceStore.ConversationPlace?
    private var openLink: (RelatedLinks.Link) -> Void = { _ in }
    private var dismissLink: (RelatedLinks.Link) -> Void = { _ in }
    /// CTXI2: the photo row under the gist, when the recap has no place card to sit under.
    private var photoStrip: RecapPhotoStrip?
    /// The headings the Sections menu offers, in the recap's order.
    private var titledSections: [RecapSummaryContent.Section] { content.sections.filter { !$0.title.isEmpty } }
    /// What the page's Sections menu lists: only on a long, mixed-topic recap (3+ titled sections).
    private var sectionIndexEntries: [RecapSectionIndex.Entry] {
        guard jumpToSection != nil, titledSections.count >= 3 else { return [] }
        return titledSections.map { (section: RecapSummaryContent.Section) -> RecapSectionIndex.Entry in
            RecapSectionIndex.Entry(id: section.id, title: section.title)
        }
    }
    private var fixesNames: Bool { nameContext != nil && editableConversation != nil && asks?.database != nil }
    private var renderingInput: SummaryRendering.Input { .init(content: content, linked: asks != nil, style: style, fixNames: fixesNames) }
    init(content: RecapSummaryContent, emptyText: String, handoff: RemindersHandoffModel? = nil,
         play: @escaping (RecapSummaryContent.Moment) -> Void) {
        self.content = content; self.emptyText = emptyText; self.play = play
        _handoff = StateObject(wrappedValue: handoff ?? RemindersHandoffModel())
    }
    /// CTX2: what sits beside the points: anchored links and a partial stop's map.
    func context(links: [String: [RelatedLinks.Link]], place: PlaceStore.ConversationPlace?, placeSection: String?,
                 open: @escaping (RelatedLinks.Link) -> Void, dismiss: @escaping (RelatedLinks.Link) -> Void) -> RecapSummary {
        var copy = self
        copy.inlineLinks = links
        copy.sectionPlace = place
        copy.placeSection = placeSection
        copy.openLink = open
        copy.dismissLink = dismiss
        return copy
    }
    /// FIXL1: hold a line (or the summary) to Edit, Fix With Ask or Remove it. nil leaves the recap read-only.
    func editable(conversationID: Int64?) -> RecapSummary {
        var copy = self
        copy.editableConversation = conversationID
        return copy
    }
    /// NAME1: tap a "someone" or a name in the recap to say who it is. nil leaves the names as they are.
    func nameFixing(_ context: RecapNameContext?) -> RecapSummary {
        var copy = self
        copy.nameContext = context
        return copy
    }
    /// CTXI2: the photo row, shown right under the gist (or first, with no gist).
    func photos(_ strip: RecapPhotoStrip?) -> RecapSummary {
        var copy = self
        copy.photoStrip = strip
        return copy
    }
    private var followUps: [String] { content.sections.filter { RecapSummaryContent.isFollowUps($0.id) }.flatMap(\.points).map(\.id) }
    /// The Reminders status shows once, under the first follow-up section.
    private var firstFollowUps: String? { content.sections.first { RecapSummaryContent.isFollowUps($0.id) }?.id }
    /// A point's chip: the clock time it was said (the transcript's own timestamp), or its place in the recording when the
    /// recording's time is unknown.
    static func sectionAnchor(_ id: String) -> String { "recap.section." + id }
    /// The recap screen's scroll content, whose top is offset 0: section positions are measured in it.
    static let scrollSpace = "recap.scroll.content"
    static func chipTime(_ moment: RecapSummaryContent.Moment) -> String { moment.timestamp ?? recapClock(moment.offset) }
    var body: some View {
        let prepared = rendering?.input == renderingInput ? rendering : nil
        VStack(alignment: .leading, spacing: RecapSpacing.section) {
            if let jumpToSection, sectionIndex == nil, titledSections.count >= 3 {
                // A long, mixed-topic recap offers its own headings, in their order; picking one scrolls there.
                // Short recaps keep the plain reader.
                HStack(alignment: .firstTextBaseline) {
                    if content.byClaude { Text("Edited by Claude").font(.caption).foregroundStyle(.recapQuiet) }
                    Spacer(minLength: 0)
                    Menu {
                        ForEach(titledSections) { section in
                            Button(section.title) { if let top = sectionTops[section.id] { jumpToSection(top) } }
                        }
                    } label: {
                        Label("Sections", systemImage: "chevron.down").labelStyle(SectionsMenuLabelStyle()).font(.subheadline)
                            .frame(minHeight: RecapStyle.minimumTapTarget).contentShape(.rect)
                    }
                    .accessibilityLabel("Sections")
                    .accessibilityHint("Jumps to a section of this recap")
                    .accessibilityIdentifier("recap.sections")
                }
            } else if content.byClaude { Text("Edited by Claude").font(.caption).foregroundStyle(.recapQuiet) }
            if content.isEmpty { Text(emptyText).foregroundStyle(.recapQuiet) }
            if let gist = content.gist {
                Text(prepared?.gist ?? RecapEmphasis.attributed(gist)).font(.body).fixedSize(horizontal: false, vertical: true)
                    .contextMenu {
                        if let id = editableConversation {
                            Button("Edit Summary", systemImage: "pencil") {
                                editing = .init(kind: .summary(conversationID: id), text: SummaryNames.canonical(gist, people: content.people), moment: nil)
                            }.accessibilityIdentifier("recap.summary.edit")
                        }
                    }
            }
            if let photoStrip { photoStrip }
            ForEach(content.sections) { section in
                VStack(alignment: .leading, spacing: RecapSpacing.small) {
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
                    let isFollowUps = RecapSummaryContent.isFollowUps(section.id)
                    if !section.title.isEmpty || isFollowUps { layout {
                        RecapArticleHeading(section.title, style: style)
                        if isFollowUps, !listID.isEmpty {
                            if !typeSize.isAccessibilitySize { Spacer() }
                            if handoff.busy {
                                Button { handoff.cancel() } label: {
                                    Label("Cancel", systemImage: "xmark").frame(minHeight: 44).contentShape(Rectangle())
                                }
                            } else {
                                // Commitments mix the owner's own with what others said they would do. Send All sends only the owner's
                                // commitments, so someone else's does not look like the owner's task in Reminders. Other commitments
                                // can still be sent one at a time from the row's menu.
                                let ids = section.points.filter { $0.attribution == RecapSummaryContent.ownCommitment }.map(\.id)
                                Button { handoff.send(ids, listID: listID) } label: {
                                    Label("Send All", systemImage: "checklist").frame(minHeight: 44).contentShape(Rectangle())
                                }.disabled(!ids.contains(where: handoff.canSend))
                                    .accessibilityLabel("Send all to Reminders")
                            }
                        }
                    } }
                    placeRow(section.id)
                    // FMT1: a section the writer gave as prose reads as paragraphs; a point the prose does not cite
                    // (an item kept from before, one added later) still follows as a list entry.
                    if let blocks = prepared?.prose[section.id] {
                        // Review #715: a line the prose cites is still held to Edit, Fix With Ask, Play or Remove
                        // (one submenu per cited line), and keeps its related links below the paragraphs.
                        let cited = citedPoints(section)
                        RecapProseView(blocks: blocks, style: style)
                            .contextMenu { ForEach(cited) { point in Menu(Self.menuTitle(point, people: content.people)) { lineMenu(point) } } }
                            .accessibilityActions {
                                if editableConversation != nil {
                                    ForEach(cited.filter(\.editable)) { point in
                                        Button("Edit \(Self.menuTitle(point, people: content.people))") { editing = editTarget(point) }
                                    }
                                }
                            }
                        ForEach(cited) { point in links(under: point.id) }
                    }
                    ForEach(listed(section, prepared: prepared)) { point in
                        let preparedPoint = prepared?.points[point.id]
                        let followUp: EntityIdentifier? = isFollowUps ? EntityIdentifier(for: FollowUpEntity.self, identifier: point.id) : nil
                        VStack(alignment: .leading, spacing: 4) {
                        if let moment = point.moment, preparedPoint?.fixable == true {
                            // NAME1: the words hold their own links, so the row is no button: its time mark plays.
                            pointText(point, text: preparedPoint?.text, cite: RecapProseText.citeTime(moment), citeLink: RecapProseText.citeURL(point.id))
                                .padding(.vertical, 2)
                                .accessibilityAction(named: "Play From \(Self.chipTime(moment))") { play(moment) }
                                .accessibilityIdentifier("recap.point.\(point.id)")
                        } else if let moment = point.moment {
                            Button { play(moment) } label: {
                                // FMT1: in Turabian, show the timestamp as a footnote-style mark after the sentence so the text keeps its full width.
                                pointText(point, text: preparedPoint?.text, cite: RecapProseText.citeTime(moment))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 2).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityLabel(([point.attribution, point.label.map { $0 + ":" }, SummaryNames.canonical(point.text, people: content.people)].compactMap { $0 } + point.subpoints).joined(separator: " "))
                                .accessibilityHint("Plays this moment at \(Self.chipTime(moment))")
                                .accessibilityIdentifier("recap.point.\(point.id)")
                        } else { pointText(point, text: preparedPoint?.text) }
                        if isFollowUps, handoff.states[point.id] == "sent" {
                            Label(handoff.linked.contains(point.id) ? "In Reminders" : "Sent to Reminders", systemImage: "checkmark").font(.caption).foregroundStyle(.recapQuiet)
                        } else if isFollowUps, let state = handoff.states[point.id], state != "failed" {
                            Text("Check Reminders before sending again.").font(.caption).foregroundStyle(.recapQuiet)
                        }
                        }.appEntityIdentifier(followUp)
                        .contextMenu {
                            if editableConversation != nil, point.editable {
                                Button("Edit", systemImage: "pencil") { editing = editTarget(point) }
                                    .accessibilityIdentifier("recap.point.edit")
                                if let askWithDraft {
                                    Button { askWithDraft(Self.askDraft(point)) } label: { Label("Fix With Ask…", image: AskMark.symbol(.idle)) }
                                }
                            }
                            if let moment = point.moment {
                                Button("Play From \(Self.chipTime(moment))", systemImage: "play") { play(moment) }
                            }
                            if isFollowUps, !listID.isEmpty {
                                Button("Send to Reminders", systemImage: "checklist") { handoff.send([point.id], listID: listID) }
                                    .disabled(!handoff.canSend(point.id))
                            }
                            // A row that plays its moment can't also take a tap on a name inside it.
                            if asks != nil {
                                ForEach(preparedPoint?.mentions ?? []) { person in
                                    Button("Open \(person.name)", systemImage: "person") { openPerson = PersonLink(id: person.id) }
                                }
                            }
                            if editableConversation != nil, point.editable {
                                Divider()
                                Button("Remove From Recap", systemImage: "trash", role: .destructive) {
                                    Task { await ConversationFixer.shared.removeLine(point.id) }
                                }.accessibilityIdentifier("recap.point.remove")
                            }
                        }.accessibilityActions {
                            if editableConversation != nil, point.editable {
                                Button("Edit") { editing = editTarget(point) }
                                Button("Remove From Recap") { Task { await ConversationFixer.shared.removeLine(point.id) } }
                            }
                            if isFollowUps, !listID.isEmpty, handoff.canSend(point.id) {
                                Button("Send to Reminders") { handoff.send([point.id], listID: listID) }
                            }
                            if asks != nil {
                                ForEach(preparedPoint?.mentions ?? []) { person in
                                    Button("Open \(person.name)") { openPerson = PersonLink(id: person.id) }
                                }
                            }
                        }
                        links(under: point.id)
                    }
                    if section.id == firstFollowUps, let message = handoff.message {
                        Text(message).font(.footnote).foregroundStyle(.recapQuiet).accessibilityIdentifier("reminders.status")
                    }
                }.id(Self.sectionAnchor(section.id))
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.scrollSpace)).minY } action: { (top: CGFloat) in
                        sectionTops[section.id] = top
                        sectionIndex?.tops[section.id] = top
                    }
            }
            if !content.isEmpty { Text("AI may misstate. Check the transcript.").font(.footnote).foregroundStyle(.recapQuiet) }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .task(id: sectionIndexEntries) { sectionIndex?.entries = sectionIndexEntries }
            .task(id: renderingInput) {
                let input = renderingInput
                let value = await Task.detached(priority: .userInitiated) { SummaryRendering(input: input) }.value
                guard !Task.isCancelled else { return }
                rendering = value
            }
            .task(id: followUps) { await handoff.configure(database: asks?.database) }
            .environment(\.openURL, OpenURLAction { url in
                // FMT1: a citation plays the moment its item cites.
                if let uid = RecapProseText.citedID(url) {
                    if let moment = content.sections.lazy.flatMap(\.points).first(where: { $0.id == uid })?.moment ?? content.lineMoments[uid] {
                        play(moment)
                    }
                    return .handled
                }
                if let target = RecapNameFix.target(url) {
                    if fixesNames { naming = target }
                    return .handled
                }
                guard let id = SummaryNames.personID(url) else { return .systemAction }
                openPerson = PersonLink(id: id)
                return .handled
            })
            .sheet(item: $openPerson) { link in
                if let asks { RecapPersonSheet(personID: link.id, ask: asks) }
            }
            .sheet(item: $editing) { target in RecapLineEditSheet(target: target, play: play) }
            .sheet(item: $naming, onDismiss: {
                if let person = showAfterNaming { showAfterNaming = nil; openPerson = person }
            }) { target in
                if let nameContext, let id = editableConversation, let database = asks?.database {
                    RecapNameSheet(target: target, conversationID: id, context: nameContext, database: database, people: content.people,
                                   play: play, show: { showAfterNaming = PersonLink(id: $0) })
                }
            }
    }
    /// FMT1: the points drawn as list entries: all of them, or those a section's prose does not cite.
    private func listed(_ section: RecapSummaryContent.Section, prepared: SummaryRendering?) -> [RecapSummaryContent.Point] {
        guard let prose = section.prose, prepared?.prose[section.id] != nil else { return section.points }
        let cited = Set(RecapProse.citations(in: prose))
        return section.points.filter { !cited.contains($0.id) }
    }
    /// The points a section's prose cites, in the section's order.
    private func citedPoints(_ section: RecapSummaryContent.Section) -> [RecapSummaryContent.Point] {
        guard let prose = section.prose else { return [] }
        let cited = Set(RecapProse.citations(in: prose))
        return section.points.filter { cited.contains($0.id) }
    }
    /// A cited line's submenu title: its words, cut short.
    static func menuTitle(_ point: RecapSummaryContent.Point, people: [ProcessingStore.NamedPerson]) -> String {
        let text = SummaryNames.canonical(point.text, people: people)
        return text.count > 48 ? String(text.prefix(47)).trimmingCharacters(in: .whitespaces) + "…" : text
    }
    /// The same line actions a list entry's hold menu offers.
    @ViewBuilder private func lineMenu(_ point: RecapSummaryContent.Point) -> some View {
        if editableConversation != nil, point.editable {
            Button("Edit", systemImage: "pencil") { editing = editTarget(point) }
            if let askWithDraft {
                Button { askWithDraft(Self.askDraft(point)) } label: { Label("Fix With Ask…", image: AskMark.symbol(.idle)) }
            }
        }
        if let moment = point.moment {
            Button("Play From \(Self.chipTime(moment))", systemImage: "play") { play(moment) }
        }
        if editableConversation != nil, point.editable {
            Divider()
            Button("Remove From Recap", systemImage: "trash", role: .destructive) {
                Task { await ConversationFixer.shared.removeLine(point.id) }
            }
        }
    }
    @ViewBuilder private func placeRow(_ sectionID: String) -> some View {
        if let sectionPlace, sectionID == placeSection { RecapPlaceRow(place: sectionPlace) }
    }
    /// Under a bulleted point the card lines up with the point's text, not the bullet, so it reads as part of that point.
    @ViewBuilder private func links(under pointID: String) -> some View {
        if let links = inlineLinks[pointID], !links.isEmpty {
            HStack(alignment: .top, spacing: RecapSpacing.small) {
                Text("•").hidden().accessibilityHidden(true)
                RecapInlineLinks(links: links, open: openLink, dismiss: dismissLink)
            }
        }
    }
    /// FMT1: every point is one entry of a plain list under its heading: a quiet bullet, the text at full width, then
    /// the time mark when the point plays a moment.
    private func pointText(_ point: RecapSummaryContent.Point, text: AttributedString?, cite: String? = nil, citeLink: URL? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
            Text("•").foregroundStyle(.recapQuiet).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if let attribution = point.attribution { Text(attribution).font(.caption).foregroundStyle(.recapQuiet) }
                // Inside a play row the names are tinted only; elsewhere they open the person.
                Text((point.label.map { RecapProseText.runIn($0, style: style) } ?? AttributedString()) + (text ?? AttributedString(point.text))
                     + RecapProseText.citeMark(cite, style: style, link: citeLink)).font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                // FIXL1: a line in the owner's own wording says so, quietly.
                if point.edited {
                    Label("Edited", systemImage: "pencil").font(.caption2).foregroundStyle(.recapQuiet)
                        .labelStyle(.titleAndIcon).accessibilityLabel("Edited by you")
                }
                // LAY1: a list's members or a contrast's two sides, indented under the point.
                if !point.subpoints.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(point.subpoints.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
                                Text("◦").accessibilityHidden(true)
                                Text(line).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.font(.subheadline).foregroundStyle(.secondary).padding(.leading, RecapSpacing.small).padding(.top, 2)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    /// FIXL1: the edit sheet's text is the line as shown, its bold lead-in included.
    private func editTarget(_ point: RecapSummaryContent.Point) -> RecapLineEditSheet.Target {
        let lead = point.label.flatMap { $0.isEmpty ? nil : $0 + ": " }
        let words = SummaryNames.canonical(point.text, people: content.people)
        return .init(kind: .line(uid: point.id), text: (lead ?? "") + words, lead: lead, moment: point.moment)
    }
    /// FIXL1: Fix With Ask quotes the line; the owner says what is wrong and sends it.
    static func askDraft(_ point: RecapSummaryContent.Point) -> String {
        "This line in the recap is wrong: “\(point.text)”. Fix it: "
    }
}

extension EnvironmentValues {
    /// The Sections menu scrolls to the section's top in `RecapSummary.scrollSpace`.
    /// Jumping to the section's ID with ScrollViewReader does not move the page on Duo.
    @Entry var recapJumpToSection: ((CGFloat) -> Void)?
    /// The recap screen's Sections index, when its Summary / Transcript row holds the menu.
    @Entry var recapSectionIndex: RecapSectionIndex?
}

/// `RecapSummary` fills in the section titles and positions for the Sections menu on the Summary / Transcript row.
/// Only `entries` is observed, so a layout pass that moves a heading never redraws the screen.
@MainActor @Observable final class RecapSectionIndex {
    struct Entry: Identifiable, Equatable {
        let id: String
        let title: String
    }
    var entries: [Entry] = []
    @ObservationIgnored var tops: [String: CGFloat] = [:]
}

/// "Sections ⌄": the title, then a small chevron, in the tint.
struct SectionsMenuLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.title; configuration.icon.font(.caption.weight(.semibold)).accessibilityHidden(true) }
    }
}

extension ProcessingStore.NamedPerson: Identifiable {}

struct PersonLink: Identifiable, Equatable { let id: Int64 }

/// One person, opened from a name in a summary. A sheet, since a recap is not always in a stack.
struct RecapPersonSheet: View {
    let personID: Int64
    @ObservedObject var ask: AskCoordinator
    @StateObject private var model: PeopleTopicsModel
    @Environment(\.dismiss) private var dismiss
    init(personID: Int64, ask: AskCoordinator) {
        self.personID = personID; self.ask = ask
        _model = StateObject(wrappedValue: PeopleTopicsModel(database: ask.database))
    }
    var body: some View {
        NavigationStack {
            PersonPage(model: model, ask: ask, personID: personID)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { dismiss() } } }
        }.environment(\.askCoordinator, ask)
            .task { await model.reloadForPresentation() }
    }
}

extension SummaryNames {
    static func attributed(_ text: String, people: [ProcessingStore.NamedPerson], linked: Bool) -> AttributedString {
        attributed(text, mentions: mentions(in: text, people: people), linked: linked)
    }
    /// `bold` (BOLD1) are ranges of `text` to show bold; a name inside one is bold too.
    static func attributed(_ text: String, mentions: [Mention], linked: Bool, bold: [Range<String.Index>] = []) -> AttributedString {
        attributed(text, spans: mentions.map { Span(range: $0.range, text: $0.displayName, link: linked ? url($0.personID) : nil) }, bold: bold)
    }
    /// A tinted word in summary text: a person's name, or (NAME1) a "someone" the owner can name.
    struct Span { let range: Range<String.Index>; let text: String; let link: URL? }
    static func attributed(_ text: String, spans: [Span], bold: [Range<String.Index>] = []) -> AttributedString {
        var result = AttributedString()
        var cursor = text.startIndex
        func appendWords(upTo end: String.Index) {
            while cursor < end {
                if let span = bold.first(where: { $0.contains(cursor) }) {
                    let stop = min(span.upperBound, end)
                    result += RecapEmphasis.strong(String(text[cursor..<stop]))
                    cursor = stop
                } else {
                    let stop = bold.map(\.lowerBound).filter { $0 > cursor && $0 < end }.min() ?? end
                    result += AttributedString(String(text[cursor..<stop]))
                    cursor = stop
                }
            }
        }
        for span in spans {
            appendWords(upTo: span.range.lowerBound)
            var name = AttributedString(span.text)
            name.foregroundColor = .accentColor
            if bold.contains(where: { $0.contains(span.range.lowerBound) }) { name.inlinePresentationIntent = .stronglyEmphasized }
            name.link = span.link
            result += name
            cursor = span.range.upperBound
        }
        appendWords(upTo: text.endIndex)
        return result
    }
}

/// Built once per content/name snapshot off main, rather than in every point's body and actions.
private struct SummaryRendering {
    struct Input: Hashable {
        let content: RecapSummaryContent; let linked: Bool; var style: RecapWritingStyle = .standard
        /// NAME1: each "someone" and name links to "Who is this?".
        var fixNames = false
    }
    /// `fixable`: the text holds a word the owner can name, so its row takes taps on words, not a play button.
    struct Point { let text: AttributedString; let mentions: [ProcessingStore.NamedPerson]; var fixable = false }
    let input: Input
    let gist: AttributedString?
    let points: [String: Point]
    /// FMT1: each prose section's blocks, ready to draw, by section id.
    let prose: [String: [RecapProseText.Block]]
    init(input: Input) {
        self.input = input
        let matcher = SummaryNames.Matcher(people: input.content.people)
        /// NAME1: the words of `text` the owner can name, each a link to the picker; nil when names aren't fixed here.
        func naming(_ text: String, place: RecapNameFix.Place, from first: Int = 0) -> [SummaryNames.Span]? {
            guard input.fixNames else { return nil }
            return RecapNameFix.references(in: text, matcher: matcher).enumerated().map { offset, reference in
                let word = String(text[reference.range])
                let target = RecapNameFix.Target(place: place, index: first + offset, word: word)
                return SummaryNames.Span(range: reference.range, text: reference.personID == nil ? word : reference.display,
                                         link: RecapNameFix.url(target))
            }
        }
        gist = input.content.gist.map { raw in
            let parsed = RecapEmphasis.parse(raw)
            if let spans = naming(parsed.text, place: .gist) { return SummaryNames.attributed(parsed.text, spans: spans, bold: parsed.bold) }
            return SummaryNames.attributed(parsed.text, mentions: matcher.mentions(in: parsed.text), linked: input.linked, bold: parsed.bold)
        }
        let people = Dictionary(input.content.people.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var points: [String: Point] = [:]
        for point in input.content.sections.flatMap(\.points) {
            let mentions = matcher.mentions(in: point.text)
            var seen = Set<Int64>()
            let named = mentions.compactMap { mention -> ProcessingStore.NamedPerson? in
                guard seen.insert(mention.personID).inserted else { return nil }
                return people[mention.personID]
            }
            if let spans = naming(point.text, place: .point(point.id)), !spans.isEmpty {
                points[point.id] = Point(text: SummaryNames.attributed(point.text, spans: spans), mentions: named, fixable: true)
            } else {
                points[point.id] = Point(text: SummaryNames.attributed(point.text, mentions: mentions, linked: input.linked && point.moment == nil), mentions: named)
            }
        }
        self.points = points
        var moments = Dictionary(input.content.sections.flatMap(\.points).map { ($0.id, $0.moment) }, uniquingKeysWith: { first, _ in first })
        for (cite, moment) in input.content.lineMoments { moments[cite] = moment }  // FMT3: a cited transcript line
        var prose: [String: [RecapProseText.Block]] = [:]
        for section in input.content.sections {
            guard let body = section.prose else { continue }
            // NAME1: the words are counted across the section in reading order, as `RecapNameFix.references(inProse:)` does.
            var counted = 0
            let blocks = RecapProseText.blocks(body, style: input.style, linked: input.linked, moments: moments) { text in
                let parsed = RecapEmphasis.parse(text)
                if let spans = naming(parsed.text, place: .prose(section.id), from: counted) {
                    counted += spans.count
                    return SummaryNames.attributed(parsed.text, spans: spans, bold: parsed.bold)
                }
                return SummaryNames.attributed(parsed.text, mentions: matcher.mentions(in: parsed.text), linked: input.linked, bold: parsed.bold)
            }
            if !blocks.isEmpty { prose[section.id] = blocks }
        }
        self.prose = prose
    }
}
