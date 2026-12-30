import SwiftUI
import UIKit

/// P11: at the largest text sizes one long word can be wider than its column and break mid-word.
/// Step the type size down only enough to fit the longest word. At ordinary sizes nothing changes.
struct WholeWords: ViewModifier {
    let text: String
    let style: UIFont.TextStyle
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .dynamicTypeSize(...Self.largestFitting(text, style: style, width: width, upTo: typeSize))
            // The width the row offers, not the text's own, so a smaller size never feeds back into the measure.
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// The largest size at or below `current` whose longest word fits `width`. Before the first measure (width 0),
    /// and below the accessibility sizes, the current size stands.
    static func largestFitting(_ text: String, style: UIFont.TextStyle, width: CGFloat, upTo current: DynamicTypeSize) -> DynamicTypeSize {
        guard width > 0, current.isAccessibilitySize else { return current }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return current }
        for size in DynamicTypeSize.allCases.reversed() where size <= current {
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
            let font = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
            let widest = words.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            if widest.rounded(.up) <= width || size == .large { return size }
        }
        return current
    }
}

extension View {
    /// See `WholeWords`.
    func wholeWords(_ text: String, style: UIFont.TextStyle) -> some View {
        modifier(WholeWords(text: text, style: style))
    }
}
