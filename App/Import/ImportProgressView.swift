import SwiftUI

struct ImportFlowView: View {
    @ObservedObject var model: ImportsModel
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        if model.shownScreen == .check { ImportCheckView(model: model) }
        else { progress }
    }
    @ViewBuilder private var progress: some View {
        if typeSize.isAccessibilitySize {
            ScrollView { ImportProgressView(model: model).padding(24).fixedSize(horizontal: false, vertical: true) }
        } else { ImportProgressView(model: model).padding(24) }
    }
}
struct ImportProgressView: View {
    @ObservedObject private var transcription = TranscriptsModel.shared
    @ObservedObject var model: ImportsModel
    private var duration: TimeInterval { model.probe?.duration ?? Double(model.selected?.duration ?? 0)/1000 }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer(minLength: 0)
            switch model.shownScreen {
            case .getting:
                Text("Getting the file").font(.title2.bold())
                ProgressView()
                Button("Cancel") { model.cancel() }.buttonStyle(.bordered)
            case .progress:
                if model.isText {
                    Text("Adding a transcript").font(.title2.bold())
                    ProgressView("Adding one conversation to Recaps")
                    Button("Cancel") { model.cancel() }.buttonStyle(.bordered).disabled(model.finishing)
                } else {
                    LongTaskRow(title: model.finishing ? "Finishing" : "Adding a recording",
                        progress: min(Double(model.doneMilliseconds) / 1000, max(1, duration)), total: max(1, duration),
                        detail: model.continuesInBackground ? "Continues in the background." : "Keep Recap open.",
                        timeRemaining: "\(model.doneMilliseconds / 60_000) of \(Int(duration / 60)) min",
                        cancel: model.finishing ? nil : { model.cancel() })
                }
                if let notice = model.incomingNotice { Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(.recapQuiet) }
            case .added:
                result(title: "Added", symbol: "checkmark", text: model.selected.map { row in
                    row.isEstimatedText ? ImportDateText.day(row.date) + " · Text" : row.timeKnown ? "\(ImportDateText.range(start: row.date, duration: Double(row.duration)/1000)) · \(row.length)" : "Time unknown · \(row.length)"
                } ?? "Time unknown · \(importLength(duration))")
                if !model.isText, let id = model.selected?.id,
                   transcription.transcriptionProgress.contains(where: { $0.importID == id && $0.pending }),
                   let progress = TranscriptionProgress.combined(transcription.transcriptionProgress.filter { $0.importID == id }.map(\.progress)) {
                    TranscriptionProgressView(progress: progress, isPaused: !transcription.transcriptionIsRunning, audioTime: model.selected.map { $0.timeKnown ? "Audio from \($0.heading)" : "Recording time unknown" }, waitingReason: transcription.transcriptionWaitReason,
                        failureDetails: transcription.transcriptionProgress.failureReasons(importID: id))
                }
                Text(model.isText ? "Your transcript is in Recaps." : "Your recording stays in Imports while its transcript is prepared.").foregroundStyle(.recapQuiet).frame(maxWidth: .infinity)
                Button { model.close() } label: { Text("Done").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            case .delete:
                Text("Delete this import?").font(.title2.bold())
                if let row = model.selected { Text(row.isEstimatedText ? ImportDateText.day(row.date) + " · Text" : "\(row.heading) · \(row.length)") }
                Text(model.selected?.kind == "text" ? "Removes this transcript from Recap. The original text stays where you keep it." : "Removes this recording's audio and transcript from Recap. The file you added stays where you keep it.").foregroundStyle(.recapQuiet)
                if model.selected?.hasForgotten == true { Text("If you add this file again, the part you asked Recap to forget comes back.").foregroundStyle(.recapQuiet) }
                Button("Delete This Import", role: .destructive) { model.delete() }.buttonStyle(.bordered).disabled(!model.ready)
                Button("Cancel") { model.close() }.buttonStyle(.bordered)
            case .deleteFailed:
                result(title: "Couldn't delete", symbol: "exclamationmark.triangle", text: model.failure)
                Button { model.close() } label: { Text("Done").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            case .failed:
                result(title: "Didn't finish", symbol: "exclamationmark.triangle", text: model.failure)
                Button { model.close() } label: { Text("Done").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            case .check, .none:
                EmptyView()
            }
            Spacer(minLength: 0)
        }.frame(maxWidth: 440).frame(maxWidth: .infinity)
        .buttonBorderShape(.capsule).controlSize(.large)
    }
    private func result(title: String, symbol: String, text: String) -> some View {
        VStack(spacing: RecapSpacing.medium) {
            Image(systemName: symbol).font(.title2).frame(width: 52, height: 52).background(.quaternary, in: Circle()).accessibilityHidden(true)
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(text).foregroundStyle(.recapQuiet).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity)
    }
}
