import Foundation
import Testing

@testable import StickiesSyncKit

@Suite("Backing off from a pass that keeps failing")
struct RetryBackoffTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test("Nothing is gated before anything has failed")
    func healthyAgentIsNeverGated() {
        let backoff = RetryBackoff(base: 30)

        #expect(backoff.allowsAttempt(at: start))
    }

    @Test("Consecutive failures double the wait, from the base")
    func waitsDouble() {
        let backoff = RetryBackoff(base: 30)

        #expect(backoff.delay(afterFailures: 1) == 30)
        #expect(backoff.delay(afterFailures: 2) == 60)
        #expect(backoff.delay(afterFailures: 3) == 120)
        #expect(backoff.delay(afterFailures: 4) == 240)
    }

    @Test("The wait stops growing at the ceiling")
    func waitsAreCapped() {
        let backoff = RetryBackoff(base: 30, ceiling: 600)

        #expect(backoff.delay(afterFailures: 6) == 600)
        // A three-month streak at the ceiling is around thirteen thousand
        // failures; the arithmetic must survive far more than that.
        #expect(backoff.delay(afterFailures: 1_000_000) == 600)
    }

    @Test("A ceiling below the base is raised to it")
    func ceilingNeverUndercutsBase() {
        let backoff = RetryBackoff(base: 900, ceiling: 600)

        // Backing off must never mean asking more often than a healthy agent.
        #expect(backoff.ceiling == 900)
        #expect(backoff.delay(afterFailures: 1) == 900)
    }

    @Test("A failure gates attempts until its wait has passed")
    func failureGatesUntilTheWaitEnds() {
        var backoff = RetryBackoff(base: 30)
        backoff.recordFailure(at: start)

        #expect(backoff.allowsAttempt(at: start.addingTimeInterval(29)) == false)
        #expect(backoff.allowsAttempt(at: start.addingTimeInterval(30)))
    }

    @Test("Each further failure waits longer than the last")
    func furtherFailuresWaitLonger() {
        var backoff = RetryBackoff(base: 30)
        backoff.recordFailure(at: start)
        let second = start.addingTimeInterval(30)
        backoff.recordFailure(at: second)

        #expect(backoff.consecutiveFailures == 2)
        #expect(backoff.allowsAttempt(at: second.addingTimeInterval(59)) == false)
        #expect(backoff.allowsAttempt(at: second.addingTimeInterval(60)))
    }

    @Test("A success resets the wait and reports the streak it ended")
    func successResetsAndReports() {
        var backoff = RetryBackoff(base: 30)
        backoff.recordFailure(at: start)
        backoff.recordFailure(at: start.addingTimeInterval(30))
        backoff.recordFailure(at: start.addingTimeInterval(90))

        let streak = backoff.recordSuccess()

        // Dated from the first failure, not the last: how long it was broken is
        // the question a recovery line has to answer.
        #expect(streak == RetryBackoff.Streak(failures: 3, since: start))
        #expect(backoff.consecutiveFailures == 0)
        #expect(backoff.allowsAttempt(at: start.addingTimeInterval(91)))
    }

    @Test("A success with no failures before it ends no streak")
    func successAloneEndsNothing() {
        var backoff = RetryBackoff(base: 30)

        #expect(backoff.recordSuccess() == nil)
    }

    @Test("A new streak after a recovery starts from the base again")
    func streaksStartOver() {
        var backoff = RetryBackoff(base: 30)
        for step in 0..<5 {
            backoff.recordFailure(at: start.addingTimeInterval(Double(step) * 600))
        }
        backoff.recordSuccess()

        let later = start.addingTimeInterval(10_000)
        backoff.recordFailure(at: later)

        #expect(backoff.allowsAttempt(at: later.addingTimeInterval(30)))
        #expect(backoff.recordSuccess()?.since == later)
    }
}
