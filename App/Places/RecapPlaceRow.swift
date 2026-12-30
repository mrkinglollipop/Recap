import SwiftUI
import MapKit

/// MAP1 screen 4: the place a conversation happened, under the recap's chips. A 52 pt tile shows a pin,
/// the place's name and time; tapping opens it in Apple Maps. Nothing shows when the place is unknown.
struct RecapPlaceRow: View {
    let place: PlaceStore.ConversationPlace
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button { openURL(mapsURL) } label: {
            HStack(spacing: RecapSpacing.medium) {
                Map(initialPosition: .camera(MapCamera(centerCoordinate: coordinate, distance: 600)), interactionModes: []) {
                    // CTX2: the app tint, ringed in white so it reads on a light or dark map. Small and centred,
                    // clear of MapKit's Legal label at the tile's bottom edge, which must stay visible.
                    Annotation("", coordinate: coordinate, anchor: .center) {
                        Circle().fill(.tint).frame(width: 14, height: 14)
                            .overlay(Circle().strokeBorder(.white, lineWidth: 2.5).padding(-2.5))
                            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                    }
                    .annotationTitles(.hidden)
                }
                .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
                .mapControlVisibility(.hidden)
                .allowsHitTesting(false)
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.body.weight(.medium)).foregroundStyle(Color.primary)
                    Text(detail).font(.footnote).foregroundStyle(.recapQuiet)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .padding(.trailing, RecapSpacing.small)
            }
            .padding(RecapSpacing.small)
            .background(Color(uiColor: .recapSecondaryBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(time)")
        .accessibilityHint("Opens in Maps")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("recap.place")
    }

    private var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude) }
    private var name: String { place.name ?? "Unnamed place" }
    private var time: String { DayPlacesFormat.time(start: place.start, end: place.end) }
    private var detail: String { [time, "Open in Maps"].filter { !$0.isEmpty }.joined(separator: " · ") }
    /// Apple Maps only: the owner's tap sends this one spot to Apple, never to Claude (R36).
    private var mapsURL: URL {
        var components = URLComponents(string: "https://maps.apple.com/")!
        components.queryItems = [URLQueryItem(name: "ll", value: "\(place.latitude),\(place.longitude)"), URLQueryItem(name: "q", value: name)]
        return components.url ?? URL(string: "https://maps.apple.com/")!
    }
}
