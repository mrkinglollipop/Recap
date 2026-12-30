import SwiftUI

/// Theme-aware preview; exports use the stable light canvas for printing and sharing.
struct AskDiagramPreview: View {
    let file: AskStore.MadeItem
    @ObservedObject var model: AskCoordinator
    @Environment(\.colorScheme) private var scheme
    @State private var image: UIImage?
    @State private var failed = false
    @State private var export: URL?
    @State private var exporting = false
    @State private var exportFailed = false

    var body: some View {
        VStack(spacing: 12) {
            if let image {
                DiagramZoom(image: image).accessibilityElement().accessibilityLabel(file.title).accessibilityIdentifier("ask.diagram.canvas")
            } else if failed {
                ContentUnavailableView("Couldn't Draw This Diagram", systemImage: "point.3.connected.trianglepath.dotted", description: Text("The Mermaid source is kept. You can export it below."))
            } else {
                ProgressView("Drawing Diagram").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text("Pinch to zoom").font(.caption).foregroundStyle(.recapQuiet)
                Spacer()
                Menu {
                    ForEach([MadeFormat.png, .pdf, .mmd], id: \.rawValue) { format in
                        Button("Export " + (format == .mmd ? "Mermaid" : format.rawValue.uppercased())) {
                            Task { await prepareExport(format) }
                        }
                    }
                } label: { Label("Export", systemImage: "square.and.arrow.up").frame(minHeight: 44) }
                    .disabled(exporting)
                if let export { ShareLink(item: export) { Label("Share File", systemImage: "square.and.arrow.up").frame(minHeight: 44) } }
            }.padding(.horizontal, 20)
        }
        .alert("Could Not Export Diagram", isPresented: $exportFailed) {
            Button("OK", role: .cancel) {}
        }
        .task(id: file.uid + file.spec + String(scheme == .dark)) {
            image = nil; failed = false
            do {
                guard case .diagram(let spec) = try MadeSpec.decode(kind: file.kind, spec: file.spec, specVersion: file.specVersion) else { throw MadeFileError.badSpec }
                let data: Data
                if scheme == .light, let files = model.madeFiles {
                    data = try Data(contentsOf: await files.file(uid: file.uid, format: .png))
                } else {
                    data = try await MermaidRenderer().render(spec.text, format: .png, dark: scheme == .dark)
                }
                try Task.checkCancellation()
                image = UIImage(data: data); failed = image == nil
            } catch is CancellationError {} catch { failed = true }
        }
    }

    private func prepareExport(_ format: MadeFormat) async {
        exporting = true; defer { exporting = false }
        do { export = try await model.madeFiles?.file(uid: file.uid, format: format) }
        catch { exportFailed = true }
    }
}

/// Fits the whole diagram initially, retaining native pixels for a pinch into individual labels.
struct DiagramZoom: UIViewRepresentable {
    let image: UIImage
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> Canvas {
        let view = Canvas()
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: Canvas, context: Context) {
        guard view.picture.image !== image else { return }
        view.picture.image = image; view.needsFit = true; view.setNeedsLayout()
    }
    final class Coordinator: NSObject, UIScrollViewDelegate {
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { (scrollView as? Canvas)?.picture }
    }
    final class Canvas: UIScrollView {
        let picture = UIImageView()
        var needsFit = true
        private var fittedSize = CGSize.zero
        override init(frame: CGRect) {
            super.init(frame: frame)
            addSubview(picture)
            maximumZoomScale = 6
            backgroundColor = .clear
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let image = picture.image, bounds.width > 0, bounds.height > 0,
                  needsFit || fittedSize != bounds.size else { return }
            fittedSize = bounds.size; needsFit = false
            minimumZoomScale = 0.01; zoomScale = 1
            picture.frame = CGRect(origin: .zero, size: image.size)
            contentSize = image.size
            let fit = min(bounds.width / image.size.width, bounds.height / image.size.height, 1)
            minimumZoomScale = fit; maximumZoomScale = max(6, fit * 6); zoomScale = fit
        }
    }
}
