import SwiftUI

/// TGRP1: what Organize or Reorganize would do, shown before anything changes. Apply files every topic the owner has not
/// placed by hand; Cancel changes nothing. Topics that look like the same subject are offered first, each through the usual
/// Merge sheet, where the owner picks the name to keep.
struct TopicGroupPreview: View {
    @ObservedObject var model: PeopleTopicsModel
    let proposal: TopicGroupProposal
    let onMerge: (Int64, [MergeSheet.Option]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var merging: MergeRequest?
    @State private var merged: Set<[Int64]> = []

    private struct MergeRequest: Identifiable {
        let topics: [Int64]
        let options: [MergeSheet.Option]
        var id: [Int64] { topics }
    }

    private var rows: [Int64: PeopleTopicsStore.TopicRow] {
        Dictionary(model.topics.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    /// Suggestions whose topics are all still there, minus the ones merged from this sheet.
    private var merges: [[Int64]] {
        let rows = rows
        return proposal.merges.filter { set in !merged.contains(set) && set.allSatisfy { rows[$0] != nil } }
    }

    var body: some View {
        let rows = rows
        NavigationStack {
            List { RecapRows {
                if !merges.isEmpty {
                    Section {
                        ForEach(merges, id: \.self) { set in
                            Button { merging = request(set, rows: rows) } label: {
                                HStack(spacing: 12) {
                                    Text(set.compactMap { rows[$0]?.title }.joined(separator: " · ")).foregroundStyle(Color.primary)
                                    Spacer(minLength: 8)
                                    Text("Merge…").foregroundStyle(Color.accentColor)
                                }
                            }
                            .accessibilityIdentifier("topicGroups.merge")
                        }
                    } header: {
                        Text("Look Like the Same Topic")
                    } footer: {
                        Text("You choose which name to keep.")
                    }
                }
                ForEach(proposal.groups) { group in
                    let members = group.topics.compactMap { rows[$0] }
                    if !members.isEmpty {
                        Section {
                            ForEach(members) { Text($0.title) }
                        } header: {
                            Text(group.name)
                        } footer: {
                            if group.id == proposal.groups.last?.id {
                                Text("Topics you moved yourself stay where they are. Recaps don’t change.")
                            }
                        }
                    }
                }
            } }
            .recapGroupedList()
            .navigationTitle("Organize Topics").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply", systemImage: "checkmark", role: .confirm) { model.applyGroups(proposal) }.accessibilityIdentifier("topicGroups.apply")
                }
            }
            .sheet(item: $merging) { request in
                MergeSheet(noun: "topics", options: request.options) { keep in
                    onMerge(keep, request.options)
                    merged.insert(request.topics)
                }
            }
        }
    }

    private func request(_ set: [Int64], rows: [Int64: PeopleTopicsStore.TopicRow]) -> MergeRequest {
        let options = set.compactMap { rows[$0] }.sorted { $0.conversations > $1.conversations }
            .map { MergeSheet.Option(id: $0.id, title: $0.title, subtitle: conversationCount($0.conversations)) }
        return MergeRequest(topics: set, options: options)
    }
}
