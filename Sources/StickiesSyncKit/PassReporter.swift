import Foundation
import SyncEngine

/// Decides whether a finished sync pass is worth telling anyone about.
///
/// A background agent runs a pass every thirty seconds forever, so most of them
/// have to be silent or the log is worthless. The tempting rule — "report a pass
/// that changed something" — is the one that has now failed twice: a pass whose
/// apply was refused, or that found a peer it could not open, changes nothing and
/// so said nothing, and the note simply never arrived with no explanation
/// anywhere.
///
/// The rule here is that a pass is worth reporting when it says something the
/// last reported pass did not. A warning that persists is stated once, at onset,
/// and again when it clears — never every thirty seconds.
///
/// A pass that throws gets the same rule. It used to bypass this type entirely:
/// the runner caught the error and printed it unconditionally, before any
/// `SyncOutcome` existed to compare. On 2026-12-12 that was 253,880 copies of one
/// permission denial in a 131 MB log, three months long, which buried the only
/// line that mattered as effectively as silence would have.
///
/// It lives here rather than in the CLI for the reason #8 gives: the judgement
/// has to be the same in the agent's log and in the Milestone 6 menu bar app,
/// and keeping it in one place is what stops each from inventing its own.
public struct PassReporter: Sendable {
    public struct Decision: Equatable, Sendable {
        /// Whether to surface this pass at all.
        public let shouldReport: Bool
        /// Whether warnings that had been reported are now gone — worth saying
        /// out loud, because the last thing the log said was that something was
        /// wrong.
        public let warningsCleared: Bool
        /// Whether a failed pass had been reported and this one completed. The
        /// same argument as `warningsCleared`, for the louder case.
        public let failureCleared: Bool

        static let silent = Decision(shouldReport: false, warningsCleared: false, failureCleared: false)
    }

    /// The warnings carried by the last pass that was reported.
    private var reported: [String] = []

    /// The identity of the last failure reported, if the last pass reported
    /// failed. `nil` once a completed pass has been reported since.
    private var reportedFailure: String?

    public init() {}

    /// `explicit` marks a pass the user asked for by name — an initial pass, or a
    /// one-shot `sync`. Those always report, because somebody is waiting to read
    /// the answer.
    public mutating func decide(_ outcome: SyncOutcome, explicit: Bool = false) -> Decision {
        let changed = outcome.warnings != reported
        let cleared = changed && outcome.warnings.isEmpty && !reported.isEmpty
        let failureCleared = reportedFailure != nil

        // Recorded whenever the pass is reported, so the next comparison is
        // against what was actually last said rather than against the last pass
        // that happened to run.
        if explicit || outcome.didAnything || changed || failureCleared {
            reported = outcome.warnings
            reportedFailure = nil
            return Decision(shouldReport: true, warningsCleared: cleared, failureCleared: failureCleared)
        }
        return .silent
    }

    /// The same judgement for a pass that threw. A failure is reported when it
    /// is not the one last reported — at onset, and again if the cause changes —
    /// and never while it merely persists.
    ///
    /// Standing warnings are left as they were: they were true when last said,
    /// and the completed pass that ends the failure will compare against them.
    public mutating func decide(failure error: any Error, explicit: Bool = false) -> Decision {
        let identity = Self.identity(of: error)
        guard explicit || identity != reportedFailure else { return .silent }

        reportedFailure = identity
        return Decision(shouldReport: true, warningsCleared: false, failureCleared: false)
    }

    /// What makes two failures "the same failure".
    ///
    /// Not the error's description: a Cocoa error's description prints its
    /// `userInfo`, which includes the underlying error's address, so two
    /// identical denials can describe themselves differently and would each
    /// count as news. Domain, code and the localized message are what a reader
    /// would call the cause, and none of them carries a pointer.
    static func identity(of error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code): \(error.localizedDescription)"
    }
}
