import SwiftUI
import UIKit
import ImageIO
import Contacts
import GRDB
import os

/// PPH1: load photos for all visible avatars at once.
///
/// A face shows, in order: the owner's own photo (`PersonPhotos`, chosen with the system photo picker, so Recap never
/// asks for Photos access), else the linked contact's picture while "Use my contacts" is on (read from Contacts, never
/// copied), else the initials or paw print. Reads run off main and only when something changed (a cheap stamp), so
/// opening a screen never waits on them. Decoded images are kept in a small cache.
@MainActor final class PersonPhotoLibrary: ObservableObject {
    /// Unit tests render faces without touching the app's own database.
    static let shared = PersonPhotoLibrary(database: {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? ContactsSource.appDatabase : nil
    })

    /// What a face shows now.
    enum Source: Equatable { case none, owner, contact }

    /// Bumped when any face's photo changed, so faces redraw.
    @Published private(set) var revision = 0
    private var owner: [Int64: Data?] = [:]
    /// Each linked person's contact picture, whether or not it shows.
    private var contact: [Int64: Data] = [:]
    private var thumbnails: [String: Data] = [:]
    private var checkedContacts: Set<String> = []
    private var stamp: String?
    private let decoded = NSCache<NSNumber, UIImage>()
    private var loading: Task<Void, Never>?
    private var again = false
    private var attached: RecapDatabase?
    private var sampleOnly = false
    private let database: () -> RecapDatabase?
    private let contacts: ContactsSource
    private var observers: [NSObjectProtocol] = []
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "People")
    /// The side of the square photo the app keeps: sharp at the largest face (96 pt at 3x) without bloating backups.
    nonisolated static let pixels: CGFloat = 300

    init(database: @escaping () -> RecapDatabase? = { ContactsSource.appDatabase }, contacts: ContactsSource = .shared) {
        self.database = database
        self.contacts = contacts
        decoded.countLimit = 80
        let center = NotificationCenter.default
        // Contacts turned on or off, a contact edited, new people linked after a drain: read again.
        for name in [ContactDirectory.didChange, TranscriptsModel.didDrain] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        observers.append(center.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.thumbnails = [:]; self?.checkedContacts = []; self?.stamp = nil
                self?.refresh()
            }
        })
        #if DEBUG
        if DaySample.showsPeople { showSample(PersonPhotoSample.day); return }
        #endif
        refresh()
    }

    // MARK: Reading

    /// A database other than the app's own (the screen tour's in-memory fixtures): faces read from it instead.
    func attach(_ database: RecapDatabase) {
        attached = database
        stamp = nil
        refresh()
    }

    #if DEBUG
    /// Screen tour only: fixed photos by id, for sample screens that have no database rows behind their faces.
    func showSample(_ photos: [Int64: Data]) {
        sampleOnly = true
        owner = photos.mapValues { Optional($0) }
        decoded.removeAllObjects()
        revision += 1
    }
    #endif

    func image(for personID: Int64?) -> UIImage? {
        guard let personID, let data = shown(personID) else { return nil }
        let key = NSNumber(value: personID)
        if let image = decoded.object(forKey: key) { return image }
        guard let image = UIImage(data: data) else { return nil }
        decoded.setObject(image, forKey: key)
        return image
    }

    func source(for personID: Int64) -> Source {
        if let mine = owner[personID] { return mine == nil ? .none : .owner }
        return contact[personID] == nil ? .none : .contact
    }

    /// The person's linked contact has a picture (shown or not).
    func hasContactPhoto(_ personID: Int64) -> Bool { contact[personID] != nil }

    private func shown(_ personID: Int64) -> Data? {
        if let mine = owner[personID] { return mine }
        return contact[personID]
    }

    /// Reads again when something changed. Calls while a read runs fold into one more read after it.
    func refresh() {
        guard !sampleOnly else { return }
        guard loading == nil else { again = true; return }
        guard let database = currentDatabase() else { return }
        loading = Task { [weak self] in
            await self?.load(database)
            guard let self else { return }
            self.loading = nil
            if self.again { self.again = false; self.refresh() }
        }
    }

    private func load(_ database: RecapDatabase) async {
        let enabled = contacts.enabled
        let previous = stamp
        let read: (String, [Int64: Data?]?, [Int64: String])
        do {
            read = try await database.queue.read { db -> (String, [Int64: Data?]?, [Int64: String]) in
                let linked = try Row.fetchAll(db, sql: """
                    SELECT id,contact_id FROM person WHERE contact_id IS NOT NULL AND kind='person' ORDER BY id
                    """)
                let links = Dictionary(uniqueKeysWithValues: linked.map { ($0["id"] as Int64, $0["contact_id"] as String) })
                let linkStamp = links.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
                let stamp = try PersonPhotos.stamp(db) + "|" + (enabled ? linkStamp : "off")
                guard stamp != previous else { return (stamp, nil, links) }
                let rows = try PersonPhotos.all(db)
                return (stamp, rows, links)
            }
        } catch {
            Self.log.error("person photos read failed: \(String(describing: error), privacy: .public)")
            return
        }
        guard let rows = read.1 else { return }
        var pictures: [Int64: Data] = [:]
        if enabled {
            let missing = read.2.values.filter { !checkedContacts.contains($0) }
            if !missing.isEmpty {
                let fetched = await contacts.thumbnails(for: Array(missing))
                thumbnails.merge(fetched) { $1 }
                checkedContacts.formUnion(missing)
            }
            for (person, contactID) in read.2 { if let data = thumbnails[contactID] { pictures[person] = data } }
        }
        stamp = read.0
        guard rows != owner || pictures != contact else { return }
        owner = rows; contact = pictures
        decoded.removeAllObjects()
        revision += 1
    }

    // MARK: Changing

    /// The owner's pick, made small and square first. Returns what was there, for Undo.
    func set(_ data: Data, for personID: Int64) async -> PersonPhotos.Previous? {
        guard let database = currentDatabase(),
              let image = await Task.detached(priority: .userInitiated, operation: { Self.prepare(data) }).value else { return nil }
        let stamp = Self.now()
        let previous = try? await database.queue.write { try PersonPhotos.set($0, person: personID, image: image, at: stamp) }
        refresh()
        return previous
    }

    /// Remove Photo: the face goes back to initials, and a contact's picture stays off until Use Contact Photo.
    func remove(for personID: Int64) async -> PersonPhotos.Previous? {
        guard let database = currentDatabase() else { return nil }
        let stamp = Self.now()
        let previous = try? await database.queue.write { try PersonPhotos.remove($0, person: personID, at: stamp) }
        refresh()
        return previous
    }

    /// Use Contact Photo: the owner's own choice goes, so the linked contact's picture shows.
    func useContactPhoto(for personID: Int64) async -> PersonPhotos.Previous? {
        guard let database = currentDatabase() else { return nil }
        let previous = try? await database.queue.write { try PersonPhotos.useContactPhoto($0, person: personID) }
        refresh()
        return previous
    }

    func restore(_ previous: PersonPhotos.Previous) async {
        guard let database = currentDatabase() else { return }
        do { try await database.queue.write { try PersonPhotos.restore($0, previous) } }
        catch { Self.log.error("person photo undo failed: \(String(describing: error), privacy: .public)") }
        refresh()
    }

    private func currentDatabase() -> RecapDatabase? { attached ?? database() }

    private static func now() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }

    /// A centered square, `pixels` on a side, as JPEG. Reads any format the picker hands over (HEIC included) and
    /// honors its orientation. Nil when the data is not an image.
    nonisolated static func prepare(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: pixels * 3]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let width = CGFloat(cg.width), height = CGFloat(cg.height)
        guard width > 0, height > 0 else { return nil }
        let side = min(width, height)
        let crop = CGRect(x: ((width - side) / 2).rounded(.down), y: ((height - side) / 2).rounded(.down), width: side, height: side)
        guard let square = cg.cropping(to: crop) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        let size = CGSize(width: min(pixels, side), height: min(pixels, side))
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: square).draw(in: CGRect(origin: .zero, size: size))
        }
        for quality in [0.82, 0.7, 0.5] as [CGFloat] {
            if let jpeg = rendered.jpegData(compressionQuality: quality), jpeg.count <= PersonPhotos.maxBytes { return jpeg }
        }
        return nil
    }
}

/// A person's photo in a round face of `size`.
struct PersonPhotoCircle: View {
    let image: UIImage
    let size: CGFloat
    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }
}
