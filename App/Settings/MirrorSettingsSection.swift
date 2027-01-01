import SwiftUI

/// Separate from Account/Firmware/Reminders settings so concurrent slices stay independent.
struct MirrorSettingsSection: View {
    @ObservedObject var uploader: MirrorUploader
    var claimWriter: (() async -> Bool)? = nil
    var feed: ClaudeFeedClient? = ClaudeFeedRuntime.shared
    var body: some View {
        Section {
            Toggle("Use Recap in Claude", isOn: Binding(get: { uploader.enabled }, set: { value in
                if value { Task { await uploader.requestEnable() } }
                else { uploader.setEnabled(false) }
            }))
                .accessibilityIdentifier("mirror.enabled")
                .disabled(uploader.changingWriter)
            if uploader.changingWriter { ProgressView("Checking this iPhone…") }
            if uploader.writerClaimRequired, let claimWriter {
                Text("This iPhone will upload to Recap and receive Claude changes. Your other iPhone will stop doing both.")
                Button("Use this iPhone for Claude") { Task { await uploader.claimWriter(using: claimWriter) } }
                    .accessibilityIdentifier("mirror.claimWriter")
                    .disabled(uploader.changingWriter)
            }
            if uploader.enabled {
                Toggle("Include audio", isOn: Binding(get: { uploader.includeAudio }, set: { uploader.setIncludeAudio($0) }))
                    .accessibilityIdentifier("mirror.audio")
                if !uploader.includeAudio {
                    Text("Audio uploads stopped. Switch off Recap in Claude to delete copies already shared.").font(.footnote).foregroundStyle(.secondary)
                }
                if uploader.total > 0 {
                    ProgressView(value: Double(uploader.completed), total: Double(uploader.total)) {
                        Text("\(uploader.completed) of \(uploader.total) recaps uploaded")
                    }.accessibilityIdentifier("mirror.progress")
                }
                if uploader.completed < uploader.total {
                    if uploader.paused { Button("Resume upload") { uploader.resume() } }
                    else { Button("Cancel upload") { uploader.cancelBackfill() } }
                }
            }
            if let feed { ClaudeActivityList(feed:feed) }
            if let message = uploader.message {
                Text(message).foregroundStyle(.secondary).accessibilityIdentifier("mirror.status")
                if !uploader.writerClaimRequired || claimWriter == nil {
                    Button("Try again") {
                        if !uploader.enabled && !uploader.clearing { Task { await uploader.requestEnable() } }
                        else { uploader.retry() }
                    }
                }
            } else if uploader.clearing {
                Label("Removing recaps from Claude…", systemImage: "clock")
            }
        } header: { Text("Recap in Claude") } footer: {
            Text("Uploads to your Recap server, not a Claude account. Switch off to delete.")
        }
    }
}

struct MirrorAccountSettingsSection: View {
    @ObservedObject var account: AccountCoordinator
    var body: some View {
        if account.ordinarySession != nil, let uploader = MirrorUploader.shared { MirrorSettingsSection(uploader: uploader, claimWriter: {
            let anchor = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows).first(where: \.isKeyWindow)
            return await account.claimMirrorWriter(anchor: anchor)
        }) }
    }
}

/// Mounted at launch, independent of whether Settings is open. K1's capability gate is authoritative.
struct MirrorLifecycle: ViewModifier {
    @ObservedObject var account: AccountCoordinator
    @Environment(\.scenePhase) private var scenePhase
    func body(content: Content) -> some View {
        content.task(id: account.session) {
            await MirrorUploader.shared?.bind(account.ordinarySession)
            _ = await ClaudeFeedRuntime.wake()
        }
            .modifier(OptionalClaudeFeedLifecycle())
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await MirrorUploader.shared?.refreshOnScreen(); _ = await ClaudeFeedRuntime.wake() } }
            }
    }
}

private struct OptionalClaudeFeedLifecycle: ViewModifier {
    func body(content: Content) -> some View {
        if let uploader = MirrorUploader.shared { content.modifier(ClaudeFeedLifecycle(uploader:uploader)) }
        else { content }
    }
}
