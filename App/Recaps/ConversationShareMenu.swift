import SwiftUI
import UIKit
import Observation

/// Owns audio export independently of the short-lived menu that started it.
@MainActor @Observable final class AudioShareController {
    typealias Export = (RecapConversation, @escaping @Sendable (Double) -> Void) async throws -> RecapAudioShare
    typealias CleanUp = (RecapAudioShare) -> Void

    private let export: Export
    private let cleanUpShare: CleanUp
    private var work: Task<Void, Never>?
    private(set) var progress: Double?
    var prepared: RecapAudioShare?

    init(source: RecapAudioExportSource? = .live()) {
        export = { conversation, progress in
            guard let source else { throw CancellationError() }
            return try await source.export(conversation, progress: progress)
        }
        cleanUpShare = { source?.cleanUp($0) }
    }

    init(export: @escaping Export, cleanUp: @escaping CleanUp = { _ in }) {
        self.export = export
        cleanUpShare = cleanUp
    }

    var isExporting: Bool { progress != nil }

    func begin(_ conversation: RecapConversation) {
        cancel()
        progress = 0
        work = Task {
            do {
                let share = try await export(conversation) { [weak self] value in
                    Task { @MainActor in self?.progress = value }
                }
                guard !Task.isCancelled else { cleanUpShare(share); return }
                progress = nil
                prepared = share
                work = nil
            } catch is CancellationError {
                progress = nil
                work = nil
            } catch MirrorAudio.ExportError.onServer {
                progress = nil
                work = nil
                FixToasts.shared.show(FixToast(title: "Couldn’t share audio", detail: "This audio is no longer on Recap’s server to download."))
            } catch PlaybackAudioError.offline {
                progress = nil
                work = nil
                FixToasts.shared.show(FixToast(title: "Couldn’t download audio", detail: "Connect to the internet, then try again."))
            } catch PlaybackAudioError.updating {
                progress = nil
                work = nil
                FixToasts.shared.show(FixToast(title: "Couldn’t share audio", detail: PlaybackAudioError.updating.errorDescription))
            } catch {
                progress = nil
                work = nil
                FixToasts.shared.show(FixToast(title: "Couldn’t share audio"))
            }
        }
    }

    func cancel() {
        work?.cancel()
        work = nil
        progress = nil
    }

    func cleanUp() {
        if let prepared { cleanUpShare(prepared) }
        prepared = nil
    }
}

/// A share control whose menu only chooses the format. Its owner hosts export UI separately.
struct ConversationShareMenu: View {
    let conversation: RecapConversation
    let detail: ProcessingStore.RecapDetail
    let controller: AudioShareController
    var source: RecapAudioExportSource? = .live()
    @State private var hasAudio = false
    @State private var sharingWithFamily = false

    @MainActor init(conversation: RecapConversation, detail: ProcessingStore.RecapDetail,
         controller: AudioShareController? = nil, source: RecapAudioExportSource? = .live()) {
        self.conversation = conversation
        self.detail = detail
        // Built here, not as a default argument: defaults run outside the main actor.
        self.controller = controller ?? AudioShareController()
        self.source = source
    }

    var body: some View {
        Menu {
            RecapShareLinks(conversation: conversation, detail: detail)
            if hasAudio {
                Button { controller.begin(conversation) } label: { Label("Share Audio", systemImage: "waveform") }
            }
            // SHR1: into a family member's own Recap, like a shared photo.
            if RecapSharingModel.shared != nil, conversation.conversationID != nil, conversation.hasFinalRecap {
                Section {
                    Button { sharingWithFamily = true } label: { Label("Share with Family", systemImage: "person.2") }
                        .accessibilityIdentifier("recap.share.family")
                }
            }
        } label: { Label("Share", systemImage: "square.and.arrow.up") }
            .accessibilityIdentifier("recap.share")
            .task(id: conversation.id) { hasAudio = await source?.hasAudio(for: conversation) ?? false }
            .sheet(isPresented: $sharingWithFamily) {
                if let model = RecapSharingModel.shared { ShareWithFamilySheet(conversation: conversation, model: model) }
            }
    }
}

/// PDF1 and small additions G: two PDF items, "Recap" (the recap alone) and "Recap with Transcript" (the
/// transcript follows as an appendix with speaker names); "Share as Text" keeps the Markdown file. Each builds its
/// file only when the share sheet asks for it. Inside the Share menu the items need no verb; Home's hold menu
/// lists them among other actions, so there they say "Share".
struct RecapShareLinks: View {
    let conversation: RecapConversation
    let detail: ProcessingStore.RecapDetail
    /// Set where `detail` isn't loaded; the files then read the recap themselves.
    var database: RecapDatabase? = nil
    var inShareMenu = true

    var body: some View {
        ShareLink(item: RecapPDFShare(conversation: conversation, detail: detail, database: database),
                  preview: SharePreview(conversation.presentedTitle)) {
            Label(inShareMenu ? "Recap" : "Share Recap", systemImage: "doc.richtext")
        }
        .accessibilityIdentifier("recap.share.pdf")
        if !conversation.lines.isEmpty {
            ShareLink(item: RecapPDFShare(conversation: conversation, detail: detail, database: database, includeTranscript: true),
                      preview: SharePreview(conversation.presentedTitle)) {
                Label(inShareMenu ? "Recap with Transcript" : "Share Recap with Transcript", systemImage: "doc.text")
            }
            .accessibilityIdentifier("recap.share.pdf.transcript")
        }
        ShareLink(item: RecapMarkdownShare(conversation: conversation, detail: detail, database: database),
                  preview: SharePreview(conversation.presentedTitle)) {
            Label("Share as Text", systemImage: "doc.plaintext")
        }
        .accessibilityIdentifier("recap.share.text")
    }
}

/// Flat actions for a Home context menu. Availability is read synchronously from the card because
/// SwiftUI may not run lifecycle work in a transient UIMenu; export belongs to the list controller.
/// The card has no loaded recap, so the share files read it when asked for, like the recap page's Share.
struct HomeConversationShareActions: View {
    let conversation: RecapConversation
    let controller: AudioShareController
    @Environment(\.askCoordinator) private var asks

    var body: some View {
        Group {
            RecapShareLinks(conversation: conversation, detail: ProcessingStore.RecapDetail(),
                            database: asks?.database ?? (try? RecapStorage.shared.get().database), inShareMenu: false)
            if conversation.hasStoredAudio {
                Button { controller.begin(conversation) } label: { Label("Share Audio", systemImage: "waveform") }
            }
        }
    }
}

/// Stable presentation host, deliberately attached outside context menus.
struct AudioShareHost: ViewModifier {
    @Bindable var controller: AudioShareController
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let progress = controller.progress {
                    HStack(spacing: 12) {
                        ProgressView(value: progress).progressViewStyle(.circular)
                        Text("Preparing audio…").font(.subheadline.weight(.semibold))
                        Button("Cancel") { controller.cancel() }.font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .glassEffect(.regular, in: .capsule).padding(16)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Exporting audio")
                    .accessibilityValue(progress.formatted(.percent.precision(.fractionLength(0))))
                }
            }
            .sheet(item: $controller.prepared, onDismiss: controller.cleanUp) { share in
                ActivityShareSheet(url: share.url) { controller.cleanUp() }
            }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL
    let completion: () -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in completion() }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
