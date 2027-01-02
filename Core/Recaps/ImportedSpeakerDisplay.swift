import Foundation

/// Display-only speaker headings for a pasted or file text import. The names come from the lines through the same
/// prefix rule the parser, recaps, PDF and sharing use; nothing is written to the store and no voice, person or
/// contact is created or linked. Recordings and Claude imports keep their own speaker path.
struct ImportedSpeakerDisplay: Equatable {
    struct Line: Equatable {
        let speaker: String?
        let text: String
    }
    let lines: [Int64: Line]
    /// Lines that open a heading: a labelled line whose name differs from the line before, and every unlabelled line.
    let starts: Set<Int64>

    init?(lines: [TranscriptChunk]) {
        guard let imported = SpeakerLabels.importedLines(lines.map(\.text)) else { return nil }
        var mapped: [Int64: Line] = [:]
        var starts = Set<Int64>()
        var previous: String?
        for (chunk, line) in zip(lines, imported) {
            mapped[chunk.id] = Line(speaker: line.speaker, text: line.text)
            if let speaker = line.speaker {
                if speaker != previous { starts.insert(chunk.id) }
                previous = speaker
            } else {
                starts.insert(chunk.id)
                previous = nil
            }
        }
        self.lines = mapped; self.starts = starts
    }

    init?(conversation: RecapConversation) {
        guard conversation.isText, !conversation.fromClaude else { return nil }
        self.init(lines: conversation.lines)
    }

    /// The heading for one line. A transcript name is not a voice: it has no turns, person or contact link.
    func speaker(for line: TranscriptChunk) -> ConversationSpeaker? {
        guard let name = lines[line.id]?.speaker else { return nil }
        let owner = SpeakerLabels.isOwnerAlias(name)
        return ConversationSpeaker(number: 0, turnIDs: [], personID: nil, personName: owner ? nil : name, isOwner: owner,
                                   assignment: .none, confidence: nil, seconds: 0, firstStart: Int64((line.start * 1000).rounded()),
                                   hasCleanClip: false)
    }
}
