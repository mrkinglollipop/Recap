import Foundation
import Photos
import UIKit
import os

/// CTXI2: what the "Show photos in recaps" switch asks and checks.
protocol PhotosAccess: AnyObject {
    var state: CalendarAccessState { get }
    /// iOS limited access: Recap sees only the photos the owner shared.
    var isLimited: Bool { get }
    func request() async -> Bool
}

/// CTXI2: the phone's photo library, read only with access granted (full or limited; limited matches within the
/// photos the owner shared, and Recap never asks again by itself). Recap never writes to it and never copies a
/// photo: thumbnails and the viewer's images live in memory only, and the JPEG for Claude is made at send time.
/// `PhotoMatcher` decides what belongs to a conversation; this only fetches.
final class PhotosSource: PhotosAccess, PhotoLibraryReading, @unchecked Sendable {
    static let shared = PhotosSource()
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Photos")
    private let thumbnails = PHCachingImageManager()
    /// Every PhotoKit fetch runs here, never on Swift's shared worker threads or a database connection.
    /// Fetches wait synchronously on the photo library's daemon, so loading a strip of thumbnails can
    /// otherwise tie up the shared workers.
    private let fetchQueue = DispatchQueue(label: RecapIdentity.id("photos.fetch"), qos: .userInitiated)
    /// Assets already looked up, so scrolling back over a strip or reopening a recap doesn't ask Photos again.
    private let assets = NSCache<NSString, PHAsset>()

    var state: CalendarAccessState {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }
    var isLimited: Bool { PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited }
    var canRead: Bool { state == .granted }

    /// Reading needs the read-write level; Recap never writes.
    func request() async -> Bool {
        if state == .granted { return true }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    // MARK: Matching

    /// `candidates(from:to:)` on the fetch queue, for the recap page.
    func loadCandidates(from: Int64, to: Int64) async -> [PhotoCandidate] {
        await onFetchQueue { () -> [PhotoCandidate] in self.candidates(from: from, to: to) }
    }

    func candidates(from: Int64, to: Int64) -> [PhotoCandidate] {
        guard canRead else { return [] }
        let cost = HeatActivity.begin(); defer { HeatActivity.end("photo_lookup", cost) }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@",
                                        Self.date(from) as NSDate, Self.date(to) as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        // A burst comes back as its key photo only.
        options.includeAllBurstAssets = false
        var found: [PhotoCandidate] = []
        PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, _ in
            if let candidate = Self.candidate(asset) { found.append(candidate) }
        }
        return found
    }

    static func candidate(_ asset: PHAsset) -> PhotoCandidate? {
        guard let created = asset.creationDate else { return nil }
        let kind: PhotoCandidate.Kind
        switch asset.mediaType {
        case .image: kind = asset.mediaSubtypes.contains(.photoScreenshot) ? .screenshot : .photo
        case .video: kind = asset.mediaSubtypes.contains(.videoScreenRecording) ? .screenRecording : .video
        // Audio and unknown assets never match.
        default: kind = .video
        }
        let coordinate = asset.location?.coordinate
        return PhotoCandidate(id: asset.localIdentifier, created: Int64((created.timeIntervalSince1970 * 1000).rounded()),
                              latitude: coordinate?.latitude, longitude: coordinate?.longitude, kind: kind,
                              burstID: asset.burstIdentifier, isBurstKey: asset.representsBurst)
    }

    private static func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

    /// The asset for an identifier, looked up on the fetch queue. Nil when the photo is gone, access is off or
    /// the caller stopped waiting (a tile scrolled away) before its turn came.
    private func asset(_ id: String) async -> PHAsset? {
        if let cached = assets.object(forKey: id as NSString) { return cached }
        guard !Task.isCancelled else { return nil }
        return await onFetchQueue { () -> PHAsset? in
            guard self.canRead else { return nil }
            if let cached = self.assets.object(forKey: id as NSString) { return cached }
            guard let found = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            self.assets.setObject(found, forKey: id as NSString)
            return found
        }
    }

    private func onFetchQueue<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            fetchQueue.async { continuation.resume(returning: work()) }
        }
    }

    // MARK: Images (memory only)

    /// A square-cropped thumbnail for the strip, from the caching manager.
    func thumbnail(for id: String, side: CGFloat, scale: CGFloat) async -> UIImage? {
        guard let asset = await asset(id), !Task.isCancelled else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let pixels = side * scale
        return await image(asset, size: CGSize(width: pixels, height: pixels), mode: .aspectFill, options: options, manager: thumbnails)
    }

    /// The photo at screen size, for the full-screen viewer.
    func display(for id: String, size: CGSize) async -> UIImage? {
        guard let asset = await asset(id), !Task.isCancelled else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true
        return await image(asset, size: size, mode: .aspectFit, options: options, manager: PHImageManager.default())
    }

    /// The photo for Claude: a JPEG with its long edge at most `longEdge` pixels, drawn again from its pixels
    /// so no EXIF or GPS metadata goes with it.
    func jpeg(for id: String, longEdge: Int) async -> Data? {
        guard let asset = await asset(id), asset.mediaType == .image else { return nil }
        let width = CGFloat(max(asset.pixelWidth, 1)), height = CGFloat(max(asset.pixelHeight, 1))
        let factor = min(1, CGFloat(longEdge) / max(width, height))
        let size = CGSize(width: max(1, (width * factor).rounded()), height: max(1, (height * factor).rounded()))
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true
        guard let image = await image(asset, size: size, mode: .aspectFit, options: options, manager: PHImageManager.default()) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.jpegData(withCompressionQuality: 0.8) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// One image per request: `.highQualityFormat` calls the handler exactly once.
    private func image(_ asset: PHAsset, size: CGSize, mode: PHImageContentMode, options: PHImageRequestOptions,
                       manager: PHImageManager) async -> UIImage? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
            manager.requestImage(for: asset, targetSize: size, contentMode: mode, options: options) { image, info in
                if let error = info?[PHImageErrorKey] as? Error {
                    Self.log.error("Photo read failed: \(error.localizedDescription, privacy: .public)")
                }
                continuation.resume(returning: image)
            }
        }
    }
}
