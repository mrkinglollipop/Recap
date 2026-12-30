import Foundation

/// BNDS1: local, recording-time envelope shared by boundary adapters. Each adapter owns its
/// typed payload; this seam neither decides boundaries nor changes grouping or settlement.
/// Keep a stable id across redelivery. Arrival time is diagnostic, never a recording anchor.
enum ConversationBoundaryEvidence {
    struct Window: Equatable {
        let start: Int64
        let end: Int64

        /// Unix milliseconds; an equal start/end represents a point event.
        init?(start: Int64, end: Int64) {
            guard end >= start else { return nil }
            self.start = start
            self.end = end
        }
    }

    enum UnknownTime: Equatable {
        case arrivalClockOnly // MIC1 sleep observations, for example
        case ringUTCUnavailable
        case unaligned
    }

    enum Time: Equatable {
        case recording(Window)
        case unknown(UnknownTime)
    }

    struct Observation<Value: Equatable>: Equatable {
        let id: String
        let time: Time
        let receivedAt: Int64
        let value: Value

        var recordingWindow: Window? {
            guard case .recording(let window) = time else { return nil }
            return window
        }
    }

    /// Deterministic event-time view for bounded replay. Unknown alignment is retained by the
    /// caller, but cannot support a timed candidate. Query and interval windows are half-open;
    /// point events belong to the window containing their timestamp. IDs break time ties.
    static func recorded<Value>(_ observations: [Observation<Value>], in query: Window) -> [Observation<Value>] {
        guard query.end > query.start else { return [] }
        return observations.filter {
            guard let window = $0.recordingWindow else { return false }
            return window.start < query.end && (window.end > query.start ||
                (window.start == window.end && window.start >= query.start))
        }.sorted {
            let a = $0.recordingWindow!, b = $1.recordingWindow!
            if a.start != b.start { return a.start < b.start }
            if a.end != b.end { return a.end < b.end }
            return $0.id < $1.id
        }
    }
}
