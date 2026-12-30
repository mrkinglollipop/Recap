/// Resolve the process-lifetime capture owner even on a background launch with no SwiftUI scene.
/// Like CaptureBootstrap.starter, tests replace the resolver instead of starting a Bluetooth radio.
@MainActor
enum RecordingIntentCapture {
    static var resolve: () -> CaptureSession? = { CaptureRuntime.shared.session }
}
