import Foundation

protocol CaptureScheduler: AnyObject {
    var now: UInt64 { get }
    /// Milliseconds on a clock that never steps (wall-clock changes do not move it). Use it to measure elapsed time.
    var uptime: UInt64 { get }
    /// Milliseconds on a clock that never steps and keeps counting while the device sleeps, so wall time minus this
    /// changes only when the wall clock is stepped.
    var continuousTime: UInt64 { get }
    func after(_ seconds: TimeInterval, _ action: @escaping () -> Void)
}

extension CaptureScheduler {
    /// Test schedulers drive a single clock, so elapsed time and wall time are the same there.
    var uptime: UInt64 { now }
    var continuousTime: UInt64 { now }
}
