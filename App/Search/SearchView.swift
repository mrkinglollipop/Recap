import SwiftUI

/// Results for the system search field: one card per recap that mentions the words.
/// It only searches; there is nothing else to send a query to.
struct SearchScreen: View {
    @StateObject private var model: SearchModel
    /// Opens the Home recap that holds a line. True when it found one.
    let onOpen: (_ segmentID: Int64, _ startMilliseconds: Int64, _ importUID: String?) -> Bool
    /// Opens the same line and plays from it (the time chip). Nil shows a plain time.
    let onPlay: ((_ segmentID: Int64, _ startMilliseconds: Int64, _ importUID: String?) -> Bool)?
    /// Whether a hit has audio to play: every recording does; an import only when it kept its audio.
    let canPlay: (_ importUID: String?) -> Bool
    private let sample: Bool
    let submitRequest: Int
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding private var query: String

    /// `only` (HOM3) scopes results to these conversations, for search inside Bookmarked or Hidden.
    init(search: KeywordSearch, query: Binding<String>, submitRequest: Int = 0, sample: Bool = false, includeHidden: Bool = false,
         only: Set<Int64>? = nil, meaning: SearchMeaning? = nil, canPlay: @escaping (String?) -> Bool = { $0 == nil }, onPlay: ((Int64, Int64, String?) -> Bool)? = nil, onOpen: @escaping (Int64, Int64, String?) -> Bool) {
        // The scope goes into the search itself, so it applies before the line cap.
        let run: (@Sendable (String) throws -> KeywordSearch.OwnerSearchResult)? = only.map { ids in
            { input in try search.ownerSearch(input, includeHidden: includeHidden, only: ids) }
        }
        _model = StateObject(wrappedValue: SearchModel(search: search, debounce: .milliseconds(250), includeHidden: includeHidden, run: run,
                                                     meaning: meaning))
        self.submitRequest = submitRequest
        _query = query
        self.sample = sample
        self.onOpen = onOpen
        self.onPlay = onPlay
        self.canPlay = canPlay
    }

    var body: some View {
        Group {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Show nothing until there is a query, so an empty field does not look like a failed search.
                Color.clear
            } else if model.failed {
                ContentUnavailableView {
                    Label("Search Unavailable", systemImage: "magnifyingglass")
                } description: { Text("Your recaps are kept. Try again.") } actions: {
                    Button("Try Again") { model.submit() }
                }
            } else if let outcome = model.outcome, outcome.result.groups.isEmpty, model.meaning.isEmpty {
                SearchEmptyState(query: outcome.query)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: RecapSpacing.medium) { results }
                        .padding(.horizontal, RecapSpacing.medium)
                        .padding(.top, RecapSpacing.small).padding(.bottom, RecapSpacing.section)
                }.scrollDismissesKeyboard(.interactively)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .recapBackground))
            .task {
                // A sample launch opens with its term already searched, once.
                if sample, let term = SearchLaunch.takeSampleTerm() {
                    query = term
                    model.setQuery(term); model.submit()
                    await model.settle()
                    if let index = SearchLaunch.takeSampleOpen(), let hit = model.hit(at: index) { _ = model.open(hit, onOpen: onOpen) }
                } else { model.setQuery(query) }
            }
            .onChange(of: query) { _, value in if model.query != value { model.setQuery(value) } }
            .onChange(of: submitRequest) { _, _ in model.submit() }
    }

    @ViewBuilder private var results: some View {
        if let outcome = model.outcome {
            if !outcome.result.groups.isEmpty {
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    Text("\(outcome.result.groups.count) \(outcome.result.groups.count == 1 ? "conversation" : "conversations")")
                        .font(.footnote).foregroundStyle(.recapQuiet).accessibilityAddTraits(.isHeader)
                    if outcome.result.moreExist {
                        Text(SearchPresentation.capLine).font(.footnote).foregroundStyle(.recapQuiet)
                    }
                }.padding(.horizontal, RecapSpacing.xSmall)
                ForEach(outcome.result.groups) { group in card(group, query: outcome.query) }
            }
            if !model.meaning.isEmpty {
                // Audit F2: lines that mean the query without using its words, below the exact matches.
                Text("By Meaning").font(.footnote.weight(.semibold)).textCase(.uppercase).foregroundStyle(.recapQuiet)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("search.meaning")
                    .padding(.horizontal, RecapSpacing.xSmall).padding(.top, outcome.result.groups.isEmpty ? 0 : RecapSpacing.small)
                ForEach(model.meaning) { group in card(group, query: "") }
            }
        } else {
            ProgressView("Searching")
        }
    }

    private func card(_ group: KeywordSearch.Group, query: String) -> some View {
        RecapCard(meta: SearchPresentation.meta(for: group), title: group.title, gist: "") {
            ForEach(Array(group.hits.enumerated()), id: \.offset) { _, hit in
                lineButton(hit, in: group, query: query)
            }
        }
    }

    /// The quote opens the transcript at that line, silently; the time plays from that moment.
    /// A match with no audio (an imported transcript) shows its time as plain text.
    private func lineButton(_ hit: KeywordSearch.Hit, in group: KeywordSearch.Group, query: String) -> some View {
        // Clock time, as recap and day chips show it; an import with no known time keeps its offset from the start.
        let time = group.timeKnown
            ? TranscriptTimestamp.clock(Date(timeIntervalSince1970: Double(hit.anchor.start) / 1000))
            : recapClock(Double(max(0, hit.anchor.start - group.start)) / 1000)
        let play = canPlay(hit.importUID) ? onPlay : nil
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.xSmall))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: RecapSpacing.small))
        return layout {
            Button {
                _ = model.open(hit, onOpen: onOpen)
            } label: {
                Text(SearchPresentation.highlighted(hit.anchor.quote, query: query))
                    .font(.subheadline).foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading).contentShape(.rect)
            }.buttonStyle(.plain)
                .accessibilityLabel("\(hit.anchor.quote), \(time)")
                .accessibilityHint("Opens the transcript at this line")
                .accessibilityIdentifier("search.hit.\(hit.anchor.segmentID).\(hit.anchor.start)")
            if let play {
                Button {
                    _ = model.open(hit, onOpen: play)
                } label: { TimeChip(time) }.buttonStyle(.plain)
                    .accessibilityLabel("Play from \(time)")
                    .accessibilityIdentifier("search.play.\(hit.anchor.segmentID).\(hit.anchor.start)")
            } else {
                Text(time).font(.footnote.weight(.semibold)).monospacedDigit().foregroundStyle(.recapQuiet)
                    .frame(minHeight: RecapStyle.minimumTapTarget).accessibilityHidden(true)
            }
        }
    }
}

/// Keep the system search states scrollable when their full text is taller than the viewport at AX5.
struct SearchEmptyState: View {
    var query: String? = nil

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                Group {
                    if let query { ContentUnavailableView.search(text: query) }
                    else { ContentUnavailableView.search }
                }
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }.scrollDismissesKeyboard(.interactively)
        }
    }
}
