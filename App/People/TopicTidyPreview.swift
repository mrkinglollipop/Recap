import SwiftUI

struct TopicTidyPreview: View {
    @ObservedObject var model: PeopleTopicsModel
    @State var proposal: TopicTidy.Proposal
    let regular: Bool
    @State private var selected = 0
    @State private var pushed: Int?
    @State private var errorText: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                mergeList
                if regular, proposal.merges.indices.contains(selected) {
                    Divider()
                    TopicTidyDetail(merge: $proposal.merges[selected]).id(selected)
                }
            }
            .navigationTitle("Tidy Topics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
            .safeAreaBar(edge: .bottom) { applyButton }
            .navigationDestination(item: $pushed) { index in
                TopicTidyDetail(merge: $proposal.merges[index])
            }
        }
        .onChange(of: regular) { if regular { pushed = nil } }
        .disabled(model.tidying)
        .interactiveDismissDisabled(model.tidying)
        .alert("Couldn’t save", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) { }
        } message: { Text(errorText ?? "") }
    }

    private var mergeList: some View {
        let total = model.topics.count
        return List {
            Section {
                ForEach(proposal.merges.indices, id: \.self) { index in
                    mergeRow(index, merge: $proposal.merges[index])
                }
            } header: {
                Text("\(total) topics become \(total - proposal.removed). Uncheck a merge to skip it.")
                    .textCase(nil).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func mergeRow(_ index: Int, merge: Binding<TopicTidy.Merge>) -> some View {
        let row = merge.wrappedValue
        return HStack(spacing: 8) {
            Button { merge.included.wrappedValue.toggle() } label: {
                Image(systemName: row.included ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(row.included ? Color.accentColor : Color.recapQuiet)
                    .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(row.name)
            .accessibilityAddTraits(row.included ? .isSelected : [])

            Button {
                selected = index
                if !regular { pushed = index }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).foregroundStyle(regular && selected == index ? Color.accentColor : Color.primary)
                        Text("\(row.selected.count) topics · \(row.conversationCount) conversations")
                            .font(.subheadline).foregroundStyle(.recapQuiet)
                    }
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .frame(minHeight: RecapStyle.minimumTapTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var applyButton: some View {
        Button {
            Task {
                do { try await model.applyTidy(proposal) }
                catch { errorText = PeopleTopicsModel.tidyMessage(error) }
            }
        } label: {
            Text("Merge \(proposal.affected) into \(proposal.results)")
                .font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget)
        }
        .buttonStyle(.glassProminent)
        .disabled(!proposal.canApply)
        .accessibilityIdentifier("topicTidy.apply")
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
}

private struct TopicTidyDetail: View {
    @Binding var merge: TopicTidy.Merge

    var body: some View {
        List {
            Section {
                TextField("Name", text: $merge.name, axis: .vertical)
                    .textInputAutocapitalization(.words)
            }
            Section {
                ForEach(merge.topics) { topic in
                    let checked = !merge.excluded.contains(topic.id)
                    Button {
                        if checked { merge.excluded.insert(topic.id) }
                        else { merge.excluded.remove(topic.id) }
                    } label: {
                        HStack {
                            Text(topic.title).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            if checked { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true) }
                        }
                        .frame(minHeight: RecapStyle.minimumTapTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(checked ? .isSelected : [])
                }
            } footer: {
                Text("\(merge.selected.count) topics, \(merge.conversationCount) conversations.")
            }
        }
    }
}
