import Foundation

/// Presentation of the stored extraction, without rewriting the owner's item text.
struct RecapSummaryContent: Hashable {
    struct Moment: Hashable {
        let lineID: Int64
        let offset: TimeInterval
        var timestamp: String? = nil
    }
    struct Point: Identifiable, Hashable {
        let id: String
        let text: String
        let attribution: String?
        let moment: Moment?
        /// LAY1: a short bold lead-in and up to 3 sub-lines from the layout.
        var label: String? = nil
        var subpoints: [String] = []
        /// CTX2: when the point's cited lines were said (wall-clock ms), to place a partial stop's map by it.
        var spoken: ClosedRange<Int64>? = nil
        /// Key details (prompt 33): the model marked this a detail worth finding again.
        var key = false
        /// FIXL1: the point is a recap line the owner can edit or remove (an item), and whether its wording is theirs.
        var editable = false
        var edited = false
    }
    struct Section: Identifiable, Hashable {
        let id: String
        var title: String
        var points: [Point]
        /// FMT1: the section as prose citing its points as `[[uid]]` (`RecapProse`), or nil to draw it as a list.
        var prose: String? = nil
    }
    let gist: String?
    let byClaude: Bool
    let sections: [Section]
    /// SUM1: people whose names show as links in the summary.
    var people: [ProcessingStore.NamedPerson] = []
    /// FMT3: when each transcript line the prose cites was said, by its stored citation (`RecapProse.lineKey`); a line
    /// no longer in this conversation has none and draws no mark.
    var lineMoments: [String: Moment] = [:]
    var isEmpty: Bool { gist == nil && sections.isEmpty }
    /// Sections whose points are follow-ups the owner can send to Reminders.
    static func isFollowUps(_ id: String) -> Bool { id == "follow-ups" }
    /// The heading over what people said they would do.
    static let commitments = "Commitments"
    /// The attribution of the owner's own commitment.
    static let ownCommitment = "You said you would…"
    /// The heading over the details worth finding again.
    static let keyDetails = "Key details"
    static let keyDetailsID = "key-details"

    init(detail: ProcessingStore.RecapDetail, conversation: RecapConversation) {
        gist = detail.gist.map(SummaryNames.clean)
        byClaude = detail.byClaude
        people = detail.people
        var facts: [Section] = []
        var followUps: [Point] = [], decisions: [Point] = []
        var byUID: [String: Point] = [:], order: [String] = []
        // FMT1: prose describes the generated items, so an owner's edit or removal of one it cites puts its section
        // back to the list, where the owner's own wording shows.
        let edited = Set(detail.items.filter { $0.ownerState == "edited" }.map(\.uid))
        func prose(_ body: String?) -> String? {
            guard let body else { return nil }
            let cited = RecapProse.citations(in: body)
            guard !cited.isEmpty, cited.allSatisfy({ RecapProse.isLine($0) || (byUID[$0] != nil && !edited.contains($0)) }) else { return nil }
            return SummaryNames.clean(body)
        }
        var lines: [String: Moment] = [:]
        for group in detail.layout?.groups ?? [] {
            for cite in RecapProse.citations(in: group.body ?? "") where lines[cite] == nil {
                guard let line = RecapProse.line(cite) else { continue }
                let source = ProcessingStore.Source(segmentID: line.segmentID, segmentUID: "", startTime: line.start, endTime: line.end, quote: "")
                if let moment = Self.moment(sources: [source], conversation: conversation) { lines[cite] = moment }
            }
        }
        lineMoments = lines
        for item in detail.items where item.ownerState != "dropped" && item.dupOf == nil {
            let attribution: String?
            // Key details: a commitment says who made it, never an open or done state.
            if item.kind != "promise" { attribution = nil }
            else if item.direction == "i_owe" { attribution = Self.ownCommitment }
            else { attribution = item.followUpOwner ?? item.personName }
            // The owner's own wording stays exactly as written.
            // LAY1: a label or sub-lines describe the generated text, so an owner's edit drops them.
            let note = item.ownerState == "edited" ? nil : detail.layout?.notes?[item.uid]
            let point = Point(id:item.uid,text:item.ownerState == "edited" ? item.text : SummaryNames.clean(item.text),attribution:attribution,
                              moment: Self.moment(sources: item.sources, conversation: conversation),
                              label: note?.label.map(Self.label).flatMap { $0.isEmpty ? nil : $0 },
                              subpoints: (note?.subpoints ?? []).map(SummaryNames.clean).filter { !$0.isEmpty },
                              spoken: Self.spoken(item.sources),
                              key: item.kind != "promise" && detail.layout?.notes?[item.uid]?.key == true,
                              editable: true, edited: item.ownerState == "edited")
            byUID[item.uid] = point; order.append(item.uid)
            switch item.kind {
            case "promise": followUps.append(point)
            case "decision": decisions.append(point)
            default:
                let key = item.threadID.map { "topic-\($0)" } ?? "key-points"
                if let index = facts.firstIndex(where: { $0.id == key }) { facts[index].points.append(point) }
                else { facts.append(Section(id: key, title: item.threadTitle ?? "Key points", points: [point])) }
            }
        }
        if let raw = detail.summarySections {
            var replacement: [Section] = []
            switch raw {
            case .array(let values):
                for (index,value) in values.enumerated() {
                    if case .object(let fields) = value {
                        let body = fields["body"]?.displayText ?? fields["text"]?.displayText ?? value.displayText
                        replacement.append(Section(id:"claude-section-\(index)",title:fields["heading"]?.string ?? fields["title"]?.string ?? "Key points",points:[Point(id:"claude-point-\(index)",text:body,attribution:nil,moment:nil)]))
                    } else {
                        replacement.append(Section(id:"claude-section-\(index)",title:"Key points",points:[Point(id:"claude-point-\(index)",text:value.displayText,attribution:nil,moment:nil)]))
                    }
                }
            case .object(let values):
                for (key,value) in values.sorted(by:{ $0.key < $1.key }) { replacement.append(Section(id:"claude-section-"+key,title:key,points:[Point(id:"claude-point-"+key,text:value.displayText,attribution:nil,moment:nil)])) }
            default: break
            }
            let notes = facts.flatMap(\.points).filter { $0.id.hasPrefix("mcp-note:") }
            facts = replacement + (notes.isEmpty ? [] : [Section(id:"claude-notes",title:"Notes",points:notes)])
            decisions = []
        }
        // TPL-A: a recap made with a template follows its headings; items it does not place (an
        // owner's kept item, a later edit) join Key points. Empty headings are left out. A recap
        // without a layout keeps the SUM1 order below.
        // LAY1: headings the model chose (no template). What the owner has to do and what others owe
        // lead, then the model's sections in order; anything unplaced joins Key points before Also.
        // A short recap with no headings reads as one list with no heading.
        if detail.summarySections == nil, let layout = detail.layout, layout.auto == true {
            let items = detail.items.filter { $0.ownerState != "dropped" && $0.dupOf == nil }
            let promises = Set(items.filter { $0.kind == "promise" }.map(\.uid))
            func todo(_ direction: String) -> [ProcessingStore.Item] { items.filter { $0.kind == "promise" && ($0.direction == direction) } }
            // Key details: one Commitments list, the owner's first, then what others said they would do,
            // each with who said it. A record of what was said, not a to-do list: no open or done state.
            var result: [Section] = []
            var placed = promises
            // Key details lead a recap that has headings: the decisions and facts the model marked, in the
            // order they came up, each shown once (not again under its topic). A short recap stays one list:
            // `RecapLayout.make` stores its items under a single Key points group, which is not a heading.
            let keyPointsTitle = RecapTemplates.normalized(RecapTemplates.keyPoints)
            if layout.groups.contains(where: { RecapTemplates.normalized($0.heading) != keyPointsTitle }) {
                let keyPoints = order.compactMap { byUID[$0] }.filter(\.key)
                if !keyPoints.isEmpty {
                    result.append(Section(id: Self.keyDetailsID, title: Self.keyDetails, points: keyPoints))
                    placed.formUnion(keyPoints.map(\.id))
                }
            }
            let others = items.filter { $0.kind == "promise" && $0.direction != "i_owe" && $0.direction != "owed_to_me" }
            let commitments = (todo("i_owe") + todo("owed_to_me") + others).compactMap { byUID[$0.uid] }
            if !commitments.isEmpty { result.append(Section(id: "follow-ups", title: Self.commitments, points: commitments)) }
            let todos = result.count
            for (index, group) in layout.groups.enumerated() {
                let groupPoints = group.items.compactMap { uid in placed.insert(uid).inserted ? byUID[uid] : nil }
                if !groupPoints.isEmpty { result.append(Section(id: "auto-\(index)", title: group.heading, points: groupPoints, prose: prose(group.body))) }
            }
            let rest = order.filter { !placed.contains($0) }.compactMap { byUID[$0] }
            if !rest.isEmpty {
                let key = RecapTemplates.normalized(RecapTemplates.keyPoints)
                if let index = result.indices.dropFirst(todos).first(where: { RecapTemplates.normalized(result[$0].title) == key }) {
                    result[index].points += rest
                } else if let last = result.indices.last, last >= todos,
                          RecapTemplates.normalized(result[last].title) == RecapTemplates.normalized(RecapLayout.also) {
                    result.insert(Section(id: "auto-key-points", title: RecapTemplates.keyPoints, points: rest), at: last)
                } else {
                    result.append(Section(id: "auto-key-points", title: RecapTemplates.keyPoints, points: rest))
                }
            }
            // One list and nothing else: no heading over it.
            if result.count == todos + 1,
               RecapTemplates.normalized(result[todos].title) == RecapTemplates.normalized(RecapTemplates.keyPoints) {
                result[todos].title = ""
            }
            sections = result
            return
        }
        if detail.summarySections == nil, let layout = detail.layout {
            var placed = Set<String>()
            var result = layout.groups.enumerated().map { index, group in
                Section(id: "template-\(index)", title: group.heading,
                        points: group.items.compactMap { uid in placed.insert(uid).inserted ? byUID[uid] : nil }, prose: prose(group.body))
            }
            let rest = order.filter { !placed.contains($0) }.compactMap { byUID[$0] }
            if !rest.isEmpty {
                let key = RecapTemplates.normalized(RecapTemplates.keyPoints)
                if let index = result.firstIndex(where: { RecapTemplates.normalized($0.title) == key }) { result[index].points += rest }
                else { result.append(Section(id: "template-key-points", title: RecapTemplates.keyPoints, points: rest)) }
            }
            sections = result.filter { !$0.points.isEmpty }
            return
        }
        // SUM1: what was decided leads, then what was learned, then commitments with who made them.
        sections = (decisions.isEmpty ? [] : [Section(id: "decisions", title: "Decisions", points: decisions)]) + facts
            + (followUps.isEmpty ? [] : [Section(id: "follow-ups", title: Self.commitments, points: followUps)])
    }

    /// CTX2: the item uids on screen, where an anchored link can sit.
    var pointIDs: Set<String> { Set(sections.flatMap { $0.points.map(\.id) }) }

    static func spoken(_ sources: [ProcessingStore.Source]) -> ClosedRange<Int64>? {
        guard let from = sources.map(\.startTime).min(), let to = sources.map(\.endTime).max(), from <= to else { return nil }
        return from...to
    }

    /// CTX2: the section a partial stop's map belongs under: the only one whose timed points were all said during
    /// the stop, when some other point was said elsewhere. nil (the map stays in the header) when the points carry
    /// no times, when the whole recap happened there, or when more than one section fits.
    static func section(during stay: ClosedRange<Int64>, in sections: [Section]) -> String? {
        func during(_ span: ClosedRange<Int64>) -> Bool { stay.contains(span.lowerBound) && stay.contains(span.upperBound) }
        let spans = sections.map { section in section.points.compactMap(\.spoken) }
        guard spans.joined().contains(where: { span in !during(span) }) else { return nil }
        let fitting = sections.indices.filter { index in !spans[index].isEmpty && spans[index].allSatisfy(during) }
        return fitting.count == 1 ? sections[fitting[0]].id : nil
    }

    /// A label as a lead-in: trimmed, without a trailing colon (the view adds one).
    static func label(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix(":") { value.removeLast(); value = value.trimmingCharacters(in: .whitespaces) }
        return value
    }

    /// Resolve a time anchor against this card's current transcript, never a retained chunk ID.
    /// Skip sources in other lanes or gaps rather than playing an unrelated line.
    static func moment(sources: [ProcessingStore.Source], conversation: RecapConversation) -> Moment? {
        for source in sources.sorted(by: { ($0.startTime, $0.endTime, $0.segmentID) < ($1.startTime, $1.endTime, $1.segmentID) }) {
            if let line = conversation.lines.first(where: {
                $0.segmentID == source.segmentID && Int64(($0.start * 1000).rounded()) < source.endTime
                    && Int64(($0.end * 1000).rounded()) > source.startTime
            }) {
                let start = max(source.startTime, Int64((line.start * 1000).rounded()), conversation.startMilliseconds)
                guard start < conversation.endMilliseconds else { continue }
                return Moment(lineID: line.id, offset: Double(start - conversation.startMilliseconds) / 1000, timestamp: TranscriptTimestamp.label(for: line, in: conversation))
            }
        }
        return nil
    }
}

