import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// CTXI2: the photos taken during a conversation, one row with no heading under the place card (or under the gist
/// when there's no place). Square tiles with the map tile's 12 pt continuous corners: 72 pt folded, the map tile's
/// size, and 96 pt unfolded. The row scrolls sideways and snaps to tiles. At most 12 tiles; with more, the last one
/// reads "+N" and opens the full set. Tap opens the full-screen viewer; long press offers Share and Hide from recap.
/// Nothing shows with no photos or with access off (the caller passes none).
struct RecapPhotoStrip: View {
    /// `localIdentifier`s, in the order they were taken.
    let photos: [String]
    /// The tile side; nil picks 72 pt on a phone-width column and 96 pt on a wider one (the unfolded Duo,
    /// sidebar showing or not: about 480 pt of row there, under 410 pt folded).
    var tile: CGFloat? = nil
    /// Nil until the conversation has a recap to keep the choice on: no Hide from Recap until then.
    let hide: ((String) -> Void)?
    var source: PhotosSource = .shared
    @State private var viewer: RecapPhotoViewer.Item?
    @State private var wide = false

    var body: some View {
        let layout = PhotoMatcher.strip(count: photos.count)
        let tile: CGFloat = self.tile ?? (wide ? 96 : 72)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: RecapSpacing.small) {
                ForEach(Array(photos.prefix(layout.shown).enumerated()), id: \.element) { index, id in
                    Button { viewer = .init(start: index) } label: {
                        RecapPhotoTile(id: id, side: tile, source: source)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Photo \(index + 1) of \(photos.count)")
                    .accessibilityHint("Opens the photo")
                    .contextMenu { menu(id) }
                    .accessibilityActions { menu(id) }
                }
                if layout.more > 0 {
                    let id = photos[layout.shown]
                    Button { viewer = .init(start: layout.shown) } label: {
                        RecapPhotoTile(id: id, side: tile, source: source)
                            .overlay {
                                // As Photos does it: the photo dimmed, the count in white over it.
                                ZStack {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.black.opacity(0.45))
                                    Text("+\(layout.more)").font(.title3.weight(.semibold)).foregroundStyle(.white)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(layout.more) more photos")
                    .accessibilityHint("Opens all the photos")
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        // Tiles run on to the leading screen edge while scrolling, as Apple's rows do. The trailing side stays
        // clipped at the margin, so tiles never show under the floating back, share and ⋯ buttons.
        .scrollClipDisabled()
        .mask { Rectangle().padding(.leading, -1000) }
        .onGeometryChange(for: Bool.self, of: { $0.size.width >= 440 }) { wide = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Photos, \(photos.count)")
        .accessibilityIdentifier("recap.photos")
        .fullScreenCover(item: $viewer) { item in
            RecapPhotoViewer(photos: photos, start: item.start, source: source)
        }
    }

    @ViewBuilder private func menu(_ id: String) -> some View {
        ShareLink(item: RecapSharedPhoto(id: id), preview: SharePreview("Photo")) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        if let hide {
            Button(role: .destructive) { hide(id) } label: {
                Label("Hide from Recap", systemImage: "eye.slash")
            }
        }
    }
}

/// One square thumbnail, from memory only.
struct RecapPhotoTile: View {
    let id: String
    let side: CGFloat
    let source: PhotosSource
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(uiColor: .recapSecondaryBackground)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: id) { image = await source.thumbnail(for: id, side: side, scale: displayScale) }
    }
}

/// A photo for the share sheet: the JPEG is made when the owner shares, never stored.
struct RecapSharedPhoto: Transferable {
    let id: String
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .jpeg) { photo in
            guard let data = await PhotosSource.shared.jpeg(for: photo.id, longEdge: 4096) else { throw CocoaError(.fileReadNoSuchFile) }
            return data
        }
    }
}

/// CTXI2: the full-screen viewer, as Photos does it: page sideways, pinch or double-tap to zoom, swipe down to close.
/// Done and the count at the top, Share at the bottom.
struct RecapPhotoViewer: View {
    struct Item: Identifiable { let start: Int; var id: Int { start } }
    let photos: [String]
    let source: PhotosSource
    @State private var index: Int
    @State private var zoomed = false
    @State private var pull: CGFloat = 0
    @Environment(\.dismiss) private var dismiss

    init(photos: [String], start: Int, source: PhotosSource = .shared) {
        self.photos = photos; self.source = source
        _index = State(initialValue: min(max(0, start), max(0, photos.count - 1)))
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $index) {
                ForEach(Array(photos.enumerated()), id: \.element) { position, id in
                    RecapZoomablePhoto(id: id, source: source, zoomed: position == index ? $zoomed : .constant(false))
                        .tag(position)
                        .accessibilityLabel("Photo \(position + 1) of \(photos.count)")
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .offset(y: pull)
            .simultaneousGesture(zoomed ? nil : DragGesture(minimumDistance: 20)
                .onChanged { value in
                    guard value.translation.height > 0, value.translation.height > abs(value.translation.width) else { return }
                    pull = value.translation.height
                }
                .onEnded { value in
                    if value.translation.height > 120, value.translation.height > abs(value.translation.width) { dismiss() }
                    else { withAnimation(.snappy) { pull = 0 } }
                })
            .background(Color(uiColor: .recapBackground).opacity(1 - min(0.6, pull / 400)))
            // Full width and height, so the photo centers on the screen, not in the space left of any inset.
            .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
            .onChange(of: index) { _, _ in zoomed = false }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Centered between Done and Share, as Photos shows it.
                ToolbarItem(placement: .principal) {
                    if !photos.isEmpty { Text("\(index + 1) of \(photos.count)").font(.headline).monospacedDigit() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done", systemImage: "xmark", role: .close) { dismiss() }.accessibilityIdentifier("recap.photos.done")
                }
                if photos.indices.contains(index) {
                    // Share at the bottom, as Photos has it, so the count stays centered on the screen.
                    ToolbarItem(placement: .bottomBar) {
                        ShareLink(item: RecapSharedPhoto(id: photos[index]), preview: SharePreview("Photo")) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
    }
}

/// One page of the viewer: fits the screen, pinch or double-tap to zoom, drag to look around while zoomed.
struct RecapZoomablePhoto: View {
    let id: String
    let source: PhotosSource
    @Binding var zoomed: Bool
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var settledScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var settledOffset: CGSize = .zero

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                } else {
                    ProgressView()
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .gesture(MagnifyGesture()
                .onChanged { value in scale = min(5, max(1, settledScale * value.magnification)) }
                .onEnded { _ in settle() })
            .simultaneousGesture(scale > 1 ? DragGesture()
                .onChanged { value in
                    offset = CGSize(width: settledOffset.width + value.translation.width, height: settledOffset.height + value.translation.height)
                }
                .onEnded { _ in settledOffset = offset } : nil)
            .onTapGesture(count: 2) {
                let change = { if scale > 1 { reset() } else { scale = 2.5; settledScale = 2.5; zoomed = true } }
                if reduceMotion { change() } else { withAnimation(.snappy) { change() } }
            }
            .task(id: id) {
                let size = CGSize(width: proxy.size.width * displayScale, height: proxy.size.height * displayScale)
                image = await source.display(for: id, size: size)
            }
        }
        .onChange(of: zoomed) { _, value in if !value, scale != 1 { reset() } }
    }

    private func settle() {
        settledScale = scale
        if scale <= 1 { reset() } else { zoomed = true }
    }
    private func reset() {
        scale = 1; settledScale = 1; offset = .zero; settledOffset = .zero; zoomed = false
    }
}
