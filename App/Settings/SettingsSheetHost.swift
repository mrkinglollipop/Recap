import SwiftUI

/// A sheet a Settings page asks a longer-lived view to present, for any editor that takes typed input.
///
/// Settings is a split view. Folding or unfolding the Duo swaps it between one stack and two columns, and the detail
/// column's views are built again, so a sheet presented from a page in it closed with the page and everything typed in
/// it (a pasted API key, a spending amount, a new template) was gone. `RoutineEditingHost` fixed that for routines;
/// this does it for the other editors. The sheet is presented from `ProviderSettingsView` itself, which stays put, so
/// the editor's own state survives. A page with no host above it presents its sheet itself, as before.
struct SettingsSheetItem: Identifiable {
    let id = UUID()
    let content: AnyView
    let onDismiss: () -> Void
}

@MainActor final class SettingsSheetHost: ObservableObject {
    @Published var item: SettingsSheetItem?
    /// Shows `content`. A sheet already showing is left alone (nothing here opens one over another).
    @discardableResult func present(_ content: AnyView, onDismiss: @escaping () -> Void) -> UUID? {
        guard item == nil else { return nil }
        let opened = SettingsSheetItem(content: content, onDismiss: onDismiss)
        item = opened
        return opened.id
    }
    /// Closes the sheet `id` opened, if it is still the one showing.
    func dismiss(_ id: UUID) { if item?.id == id { item = nil } }
    func finished(_ closed: SettingsSheetItem) { closed.onDismiss() }
}

private struct SettingsSheetHostKey: EnvironmentKey { static let defaultValue: SettingsSheetHost? = nil }
extension EnvironmentValues {
    /// Set by a screen that outlives a fold or unfold; Settings pages present their typed-input sheets through it.
    var settingsSheetHost: SettingsSheetHost? {
        get { self[SettingsSheetHostKey.self] }
        set { self[SettingsSheetHostKey.self] = newValue }
    }
}

/// Presents the host's sheet and hands the host to the pages below.
struct SettingsSheetPresentation: ViewModifier {
    @ObservedObject var host: SettingsSheetHost
    func body(content: Content) -> some View {
        content
            .environment(\.settingsSheetHost, host)
            .sheet(item: Binding(get: { host.item }, set: { if $0 == nil { host.item = nil } }), onDismiss: nil) { item in
                // A sheet inside this one presents for itself: the host shows one sheet at a time.
                item.content.environment(\.settingsSheetHost, nil)
                    .onDisappear { host.finished(item) }
            }
    }
}

private struct HostedSheet<Sheet: View>: ViewModifier {
    @Environment(\.settingsSheetHost) private var host
    @Binding var isPresented: Bool
    @State private var shown: UUID?
    let sheet: () -> Sheet
    func body(content: Content) -> some View {
        if let host {
            content.onChange(of: isPresented) { _, on in
                if on {
                    shown = host.present(AnyView(sheet()), onDismiss: { isPresented = false })
                } else if let shown {
                    host.dismiss(shown); self.shown = nil
                }
            }
        } else {
            content.sheet(isPresented: $isPresented, content: sheet)
        }
    }
}

private struct HostedItemSheet<Item: Identifiable, Sheet: View>: ViewModifier {
    @Binding var item: Item?
    let sheet: (Item) -> Sheet
    func body(content: Content) -> some View {
        content.hostedSheet(isPresented: Binding(get: { item != nil }, set: { if !$0 { item = nil } })) {
            if let item { sheet(item) }
        }
    }
}

extension View {
    /// `sheet(isPresented:)` for a Settings page: through the Settings host when there is one, so a fold or unfold
    /// does not close it. The sheet's content is built when it opens.
    func hostedSheet<Sheet: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Sheet) -> some View {
        modifier(HostedSheet(isPresented: isPresented, sheet: content))
    }
    /// `sheet(item:)` for a Settings page; see `hostedSheet(isPresented:)`.
    func hostedSheet<Item: Identifiable, Sheet: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Sheet) -> some View {
        modifier(HostedItemSheet(item: item, sheet: content))
    }
}
