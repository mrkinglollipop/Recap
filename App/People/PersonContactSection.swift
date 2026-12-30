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
        guard let database else { return }
        let id = personID
        let read = try? await database.queue.read { db -> (ContactLink, Bool) in
            let stored = try PersonContactLinks.link(db, person: id)
            let isPet = try PersonContactLinks.isPet(db, person: id)
            return (stored, isPet)
        }
        guard let read else { return }
        let stored = read.0
        link = stored; pet = read.1
        guard let contactID = stored.contactID else { name = nil; card = nil; return }
        if contacts.card(for: contactID) == nil { await contacts.sync(database: database) }
        card = contacts.card(for: contactID)
        name = card.map(Self.displayName)
    }

    func pick() {
        picker.onPick = { [weak self] contact in
            guard let self else { return }
            self.save(contactID: contact.identifier)
            self.name = Self.displayName(ContactCard(id: contact.identifier, givenName: contact.givenName,
                                                     familyName: contact.familyName, nickname: contact.nickname))
        }
        let controller = CNContactPickerViewController()
        controller.delegate = picker
        Self.topController()?.present(controller, animated: true)
    }

    func unlink() {
        save(contactID: nil)
        name = nil; card = nil
    }

    private func save(contactID: String?) {
        guard let database else { return }
        let id = personID
        do {
            try database.queue.write { db in try PersonContactLinks.setOwnerLink(db, person: id, contactID: contactID) }
            link = ContactLink(contactID: contactID, linkedBy: .owner)
        } catch { return }
        // Republishes the owner's relationships when this is the owner's own card.
        contacts.refresh(database: database)
        // PRF2: the newly linked card's details (here and in the profile) show now; the cards themselves did not
        // change, so the directory has nothing to announce.
        card = contactID.flatMap(contacts.card(for:))
        NotificationCenter.default.post(name: ContactDirectory.didChange, object: nil)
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
        if contact.available(settings) && contact.linked {
            Section {
                row
                if let card = contact.card { contactInfo(card) }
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
