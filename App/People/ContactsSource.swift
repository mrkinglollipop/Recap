import Foundation
import Contacts
import GRDB
import os

/// CTXI1: what the "Use my contacts" switch asks and checks.
protocol ContactsAccess: AnyObject {
    var state: CalendarAccessState { get }
    func request() async -> Bool
}

/// CTXI1: the phone's contacts, read only while "Use my contacts" is on and access is granted
/// (iOS limited access counts: Recap uses the contacts the owner shared). Matching happens here on
/// the phone; Core sees `ContactCard`s through `ContactDirectory`, and only linked people's names and
/// relationship reach a request. Reads run on one serial queue, never on main.
final class ContactsSource: ContactsAccess, @unchecked Sendable {
    static let shared = ContactsSource()
    private static let log = Logger(subsystem: RecapIdentity.logSubsystem, category: "Contacts")

    private struct Loaded {
        var cards: [ContactCard]
        /// Each contact's related names, keyed by contact identifier. Only the owner's own card's are used.
        var relations: [String: [ContactRelation]]
    }

    private let store = CNContactStore()
    private let preference: () -> Bool
    private let directory: ContactDirectory
    private let work = DispatchQueue(label: RecapIdentity.id("contacts"), qos: .utility)
    // Touched only on `work`.
    private var cached: Loaded?
    private var publishedOwner: String??
    private var linkedStamp: String?
    private var observers: [NSObjectProtocol] = []

    init(preference: @escaping () -> Bool = { AccountSettings.standard.bool(forKey: ContactsPreferences.enabledKey) },
         directory: ContactDirectory = .shared) {
        self.preference = preference
        self.directory = directory
        // A contact edit reads the contacts again; new people (each drain) get the automatic pass.
        observers.append(NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.work.async { self.cached = nil }
            self.refresh()
        })
        observers.append(NotificationCenter.default.addObserver(forName: TranscriptsModel.didDrain, object: nil, queue: nil) { [weak self] _ in
            self?.refresh()
        })
    }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }

    var state: CalendarAccessState {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }
    /// The owner's switch is on and this phone shares contacts with Recap.
    var enabled: Bool { preference() && state == .granted }

    func request() async -> Bool {
        if state == .granted { return true }
        do {
            return try await store.requestAccess(for: .contacts)
        } catch {
            Self.log.error("Contacts access request failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// The contact with this identifier, with its relationship to the owner when known. Nil while
    /// Contacts is off, before the first `sync`, or when the contact is gone. PRF1 reads birthdays here.
    func card(for contactID: String) -> ContactCard? {
        guard enabled else { return nil }
        return directory.card(for: contactID)
    }

    /// PPH1: a contact's own small picture, read from Contacts when asked and never copied into Recap. Nil while
    /// Contacts is off, when the contact has none or is gone.
    func thumbnails(for contactIDs: [String]) async -> [String: Data] {
        guard enabled, !contactIDs.isEmpty else { return [:] }
        return await withCheckedContinuation { (continuation: CheckedContinuation<[String: Data], Never>) in
            work.async {
                let keys = [CNContactThumbnailImageDataKey, CNContactImageDataAvailableKey] as [CNKeyDescriptor]
                var result: [String: Data] = [:]
                for id in Set(contactIDs) {
                    guard let contact = try? self.store.unifiedContact(withIdentifier: id, keysToFetch: keys),
                          contact.imageDataAvailable, let data = contact.thumbnailImageData, !data.isEmpty else { continue }
                    result[id] = data
                }
                continuation.resume(returning: result)
            }
        }
    }

    /// `sync` without waiting for it.
    func refresh(database: RecapDatabase? = ContactsSource.appDatabase) {
        work.async { self.syncNow(database: database) }
    }

    /// Reads the contacts (once, until they change), runs the automatic link pass when the contacts or
    /// the people changed, and publishes the cards for processing. Off, or without access, it empties
    /// the directory so nothing from Contacts is used.
    func sync(database: RecapDatabase? = ContactsSource.appDatabase) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            work.async {
                self.syncNow(database: database)
                continuation.resume()
            }
        }
    }

    static var appDatabase: RecapDatabase? {
        if case .success(let storage) = RecapStorage.shared { return storage.database }
        return nil
    }

    private func syncNow(database: RecapDatabase?) {
        guard enabled else {
            cached = nil; publishedOwner = nil; linkedStamp = nil
            if !directory.isEmpty {
                directory.clear()
                // Calendar copies hold contact-resolved attendee names: read them again without Contacts.
                CalendarSync.shared.invalidate()
            }
            return
        }
        let fresh = cached == nil
        guard let loaded = load() else { return }
        var owner: String?
        if let database {
            do {
                // Cheap check first: the pass runs again only when people were added, renamed or given
                // aliases, or the contacts changed. Each drain asks, so an unchanged check writes nothing.
                let stamp = try database.queue.read(Self.peopleStamp)
                if fresh || stamp != linkedStamp {
                    let index = ContactMatcher.Index(loaded.cards)
                    try database.queue.write { db in _ = try PersonContactLinks.autoLink(db, index: index) }
                    // Taken again: the pass itself writes contact links, which the stamp covers.
                    linkedStamp = try database.queue.read(Self.peopleStamp)
                }
                // The owner's own card is the contact linked to the owner's person.
                owner = try database.queue.read { db in
                    try String.fetchOne(db, sql: "SELECT contact_id FROM person WHERE is_self=1 AND contact_id IS NOT NULL ORDER BY id LIMIT 1")
                }
            } catch {
                Self.log.error("Contacts link pass failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard fresh || publishedOwner != .some(owner) || directory.isEmpty else { return }
        let relations = owner.flatMap { loaded.relations[$0] } ?? []
        directory.publish(ContactMatcher.applyRelations(relations, ownerCardID: owner, to: loaded.cards))
        publishedOwner = .some(owner)
        // The directory changed: attendee names already copied into calendar_event are stale.
        CalendarSync.shared.invalidate()
    }

    /// Everything the link pass reads (and writes), in id order: a same-length rename changes it too.
    static func peopleStamp(_ db: Database) throws -> String {
        try String.fetchOne(db, sql: """
            SELECT group_concat(id || '|' || name || '|' || aliases || '|' || COALESCE(contact_id,'') || '|' || COALESCE(contact_linked_by,''), char(10))
            FROM (SELECT id,name,aliases,contact_id,contact_linked_by FROM person ORDER BY id)
            """) ?? ""
    }

    /// "City, State" from the home address, or the first address with a city.
    static func place(_ addresses: [CNLabeledValue<CNPostalAddress>]) -> String? {
        let home = addresses.first { $0.label == CNLabelHome && !$0.value.city.isEmpty } ?? addresses.first { !$0.value.city.isEmpty }
        guard let address = home?.value else { return nil }
        return [address.city, address.state].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Every contact this phone shares with Recap. Nil on a failed read, which is tried again next time.
    private func load() -> Loaded? {
        if let cached { return cached }
        let keys = [CNContactIdentifierKey, CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey,
                    CNContactEmailAddressesKey, CNContactPhoneNumbersKey, CNContactBirthdayKey,
                    CNContactRelationsKey, CNContactJobTitleKey, CNContactDepartmentNameKey, CNContactOrganizationNameKey,
                    CNContactPostalAddressesKey] as [CNKeyDescriptor]
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = true
        var cards: [ContactCard] = []
        var relations: [String: [ContactRelation]] = [:]
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                let related = contact.contactRelations.compactMap { value -> ContactRelation? in
                    guard let label = value.label else { return nil }
                    return ContactRelation(label: CNLabeledValue<CNContactRelation>.localizedString(forLabel: label), name: value.value.name)
                }
                cards.append(ContactCard(id: contact.identifier, givenName: contact.givenName, familyName: contact.familyName,
                                         nickname: contact.nickname,
                                         emails: contact.emailAddresses.map { $0.value as String },
                                         phones: contact.phoneNumbers.map { $0.value.stringValue },
                                         birthday: contact.birthday,
                                         jobTitle: contact.jobTitle, department: contact.departmentName, organization: contact.organizationName,
                                         place: Self.place(contact.postalAddresses), related: related))
                if !related.isEmpty { relations[contact.identifier] = related }
            }
        } catch {
            Self.log.error("Contacts read failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let loaded = Loaded(cards: cards, relations: relations)
        cached = loaded
        return loaded
    }
}
