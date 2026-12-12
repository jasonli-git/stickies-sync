import Foundation

/// Decides whether a watching sync may attempt a pass, given how the last ones
/// went.
///
/// A pass that fails is retried on every trigger: the backstop timer, and every
/// FSEvents notification from the container or the sync folder. When the cause
/// is something only a human can fix — a permission macOS withdrew on an
/// upgrade, a share that is not mounted — that is a retry every thirty seconds
/// for as long as nobody looks, which on 2026-12-12 was three months. Each
/// attempt is cheap; it is the shape that is wrong. A process that knows it is
/// failing should ask less often, not keep asking at the rate it would if
/// everything were fine.
///
/// So consecutive failures double the wait, from `base` up to `ceiling`, and the
/// first completed pass resets it. Passes the user asked for by name are not
/// gated here at all — see `SyncRunner` — because someone is waiting on them.
///
/// The ceiling is the trade-off. It bounds how long after the cause is fixed the
/// agent notices without being restarted; a lower one costs more attempts while
/// broken, a higher one a longer wait once mended. Ten minutes is short next to
/// how long a cause like this goes unnoticed, and long next to the thirty
/// seconds that produced a quarter of a million attempts.
///
/// Separate from `PassReporter` on purpose: that type decides what to *say*
/// about a pass, this one whether to *try* one. Like it, it lives in the library
/// for #8's reason — the menu bar app will need the same answer.
public struct RetryBackoff: Sendable {
    /// A run of consecutive failed passes, as it stood when one completed.
    public struct Streak: Equatable, Sendable {
        public let failures: Int
        public let since: Date
    }

    public static let defaultCeiling: TimeInterval = 600

    public let base: TimeInterval
    public let ceiling: TimeInterval

    private var failures = 0
    private var failingSince: Date?
    private var nextAttempt: Date?

    /// `ceiling` is raised to `base` if it is lower: backing off must never mean
    /// trying more often than a healthy agent does.
    public init(base: TimeInterval, ceiling: TimeInterval = RetryBackoff.defaultCeiling) {
        self.base = max(base, 0)
        self.ceiling = max(ceiling, self.base)
    }

    /// How many passes in a row have failed.
    public var consecutiveFailures: Int { failures }

    /// The wait that follows the `failures`-th consecutive failure.
    public func delay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        // Capped before it is computed, so a streak of thousands cannot
        // overflow the power of two on its way to being clamped.
        let doublings = min(failures - 1, 32)
        return min(base * pow(2, Double(doublings)), ceiling)
    }

    /// Whether a pass that nobody asked for by name may run now.
    public func allowsAttempt(at now: Date) -> Bool {
        guard let nextAttempt else { return true }
        return now >= nextAttempt
    }

    public mutating func recordFailure(at now: Date) {
        failures += 1
        if failingSince == nil { failingSince = now }
        nextAttempt = now.addingTimeInterval(delay(afterFailures: failures))
    }

    /// Resets the wait. Returns the streak that just ended, if there was one, so
    /// the caller can say how long it lasted — the fact that had to be
    /// reconstructed from file dates and the OS update history the one time it
    /// mattered.
    @discardableResult
    public mutating func recordSuccess() -> Streak? {
        defer {
            failures = 0
            failingSince = nil
            nextAttempt = nil
        }
        guard failures > 0, let failingSince else { return nil }
        return Streak(failures: failures, since: failingSince)
    }
}
