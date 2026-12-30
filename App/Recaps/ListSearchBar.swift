import SwiftUI
import UIKit

/// PROMAX1: the system search field (UIKit's own UISearchBar: magnifying glass, placeholder, clear button, Cancel)
/// as a row a screen draws at the top of its list. Home's list sits in a NavigationStack inside the split view's
/// sidebar column, and on a compact iPhone that inner stack's `.searchable` navigation-bar drawer is never shown
/// (the field was missing from the screen and the accessibility tree), so where Home cannot use the bottom bar it
/// shows this field instead. Bound to the same text and presented state that `.searchable` would use. The screen must
/// attach it to a view that keeps its identity while the content under it changes (see `RecapsList.sidebar`): a new
/// UISearchBar mid-typing loses the keystrokes in flight.
struct ListSearchBar: UIViewRepresentable {
    @Binding var text: String
    @Binding var isPresented: Bool
    let prompt: String
    var identifier: String?
    var submit: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.returnKeyType = .search
        bar.delegate = context.coordinator
        bar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return bar
    }
    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.parent = self
        bar.placeholder = prompt
        bar.searchTextField.accessibilityIdentifier = identifier
        if bar.showsCancelButton != isPresented { bar.setShowsCancelButton(isPresented, animated: true) }
        // Focus follows the presented state only when it changes, as `.searchable(isPresented:)` does: a keyboard
        // dismissed by scrolling leaves the search open without the field taking focus back.
        let wasPresented = context.coordinator.presented
        context.coordinator.presented = isPresented
        if isPresented, !wasPresented, !bar.searchTextField.isFirstResponder {
            DispatchQueue.main.async { bar.searchTextField.becomeFirstResponder() }
        } else if !isPresented, wasPresented, bar.searchTextField.isFirstResponder {
            bar.searchTextField.resignFirstResponder()
        }
        // While the person types, the field owns its text and reports every change through the delegate; writing the
        // binding back mid-edit could only replace newer typing with an older value. Text set from outside (an initial
        // search, a reset when the search closes, which resigns focus just above) lands once the field is not editing.
        if bar.text != text, !bar.searchTextField.isEditing { bar.text = text }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView bar: UISearchBar, context: Context) -> CGSize? {
        let width = proposal.width ?? UIView.layoutFittingExpandedSize.width
        let fitted = bar.sizeThatFits(CGSize(width: width, height: UIView.layoutFittingExpandedSize.height))
        return CGSize(width: width, height: fitted.height)
    }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: ListSearchBar
        /// The presented state this bar last showed, so focus moves only on a change.
        var presented = false
        init(_ parent: ListSearchBar) { self.parent = parent }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            presented = true
            if !parent.isPresented { parent.isPresented = true }
            searchBar.setShowsCancelButton(true, animated: true)
        }
        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            parent.text = searchText
        }
        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            parent.submit()
            searchBar.searchTextField.resignFirstResponder()
        }
        func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
            presented = false
            searchBar.text = ""
            searchBar.searchTextField.resignFirstResponder()
            searchBar.setShowsCancelButton(false, animated: true)
            parent.text = ""
            parent.isPresented = false
        }
    }
}
