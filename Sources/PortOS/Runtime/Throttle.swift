import Foundation

/// A client-side limit on requests. Off by default.
public struct ThrottlePolicy: Sendable, Equatable {
    /// At most this many requests in flight at once; nil for no limit.
    public var maxConcurrentRequests: Int?
    /// At most this many requests started per second (a token bucket); nil for no limit.
    public var requestsPerSecond: Double?
    /// Requests the bucket allows at once before the rate applies. Default: 1.
    public var burst: Int

    public init(maxConcurrentRequests: Int? = nil, requestsPerSecond: Double? = nil, burst: Int = 1) {
        self.maxConcurrentRequests = maxConcurrentRequests
        self.requestsPerSecond = requestsPerSecond
        self.burst = burst
    }

    public static let off = ThrottlePolicy()
    var isOff: Bool { maxConcurrentRequests == nil && requestsPerSecond == nil }
}

/// Enforces a ``ThrottlePolicy``: a semaphore for concurrency and a token bucket for the rate.
public actor Throttle {
    private let policy: ThrottlePolicy
    private let clock: any PortOSClock
    private var inFlight = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var tokens: Double
    private var refilledAt: Date?

    public init(policy: ThrottlePolicy, clock: any PortOSClock = SystemClock()) {
        self.policy = policy
        self.clock = clock
        tokens = Double(max(1, policy.burst))
    }

    /// Waits for a slot (and a rate token); call ``release()`` when the request finishes.
    public func acquire() async throws {
        if let rps = policy.requestsPerSecond, rps > 0 {
            while true {
                refill(rps)
                if tokens >= 1 {
                    tokens -= 1
                    break
                }
                try await clock.sleep(seconds: (1 - tokens) / rps)
            }
        }
        if let max = policy.maxConcurrentRequests, max > 0 {
            while inFlight >= max {
                await withCheckedContinuation { waiters.append($0) }
            }
        }
        inFlight += 1
    }

    public func release() {
        inFlight -= 1
        if !waiters.isEmpty { waiters.removeFirst().resume() }
    }

    private func refill(_ rps: Double) {
        let now = clock.now()
        if let last = refilledAt {
            tokens = min(Double(max(1, policy.burst)), tokens + now.timeIntervalSince(last) * rps)
        }
        refilledAt = now
    }
}
