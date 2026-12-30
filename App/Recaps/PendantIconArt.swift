import SwiftUI

// Pure model and drawing for the pendant icon: no capture session, no UIKit, so
// scripts/pendant-icon-render.swift renders the same code on the Mac for the
// contact sheet and GIFs in docs/design/pendant-icon/v2/.

/// The light's colour. Blue and green follow stock firmware; grey, amber and violet are app signals.
enum PendantLamp: Equatable {
    case off, blue, green, charging, gray, amber, violet
}

struct PendantIconState: Equatable {
    enum Status: String, CaseIterable {
        case recording, paused, connecting, disconnected, charging, charged
        case lowBattery = "low battery"
        case updating, error, connected
    }
    enum Motion: Equatable { case steady, breathe, alternate, sweep }
    typealias Light = PendantLamp

    var status: Status
    /// Confirmed LED1 device ratio (0...100) while Dim while recording is on. Nil is normal brightness.
    var dimRatio: UInt8? = nil
    var connected: Bool = false

    init(status: Status, dimRatio: UInt8? = nil, connected: Bool = false) {
        self.status = status; self.dimRatio = dimRatio; self.connected = connected
    }

    var accessibilityLabel: String {
        switch status {
        case .error: return "Pendant, needs attention"
        default: return "Pendant, \(status.rawValue)"
        }
    }

    var light: Light {
        switch status {
        case .recording, .connected: return .blue
        case .paused: return .off
        case .connecting: return .blue
        case .disconnected: return .off
        case .charging: return .charging
        case .charged: return .green
        case .lowBattery: return .amber
        case .updating: return .violet
        case .error: return .gray
        }
    }
    var motion: Motion {
        switch status {
        case .recording: return .breathe
        case .charging: return .alternate
        case .connecting, .updating: return .sweep
        default: return .steady
        }
    }
    var animates: Bool { motion != .steady }
    /// Perceived LED level for the PWM ratio: 50 (normal) and above is full, 10 (dim) about 45%.
    var brightness: Double {
        guard let dimRatio else { return 1 }
        return min(1, (Double(min(dimRatio, 100)) / 50).squareRoot())
    }

    /// Status precedence: updating, error (needs attention), paused, disconnected/connecting, charging/charged,
    /// low battery, recording/preparing/connected. A disconnect suppresses stale battery and charge.
    static func live(state: String, connected: Bool, connecting: Bool = false,
                     paused: Bool = false, charging: Bool? = nil, battery: UInt8? = nil,
                     updating: Bool = false, warning: String? = nil,
                     dimRatio: UInt8? = nil) -> Self {
        let status: Status
        if updating || state == "Updating firmware" { status = .updating }
        else if warning != nil || ["Bluetooth unavailable", "Connection failed", "Connection stopped after 5 failures", "Paired pendant unavailable"].contains(state) { status = .error }
        else if paused { status = .paused }
        else if !connected { status = connecting ? .connecting : .disconnected }
        else if charging == true { status = (battery ?? 0) >= 98 ? .charged : .charging }
        else if let battery, battery <= 10 { status = .lowBattery }
        else { status = state == "Capturing" ? .recording : state == "Preparing capture" ? .connecting : .connected }
        return Self(status: status, dimRatio: dimRatio, connected: connected)
    }

    /// Slow breath: one 3 s cycle, cosine ease in-out, 0 (rest) ... 1 (peak).
    static func breath(at seconds: TimeInterval) -> Double {
        0.5 - 0.5 * cos(seconds * 2 * .pi / 3)
    }

    /// What to draw at a moment. Reduce Motion returns the same frame for every time.
    func frame(at seconds: TimeInterval, reduceMotion: Bool) -> PendantFrame {
        var frame = PendantFrame(core: light, halo: light, glow: 0.85, spread: 0.8, sweep: nil, bodyDimmed: !connected)
        switch motion {
        case .steady:
            switch status {
            // HDR1: paused is two pause bars in place of the light, on a full-strength body.
            case .paused: frame.glow = 0; frame.bodyDimmed = false; frame.mark = .pause
            case .error: frame.mark = .attention
            case .connected: frame.glow = 0.45; frame.spread = 0.45
            default: break
            }
        case .breathe:
            // Opacity and radius only. Dim keeps the same breath at a lower level.
            let b = reduceMotion ? 0.7 : Self.breath(at: seconds)
            frame.glow = brightness * (0.35 + 0.65 * b)
            frame.spread = 0.45 + 0.55 * b
            frame.coreLevel = 0.55 + 0.45 * brightness
        case .alternate:
            // main.c: green / blue once per second. Reduce Motion: green light with a blue halo, no change.
            if reduceMotion { frame.core = .green; frame.halo = .blue }
            else {
                let phase: Light = Int(max(0, seconds).rounded(.down)) % 2 == 0 ? .green : .blue
                frame.core = phase; frame.halo = phase
            }
        case .sweep:
            // One slow revolution every 2.4 s; Reduce Motion parks the arc.
            frame.sweep = reduceMotion ? -Double.pi / 4 : (seconds.truncatingRemainder(dividingBy: 2.4) / 2.4) * 2 * .pi - .pi / 2
            if !connected { frame.core = .off }
            frame.glow = connected ? 0.4 : 0; frame.spread = 0.4
        }
        if light == .off { frame.glow = 0 }
        return frame
    }
}

/// One drawn moment of the icon.
struct PendantFrame: Equatable {
    var core: PendantLamp
    var halo: PendantLamp
    var glow: Double          // 0...1 halo opacity
    var spread: Double        // 0...1 halo radius
    var sweep: Double?        // arc head angle in radians; nil is no arc
    var bodyDimmed: Bool
    var coreLevel: Double = 1
    /// HDR1: a shape drawn over the puck so paused and needs-attention read without colour or motion.
    var mark: PendantMark? = nil
}

enum PendantMark: Equatable {
    /// Two rounded pause bars in place of the light.
    case pause
    /// An orange circle with a white "!" at the lower right.
    case attention
}

extension PendantLamp {
    /// Screen approximations of the LED colours (not calibrated luminance).
    var color: Color? {
        switch self {
        case .off: return nil
        case .blue, .charging: return Color(red: 0.16, green: 0.55, blue: 1.0)
        case .green: return Color(red: 0.18, green: 0.88, blue: 0.42)
        case .gray: return .gray
        case .amber: return Color(red: 1.0, green: 0.66, blue: 0.08)
        case .violet: return Color(red: 0.7, green: 0.45, blue: 1.0)
        }
    }
}

/// The rendered hardware body to use behind the state-driven light and marks.
enum PendantIconVariant: Equatable {
    case bare, holder
}

/// Geometry exported with the renders. Values are normalized to the square image.
struct PendantArtworkGeometry: Equatable {
    let light: CGPoint
    let bodyBounds: CGRect

    // Source: design/pendant-blender/app-assets/geometry.json.
    static let bare = Self(
        light: CGPoint(x: 0.5138417482376099, y: 0.39908331632614136),
        bodyBounds: CGRect(x: 0.09143415838479996, y: 0.15732908248901367,
                           width: 0.8171316608786583, height: 0.6909743696451187)
    )
    static let dock = bare
    static let holder = Self(
        light: CGPoint(x: 0.5118574500083923, y: 0.41355037689208984),
        bodyBounds: CGRect(x: 0.15000475943088531, y: 0.20645320415496826,
                           width: 0.6999904960393906, height: 0.5919186621904373)
    )

    var containsLight: Bool { bodyBounds.contains(light) }
}

/// The rendered aluminium body with state-driven SwiftUI light and marks on top.
struct PendantArtwork: View {
    let frame: PendantFrame
    var variant: PendantIconVariant = .bare
    var bodyAssetName: String = "PendantBody"
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var geometry: PendantArtworkGeometry {
        variant == .holder ? .holder : (bodyAssetName == "PendantBodyDock" ? .dock : .bare)
    }

    var body: some View {
        ZStack {
            Image(bodyAssetName)
                .resizable()
                .interpolation(.high)
                .opacity(frame.bodyDimmed ? (contrast == .increased ? 0.7 : 0.5) : 1)
            Canvas { context, size in
                let side = min(size.width, size.height)
                context.translateBy(x: (size.width - side) / 2, y: (size.height - side) / 2)
                context.scaleBy(x: side / 100, y: side / 100)
                Self.draw(frame, in: &context, side: side, dark: scheme == .dark,
                          strong: contrast == .increased, geometry: geometry)
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    static func draw(_ frame: PendantFrame, in context: inout GraphicsContext, side: CGFloat,
                     dark: Bool, strong: Bool, geometry: PendantArtworkGeometry = .bare) {
        let led = CGPoint(x: geometry.light.x * 100, y: geometry.light.y * 100)
        let bounds = CGRect(x: geometry.bodyBounds.minX * 100, y: geometry.bodyBounds.minY * 100,
                            width: geometry.bodyBounds.width * 100, height: geometry.bodyBounds.height * 100)
        // Preserve the original overlay proportions while sizing them from the rendered disc bounds.
        let scale = bounds.width / 88
        let small = side < 60
        let r = (small ? 9.0 : 5.5) * scale
        let bodyEllipse = Path(ellipseIn: bounds)

        if strong {
            let edge: Color = dark ? .white.opacity(0.6) : .black.opacity(0.7)
            context.stroke(bodyEllipse, with: .color(edge), lineWidth: max(1.2, 60 / side))
        }

        if let halo = frame.halo.color, frame.glow > 0 {
            let radius = (small ? 16 + 26 * frame.spread : 12 + 24 * frame.spread) * scale
            var spill = context
            spill.clip(to: bodyEllipse)
            spill.translateBy(x: led.x, y: led.y); spill.scaleBy(x: 1, y: 0.78)
            spill.fill(Path(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)),
                       with: .radialGradient(Gradient(stops: [
                        .init(color: halo.opacity(0.95 * frame.glow), location: 0),
                        .init(color: halo.opacity(0.45 * frame.glow), location: 0.3),
                        .init(color: halo.opacity(0), location: 1)]),
                        center: .zero, startRadius: r * 0.6, endRadius: radius))
            var bloom = context
            bloom.translateBy(x: led.x, y: led.y)
            let outer = radius * 1.35
            bloom.fill(Path(ellipseIn: CGRect(x: -outer, y: -outer, width: outer * 2, height: outer * 2)),
                       with: .radialGradient(Gradient(colors: [
                        halo.opacity((dark ? 0.3 : 0.18) * frame.glow), halo.opacity(0)]),
                        center: .zero, startRadius: 0, endRadius: outer))
        }
        if let angle = frame.sweep, let tone = (frame.core == .off ? frame.halo : frame.core).color {
            var ring = context
            ring.translateBy(x: led.x, y: led.y); ring.scaleBy(x: 1, y: 0.8)
            let rr = (small ? 22.0 : 18.0) * scale, width = (small ? 8.0 : 4.0) * scale
            ring.stroke(Path(ellipseIn: CGRect(x: -rr, y: -rr, width: rr * 2, height: rr * 2)),
                        with: .color(tone.opacity(strong ? 0.4 : 0.25)), lineWidth: width)
            let span = 2.1, pieces = 10
            for index in 0..<pieces {
                let start = angle - span + span * Double(index) / Double(pieces)
                let end = angle - span + span * Double(index + 1) / Double(pieces)
                var segment = Path()
                segment.addArc(center: .zero, radius: rr, startAngle: .radians(start),
                               endAngle: .radians(end), clockwise: false)
                ring.stroke(segment, with: .color(tone.opacity(0.15 + 0.85 * Double(index + 1) / Double(pieces))),
                            style: StrokeStyle(lineWidth: width, lineCap: index == pieces - 1 ? .round : .butt))
            }
        }
        let dot = CGRect(x: led.x - r, y: led.y - r, width: r * 2, height: r * 2)
        if frame.mark == .pause {
            drawPauseBars(in: &context, led: led, scale: scale, small: small)
        } else if let core = frame.core.color {
            var lamp = context
            lamp.opacity = frame.coreLevel
            lamp.fill(Path(ellipseIn: dot), with: .color(core))
            lamp.fill(Path(ellipseIn: dot.insetBy(dx: r * 0.45, dy: r * 0.45)), with: .color(.white.opacity(0.85)))
            if strong { lamp.stroke(Path(ellipseIn: dot), with: .color(.black.opacity(0.45)), lineWidth: 0.8) }
        } else {
            var window = context
            if frame.bodyDimmed { window.opacity = strong ? 0.8 : 0.6 }
            window.fill(Path(ellipseIn: dot.insetBy(dx: r * 0.2, dy: r * 0.2)),
                        with: .color(Color(white: dark ? 0.22 : 0.36)))
            window.stroke(Path(ellipseIn: dot.insetBy(dx: r * 0.2, dy: r * 0.2)),
                          with: .color(.white.opacity(0.25)), lineWidth: 0.6)
        }
        if frame.mark == .attention {
            drawAttentionBadge(in: &context, bounds: bounds, scale: scale, small: small,
                               dark: dark, strong: strong)
        }
    }

    private static func drawPauseBars(in context: inout GraphicsContext, led: CGPoint,
                                      scale: Double, small: Bool) {
        let width = (small ? 11.0 : 8.5) * scale
        let height = (small ? 30.0 : 26.0) * scale
        let gap = (small ? 7.0 : 6.0) * scale
        for x in [led.x - gap / 2 - width, led.x + gap / 2] {
            let bar = CGRect(x: x, y: led.y - height / 2, width: width, height: height)
            context.fill(Path(roundedRect: bar, cornerRadius: width / 2, style: .continuous),
                         with: .color(Color(white: 0.2)))
        }
    }

    private static func drawAttentionBadge(in context: inout GraphicsContext, bounds: CGRect,
                                           scale: Double, small: Bool, dark: Bool, strong: Bool) {
        let radius = (small ? 21.0 : 17.0) * scale, outline = (small ? 5.0 : 4.0) * scale
        let center = CGPoint(x: bounds.maxX - radius * 0.55, y: bounds.maxY - radius * 0.35)
        let ring = CGRect(x: center.x - radius - outline, y: center.y - radius - outline,
                          width: (radius + outline) * 2, height: (radius + outline) * 2)
        context.fill(Path(ellipseIn: ring), with: .color(dark ? Color(white: 0.11) : .white))
        let disc = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: disc), with: .color(Color(red: 1, green: 0.54, blue: 0)))
        if strong { context.stroke(Path(ellipseIn: disc), with: .color(.black.opacity(0.5)), lineWidth: 1) }
        let stemWidth = radius * 0.28, stemHeight = radius * 0.9
        let stem = CGRect(x: center.x - stemWidth / 2, y: center.y - radius * 0.62,
                          width: stemWidth, height: stemHeight)
        context.fill(Path(roundedRect: stem, cornerRadius: stemWidth / 2, style: .continuous), with: .color(.white))
        let dotSide = stemWidth * 1.05
        let point = CGRect(x: center.x - dotSide / 2, y: center.y + radius * 0.42,
                           width: dotSide, height: dotSide)
        context.fill(Path(ellipseIn: point), with: .color(.white))
    }
}
