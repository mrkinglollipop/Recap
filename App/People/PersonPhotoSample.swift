#if DEBUG
import UIKit

/// PPH1 screen tour: stand-in photos (a soft gradient with a symbol), so the tour shows how a photo sits in a face.
/// No real person's picture is ever bundled.
enum PersonPhotoSample {
    static func jpeg(hue: CGFloat, symbol: String) -> Data {
        let side = PersonPhotoLibrary.pixels
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            let colors = [UIColor(hue: hue, saturation: 0.45, brightness: 0.95, alpha: 1).cgColor,
                          UIColor(hue: hue + 0.08, saturation: 0.7, brightness: 0.65, alpha: 1).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: side, y: side), options: [])
            }
            let configuration = UIImage.SymbolConfiguration(pointSize: side * 0.42, weight: .regular)
            if let glyph = UIImage(systemName: symbol, withConfiguration: configuration)?.withTintColor(.white.withAlphaComponent(0.9), renderingMode: .alwaysOriginal) {
                let size = glyph.size
                glyph.draw(in: CGRect(x: (side - size.width) / 2, y: side - size.height * 0.92, width: size.width, height: size.height))
            }
        }
        return image.jpegData(compressionQuality: 0.82) ?? Data()
    }

    /// The sample day's bubbles (`DaySample.people`): Nora, Biscuit and Maya have photos; the rest keep initials.
    static var day: [Int64: Data] {
        [1: jpeg(hue: 0.58, symbol: "person.fill"), 3: jpeg(hue: 0.08, symbol: "dog.fill"), 5: jpeg(hue: 0.83, symbol: "person.fill")]
    }
}
#endif
