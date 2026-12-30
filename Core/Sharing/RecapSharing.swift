import Foundation

// SHR1: family members and shared recaps. Shapes follow server/recap_server/sharing.py (camelCase on the wire).
//
// What is shared: the recap as this iPhone lays it out (title, time, gist, sections), the transcript only when the
// owner includes it, and audio only when the owner includes it (read from the owner's Recap in Claude copy).
// Voiceprints and voice samples never leave the iPhone, so they are never part of a share.

struct FamilyMember: Codable, Equatable, Identifiable, Hashable {
    let id: String
    let name: String
    let since: Int64
}

/// The recap as its owner's iPhone lays it out. "You" in the owner's recap reads as the owner's name.
struct SharedRecapDocument: Codable, Equatable, Hashable {
    struct Point: Codable, Equatable, Hashable {
        var text: String
        var label: String? = nil
        var subpoints: [String] = []
        var attribution: String? = nil
    }
    struct Section: Codable, Equatable, Hashable {
        var title: String
        var points: [Point]
    }
    var title: String
    var startedAt: Int64
    var endedAt: Int64
    var timeKnown: Bool
    var placeName: String? = nil
    var gist: String? = nil
    var sections: [Section] = []
    /// A placeholder while the owner's recap is written again after a Forget. The server serves no audio for it, since
    /// the owner's audio may still hold the forgotten words, and keeps the owner's audio choice for the real recap.
    var updating: Bool? = nil
}

struct SharedTranscriptLine: Codable, Equatable, Hashable {
    var speaker: String?
    var text: String
    var startMs: Int64?
}

/// One of this account's own recaps that it shares, and with whom (member ids).
struct OutgoingShare: Codable, Equatable {
    let conversationId: String
    let members: [String]
    let transcript: Bool
    let audio: Bool
    let updatedAt: Int64
}

/// A recap someone in the family shared with this account.
struct SharedRecap: Codable, Equatable, Identifiable, Hashable {
    let id: String
    let from: String
    let memberId: String
    let sharedAt: Int64
    let updatedAt: Int64
    let document: SharedRecapDocument
    let transcript: [SharedTranscriptLine]?
    let audio: Bool
}

struct SharedAudioManifest: Codable, Equatable {
    struct Segment: Codable, Equatable { let index: Int; let startMs: Int64; let endMs: Int64 }
    let contentType: String
    let durationMs: Int64
    let uploadId: String
    let segments: [Segment]
}

struct FamilyInvite: Codable, Equatable {
    let code: String
    let expiresAt: Int64
}

enum SharingError: Error, Equatable {
    case signedOut
    /// The code is wrong, used or more than a day old.
    case inviteNotFound
    /// This iPhone made the code it tried to join with.
    case ownInvite
    case notFound
    case rejected
    case unavailable
}

enum SharedRecapBuilder {
    /// The recap as the owner sees it, with "you" made into the owner's name for the person reading it.
    static func document(_ conversation: RecapConversation, detail: ProcessingStore.RecapDetail, ownerName: String) -> SharedRecapDocument {
        let content = RecapSummaryContent(detail: detail, conversation: conversation)
        let sections = content.sections.compactMap { section -> SharedRecapDocument.Section? in
            let points = section.points.map { point in
                SharedRecapDocument.Point(text: point.text, label: point.label, subpoints: point.subpoints,
                                          attribution: point.attribution.map { ownerAttribution($0, ownerName: ownerName) })
            }
            guard !points.isEmpty else { return nil }
            return SharedRecapDocument.Section(title: sectionTitle(section, ownerName: ownerName), points: points)
        }
        return SharedRecapDocument(title: conversation.title, startedAt: conversation.startMilliseconds,
                                   endedAt: conversation.endMilliseconds, timeKnown: conversation.timeKnown && !conversation.estimated,
                                   placeName: conversation.placeName ?? detail.placeName, gist: content.gist,
                                   sections: sections)
    }

    /// What the family sees while the owner's recap is being written again, after a Forget or a Separate: the time and
    /// place only. The last recap they saw may quote words the owner has since removed, so none of it stays (Audit 2).
    static func updating(_ conversation: RecapConversation, placeName: String?) -> SharedRecapDocument {
        SharedRecapDocument(title: "Updating recap…", startedAt: conversation.startMilliseconds,
                            endedAt: conversation.endMilliseconds, timeKnown: conversation.timeKnown && !conversation.estimated,
                            placeName: placeName, updating: true)
    }

    /// Speaker names stay as plain text. "Me" is the owner, so it reads as the owner's name.
    static func transcript(_ lines: [ProcessingStore.TranscriptLine], start: Int64, ownerName: String) -> [SharedTranscriptLine] {
        lines.compactMap { line in
            let label = line.speaker == nil ? SpeakerLabels.splitLabel(line.text) : nil
            let text = label?.rest ?? line.text
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let speaker = line.speaker ?? label?.name
            return SharedTranscriptLine(speaker: speaker == "Me" ? ownerName : speaker, text: text,
                                        startMs: max(0, line.startTime - start))
        }
    }

    private static func sectionTitle(_ section: RecapSummaryContent.Section, ownerName: String) -> String {
        // Commitments name who made each one; the heading needs no owner.
        section.title
    }

    private static func ownerAttribution(_ value: String, ownerName: String) -> String {
        value == "You said you would…" ? "\(ownerName) said they would…" : value
    }
}

/// What the next sync does with a shared recap, from the owner's card (Audit 2).
enum SharedRecapSync: Equatable {
    /// Hidden as not a conversation: it stops being shared.
    case stop
    /// A Redo is writing it again over a recap that still reads: the family keeps the version they saw.
    case keep
    /// Its recap is gone (a Forget, a Separate) and a new one is not written yet: only the time, place and current
    /// transcript go out, so forgotten words leave family phones now, not when the new recap lands.
    case updating
    case recap

    static func plan(hidden: Bool, hasFinalRecap: Bool, isRewriting: Bool) -> SharedRecapSync {
        if hidden { return .stop }
        if hasFinalRecap { return isRewriting ? .keep : .recap }
        return .updating
    }

    /// The server reads the owner's "include transcript" choice back as a transcript being present, so a share that
    /// includes it always sends one, with no lines while none can go out.
    static func transcript(_ lines: [SharedTranscriptLine]?, included: Bool) -> [SharedTranscriptLine]? {
        included ? lines ?? [] : nil
    }
}

extension SharedRecap {
    /// The line under the title wherever the family reads a shared recap. Recaps speak to their owner as "you", so
    /// this names whose recap it is and "you" reads as the owner.
    var ownerLine: String { "\(from)’s recap" }
}

protocol SharingTransport {
    func family(token: String) async throws -> [FamilyMember]
    func invite(name: String, token: String) async throws -> FamilyInvite
    func join(code: String, name: String, token: String) async throws -> FamilyMember
    func remove(member: String, token: String) async throws
    /// The name family sees, on every link.
    func rename(name: String, token: String) async throws
    func outgoing(token: String) async throws -> [OutgoingShare]
    /// Sets exactly who sees a recap. Empty `members` stops sharing it.
    func share(conversationID: String, members: [String], document: SharedRecapDocument?,
               transcript: [SharedTranscriptLine]?, audio: Bool, token: String) async throws
    func incoming(token: String) async throws -> [SharedRecap]
    func audioManifest(share: String, token: String) async throws -> SharedAudioManifest
    func audioSegment(share: String, index: Int, token: String) async throws -> Data
}

struct RecapSharingHTTP: SharingTransport {
    /// Nil: the account's server, read per request (it can be chosen on the sign-in page after this was made).
    var baseURL: URL? = nil
    var http: any AccountHTTPTransport = AccountURLSession()

    private struct ServerError: Decodable { let error: String? }
    private struct Members: Decodable { let members: [FamilyMember] }
    private struct Joined: Decodable { let member: FamilyMember }
    private struct Shares: Decodable { let shares: [OutgoingShare] }
    /// One share this version can't read is skipped, never the whole list.
    private struct Incoming: Decodable {
        private struct Lenient: Decodable {
            let value: SharedRecap?
            init(from decoder: Decoder) throws { value = try? SharedRecap(from: decoder) }
        }
        let shared: [SharedRecap]
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            shared = try container.decode([Lenient].self, forKey: .shared).compactMap(\.value)
        }
        private enum CodingKeys: String, CodingKey { case shared }
    }
    private struct Name: Encodable { let name: String }
    private struct Join: Encodable { let code: String; let name: String }
    private struct Share: Encodable {
        let members: [String]
        let document: SharedRecapDocument?
        let transcript: [SharedTranscriptLine]?
        let audio: Bool
    }

    private func call(_ path: String, method: String = "GET", body: Data? = nil, token: String) async throws -> Data {
        var request = URLRequest(url: (baseURL ?? AccountConfiguration.serverURL).appendingPathComponent(path))
        request.httpMethod = method; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw SharingError.unavailable }
        switch response.statusCode {
        case 200..<300: return data
        case 401: throw SharingError.signedOut
        case 404:
            if (try? JSONDecoder().decode(ServerError.self, from: data))?.error == "invite-not-found" { throw SharingError.inviteNotFound }
            throw SharingError.notFound
        case 409:
            if (try? JSONDecoder().decode(ServerError.self, from: data))?.error == "own-invite" { throw SharingError.ownInvite }
            throw SharingError.rejected
        case 413, 422: throw SharingError.rejected
        default: throw SharingError.unavailable
        }
    }
    /// Server ids are UUIDs and conversation ids are digits. Anything else never becomes part of a path.
    private func uuid(_ id: String) throws -> String {
        guard UUID(uuidString: id) != nil else { throw SharingError.notFound }
        return id.lowercased()
    }

    func family(token: String) async throws -> [FamilyMember] {
        try JSONDecoder().decode(Members.self, from: await call("v1/family", token: token)).members
    }
    func invite(name: String, token: String) async throws -> FamilyInvite {
        let body = try JSONEncoder().encode(Name(name: name))
        return try JSONDecoder().decode(FamilyInvite.self, from: await call("v1/family/invites", method: "POST", body: body, token: token))
    }
    func join(code: String, name: String, token: String) async throws -> FamilyMember {
        let body = try JSONEncoder().encode(Join(code: code, name: name))
        return try JSONDecoder().decode(Joined.self, from: await call("v1/family/join", method: "POST", body: body, token: token)).member
    }
    func rename(name: String, token: String) async throws {
        let body = try JSONEncoder().encode(Name(name: name))
        _ = try await call("v1/family/name", method: "PUT", body: body, token: token)
    }
    func remove(member: String, token: String) async throws {
        let id = try uuid(member)
        _ = try await call("v1/family/" + id, method: "DELETE", token: token)
    }
    func outgoing(token: String) async throws -> [OutgoingShare] {
        try JSONDecoder().decode(Shares.self, from: await call("v1/shares", token: token)).shares
    }
    func share(conversationID: String, members: [String], document: SharedRecapDocument?,
               transcript: [SharedTranscriptLine]?, audio: Bool, token: String) async throws {
        guard !conversationID.isEmpty, conversationID.allSatisfy(\.isASCIIDigit) else { throw SharingError.notFound }
        let body = try JSONEncoder().encode(Share(members: members, document: members.isEmpty ? nil : document,
                                                   transcript: members.isEmpty ? nil : transcript, audio: audio && !members.isEmpty))
        _ = try await call("v1/shares/" + conversationID, method: "PUT", body: body, token: token)
    }
    func incoming(token: String) async throws -> [SharedRecap] {
        try JSONDecoder().decode(Incoming.self, from: await call("v1/shared", token: token)).shared
    }
    func audioManifest(share: String, token: String) async throws -> SharedAudioManifest {
        let id = try uuid(share)
        return try JSONDecoder().decode(SharedAudioManifest.self, from: await call("v1/shared/\(id)/audio", token: token))
    }
    func audioSegment(share: String, index: Int, token: String) async throws -> Data {
        let id = try uuid(share)
        return try await call("v1/shared/\(id)/audio/\(index)", token: token)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
