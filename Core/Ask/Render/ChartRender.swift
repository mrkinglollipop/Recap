import SwiftUI
import UIKit

/// A chart spec to PNG (`ImageRenderer` at scale 3) or PDF (`ImageRenderer.render` into a PDF `CGContext`,
/// one page the view's size, so text and shapes stay vector). Both run on the main actor.
enum ChartRender {
    static let scale: CGFloat = 3

    @MainActor static func render(title: String, spec: ChartSpec, format: MadeFormat) throws -> Data {
        let renderer = ImageRenderer(content: MadeChartView(title: title, spec: spec))
        renderer.proposedSize = ProposedViewSize(MadeChartView.size)
        switch format {
        case .png:
            renderer.scale = scale
            guard let image = renderer.uiImage, let data = image.pngData() else { throw MadeFileError.couldNotMake }
            return data
        case .pdf:
            let output = NSMutableData()
            var wrote = false
            renderer.render { size, draw in
                guard let consumer = CGDataConsumer(data: output as CFMutableData) else { return }
                var box = CGRect(origin: .zero, size: size)
                let info = [kCGPDFContextTitle: title, kCGPDFContextCreator: "Recap"] as CFDictionary
                guard let context = CGContext(consumer: consumer, mediaBox: &box, info) else { return }
                context.beginPDFPage(nil)
                draw(context)
                context.endPDFPage()
                context.closePDF()
                wrote = true
            }
            guard wrote, output.length > 0 else { throw MadeFileError.couldNotMake }
            return output as Data
        default:
            throw MadeFileError.formatNotOffered
        }
    }
}
