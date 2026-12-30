import SwiftUI

/// A regular-width choice lasts for this foreground session, including folds and Settings.
struct RecapSidebarState {
    private(set) var visibility = NavigationSplitViewVisibility.all
    private var regularVisibility = NavigationSplitViewVisibility.all
    private var beforeSettings: NavigationSplitViewVisibility?
    private var importRequest = 0

    mutating func consumeImportRequest(_ request: Int) -> Bool {
        guard request > importRequest else { return false }
        importRequest = request
        return true
    }

    mutating func changed(_ value: NavigationSplitViewVisibility, regular: Bool, active: Bool = true) {
        // SwiftUI can collapse a regular split while its scene is inactive. That is not an owner toggle.
        guard !regular || active else { return }
        visibility = value
        // Equality compares the column kind: on iPhone, .automatic also equals an explicit .detailOnly.
        if regular, beforeSettings == nil { regularVisibility = value }
    }
    mutating func becameActive(regular: Bool) {
        guard regular else { return }
        visibility = .all
        regularVisibility = .all
        // Foregrounding can happen with Settings still covering Home. Its dismissal must not undo this.
        if beforeSettings != nil { beforeSettings = .all }
    }
    mutating func openingSettings() {
        // A second incoming file can arrive while Settings already covers Home.
        if beforeSettings == nil { beforeSettings = regularVisibility }
    }
    mutating func closedSettings(regular: Bool) {
        visibility = beforeSettings ?? regularVisibility
        // When Settings closes folded, keep the snapshot until Home expands again.
        if regular { beforeSettings = nil }
    }
    mutating func expanded(settingsPresented: Bool = false) {
        visibility = beforeSettings ?? regularVisibility
        if !settingsPresented { beforeSettings = nil }
    }
}
