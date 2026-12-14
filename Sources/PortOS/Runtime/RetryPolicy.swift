import Foundation

/// When and how the transport retries.
///
/// Defaults: 3 attempts in all, 0.5 s initial backoff doubling up to 8 s with jitter, retry on
/// 429, 502, 503 and 504 and on network errors and timeouts, honour `Retry-After` up to 60 s.
/// Only idempotent requests and requests that carry an `Idempotency-Key` are retried (the client
/// adds a key to every write unless you turn that off), except 429, which the server rejected
/// before doing anything.
public struct RetryPolicy: Sendable, Equatable {
    /// Attempts in all, including the first. 1 disables retries.
    public var maxAttempts: Int
    /// The first backoff, in seconds.
    public var initialBackoff: Double
    /// The backoff cap, in seconds.
    public var maxBackoff: Double
    public var multiplier: Double
    /// Equal jitter: wait half the step plus a random half.
    public var jitter: Bool
    public var retryableStatuses: Set<Int>
    /// Wait as long as `Retry-After` says (seconds or an HTTP date) instead of the backoff.
    public var honorRetryAfter: Bool
    /// A `Retry-After` longer than this (seconds) is not waited out: the error is returned.
    public var maxRetryAfter: Double
    /// Retry network errors and timeouts.
    public var retryNetworkErrors: Bool

    public init(
        maxAttempts: Int = 3,
        initialBackoff: Double = 0.5,
        maxBackoff: Double = 8,
        multiplier: Double = 2,
        jitter: Bool = true,
        retryableStatuses: Set<Int> = [429, 502, 503, 504],
        honorRetryAfter: Bool = true,
        maxRetryAfter: Double = 60,
        retryNetworkErrors: Bool = true
    ) {
        self.maxAttempts = maxAttempts
        self.initialBackoff = initialBackoff
        self.maxBackoff = maxBackoff
        self.multiplier = multiplier
        self.jitter = jitter
        self.retryableStatuses = retryableStatuses
        self.honorRetryAfter = honorRetryAfter
        self.maxRetryAfter = maxRetryAfter
        self.retryNetworkErrors = retryNetworkErrors
    }

    public static let `default` = RetryPolicy()
    /// One attempt, no retries.
    public static let disabled = RetryPolicy(maxAttempts: 1)

    /// The backoff before retry number `retry` (0 for the first retry), given a random value in [0, 1).
    public func backoff(retry: Int, random: Double) -> Double {
        let step = min(maxBackoff, initialBackoff * pow(multiplier, Double(retry)))
        return jitter ? step / 2 + random * step / 2 : step
    }
}

/// Parses `Retry-After` (delta seconds or an HTTP date) into seconds from `now`.
public func parseRetryAfter(_ value: String?, now: Date) -> Double? {
    guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
    if let s = Double(v), s >= 0 { return s }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "GMT")
    f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let date = f.date(from: v) else { return nil }
    return max(0, date.timeIntervalSince(now))
}
