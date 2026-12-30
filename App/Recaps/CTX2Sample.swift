#if DEBUG
import SwiftUI

/// CTX2: the real recap page with a fixed recap, links and a partial stop, for screenshots (`--ctx2-sample`).
/// Shaped like an errand: a drive with small talk, then a showroom visit. No storage, account, capture or
/// provider runtime starts; RecapView reads this instead of its database while it is active.
enum CTX2Sample {
    static var active: Bool { ProcessInfo.processInfo.arguments.contains("--ctx2-sample") }

    private static let start: Int64 = {
        var parts = DateComponents(year: 2026, month: 11, day: 12, hour: 10, minute: 5)
        parts.timeZone = TimeZone(identifier: "America/New_York")
        let date = Calendar(identifier: .gregorian).date(from: parts) ?? .now
        return Int64(date.timeIntervalSince1970 * 1000)
    }()
    private static let minutes: Int64 = 51

    /// (uid, kind, minute said, text).
    private static let said: [(String, String, Int64, String)] = [
        ("cedar", "fact", 3, "You think cedar suits the porch better than composite; it feels warmer and is easy to repair."),
        ("tiers", "fact", 6, "You sorted the samples into three price tiers: pine, cedar and composite."),
        ("choice", "fact", 9, "You are adding a choice of two stains to the porch plan; the darker one looks best but costs more."),
        ("outage", "fact", 12, "The lumber yard's order page was down, so you could not send the board list."),
        ("bus", "fact", 16, "Nora mentioned that a neighbor switched to the express bus and likes the shorter ride home."),
        ("list", "promise", 13, "Resend Nora the board list once the order page is back."),
        ("layout", "fact", 26, "The new cabinet layout fits the wall and needs no plumbing changes."),
        ("doors", "fact", 29, "Door and drawer sizes stay as drawn, with no changes needed."),
        ("counter", "fact", 32, "Keep the oak counter and add a stone strip beside the stove."),
        ("followup", "fact", 37, "Schedule the final measurement in three weeks at the front desk."),
        ("sample", "fact", 41, "Bring the paint sample to the next visit so the showroom can match the trim."),
        ("quote", "fact", 45, "The written quote will be posted to the customer portal by tomorrow."),
    ]

    static var conversation: RecapConversation {
        let lines = said.enumerated().map { index, item in
            let at = Double(start + item.2 * 60_000) / 1000
            return TranscriptChunk(id: Int64(index + 1), segmentID: 1, start: at, end: at + 20, text: item.3, audioPath: "")
        }
        return RecapConversation(id: "ctx2-sample", startMilliseconds: start, endMilliseconds: start + minutes * 60_000, lines: lines,
                                 conversationID: 105, aiTitle: "Kitchen showroom visit",
                                 aiGist: "At the showroom the cabinet layout was settled, with a final measurement in three weeks and a reminder to bring the paint sample. Before that, you and Nora drove over talking about the porch boards and a neighbor's new bus route.")
    }

    static var detail: ProcessingStore.RecapDetail {
        let items = said.enumerated().map { index, item in
            let from = start + item.2 * 60_000
            return ProcessingStore.Item(id: Int64(index + 1), uid: item.0, conversationID: 105, runID: 1, kind: item.1, text: item.3,
                                        evidence: "", direction: item.1 == "promise" ? "i_owe" : "", personID: nil, personName: nil,
                                        threadID: nil, threadTitle: nil, dueDate: "", confidence: "high", ownerState: "",
                                        ownerAt: nil, lastSeenRunID: nil, dupOf: nil,
                                        sources: [.init(segmentID: 1, segmentUID: "ctx2-1", startTime: from, endTime: from + 20_000, quote: "")])
        }
        // FMT1: each section also carries the writer's prose, citing its items, as a prompt-40 recap does.
        let layout = RecapLayout(groups: [
            .init(heading: "Porch boards and stain", items: ["cedar", "tiers", "choice", "outage"], body: """
            *Board choice.* You consider cedar a better fit for the porch than composite; it feels warmer and is \
            easy to repair[[cedar]]. You sorted the samples into pine, cedar and composite price tiers[[tiers]], and the \
            plan will offer two stains, with the darker one looking best but costing the most[[choice]].

            The lumber yard's order page was down, so the board list could not go out[[outage]].
            """),
            .init(heading: "A neighbor's new bus route", items: ["bus"], body: """
            Nora mentioned that a neighbor switched to the express bus and likes the shorter ride \
            home[[bus]].
            """),
            .init(heading: "Kitchen showroom visit", items: ["layout", "doors", "counter", "followup", "sample", "quote"], body: """
            *Layout notes.* The new cabinet layout **fits the wall** and needs no plumbing changes[[layout]]. Door and drawer \
            sizes stay as drawn[[doors]], and the oak counter can stay with a stone strip beside \
            the stove[[counter]].

            *Next steps.* The designer noted:
            1. Schedule the **final measurement in three weeks** at the front desk[[followup]].
            2. Bring the paint sample next time so the showroom can match the trim[[sample]].
            3. The written quote will post to the customer portal by tomorrow[[quote]].
            """),
        ], auto: true)
        var detail = ProcessingStore.RecapDetail()
        detail.gist = conversation.aiGist
        detail.layout = layout
        detail.byClaude = true
        detail.items = items
        return detail
    }

    /// Four links on three points and one about the recap as a whole, which stays in Related.
    static let links: [RelatedLinks.Link] = [
        .init(id: 1, kind: .web, title: "Cedar Wood", why: "How cedar weathers outdoors", url: URL(string: "https://en.wikipedia.org/wiki/Cedar_wood")!,
              site: "en.wikipedia.org", anchor: "cedar"),
        .init(id: 2, kind: .web, title: "Lumber", why: "Board grades and sizes", url: URL(string: "https://en.wikipedia.org/wiki/Lumber")!,
              site: "en.wikipedia.org", anchor: "outage", detail: true),
        .init(id: 3, kind: .web, title: "Color Chart", why: "How paint samples are matched", url: URL(string: "https://en.wikipedia.org/wiki/Color_chart")!,
              site: "en.wikipedia.org", anchor: "sample"),
        .init(id: 4, kind: .web, title: "Paint Sheen", why: "What to choose for trim", url: URL(string: "https://en.wikipedia.org/wiki/Paint_sheen")!,
              site: "en.wikipedia.org", anchor: "sample"),
        .init(id: 5, kind: .web, title: "Kitchen Cabinet", why: "Standard cabinet sizes", url: URL(string: "https://en.wikipedia.org/wiki/Kitchen_cabinet")!,
              site: "en.wikipedia.org"),
    ]

    /// The location stop covers only the appointment, not the preceding drive.
    /// WR1: the people row puts the owner first, then tagged speakers alphabetically rather than by speaking time,
    /// then one unknown voice in the voices bubble.
    static var speakers: [ConversationSpeaker] {
        let at = start / 1000
        return [
            ConversationSpeaker(number: 1, turnIDs: [1], personID: 1, personName: "Alex", isOwner: true, assignment: .owner,
                                confidence: 1, seconds: 900, firstStart: at),
            ConversationSpeaker(number: 2, turnIDs: [2], personID: 2, personName: "Nora", isOwner: false, assignment: .owner,
                                confidence: 1, seconds: 700, firstStart: at + 60),
            ConversationSpeaker(number: 3, turnIDs: [3], personID: 3, personName: "Ivy", isOwner: false, assignment: .owner,
                                confidence: 1, seconds: 60, firstStart: at + 1_500),
            ConversationSpeaker(number: 4, turnIDs: [4], personID: nil, personName: nil, isOwner: false, assignment: .none,
                                confidence: nil, seconds: 400, firstStart: at + 1_600, clusters: [4]),
        ]
    }

    static var partialPlace: PlaceStore.ConversationPlace {
        PlaceStore.ConversationPlace(placeID: 1, name: "Kitchen showroom", latitude: 37.3349, longitude: -122.0090,
                                     start: start + 23 * 60_000, end: start + 59 * 60_000)
    }

    struct Screen: View {
        var body: some View {
            RecapsList(conversations: [CTX2Sample.conversation], updatedAt: nil, playback: nil, sample: true)
        }
    }
}
#endif
