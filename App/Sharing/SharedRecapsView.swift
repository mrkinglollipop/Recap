import SwiftUI
import AVFoundation

/// SHR1: recaps family members shared with you. Read-only: they stay the owner's, and update when the owner's do.
struct SharedRecapsView: View {
    @ObservedObject var model: RecapSharingModel

    var body: some View {
        List { RecapRows {
            ForEach(model.incoming) { recap in
                NavigationLink { SharedRecapView(recap: recap, model: model) } label: { SharedRecapRow(recap: recap) }
                    .accessibilityIdentifier("shared.row")
            }
        } }.recapGroupedList()
        .overlay {
            if model.incoming.isEmpty {
                ContentUnavailableView("Nothing Shared Yet", systemImage: "person.2",
                                       description: Text("Recaps your family shares with you appear here."))
            }
        }
        .navigationTitle("Shared with You")
        .refreshable { await model.refresh() }
        .task { await model.refreshIncoming() }
    }
}

struct SharedRecapRow: View {
    let recap: SharedRecap
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(recap.document.title).font(.headline).lineLimit(2)
            Text(SharedRecapView.meta(recap, includePlace: false)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            if let gist = recap.document.gist, !gist.isEmpty {
                Text(SharedRecapView.markdown(gist)).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

struct SharedRecapView: View {
    let recap: SharedRecap
    @ObservedObject var model: RecapSharingModel
    @StateObject private var player = SharedAudioPlayer()

    /// The latest copy, so an update the owner makes shows while this page is open.
    private var current: SharedRecap { model.incoming.first { $0.id == recap.id } ?? recap }

    var body: some View {
        let recap = current
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(recap.document.title).font(.title2.weight(.bold)).fixedSize(horizontal: false, vertical: true)
                    Text(Self.meta(recap, includePlace: true)).font(.subheadline).foregroundStyle(.secondary)
                }
                if recap.audio { audioRow(recap) }
                if let gist = recap.document.gist, !gist.isEmpty {
                    Text(Self.markdown(gist)).font(.body).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(recap.document.sections.enumerated()), id: \.offset) { _, section in
                    VStack(alignment: .leading, spacing: 10) {
                        if !section.title.isEmpty { Text(section.title).font(.headline).accessibilityAddTraits(.isHeader) }
                        ForEach(Array(section.points.enumerated()), id: \.offset) { _, point in pointView(point) }
                    }
                }
                if let lines = recap.transcript, !lines.isEmpty {
                    NavigationLink {
                        SharedTranscriptView(title: recap.document.title, lines: lines, timeKnown: recap.document.timeKnown,
                                             startedAt: recap.document.startedAt)
                    } label: {
                        Label("Transcript", systemImage: "text.quote").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("shared.transcript")
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.recapBackground)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { player.stop() }
    }

    private func pointView(_ point: SharedRecapDocument.Point) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let label = point.label {
                    (Text(label + ": ").bold() + Text(Self.markdown(point.text))).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(Self.markdown(point.text)).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(point.subpoints.enumerated()), id: \.offset) { _, line in
                    Text(Self.markdown(line)).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let attribution = point.attribution {
                    Text(attribution).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private func audioRow(_ recap: SharedRecap) -> some View {
        HStack(spacing: 12) {
            Button {
                player.toggle(share: recap.id, model: model)
            } label: {
                Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 36))
            }
            .disabled(player.loading)
            .accessibilityLabel(player.playing ? "Pause" : "Play recording")
            .accessibilityIdentifier("shared.play")
            if player.loading { ProgressView() }
            Text(player.failed ? "Couldn’t load the audio." : (player.loading ? "Loading audio…" : "Recording"))
                .font(.subheadline).foregroundStyle(.secondary)
            Spacer()
        }
    }

    static func meta(_ recap: SharedRecap, includePlace: Bool) -> String {
        let start = Date(timeIntervalSince1970: Double(recap.document.startedAt) / 1000)
        let when = recap.document.timeKnown ? start.formatted(date: .abbreviated, time: .shortened)
                                            : start.formatted(date: .abbreviated, time: .omitted)
        // First, right under the title: whose recap this is, so its "you" reads as the owner.
        var parts = [recap.ownerLine, when]
        if includePlace, let place = recap.document.placeName, !place.isEmpty { parts.append(place) }
        return parts.joined(separator: " · ")
    }

    /// Recaps bold their key details with Markdown; anything that isn't valid Markdown shows as written.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

struct SharedTranscriptView: View {
    let title: String
    let lines: [SharedTranscriptLine]
    let timeKnown: Bool
    let startedAt: Int64

    var body: some View {
        List {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        if let speaker = line.speaker, !speaker.isEmpty { Text(speaker).font(.subheadline.weight(.semibold)) }
                        if let offset = line.startMs { Text(label(offset)).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                    }
                    Text(line.text).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .listRowBackground(Color.recapBackground)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden).background(Color.recapBackground)
        .navigationTitle("Transcript")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func label(_ offset: Int64) -> String {
        if timeKnown {
            // Doubles, so an absurd offset from the server can never overflow.
            return Date(timeIntervalSince1970: (Double(startedAt) + Double(offset)) / 1000).formatted(date: .omitted, time: .shortened)
        }
        let seconds = Int(min(max(offset, 0), 86_400_000 * 7) / 1000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Downloads the owner's audio segments for this share into a temporary folder and plays them in order.
@MainActor final class SharedAudioPlayer: ObservableObject {
    @Published private(set) var playing = false
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    private var player: AVQueuePlayer?
    private var folder: URL?
    private var work: Task<Void, Never>?
    private var ended: NSObjectProtocol?

    func toggle(share: String, model: RecapSharingModel) {
        if let player {
            if playing { player.pause() } else { player.play() }
            playing.toggle()
            return
        }
        guard !loading, let token = AccountCoordinator.shared?.ordinarySession?.token else { return }
        loading = true; failed = false
        work = Task {
            do {
                let transport = RecapSharingHTTP()
                let manifest = try await transport.audioManifest(share: share, token: token)
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shared-audio-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                self.folder = folder
                var items: [AVPlayerItem] = []
                for segment in manifest.segments {
                    try Task.checkCancellation()
                    let data = try await transport.audioSegment(share: share, index: segment.index, token: token)
                    let file = folder.appendingPathComponent("\(segment.index).\(Self.fileExtension(manifest.contentType))")
                    try data.write(to: file, options: [.atomic, .completeFileProtection])
                    items.append(AVPlayerItem(url: file))
                }
                try Task.checkCancellation()
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
                try AVAudioSession.sharedInstance().setActive(true)
                let player = AVQueuePlayer(items: items)
                self.player = player
                ended = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: items.last, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.stop() }
                }
                loading = false; playing = true
                player.play()
            } catch is CancellationError {
                loading = false
            } catch {
                loading = false; failed = true
                cleanUp()
            }
        }
    }

    func stop() {
        work?.cancel(); work = nil
        player?.pause(); player = nil
        playing = false; loading = false
        if let ended { NotificationCenter.default.removeObserver(ended) }
        ended = nil
        cleanUp()
    }

    private func cleanUp() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }

    nonisolated static func fileExtension(_ contentType: String) -> String {
        switch contentType {
        case "audio/mpeg": return "mp3"
        case "audio/wav", "audio/x-wav": return "wav"
        case "audio/aac": return "aac"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/ogg": return "ogg"
        case "audio/webm": return "webm"
        case "video/mp4": return "mp4"
        default: return "m4a"
        }
    }
}
