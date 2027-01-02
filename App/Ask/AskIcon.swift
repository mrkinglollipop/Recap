import SwiftUI

enum AskIconPhase: Equatable { case idle, typing, thinking, streaming, done, failed }

/// Ask uses Recap's AI mark everywhere (bars turning into lines, `RecapAIMarkShape`). The top-bar item
/// draws it as the `recap.mark` symbol in a titled `Label`, so the Duo can move it into its side column.
/// The Pro Max row above the tab bar and the activity line draw it here. Its states change only
/// opacity, so they also run with Reduce Motion: working (typing, thinking, streaming) lights the six strokes one after
/// another, bars then lines, like the symbol's Variable Color; failed is the unlit flatline, dimmed.
struct AskMark: View {
    var phase: AskIconPhase = .idle
    /// The point size of the `recap.mark` symbol this matches. Its Regular-M ink is 0.74 of the point size tall (cap
    /// height plus overshoot) with a 0.078 stroke; 21 is what the Duo's side column renders bar symbols at (measured
    /// on the verify screenshots), so the Pro Max row and the activity line show the mark at the bar item's size.
    var pointSize: CGFloat = 21
    /// The owning presenter also pauses the glyph while its sheet covers it.
    var isActive = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false

    /// The catalog symbol for a phase: the unlit flatline when the question failed.
    static func symbol(_ phase: AskIconPhase) -> String { phase == .failed ? "recap.mark.unlit" : "recap.mark" }
    static let unit: CGFloat = (0.74 - 0.078) / 9.6
    static func working(_ phase: AskIconPhase) -> Bool { phase == .typing || phase == .thinking || phase == .streaming }
    /// One stroke's opacity while working: a 1.2 s sweep across the six layers in order, unlit strokes at 35 %.
    static func sweep(layer: Int, time t: Double) -> Double {
        let wave = 0.5 + 0.5 * cos(2 * .pi * (t / 1.2 - Double(layer) / 6))
        return 0.35 + 0.65 * pow(wave, 3)
    }

    var body: some View {
        let animating = Self.working(phase) && isActive && visible && scenePhase == .active
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animating)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(0..<6, id: \.self) { layer in
                    RecapAIMarkShape(layers: layer...layer, flat: phase == .failed)
                        .stroke(style: StrokeStyle(lineWidth: max(1, 0.078 * pointSize), lineCap: .round, lineJoin: .round))
                        .opacity(animating ? Self.sweep(layer: layer, time: time) : 1)
                }
            }
        }
        // The shape draws on a 24-unit square; one unit is (0.74 − 0.078) / 9.6 of the point size, so the bars'
        // 9.6-unit span plus the stroke is the symbol's ink height. Layout takes only the ink box.
        .frame(width: 24 * Self.unit * pointSize, height: 24 * Self.unit * pointSize)
        .frame(width: (16.8 * Self.unit + 0.078) * pointSize, height: 0.74 * pointSize)
        .opacity(phase == .failed ? 0.6 : 1)
        .animation(.easeInOut(duration: 0.25), value: phase)
        .accessibilityHidden(true)
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}
private struct AskEntry<RowLeading: View>: ViewModifier {
    let scope: AskStore.Scope
    let hint: String
    let contextHint: String?
    let foldedConversationIDs: [Int64]
    let enabled: Bool
    let search: Bool
    let rowLeading: RowLeading
    @Environment(\.askCoordinator) private var coordinator
    @Environment(\.controlsAboveTabBar) private var aboveTabBar
    @ViewBuilder func body(content: Content) -> some View {
        if let coordinator {
            content.modifier(AskPresentedEntry(coordinator: coordinator, scope: scope, hint: hint, contextHint: contextHint,
                                               foldedConversationIDs: foldedConversationIDs, enabled: enabled, search: search,
                                               aboveTabBar: aboveTabBar, rowLeading: rowLeading))
        } else {
            content.toolbar { if search && !aboveTabBar { DefaultToolbarItem(kind: .search, placement: .bottomBar) } }
                // PROMAX1: no Ask here; above the tab bar the screen puts its search field at the top itself.
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    if aboveTabBar && RowLeading.self != EmptyView.self {
                        rowLeading.padding(.horizontal, RecapSpacing.large).padding(.vertical, RecapSpacing.small)
                    }
                }
        }
    }
}
private struct AskPresentedEntry<RowLeading: View>: ViewModifier {
    @ObservedObject var coordinator: AskCoordinator
    let scope: AskStore.Scope
    let hint: String
    let contextHint: String?
    let foldedConversationIDs: [Int64]
    let enabled: Bool
    let search: Bool
    let aboveTabBar: Bool
    let rowLeading: RowLeading
    @State private var presenter = UUID()
    /// Both placements stay attached, each empty when unused, so a change of placement (rotation) keeps the screen's
    /// own view state.
    private func placed(_ content: Content) -> some View {
        content.toolbar {
            // HDR4: the screen's system search item keeps the bottom bar, placed explicitly rather than left to the
            // system's automatic `.toolbar` search placement, which dropped it on folded Home.
            if search && !aboveTabBar { DefaultToolbarItem(kind: .search, placement: .bottomBar) }
            // Home refinement (D3): Ask is a top-bar item, so on the Duo the system puts it in the trailing side column
            // with Share (`docs/design/hig-mocks/NOTES.md`). In the bottom bar it floated over the page's rows and play
            // controls; it never covers content now.
            if enabled && !aboveTabBar {
                ToolbarItem(placement: .topBarTrailing) { barSpark }
            }
        }
        // PROMAX1: the tab bar runs along the bottom and takes the bottom toolbar's row, so the spark sits in a
        // safe-area row just above it, trailing, beside the screen's own row content (the recap's player). A bar, not an
        // inset, so rows scrolling under it get the soft scroll edge instead of showing sharp through the glass.
        .safeAreaBar(edge: .bottom, spacing: 0) {
            if aboveTabBar && (enabled || RowLeading.self != EmptyView.self) {
                HStack(spacing: RecapSpacing.small) {
                    rowLeading.frame(maxWidth: .infinity, alignment: .leading)
                    if enabled { rowSpark }
                }.padding(.horizontal, RecapSpacing.large).padding(.vertical, RecapSpacing.small)
            }
        }
    }
    /// The person profile uses `AskMark` so Ask has the same glyph and states throughout the app.
    private var icon: some View {
        AskMark(phase: coordinator.iconPhase, isActive: !coordinator.presented)
    }
    private func openAsk() { coordinator.open(scope: scope, hint: hint, contextHint: contextHint, presenter: presenter, foldedConversationIDs: foldedConversationIDs) }
    /// The top-bar item is the `recap.mark` symbol with a title, a plain system item: the Duo moves only titled symbol
    /// items into its side column and leaves a custom view (a drawn glyph, like the pendant) in the content column's
    /// top bar, alone and apart from Share and ⋯ (`docs/design/hig-mocks/NOTES.md`). The symbol is the drawn mark's
    /// geometry (`docs/design/ai-icon/NOTES.md`); its working state is a ripple of light across its layers (opacity
    /// only, so it also runs with Reduce Motion) and failed is its unlit flatline.
    private var barSpark: some View {
        let phase = coordinator.iconPhase
        let working = !coordinator.presented && AskMark.working(phase)
        return Button(action: openAsk) {
            Label("New question", image: AskMark.symbol(phase))
                .symbolEffect(.variableColor.iterative.reversing, options: .repeating, isActive: working)
        }.accessibilityIdentifier("ask.open")
    }
    /// The bottom bar's glass circle, drawn by hand in a row of its own: the same 44 pt target and glass.
    private var rowSpark: some View {
        Button(action: openAsk) { icon.frame(width: 44, height: 44).contentShape(.circle) }
            .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
            .askSparkAccessibility()
    }
    func body(content: Content) -> some View {
        placed(content).sheet(isPresented: Binding(get: { coordinator.presented && coordinator.presenter == presenter }, set: { coordinator.presented = $0 })) {
            AskSheet(model: coordinator)
        }
        .environment(\.askWithDraft, askDraftAction)
    }
    private var askDraftAction: (@MainActor (String) -> Void)? {
        guard enabled else { return nil }
        return openWithDraft
    }
    /// FIXL1: Fix With Ask opens this screen's Ask with the line already quoted; nothing is sent until the owner sends it.
    private var openWithDraft: @MainActor (String) -> Void {
        let coordinator = coordinator, scope = scope, hint = hint, contextHint = contextHint, presenter = presenter, foldedConversationIDs = foldedConversationIDs
        return { (draft: String) in
            coordinator.open(scope: scope, hint: hint, contextHint: contextHint, presenter: presenter, foldedConversationIDs: foldedConversationIDs)
            if !coordinator.running { coordinator.draft = draft }
        }
    }
}
extension EnvironmentValues {
    /// FIXL1: opens the screen's Ask with a draft question, where the screen has Ask.
    @Entry var askWithDraft: (@MainActor (String) -> Void)?
}
private extension View {
    func askSparkAccessibility() -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("New question").accessibilityIdentifier("ask.open")
    }
}
extension View {
    /// Ask is a top-bar trailing item (the Duo's side column, beside Share). `search`: also place the screen's system
    /// search item (from `.searchable(placement: .toolbar)`) in the bottom bar. When the tab bar runs along the bottom
    /// (`controlsAboveTabBar`) there is no bottom bar: the screen puts its search field at the top of its list, and Ask
    /// sits in a row of its own above the tab bar, which the content is inset above (it never covers a row).
    func askEntry(scope: AskStore.Scope = .everything, hint: String = "", contextHint: String? = nil, foldedConversationIDs: [Int64] = [],
                  enabled: Bool = true, search: Bool = false) -> some View {
        modifier(AskEntry(scope: scope, hint: hint, contextHint: contextHint, foldedConversationIDs: foldedConversationIDs, enabled: enabled, search: search, rowLeading: EmptyView()))
    }
    /// PROMAX1: as above; when the controls sit above the tab bar, `rowLeading` shares the spark's row (the recap's
    /// player). Elsewhere the screen places that content itself and this is not shown.
    func askEntry<RowLeading: View>(scope: AskStore.Scope = .everything, hint: String = "", contextHint: String? = nil, foldedConversationIDs: [Int64] = [],
                                    enabled: Bool = true, search: Bool = false,
                                    @ViewBuilder rowLeading: () -> RowLeading) -> some View {
        modifier(AskEntry(scope: scope, hint: hint, contextHint: contextHint, foldedConversationIDs: foldedConversationIDs, enabled: enabled, search: search, rowLeading: rowLeading()))
    }
}
