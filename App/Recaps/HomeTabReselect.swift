import Combine
import SwiftUI

/// Carries an active Recaps-tab tap from the tab bar to Home without coupling the two views.
@MainActor final class HomeTabReselect: ObservableObject {
    static let shared = HomeTabReselect()
    @Published private(set) var request = 0

    private init() {}

    func send() { request += 1 }
}

/// Carries an active People-tab tap from the tab bar to People: it pops back to the People list (iOS tab re-tap).
@MainActor final class PeopleTabReselect: ObservableObject {
    static let shared = PeopleTabReselect()
    @Published private(set) var request = 0

    private init() {}

    func send() { request += 1 }
}

extension EnvironmentValues {
    /// HOMETAB1: bumped by a Recaps-tab re-tap. Home's detail column (the day page) scrolls back to its top on each
    /// change, as the list does, so one tap puts both columns at the top.
    var homeScrollToTopRequest: Int {
        get { self[HomeScrollToTopKey.self] }
        set { self[HomeScrollToTopKey.self] = newValue }
    }
}

private struct HomeScrollToTopKey: EnvironmentKey {
    static let defaultValue = 0
}
