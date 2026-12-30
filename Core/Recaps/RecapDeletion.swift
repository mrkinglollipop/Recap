import Foundation

/// A contiguous selection in the displayed transcript. Tapping another line moves its end.
struct RecapLineSelection: Equatable {
    let anchor: TranscriptChunk.ID
    var end: TranscriptChunk.ID

    func lines(in lines: [TranscriptChunk]) -> [TranscriptChunk] {
        guard let a = lines.firstIndex(where: { $0.id == anchor }),
              let b = lines.firstIndex(where: { $0.id == end }) else { return [] }
        return Array(lines[min(a, b)...max(a, b)])
    }

    func ranges(in lines: [TranscriptChunk]) -> [ForgetRange] {
        Dictionary(grouping: self.lines(in: lines), by: \.segmentID).map { segment, lines in
            let start = lines.map { Int64(($0.start * 1000).rounded()) }.min()!
            let end = lines.map { Int64(($0.end * 1000).rounded()) }.max()!
            return ForgetRange(segmentID: segment, start: start, end: max(start + 1, end))
        }.sorted { ($0.start, $0.segmentID) < ($1.start, $1.segmentID) }
    }
}
