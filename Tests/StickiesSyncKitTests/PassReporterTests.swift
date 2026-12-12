import Foundation
import StickiesFormat
import SyncEngine
import Testing

@testable import StickiesSyncKit

@Suite("Deciding what a pass says")
struct PassReporterTests {
    private func quiet() -> SyncOutcome { SyncOutcome() }

    private func warning(_ text: String) -> SyncOutcome {
        var outcome = SyncOutcome()
        outcome.warnings = [text]
        return outcome
    }

    private func adopted() throws -> SyncOutcome {
        var outcome = SyncOutcome()
        outcome.adopted = [try #require(StickyID(rawValue: "17"))]
        return outcome
    }

    @Test("A pass that changed nothing and warned about nothing is silent")
    func quietPassesAreSilent() {
        var reporter = PassReporter()

        // The property that makes a thirty-second agent tolerable at all.
        #expect(reporter.decide(quiet()).shouldReport == false)
        #expect(reporter.decide(quiet()).shouldReport == false)
    }

    @Test("A pass the user asked for always reports, even when it did nothing")
    func explicitPassesAlwaysReport() {
        var reporter = PassReporter()

        #expect(reporter.decide(quiet(), explicit: true).shouldReport)
    }

    @Test("A pass that adopted something reports")
    func changesReport() throws {
        var reporter = PassReporter()

        #expect(reporter.decide(try adopted()).shouldReport)
    }

    @Test("A pass that only warns still reports")
    func warningsAloneReport() {
        var reporter = PassReporter()

        // The bug this type exists for, twice over: a refused apply and an
        // unopenable peer both change nothing, so a "did it change anything"
        // rule left the log silent while a note never arrived.
        #expect(reporter.decide(warning("nothing applied: Stickies is frontmost")).shouldReport)
    }

    @Test("The same warning is not repeated on every pass")
    func persistentWarningsAreStatedOnce() {
        var reporter = PassReporter()
        let unpaired = warning("ignoring what 8C9EF3BF published — sealed under a different vault")

        #expect(reporter.decide(unpaired).shouldReport)
        // A Mac that is never paired would otherwise write this line twice a
        // minute, forever, burying everything worth reading.
        #expect(reporter.decide(unpaired).shouldReport == false)
        #expect(reporter.decide(unpaired).shouldReport == false)
    }

    @Test("A different warning is reported even though one was already standing")
    func newWarningsBreakThrough() {
        var reporter = PassReporter()

        #expect(reporter.decide(warning("first")).shouldReport)
        #expect(reporter.decide(warning("second")).shouldReport)
    }

    @Test("Warnings clearing is itself worth reporting")
    func recoveryIsReported() {
        var reporter = PassReporter()
        _ = reporter.decide(warning("cannot read note 17"))

        let decision = reporter.decide(quiet())

        // The last thing the log said was that something was wrong. Saying
        // nothing when it comes right leaves the reader believing it still is.
        #expect(decision.shouldReport)
        #expect(decision.warningsCleared)
        // And then it settles again.
        #expect(reporter.decide(quiet()).shouldReport == false)
    }

    @Test("A first pass with no warnings has nothing to clear")
    func nothingToClearAtTheStart() {
        var reporter = PassReporter()

        #expect(reporter.decide(quiet(), explicit: true).warningsCleared == false)
    }

    @Test("Comparison is against the last pass reported, not the last pass run")
    func comparesAgainstWhatWasSaid() throws {
        var reporter = PassReporter()
        let standing = warning("cannot read note 17")
        #expect(reporter.decide(standing).shouldReport)

        // A pass that adopts a note reports, and carries the same standing
        // warning with it — so the warning has now been said again, and must not
        // count as new on the pass after it.
        var both = try adopted()
        both.warnings = standing.warnings
        #expect(reporter.decide(both).shouldReport)
        #expect(reporter.decide(standing).shouldReport == false)
    }

    // MARK: - Passes that throw

    /// A permission denial shaped like the one macOS 27 produced, with a fresh
    /// underlying error each time — so its description differs by an address on
    /// every pass even though nothing about the cause has changed.
    private func denial() -> NSError {
        NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoPermissionError,
            userInfo: [
                NSFilePathErrorKey: "/Users/someone/Library/Containers/com.apple.Stickies/Data/Library/Stickies",
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
            ]
        )
    }

    @Test("A failed pass reports when it starts")
    func failuresReportAtOnset() {
        var reporter = PassReporter()

        #expect(reporter.decide(failure: denial()).shouldReport)
    }

    @Test("The same failure is not repeated on every pass")
    func persistentFailuresAreStatedOnce() {
        var reporter = PassReporter()

        #expect(reporter.decide(failure: denial()).shouldReport)
        // 253,880 of these in one log is what this test exists for.
        #expect(reporter.decide(failure: denial()).shouldReport == false)
        #expect(reporter.decide(failure: denial()).shouldReport == false)
    }

    @Test("Two failures that differ only in an address are the same failure")
    func identityIgnoresAddresses() {
        let first = denial()
        let second = denial()

        // The premise of the test above: the descriptions really do differ.
        #expect(String(describing: first) != String(describing: second))
        #expect(PassReporter.identity(of: first) == PassReporter.identity(of: second))
    }

    @Test("A failure with a different cause is reported even while one stands")
    func newFailuresBreakThrough() {
        var reporter = PassReporter()
        let missing = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)

        #expect(reporter.decide(failure: denial()).shouldReport)
        #expect(reporter.decide(failure: missing).shouldReport)
    }

    @Test("An explicit pass reports its failure even when it is not new")
    func explicitFailuresAlwaysReport() {
        var reporter = PassReporter()
        _ = reporter.decide(failure: denial())

        #expect(reporter.decide(failure: denial(), explicit: true).shouldReport)
    }

    @Test("A completed pass after a failure is reported as the recovery")
    func recoveryFromFailureIsReported() {
        var reporter = PassReporter()
        _ = reporter.decide(failure: denial())

        // Quiet in every other respect — nothing changed, nothing warned — and
        // still worth a line, because the last line said passes were failing.
        let decision = reporter.decide(quiet())
        #expect(decision.shouldReport)
        #expect(decision.failureCleared)
        #expect(decision.warningsCleared == false)

        #expect(reporter.decide(quiet()).shouldReport == false)
    }

    @Test("A failure recurring after a recovery is reported again")
    func recurrenceIsReported() {
        var reporter = PassReporter()
        _ = reporter.decide(failure: denial())
        _ = reporter.decide(quiet())

        #expect(reporter.decide(failure: denial()).shouldReport)
    }

    @Test("A failure leaves standing warnings to be compared after it clears")
    func warningsSurviveAFailure() {
        var reporter = PassReporter()
        let standing = warning("cannot read note 17")
        _ = reporter.decide(standing)
        _ = reporter.decide(failure: denial())

        // The warning was last said before the failure, and is gone now.
        let decision = reporter.decide(quiet())
        #expect(decision.failureCleared)
        #expect(decision.warningsCleared)
    }

    @Test("A Mac that never failed has no failure to clear")
    func nothingFailedNothingCleared() {
        var reporter = PassReporter()

        #expect(reporter.decide(quiet(), explicit: true).failureCleared == false)
    }
}
