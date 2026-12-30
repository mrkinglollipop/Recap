import SwiftUI

/// Recap's AI mark: three sound bars turning into three lines of text, drawn on a 24-point grid.
/// The `recap.mark` asset uses the same geometry where a symbol is needed, such as a titled bar item.
struct RecapAIMarkShape: Shape {
    /// The strokes to draw, in the `recap.mark` symbol's layer order: bars 0–2 left to right, then lines 3–5 top to
    /// bottom. Drawing one layer at a time lets a view fade them in turn, as the symbol's Variable Color does.
    var layers: ClosedRange<Int> = 0...5
    /// The unlit form (`recap.mark.unlit`): the bars drop to stubs on the centre line, a flatline; the lines stay.
    var flat = false
    static let bars: [(x: CGFloat, top: CGFloat, bottom: CGFloat)] = [(3.6, 10.2, 13.8), (7, 7.2, 16.8), (10.4, 9.4, 14.6)]
    static let lines: [(y: CGFloat, end: CGFloat)] = [(8.6, 20.4), (12, 20.4), (15.4, 17.8)]
    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 24
        let origin = CGPoint(x: rect.midX - 12 * unit, y: rect.midY - 12 * unit)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * unit, y: origin.y + y * unit) }
        var path = Path()
        for (index, bar) in Self.bars.enumerated() where layers.contains(index) {
            path.move(to: point(bar.x, flat ? 11.5 : bar.top))
            path.addLine(to: point(bar.x, flat ? 12.5 : bar.bottom))
        }
        for (index, line) in Self.lines.enumerated() where layers.contains(index + 3) {
            path.move(to: point(14.2, line.y))
            path.addLine(to: point(line.end, line.y))
        }
        return path
    }
}

/// The mark at a glyph size, stroked in the current foreground style.
struct RecapAIMark: View {
    var size: CGFloat = 18
    var body: some View {
        RecapAIMarkShape()
            .stroke(style: StrokeStyle(lineWidth: max(1, size / 24 * 2), lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
