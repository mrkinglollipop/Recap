import Foundation

#if DEBUG
enum RecapSampleDay {
    /// The sample day plus a newest recap at 4:30 PM, as an audio-only "Transcribing" conversation (`before`)
    /// and as the transcribed conversation grouping builds once catch-up finishes (`after`, a different id).
    static func transcribing(now: Date = .now, calendar: Calendar = .current) -> (before: [RecapConversation], after: [RecapConversation]) {
        let day = calendar.startOfDay(for: now)
        let start = calendar.date(bySettingHour: 16, minute: 30, second: 0, of: day)!.timeIntervalSince1970
        let ms = Int64(start * 1000)
        let audioOnly = RecapConversation(id: "audio-9", startMilliseconds: ms, endMilliseconds: ms + 360_000, lines: [])
        let texts = [(5, "Bookshelf plan for the den. Three shelves on the long wall; Dan cuts the boards Saturday."),
                     (70, "We should check the stud spacing first."), (200, "I will measure the wall tonight.")]
        let lines = texts.enumerated().map { index, line in
            TranscriptChunk(id: 901 + Int64(index), segmentID: 9, start: start + Double(line.0), end: start + Double(line.0 + 15), text: line.1, audioPath: "")
        }
        let transcribed = RecapConversation(id: "text-901", startMilliseconds: Int64((start + 5) * 1000), endMilliseconds: ms + 360_000, lines: lines)
        let rest = conversations(now: now, calendar: calendar)
        return ([audioOnly] + rest, [transcribed] + rest)
    }
    static func conversations(now: Date = .now, calendar: Calendar = .current) -> [RecapConversation] {
        let day = calendar.startOfDay(for: now)
        func make(_ id: Int64, _ hour: Int, _ minute: Int, _ minutes: Int, _ text: [(Int, String)], yesterday: Bool = false) -> RecapConversation {
            let base = calendar.date(byAdding: .day, value: yesterday ? -1 : 0, to: day)!
            let start = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base)!.timeIntervalSince1970
            let lines = text.enumerated().map { index, line in
                TranscriptChunk(id: id * 100 + Int64(index), segmentID: id, start: start + Double(line.0),
                    end: start + Double(line.0 + 15), text: line.1, audioPath: "")
            }
            var card = RecapConversation(id: "sample-\(id)", startMilliseconds: Int64(start * 1000), endMilliseconds: Int64((start + Double(minutes * 60)) * 1000), lines: lines)
            if id == 4 {
                card.waitingOnRecapServer = RecapLaunch.wandFixture == "server-waiting"
                card.recapFailed = ["failure", "server-failure"].contains(RecapLaunch.wandFixture ?? "")
            }
            return card
        }
        var quiet: [RecapConversation] = []
        if RecapLaunch.sampleQuiet {
            // Two finished recaps that rated themselves low, so Quiet Today folds them; the second keeps one key detail.
            var coffee = make(6, 11, 5, 2, [(0, "Two oat lattes to go, please."), (20, "Sure, a few minutes.")])
            coffee.aiTitle = "Coffee order at the counter"; coffee.aiGist = "Ordered two lattes to go."; coffee.quietSignal = true
            var hallway = make(7, 11, 40, 1, [(0, "Morning! The café closes at three on Fridays now."), (12, "Good to know.")])
            hallway.aiTitle = "Hello in the hallway"; hallway.aiGist = "A quick greeting with a neighbor."; hallway.quietSignal = true
            hallway.quietDetails = [.init(uid: "sample-quiet-1", text: "The café closes at 3 PM on Fridays.")]
            quiet = [hallway, coffee]
        }
        let talks: [RecapConversation] = [
            make(1, 15, 50, 6, [(0, "Carpool for next week. Jen drives Monday and Wednesday; you take Thursday after the lab; Friday is still open."), (70, "Let me check Friday with Jen before we finish the schedule."), (150, "I can pick up after the lab on Thursday.")]),
            make(2, 13, 15, 22, [(0, "Club science unit and Thursday's lab. The lab moves to Thursday at 1 PM; two parents still need to confirm; you offered to print the plant worksheets."), (90, "We need enough worksheets for every family."), (210, "I will print them before Thursday.")]),
            make(3, 13, 2, 9, [(0, "Lumber for the raised beds. Untreated pine for two beds comes to about $140; they cut it to length; delivery is Saturday morning."), (60, "Two raised beds should fit along the fence."), (180, "Please cut the boards to length before delivery.")]),
            make(4, 9, 40, 14, [
                (41, "If we go cedar we're looking at around forty-eight hundred for the boards. Composite was about five."),
                (86, "Cedar's fine. I'd rather it look like wood. Can we seal it this fall?"),
                (178, "Not this late. It needs to dry out first, so we'd seal it in the spring. Send me photos of those two footings and I'll know if we pour new ones."),
                (220, "I can do that by Friday."),
                (255, "And the stairs. If we go five foot wide they line up with the patio door.")]),
            make(5, 17, 30, 18, [(0, "Cedar or composite for the deck. We compared the boards and will look again after measuring the stairs."), (80, "The cedar looks more like wood."), (200, "We should measure before ordering any boards.")], yesterday: true)
        ]
        // Newest first, as the rest of the day: the quiet two sit between 1:02 PM and 9:40 AM.
        return Array(talks.prefix(3)) + quiet + Array(talks.dropFirst(3))
    }
}
#endif
