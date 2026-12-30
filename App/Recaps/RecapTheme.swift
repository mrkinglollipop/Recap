import SwiftUI
import UIKit

/// The app's colors, drawn from the Mineral Wash icon: warm paper and navy ink in light mode,
/// the icon's night blue in dark mode. Each token stands in for the Apple system color of the same role, so a screen
/// swaps `.systemBackground` for `.recapBackground` and keeps its structure. Values live in the asset catalog.
extension UIColor {
    /// Plain pages (the day page, a recap, search). Apple's role: systemBackground.
    static let recapBackground = UIColor(named: "RecapBackground") ?? .systemBackground
    /// Cards on a plain page. Apple's role: secondarySystemBackground.
    static let recapSecondaryBackground = UIColor(named: "RecapSecondaryBackground") ?? .secondarySystemBackground
    /// Behind grouped lists and forms. Apple's role: systemGroupedBackground.
    static let recapGroupedBackground = UIColor(named: "RecapGroupedBackground") ?? .systemGroupedBackground
    /// Rows and cards on a grouped page. Apple's role: secondarySystemGroupedBackground.
    static let recapGroupedCard = UIColor(named: "RecapGroupedCard") ?? .secondarySystemGroupedBackground
    /// Primary text: navy ink in light mode, white in dark. Apple's role: label.
    static let recapInk = UIColor(named: "RecapInk") ?? .label
}

extension ShapeStyle where Self == Color {
    static var recapBackground: Color { Color(uiColor: .recapBackground) }
    static var recapSecondaryBackground: Color { Color(uiColor: .recapSecondaryBackground) }
    static var recapGroupedBackground: Color { Color(uiColor: .recapGroupedBackground) }
    static var recapGroupedCard: Color { Color(uiColor: .recapGroupedCard) }
    static var recapInk: Color { Color(uiColor: .recapInk) }
}

/// A grouped list or form in the app's colors: the paper (or night) ground behind it and the card color on its rows.
/// `RecapRows` sets the rows; a row that sets its own `listRowBackground` keeps it.
extension View {
    func recapGroupedList() -> some View {
        scrollContentBackground(.hidden).background(Color.recapGroupedBackground)
    }
}

/// Wraps a list's content so every row takes the card color.
struct RecapRows<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        Group { content }.listRowBackground(Color.recapGroupedCard)
    }
}

enum RecapTheme {
    /// Once at launch: navigation bar titles, which UIKit draws, in the same ink as the rest of the text.
    @MainActor static func installAppearance() {
        let ink: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.recapInk]
        UINavigationBar.appearance().titleTextAttributes = ink
        UINavigationBar.appearance().largeTitleTextAttributes = ink
    }
}

/// Once, at the root: ink for primary text.
struct RecapThemeRoot: ViewModifier {
    func body(content: Content) -> some View {
        content.foregroundStyle(Color.recapInk)
    }
}
