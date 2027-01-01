import SwiftUI

/// The one split view in the app. Every screen reads the same device preference, and only the
/// explicit sidebar button writes it. Everything else the system does to the columns (size class
/// changes, fold/unfold, rotation, scene phase, app-switcher snapshots, sheets, notification
/// banners, navigation, data refreshes) is presentation bookkeeping: it is held in volatile state
/// and put back from the preference once the scene is active at regular width again.
struct ToggleOnlySplitView<Sidebar: View, Detail: View>: View {
    @ObservedObject private var preference = SidebarPreference.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var presented: NavigationSplitViewVisibility?
    @State private var width: CGFloat = 0
    @Binding private var preferredCompactColumn: NavigationSplitViewColumn
    private let idealPrimaryWidth: CGFloat
    /// HDR2: the sidebar puts the Hide Sidebar button in its own toolbar group (read from `recapSidebarToggle`).
    private let sidebarPlacesToggle: Bool
    private let sidebar: () -> Sidebar
    private let detail: () -> Detail

    init(preferredCompactColumn: Binding<NavigationSplitViewColumn>, idealPrimaryWidth: CGFloat = 360,
         sidebarPlacesToggle: Bool = false,
         @ViewBuilder sidebar: @escaping () -> Sidebar, @ViewBuilder detail: @escaping () -> Detail) {
        _preferredCompactColumn = preferredCompactColumn
        self.idealPrimaryWidth = idealPrimaryWidth
        self.sidebarPlacesToggle = sidebarPlacesToggle
        self.sidebar = sidebar
        self.detail = detail
    }

    private var shown: Bool { preference.shown }
    private var regular: Bool { sizeClass == .regular }
    private var desired: NavigationSplitViewVisibility { SplitPresentation.visibility(shown: shown) }
    private struct Context: Equatable {
        let active: Bool
        let regular: Bool
        let width: CGFloat
        let shown: Bool
    }
    private var context: Context {
        Context(active: scenePhase == .active, regular: regular, width: width, shown: shown)
    }
    private var visibility: Binding<NavigationSplitViewVisibility> {
        // Framework writes land in `presented` only. They never reach the saved preference.
        Binding(get: { presented ?? desired }, set: { presented = $0 })
    }
    private var compactColumn: Binding<NavigationSplitViewColumn> {
        Binding(get: {
            SplitPresentation.compactColumn(preferredCompactColumn, regular: regular)
        },
                set: { if !regular { preferredCompactColumn = $0 } })
    }
    var body: some View {
        NavigationSplitView(columnVisibility: visibility, preferredCompactColumn: compactColumn) {
            sidebar()
                .navigationSplitViewColumnWidth(min: 320, ideal: idealPrimaryWidth, max: 420)
                // Keep column policy attached while detail navigation pushes another page.
                .background(RecapSplitViewInteraction(regular: regular, shown: shown))
                .toolbar(removing: regular ? .sidebarToggle : nil)
                .toolbar {
                    if regular, shown, !sidebarPlacesToggle {
                        ToolbarItem(placement: .topBarTrailing) { toggle }
                    }
                }
                .environment(\.recapSidebarToggle,
                             regular && shown && sidebarPlacesToggle && preference.loaded ? RecapSidebarToggle(hide: toggleSidebar) : nil)
        } detail: {
            detail()
                .toolbar(removing: regular ? .sidebarToggle : nil)
                .toolbar {
                    if regular, !shown {
                        ToolbarItem(placement: .topBarLeading) { toggle }
                    }
                }
                .background(RecapSplitViewInteraction(regular: regular, shown: shown))
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width.rounded() }) { width = $0 }
        .task { await preference.hydrate() }
        .task(id: context) { await restoreAfterLayout() }
        .task(id: presented) { await restoreAfterLayout() }
    }
    private var toggle: some View {
        Button(action: toggleSidebar) {
            Label(shown ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.left")
        }.disabled(!preference.loaded)
    }
    private func toggleSidebar() {
        guard preference.loaded else { return }
        preference.toggle()
        presented = desired
    }
    private func restoreAfterLayout() async {
        await Task.yield()
        guard !Task.isCancelled, scenePhase == .active, regular else { return }
        // UIKit can discard the primary controller while producing a compact/background
        // snapshot without publishing a new visibility value. Clear that stale presentation
        // first so foregrounding re-applies `.all` as a real transition rather than a no-op.
        if shown, presented == .all { presented = nil; await Task.yield() }
        presented = desired
    }
}

/// The split's binding can be read during UIKit layout. It only sees a memory snapshot, even
/// when preferences are slow to respond at launch. All split screens share the same choice.
@MainActor final class SidebarPreference: ObservableObject {
    static let shared: SidebarPreference = {
        let key = "recaps.sidebarShown"
        return SidebarPreference(read: { UserDefaults.standard.object(forKey: key) as? Bool ?? true },
                                 write: { UserDefaults.standard.set($0, forKey: key) })
    }()
    @Published private(set) var shown = true
    @Published private(set) var loaded = false
    private var loading = false
    private let read: @Sendable () -> Bool
    private let write: @Sendable (Bool) -> Void
    private let writes = DispatchQueue(label: "recap.sidebar-preference", qos: .utility)

    init(read: @escaping @Sendable () -> Bool, write: @escaping @Sendable (Bool) -> Void) {
        self.read = read; self.write = write
    }

    func hydrate() async {
        guard !loaded, !loading else { return }
        loading = true
        shown = await Task.detached(priority: .utility, operation: read).value
        loaded = true
    }

    func toggle() {
        guard loaded else { return }
        shown.toggle()
        let value = shown
        writes.async { [write] in write(value) }
    }
}

/// HDR2: the shown sidebar's Hide Sidebar action, for a sidebar that groups the button with its own items.
/// Nil when the sidebar is folded away or hidden, or when the split view places the button itself.
struct RecapSidebarToggle {
    let hide: () -> Void
}

/// HDR2: hands the sidebar content the environment's `recapSidebarToggle`. A view's own `@Environment` reads where
/// that view sits, which for the screen that builds the split view is outside it, so the read happens in here.
struct RecapSidebarToggleReader<Content: View>: View {
    @Environment(\.recapSidebarToggle) private var toggle
    private let content: (RecapSidebarToggle?) -> Content

    init(@ViewBuilder content: @escaping (RecapSidebarToggle?) -> Content) {
        self.content = content
    }

    var body: some View { content(toggle) }
}

private struct RecapSidebarToggleKey: EnvironmentKey {
    static let defaultValue: RecapSidebarToggle? = nil
}

extension EnvironmentValues {
    var recapSidebarToggle: RecapSidebarToggle? {
        get { self[RecapSidebarToggleKey.self] }
        set { self[RecapSidebarToggleKey.self] = newValue }
    }
}

/// The pure rules behind ToggleOnlySplitView and its UIKit companion, testable without a window.
enum SplitPresentation {
    static func visibility(shown: Bool) -> NavigationSplitViewVisibility { shown ? .all : .detailOnly }
    static func compactColumn(_ column: NavigationSplitViewColumn, regular: Bool) -> NavigationSplitViewColumn {
        regular ? .sidebar : column
    }
    /// What the expanded UIKit split must do to match the saved choice, if anything.
    enum Correction: Equatable { case showPrimary, hidePrimary }
    static func correction(shown: Bool, regular: Bool, active: Bool, collapsed: Bool,
                           mode: UISplitViewController.DisplayMode) -> Correction? {
        guard regular, active, !collapsed, mode != .automatic else { return nil }
        let primaryVisible = mode != .secondaryOnly
        if shown, !primaryVisible { return .showPrimary }
        if !shown, primaryVisible { return .hidePrimary }
        return nil
    }
}
