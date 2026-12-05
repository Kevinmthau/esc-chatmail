import Foundation

/// Spreads the Gmail client's retry waits (architecture review 2026-11,
/// networking#5).
///
/// Every wait the retry engine sleeps (`GmailAPIClient.performRetryingRequest`:
/// a 429's Retry-After or doubling backoff, a 5xx's backoff, and the backoff
/// of retried errors, the 403 Gmail names a rate limit included) is the
/// engine's delay plus up to a quarter of it, never less: a Retry-After is the
/// server's floor, so jitter only ever adds to it. Until 2026-11-29 the waits
/// had no jitter at all, so callers rejected by the same burst of 429s or 5xx
/// woke together and were rejected together again. `MessageFetcher`'s own
/// ladder has carried 0-25% jitter since PR 451; this gives the client's engine
/// the same.
/// The first eligible dropped read-session GET retries without a wait.
///
/// The base delay still doubles from the unjittered value, so jitter never
/// compounds across attempts. The rate-limit tracker records the delay
/// actually slept, and the time-budget check reads it too.
struct RetryJitter: Sendable {
    /// The largest share of the base delay added.
    static let maximumFraction = 0.25

    /// A sample in [0, 1]: the share of `maximumFraction` added. Anything
    /// outside that range is clamped into it, and a sample that is not a
    /// finite number adds nothing (a NaN wait would trap converting to
    /// nanoseconds).
    private let unitSample: @Sendable () -> Double

    init(unitSample: @escaping @Sendable () -> Double) {
        self.unitSample = unitSample
    }

    /// The production source.
    static let system = RetryJitter { Double.random(in: 0...1) }

    /// No jitter: the wait is the base delay exactly. For tests that pin a
    /// delay, never for production.
    static let none = RetryJitter { 0 }

    /// `delay` plus up to `maximumFraction` of it. Never less than `delay`.
    func spread(_ delay: TimeInterval) -> TimeInterval {
        guard delay > 0 else { return delay }
        let raw = unitSample()
        let sample = raw.isFinite ? min(max(raw, 0), 1) : 0
        return delay + delay * Self.maximumFraction * sample
    }
}
