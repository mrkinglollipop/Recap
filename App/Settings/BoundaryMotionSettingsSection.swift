import SwiftUI

struct BoundaryMotionSettingsSection: View {
    @ObservedObject var motion: BoundaryMotionSource
    var body: some View {
        Group {
            Toggle(isOn: Binding(get: { motion.enabled }, set: { motion.setEnabled($0) })) {
                SourceSwitchLabel("Find Conversation Ends", systemImage: "figure.walk", blocked: false)
            }
                .accessibilityIdentifier("privacy.boundaryMotion")
                .disabled(!motion.available)
            if let notice = motion.notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}
