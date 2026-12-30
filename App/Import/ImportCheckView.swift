import SwiftUI

struct ImportCheckView: View {
    @ObservedObject var model: ImportsModel
    @ObservedObject var provider: ProviderSettings = .shared
    @ObservedObject var transcriber: TranscriberSettings = .shared
    @Environment(\.dynamicTypeSize) private var typeSize
    private var rowLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: RecapSpacing.small)) : AnyLayout(HStackLayout())
    }
    // Imports use the iPhone's transcription setting; the Recap server transcribes captured audio, not imports.
    private var usesCloud: Bool { transcriber.choice == .cloud && !provider.onDeviceOnly }
    private var importNote: (title: String, symbol: String) {
        if model.isText { return ("Added as one conversation.", "doc.text") }
        if usesCloud { return ("May be sent to OpenRouter for transcription.", "cloud") }
        return ("Transcribed on this iPhone.", "lock")
    }
    private var duration: TimeInterval { model.duration }
    private var latest: Date { max(ImportTimeEvidence.earliest, Date().addingTimeInterval(-duration)) }
    private var chosen: Binding<Date> { Binding(get: { min(latest, max(ImportTimeEvidence.earliest, model.pickerDraft)) }, set: { model.chooseTime($0) }) }
    private var timeNote: String {
        model.evidence.map { $0.label + (model.pickerOpen && !model.estimatedText ? " Ends \($0.start.addingTimeInterval(duration).formatted(date: .omitted, time: .shortened))." : "") }
        ?? ((model.cleared ? "Time cleared." : "No date found.") + " Choose one, or leave it blank to add it as ending now, marked \"Time unknown\".")
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List { RecapRows {
                    Section {
                        rowLayout {
                            Label(model.isText ? "Transcript" : "Recording", systemImage: model.isText ? "doc.text" : "waveform")
                            if !typeSize.isAccessibilitySize { Spacer() }
                            if !model.estimatedText { Text(importLength(duration)).foregroundStyle(.recapQuiet) }
                        }
                    }
                    Section {
                        rowLayout {
                            Text(model.estimatedText ? "When" : "Starts")
                            if !typeSize.isAccessibilitySize { Spacer() }
                            Button { model.togglePicker() } label: {
                                rowLayout {
                                    if let evidence = model.evidence {
                                        Text(evidence.start.formatted(date: .abbreviated, time: .omitted))
                                        if !model.pickerOpen { Text(evidence.start.formatted(date: .omitted, time: .shortened)) }
                                    } else {
                                        Text("Date").foregroundStyle(.recapQuiet)
                                        Text("Time").foregroundStyle(.recapQuiet)
                                    }
                                }.frame(minHeight: RecapStyle.minimumTapTarget).contentShape(.rect)
                            }.buttonStyle(.plain)
                        }
                        if model.pickerOpen {
                            DatePicker(model.estimatedText ? "When" : "Starts", selection: chosen, in: ImportTimeEvidence.earliest...latest, displayedComponents: [.date])
                                .datePickerStyle(.graphical).labelsHidden()
                            DatePicker("Time", selection: chosen, in: ImportTimeEvidence.earliest...latest, displayedComponents: [.hourAndMinute])
                        } else if !model.estimatedText {
                            rowLayout {
                                Text("Ends")
                                if !typeSize.isAccessibilitySize { Spacer() }
                                Text(model.evidence.map { $0.start.addingTimeInterval(duration).formatted(date: .omitted, time: .shortened) } ?? "Set by the start").foregroundStyle(.recapQuiet)
                            }.frame(minHeight: RecapStyle.minimumTapTarget)
                        }
                        if model.evidence != nil { Button("Clear Time") { model.clearTime() }.frame(minHeight: RecapStyle.minimumTapTarget) }
                    } header: { Text("When was this?") } footer: { Text(timeNote).foregroundStyle(.recapQuiet) }
                    if model.isText {
                        if model.text?.noTimesFound == true { note("No times found", symbol: "info.circle") }
                        ImportSpeakerChoice(model: model)
                    }
                    // What a blank time does is said once, under the time itself.
                    if let message = model.space { note(message, symbol: "exclamationmark.triangle", warning: true) }
                } }.recapGroupedList().listStyle(.insetGrouped)
                VStack(spacing: RecapSpacing.medium) {
                    Label(importNote.title, systemImage: importNote.symbol)
                        .font(.footnote).foregroundStyle(.recapQuiet).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    Button { model.add() } label: { Text("Add").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                        .disabled(!model.canAdd)
                }.frame(maxWidth: 440).padding(RecapSpacing.large).frame(maxWidth: .infinity)
            }
            .navigationTitle(model.isText ? "Add a Transcript" : "Add a Recording")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", role: .cancel) { model.cancel() } } }
        }
        .alert("Already added", isPresented: $model.showDuplicate) {
            Button("Cancel", role: .cancel) { model.cancel() }
            Button("Add Again") { model.add(allowDuplicate: true) }
        } message: {
            if let duplicate = model.duplicate {
                Text("You added this on \(ImportDateText.day(Date(timeIntervalSince1970: Double(duplicate.createdAt)/1000))) (recorded \(duplicate.timeKnown ? duplicate.heading : "Time unknown")).")
            }
        }
    }
    private func note(_ message: String, symbol: String, warning: Bool = false) -> some View {
        Label(message, systemImage: symbol).font(.subheadline).foregroundStyle(.recapQuiet)
            .onAppear { if warning { AccessibilityNotification.Announcement(message).post() } }
    }
}
