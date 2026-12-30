import SwiftUI

/// The recap wand's "Choose in Settings…" opens Settings › AI over the recap, closed with Done.
struct RecapAISettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            AISettingsScreen()
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { dismiss() } } }
        }
    }
}

/// The wand's "Manage Templates…" opens Settings › Templates over the recap, closed with Done,
/// so a template can be added or edited without leaving the conversation.
struct RecapTemplatesSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            TemplatesSettingsScreen(onDeviceOnly: ProviderSettings.shared.onDeviceOnly)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { dismiss() } } }
        }
    }
}
