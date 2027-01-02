import SwiftUI
import QuickLook
import QuickLookThumbnailing
import PDFKit
import PhotosUI
import UniformTypeIdentifiers
import ImageIO

struct AskSheet: View {
    @ObservedObject var model: AskCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var importing = false
    @State private var choosingOwnModel = false
    @State private var pickingPhotos = false
    @State private var takingPhoto = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var followsBottom = true
    @State private var userScrolling = false
    @State private var detent = PresentationDetent.medium
    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if !model.hint.isEmpty {
                            Button { model.clearHint() } label: {
                                Label(model.hint, systemImage: "xmark.circle.fill").font(.footnote).padding(.horizontal, 12).frame(minHeight: 44).background(.quaternary, in: Capsule())
                            }.buttonStyle(.plain).accessibilityLabel("Remove hint: \(model.hint)").accessibilityIdentifier("ask.hint")
                        }
                        if model.threadID == nil && model.draft.isEmpty { recent }
                        ForEach(model.exchanges, id: \.uid) { exchange in
                            VStack(alignment: .leading, spacing: 16) {
                                HStack {
                                    Spacer(minLength: 40)
                                    // The question sits in tinted system glass, as Messages draws a sent message.
                                    Text(exchange.question).foregroundStyle(.white).padding(14)
                                        .glassEffect(.regular.tint(.accentColor), in: .rect(cornerRadius: 20))
                                }
                                if !exchange.attachments.isEmpty {
                                    ScrollView(.horizontal) {
                                        HStack(spacing: 8) {
                                            ForEach(exchange.attachments) { attachment in
                                                Button { model.openAttachment(attachment) } label: {
                                                    Label(attachment.name, systemImage: "paperclip").font(.caption).lineLimit(1).padding(.horizontal, 12).frame(minHeight: 44).background(.quaternary, in: Capsule())
                                                }.buttonStyle(.plain).accessibilityLabel("Open attachment: \(attachment.name)")
                                            }
                                        }
                                    }.scrollIndicators(.hidden).accessibilityIdentifier("ask.sent-attachments")
                                }
                                let live = model.running && exchange.uid == model.exchanges.last?.uid
                                let steps = model.steps(for: exchange)
                                if !exchange.isForgetNotice && (live || !steps.isEmpty) {
                                    AskActivityLine(steps: steps, running: live, phrase: model.progress.phrase, cost: live ? model.costText : nil, isStreaming: live && model.progress.isStreaming)
                                        .id(live ? "ask.progress" : "activity-" + exchange.uid)
                                }
                                let files = model.files(for: exchange)
                                if !exchange.isForgetNotice && (!exchange.answer.isEmpty || !files.isEmpty) {
                                    Text(exchange.modelLabel).font(.caption).foregroundStyle(.recapQuiet)
                                        .accessibilityIdentifier("ask.answer-model")
                                }
                                if exchange.isForgetNotice {
                                    Text(exchange.answer).font(.footnote).foregroundStyle(.recapQuiet)
                                } else if !exchange.answer.isEmpty {
                                    let answer = AskCitationText(exchange.answer, sources: exchange.sources)
                                    AskMarkdown(text: answer.markdown)
                                        .environment(\.openURL, OpenURLAction { url in
                                            if url.scheme == "recap-source" {
                                                if let source = answer.source(for: url) { model.play(source, exchange: exchange) }
                                                return .handled
                                            }
                                            return .systemAction
                                        })
                                }
                                if !live {
                                    ForEach(model.actions(for: exchange)) { action in
                                        AskActionCard(action: action, model: model)
                                    }
                                }
                                if !files.isEmpty {
                                    // One file takes the whole row; two or more share two columns.
                                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0)), count: files.count == 1 ? 1 : 2), alignment: .leading, spacing: 12) {
                                        ForEach(files, id: \.uid) { file in AskFileCard(file: file, model: model) }
                                    }
                                }
                                if exchange.state == "cancelled" || exchange.state == "incomplete" {
                                    HStack {
                                        Text(exchange.state == "cancelled" ? "Stopped. \(files.isEmpty ? "Text kept." : "Text and files kept.")" : "Partial answer kept.").font(.footnote).foregroundStyle(.recapQuiet)
                                        Spacer()
                                        Button(exchange.state == "incomplete" ? "Continue" : "Ask Again") { model.submit(exchange.state == "incomplete" ? "Continue" : exchange.question) }.disabled(model.running)
                                    }.accessibilityIdentifier("ask.kept")
                                } else if exchange.state == "failed" && !model.running {
                                    if let reason = exchange.ownModelFailureReason {
                                        OwnModelAskFailureView(reason: reason, message: exchange.plainError) {
                                            if reason == "tools" { choosingOwnModel = true }
                                            else { model.submit(exchange.question) }
                                        }
                                    } else if let notice = model.hostedNotice, exchange.uid == model.exchanges.last?.uid {
                                        VStack(alignment: .leading, spacing: 8) {
                                            HostedCloudLimitNotice(notice: notice)
                                            Button("Retry") { model.submit(exchange.question) }
                                        }.accessibilityIdentifier("ask.failed")
                                    } else {
                                        HStack(alignment: .top) {
                                            // One plain sentence beside Retry; the provider's own error stays in diagnostics.
                                            Text(exchange.providerError?.type == "refusal" ? "Claude declined this request."
                                                 : !exchange.answer.isEmpty ? "Answer interrupted. Partial text kept."
                                                 : exchange.plainError ?? "Could not finish the answer.")
                                                .font(.footnote).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                                            Spacer()
                                            Button("Retry") { model.submit(exchange.question) }
                                        }.accessibilityIdentifier("ask.failed")
                                    }
                                }
                                if !exchange.isForgetNotice && !exchange.answer.isEmpty && !model.running && exchange.uid == model.exchanges.last?.uid {
                                    HStack(spacing: 20) {
                                        Button { UIPasteboard.general.string = AskCitationText(exchange.answer, sources: exchange.sources).sharingText } label: { Label("Copy Answer", systemImage: "doc.on.doc") }
                                        ShareLink(item: AskCitationText(exchange.answer, sources: exchange.sources).sharingText) { Label("Share Answer", systemImage: "square.and.arrow.up") }
                                    }.labelStyle(.iconOnly).buttonStyle(.borderless).frame(minHeight: 44)
                                }
                            }.id(exchange.uid)
                        }
                        if let message = model.message { Text(message).font(.footnote).foregroundStyle(.recapQuiet).accessibilityIdentifier("ask.message") }
                        Color.clear.frame(height: 1).id("ask.bottom")
                    }.padding(20).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
                }.scrollDismissesKeyboard(.interactively)
                    .onScrollPhaseChange { _, phase in
                        userScrolling = phase == .interacting || phase == .decelerating
                    }
                    .onScrollGeometryChange(for: Bool.self) { geometry in
                        geometry.contentSize.height - geometry.visibleRect.maxY < 60
                    } action: { _, atBottom in
                        // Content growing must not be mistaken for the person scrolling away.
                        if userScrolling || atBottom { followsBottom = atBottom }
                    }
                    .onChange(of: model.exchanges.count) { _, _ in
                        followsBottom = true
                        proxy.scrollTo("ask.bottom", anchor: .bottom)
                    }
                    .onChange(of: model.exchanges.last?.answer) { _, _ in
                        if followsBottom && !userScrolling { proxy.scrollTo("ask.bottom", anchor: .bottom) }
                    }
                    .onChange(of: model.running) { _, running in
                        if !running && followsBottom && !userScrolling { proxy.scrollTo("ask.bottom", anchor: .bottom) }
                    }
            }
            .background(Color.recapBackground)
            .safeAreaInset(edge: .bottom) { input.padding(.horizontal, 16).padding(.bottom, 8) }
            .toolbar {
                ToolbarItemGroup(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark", role: .close) { dismiss() }.labelStyle(.iconOnly).accessibilityIdentifier("ask.close")
                    if model.running || model.dictating { Button("Cancel", systemImage: "stop.fill") { model.cancel() }.labelStyle(.iconOnly).accessibilityIdentifier("ask.cancel") }
                }
                ToolbarItem(placement: .primaryAction) {
                    if model.threadID != nil { Button("Recent questions", systemImage: "clock") { model.recent() }.labelStyle(.iconOnly).disabled(model.running) }
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationPlacement(.trailing)
        .onChange(of: model.running) { _, running in if running { detent = .large } }
        .onAppear { if model.threadID != nil { detent = .large } }
        // Leaving Ask (closing or swiping the sheet down) stops its clip.
        .onDisappear { model.stopDictation(); model.stopClip() }
        .onReceive(NotificationCenter.default.publisher(for: ProcessingForget.didCommit).receive(on: RunLoop.main)) { _ in
            model.reloadAfterForget()
        }
        .task {
            await model.reloadForPresentation()
            while !Task.isCancelled {
                if model.actions.contains(where: { $0.state == "running" }) { await model.reloadForPresentation() }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, matching: .images)
        .onChange(of: photos) { _, selected in
            photos = []
            Task {
                for photo in selected {
                    do {
                        guard let data = try await photo.loadTransferable(type: Data.self) else { model.attachmentError(); continue }
                        let source = CGImageSourceCreateWithData(data as CFData, nil)
                        let type = source.flatMap { CGImageSourceGetType($0) }.flatMap { UTType($0 as String) } ?? photo.supportedContentTypes.first
                        model.addAttachment(.init(name: "Photo", mimeType: type?.preferredMIMEType ?? "image/jpeg", bytes: data))
                    } catch { model.attachmentError() }
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task {
                    for url in urls {
                        do {
                            let attachment = try await Task.detached {
                                let accessed = url.startAccessingSecurityScopedResource()
                                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                                let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
                                return AskAttachment(name: url.lastPathComponent, mimeType: type?.preferredMIMEType ?? "application/octet-stream", bytes: try Data(contentsOf: url))
                            }.value
                            model.addAttachment(attachment)
                        } catch { model.attachmentError() }
                    }
                }
            case .failure: model.attachmentError()
            }
        }
        .sheet(isPresented: $choosingOwnModel) {
            NavigationStack {
                OwnModelSetupScreen(provider: .shared, selection: OwnModelSelection(defaults: ProviderSettings.shared.defaults))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { choosingOwnModel = false }
                        }
                    }
            }
        }
        .sheet(item: $model.screenAction) { AskScreenDestination(action: $0, model: model) }
        .sheet(isPresented: $takingPhoto) {
            AskCamera { data in model.addAttachment(.init(name: "Photo", mimeType: "image/jpeg", bytes: data)) }.ignoresSafeArea()
        }
        .sheet(isPresented: Binding(get: { model.diagramPreview != nil }, set: { if !$0 { model.diagramPreview = nil } })) {
            if let file = model.diagramPreview {
                NavigationStack {
                    AskDiagramPreview(file: file, model: model).navigationTitle(file.title).navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "xmark", role: .close) { model.diagramPreview = nil } } }
                }
            }
        }
        .quickLookPreview($model.preview)
        .sheet(item: $model.sourcePreview) { AskSourceView(source: $0) }
        .overlay { if model.running { glow.allowsHitTesting(false).accessibilityHidden(true) } }
    }
    private var recent: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            if model.threads.isEmpty { Text("What would you like to know?").font(.title2.bold()).padding(.vertical, 20) }
            starterQuestions
            if !model.threads.isEmpty {
                Text("Recent").font(.subheadline).foregroundStyle(.recapQuiet)
                ForEach(model.threads, id: \.id) { thread in
                    Button { model.select(thread); detent = .large } label: {
                        HStack { Text(thread.title).multilineTextAlignment(.leading); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.recapQuiet) }.frame(minHeight: 44)
                    }.buttonStyle(.plain)
                }
            }
        }
    }
    /// Audit F4: up to three first questions; a tap asks it right away.
    @ViewBuilder private var starterQuestions: some View {
        if !model.starters.isEmpty && !model.running {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(model.starters, id: \.self) { question in
                    Button { detent = .large; model.submit(question) } label: {
                        Text(question).font(.subheadline).multilineTextAlignment(.leading)
                            .padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .accessibilityIdentifier("ask.starter")
                }
            }.padding(.bottom, model.threads.isEmpty ? 0 : 12)
        }
    }
    private var input: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let clip = model.clip { AskClipBar(clip: clip, model: model).transition(.move(edge: .bottom).combined(with: .opacity)) }
            if !model.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(model.attachments) { attachment in
                            HStack(spacing: 0) {
                                Text(attachment.name).font(.caption).lineLimit(1).padding(.leading, 12)
                                Button { model.removeAttachment(attachment.id) } label: {
                                    Image(systemName: "xmark").font(.caption).frame(width: 44, height: 44)
                                }.buttonStyle(.plain).accessibilityLabel("Remove attachment: \(attachment.name)").accessibilityIdentifier("ask.remove.\(attachment.id)")
                            }.background(.quaternary, in: Capsule())
                        }
                    }
                }.scrollIndicators(.hidden).accessibilityIdentifier("ask.attachments")
            }
            HStack(alignment: .bottom, spacing: 4) {
                Menu {
                    Button { pickingPhotos = true } label: { Label("Photos", systemImage: "photo") }
                    Button { importing = true } label: { Label("Files", systemImage: "folder") }
                    PasteButton(payloadType: String.self) { values in
                        if let text = values.first { model.addAttachment(.init(name: "Pasted transcript.txt", mimeType: "text/plain", bytes: Data(text.utf8))) }
                    }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { takingPhoto = true } label: { Label("Camera", systemImage: "camera") }
                    }
                } label: { Image(systemName: "plus").font(.title3).frame(width: 44, height: 44) }
                    .accessibilityLabel("Attach file").accessibilityIdentifier("ask.attach")
                TextField("Ask", text: $model.draft, axis: .vertical)
                    .submitLabel(.send).onSubmit { model.submit() }.padding(.vertical, 12).accessibilityIdentifier("ask.question")
                if model.dictationAvailable {
                    if model.dictationTranscribing {
                        ProgressView().frame(width: 44, height: 44).accessibilityLabel("Transcribing").accessibilityIdentifier("ask.mic.working")
                    } else {
                        Button { model.toggleDictation() } label: {
                            Image(systemName: model.dictating ? "mic.fill" : "mic").font(.title3).foregroundStyle(model.dictating ? Color.red : Color.primary).frame(width: 44, height: 44)
                        }.buttonStyle(.plain).accessibilityLabel(model.dictating ? "Stop dictation" : "Dictate question").accessibilityIdentifier("ask.mic")
                    }
                }
                // The system's prominent glass button, tinted once there is something to send, as in Messages.
                let empty = model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button { if model.running { model.cancel() } else { model.submit() } } label: {
                    Image(systemName: model.running ? "stop.fill" : "arrow.up").font(.headline).frame(width: 30, height: 30)
                }
                .buttonStyle(.glassProminent).buttonBorderShape(.circle)
                .tint(model.running || !empty ? Color.accentColor : Color.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .disabled(!model.running && empty)
                    .accessibilityLabel(model.running ? "Cancel question" : "Send question").accessibilityIdentifier("ask.send")
            }.padding(6).glassEffect(.regular.interactive(), in: .capsule)
        }.animation(reduceMotion ? nil : .snappy, value: model.clip == nil)
    }
    private var glow: some View {
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : 1 / 30)) { context in
            RoundedRectangle(cornerRadius: 34).strokeBorder(AngularGradient(colors: [.blue, .purple, .pink, .orange, .blue], center: .center, angle: .degrees(reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate * 60)), lineWidth: 2).padding(2)
        }
    }
}

struct AskFileCard: View {
    let file: AskStore.MadeItem
    var select: (() -> Void)? = nil
    @ObservedObject var model: AskCoordinator
    @State private var thumbnail: UIImage?
    @State private var exportURL: URL?
    @State private var pages: Int?
    @State private var renaming = false
    @State private var deleting = false
    @State private var showingActions = false
    @State private var error: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.medium))
            : AnyLayout(HStackLayout(alignment: .top, spacing: RecapSpacing.medium))
        layout {
            if typeSize.isAccessibilitySize {
                HStack { thumbnailButton; Spacer(minLength: 0); actionsMenu }
            } else { thumbnailButton }
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                Button { open() } label: {
                    VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                        Text(file.title).font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                        if AskFileSections.source(file) == nil {
                            Text(Self.kindLabel(file, pages: pages)).font(.subheadline).foregroundStyle(.recapQuiet).fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Open file: \(file.title), \(Self.kindLabel(file, pages: pages))").accessibilityIdentifier("ask.file.\(file.uid)")
                if let source = AskFileSections.source(file) {
                    NavigationLink { AskFileSourceView(source: source, model: model) } label: {
                        Text("\(Self.kindLabel(file, pages: pages)) · From \(AskFileSections.sourceTitle(source))").font(.subheadline)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(.recapQuiet)
                        .accessibilityLabel("From \(AskFileSections.sourceTitle(source))")
                        .accessibilityIdentifier("ask.file.source.\(file.uid)")
                }
            }
            if !typeSize.isAccessibilitySize { actionsMenu }
        }
            .sheet(isPresented: $renaming) { AskFileRename(file: file, model: model) }
            .confirmationDialog("Actions for \(file.title)", isPresented: $showingActions, titleVisibility: .visible) {
                if let exportURL { ShareLink(item: exportURL) { Label("Share", systemImage: "square.and.arrow.up") } }
                Button { renaming = true } label: { Label("Rename", systemImage: "pencil") }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = true }
            }
            .alert("Delete “\(file.title)”?", isPresented: $deleting) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    do { try model.deleteFile(file) }
                    catch { self.error = "Could not delete this file." }
                }
            }
            .alert("File unavailable", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
            .task(id: "\(file.uid)-\(file.title)") {
                thumbnail = nil; exportURL = nil; pages = nil
                guard let files = model.madeFiles, let format = MadeFormat.formats(for: file.kind).first,
                      let url = try? await files.file(uid: file.uid, format: format) else { return }
                exportURL = url
                if url.pathExtension.lowercased() == "pdf" { pages = PDFDocument(url: url)?.pageCount }
                let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 44, height: 44), scale: 2, representationTypes: .thumbnail)
                thumbnail = await withCheckedContinuation { continuation in
                    QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { result, _ in continuation.resume(returning: result?.uiImage) }
                }
            }
    }
    private var thumbnailButton: some View {
        Button { open() } label: {
            Group {
                if let thumbnail { Image(uiImage: thumbnail).resizable().scaledToFit() }
                else { Image(systemName: file.kind == .chart ? "chart.bar" : "doc.richtext").font(.title2).foregroundStyle(.recapQuiet) }
            }.frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Preview \(file.title)")
    }

    private var actionsMenu: some View {
        Button { showingActions = true } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
            .buttonStyle(.plain)
            // A button whose only content is a decorative image drops out of the accessibility tree,
            // so this one is its own element with an explicit label, trait and action.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Actions for \(file.title)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { showingActions = true }
            .accessibilityIdentifier("ask.file.actions.\(file.uid)")
    }

    private func open() { if let select { select() } else { model.openFile(file) } }

    static func kindLabel(_ file: AskStore.MadeItem, pages: Int?) -> String {
        let format = file.kind == .file ? file.format : MadeFormat.formats(for: file.kind).first?.rawValue ?? file.format
        if file.kind == .chart { return "Chart · " + format.uppercased() }
        if file.kind == .diagram { return "Diagram · " + format.uppercased() }
        let name = format == "docx" ? "Word" : format.uppercased()
        return name + (pages.map { " · \($0) page\($0 == 1 ? "" : "s")" } ?? "")
    }
}

struct AskFileRename: View {
    let file: AskStore.MadeItem
    @ObservedObject var model: AskCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var failed = false
    init(file: AskStore.MadeItem, model: AskCoordinator) {
        self.file = file; self.model = model
        _title = State(initialValue: file.title)
    }
    var body: some View {
        NavigationStack {
            Form { RecapRows { TextField("Name", text: $title).accessibilityIdentifier("ask.file.rename.name") } }.recapGroupedList()
                .navigationTitle("Rename file").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", systemImage: "checkmark", role: .confirm) {
                            do { try model.renameFile(file, title: title); dismiss() }
                            catch { failed = true }
                        }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.trimmingCharacters(in: .whitespacesAndNewlines).count > AskStore.titleLimit)
                    }
                }
                .alert("Could not rename this file.", isPresented: $failed) { Button("OK", role: .cancel) {} }
        }.presentationDetents([.medium, .large])
    }
}

/// The clip an answer's source link started: pause or play it in place, or stop it. Gone when the clip ends.
private struct AskClipBar: View {
    let clip: AskCoordinator.Clip
    @ObservedObject var model: AskCoordinator
    var body: some View {
        HStack(spacing: 4) {
            Button { model.toggleClip() } label: {
                Group {
                    if clip.state == .loading { ProgressView() }
                    else { Image(systemName: clip.state == .playing ? "pause.fill" : "play.fill").font(.title3).contentTransition(.symbolEffect(.replace)) }
                }.frame(width: 44, height: 44)
            }.buttonStyle(.plain)
                .accessibilityLabel(clip.state == .playing ? "Pause clip" : clip.state == .paused ? "Play clip" : "Stop loading clip")
                .accessibilityIdentifier("ask.clip.toggle")
            VStack(alignment: .leading, spacing: 1) {
                Text(clip.label).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(clip.state == .playing ? "Playing" : clip.state == .paused ? "Paused" : "Loading").font(.caption).foregroundStyle(.recapQuiet)
            }.accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button { model.stopClip() } label: { Image(systemName: "xmark").font(.subheadline.weight(.semibold)).foregroundStyle(.recapQuiet).frame(width: 44, height: 44) }
                .buttonStyle(.plain).accessibilityLabel("Stop clip").accessibilityIdentifier("ask.clip.stop")
        }.padding(.horizontal, 6).glassEffect(.regular.interactive(), in: .capsule).accessibilityIdentifier("ask.clip")
    }
}

struct AskSourceView: View {
    let source: AskCoordinator.SourcePreview
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView { Text(source.content).font(.system(.body, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(20) }
                .background(Color.recapBackground).navigationTitle(source.title)
                .safeAreaInset(edge: .top) { Text("Couldn’t draw this file. Source kept.").font(.footnote).foregroundStyle(.recapQuiet).padding(12) }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", role: .close) { dismiss() }.labelStyle(.iconOnly) } }
        }
    }
}

private struct AskCamera: UIViewControllerRepresentable {
    let receive: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController(); picker.sourceType = .camera; picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: AskCamera
        init(_ parent: AskCamera) { self.parent = parent }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 1) { parent.receive(data) }
            parent.dismiss()
        }
    }
}

struct AskActionCard: View {
    let action: AskAction
    @ObservedObject var model: AskCoordinator
    @Environment(\.dynamicTypeSize) private var typeSize
    private var local: AskLocalAction? { AskLocalAction(rawValue: action.kind) }
    private var route: AskScreenRoute? { AskScreenRoute.resolve(action) }
    private var localPreference: Bool { action.kind == AskLocalSettingsAction.name }
    private var capture: AskCaptureAction? { AskCaptureAction(rawValue: action.kind) }
    private var registry: AskRecapAction? { route == nil ? AskRecapAction(rawValue: action.kind) : nil }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(action.title, systemImage: local?.icon ?? registry?.icon ?? capture?.icon ?? (localPreference ? "slider.horizontal.3" : route == .reminders ? "checklist" : route == .calendar ? "calendar" : "arrow.up.forward.app")).font(.headline).fixedSize(horizontal: false, vertical: true)
            if route != nil {
                Text(AskScreenRoute(rawValue: action.kind) != nil ? action.detail : "Target: \(route!.title) · \(action.title)\nBefore: Not saved.\nAfter: Opens a handoff screen. Save there if you choose.\n" + (action.kind == "redo_recap" ? "Review scope and cost on Improve. Opening queues nothing." : action.timing + (action.target.isEmpty ? "" : " · " + action.target))).font(.subheadline).foregroundStyle(.recapQuiet)
            } else if registry != nil || localPreference || capture != nil || local != nil {
                Text(action.detail).font(.subheadline).foregroundStyle(.recapQuiet)
            } else {
                Text(action.timing).font(.subheadline).foregroundStyle(.recapQuiet)
                if !action.target.isEmpty { Text(action.target).font(.subheadline).foregroundStyle(.recapQuiet) }
            }
            if action.state == "proposed" {
                let stacked = (local != nil || registry == .saveTemplate) && typeSize.isAccessibilitySize
                let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    if let deletion = registry?.deletionRoute {
                        NavigationLink { AskDeletionDestination(route: deletion, model: model) } label: {
                            Text("Open " + deletion).frame(minWidth: 44, maxWidth: stacked ? .infinity : nil, minHeight: 44)
                        }.buttonStyle(.borderedProminent).accessibilityIdentifier("ask.action.open." + action.kind)
                    } else {
                        Button { Task { await model.addAction(action) } } label: { Text(route != nil ? "Open" : local?.button ?? registry?.button ?? capture?.button ?? (localPreference ? "Apply" : "Add")).frame(minWidth: 44, maxWidth: stacked ? .infinity : nil, minHeight: 44) }
                            .buttonStyle(.borderedProminent).accessibilityIdentifier("ask.action.add." + action.kind)
                    }
                    Button { model.cancelAction(action) } label: { Text("Cancel").frame(minWidth: 44, maxWidth: stacked ? .infinity : nil, minHeight: 44) }
                        .buttonStyle(.bordered).accessibilityIdentifier("ask.action.cancel." + action.kind)
                }.disabled(model.addingActionUIDs.contains(action.uid))
            } else if local != nil {
                if action.state == "running" { ProgressView("Adding locally") }
                if model.canUndoLocalAction(action) {
                    Button("Undo") { model.undoAction(action) }.buttonStyle(.bordered)
                        .accessibilityIdentifier("ask.action.undo." + action.kind)
                }
                if action.state == "cancelled" { Text("Cancelled").foregroundStyle(.secondary) }
            } else if registry != nil || localPreference || capture != nil {
                if action.state == "running" { ProgressView("Redoing recap") }
                if ["running", "added", "failed"].contains(action.state), registry?.deletionRoute == nil {
                    Button("Undo") { model.undoAction(action) }.buttonStyle(.bordered)
                        .accessibilityIdentifier("ask.action.undo." + action.kind)
                    ForEach(model.resultIDs(action), id: \.self) { id in
                        NavigationLink("Open recap") { AskActionResultView(conversationID: id, model: model) }
                    }
                }
                if action.state == "cancelled" { Text("Cancelled").foregroundStyle(.secondary) }
            } else {
                Text(action.state == "opened" ? "Opened · No changes made by Ask" : action.state == "added" ? "Added" : action.state == "cancelled" ? "Cancelled" : action.detail)
                    .font(.subheadline).foregroundStyle(.recapQuiet).accessibilityIdentifier("ask.action.state." + action.kind)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(Color(uiColor: .recapSecondaryBackground), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityIdentifier("ask.action." + action.kind)
    }
}

struct AskActionResultView: View {
    let conversationID: Int64
    @ObservedObject var model: AskCoordinator
    @State private var conversation: RecapConversation?
    @State private var loaded = false
    var body: some View {
        Group {
            if let conversation { RecapView(conversation: conversation, playback: TranscriptsModel.shared.playback) }
            else if loaded { ContentUnavailableView("Conversation unavailable", systemImage: "waveform").background(Color.recapBackground) }
            else { ProgressView() }
        }.environment(\.askCoordinator, model)
            .task {
                let card = try? await model.actionConversation(conversationID)
                guard !Task.isCancelled else { return }
                conversation = card; loaded = true
            }
    }
}

/// Screen-only purges deliberately have no apply or undo control in Ask.
struct AskDeletionDestination: View {
    let route: String
    @ObservedObject var model: AskCoordinator
    var body: some View {
        switch route {
        case "Recordings": TranscriptsView()
        case "Imports": ImportsView()
        default:
            ScrollView {
                LazyVStack {
                    ForEach(model.files, id: \.uid) { file in AskFileCard(file: file, model: model) }
                    if model.files.isEmpty { Text("No generated files").foregroundStyle(.secondary) }
                }.padding()
            }.background(Color.recapBackground).navigationTitle("Files")
        }
    }
}


struct OwnModelAskFailureView: View {
    let reason: String
    let message: String?
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            if reason == "tools" {
                Text("This model can’t answer this question").font(.headline)
                Text("Your question is still here. Choose another model.")
            } else if reason == "offline" {
                Text("Can’t reach your computer").font(.headline)
                Text("Wake your computer, then try again. Your question is still here.")
            } else {
                Text(message ?? "Could not finish the answer. Your question is still here.")
            }
            Button(reason == "tools" ? "Choose Another Model" : "Try Again", action: action)
                .buttonStyle(.borderedProminent)
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("ask.failed")
    }
}
