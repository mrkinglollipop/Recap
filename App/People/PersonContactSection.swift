import SwiftUI
import UIKit
import Contacts
import ContactsUI
import GRDB

/// CTXI1: a person's link to a contact card, shown only while "Use my contacts" is on and granted, and never for a
/// pet. Linking opens the system contact picker; the owner's choice is a link `contact_linked_by='owner'` that the
/// automatic pass never changes. Unlink is remembered too. Person profile refinement: the person page owns one of
/// these, so its ⋯ menu offers Link Contact… while nothing is linked and the Contact row shows once something is.
@MainActor final class PersonContactLink: ObservableObject {
    @Published private(set) var link: ContactLink = .unlinked
    @Published private(set) var name: String?
    /// PRF2: the linked card's phone numbers and email addresses, shown under the link and kept current.
    @Published private(set) var card: ContactCard?
    @Published private(set) var pet = false
    @Published private(set) var saveFailed = false
    private var loadRevision = 0
    private var pendingSaves = 0
    let personID: Int64
    let database: RecapDatabase?
    let contacts: ContactsSource
    /// Kept alive here: the picker holds its delegate weakly.
    private let picker = ContactPickerDelegate()

    init(personID: Int64, database: RecapDatabase?, contacts: ContactsSource = .shared) {
        self.personID = personID; self.database = database; self.contacts = contacts
    }

    /// Contacts is on and granted, and this is not a pet.
    func available(_ settings: AccountSettings) -> Bool {
        database != nil && settings.bool(forKey: ContactsPreferences.enabledKey) && contacts.state == .granted && !pet
    }
    var linked: Bool { link.contactID != nil }

    func load() async {
        guard let database, pendingSaves == 0 else { return }
        loadRevision += 1
        let revision = loadRevision
        let id = personID
        let read = try? await database.queue.read { db -> (ContactLink, Bool) in
            let stored = try PersonContactLinks.link(db, person: id)
            let isPet = try PersonContactLinks.isPet(db, person: id)
            return (stored, isPet)
        }
        guard let read, revision == loadRevision else { return }
        let stored = read.0
        if let contactID = stored.contactID, contacts.card(for: contactID) == nil {
            await contacts.sync(database: database)
        }
        guard !Task.isCancelled, revision == loadRevision else { return }
        pet = read.1
        updateLink(stored)
    }

    func pick() {
        picker.onPick = { [weak self] contact in
            let picked = ContactCard(id: contact.identifier, givenName: contact.givenName,
                                     familyName: contact.familyName, nickname: contact.nickname)
            self?.save(contactID: picked.id, pickedName: Self.displayName(picked))
        }
        let controller = CNContactPickerViewController()
        controller.delegate = picker
        Self.topController()?.present(controller, animated: true)
    }

    func unlink() { save(contactID: nil) }

    func save(contactID: String?, pickedName: String? = nil) {
        guard let database else { return }
        loadRevision += 1
        pendingSaves += 1
        saveFailed = false
        let id = personID
        // Submit directly to the serial writer so quick choices (even from separate pages)
        // commit in tap order, without a Task racing to reach the queue first.
        database.queue.asyncWrite({ db in
            guard try !PersonContactLinks.isPet(db, person: id) else { throw SaveError.personUnavailable }
            try PersonContactLinks.setOwnerLink(db, person: id, contactID: contactID)
            guard db.changesCount == 1 else { throw SaveError.personUnavailable }
        }, completion: { _, result in
            DispatchQueue.main.async {
                self.pendingSaves -= 1
                switch result {
                case .success:
                    self.updateLink(ContactLink(contactID: contactID, linkedBy: .owner), pickedName: pickedName)
                    // Republishes the owner's relationships and refreshes the profile and photo.
                    self.contacts.refresh(database: database)
                    NotificationCenter.default.post(name: ContactDirectory.didChange, object: nil)
                case .failure:
                    if self.pendingSaves == 0 { self.saveFailed = true }
                }
            }
        })
    }

    private enum SaveError: Error { case personUnavailable }

    private func updateLink(_ saved: ContactLink, pickedName: String? = nil) {
        card = saved.contactID.flatMap(contacts.card(for:))
        name = card.map(Self.displayName) ?? pickedName
        link = saved
    }

    private static func displayName(_ card: ContactCard) -> String {
        let full = card.fullName
        return full.isEmpty ? card.nickname : full
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

/// The linked Contact row ("Contact · Theo Marsh") with the card's phone numbers and email addresses under it. Tap
/// changes the contact; swipe or hold unlinks. Nothing is shown while unlinked: Link Contact… is in the ⋯ menu.
struct PersonContactSection: View {
    @ObservedObject var contact: PersonContactLink
    @ObservedObject private var settings = AccountSettings.standard

    var body: some View {
        if contact.available(settings) {
            if contact.linked || contact.saveFailed {
                Section {
                    if contact.linked { row }
                    if let card = contact.card { contactInfo(card) }
                    if contact.saveFailed {
                        Text("Couldn’t save the contact link. Try again.").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var row: some View {
        Button { contact.pick() } label: {
            // A List button tints its whole label with the accent; a linked row reads like a Settings value row
            // instead: label in the primary colour, the contact's name in secondary.
            LabeledContent {
                Text(contact.name ?? "Not in Contacts").foregroundStyle(.secondary)
            } label: {
                Label("Contact", systemImage: "person.crop.circle").foregroundStyle(.primary)
            }
        }
        .frame(minHeight: 44)
        .tint(.primary)
        .accessibilityIdentifier("person.contact")
        .swipeActions(edge: .trailing) {
            Button { contact.unlink() } label: { Label("Unlink", systemImage: "person.crop.circle.badge.minus") }.tint(.red)
        }
        .contextMenu {
            Button { contact.pick() } label: { Label("Change Contact", systemImage: "person.crop.circle") }
            Button(role: .destructive) { contact.unlink() } label: { Label("Unlink Contact", systemImage: "person.crop.circle.badge.minus") }
        }
    }

    @ViewBuilder private func contactInfo(_ card: ContactCard) -> some View {
        ForEach(Array(card.phones.enumerated()), id: \.offset) { _, phone in
            if let url = URL(string: "tel:" + phone.filter { $0.isNumber || $0 == "+" }) {
                Link(destination: url) { Label(phone, systemImage: "phone") }.frame(minHeight: 44)
            }
        }
        ForEach(Array(card.emails.enumerated()), id: \.offset) { _, email in
            if let url = URL(string: "mailto:" + email) {
                Link(destination: url) { Label(email, systemImage: "envelope") }.frame(minHeight: 44)
            }
        }
    }
}

/// Kept alive by `PersonContactLink`: the picker holds its delegate weakly. The picker dismisses itself.
final class ContactPickerDelegate: NSObject, CNContactPickerDelegate {
    var onPick: (CNContact) -> Void = { _ in }
    func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) { onPick(contact) }
}
