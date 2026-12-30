import SwiftUI

struct RecapVersionsView: View {
    @Environment(\.dismiss) private var dismiss
    let database: RecapDatabase
    let conversationID: Int64
    @State private var versions: [RecapVersion] = []
    @State private var selected: RecapVersion?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List(versions) { version in
                Button { selected = version } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(label(version)).foregroundStyle(.primary)
                        Text(Date(timeIntervalSince1970: Double(version.createdAt) / 1000), style: .relative)
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }.accessibilityLabel("\(label(version)), \(Date(timeIntervalSince1970: Double(version.createdAt) / 1000).formatted())")
            }
            .overlay { if versions.isEmpty && error == nil { ContentUnavailableView("No Earlier Versions", systemImage: "clock") } }
            .navigationTitle("Versions").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", systemImage: "xmark", role: .close) { dismiss() } } }
            .navigationDestination(item: $selected) { version in
                RecapVersionPreview(version: version) { restore(version) }
            }
            .task { load() }
            .alert("Couldn’t load versions", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) { error = nil }
            } message: { Text(error ?? "Try again.") }
        }.presentationDetents([.medium, .large])
    }

    /// "Regroup" and versions carried in from a merged conversation read as what they are.
    private func label(_ version: RecapVersion) -> String {
        let source = version.source == "Regroup" ? "Before regrouping" : version.source == ConversationRename.versionSource ? "Before your edit" : version.source
        return version.conversationID == conversationID ? source : "\(source) · earlier conversation"
    }
    private func load() {
        do { versions = try RecapVersionStore(database: database).versions(conversationID: conversationID) }
        catch { self.error = error.localizedDescription }
    }
    private func restore(_ version: RecapVersion) {
        do {
            try RecapVersionStore(database: database).restore(version.id, conversationID: conversationID)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct RecapVersionPreview: View {
    let version: RecapVersion
    let restore: () -> Void
    private var content: (title: String?, gist: String?, sections: [(String, String)]) {
        guard let data = version.body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil, []) }
        let sections = (object["summary_sections"] as? [[String: Any]] ?? []).compactMap { row -> (String, String)? in
            guard let body = row["body"] as? String else { return nil }
            return (row["heading"] as? String ?? "", body)
        }
        return (object["title"] as? String, object["gist"] as? String, sections)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let title = content.title { Text(title).font(.title2.bold()) }
                if let gist = content.gist { Text(RecapEmphasis.attributed(gist)) }
                ForEach(Array(content.sections.enumerated()), id: \.offset) { _, section in
                    VStack(alignment: .leading, spacing: 6) {
                        if !section.0.isEmpty { Text(section.0).font(.headline) }
                        Text(section.1)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding()
        }.background(Color.recapBackground).navigationTitle("Version").navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Button("Restore") { restore() }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    .frame(maxWidth: .infinity).padding()
            }
    }
}
