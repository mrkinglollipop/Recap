import SwiftUI

/// VF1: a quiet outline fills from the feet up in the text colour as the phone identifies voices.
/// Drawn like `RecapAIMarkShape` on a 16-point grid, without a stock symbol or asset.
struct VoicePersonShape: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 16
        let origin = CGPoint(x: rect.midX - 8 * unit, y: rect.midY - 8 * unit)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * unit, y: origin.y + y * unit) }
        var path = Path()
        // Head: a circle of radius 2.6 at (8, 4.6).
        path.addEllipse(in: CGRect(x: origin.x + 5.4 * unit, y: origin.y + 2 * unit, width: 5.2 * unit, height: 5.2 * unit))
        // Shoulders: M2.6 14.6 c0-3.2 2.4-5.2 5.4-5.2 s5.4 2 5.4 5.2 z
        path.move(to: point(2.6, 14.6))
        path.addCurve(to: point(8, 9.4), control1: point(2.6, 11.4), control2: point(5, 9.4))
        path.addCurve(to: point(13.4, 14.6), control1: point(11, 9.4), control2: point(13.4, 11.4))
        path.closeSubpath()
        return path
    }
    /// The person's top and bottom on the grid, so a fill of n of m covers that share of the figure itself.
    static let top: CGFloat = 2
    static let bottom: CGFloat = 14.6
}

/// The glyph at a glyph size. `fraction` 0 is the empty outline, 1 the full figure.
struct VoiceGlyph: View {
    let fraction: Double
    var size: CGFloat = 13
    var selected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var filledHeight: CGFloat {
        let share = CGFloat(min(1, max(0, fraction)))
        guard share > 0 else { return 0 }
        let unit = size / 16
        return (16 - VoicePersonShape.bottom + (VoicePersonShape.bottom - VoicePersonShape.top) * share) * unit
    }
    var body: some View {
        ZStack {
            VoicePersonShape().fill(Color.primary)
                .mask(alignment: .bottom) { Rectangle().frame(height: filledHeight) }
            VoicePersonShape().stroke(Color.recapQuiet,
                                      style: StrokeStyle(lineWidth: max(1, size / 16 * 1.3), lineJoin: .round))
        }
        .frame(width: size, height: size)
        // Reduce Motion: each step swaps at once, with no rising fill.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.6), value: fraction)
        .accessibilityHidden(true)
    }
}

/// The glyph with its state, wherever it sits. While the phone works out who spoke it shows that state; when it is
/// done the glyph holds full for about two seconds and fades out (with Reduce Motion it just goes), and the names in
/// the recap are the result. `words` adds the plain status beside it ("Identifying voices · 1 of 2").
struct VoiceProgressMark: View {
    let status: VoiceFill.Status?
    var words = false
    var size: CGFloat = 13
    var selected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var finishing = false
    var body: some View {
        Group {
            if let status {
                HStack(spacing: 4) {
                    VoiceGlyph(fraction: VoiceFill.fill(status), size: size, selected: selected)
                    if words { Text(VoiceFill.statusText(status)) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(VoiceFill.accessibilityLabel(status))
                .accessibilityHint(VoiceFill.accessibilityHint)
                .accessibilityIdentifier("recap.voices")
            } else if finishing {
                HStack(spacing: 4) {
                    VoiceGlyph(fraction: 1, size: size, selected: selected)
                    if words { Text("Voices identified") }
                }
                .transition(.opacity)
                .accessibilityHidden(true)
            }
        }
        .onChange(of: status) { old, new in
            guard old != nil, new == nil, !reduceMotion else { return }
            finishing = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                withAnimation(.easeOut(duration: 0.4)) { finishing = false }
            }
        }
    }
}
