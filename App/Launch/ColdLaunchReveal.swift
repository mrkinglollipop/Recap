import SwiftUI

/// Pure gating rule for the cold-launch reveal: plays once on a real app cold start
/// (first open or reopen after force-close), and stays out of the way of unit tests,
/// UI tests, bench runs and sample fixtures unless explicitly requested in DEBUG.
enum ColdLaunchRevealPolicy {
    static let assetNames: [String] = [
        "LaunchPaper",
        "LaunchMineralWash",
        "LaunchInkWave",
        "LaunchInkLine2",
        "LaunchInkLine3",
        "LaunchOmiDot",
    ]

    /// The pendant often launches Recap in the background. The reveal only plays when the app
    /// comes to the screen soon after the process started (a real cold open by the person), never
    /// when a background-launched process is later brought forward.
    static let coldOpenWindow: TimeInterval = 8

    /// When `didFinishLaunching` ran. A background launch by the pendant runs it with no SwiftUI
    /// scene, so the reveal's own view can be created hours later; timing the cold-open window
    /// from here keeps that late first open from counting as a cold open. Prewarming stops
    /// before `didFinishLaunching`, so a prewarmed cold open still plays.
    @MainActor static var launchedAt: Date?

    static func isColdOpen(secondsFromLaunchToFirstActive seconds: TimeInterval) -> Bool {
        seconds >= 0 && seconds <= coldOpenWindow
    }

    static func shouldPlay(
        normalLaunch: Bool,
        isSampleOrFixture: Bool,
        isRunningUnitTests: Bool,
        forceShow: Bool
    ) -> Bool {
        if forceShow { return true }
        guard normalLaunch, !isSampleOrFixture, !isRunningUnitTests else { return false }
        return true
    }

    static func shouldPlayAtLaunch() -> Bool {
        let runningTests = NSClassFromString("XCTestCase") != nil
        #if DEBUG
        // DEBUG fixture switches are read as launch arguments only, never from the app's stored defaults
        // (account preferences live in AccountSettings; AccountSettingsTests enforces it).
        let args = ProcessInfo.processInfo.arguments
        let forceShow = args.contains("-RecapShowLaunchAnimation")
        // Any launch argument means a test, a screen capture or a bench run. A dev install opened
        // from the Home Screen has none.
        let hasLaunchArguments = args.dropFirst().contains { $0.hasPrefix("-") }
        let isSampleOrFixture = hasLaunchArguments
            || RecapLaunch.sampleDay
            || SearchLaunch.sampleTerm != nil
            || RecapLaunch.importScreen != nil
            || args.contains("-PND1State")
            || args.contains("-FW1State")
            || args.contains("-RecapAppearance")
            || args.contains("--nc1-sample")
            || args.contains("--ctx2-sample")
            || args.contains("-RecapSupportExportFixture")
            || args.contains("-RecapSampleData")
        return shouldPlay(
            normalLaunch: NormalLaunch.allowed,
            isSampleOrFixture: isSampleOrFixture,
            isRunningUnitTests: runningTests,
            forceShow: forceShow
        )
        #else
        return shouldPlay(
            normalLaunch: NormalLaunch.allowed,
            isSampleOrFixture: false,
            isRunningUnitTests: runningTests,
            forceShow: false
        )
        #endif
    }
}

/// One deterministic frame of the Mineral Wash cold-launch reveal.
/// Pure math so both SwiftUI rendering and unit tests share the exact choreography.
struct ColdLaunchFrame: Equatable {
    static let fullDuration: TimeInterval = 1.95
    static let reduceMotionDuration: TimeInterval = 0.72
    static let dotAnchor = UnitPoint(x: 816.0 / 1024.0, y: 333.5 / 1024.0)

    let washOpacity: Double
    let washScale: CGFloat
    let washBlur: CGFloat

    let waveLead: CGFloat
    let waveTrail: CGFloat
    let waveOpacity: Double

    let line2Lead: CGFloat
    let line2Trail: CGFloat
    let line2Opacity: Double

    let line3Lead: CGFloat
    let line3Trail: CGFloat
    let line3Opacity: Double

    let dotOpacity: Double
    let dotScale: CGFloat
    let dotBlur: CGFloat
    let dotGlowOpacity: Double
    let dotGlowScale: CGFloat

    let overlayOpacity: Double
    let overlayScale: CGFloat
    let isFinished: Bool

    static func duration(reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? reduceMotionDuration : fullDuration
    }

    static func evaluate(at elapsed: TimeInterval, reduceMotion: Bool) -> ColdLaunchFrame {
        let t = max(0, elapsed)
        if reduceMotion {
            let fadeIn = easeOutCubic(t / 0.18)
            let fadeOut = t >= 0.44 ? easeInOutCubic((t - 0.44) / 0.28) : 0
            return ColdLaunchFrame(
                washOpacity: fadeIn,
                washScale: 1,
                washBlur: 0,
                waveLead: 1,
                waveTrail: 1.06,
                waveOpacity: fadeIn,
                line2Lead: 1,
                line2Trail: 1.06,
                line2Opacity: fadeIn,
                line3Lead: 1,
                line3Trail: 1.06,
                line3Opacity: fadeIn,
                dotOpacity: fadeIn,
                dotScale: 1,
                dotBlur: 0,
                dotGlowOpacity: 0,
                dotGlowScale: 1,
                overlayOpacity: 1 - fadeOut,
                overlayScale: 1,
                isFinished: t >= reduceMotionDuration
            )
        }

        // 0.08 - 0.80s: mineral bokashi watercolor wash blooms gently outward
        let washProgress = easeOutCubic((t - 0.08) / 0.72)
        let washOpacity = min(1, washProgress * 1.15)
        let washScale = CGFloat(0.84 + 0.16 * washProgress)
        let washBlur = CGFloat(10.0 * (1 - washProgress))

        // 0.16 - 0.88s: calligraphic sumi-e wave sweeps left-to-right into Line 1
        let waveProgress = easeInOutCubic((t - 0.16) / 0.72)
        let waveFront = CGFloat(0.14 + 0.92 * waveProgress)
        let waveLead = max(0, waveFront - 0.06)
        let waveTrail = waveFront + 0.06
        let waveOpacity = t < 0.16 ? 0.0 : 1.0

        // 0.58 - 0.94s: middle horizontal ink line sweeps left-to-right
        let line2Progress = easeOutCubic((t - 0.58) / 0.36)
        let line2Front = CGFloat(0.48 + 0.58 * line2Progress)
        let line2Lead = max(0, line2Front - 0.05)
        let line2Trail = line2Front + 0.05
        let line2Opacity = t < 0.58 ? 0 : min(1, line2Progress * 1.6)

        // 0.70 - 1.04s: bottom horizontal ink line sweeps left-to-right
        let line3Progress = easeOutCubic((t - 0.70) / 0.34)
        let line3Front = CGFloat(0.48 + 0.58 * line3Progress)
        let line3Lead = max(0, line3Front - 0.05)
        let line3Trail = line3Front + 0.05
        let line3Opacity = t < 0.70 ? 0 : min(1, line3Progress * 1.6)

        // 0.86 - 1.24s: Omi pendant blue dot settles with a soft sapphire glow pulse
        let dotRaw = clamp01((t - 0.86) / 0.32)
        let dotOpacity = t < 0.86 ? 0 : min(1, dotRaw * 2.2)
        let dotScale = t < 0.86 ? CGFloat(0.25) : CGFloat(0.25 + 0.75 * easeOutBack(dotRaw))
        let dotBlur = CGFloat(2.5 * (1 - dotRaw))
        let glowPhase = clamp01((t - 0.86) / 0.55)
        let dotGlowOpacity = t < 0.86 ? 0 : sin(glowPhase * .pi) * 0.34
        let dotGlowScale = CGFloat(0.75 + 0.55 * easeOutCubic(clamp01((t - 0.86) / 0.42)))

        // 1.52 - 1.95s: gentle lift and cross-dissolve into Recap Home
        let exitProgress = t >= 1.52 ? easeInOutCubic((t - 1.52) / 0.43) : 0
        let overlayOpacity = 1 - exitProgress
        let overlayScale = CGFloat(1 + 0.035 * exitProgress)

        return ColdLaunchFrame(
            washOpacity: washOpacity,
            washScale: washScale,
            washBlur: washBlur,
            waveLead: waveLead,
            waveTrail: waveTrail,
            waveOpacity: waveOpacity,
            line2Lead: line2Lead,
            line2Trail: line2Trail,
            line2Opacity: line2Opacity,
            line3Lead: line3Lead,
            line3Trail: line3Trail,
            line3Opacity: line3Opacity,
            dotOpacity: dotOpacity,
            dotScale: dotScale,
            dotBlur: dotBlur,
            dotGlowOpacity: dotGlowOpacity,
            dotGlowScale: dotGlowScale,
            overlayOpacity: overlayOpacity,
            overlayScale: overlayScale,
            isFinished: t >= fullDuration
        )
    }

    private static func clamp01(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    private static func easeOutCubic(_ raw: Double) -> Double {
        let t = clamp01(raw)
        let inv = 1 - t
        return 1 - inv * inv * inv
    }

    private static func easeInOutCubic(_ raw: Double) -> Double {
        let t = clamp01(raw)
        if t < 0.5 { return 4 * t * t * t }
        let k = -2 * t + 2
        return 1 - (k * k * k) / 2
    }

    private static func easeOutBack(_ raw: Double, overshoot: Double = 1.35) -> Double {
        let t = clamp01(raw) - 1
        return 1 + t * t * ((overshoot + 1) * t + overshoot)
    }
}

/// Overlay that plays the layered Mineral Wash reveal once per cold launch when active.
struct ColdLaunchRevealModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented: Bool = ColdLaunchRevealPolicy.shouldPlayAtLaunch()
    @State private var createdAt = Date()
    @State private var startedAt: Date?
    @State private var isSkipping = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if isPresented {
                    ColdLaunchRevealView(
                        startedAt: startedAt,
                        reduceMotion: reduceMotion,
                        isSkipping: isSkipping,
                        onSkip: skipNow
                    )
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                    .transition(.opacity)
                    .zIndex(1000)
                }
            }
            .onAppear { startIfActive(scenePhase) }
            .onChange(of: scenePhase) { _, newPhase in
                startIfActive(newPhase)
            }
            .task(id: startedAt) {
                guard startedAt != nil, isPresented else { return }
                let totalMs = Int((ColdLaunchFrame.duration(reduceMotion: reduceMotion) + 0.06) * 1000)
                do {
                    try await Task.sleep(for: .milliseconds(totalMs))
                    isPresented = false
                } catch {}
            }
    }

    private func startIfActive(_ phase: ScenePhase) {
        guard isPresented, phase == .active else { return }
        if let startedAt {
            if Date().timeIntervalSince(startedAt) >= ColdLaunchFrame.duration(reduceMotion: reduceMotion) {
                isPresented = false
            }
            return
        }
        let launchedAt = min(ColdLaunchRevealPolicy.launchedAt ?? createdAt, createdAt)
        guard ColdLaunchRevealPolicy.isColdOpen(secondsFromLaunchToFirstActive: Date().timeIntervalSince(launchedAt)) else {
            isPresented = false
            return
        }
        startedAt = Date()
    }

    private func skipNow() {
        guard isPresented, !isSkipping else { return }
        isSkipping = true
        withAnimation(.easeOut(duration: 0.2)) {
            isPresented = false
        }
    }
}

private struct ColdLaunchRevealView: View {
    let startedAt: Date?
    let reduceMotion: Bool
    let isSkipping: Bool
    let onSkip: () -> Void

    private static let omiBlue = PendantLamp.blue.color ?? Color(red: 0.16, green: 0.55, blue: 1.0)

    var body: some View {
        TimelineView(.animation(paused: startedAt == nil || isSkipping)) { timeline in
            let elapsed = startedAt.map { timeline.date.timeIntervalSince($0) } ?? 0
            let frame = ColdLaunchFrame.evaluate(at: elapsed, reduceMotion: reduceMotion)
            canvas(for: frame)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSkip)
    }

    private func canvas(for frame: ColdLaunchFrame) -> some View {
        GeometryReader { proxy in
            let shortest = min(proxy.size.width, proxy.size.height)
            let markSide = min(shortest * 0.74, 360)

            ZStack {
                Image("LaunchPaper")
                    .resizable()
                    .scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()

                ZStack {
                    Image("LaunchMineralWash")
                        .resizable()
                        .interpolation(.high)
                        .scaleEffect(frame.washScale, anchor: UnitPoint(x: 0.42, y: 0.50))
                        .blur(radius: frame.washBlur)
                        .opacity(frame.washOpacity)

                    Image("LaunchInkWave")
                        .resizable()
                        .interpolation(.high)
                        .opacity(frame.waveOpacity)
                        .mask(horizontalWipe(lead: frame.waveLead, trail: frame.waveTrail))

                    Image("LaunchInkLine2")
                        .resizable()
                        .interpolation(.high)
                        .opacity(frame.line2Opacity)
                        .mask(horizontalWipe(lead: frame.line2Lead, trail: frame.line2Trail))

                    Image("LaunchInkLine3")
                        .resizable()
                        .interpolation(.high)
                        .opacity(frame.line3Opacity)
                        .mask(horizontalWipe(lead: frame.line3Lead, trail: frame.line3Trail))

                    if frame.dotGlowOpacity > 0.005 {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        Self.omiBlue.opacity(frame.dotGlowOpacity),
                                        Self.omiBlue.opacity(0),
                                    ],
                                    center: .center,
                                    startRadius: 0,
                                    endRadius: markSide * 0.14
                                )
                            )
                            .frame(width: markSide * 0.28, height: markSide * 0.28)
                            .scaleEffect(frame.dotGlowScale)
                            .position(
                                x: markSide * ColdLaunchFrame.dotAnchor.x,
                                y: markSide * ColdLaunchFrame.dotAnchor.y
                            )
                    }

                    Image("LaunchOmiDot")
                        .resizable()
                        .interpolation(.high)
                        .scaleEffect(frame.dotScale, anchor: ColdLaunchFrame.dotAnchor)
                        .blur(radius: frame.dotBlur)
                        .opacity(frame.dotOpacity)
                }
                .frame(width: markSide, height: markSide)
                .offset(y: -markSide * 0.03)
            }
            .scaleEffect(frame.overlayScale)
            .opacity(frame.overlayOpacity)
        }
    }

    @ViewBuilder
    private func horizontalWipe(lead: CGFloat, trail: CGFloat) -> some View {
        if lead >= 1 {
            Color.white
        } else if trail <= 0 {
            Color.clear
        } else {
            let clampedLead = min(max(lead, 0), 0.999)
            let clampedTrail = min(max(trail, clampedLead + 0.001), 1)
            LinearGradient(
                stops: [
                    .init(color: .white, location: 0),
                    .init(color: .white, location: clampedLead),
                    .init(color: .clear, location: clampedTrail),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }
}
