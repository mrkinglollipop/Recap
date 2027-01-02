import SwiftUI

/// Shared visual vocabulary for the approved app overhaul (R176).
enum RecapSpacing {
    static let xSmall: CGFloat = 4
    static let small: CGFloat = 8
    static let medium: CGFloat = 12
    static let large: CGFloat = 16
    static let section: CGFloat = 24
    /// The reading pages' side margin (the day page and the recap) and the day page's gap between sections.
    static let page: CGFloat = 20
    static let pageSection: CGFloat = 32
    /// A section's header to its first item.
    static let headerToContent: CGFloat = 10
}

enum RecapStyle {
    static let cornerRadius: CGFloat = 22
    static let minimumTapTarget: CGFloat = 44
    static let chipHeight: CGFloat = 30
    static let speakerDot: CGFloat = 8
    static let avatarOpacity: Double = 0.22
}

enum RecapSurface {
    case plain, grouped

    var color: Color {
        Color(uiColor: self == .grouped ? .recapGroupedCard : .recapSecondaryBackground)
    }
}

/// A label, so a caller can make the whole card a Button or NavigationLink.
struct RecapCard<Content: View>: View {
    let meta: String
    let title: String
    let gist: String
    var isBookmarked = false
    var isSelected = false
    var surface: RecapSurface = .plain
    /// CTX1 (MRGM1): why queued transcription can't run now, shown under the gist.
    var note: String? = nil
    var noteSymbol = "clock"

    private let content: Content

    init(meta: String, title: String, gist: String, isBookmarked: Bool = false,
         isSelected: Bool = false, surface: RecapSurface = .plain, note: String? = nil, noteSymbol: String = "clock",
         @ViewBuilder content: () -> Content) {
        self.meta = meta; self.title = title; self.gist = gist
        self.isBookmarked = isBookmarked; self.isSelected = isSelected
        self.surface = surface; self.note = note; self.noteSymbol = noteSymbol; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
            header
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, RecapSpacing.large)
        .padding(.vertical, RecapSpacing.medium)
        .background {
            if isSelected { RoundedRectangle(cornerRadius: RecapStyle.cornerRadius).fill(.selection) }
            else { RoundedRectangle(cornerRadius: RecapStyle.cornerRadius).fill(surface.color) }
        }
        .contentShape(.rect(cornerRadius: RecapStyle.cornerRadius))
        .accessibilityElement(children: Content.self == EmptyView.self ? .combine : .contain)
    }

    /// D4: title first, as in the list (you scan subjects, not times), then time and length; the bookmark is orange as there.
    private var header: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
            Text(title).font(.headline).foregroundStyle(.primary).lineLimit(2)
            HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.xSmall) {
                Text(meta).foregroundStyle(.recapQuiet).monospacedDigit()
                if isBookmarked {
                    Image(systemName: "bookmark.fill")
                        .foregroundStyle(Color.orange)
                        .accessibilityLabel("Bookmarked")
                }
            }.font(.subheadline)
            if !gist.isEmpty { Text(gist).font(.subheadline).foregroundStyle(.recapQuiet).lineLimit(2) }
            if let note {
                Label {
                    if note.hasPrefix("Draft recap · ") {
                        (Text("Draft recap").fontWeight(.semibold).foregroundStyle(Color.primary) + Text(" · " + String(note.dropFirst("Draft recap · ".count))))
                    } else { Text(note) }
                } icon: { Image(systemName: noteSymbol) }.labelStyle(DraftNoteLabelStyle()).font(.caption).foregroundStyle(.recapQuiet)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("transcription.blocked")
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension RecapCard where Content == EmptyView {
    init(meta: String, title: String, gist: String, isBookmarked: Bool = false,
         isSelected: Bool = false, surface: RecapSurface = .plain, note: String? = nil, noteSymbol: String = "clock") {
        self.init(meta: meta, title: title, gist: gist, isBookmarked: isBookmarked,
                  isSelected: isSelected, surface: surface, note: note, noteSymbol: noteSymbol) { EmptyView() }
    }
}

/// A capsule label. Wrap it in a Button for a filter, person, collection or source.
/// The transparent outer height preserves the 44-point target around the compact fill.
struct Chip: View {
    let title: String
    var systemImage: String? = nil
    var speakerColor: Color? = nil
    var isSelected = false

    init(_ title: String, systemImage: String? = nil, speakerColor: Color? = nil, isSelected: Bool = false) {
        self.title = title
        self.systemImage = systemImage
        self.speakerColor = speakerColor
        self.isSelected = isSelected
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            if let speakerColor {
                Circle().fill(speakerColor)
                    .frame(width: RecapStyle.speakerDot, height: RecapStyle.speakerDot)
                    .accessibilityHidden(true)
            } else if let systemImage {
                Image(systemName: systemImage)
            }
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(isSelected ? Color.accentColor : .primary)
        .padding(.horizontal, RecapSpacing.medium)
        .padding(.vertical, RecapSpacing.xSmall)
        .frame(minHeight: RecapStyle.chipHeight)
        .background {
            if isSelected { Capsule().fill(Color.accentColor.opacity(0.12)) }
            else { Capsule().fill(.fill.tertiary) }
        }
        .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget)
        .contentShape(.rect)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The one "hear this moment" control, on the day page and the recap alike (home refinement 1.9): a tinted capsule with
/// the play symbol and the moment's clock time where it has one, the symbol alone where it does not. The 44 pt target
/// surrounds the 28 pt capsule; in a row aligned `.top` the capsule sits on the first line of the text beside it.
/// The containing row owns playback and its Button.
struct TimeChip: View {
    let time: String?
    var playing = false
    /// The first line of the text the chip sits beside (callout and body are about 21 pt at the default size).
    @ScaledMetric(relativeTo: .callout) private var firstLine: CGFloat = 21

    init(_ time: String? = nil, playing: Bool = false) { self.time = time; self.playing = playing }

    var body: some View {
        HStack(spacing: RecapSpacing.xSmall) {
            Image(systemName: playing ? "pause.fill" : "play.fill").font(.caption2.weight(.bold))
            if let time { Text(time).monospacedDigit().lineLimit(1) }
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, time == nil ? 0 : 10)
        .frame(minWidth: 36, minHeight: 28)
        .background(.fill.tertiary, in: .capsule)
        .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget)
        .contentShape(.rect)
        .fixedSize()
        .alignmentGuide(.top) { $0.height > firstLine ? ($0.height - firstLine) / 2 : 0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.label(time: time, playing: playing))
    }

    /// What VoiceOver reads: what the chip does, and when the moment was said where that is known.
    static func label(time: String?, playing: Bool) -> String {
        if playing { return time.map { "Pause, \($0)" } ?? "Pause" }
        return time.map { "Play at \($0)" } ?? "Play"
    }
}

/// The one section label (home refinement 1.6): 12 pt bold, uppercase, 0.6 pt tracking, primary. VoiceOver reads the
/// title as written, as a header.
struct RecapSectionLabel: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title.uppercased()).font(.caption.bold()).tracking(0.6).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(title).accessibilityAddTraits(.isHeader)
    }
}

/// A section's header: the label, an optional count trailing in footnote grey, then optional trailing content.
struct RecapSectionHeader<Trailing: View>: View {
    let title: String
    var count: Int?
    let trailing: Trailing

    init(_ title: String, count: Int? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title; self.count = count; self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
            RecapSectionLabel(title)
            Spacer(minLength: 0)
            if let count {
                Text("\(count)").font(.footnote).monospacedDigit().foregroundStyle(.recapQuiet).accessibilityHidden(true)
            }
            trailing
        }
    }
}

extension RecapSectionHeader where Trailing == EmptyView {
    init(_ title: String, count: Int? = nil) { self.init(title, count: count) { EmptyView() } }
}

/// "Show all 5": expands a capped section in place (home refinement D5). A full-width 44 pt row in the tint.
struct RecapShowAllButton: View {
    let title: String
    var section: String? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.callout)
                .frame(maxWidth: .infinity, minHeight: RecapStyle.minimumTapTarget, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain).foregroundStyle(.tint)
        .accessibilityLabel(section.map { "\(title) in \($0)" } ?? title)
    }
}

struct ClipPlayButton: View {
    var isPlaying = false
    var large = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(large ? .title2 : .body)
                // Grow the symbol with type without crowding the fixed 44-point circle at AX5.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(Color.accentColor)
                .frame(width: large ? 60 : RecapStyle.minimumTapTarget, height: large ? 60 : RecapStyle.minimumTapTarget)
                .background(.fill.tertiary, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause Clip" : "Play Clip")
    }
}

/// Presentation only: the caller cancels the task and retains completed work (R150).
struct LongTaskRow: View {
    let title: String
    let progress: Double
    var total: Double = 1
    let detail: String
    let timeRemaining: String
    var surface: RecapSurface = .plain
    var cancel: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: RecapSpacing.small) {
            ProgressView(value: progress, total: total) {
                header
            } currentValueLabel: {
                VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                    Text(detail)
                    Text(timeRemaining).monospacedDigit()
                }
                .font(.footnote).foregroundStyle(.recapQuiet)
                .fixedSize(horizontal: false, vertical: true)
            }
            .progressViewStyle(LongTaskProgressStyle())
        }
        .padding(.horizontal, RecapSpacing.large)
        .padding(.vertical, RecapSpacing.medium)
        .background(surface.color, in: .rect(cornerRadius: RecapStyle.cornerRadius))
    }

    @ViewBuilder private var header: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: RecapSpacing.xSmall) {
                taskTitle
                cancelButton
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
                taskTitle
                Spacer(minLength: 0)
                cancelButton
            }
        }
    }

    private var taskTitle: some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var cancelButton: some View {
        if let cancel { Button("Cancel", action: cancel)
            .font(.subheadline)
            .frame(minWidth: RecapStyle.minimumTapTarget, minHeight: RecapStyle.minimumTapTarget)
            .contentShape(.rect)
            .buttonStyle(.plain).foregroundStyle(Color.accentColor)
        }
    }

    /// Explicitly draws both labels; the system linear style can omit currentValueLabel on iOS.
    private struct LongTaskProgressStyle: ProgressViewStyle {
        func makeBody(configuration: Configuration) -> some View {
            VStack(alignment: .leading, spacing: RecapSpacing.small) {
                configuration.label
                ProgressView(value: configuration.fractionCompleted).progressViewStyle(.linear)
                    .accessibilityLabel("Progress")
                configuration.currentValueLabel
            }
        }
    }
}

/// Stable across launches and independent of list order. Database person IDs start at 1.
/// Avoid Swift's randomized Hasher: inserting or reordering people must not change their colour.
func speakerColor(personID: Int64?, isMe: Bool = false) -> Color {
    if isMe { return .blue }
    guard let personID else { return .gray }
    let colors: [Color] = [.orange, .green, .purple, .pink, .teal, .indigo, .brown]
    let index = ((personID % 7) + 6) % 7
    return colors[Int(index)]
}

private struct DraftNoteLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RecapSpacing.small) {
            configuration.icon.accessibilityHidden(true)
            configuration.title
        }
    }
}
