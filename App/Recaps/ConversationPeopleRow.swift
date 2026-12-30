import SwiftUI

/// The conversation page uses the same round people bubbles as Today.
/// - A named person: their face (`DayPersonFace`, so a photo shows once they have one) and first name. A tap opens
///   their page; the hold menu's "Not …" opens Who is this? to correct it.
/// - An unsure guess: a dashed ring and a name with "?". A tap opens Who is this? to confirm or reject it.
/// - The owner, once heard: their own face and "Me", first. Today omits the owner from its people row.
/// - Every other voice: one last bubble with a waveform and count, which opens the voice review for tagging.
/// - Someone the recap names who was not heard: their face with a small quote badge. Each person shows once;
///   a matched voice wins.
/// - Order: the owner first, then heard and mentioned people alphabetically, then the voices bubble.
/// As many people as fit show on one line, then "+N" opens the rest in place; the voices bubble always shows.
struct ConversationPeopleRow: View {
    let summary: ConversationPeopleSummary
    var justNamed: Int?
    var updating: Int?
    var disabled = false
    /// The voice review bubble: hidden while separating or selecting lines.
    var showsVoices = true
    /// VF1: the plain status while the phone works out who spoke.
    var voices: VoiceFill.Status? = nil
    let openPerson: (ConversationSpeaker) -> Void
    let check: (ConversationSpeaker) -> Void
    let openVoices: () -> Void
    var suppress: ((ConversationSpeaker, NonPersonReason?) -> Void)? = nil
    var suppressUnknowns: ((NonPersonReason?) -> Void)? = nil
    /// Where the recap's linked people are read from, and the conversation's stored ids; nil shows voices only.
    var database: RecapDatabase? = nil
    var conversationIDs: [Int64] = []
    /// A tap on a person the recap names (their person id).
    var openLinked: (Int64) -> Void = { _ in }

    @State private var linked: [DayPerson] = []
    @State private var expanded = false
    @State private var width: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var scaledFace: CGFloat = 36

    private var face: CGFloat { min(scaledFace, 46) }
    private var cell: CGFloat { max(face + 16, RecapStyle.minimumTapTarget) }
    private let spacing = DayPeopleRow.spacing

    /// The people shown: everyone named or guessed, the owner first, then in alphabetical order.
    var people: [ConversationSpeaker] { Self.people(summary) }
    static func people(_ summary: ConversationPeopleSummary) -> [ConversationSpeaker] {
        summary.chips.filter(\.isOwner) + summary.chips.filter { !$0.isOwner }.sorted {
            DayPeople.alphabetical($0.displayLabel, Int64($0.number), before: $1.displayLabel, Int64($1.number))
        }
    }
    private var hasVoiceBubble: Bool { showsVoices && (summary.otherVoiceCount > 0 || summary.hasVoices) }
    /// The recap's people with no voice matched here, once each; hidden with the voices while separating.
    private var mentioned: [DayPerson] {
        guard showsVoices else { return [] }
        let heard = Set(summary.chips.compactMap(\.personID))
        return linked.filter { !heard.contains($0.id) }
    }
    private enum Item: Identifiable {
        case voice(ConversationSpeaker)
        case mentioned(DayPerson)
        var id: String {
            switch self {
            case .voice(let speaker): return "v\(speaker.number)"
            case .mentioned(let person): return "p\(person.id)"
            }
        }
        var isOwner: Bool { if case .voice(let speaker) = self { speaker.isOwner } else { false } }
        var name: String {
            switch self {
            case .voice(let speaker): return speaker.displayLabel
            case .mentioned(let person): return person.name
            }
        }
        var order: Int64 {
            switch self {
            case .voice(let speaker): return Int64(speaker.number)
            case .mentioned(let person): return person.id
            }
        }
    }
    /// Heard and mentioned people in one alphabetical row, the owner first; the voices bubble stays last.
    private var items: [Item] {
        let all = people.map(Item.voice) + mentioned.map(Item.mentioned)
        return all.filter(\.isOwner) + all.filter { !$0.isOwner }.sorted { DayPeople.alphabetical($0.name, $0.order, before: $1.name, $1.order) }
    }

    var body: some View {
        content
            .task(id: LinkedKey(conversations: conversationIDs, heard: summary.chips.compactMap(\.personID))) { await loadLinked() }
    }

    private struct LinkedKey: Equatable { let conversations: [Int64]; let heard: [Int64] }
    /// Read only, off the main actor: the people the conversation links to (a tagged voice or the recap's link).
    private func loadLinked() async {
        guard let database, !conversationIDs.isEmpty else { linked = []; return }
        let ids = conversationIDs
        let list = await Task.detached(priority: .utility) {
            (try? database.queue.read { try DayPeople.read($0, conversations: ids) }) ?? []
        }.value
        guard !Task.isCancelled, list != linked else { return }
        withAnimation(.snappy) { linked = list }
    }

    @ViewBuilder private var content: some View {
        if !items.isEmpty || hasVoiceBubble || voices != nil {
            VStack(alignment: .leading, spacing: RecapSpacing.small) {
                VoiceProgressMark(status: voices, words: true, size: 13)
                    .font(.footnote).foregroundStyle(.recapQuiet)
                Group {
                    if typeSize.isAccessibilitySize {
                        // Large text: names, every one, wrapping; no faces to shrink or fold.
                        ChipFlow(spacing: RecapSpacing.small) {
                            ForEach(items) { item in
                                switch item {
                                case .voice(let speaker):
                                    SpeakerChip(speaker: speaker, justNamed: justNamed == speaker.number, updating: updating == speaker.number, usesSharedStyle: true) { tap(speaker) }
                                        .contextMenu { menu(speaker) }.disabled(disabled)
                                case .mentioned(let person):
                                    Button { openLinked(person.id) } label: { Chip(person.name, systemImage: "quote.bubble") }
                                        .buttonStyle(.plain)
                                        .modifier(MentionedAccessibility(person: person))
                                }
                            }
                            if hasVoiceBubble {
                                Button(action: openVoices) { Chip(summary.reviewTitle, systemImage: "waveform") }
                                    .buttonStyle(.plain).disabled(disabled)
                                    .modifier(VoicesAccessibility(title: summary.reviewTitle))
                            }
                        }
                    } else if width > 0 {
                        let room = width - (hasVoiceBubble ? cell + spacing : 0)
                        let all = items
                        let fold = DayPeople.folded(count: all.count, width: max(room, cell), bubble: cell, spacing: spacing)
                        let shown = expanded || fold.more == 0 ? all : Array(all.prefix(fold.shown))
                        DayFlowLayout(spacing: spacing, lineSpacing: RecapSpacing.medium) {
                            ForEach(shown) { item in
                                itemView(item).transition(.scale(scale: 0.6).combined(with: .opacity))
                            }
                            if fold.more > 0 { more(fold.more) }
                            if hasVoiceBubble { voicesBubble }
                        }
                    } else {
                        Color.clear.frame(height: face + 18)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .sensoryFeedback(.selection, trigger: expanded)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("People")
            .accessibilityIdentifier("recap.people")
        }
    }

    /// Named, unsure or unnamed, as the chips judged it: unsure only while there is a guess to confirm.
    static func style(_ speaker: ConversationSpeaker) -> SpeakerLabelStyle {
        let style = VoiceLabels.style(speaker)
        return style == .unsure && RecapSpeakers.pendingConfirmation(speaker) == nil ? .named : style
    }

    @ViewBuilder private func itemView(_ item: Item) -> some View {
        switch item {
        case .voice(let speaker): bubble(speaker)
        case .mentioned(let person): mentionedBubble(person)
        }
    }

    /// Someone the recap names but no voice here matched: their face with a small quote badge, so the row stays honest.
    private func mentionedBubble(_ person: DayPerson) -> some View {
        Button { openLinked(person.id) } label: {
            VStack(spacing: RecapSpacing.xSmall) {
                DayPersonFace(person: person, size: face)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "quote.bubble.fill").font(.system(size: face * 0.26, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(face * 0.06)
                            .background(Color(uiColor: .recapBackground), in: Circle())
                            .offset(x: face * 0.08, y: face * 0.08)
                            .accessibilityHidden(true)
                    }
                Text(person.shortName).font(.caption2).foregroundStyle(.secondary).lineLimit(1).frame(width: cell)
            }
            .contentShape(.rect)
        }
        .buttonStyle(PeopleBubbleStyle())
        .modifier(MentionedAccessibility(person: person))
    }

    private func tap(_ speaker: ConversationSpeaker) {
        if Self.style(speaker) == .named, speaker.personID != nil { openPerson(speaker) } else { check(speaker) }
    }

    private func bubble(_ speaker: ConversationSpeaker) -> some View {
        let style = Self.style(speaker)
        let unsure = style != .named
        let isUpdating = updating == speaker.number
        return Button { tap(speaker) } label: {
            VStack(spacing: RecapSpacing.xSmall) {
                SpeakerFace(speaker: speaker, size: face, unsure: unsure, updating: isUpdating)
                    .overlay {
                        if justNamed == speaker.number { Circle().strokeBorder(Color.accentColor, lineWidth: 2).padding(-3) }
                    }
                Text(isUpdating ? "Updating" : caption(speaker, unsure: unsure))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).frame(width: cell)
            }
            .contentShape(.rect)
        }
        .buttonStyle(PeopleBubbleStyle())
        .disabled(disabled)
        .contextMenu { menu(speaker) }
        .accessibilityLabel(accessibilityText(speaker, unsure: unsure, updating: isUpdating))
        .accessibilityHint(unsure ? "Check who this is" : "Opens their page")
        .accessibilityActions { actions(speaker) }
        .accessibilityIdentifier("recap.person.chip")
    }

    private func caption(_ speaker: ConversationSpeaker, unsure: Bool) -> String {
        let name = speaker.displayLabel.trimmingCharacters(in: .whitespaces)
        let first = name.split(separator: " ").first.map(String.init) ?? name
        return unsure ? first + "?" : first
    }

    private func accessibilityText(_ speaker: ConversationSpeaker, unsure: Bool, updating: Bool) -> String {
        if updating { return "Updating" }
        return unsure ? "\(speaker.displayLabel), not sure" : speaker.displayLabel
    }

    @ViewBuilder private func menu(_ speaker: ConversationSpeaker) -> some View {
        if Self.style(speaker) == .named {
            Button(speaker.isOwner ? "Not Me…" : "Not \(speaker.displayLabel)…") { check(speaker) }
        } else {
            Button("Name…") { check(speaker) }
            if let suppress {
                NonPersonMenu { suppress(speaker, $0) }
                Button("Dismiss") { suppress(speaker, nil) }
            }
        }
    }

    /// The hold menu's choices as VoiceOver actions (a menu inside actions would not read).
    @ViewBuilder private func actions(_ speaker: ConversationSpeaker) -> some View {
        if Self.style(speaker) == .named {
            Button(speaker.isOwner ? "Not Me…" : "Not \(speaker.displayLabel)…") { check(speaker) }
        } else if let suppress {
            ForEach(NonPersonReason.allCases, id: \.self) { reason in Button(reason.title) { suppress(speaker, reason) } }
            Button("Dismiss") { suppress(speaker, nil) }
        }
    }

    /// The rest of the voices: a waveform and their count. Tap to tag them.
    private var voicesBubble: some View {
        Button(action: openVoices) {
            VStack(spacing: RecapSpacing.xSmall) {
                Image(systemName: "waveform").font(.system(size: face * 0.4, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: face, height: face)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                Text(voicesCaption).font(.caption2).foregroundStyle(.secondary).lineLimit(1).monospacedDigit().frame(width: cell)
            }
            .contentShape(.rect)
        }
        .buttonStyle(PeopleBubbleStyle())
        .disabled(disabled)
        .contextMenu {
            Button("Name…", action: openVoices)
            if let suppressUnknowns, !summary.unknownVoices.isEmpty {
                NonPersonMenu { suppressUnknowns($0) }
                Button("Dismiss") { suppressUnknowns(nil) }
            }
        }
        .accessibilityActions {
            if let suppressUnknowns, !summary.unknownVoices.isEmpty {
                ForEach(NonPersonReason.allCases, id: \.self) { reason in Button(reason.title) { suppressUnknowns(reason) } }
                Button("Dismiss") { suppressUnknowns(nil) }
            }
        }
        .modifier(VoicesAccessibility(title: summary.reviewTitle))
    }

    private var voicesCaption: String {
        let count = summary.otherVoiceCount
        if count == 0 { return "Voices" }
        return count == 1 ? "1 voice" : "\(count) voices"
    }

    /// "+N" while folded; a chevron that folds them back once open, as on Today.
    private func more(_ count: Int) -> some View {
        Button { withAnimation(.snappy) { expanded.toggle() } } label: {
            VStack(spacing: RecapSpacing.xSmall) {
                Group {
                    if expanded { Image(systemName: "chevron.up").font(.footnote.weight(.semibold)) }
                    else { Text("+\(count)").font(.footnote.weight(.semibold)).monospacedDigit() }
                }
                .foregroundStyle(.secondary)
                .frame(width: face, height: face)
                .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                Text(expanded ? "Less" : "More").font(.caption2).foregroundStyle(.tertiary).lineLimit(1).frame(width: cell)
            }
            .contentShape(.rect)
        }
        .buttonStyle(PeopleBubbleStyle())
        .accessibilityLabel(expanded ? "Show fewer people" : (count == 1 ? "Show 1 more person" : "Show \(count) more people"))
        .accessibilityIdentifier("recap.people.more")
    }
}

/// A speaker's round face: the owner's "Me", else the same face as Today's bubbles (photo or initials) for the person
/// the voice is tagged as. An unsure guess sits in a dashed ring.
private struct SpeakerFace: View {
    let speaker: ConversationSpeaker
    let size: CGFloat
    let unsure: Bool
    let updating: Bool
    @ObservedObject private var photos = PersonPhotoLibrary.shared

    var body: some View {
        Group {
            if updating {
                ProgressView().controlSize(.small).frame(width: size, height: size)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            } else if speaker.isOwner, !unsure, let id = speaker.personID, let image = photos.image(for: id) {
                // The owner's own photo, as the Voices sheet shows it; "Me" when there is none.
                PersonPhotoCircle(image: image, size: size)
            } else if speaker.isOwner {
                let color = speakerColor(personID: speaker.personID, isMe: true)
                Text("Me").font(.system(size: size * 0.34, weight: .semibold, design: .rounded))
                    .foregroundStyle(color)
                    .frame(width: size, height: size)
                    .background(color.opacity(unsure ? 0 : RecapStyle.avatarOpacity), in: Circle())
            } else if let id = speaker.personID {
                DayPersonFace(person: DayPerson(id: id, name: speaker.personName ?? speaker.displayLabel, conversationIDs: []), size: size)
                    .opacity(unsure ? 0.75 : 1)
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.4)).foregroundStyle(.secondary)
                    .frame(width: size, height: size)
            }
        }
        .padding(unsure ? 3 : 0)
        .overlay {
            if unsure { Circle().strokeBorder(Color.recapQuiet, style: StrokeStyle(lineWidth: 1.2, dash: [3, 3])) }
        }
        .padding(unsure ? -3 : 0)
        .accessibilityHidden(true)
    }
}

private struct MentionedAccessibility: ViewModifier {
    let person: DayPerson
    func body(content: Content) -> some View {
        content
            .accessibilityLabel(person.name)
            .accessibilityValue("Named in the recap, not heard")
            .accessibilityHint("Opens their page")
            .accessibilityIdentifier("recap.person.mentioned")
    }
}

private struct VoicesAccessibility: ViewModifier {
    let title: String
    func body(content: Content) -> some View {
        content
            .accessibilityLabel(title)
            .accessibilityHint("Review voices in this conversation")
            .accessibilityIdentifier("recap.people.others")
    }
}

/// A light press, as Today's bubbles have.
private struct PeopleBubbleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// A person bubble's tap on the conversation page: their page, in a sheet.
struct ConversationPersonItem: Identifiable {
    let id: Int64
}

struct ConversationPersonSheet: View {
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
            PersonPage(model: model, ask: ask, personID: personID, onClose: { dismiss() })
                .task { await model.reloadForPresentation() }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// Presents a person's page from the conversation page (kept out of RecapView's long modifier chain).
struct ConversationPersonSheetModifier: ViewModifier {
    @Binding var item: ConversationPersonItem?
    let ask: AskCoordinator?
    func body(content: Content) -> some View {
        content.sheet(item: $item) { item in
            if let ask { ConversationPersonSheet(personID: item.id, ask: ask) }
        }
    }
}
