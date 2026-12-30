import SwiftUI

/// People on Today: small round bubbles under the stat line, one per person or pet in the day's conversations,
/// replacing the summary's People row. As many as fit show on one line; when more are left, the last
/// place reads "+N" and opens the rest in place, and a last bubble folds them back. A tap shows that person's day.
/// The face is the person's photo (PPH1) when they have one, else their initials.
struct DayPeopleRow: View {
    let people: [DayPerson]
    let open: (DayPerson) -> Void
    @State private var expanded = false
    @State private var width: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var scaledFace: CGFloat = 36

    static let spacing: CGFloat = 8
    /// The face is 36 pt at the default size, never over 46 pt. The whole bubble with its name is the tap
    /// target, at least 44 pt each way.
    private var face: CGFloat { min(scaledFace, 46) }
    /// Each bubble's width: the face plus room for a first name under it, never under the 44 pt tap target.
    private var cell: CGFloat { max(face + 16, RecapStyle.minimumTapTarget) }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                // Large text: the names themselves, every one, wrapping; no faces to shrink or fold.
                DayFlowLayout(spacing: RecapSpacing.small, lineSpacing: RecapSpacing.small) {
                    ForEach(people) { person in
                        Button { open(person) } label: {
                            Text(person.name).font(.callout).padding(.horizontal, RecapSpacing.medium).padding(.vertical, RecapSpacing.small)
                                .background(RecapSurface.plain.color, in: Capsule())
                        }
                        .buttonStyle(DayBubbleStyle())
                        .modifier(DayPersonAccessibility(person: person))
                    }
                }
            } else if width > 0 {
                let fold = DayPeople.folded(count: people.count, width: width, bubble: cell, spacing: Self.spacing)
                let shown = expanded || fold.more == 0 ? people : Array(people.prefix(fold.shown))
                DayFlowLayout(spacing: Self.spacing, lineSpacing: RecapSpacing.medium) {
                    ForEach(shown) { person in
                        bubble(person).transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                    if fold.more > 0 { more(fold.more) }
                }
            } else {
                // The first pass only measures the width, at the row's final height, so nothing jumps.
                Color.clear.frame(height: face + 18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .sensoryFeedback(.selection, trigger: expanded)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("People")
        .accessibilityIdentifier("day.people")
    }

    private func bubble(_ person: DayPerson) -> some View {
        Button { open(person) } label: {
            VStack(spacing: RecapSpacing.xSmall) {
                DayPersonFace(person: person, size: face)
                Text(person.shortName).font(.caption2).foregroundStyle(.secondary).lineLimit(1).frame(width: cell)
            }
            .contentShape(.rect)
        }
        .buttonStyle(DayBubbleStyle())
        .modifier(DayPersonAccessibility(person: person))
    }

    /// "+N" while folded; a chevron that folds them back once open. Same size as a face, so the row keeps its rhythm.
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
                .contentTransition(.symbolEffect(.replace))
                Text(expanded ? "Less" : "More").font(.caption2).foregroundStyle(.tertiary).lineLimit(1).frame(width: cell)
            }
            .contentShape(.rect)
        }
        .buttonStyle(DayBubbleStyle())
        .accessibilityLabel(expanded ? "Show fewer people" : (count == 1 ? "Show 1 more person" : "Show \(count) more people"))
        .accessibilityIdentifier("day.people.more")
    }
}

/// The round face: the person's or pet's photo (PPH1: their own, else their contact's), else a pet's paw print or the
/// person's initials on their color (the People tab's colors).
struct DayPersonFace: View {
    let person: DayPerson
    let size: CGFloat
    @ObservedObject private var photos = PersonPhotoLibrary.shared

    var body: some View {
        if let image = photos.image(for: person.id) {
            PersonPhotoCircle(image: image, size: size)
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        let color = speakerColor(personID: person.id)
        return Group {
            if person.isPet {
                Image(systemName: "pawprint.fill").font(.system(size: size * 0.4))
            } else {
                Text(Self.initials(person.name)).font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
                    .minimumScaleFactor(0.7).lineLimit(1)
            }
        }
        .foregroundStyle(color)
        .frame(width: size, height: size)
        .background(color.opacity(RecapStyle.avatarOpacity), in: Circle())
        .accessibilityHidden(true)
    }

    /// Contacts-style initials: "DO" for "Dan Ortiz", "J" for "Jen".
    /// Words that start with a letter count, so a title like "Dr." or a stray mark does not become an initial.
    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: \.isWhitespace).filter { $0.first?.isLetter == true && !$0.hasSuffix(".") }
        guard let first = words.first?.first else {
            return name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"
        }
        guard words.count > 1, let last = words.last?.first else { return String(first).uppercased() }
        return (String(first) + String(last)).uppercased()
    }
}

/// A light press: the bubble shrinks a little under the finger, as Apple's own avatars do.
private struct DayBubbleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

private struct DayPersonAccessibility: ViewModifier {
    let person: DayPerson
    func body(content: Content) -> some View {
        content
            .accessibilityLabel(person.name)
            .accessibilityValue(person.conversationIDs.count == 1 ? "1 conversation" : "\(person.conversationIDs.count) conversations")
            .accessibilityHint("Shows the day's conversations with \(person.shortName)")
            .accessibilityIdentifier("day.person.\(person.id)")
    }
}

/// A bubble's tap: that person's part of the day. The summary's lines about them (with their play chips), then the
/// day's conversations with them; a card opens its recap. Profile opens their page.
struct DayPersonSheet: View {
    let person: DayPerson
    /// The page's title: "Today", "Yesterday" or the date.
    let dayTitle: String
    let lines: [DayPageContent.Line]
    let recaps: [RecapConversation]
    @ObservedObject var player: DayMomentPlayer
    /// Opens a recap once the sheet has gone; nil on pages that open none.
    let openRecap: ((RecapConversation) -> Void)?
    @Environment(\.askCoordinator) private var asks
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: RecapSpacing.section) {
                    HStack(spacing: RecapSpacing.medium) {
                        DayPersonFace(person: person, size: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.name).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                            Text(subtitle).font(.subheadline).foregroundStyle(.recapQuiet)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                    }
                    if !lines.isEmpty {
                        VStack(alignment: .leading, spacing: RecapSpacing.medium) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                DayMomentRow(line: line, playing: line.moment != nil && line.moment == player.playingMoment) { player.toggle(line) }
                            }
                        }
                    }
                    if !recaps.isEmpty {
                        VStack(alignment: .leading, spacing: RecapSpacing.medium) {
                            ForEach(recaps) { recap in
                                Button { openRecap?(recap); dismiss() } label: {
                                    RecapCard(meta: recap.homeMeta, title: recap.homeTitle, gist: recap.homeGist, isBookmarked: recap.bookmarked)
                                }
                                .buttonStyle(.plain)
                                .disabled(openRecap == nil)
                                .accessibilityLabel(recap.accessibilityLabel)
                                .accessibilityHint("Opens this recap")
                                .accessibilityIdentifier("day.person.recap.\(recap.id)")
                            }
                        }
                    }
                }
                .padding(.horizontal, RecapSpacing.page)
                .padding(.top, RecapSpacing.small)
                .padding(.bottom, RecapSpacing.pageSection)
            }
            .accessibilityIdentifier("day.person.sheet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "xmark", role: .close) { dismiss() }.accessibilityIdentifier("day.person.done")
                }
                if let asks {
                    ToolbarItem(placement: .topBarLeading) {
                        NavigationLink {
                            DayPersonProfile(personID: person.id, ask: asks)
                        } label: {
                            Label("Profile", systemImage: "person.crop.circle")
                        }
                        .accessibilityIdentifier("day.person.profile")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var subtitle: String {
        let count = recaps.count
        let conversations = count == 1 ? "1 conversation" : "\(count) conversations"
        return "\(conversations) · \(dayTitle)"
    }
}

/// The person's page, pushed inside the sheet.
private struct DayPersonProfile: View {
    let personID: Int64
    @ObservedObject var ask: AskCoordinator
    @StateObject private var model: PeopleTopicsModel
    init(personID: Int64, ask: AskCoordinator) {
        self.personID = personID; self.ask = ask
        _model = StateObject(wrappedValue: PeopleTopicsModel(database: ask.database))
    }
    var body: some View {
        PersonPage(model: model, ask: ask, personID: personID)
            .task { await model.reloadForPresentation() }
    }
}
