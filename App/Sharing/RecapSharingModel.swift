import Foundation
import Combine
import CryptoKit
import GRDB

/// SHR1: this account's family, the recaps it shares and the recaps shared with it.
///
/// A shared recap is sent as this iPhone lays it out. When the owner's recap changes (Redo, an edit, Combine), the
/// next sync sends it again; the server wakes the person it is shared with only when something changed.
@MainActor final class RecapSharingModel: ObservableObject {
    static var shared: RecapSharingModel? {
        guard AccountCoordinator.shared?.isHostedAccount != true else { return nil }
        return ordinaryShared
    }
    private static let ordinaryShared: RecapSharingModel? = {
        #if DEBUG
        if RecapLaunch.sampleDay, case .success(let storage) = RecapStorage.shared {
            let model = RecapSharingModel(database: storage.database, root: storage.root, transport: SampleSharingTransport(),
                                          fixedSession: SampleSharingTransport.session)
            model.defaults.set("Alex", forKey: "sharing.name.\(SampleSharingTransport.session.accountID)")
            return model
        }
        #endif
        guard AccountConfiguration.enabled, case .success(let storage) = RecapStorage.shared else { return nil }
        return RecapSharingModel(database: storage.database, root: storage.root)
    }()

    @Published private(set) var members: [FamilyMember] = []
    /// Keyed by conversation id (digits).
    @Published private(set) var outgoing: [String: OutgoingShare] = [:]
    @Published private(set) var incoming: [SharedRecap] = []
    @Published private(set) var loaded = false
    @Published private(set) var message: String?

    private let database: RecapDatabase
    private let root: URL
    private let transport: any SharingTransport
    /// The family name, and what each share last sent and which parts its owner approved, belong to this account:
    /// they live in its database (AccountSettings), so they follow it through Restore and never reach another account.
    private let defaults: AccountSettings
    private var session: AccountSession?
    private struct PendingName {
        let value: String
        let version: UInt64
        let session: AccountSession
        var needsWrite: Bool
    }
    /// Latest unpersisted Your Name edits, keyed by account ID so typing never waits on the database writer.
    private var nameVersion: UInt64 = 0
    private var pendingNames: [String: PendingName] = [:]
    private var writingVersion: [String: UInt64] = [:]
    private var namePersistTask: Task<Void, Never>?
    /// Serial queue keeps name and acknowledgement writes ordered without blocking MainActor or Swift's cooperative pool.
    private let nameWriteQueue = DispatchQueue(label: "recap.sharing.name", qos: .userInitiated)
    private let persistSetting: @Sendable (String, String) -> Bool
    /// The name being sent or queued per account, so Done and leaving the screen never send the same name twice at once.
    /// Only the server's answer marks a name as sent (`acknowledgedName`).
    private var nameLaneVersion: UInt64 = 0
    private var activeOrQueuedName: [String: (value: String, version: UInt64, session: AccountSession)] = [:]
    private var nameLanes: [String: Task<Void, Never>] = [:]
    private var syncing = false
    private var syncAgain = false
    private var changes: AnyCancellable?
    private var lane: Task<Void, Never>?
    /// Bumped by every share write, so a refresh read before a write never puts back what the write changed.
    private var writes = 0
    /// The sample day's (and tests') stand-in account; nil everywhere else.
    private let fixedSession: AccountSession?
    private let sessionSource: @MainActor () -> AccountSession?
    private let cardsSource: @MainActor () -> [RecapConversation]?

    init(database: RecapDatabase, root: URL, transport: any SharingTransport = RecapSharingHTTP(), defaults: AccountSettings? = nil,
         fixedSession: AccountSession? = nil, sessionSource: (@MainActor () -> AccountSession?)? = nil,
         persistSetting: (@Sendable (String, String) -> Bool)? = nil,
         cardsSource: (@MainActor () -> [RecapConversation]?)? = nil) {
        self.database = database; self.root = root; self.transport = transport
        let resolvedDefaults = defaults ?? (try? AccountSettings(database: database)) ?? .standard
        self.defaults = resolvedDefaults
        self.persistSetting = persistSetting ?? { value, key in resolvedDefaults.set(value, forKey: key) }
        self.fixedSession = fixedSession
        self.sessionSource = sessionSource ?? { AccountCoordinator.shared?.ordinarySession }
        self.cardsSource = cardsSource ?? { TranscriptsModel.shared.recapsLoaded ? TranscriptsModel.shared.allConversations : nil }
    }

    var signedIn: Bool { session != nil }

    /// The name family members see. Starts as the profile's name.
    var yourName: String {
        get {
            guard let session else { return "" }
            if let pending = pendingNames[session.accountID] {
                if !pending.value.isEmpty { return pending.value }
                return profileName(session) ?? ""
            }
            if let saved = defaults.string(forKey: nameKey(session.accountID)), !saved.isEmpty { return saved }
            return profileName(session) ?? ""
        }
        set {
            guard let session else { return }
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            objectWillChange.send()
            enqueueNameWrite(trimmed, for: session)
        }
    }

    /// Sends a changed name to every family link, so the "From" line and family lists follow it. Shared recaps
    /// that say the name are sent again by the next sync.
    /// The name is persisted locally before sending and marked as sent only once the server accepts it, so a failed
    /// local write or offline rename never leaves the server ahead of what relaunch reads back.
    func saveName() async {
        guard let captured = session else {
            await flushAllPendingNameWrites()
            return
        }
        let accountID = captured.accountID
        guard let initialValue = try? name(), !members.isEmpty else {
            let persisted = await flushPendingNameWrites(for: accountID)
            if !persisted, captured == session {
                message = "Couldn’t update your name for family. Try again."
            }
            return
        }
        let active = activeOrQueuedName[accountID]
        guard active?.session != captured || active?.value != initialValue else { return }
        nameLaneVersion &+= 1
        let laneVersion = nameLaneVersion
        activeOrQueuedName[accountID] = (initialValue, laneVersion, captured)
        let previous = nameLanes[accountID]
        let task = Task { @MainActor in
            await previous?.value
            defer {
                if self.activeOrQueuedName[accountID]?.version == laneVersion {
                    self.activeOrQueuedName[accountID] = nil
                    self.nameLanes[accountID] = nil
                }
            }
            // Persist the latest edit before calling the server so a relaunch cannot send an older name back.
            let persisted = await self.flushPendingNameWrites(for: accountID)
            guard captured == self.session else { return }
            guard persisted else {
                self.message = "Couldn’t update your name for family. Try again."
                return
            }
            guard let value = try? self.name(), !self.members.isEmpty,
                  value != self.acknowledgedName(captured) else { return }
            do {
                try await self.transport.rename(name: value, token: captured.token)
                // The server has it for this account, whichever account is signed in now.
                await self.recordAcknowledgedName(value, for: captured)
                guard captured == self.session else { return }
                await self.syncOutgoing()
            } catch {
                // Not marked as sent: persist any newer edit so the next Done, leave or relaunch tries again.
                _ = await self.flushPendingNameWrites(for: accountID)
                guard captured == self.session else { return }
                self.message = "Couldn’t update your name for family. Try again."
            }
        }
        nameLanes[accountID] = task
        await task.value
    }

    private func nameKey(_ accountID: String) -> String { "sharing.name.\(accountID)" }
    private func acknowledgedKey(_ session: AccountSession) -> String { "sharing.nameSent.\(session.accountID)" }

    /// The last name the family server accepted from this account; nil until one is accepted.
    private func acknowledgedName(_ session: AccountSession) -> String? { defaults.string(forKey: acknowledgedKey(session)) }

    private func enqueueNameWrite(_ value: String, for session: AccountSession) {
        nameVersion &+= 1
        pendingNames[session.accountID] = PendingName(value: value, version: nameVersion, session: session, needsWrite: true)
        startNamePersistIfNeeded()
    }

    private func nextPendingName() -> (String, PendingName)? {
        pendingNames.filter(\.value.needsWrite).min { $0.value.version < $1.value.version }
    }

    private func startNamePersistIfNeeded() {
        guard namePersistTask == nil, pendingNames.values.contains(where: \.needsWrite) else { return }
        namePersistTask = Task { @MainActor [weak self] in
            while let self, let (accountID, entry) = self.nextPendingName() {
                // Clear needsWrite before awaiting so a failed write never spins; the next saveName() retries once.
                self.pendingNames[accountID]?.needsWrite = false
                self.writingVersion[accountID] = entry.version
                let saved = await self.writeSetting(entry.value, forKey: self.nameKey(accountID))
                if self.writingVersion[accountID] == entry.version {
                    self.writingVersion[accountID] = nil
                }
                guard self.pendingNames[accountID]?.version == entry.version else { continue }
                if saved || entry.session != self.session {
                    self.pendingNames[accountID] = nil
                }
            }
            self?.namePersistTask = nil
        }
    }

    private func flushAllPendingNameWrites() async {
        while let task = namePersistTask {
            await task.value
        }
    }

    /// Waits for any in-flight write and retries a previously failed edit at most once.
    private func flushPendingNameWrites(for accountID: String) async -> Bool {
        let shouldRetryFailed = pendingNames[accountID].map { !$0.needsWrite && writingVersion[accountID] != $0.version } ?? false
        await flushAllPendingNameWrites()
        if shouldRetryFailed, let entry = pendingNames[accountID], !entry.needsWrite, entry.session == session {
            pendingNames[accountID]?.needsWrite = true
            startNamePersistIfNeeded()
            await flushAllPendingNameWrites()
        }
        return pendingNames[accountID] == nil
    }

    private func recordAcknowledgedName(_ value: String, for session: AccountSession) async {
        let flushed = await flushPendingNameWrites(for: session.accountID)
        _ = await writeSetting(value, forKey: acknowledgedKey(session))
        if !flushed, session == self.session {
            message = "Couldn’t update your name for family. Try again."
        }
    }

    private func writeSetting(_ value: String, forKey key: String) async -> Bool {
        let persist = self.persistSetting
        let queue = self.nameWriteQueue
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async {
                continuation.resume(returning: persist(value, key))
            }
        }
    }

    func bind(_ signedIn: AccountSession?) {
        let next = fixedSession ?? signedIn
        guard next != session else { return }
        session = next; members = []; outgoing = [:]; loaded = false; message = nil
        // Drop already-failed edits belonging to sessions that are no longer active.
        pendingNames = pendingNames.filter { accountID, entry in
            entry.session == next || entry.needsWrite || writingVersion[accountID] == entry.version
        }
        incoming = next.map { readCache($0) } ?? []
        changes = nil
        guard next != nil else { return }
        // Home reloads after every change to a recap. Each reload re-checks the shared ones.
        changes = TranscriptsModel.shared.$allConversations
            .dropFirst()
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in Task { await self?.syncOutgoing() } }
    }

    func refresh() async {
        bind(fixedSession ?? sessionSource())
        guard let captured = session else { return }
        let before = writes
        do {
            async let family = transport.family(token: captured.token)
            async let shares = transport.outgoing(token: captured.token)
            async let shared = transport.incoming(token: captured.token)
            let (familyValue, sharesValue, sharedValue) = try await (family, shares, shared)
            guard captured == session else { return }
            members = familyValue
            if writes == before {
                outgoing = Dictionary(sharesValue.map { ($0.conversationId, $0) }, uniquingKeysWith: { _, last in last })
                // Shares made before parts were tracked take what they hold at launch as already shared.
                for id in outgoing.keys where parts(id, captured) == nil {
                    if let conversationID = Int64(id), let current = try? await absorbed(conversationID) {
                        guard captured == session else { return }
                        setParts(current, id, captured)
                    }
                }
            }
            // The reads above let another refresh or a sign-out run; never publish one account's results into another.
            guard captured == session else { return }
            setIncoming(sharedValue, captured)
            loaded = true; message = nil
        } catch {
            guard captured == session else { return }
            message = "Couldn’t reach Recap. Check your connection and try again."
        }
        await syncOutgoing()
    }

    /// For a silent push: only what was shared with this account.
    func refreshIncoming() async {
        bind(fixedSession ?? sessionSource())
        guard let captured = session, let value = try? await transport.incoming(token: captured.token), captured == session else { return }
        setIncoming(value, captured)
    }

    // MARK: Family

    /// Returns the durable family name stored for `captured` (saved setting, then profile name), ignoring any
    /// unpersisted/failed `pendingNames` edit.
    private func durableName(for captured: AccountSession) -> String? {
        let raw: String
        if let saved = defaults.string(forKey: nameKey(captured.accountID)), !saved.isEmpty {
            raw = saved
        } else {
            raw = profileName(captured) ?? ""
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : String(value.prefix(60))
    }

    func invite() async throws -> FamilyInvite {
        guard let captured = session else { throw SharingError.signedOut }
        let value = try name()
        return try await transport.invite(name: value, token: captured.token)
    }

    func join(code: String) async throws -> FamilyMember {
        guard let captured = session else { throw SharingError.signedOut }
        let value = try name()
        let member = try await transport.join(code: code, name: value, token: captured.token)
        guard captured == session else { return member }
        if !members.contains(where: { $0.id == member.id }) { members.append(member) }
        await refreshIncoming()
        return member
    }

    func remove(_ member: FamilyMember) async throws {
        guard let captured = session else { throw SharingError.signedOut }
        try await transport.remove(member: member.id, token: captured.token)
        members.removeAll { $0.id == member.id }
        for (id, share) in outgoing where share.members.contains(member.id) {
            let left = share.members.filter { $0 != member.id }
            outgoing[id] = left.isEmpty ? nil : OutgoingShare(conversationId: id, members: left, transcript: share.transcript,
                                                              audio: share.audio, updatedAt: share.updatedAt)
        }
        incoming.removeAll { $0.memberId == member.id }
        writeCache(incoming, captured)
    }

    private func name() throws -> String {
        let value = yourName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw SharingError.rejected }
        return String(value.prefix(60))
    }

    // MARK: Sharing a recap

    func share(for conversation: RecapConversation) -> OutgoingShare? {
        conversation.conversationID.flatMap { outgoing[String($0)] }
    }

    /// Sets who sees this recap and what. No members stops sharing it.
    func setShare(_ conversation: RecapConversation, members chosen: [String], transcript: Bool, audio: Bool) async throws {
        try await serialized { try await self.applyShare(conversation, members: chosen, transcript: transcript, audio: audio) }
    }

    /// Every share write runs one at a time, so a background resend can never land after, and undo, the owner's
    /// own change (each resend re-checks the share inside this lane).
    private func serialized(_ work: @escaping @MainActor () async throws -> Void) async throws {
        let previous = lane
        let task = Task { @MainActor () async throws -> Void in
            await previous?.value
            try await work()
        }
        lane = Task { @MainActor in _ = try? await task.value }
        try await task.value
    }

    private func applyShare(_ conversation: RecapConversation, members chosen: [String], transcript: Bool, audio: Bool) async throws {
        guard let captured = session, let conversationID = conversation.conversationID else { throw SharingError.signedOut }
        let id = String(conversationID)
        var payload: Content?
        var approved: [Int64] = []
        if !chosen.isEmpty {
            let ownerName = try name()
            // The parts the owner approves are the ones read in the same snapshot as this content, before the request
            // goes out: a recap combined in while it is in flight was never shared and must not count as shared.
            let read = try await content(conversation, includeTranscript: transcript, ownerName: ownerName)
            payload = Content(document: read.0.document, transcript: SharedRecapSync.transcript(read.0.transcript, included: transcript))
            approved = read.1
        }
        writes += 1
        try await transport.share(conversationID: id, members: chosen, document: payload?.document,
                                  transcript: payload?.transcript, audio: audio, token: captured.token)
        guard captured == session else { return }
        if chosen.isEmpty {
            outgoing[id] = nil; defaults.removeObject(forKey: sentKey(id, captured)); defaults.removeObject(forKey: partsKey(id, captured))
        } else {
            outgoing[id] = OutgoingShare(conversationId: id, members: chosen, transcript: transcript, audio: audio,
                                         updatedAt: Int64(Date().timeIntervalSince1970 * 1000))
            defaults.set(fingerprint(payload, members: chosen, audio: audio), forKey: sentKey(id, captured))
            // The owner chose to share this recap as it was sent, including every part combined into it by then.
            setParts(approved, id, captured)
        }
    }

    private func stopShare(_ id: String, _ captured: AccountSession) async throws {
        writes += 1
        try await transport.share(conversationID: id, members: [], document: nil, transcript: nil, audio: false, token: captured.token)
        outgoing[id] = nil; defaults.removeObject(forKey: sentKey(id, captured)); defaults.removeObject(forKey: partsKey(id, captured))
    }

    /// Sends each shared recap again when it changed here. A recap combined into another follows it; a deleted or
    /// hidden one stops being shared. Nothing is decided before Home has loaded its recaps.
    func syncOutgoing() async {
        guard !outgoing.isEmpty, let captured = session, cardsSource() != nil else { return }
        guard !syncing else { syncAgain = true; return }
        syncing = true
        defer { syncing = false }
        repeat {
            syncAgain = false
            for share in Array(outgoing.values) {
                guard captured == session else { return }
                do { try await sync(share, captured) } catch { continue }
            }
        } while syncAgain && captured == session
    }

    private enum Fate { case exists, deleted, hidden, combined(into: Int64) }

    private func sync(_ share: OutgoingShare, _ captured: AccountSession) async throws {
        guard let conversationID = Int64(share.conversationId) else { return }
        let cards = cardsSource() ?? []
        guard let card = cards.first(where: { $0.conversationID == conversationID || $0.foldedConversationIDs.contains(conversationID) }) else {
            // Only the database decides that a recap is gone or combined; a card missing from Home is not enough.
            let fate = try await database.queue.read { db -> Fate in
                var id = conversationID
                for _ in 0..<20 {
                    guard let row = try Row.fetchOne(db, sql: "SELECT state, merged_into, ambient FROM conversation WHERE id=?", arguments: [id]) else {
                        return id == conversationID ? .deleted : .exists
                    }
                    guard (row["state"] as String?) == "merged", let next: Int64 = row["merged_into"] else {
                        guard id == conversationID else { return .combined(into: id) }
                        return (row["ambient"] as Bool?) == true ? .hidden : .exists
                    }
                    id = next
                }
                return .exists
            }
            try await serialized {
                guard self.outgoing[share.conversationId] == share else { return }
                switch fate {
                case .exists: return
                case .deleted, .hidden: try await self.stopShare(share.conversationId, captured)
                case .combined(let target):
                    // A Combine never widens a share (Audit 2): the combined recap holds words nobody chose to
                    // share with these people. This part's share stops. When the combined recap is already shared
                    // with no one beyond this part's recipients, and asks for nothing more than they had, this
                    // part counts as shared with it, so its own resend goes ahead; otherwise that resend pauses
                    // until the owner shares the combined recap again.
                    if let existing = self.outgoing[String(target)],
                       Set(existing.members).isSubset(of: Set(share.members)),
                       share.transcript || !existing.transcript, share.audio || !existing.audio {
                        // This part and every part it had already shared with these people.
                        var parts = self.parts(String(target), captured) ?? []
                        parts.insert(conversationID)
                        parts.formUnion(self.parts(share.conversationId, captured) ?? [])
                        self.setParts(Array(parts), String(target), captured)
                    }
                    try await self.stopShare(share.conversationId, captured)
                }
            }
            return
        }
        guard card.conversationID == conversationID else { return }
        // Audit 2: a hidden recap stops being shared. One whose recap a Forget removed goes out at once as time, place
        // and the transcript that is left, until its new recap is written; a Redo over a readable recap waits.
        let plan = SharedRecapSync.plan(hidden: card.isAmbient, hasFinalRecap: card.hasFinalRecap, isRewriting: card.isRewriting)
        if plan == .keep { return }
        if plan == .stop {
            try await serialized {
                guard self.outgoing[share.conversationId] == share, captured == self.session else { return }
                try await self.stopShare(share.conversationId, captured)
            }
            return
        }
        // A recap that took in another by Combine is not sent again until the owner shares it again, unless every
        // part it took in was already shared with these people (Audit 2). The family keeps the last version they saw.
        // Use the saved name without waiting for any edit, so Forget and recap updates are independent of Rename.
        let ownerName: String
        if let durable = durableName(for: captured) {
            ownerName = durable
        } else if plan == .updating {
            ownerName = "Me"
        } else {
            throw SharingError.rejected
        }
        // The parts are read in the same database snapshot as the payload, so a Combine landing in between can never
        // slip a part nobody approved into what is sent.
        let read = try await content(card, includeTranscript: share.transcript, ownerName: ownerName, recap: plan == .recap)
        var payload = read.0
        let current = read.1
        if let known = parts(share.conversationId, captured) {
            if !Set(current).isSubset(of: known) {
                // The version the family holds may quote forgotten words, so it still goes, without the transcript
                // lines that hold parts nobody approved.
                guard plan == .updating else { return }
                payload = Content(document: payload.document, transcript: nil)
            }
        } else {
            setParts(current, share.conversationId, captured)
        }
        // The server keeps the owner's choices as the flags it is sent (a transcript present, audio on), and the next
        // refresh reads them back, so a temporary payload carries them unchanged: no lines, never no transcript.
        // The server serves no audio for an "Updating recap…" placeholder, whose audio may still hold forgotten words.
        payload = Content(document: payload.document, transcript: SharedRecapSync.transcript(payload.transcript, included: share.transcript))
        let audio = share.audio
        let stamp = fingerprint(payload, members: share.members, audio: audio)
        guard defaults.string(forKey: sentKey(share.conversationId, captured)) != stamp else { return }
        let sending = payload
        try await serialized {
            // The owner may have changed or stopped this share while the recap was read.
            guard self.outgoing[share.conversationId] == share, captured == self.session else { return }
            try await self.transport.share(conversationID: share.conversationId, members: share.members, document: sending.document,
                                           transcript: sending.transcript, audio: audio, token: captured.token)
            self.defaults.set(stamp, forKey: self.sentKey(share.conversationId, captured))
        }
    }

    private struct Content: Encodable { let document: SharedRecapDocument; let transcript: [SharedTranscriptLine]? }

    /// The payload, and every part combined into the recap, read together in one database snapshot. Without `recap`,
    /// the document holds only the time and place (a recap being written again after a Forget).
    private func content(_ conversation: RecapConversation, includeTranscript: Bool, ownerName: String,
                         recap: Bool = true) async throws -> (Content, [Int64]) {
        let store = ProcessingStore(database: database)
        return try await database.queue.read { db in
            let parts = try conversation.conversationID.map { try Self.absorbed(db, $0) } ?? []
            let detail = try store.recapDetail(db, conversationID: conversation.conversationID, importID: conversation.importID,
                                               startTime: conversation.startMilliseconds, endTime: conversation.endMilliseconds)
            let document = recap ? SharedRecapBuilder.document(conversation, detail: detail, ownerName: ownerName)
                                 : SharedRecapBuilder.updating(conversation, placeName: conversation.placeName ?? detail.placeName)
            guard includeTranscript, let id = conversation.conversationID,
                  let lines = try ConversationTranscript.read(db, conversationID: id, store: store)?.lines else {
                return (Content(document: document, transcript: nil), parts)
            }
            return (Content(document: document,
                            transcript: SharedRecapBuilder.transcript(lines, start: conversation.startMilliseconds, ownerName: ownerName)), parts)
        }
    }

    private func fingerprint(_ content: Content?, members: [String], audio: Bool) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        var data = (try? encoder.encode(content)) ?? Data()
        data.append(Data((members.sorted().joined(separator: ",") + (audio ? "|a" : "|")).utf8))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Every conversation combined into this one, at any depth.
    private func absorbed(_ conversationID: Int64) async throws -> [Int64] {
        try await database.queue.read { db in try Self.absorbed(db, conversationID) }
    }

    nonisolated private static func absorbed(_ db: Database, _ conversationID: Int64) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            WITH RECURSIVE part(id) AS (
              SELECT id FROM conversation WHERE state='merged' AND merged_into=?
              UNION SELECT c.id FROM conversation c JOIN part ON c.merged_into=part.id WHERE c.state='merged')
            SELECT id FROM part LIMIT 1000
            """, arguments: [conversationID])
    }

    private func parts(_ conversationID: String, _ session: AccountSession) -> Set<Int64>? {
        guard let value = defaults.string(forKey: partsKey(conversationID, session)) else { return nil }
        return Set(value.split(separator: ",").compactMap { Int64($0) })
    }

    private func setParts(_ ids: [Int64], _ conversationID: String, _ session: AccountSession) {
        defaults.set(ids.sorted().map(String.init).joined(separator: ","), forKey: partsKey(conversationID, session))
    }

    private func partsKey(_ conversationID: String, _ session: AccountSession) -> String {
        "sharing.parts.\(session.accountID).\(conversationID)"
    }

    private func sentKey(_ conversationID: String, _ session: AccountSession) -> String {
        "sharing.sent.\(session.accountID).\(conversationID)"
    }

    private func profileName(_ session: AccountSession) -> String? {
        try? database.queue.read {
            try String.fetchOne($0, sql: "SELECT display_name FROM profile WHERE id=1 AND account_id=?", arguments: [session.accountID])
        }
    }

    // MARK: Shared with you, kept on this iPhone for offline reading

    private func setIncoming(_ value: [SharedRecap], _ captured: AccountSession) {
        guard value != incoming else { return }
        incoming = value
        writeCache(value, captured)
    }

    private func cacheURL(_ session: AccountSession) -> URL {
        let name = SHA256.hash(data: Data(session.accountID.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("shared-recaps", isDirectory: true).appendingPathComponent(name + ".json")
    }

    private func readCache(_ session: AccountSession) -> [SharedRecap] {
        guard let data = try? Data(contentsOf: cacheURL(session)) else { return [] }
        return (try? JSONDecoder().decode([SharedRecap].self, from: data)) ?? []
    }

    private func writeCache(_ value: [SharedRecap], _ session: AccountSession) {
        let url = cacheURL(session)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if value.isEmpty { try? FileManager.default.removeItem(at: url); return }
        try? JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
