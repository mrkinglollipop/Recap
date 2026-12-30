import SwiftUI
import MapKit

/// MAP1 screens 1–3 and 5, as the home refinement placed them (D1: below People): the day's places. One place is one
/// compact row with no map (a pin on its own says nothing). Two or more get a muted map with numbered pins (never a
/// route), beside the list where the column is wide enough and above it where it is not, the first three places, then
/// "Show all N", and a full map behind the expand button. Selecting a pin or a row selects that place.
struct DayPlacesSection: View {
    let stops: [PlaceStore.DayStop]
    @Binding var selected: Int64?
    /// The page's day key, so a stay is worded against the day shown (B2, B3); nil words it without a day.
    var day: String? = nil
    @State private var showAll = false
    @State private var fullMap = false
    @State private var wide = false

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            RecapSectionHeader("Places", count: rows.count > 1 ? rows.count : nil)
            if rows.count > 1 {
                if wide {
                    HStack(alignment: .top, spacing: RecapSpacing.medium) {
                        map.frame(maxWidth: .infinity)
                        list.frame(maxWidth: .infinity).layoutPriority(1)
                    }
                } else {
                    VStack(alignment: .leading, spacing: RecapSpacing.medium) { map; list }
                }
            } else {
                list
            }
        }
        // The unfolded Duo's detail column leaves about 500 pt inside the page margins; the folded one about 345.
        .onGeometryChange(for: Bool.self, of: { $0.size.width >= 460 }) { wide = $0 }
        .fullScreenCover(isPresented: $fullMap) { DayPlacesFullMap(stops: stops, selected: $selected, context: context) }
    }

    private var map: some View {
        DayPlacesMap(stops: stops, selected: $selected, interactive: false)
            .frame(height: 160)
            .clipShape(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous).strokeBorder(Color(uiColor: .separator).opacity(0.5), lineWidth: 0.5))
            .overlay(alignment: .topTrailing) {
                Button { fullMap = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34).glassEffect(.regular, in: .circle)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).padding(5)
                    .accessibilityLabel("Show full map").accessibilityIdentifier("day.places.expand")
            }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            DayPlacesList(stops: visibleStops, selected: $selected, context: context)
            if DaySectionCap.hidden(rows.count, cap: DaySectionCap.places, expanded: showAll) > 0 {
                RecapShowAllButton(title: "Show all \(rows.count)", section: "Places") { withAnimation(.snappy) { showAll = true } }
                    .padding(.horizontal, RecapSpacing.large)
                    .accessibilityIdentifier("day.places.showAll")
            }
        }
    }

    /// LOC5: one row per place, every stay there on it.
    private var rows: [PlaceStore.DayStop] { PlaceStore.byPlace(stops) }
    private var visibleStops: [PlaceStore.DayStop] {
        let shown = DaySectionCap.shown(rows.count, cap: DaySectionCap.places, expanded: showAll)
        guard shown < rows.count else { return rows }
        // A selected place's row stays visible even when the list is collapsed.
        let first = Array(rows.prefix(shown))
        let extra = rows.dropFirst(shown).filter { $0.placeID == selected }
        return first + extra
    }
    private var context: DayPlacesFormat.Context? { day.flatMap { DayPlacesFormat.Context(day: $0) } }
}

/// The map itself: the card (not interactive) and the full map share it.
struct DayPlacesMap: View {
    let stops: [PlaceStore.DayStop]
    @Binding var selected: Int64?
    let interactive: Bool
    var large = false

    var body: some View {
        Map(initialPosition: .automatic, interactionModes: interactive ? .all : []) {
            ForEach(PlaceStore.pins(stops)) { pin in
                Annotation("", coordinate: CLLocationCoordinate2D(latitude: pin.latitude, longitude: pin.longitude), anchor: .center) {
                    Button { toggle(pin.placeID) } label: {
                        DayPlacePin(number: pin.number, selected: selected == pin.placeID, large: large)
                            .frame(minWidth: 44, minHeight: 44).contentShape(Circle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(label(pin))
                        .accessibilityAddTraits(selected == pin.placeID ? .isSelected : [])
                }
                .annotationTitles(.hidden)
            }
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
        .mapControlVisibility(.hidden)
    }

    private func label(_ pin: PlaceStore.Pin) -> String {
        guard let stop = stops.first(where: { $0.placeID == pin.placeID }) else { return "Pin \(pin.number)" }
        return "Pin \(pin.number), \(DayPlacesFormat.name(stop))"
    }
    private func toggle(_ place: Int64) {
        withAnimation(.snappy) { selected = selected == place ? nil : place }
    }
}

/// A numbered pin: ink (white in dark), blue and larger when selected.
struct DayPlacePin: View {
    let number: Int
    let selected: Bool
    var large = false
    var body: some View {
        let size: CGFloat = selected || large ? 32 : 26
        Text("\(number)")
            .font(.system(size: selected || large ? 15 : 13, weight: .bold)).monospacedDigit()
            .foregroundStyle(selected ? Color.white : Color(uiColor: .recapBackground))
            .frame(width: size, height: size)
            .background(selected ? Color.blue : Color.primary, in: Circle())
            .overlay(Circle().strokeBorder(Color(uiColor: .recapGroupedCard), lineWidth: 2.5).padding(-2.5))
            .shadow(color: .black.opacity(0.25), radius: 3, y: 2)
    }
}

/// The places as one grouped card: number, name, then when and how many conversations.
struct DayPlacesList: View {
    let stops: [PlaceStore.DayStop]
    @Binding var selected: Int64?
    /// The day shown, so each stay is worded against it; nil words stays without a day.
    var context: DayPlacesFormat.Context? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(stops.enumerated()), id: \.element.id) { index, stop in
                if index > 0 { Divider().padding(.leading, 52) }
                Button { withAnimation(.snappy) { selected = selected == stop.placeID ? nil : stop.placeID } } label: { row(stop) }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(DayPlacesFormat.accessibility(stop, context: context))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAddTraits(selected == stop.placeID ? .isSelected : [])
                    .accessibilityIdentifier("day.place.\(stop.id)")
            }
        }
        .background(Color(uiColor: .recapGroupedCard), in: RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous))
    }

    private func row(_ stop: PlaceStore.DayStop) -> some View {
        let isSelected = selected == stop.placeID
        return HStack(spacing: 12) {
            // Audit 3.1: a lighter disc than the map pin, so the number does not outweigh the name beside it.
            Text("\(stop.number)").font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .frame(width: 24, height: 24)
                .background(isSelected ? Color.blue : Color(uiColor: .tertiarySystemFill), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(DayPlacesFormat.name(stop)).font(.body.weight(.medium)).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                Text(DayPlacesFormat.detail(stop, context: context)).font(.footnote).monospacedDigit().foregroundStyle(.recapQuiet)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16).padding(.vertical, 9).frame(minHeight: 56)
        .background(isSelected ? Color(uiColor: .tertiarySystemFill) : Color.clear)
        .contentShape(Rectangle())
    }
}

/// Screen 5: the bigger map with the same pins; the places list sits in a sheet that swipes down.
struct DayPlacesFullMap: View {
    let stops: [PlaceStore.DayStop]
    @Binding var selected: Int64?
    var context: DayPlacesFormat.Context? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var sheet = true
    @State private var detent: PresentationDetent = .medium

    var body: some View {
        NavigationStack {
            DayPlacesMap(stops: stops, selected: $selected, interactive: true, large: true)
                .ignoresSafeArea()
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { dismiss() } label: { Label("Close", systemImage: "xmark") }
                            .accessibilityIdentifier("day.places.close")
                    }
                }
                .sheet(isPresented: $sheet) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
                            let rows = PlaceStore.byPlace(stops)
                            RecapSectionHeader("Places", count: rows.count > 1 ? rows.count : nil).padding(.top, 16)
                            DayPlacesList(stops: rows, selected: $selected, context: context)
                        }.padding(.horizontal, 16).padding(.bottom, 24)
                    }
                    .presentationDetents([.height(140), .medium, .large], selection: $detent)
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                    .presentationDragIndicator(.visible)
                    .interactiveDismissDisabled()
                }
        }
    }
}

/// Words for a stop, shared by the rows and VoiceOver.
enum DayPlacesFormat {
    /// The day a stay is worded against, and the clock: an open stay runs to "now" only on a day that has not ended.
    struct Context: Equatable {
        let day: String
        let bounds: Range<Int64>
        let now: Int64
        let timeZone: TimeZone
        let locale: Locale

        init?(day: String, now: Date = .now, timeZone: TimeZone = .current, locale: Locale = .current) {
            guard let bounds = DayLine.dayBounds(day, timeZone: timeZone) else { return nil }
            self.day = day; self.bounds = bounds; self.timeZone = timeZone; self.locale = locale
            self.now = Int64((now.timeIntervalSince1970 * 1000).rounded())
        }
    }

    static func name(_ stop: PlaceStore.DayStop) -> String { stop.name ?? "Unnamed place" }

    /// A stay with no day to word it against (a recap's place): its times as recorded.
    static func time(start: Int64?, end: Int64?) -> String {
        func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
        switch (start, end) {
        case let (start?, end?):
            let formatter = DateIntervalFormatter()
            formatter.dateStyle = .none; formatter.timeStyle = .short
            return formatter.string(from: date(start), to: date(end))
        case let (start?, nil): return "\(date(start).formatted(date: .omitted, time: .shortened)) – now"
        case let (nil, end?): return "Until \(date(end).formatted(date: .omitted, time: .shortened))"
        default: return ""
        }
    }

    /// A stay is clamped to the day (B2, B3). A stay that began the night before shows "Since yesterday" with the
    /// start time while it is still in progress and "Until" with its end time once it ends. A stay with no end yet
    /// uses "Since" today but "From" on a past day, which ends at midnight. A stay covering the whole day shows
    /// "All day". A start time is never printed bare on a day it is not on.
    static func time(start: Int64?, end: Int64?, context: Context) -> String {
        let lower = context.bounds.lowerBound, upper = context.bounds.upperBound
        let clock = Date.FormatStyle(date: .omitted, time: .shortened, locale: context.locale, timeZone: context.timeZone)
        func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
        func at(_ ms: Int64) -> String { date(ms).formatted(clock) }
        let dayEnded = context.now >= upper
        let startsInDay = start.map { $0 >= lower && $0 < upper } ?? false
        guard let end else {
            if dayEnded { return startsInDay ? "From \(at(start ?? lower))" : "All day" }
            if let start, startsInDay { return "Since \(at(start))" }
            if let start, DayLine.dayKey(for: date(start), timeZone: context.timeZone)
                == DayLine.dayKey(daysBefore: 1, of: date(lower), timeZone: context.timeZone) {
                return "Since yesterday \(at(start))"
            }
            return "All day"
        }
        let endsInDay = end < upper
        switch (startsInDay, endsInDay) {
        case (false, false): return "All day"
        case (false, true): return "Until \(at(end))"
        case (true, false): return "From \(at(start ?? lower))"
        case (true, true):
            guard let start else { return "Until \(at(end))" }
            let formatter = DateIntervalFormatter()
            formatter.locale = context.locale; formatter.timeZone = context.timeZone
            formatter.dateStyle = .none; formatter.timeStyle = .short
            return formatter.string(from: date(start), to: date(end))
        }
    }

    static func conversations(_ count: Int) -> String {
        switch count {
        case 0: return "No conversations"
        case 1: return "1 conversation"
        default: return "\(count) conversations"
        }
    }
    /// List every stay at the place in time order, then the conversation count.
    /// Omit an empty count here; the place's own section already says "No conversations here."
    static func detail(_ stop: PlaceStore.DayStop, context: Context? = nil) -> String {
        let stays = (stop.stays.isEmpty ? [PlaceStore.Stay(start: stop.start, end: stop.end)] : stop.stays)
            .sorted { order($0) < order($1) }
        let times = stays.map { stay in context.map { time(start: stay.start, end: stay.end, context: $0) } ?? time(start: stay.start, end: stay.end) }
            .filter { !$0.isEmpty }
        // After the first stay, say "back" so the next time reads as a return, not a conflicting end time.
        let joined = times.enumerated().map { $0.offset == 0 ? $0.element : "back " + continuing($0.element) }.joined(separator: " · ")
        let count = stop.conversationIDs.isEmpty ? "" : conversations(stop.conversationIDs.count)
        return [joined, count].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    /// A stay's place in the day: its start; one with no recorded start began before the others.
    private static func order(_ stay: PlaceStore.Stay) -> Int64 { stay.start ?? .min }
    static func accessibility(_ stop: PlaceStore.DayStop, context: Context? = nil) -> String {
        "\(stop.number), \(name(stop)), \(detail(stop, context: context).replacingOccurrences(of: " · ", with: ", "))"
    }
    private static func continuing(_ words: String) -> String {
        guard let first = words.first, first.isUppercase else { return words }
        return first.lowercased() + words.dropFirst()
    }
}
