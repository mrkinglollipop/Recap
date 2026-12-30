import SwiftUI

/// REL1: a few public things the recap names, under the write-up, in the place card's style (MAP1).
/// Touch and hold for Open, Copy Link, Share and Not Relevant. Nothing shows when there are none.
/// Home refinement: low urgency, so with `cap` only the first links show, then "N more" in place.
struct RecapRelatedSection: View {
    let links: [RelatedLinks.Link]
    var cap: Int? = nil
    let open: (RelatedLinks.Link) -> Void
    let dismiss: (RelatedLinks.Link) -> Void
    @State private var expanded = false

    var body: some View {
        let shown = cap.map { DaySectionCap.shown(links.count, cap: $0, expanded: expanded) } ?? links.count
        VStack(alignment: .leading, spacing: RecapSpacing.headerToContent) {
            RecapSectionHeader("Related", count: links.count > 1 ? links.count : nil)
            RecapLinkGroup(links: Array(links.prefix(shown)), showsWhy: { _ in true }, open: open, dismiss: dismiss,
                           more: shown < links.count ? links.count - shown : nil) { withAnimation(.snappy) { expanded = true } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("recap.related")
    }
}

/// CTX2: the links that explain one point, right under it. The same rows and surface as Related, so the
/// two read as one design; a second link for the point shares the card. The title and site, plus the
/// model's one line of why when it said that line is worth reading here.
struct RecapInlineLinks: View {
    let links: [RelatedLinks.Link]
    let open: (RelatedLinks.Link) -> Void
    let dismiss: (RelatedLinks.Link) -> Void

    var body: some View {
        RecapLinkGroup(links: links, showsWhy: { $0.detail }, open: open, dismiss: dismiss)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("recap.inlineLinks")
    }
}

/// Rows on one rounded surface, divided between rows; with `more`, a last row shows the rest.
private struct RecapLinkGroup: View {
    let links: [RelatedLinks.Link]
    let showsWhy: (RelatedLinks.Link) -> Bool
    let open: (RelatedLinks.Link) -> Void
    let dismiss: (RelatedLinks.Link) -> Void
    var more: Int? = nil
    var showMore: () -> Void = {}
    @Environment(\.dynamicTypeSize) private var typeSize
    private var dividerInset: CGFloat { typeSize.isAccessibilitySize ? RecapSpacing.large : RecapSpacing.large + 40 + RecapSpacing.medium }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(links.enumerated()), id: \.element.id) { index, link in
                if index > 0 { Divider().padding(.leading, dividerInset) }
                RecapLinkRow(link: link, showsWhy: showsWhy(link)) { open(link) }
                    .contextMenu {
                        Button { open(link) } label: { Label(link.kind == .place ? "Open in Maps" : "Open", systemImage: link.kind == .place ? "map" : "safari") }
                        Button { UIPasteboard.general.url = link.url } label: { Label("Copy Link", systemImage: "doc.on.doc") }
                        ShareLink(item: link.url) { Label("Share", systemImage: "square.and.arrow.up") }
                        Divider()
                        Button { dismiss(link) } label: { Label("Not Relevant", systemImage: "eye.slash") }
                    }
                    .accessibilityAction(named: "Not Relevant") { dismiss(link) }
            }
            if let more {
                Divider().padding(.leading, dividerInset)
                RecapShowAllButton(title: more == 1 ? "1 more" : "\(more) more", section: "Related", action: showMore)
                    .padding(.horizontal, RecapSpacing.large)
            }
        }
        // The recap page is systemBackground, so the grouped colour would vanish in Light.
        .background(Color(uiColor: .recapSecondaryBackground), in: RoundedRectangle(cornerRadius: RecapStyle.cornerRadius, style: .continuous))
    }
}

private struct RecapLinkRow: View {
    let link: RelatedLinks.Link
    let showsWhy: Bool
    let action: () -> Void
    /// At accessibility sizes the tile gives its width to the words, which wrap in full.
    @Environment(\.dynamicTypeSize) private var typeSize
    private var large: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        Button(action: action) {
            HStack(spacing: RecapSpacing.medium) {
                if !large {
                    icon.frame(width: 40, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)
                }
                // Audit 2.11: the site on its own small line above the title, and the why under it, so neither is cut.
                VStack(alignment: .leading, spacing: 1) {
                    Text(link.site).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(link.title).font(.callout.weight(.semibold)).foregroundStyle(.primary).lineLimit(large ? nil : 2)
                    if showsWhy, !link.why.isEmpty {
                        Text(link.why).font(.footnote).foregroundStyle(.secondary).lineLimit(large ? nil : 2)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.leading, RecapSpacing.large).padding(.trailing, RecapSpacing.medium).padding(.vertical, 10)
            .frame(minHeight: RecapStyle.minimumTapTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(showsWhy ? "\(link.title), \(link.why)" : link.title)
        .accessibilityHint(link.kind == .place ? "Opens in Maps" : "Opens \(link.site)")
        .accessibilityAddTraits(.isLink)
    }

    /// B13: a symbol for what the link is, not a letter from its site (which put the wrong letter on a github.com link).
    private var icon: some View {
        ZStack {
            Color(uiColor: .tertiarySystemFill)
            Image(systemName: link.kind == .place ? "mappin.and.ellipse" : "link")
                .font(.body.weight(.medium)).foregroundStyle(.secondary)
        }
    }
}
