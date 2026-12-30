import SwiftUI

struct RecapInClaudeScreen: View {
    var body: some View {
        Group {
            if let account = AccountCoordinator.shared, account.session != nil, let uploader = MirrorUploader.shared {
                RecapInClaudeForm(uploader: uploader, feed: ClaudeFeedRuntime.shared, claimWriter: {
                    let anchor = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                        .flatMap(\.windows).first(where: \.isKeyWindow)
                    return await account.claimMirrorWriter(anchor: anchor)
                })
            } else {
                Form { RecapRows {
                    Section {
                        Toggle("Use Recap in Claude", isOn: .constant(false)).disabled(true)
                    } footer: { Text("Sign in to Recap to share recaps. Uploads go to your Recap server, not a Claude account.") }
                } }.recapGroupedList()
            }
        }
        .navigationTitle("Recap in Claude")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct RecapInClaudeForm: View {
    @ObservedObject var uploader: MirrorUploader
    var feed: ClaudeFeedClient?
    var claimWriter: (() async -> Bool)?

    var body: some View {
        Form { RecapRows {
            Section {
                Toggle("Use Recap in Claude", isOn: Binding(get: { uploader.enabled }, set: { enabled in
                    if enabled { Task { await uploader.requestEnable() } }
                    else { uploader.setEnabled(false) }
                })).disabled(uploader.changingWriter).accessibilityIdentifier("mirror.enabled")
                if uploader.enabled {
                    Toggle("Include Audio", isOn: Binding(get: { uploader.includeAudio }, set: { uploader.setIncludeAudio($0) }))
                        .accessibilityIdentifier("mirror.audio")
                }
            } footer: { Text("Uploads to your Recap server, not a Claude account. Turn off to delete copies.") }

            if uploader.enabled {
                Section {
                    LabeledContent("Shared", value: "\(uploader.completed) of \(uploader.total) recaps")
                    if uploader.completed < uploader.total {
                        ProgressView(value: uploader.backfillFraction)
                            .accessibilityLabel("Upload Progress").accessibilityIdentifier("mirror.progress")
                        Text(uploader.paused ? "Upload Paused" : uploader.currentActivity ?? "Preparing Upload…")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if !uploader.paused, let seconds = uploader.estimatedSecondsRemaining {
                            Text(Self.remaining(seconds)).font(.footnote).foregroundStyle(.secondary)
                        }
                        if uploader.paused {
                            Button("Resume Upload") { uploader.resume() }
                        } else {
                            Button("Cancel Upload") { uploader.cancelBackfill() }
                        }
                    }
                }
            }
            Section {
                if let feed { RecapClaudeChangesRow(feed: feed) }
                else {
                    NavigationLink("Changes from Claude") {
                        Form { RecapRows { Text("Changes from Claude will appear here.").foregroundStyle(.secondary) } }.recapGroupedList()
                            .navigationTitle("Changes from Claude").navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
            if uploader.changingWriter || uploader.writerClaimRequired {
                Section {
                    if uploader.changingWriter { ProgressView("Checking This iPhone…") }
                    if uploader.writerClaimRequired, let claimWriter {
                        Text("Your other iPhone will stop sharing and receiving Claude changes.").font(.subheadline).foregroundStyle(.secondary)
                        Button("Use This iPhone for Claude") { Task { await uploader.claimWriter(using: claimWriter) } }
                            .disabled(uploader.changingWriter).accessibilityIdentifier("mirror.claimWriter")
                    }
                }
            }
            if let message = uploader.message {
                Section {
                    Text(message).foregroundStyle(.secondary).accessibilityIdentifier("mirror.status")
                    Button("Try Again") {
                        if !uploader.enabled && !uploader.clearing { Task { await uploader.requestEnable() } }
                        else { uploader.retry() }
                    }
                }
            } else if uploader.clearing {
                Section { ProgressView("Removing Recaps from Claude…") }
            }
        } }.recapGroupedList()
    }

    static func remaining(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(ceil(seconds / 60)))
        return minutes < 60 ? "About \(minutes) min remaining" : "About \(Int(ceil(Double(minutes) / 60))) hr remaining"
    }
}

private struct RecapClaudeChangesRow: View {
    @ObservedObject var feed: ClaudeFeedClient
    var body: some View {
        NavigationLink {
            Form { RecapRows { ClaudeActivityList(feed: feed) } }.recapGroupedList()
                .navigationTitle("Changes from Claude").navigationBarTitleDisplayMode(.inline)
        } label: {
            LabeledContent("Changes from Claude", value: String(feed.activity.count))
        }
    }
}
