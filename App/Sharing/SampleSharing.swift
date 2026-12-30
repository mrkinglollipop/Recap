import Foundation

#if DEBUG
/// SHR1: family and a shared recap for the sample day (`-RecapSampleDay`), so the screen tour shows Settings › Family
/// and Shared with You as a signed-in iPhone sees them. Nothing here reaches the server.
final class SampleSharingTransport: SharingTransport {
    static let session = AccountSession(token: "sample", accountID: "sample", appleUser: "sample", created: false)

    private let nora = FamilyMember(id: "1b2c3d4e-5f60-4718-9a0b-c1d2e3f4a5b6", name: "Nora", since: 1_767_225_600_000)

    private var recap: SharedRecap {
        let now = Date()
        let start = Calendar.current.date(bySettingHour: 9, minute: 30, second: 0, of: now) ?? now
        let ms = Int64(start.timeIntervalSince1970 * 1000)
        let document = SharedRecapDocument(
            title: "Kitchen cabinet quotes", startedAt: ms, endedAt: ms + 1_380_000, timeKnown: true,
            placeName: "Home", gist: "Nora compared **two cabinet quotes**; the **Oak & Iron** one is cheaper and installs in **three weeks**.",
            sections: [
                .init(title: "Key points", points: [
                    .init(text: "**Oak & Iron** quoted **$8,400** with soft-close hinges included."),
                    .init(text: "**Hartwell** quoted **$9,150** but can start next week.", subpoints: ["Their price drops $300 if we reuse the counters."])
                ]),
                .init(title: "To do: Nora", points: [
                    .init(text: "Call Oak & Iron to confirm the **three-week** install date.", attribution: "Nora said they would…")
                ])
            ])
        let transcript = [
            SharedTranscriptLine(speaker: "Nora", text: "Oak and Iron came in at eighty-four hundred.", startMs: 0),
            SharedTranscriptLine(speaker: "Dan", text: "That includes the soft-close hinges?", startMs: 4_000),
            SharedTranscriptLine(speaker: "Nora", text: "It does. I'll call them about the install date.", startMs: 8_000)
        ]
        return SharedRecap(id: "6f1c7d4e-8a52-4a3b-9c1e-2d3f4a5b6c7d", from: "Nora", memberId: nora.id,
                           sharedAt: ms + 1_500_000, updatedAt: ms + 1_500_000, document: document, transcript: transcript, audio: false)
    }

    // DEMO1: the demo library shows no family and nothing shared.
    func family(token: String) async throws -> [FamilyMember] { DemoLibrary.active ? [] : [nora] }
    func invite(name: String, token: String) async throws -> FamilyInvite {
        FamilyInvite(code: "K7QM4XRT", expiresAt: Int64(Date().addingTimeInterval(86_400).timeIntervalSince1970 * 1000))
    }
    func join(code: String, name: String, token: String) async throws -> FamilyMember { nora }
    func remove(member: String, token: String) async throws {}
    func rename(name: String, token: String) async throws {}
    func outgoing(token: String) async throws -> [OutgoingShare] { [] }
    func share(conversationID: String, members: [String], document: SharedRecapDocument?,
               transcript: [SharedTranscriptLine]?, audio: Bool, token: String) async throws {}
    func incoming(token: String) async throws -> [SharedRecap] { DemoLibrary.active ? [] : [recap] }
    func audioManifest(share: String, token: String) async throws -> SharedAudioManifest { throw SharingError.notFound }
    func audioSegment(share: String, index: Int, token: String) async throws -> Data { throw SharingError.notFound }
}
#endif
