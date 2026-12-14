import Foundation

/// Time for the SDK: retry backoff, `Retry-After`, token expiry, device-code polling and DPoP
/// `iat`. Inject a fake in tests so nothing really sleeps.
public protocol PortOSClock: Sendable {
    func now() -> Date
    /// Waits `seconds`; throws `CancellationError` when the task is cancelled.
    func sleep(seconds: Double) async throws
}

/// The real clock.
public struct SystemClock: PortOSClock {
    public init() {}
    public func now() -> Date { Date() }

    public func sleep(seconds: Double) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
