import Foundation

/// CTXI2: the two "Photos" switches, owned by Core so processing reads them on the Mac logic lane too.
enum PhotoPreferences {
    /// "Show photos in recaps": the strip under the place card. Off until the owner turns it on.
    static let showKey = "photos.showInRecaps"
    /// "Let AI see photos": photos go to the chosen AI provider with a new recap or a Redo. Off until the owner turns it on.
    static let claudeKey = "photos.letClaudeSee"
}

/// CTXI2: one photo as matching sees it, with no Photos framework type, so Core and its tests never
/// import Photos. `id` is the asset's `localIdentifier`; nothing else about a photo is ever stored.
struct PhotoCandidate: Equatable, Sendable {
    enum Kind: String, Sendable { case photo, screenshot, screenRecording, video }
    var id: String
    /// Wall-clock milliseconds (`creationDate`).
    var created: Int64
    var latitude: Double? = nil
    var longitude: Double? = nil
    /// Live Photos are `.photo`.
    var kind: Kind = .photo
    /// Set for a photo that belongs to a burst.
    var burstID: String? = nil
    /// The burst's key photo (the one Photos shows for it).
    var isBurstKey: Bool = false

    var hasLocation: Bool { latitude != nil && longitude != nil }
}

/// CTXI2: which photos belong to which conversation. Pure: the App's `PhotosSource` fetches, this decides.
///
/// - Time: taken from the conversation's start minus 2 minutes to its end plus 5 minutes.
/// - Place: when the conversation has a known place and the photo has a location, within 300 m.
///   A photo with no location matches on time alone.
/// - Kind: still photos only (Live Photos count); never screenshots, screen recordings or videos, and
///   only a burst's key photo.
/// - Overlap: a photo in two conversations' windows goes to the one whose span contains it, otherwise to
///   the nearer one. No photo is in two recaps.
enum PhotoMatcher {
    static let before: Int64 = 2 * 60_000
    static let after: Int64 = 5 * 60_000
    static let radius: Double = 300
    /// The strip shows at most this many tiles; past it the last tile reads "+N".
    static let stripLimit = 12
    /// Claude sees at most this many photos per recap.
    static let claudeLimit = 6

    /// A conversation as matching sees it. Times are wall-clock ms.
    struct Span: Equatable, Sendable {
        var id: Int64
        var start: Int64
        var end: Int64
        var latitude: Double? = nil
        var longitude: Double? = nil
        var window: ClosedRange<Int64> { (start - PhotoMatcher.before)...(max(start, end) + PhotoMatcher.after) }
        func contains(_ time: Int64) -> Bool { time >= start && time <= max(start, end) }
        /// How far a time is from the span itself; 0 inside it.
        func gap(_ time: Int64) -> Int64 { time < start ? start - time : time > max(start, end) ? time - max(start, end) : 0 }
    }

    /// A still photo, or a burst's key photo. Screenshots, screen recordings and videos never match.
    static func eligible(_ photo: PhotoCandidate) -> Bool {
        guard photo.kind == .photo else { return false }
        return photo.burstID == nil || photo.isBurstKey
    }

    /// Whether this one conversation could take the photo, ignoring the others.
    static func fits(_ photo: PhotoCandidate, _ span: Span) -> Bool {
        guard eligible(photo), span.window.contains(photo.created) else { return false }
        if let lat = span.latitude, let lon = span.longitude, let photoLat = photo.latitude, let photoLon = photo.longitude {
            return PlaceStops.distance(lat, lon, photoLat, photoLon) <= radius
        }
        return true
    }

    /// Each photo to at most one conversation: the one whose span contains it, else the nearer one in
    /// time (ties: the earlier conversation). Each list is in the order the photos were taken.
    static func assign(_ photos: [PhotoCandidate], to spans: [Span]) -> [Int64: [PhotoCandidate]] {
        var result: [Int64: [PhotoCandidate]] = [:]
        let ordered = spans.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        for photo in photos {
            let candidates = ordered.filter { fits(photo, $0) }
            guard !candidates.isEmpty else { continue }
            let owner = candidates.first { $0.contains(photo.created) }
                ?? candidates.min { ($0.gap(photo.created), $0.start, $0.id) < ($1.gap(photo.created), $1.start, $1.id) }
            if let owner { result[owner.id, default: []].append(photo) }
        }
        for key in result.keys { result[key]?.sort { ($0.created, $0.id) < ($1.created, $1.id) } }
        return result
    }

    /// The photos of `span`, given the conversations around it (`others`) and the ones the owner hid.
    static func photos(for span: Span, others: [Span], from photos: [PhotoCandidate], hidden: Set<String> = []) -> [PhotoCandidate] {
        let spans = [span] + others.filter { $0.id != span.id }
        return (assign(photos.filter { !hidden.contains($0.id) }, to: spans)[span.id] ?? [])
    }

    /// The strip for `count` photos: how many tiles show a photo, and the "+N" on the last tile (0 for none).
    static func strip(count: Int) -> (shown: Int, more: Int) {
        guard count > stripLimit else { return (max(0, count), 0) }
        return (stripLimit - 1, count - (stripLimit - 1))
    }

    /// At most `limit` photos spread evenly across the conversation's time: the span is cut into
    /// `limit` equal slices and each slice's middle takes the nearest photo not yet taken (ties: the
    /// earlier photo). In the order they were taken.
    static func spread(_ photos: [PhotoCandidate], start: Int64, end: Int64, limit: Int = claudeLimit) -> [PhotoCandidate] {
        let sorted = photos.sorted { ($0.created, $0.id) < ($1.created, $1.id) }
        guard limit > 0 else { return [] }
        guard sorted.count > limit else { return sorted }
        let low = min(start, end), length = Double(max(start, end) - low)
        var taken = Set<Int>()
        for slice in 0..<limit {
            let target = Double(low) + length * (Double(slice) + 0.5) / Double(limit)
            var best: Int?
            for index in sorted.indices where !taken.contains(index) {
                guard let current = best else { best = index; continue }
                if abs(Double(sorted[index].created) - target) < abs(Double(sorted[current].created) - target) { best = index }
            }
            if let best { taken.insert(best) }
        }
        return taken.sorted().map { sorted[$0] }
    }

    /// A long conversation is sent in parts: each photo goes with the part whose lines contain its time,
    /// else the nearest part (ties: the earlier part). Identifiers by part number, in the order taken.
    static func parts(_ photos: [PhotoCandidate], spans: [(part: Int, start: Int64, end: Int64)]) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        let ordered = spans.sorted { $0.part < $1.part }
        for photo in photos.sorted(by: { ($0.created, $0.id) < ($1.created, $1.id) }) {
            let nearest = ordered.min { left, right in
                let a = Span(id: Int64(left.part), start: left.start, end: left.end).gap(photo.created)
                let b = Span(id: Int64(right.part), start: right.start, end: right.end).gap(photo.created)
                return (a, left.part) < (b, right.part)
            }
            if let nearest { result[nearest.part, default: []].append(photo.id) }
        }
        return result
    }
}

/// CTXI2: the phone's photo library as Core sees it. The App's `PhotosSource` registers itself in
/// `PhotoContext`; nothing is registered on the Mac logic lane or in tests unless a test does it.
protocol PhotoLibraryReading: AnyObject, Sendable {
    /// Full or limited access. Limited access matches within the photos the owner shared.
    var canRead: Bool { get }
    /// The library's assets taken in this window (wall-clock ms), of every kind; the matcher filters.
    func candidates(from: Int64, to: Int64) -> [PhotoCandidate]
    /// A JPEG of the photo with its long edge at most `longEdge` pixels, re-encoded from pixels only
    /// (no EXIF, no GPS). Nil when the photo is gone or can't be read.
    func jpeg(for id: String, longEdge: Int) async -> Data?
}

/// CTXI2: where processing finds the photo library.
final class PhotoContext: @unchecked Sendable {
    static let shared = PhotoContext()
    private let lock = NSLock()
    private var registered: PhotoLibraryReading?

    init(library: PhotoLibraryReading? = nil) { registered = library }
    func register(_ library: PhotoLibraryReading?) { lock.withLock { registered = library } }
    var library: PhotoLibraryReading? { lock.withLock { registered } }
}
