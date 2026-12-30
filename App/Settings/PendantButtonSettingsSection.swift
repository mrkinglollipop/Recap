import SwiftUI

struct PendantButtonSettingsSection: View {
    @ObservedObject var settings: AccountSettings = .standard
    @State private var saveFailed = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        Section {
            picker("Tap", event: 1, key: PendantButtonAction.tapKey)
            picker("Double Tap", event: 2, key: PendantButtonAction.doubleKey)
            if saveFailed { Text("Couldn’t save settings. Try again.").foregroundStyle(.red) }
        } header: { Text("Button") } footer: {
            Text("Hold for 3 seconds to turn the pendant off.")
        }
    }
    /// Settings redo, part 2: an inline menu, with one or two dots before the label for the press pattern. At
    /// accessibility sizes the label sits over the chosen action, so neither is cut short; VoiceOver reads the title
    /// and the chosen action either way.
    @ViewBuilder private func picker(_ title: String, event: Int32, key: String) -> some View {
        let selection = Binding(get: {
            PendantButtonAction.preferred(event: event, settings: settings)
        }, set: { (value: PendantButtonAction) in
            saveFailed = !settings.set(value.rawValue, forKey: key)
        })
        let choices = ForEach(PendantButtonAction.allCases) { Text(Self.title($0)).tag($0) }
        if typeSize.isAccessibilitySize {
            Menu {
                Picker(title, selection: selection) { choices }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        PressPattern(presses: Int(event))
                        Text(title).foregroundStyle(.primary)
                    }
                    Text(Self.title(selection.wrappedValue)).foregroundStyle(.tint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(title)
            .accessibilityValue(Self.title(selection.wrappedValue))
            .accessibilityIdentifier("pendant.button.\(event)")
        } else {
            Picker(selection: selection) { choices } label: {
                HStack(spacing: 12) {
                    PressPattern(presses: Int(event))
                    Text(title)
                }
            }
            .pickerStyle(.menu)
            .accessibilityLabel(title)
            .accessibilityValue(Self.title(selection.wrappedValue))
            .accessibilityIdentifier("pendant.button.\(event)")
        }
    }
    static func title(_ action: PendantButtonAction) -> String {
        switch action {
        case .bookmark: return "Bookmark"
        case .pauseResume: return "Pause or Resume"
        case .newConversation: return "New Conversation"
        case .nothing: return "Nothing"
        }
    }
}

/// One or two small dots: the press pattern of Tap and Double Tap.
private struct PressPattern: View {
    let presses: Int
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<presses, id: \.self) { _ in Circle().frame(width: 7, height: 7) }
        }
        .foregroundStyle(.secondary)
        .frame(width: 30)
        .accessibilityHidden(true)
    }
}
