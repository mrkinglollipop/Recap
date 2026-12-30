import SwiftUI
import AppIntents

/// The Topics tab (PT1a, mocks pt09 and pt10): pinned first, New topic, Select then Merge or Delete, swipe to Hide or Delete.
struct TopicsView: View {
    @ObservedObject var model: PeopleTopicsModel
    @ObservedObject var ask: AskCoordinator
    @State private var search = ""
    @State private var selecting = false
    @State private var selected: Set<Int64> = []
    @State private var adding = false
    @State private var newTitle = ""
    @State private var merging: [MergeSheet.Option]?
    @State private var deleting: [PeopleTopicsStore.TopicRow]?
    /// TGRP1: groups the owner opened (newline-separated names); every group starts closed so the list is a quick glance.
    @AccountText("topics.openGroups") private var openGroupsText = ""
    @AccountText("topics.organizeDismissed") private var organizeDismissed = ""
    @AccountText("topics.tidyDismissed") private var tidyDismissed = ""
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var renamingGroup: String?
    @State private var addingGroup = false
    @State private var groupName = ""

    private func matches(_ topic: PeopleTopicsStore.TopicRow) -> Bool {
        search.isEmpty || topic.title.localizedCaseInsensitiveContains(search) || topic.aliases.contains { $0.localizedCaseInsensitiveContains(search) }
    }
    private var pinned: [PeopleTopicsStore.TopicRow] { model.topics.filter { $0.pinned && matches($0) } }
    private var rest: [PeopleTopicsStore.TopicRow] { model.topics.filter { !$0.pinned && matches($0) } }

    // TGRP1 groups. A topic not yet placed is listed under Other.
    private var isGrouped: Bool { model.topics.contains { $0.group != nil } }
    private func groupOf(_ topic: PeopleTopicsStore.TopicRow) -> String { topic.group ?? TopicGroups.other }
    private var groupNames: [String] { TopicGroups.ordered(rest.map(groupOf)) }
    /// Every group in use, for the selection bar's Group menu.
    private var allGroups: [String] { TopicGroups.ordered(model.topics.compactMap(\.group)) }
    @ViewBuilder private var suggestion: some View {
        if model.grouper != nil, !selecting, search.isEmpty, !model.organizing, !model.tidying,
           model.groupProposal == nil, model.tidyProposal == nil {
            let count = model.topics.count
            if TopicTidy.suggest(conversations: model.topics.map(\.conversations), dismissed: tidyDismissed) {
                suggestionRow("Tidy \(count) topics", detail: "Most hold one conversation", id: "topics.suggestTidy",
                              action: { Task { await model.tidyTopics() } }, dismiss: { tidyDismissed = String(count) })
            } else if let offer = TopicGroups.Suggestion.evaluate(groups: model.topics.map(\.group), dismissed: organizeDismissed) {
                suggestionRow(offer.grouped ? "Reorganize Groups" : "Organize into Groups",
                              detail: offer.grouped ? "\(offer.count) topics aren’t in a group yet." : "Sort \(offer.count) topics into a few groups. You see it first.",
                              id: "topics.suggestOrganize", action: { Task { await model.organizeTopics() } }, dismiss: { organizeDismissed = offer.dismissalKey })
            }
        }
    }
    private var openGroups: Set<String> { Set(openGroupsText.split(separator: "\n").map(String.init)) }
    /// A search shows every match, so every group is open while searching.
    private func isOpen(_ name: String) -> Bool { !search.isEmpty || openGroups.contains(name) }
    private func setOpen(_ name: String, _ open: Bool) {
        var groups = openGroups
        if open { groups.insert(name) } else { groups.remove(name) }
        openGroupsText = groups.sorted().joined(separator: "\n")
    }

    @State private var detailID: Int64?
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar

    init(model: PeopleTopicsModel, ask: AskCoordinator, initialSelection: Int64? = nil) {
        self.model = model; self.ask = ask
        _detailID = State(initialValue: initialSelection)
        _compactColumn = State(initialValue: initialSelection == nil ? .sidebar : .detail)
    }
    @ObservedObject private var opening = SiriOpening.shared
    private func openLink() {
        if case .screen(.topics) = opening.destination {
            detailID = nil
            compactColumn = .sidebar
            opening.consumed()
            return
        }
        guard case .topic(let id) = opening.destination else { return }
        model.reload()
        detailID = id
        compactColumn = .detail
        opening.consumed()
    }
    var body: some View {
        ToggleOnlySplitView(preferredCompactColumn: $compactColumn) {
            List(selection: $detailID) { RecapRows {
                suggestion
                if !pinned.isEmpty { Section("Pinned") { ForEach(pinned) { row($0) } } }
                if !rest.isEmpty {
                    if isGrouped {
                        ForEach(groupNames, id: \.self) { name in
                            let members = rest.filter { groupOf($0) == name }
                            Section {
                                if isOpen(name) { ForEach(members) { row($0) } }
                            } header: { groupHeader(name, count: members.count) }
                        }
                    } else if pinned.isEmpty { ForEach(rest) { row($0) } }
                    else { Section("Topics") { ForEach(rest) { row($0) } } }
                }
                if !selecting && !model.hidden.isEmpty && search.isEmpty {
                    Section {
                        NavigationLink { HiddenTopicsView(model: model) } label: {
                            HStack { Text("Hidden"); Spacer(minLength: 8); Text("\(model.hidden.count)").foregroundStyle(.recapQuiet) }
                        }.accessibilityIdentifier("topics.hidden")
                    }
                }
            } }.recapGroupedList().listStyle(.insetGrouped)
                .overlay { if model.loaded && model.topics.isEmpty && model.hidden.isEmpty { ContentUnavailableView {
                    Label("No Topics Yet", systemImage: "tag")
                } description: { Text("Recap groups conversations by subject.") } actions: {
                    Button("New Topic") { adding = true }
                } } }
                .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search topics")
                .onChange(of: TopicGroups.Suggestion.measure(model.topics.map(\.group)).dismissalKey) {
                    organizeDismissed = TopicGroups.Suggestion.lowered(organizeDismissed, to: TopicGroups.Suggestion.measure(model.topics.map(\.group)))
                }
                .navigationTitle(selecting ? "\(selected.count) Selected" : "Topics")
                .toolbar { toolbar }
                // Selecting owns the bottom bar: the tab bar steps aside and Ask is not shown over it.
                .hidesTabBarWhileSelecting(selecting)
                .askEntry(enabled: !selecting)
                .editToast(model)
                .alert("New topic", isPresented: $adding) {
                    TextField("Name", text: $newTitle).textInputAutocapitalization(.sentences)
                    Button("Cancel", role: .cancel) { newTitle = "" }
                    Button("Add") { let title = newTitle; newTitle = ""; model.perform { try $0.createTopic(title: title) } }
                } message: { Text("Recap adds matching conversations.") }
                .sheet(item: Binding(get: { merging.map { MergeRequest(options: $0) } }, set: { if $0 == nil { merging = nil } })) { request in
                    MergeSheet(noun: "topics", options: request.options) { keep in merge(keep: keep, among: request.options) }
                }
                .alert(deleteTitle, isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { topics in
                    Button("Delete", role: .destructive) { for topic in topics { model.perform { try $0.deleteTopic(id: topic.id) } }; selecting = false; selected = [] }
                    Button("Cancel", role: .cancel) { }
                } message: { _ in Text("Its conversations stay.") }
                .alert("Rename Group", isPresented: Binding(get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } })) {
                    TextField("Name", text: $groupName).textInputAutocapitalization(.words)
                    Button("Cancel", role: .cancel) { }
                    Button("Rename") { if let old = renamingGroup { renameGroup(old, to: groupName) } }
                } message: { Text("Its topics stay in it when Recap reorganizes.") }
                .alert("New Group", isPresented: $addingGroup) {
                    TextField("Name", text: $groupName).textInputAutocapitalization(.words)
                    Button("Cancel", role: .cancel) { }
                    Button("Add") { move(toGroup: groupName) }
                } message: { Text("The selected topics move into it.") }
                .sheet(item: $model.tidyProposal) { proposal in
                    TopicTidyPreview(model: model, proposal: proposal, regular: sizeClass == .regular)
                        .presentationSizing(.page)
                }
                .sheet(item: Binding(get: { model.groupProposal.map(ProposalRequest.init) }, set: { if $0 == nil { model.groupProposal = nil } })) { request in
                    TopicGroupPreview(model: model, proposal: request.proposal) { keep, options in merge(keep: keep, among: options) }
                }
        } detail: {
            NavigationStack {
                if let detailID {
                    TopicPage(model: model, ask: ask, topicID: detailID, onClose: { self.detailID = nil; compactColumn = .sidebar }).id(detailID)
                } else {
                    ContentUnavailableView("Select a Topic", systemImage: "tag", description: Text("Choose a topic to see its conversations."))
                        .background(Color.recapBackground)
                }
            }
        }
            .task(id: opening.request) { openLink(); await model.reloadForPresentation(placingTopics: true) }
            .onChange(of: model.revision) { _, _ in
                if let detailID, !model.topics.contains(where: { $0.id == detailID }) {
                    self.detailID = nil; compactColumn = .sidebar
                }
            }
    }
    private struct MergeRequest: Identifiable { let options: [MergeSheet.Option]; var id: [Int64] { options.map(\.id) } }
    private struct ProposalRequest: Identifiable {
        let proposal: TopicGroupProposal
        var id: [String] { proposal.groups.map(\.name) }
    }

    /// A native section header that opens and closes its group; hold it to rename the group.
    private func groupHeader(_ name: String, count: Int) -> some View {
        let open = isOpen(name)
        return Button { withAnimation(.snappy) { setOpen(name, !open) } } label: {
            HStack(spacing: 8) {
                Text(name).font(.headline).foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                Text("\(count)").foregroundStyle(.recapQuiet).monospacedDigit()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color.accentColor)
                    .rotationEffect(.degrees(open ? 90 : 0)).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).textCase(nil)
        .disabled(!search.isEmpty)
        .contextMenu {
            Button("Rename Group", systemImage: "pencil") { groupName = name; renamingGroup = name }
        }
        .accessibilityLabel("\(name), \(count) topics")
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("topics.group.\(name)")
    }

    private func move(toGroup raw: String) {
        let ids = Array(selected), name = TopicGroups.clean(raw)
        groupName = ""
        guard !ids.isEmpty, let undo = model.perform({ try $0.moveTopics(ids, toGroup: name) }) else { return }
        selecting = false; selected = []
        setOpen(name, true)
        model.undoable("Moved to \(name)", undo)
    }
    private func renameGroup(_ old: String, to raw: String) {
        let name = TopicGroups.clean(raw)
        groupName = ""
        guard name != old, let undo = model.perform({ try $0.renameGroup(old, to: name) }) else { return }
        if openGroups.contains(old) { setOpen(old, false); setOpen(name, true) }
        model.undoable("Renamed to \(name)", undo)
    }

    @ViewBuilder private func row(_ topic: PeopleTopicsStore.TopicRow) -> some View {
        let content = HStack(spacing: 12) {
            if selecting {
                Image(systemName: selected.contains(topic.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected.contains(topic.id) ? Color.accentColor : Color.recapQuiet).font(.title3).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(topic.title).lineLimit(3)
                Text(conversationCount(topic.conversations)).font(.subheadline).foregroundStyle(.recapQuiet)
            }
            Spacer(minLength: 8)
            if topic.pinned { Image(systemName: "pin.fill").foregroundStyle(.recapQuiet).imageScale(.small).accessibilityLabel("Pinned") }
        }
        if selecting {
            Button { if selected.contains(topic.id) { selected.remove(topic.id) } else { selected.insert(topic.id) } } label: { content.contentShape(Rectangle()) }.buttonStyle(.plain)
                .accessibilityAddTraits(selected.contains(topic.id) ? .isSelected : [])
                .accessibilityIdentifier("topic.\(topic.title)")
        } else {
            NavigationLink(value: topic.id) { content }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = [topic] }
                    Button("Hide", systemImage: "eye.slash") { hide(topic) }.tint(.gray)
                }
                .swipeActions(edge: .leading) {
                    Button(topic.pinned ? "Unpin" : "Pin", systemImage: topic.pinned ? "pin.slash" : "pin") { model.perform { try $0.setPinned(id: topic.id, !topic.pinned) } }.tint(.gray)
                }
                .accessibilityIdentifier("topic.\(topic.title)")
        }
    }

    private func suggestionRow(_ title: String, detail: String, id: String, action: @escaping () -> Void, dismiss: @escaping () -> Void) -> some View {
        Section {
            HStack(spacing: 12) {
                Button(action: action) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).foregroundStyle(Color.accentColor)
                        Text(detail).font(.footnote).foregroundStyle(.recapQuiet)
                    }
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier(id)
                Spacer(minLength: 8)
                Button(action: dismiss) {
                    Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(.recapQuiet)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Not Now")
                .accessibilityIdentifier("\(id).dismiss")
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarTrailing) { Button { selecting = false; selected = [] } label: { Label("Done", systemImage: "checkmark") } }
            ToolbarItemGroup(placement: .bottomBar) {
                Button { startMerge() } label: { Label("Merge", systemImage: "arrow.triangle.merge") }.disabled(selected.count < 2).accessibilityIdentifier("topics.merge")
                Spacer()
                Menu {
                    ForEach(allGroups, id: \.self) { name in Button(name) { move(toGroup: name) } }
                    Button("New Group…", systemImage: "plus") { groupName = ""; addingGroup = true }
                } label: { Label("Group", systemImage: "rectangle.3.group") }
                    .disabled(selected.isEmpty).accessibilityIdentifier("topics.group")
                Spacer()
                Button(role: .destructive) { deleting = model.topics.filter { selected.contains($0.id) } } label: { Label("Delete", systemImage: "trash") }
                    .disabled(selected.isEmpty).accessibilityIdentifier("topics.delete")
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) { Button { adding = true } label: { Label("New topic", systemImage: "plus") }.accessibilityIdentifier("topics.add") }
            if model.tidying {
                ToolbarItem(placement: .topBarTrailing) { ProgressView().accessibilityLabel("Tidy Topics") }
            } else if model.topics.count >= TopicGroups.minimumTopics {
                ToolbarItem(placement: .topBarTrailing) {
                    if model.organizing {
                        ProgressView().accessibilityLabel("Organizing topics")
                    } else {
                        Button { Task { await model.organizeTopics() } } label: {
                            Label(isGrouped ? "Reorganize Groups" : "Organize into Groups", systemImage: "rectangle.3.group")
                        }.accessibilityIdentifier("topics.organize")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { selecting = true } label: { Label("Select", systemImage: "checkmark.circle") }.disabled(model.topics.isEmpty).accessibilityIdentifier("topics.select")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Tidy Topics", systemImage: "arrow.triangle.merge") { Task { await model.tidyTopics() } }
                        .disabled(model.topics.isEmpty || model.grouper == nil)
                        .accessibilityIdentifier("topics.tidy")
                    if model.canUndoTidy {
                        Button("Undo Tidy", systemImage: "arrow.uturn.backward") { Task { await model.undoTidy() } }
                            .accessibilityIdentifier("topics.undoTidy")
                    }
                } label: { Label("More", systemImage: "ellipsis") }
                .disabled(model.organizing || model.tidying)
                .accessibilityIdentifier("topics.more")
            }
        }
    }

    private func hide(_ topic: PeopleTopicsStore.TopicRow) {
        guard model.perform({ try $0.setHidden(id: topic.id, true) }) != nil else { return }
        model.show("Hidden. Recap won’t suggest it.") { [weak model] in model?.perform { try $0.setHidden(id: topic.id, false) } }
    }
    private func startMerge() {
        merging = model.topics.filter { selected.contains($0.id) }.sorted { $0.conversations > $1.conversations }
            .map { .init(id: $0.id, title: $0.title, subtitle: conversationCount($0.conversations)) }
    }
    private func merge(keep: Int64, among options: [MergeSheet.Option]) {
        guard let kept = options.first(where: { $0.id == keep }) else { return }
        var undos: [PeopleTopicsStore.Undo] = []
        for option in options where option.id != keep {
            if let undo = model.perform({ try $0.mergeTopics(keep: keep, remove: option.id) }) { undos.append(undo) }
        }
        selecting = false; selected = []
        guard !undos.isEmpty else { return }
        model.show("Merged into \(kept.title)") { [weak model] in for undo in undos.reversed() { model?.perform { try $0.undo(undo) } } }
    }
    private var deleteTitle: String {
        guard let topics = deleting else { return "Delete?" }
        return topics.count == 1 ? "Delete \(topics[0].title)?" : "Delete \(topics.count) topics?"
    }
}

/// Topics Recap was told not to suggest (mock pt09, last state).
struct HiddenTopicsView: View {
    @ObservedObject var model: PeopleTopicsModel
    var body: some View {
        List { RecapRows {
            Section {
                ForEach(model.hidden) { topic in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(topic.title).lineLimit(3)
                            Text(conversationCount(topic.conversations)).font(.subheadline).foregroundStyle(.recapQuiet)
                        }
                        Spacer(minLength: 8)
                        Button("Show") { model.perform { try $0.setHidden(id: topic.id, false) } }.buttonStyle(.bordered)
                    }
                }
            } footer: { Text("Recap won’t suggest these.") }
        } }.recapGroupedList().overlay { if model.hidden.isEmpty { ContentUnavailableView("Nothing hidden", systemImage: "eye.slash") } }
            .navigationTitle("Hidden").navigationBarTitleDisplayMode(.inline).editToast(model)
    }
}

/// One topic (PT1a, mocks pt06 and pt10).
struct TopicPage: View {
    @ObservedObject var model: PeopleTopicsModel
    @ObservedObject var ask: AskCoordinator
    let topicID: Int64
    var onClose: (() -> Void)? = nil
    @ObservedObject private var settings = ProviderSettings.shared
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [PeopleTopicsStore.ConversationRow] = []
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var picking = false
    @State private var merging: [MergeSheet.Option]?
    @State private var adding = false
    @State private var confirmDelete = false

    private var topic: PeopleTopicsStore.TopicRow? { (model.topics + model.hidden).first { $0.id == topicID } }
    var body: some View {
        List { RecapRows {
            if let topic {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(topic.title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                            if topic.pinned { Image(systemName: "pin.fill").foregroundStyle(.recapQuiet).accessibilityLabel("Pinned") }
                        }
                        Text(subtitle(topic)).font(.subheadline).foregroundStyle(.recapQuiet)
                        if !topic.summary.isEmpty {
                            Text(topic.summary).padding(.top, RecapSpacing.large).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("topic.summary")
                        }
                        if topic.summaryUpdating || model.updatingSummaries.contains(topicID) {
                            ProgressView("Updating summary…").accessibilityIdentifier("topic.summary.progress")
                        }
                    }.listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                }
                Section("Conversations") {
                    ForEach(rows) { row in
                        ConversationLinkRow(row: row)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Remove", systemImage: "xmark") { remove(row, from: topic) }.tint(.gray)
                            }
                    }
                    if rows.isEmpty { ContentUnavailableView("No Conversations Yet", systemImage: "waveform", description: Text("Conversations about this topic will appear here.")) }
                }
                filesSection
            }
        } }.recapGroupedList().navigationBarTitleDisplayMode(.inline)
            .task {
                ask.reload()
                while !Task.isCancelled {
                    model.reload()
                    do { try await Task.sleep(for: .seconds(2)) } catch { break }
                }
            }
            .task(id: model.revision) { rows = (try? model.store?.conversations(topic: topicID)) ?? [] }
            .askEntry(scope: .topic(id: topicID), hint: topic?.title ?? "")
            .appEntityIdentifier(EntityIdentifier(for: TopicEntity.self, identifier: String(topicID)))
            .userActivity(RecapIdentity.id("topic"), element: String(topicID)) { _, activity in
                activity.title = topic?.title
                activity.appEntityIdentifier = EntityIdentifier(for: TopicEntity.self, identifier: String(topicID))
            }
            .task(id: topicID) {
                guard let database = ask.database,
                      let entity = try? await TopicEntityQuery(database: database).entities(for: [String(topicID)]).first else { return }
                SiriDonations.donate(OpenTopicIntent(target: entity))
            }
            .editToast(model)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button { adding = true } label: { Label("Add conversations", systemImage: "plus") }.accessibilityIdentifier("topic.add") }
                if let topic {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { newTitle = topic.title; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                            Button { model.perform { try $0.setPinned(id: topicID, !topic.pinned) } } label: { Label(topic.pinned ? "Unpin" : "Pin", systemImage: topic.pinned ? "pin.slash" : "pin") }
                            Button { picking = true } label: { Label("Merge with…", systemImage: "arrow.triangle.merge") }
                            Button { Task { await model.updateSummary(topicID) } } label: { Label("Update summary", systemImage: "arrow.clockwise") }
                                .disabled(settings.onDeviceOnly || topic.summaryUpdating || model.updatingSummaries.contains(topicID))
                                .accessibilityHint(settings.onDeviceOnly ? "Turn off On-device only to update summaries." : "")
                            if settings.onDeviceOnly { Text("Turn off On-device only to update summaries.") }
                            Divider()
                            Button { hide(topic) } label: { Label("Hide from suggestions", systemImage: "eye.slash") }
                            Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                        } label: { Label("More", systemImage: "ellipsis") }.accessibilityIdentifier("topic.more")
                    }
                }
            }
            .alert("Rename", isPresented: $renaming) {
                TextField("Name", text: $newTitle).textInputAutocapitalization(.sentences)
                Button("Cancel", role: .cancel) { }
                Button("Save") { let title = newTitle; model.perform { try $0.renameTopic(id: topicID, to: title) } }
            }
            .sheet(isPresented: $adding) { AddConversationsSheet(model: model, topicID: topicID, title: topic?.title ?? "topic") }
            .sheet(isPresented: $picking) {
                PickOtherSheet(title: "Merge with…", options: model.topics.filter { $0.id != topicID }
                    .map { .init(id: $0.id, title: $0.title, subtitle: conversationCount($0.conversations)) }) { other in
                    guard let topic else { return }
                    merging = [.init(id: topic.id, title: topic.title, subtitle: conversationCount(topic.conversations)), other]
                }
            }
            .sheet(item: Binding(get: { merging.map { Request(options: $0) } }, set: { if $0 == nil { merging = nil } })) { request in
                MergeSheet(noun: "topics", options: request.options) { keep in
                    guard let removed = request.options.first(where: { $0.id != keep }), let kept = request.options.first(where: { $0.id == keep }),
                          let undo = model.perform({ try $0.mergeTopics(keep: keep, remove: removed.id) }) else { return }
                    model.undoable("Merged into \(kept.title)", undo)
                    if keep != topicID { close() }
                }
            }
            .alert("Delete \(topic?.title ?? "")?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { if model.perform({ try $0.deleteTopic(id: topicID) }) != nil { close() } }
                Button("Cancel", role: .cancel) { }
            } message: { Text("Its conversations stay.") }
    }
    /// R41: what Ask made from this page, in a last section called Files.
    @ViewBuilder private var filesSection: some View {
        let files = ask.files.filter { $0.originTopicID == topicID }
        if !files.isEmpty { Section("Files") { ForEach(files, id: \.uid) { AskFileCard(file: $0, model: ask) } } }
    }
    private struct Request: Identifiable { let options: [MergeSheet.Option]; var id: [Int64] { options.map(\.id) } }

    private func subtitle(_ topic: PeopleTopicsStore.TopicRow) -> String {
        var text = conversationCount(rows.count)
        if let last = topic.lastSeen {
            let date = Date(timeIntervalSince1970: Double(last) / 1000)
            text += " · Updated " + (Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : dayLabel(last))
        }
        return text
    }
    private func remove(_ row: PeopleTopicsStore.ConversationRow, from topic: PeopleTopicsStore.TopicRow) {
        guard let undo = model.perform({ try $0.remove(conversation: row.id, fromTopic: topic.id) }) else { return }
        model.undoable("Removed from \(topic.title)", undo)
    }
    private func close() { if let onClose { onClose() } else { dismiss() } }

    private func hide(_ topic: PeopleTopicsStore.TopicRow) {
        guard model.perform({ try $0.setHidden(id: topic.id, true) }) != nil else { return }
        model.show("Hidden. Recap won’t suggest it.") { [weak model] in model?.perform { try $0.setHidden(id: topic.id, false) } }
        close()
    }
}

/// Add conversations to a topic (mock pt06, state 3): Suggested, then Recent, with checkboxes.
struct AddConversationsSheet: View {
    @ObservedObject var model: PeopleTopicsModel
    let topicID: Int64
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var suggested: [PeopleTopicsStore.ConversationRow] = []
    @State private var recent: [PeopleTopicsStore.ConversationRow] = []
    @State private var picked: Set<Int64> = []
    @State private var search = ""
    private func shown(_ rows: [PeopleTopicsStore.ConversationRow]) -> [PeopleTopicsStore.ConversationRow] {
        search.isEmpty ? rows : rows.filter { $0.title.localizedCaseInsensitiveContains(search) }
    }
    var body: some View {
        NavigationStack {
            List { RecapRows {
                if !shown(suggested).isEmpty { Section("Suggested") { ForEach(shown(suggested)) { row($0) } } }
                if !shown(recent).isEmpty { Section("Recent") { ForEach(shown(recent)) { row($0) } } }
            } }.recapGroupedList().overlay { if suggested.isEmpty && recent.isEmpty { ContentUnavailableView("Nothing to add", systemImage: "waveform") } }
                .searchable(text: $search, prompt: "Search conversations")
                .navigationTitle("Add to \(title)").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add", systemImage: "checkmark", role: .confirm) {
                            for id in picked.sorted() { model.perform { try $0.add(conversation: id, toTopic: topicID) } }
                            dismiss()
                        }.disabled(picked.isEmpty).accessibilityIdentifier("addconv.add")
                    }
                }
                .task {
                    guard let store = model.store else { return }
                    suggested = (try? store.suggestions(forTopic: topicID)) ?? []
                    let ids = Set(suggested.map(\.id))
                    recent = Array(((try? store.allConversations(excludingTopic: topicID)) ?? []).filter { !ids.contains($0.id) }.prefix(40))
                }
        }
    }
    private func row(_ row: PeopleTopicsStore.ConversationRow) -> some View {
        Button { if picked.contains(row.id) { picked.remove(row.id) } else { picked.insert(row.id) } } label: {
            HStack(spacing: 12) {
                Image(systemName: picked.contains(row.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(picked.contains(row.id) ? Color.accentColor : Color.recapQuiet).font(.title3).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title.isEmpty ? "Conversation" : row.title).foregroundStyle(Color.primary).lineLimit(3)
                    Text(dayLabel(row.startTime)).font(.subheadline).foregroundStyle(.recapQuiet)
                }
            }
        }.buttonStyle(.plain).accessibilityAddTraits(picked.contains(row.id) ? .isSelected : [])
    }
}

/// A conversation's topics (mock pt06, state 6): tick the ones it belongs in. Each tick is saved at once.
struct ConversationTopicsSheet: View {
    @ObservedObject var model: PeopleTopicsModel
    let conversationID: Int64
    @Environment(\.dismiss) private var dismiss
    @State private var inside: Set<Int64> = []
    @State private var adding = false
    @State private var newTitle = ""
    var body: some View {
        NavigationStack {
            List { RecapRows {
                Section {
                    ForEach(model.topics) { topic in
                        Button { toggle(topic) } label: {
                            HStack {
                                Text(topic.title).foregroundStyle(Color.primary).lineLimit(3)
                                Spacer(minLength: 8)
                                if inside.contains(topic.id) { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true) }
                            }
                        }.buttonStyle(.plain).accessibilityAddTraits(inside.contains(topic.id) ? .isSelected : [])
                    }
                }
                Section {
                    Button { adding = true } label: { Label("New topic", systemImage: "plus") }
                }
            } }.recapGroupedList().navigationTitle("Topics").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { dismiss() } } }
                .alert("New topic", isPresented: $adding) {
                    TextField("Name", text: $newTitle).textInputAutocapitalization(.sentences)
                    Button("Cancel", role: .cancel) { newTitle = "" }
                    Button("Add") {
                        let title = newTitle; newTitle = ""
                        if let id = model.perform({ try $0.createTopic(title: title) }) { model.perform { try $0.add(conversation: conversationID, toTopic: id) }; load() }
                    }
                } message: { Text("Recap adds matching conversations.") }
                .task { model.reload(); load() }
        }
    }
    private func load() { inside = Set((try? model.store?.topics(conversation: conversationID)) ?? []) }
    private func toggle(_ topic: PeopleTopicsStore.TopicRow) {
        if inside.contains(topic.id) { model.perform { try $0.remove(conversation: conversationID, fromTopic: topic.id) } }
        else { model.perform { try $0.add(conversation: conversationID, toTopic: topic.id) } }
        load()
    }
}
