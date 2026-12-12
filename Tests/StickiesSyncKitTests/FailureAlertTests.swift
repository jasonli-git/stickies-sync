import Foundation
import Testing

@testable import StickiesSyncKit

/// Records what would have been posted, so no test touches this Mac's
/// Notification Center.
private final class RecordingNotifier: Notifying, @unchecked Sendable {
    struct Failure: Error {}

    private let lock = NSLock()
    private var _posted: [String] = []
    let fails: Bool

    init(fails: Bool = false) { self.fails = fails }

    var posted: [String] { lock.withLock { _posted } }

    func post(title: String, subtitle: String, body: String) throws {
        if fails { throw Failure() }
        lock.withLock { _posted.append(subtitle) }
    }
}

@Suite("Notifying a person when syncing stops")
struct FailureAlertTests {
    private let start = Date(timeIntervalSince1970: 1_770_000_000)
    private func at(minutes m: Double) -> Date { start.addingTimeInterval(m * 60) }

    private func store() throws -> PassRecordStore {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "FailureAlertTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return PassRecordStore(url: directory.appending(path: "last-pass.plist", directoryHint: .notDirectory))
    }

    private func failing(since: Double, alerted: Double? = nil) -> PassRecord {
        PassRecord(
            attemptedAt: at(minutes: since), failingSince: at(minutes: since),
            failure: "permission denied", alertedAt: alerted.map { at(minutes: $0) }
        )
    }

    private let succeeded = PassRecord(succeededAt: Date(timeIntervalSince1970: 1_770_100_000), attemptedAt: Date(timeIntervalSince1970: 1_770_100_000))

    // MARK: - The decision

    @Test("Failing for under an hour says nothing; at an hour, it says so once")
    func oneHour() {
        #expect(FailureAlert.notice(before: nil, after: failing(since: 0), now: at(minutes: 59)) == nil)
        #expect(
            FailureAlert.notice(before: nil, after: failing(since: 0), now: at(minutes: 60))
                == .failing(since: start, reason: "permission denied")
        )
        #expect(FailureAlert.notice(before: nil, after: failing(since: 0, alerted: 60), now: at(minutes: 600)) == nil)
    }

    @Test("Recovery is said only for a streak that was")
    func recoveryOnlyAfterAnAlert() {
        #expect(
            FailureAlert.notice(before: failing(since: 0, alerted: 60), after: succeeded, now: at(minutes: 700))
                == .recovered(failingSince: start)
        )
        #expect(FailureAlert.notice(before: failing(since: 0), after: succeeded, now: at(minutes: 30)) == nil)
        #expect(FailureAlert.notice(before: succeeded, after: succeeded, now: at(minutes: 700)) == nil)
    }

    @Test("Warnings are never a notification, however long they last")
    func warningsAreNot() {
        let warned = PassRecord(succeededAt: start, warnings: ["a peer this vault cannot open"], attemptedAt: at(minutes: 600))
        #expect(FailureAlert.notice(before: warned, after: warned, now: at(minutes: 6000)) == nil)
    }

    @Test("The text says why, briefly, on one line, and where to look next")
    func text() {
        let long = String(repeating: "x", count: 500)
        let body = FailureAlert.Notice.failing(since: start, reason: long).body
        #expect(body.contains("stickiesctl doctor"))
        #expect(body.count < 300)
        #expect(!body.contains("\n"))
        #expect(FailureAlert.Notice.failing(since: start, reason: "permission denied").body.contains("permission denied"))
    }

    // MARK: - Through the record

    @Test("A streak is posted once at an hour, never while it persists, and once on recovery")
    func wholeStreak() throws {
        let store = try store()
        let notifier = RecordingNotifier()
        let alerter = FailureAlerter(store: store, notifier: notifier)

        func pass(at minutes: Double, fails: Bool) -> FailureAlerter.Event? {
            let before = alerter.recordBeforePass()
            if fails {
                store.recordFailure(at: at(minutes: minutes), reason: "permission denied")
            } else {
                store.recordSuccess(at: at(minutes: minutes), warnings: [])
            }
            return alerter.check(before: before, now: at(minutes: minutes))
        }

        #expect(pass(at: 0, fails: false) == nil)
        #expect(pass(at: 1, fails: true) == nil)
        #expect(pass(at: 30, fails: true) == nil)
        #expect(pass(at: 61, fails: true) == .posted(.failing(since: at(minutes: 1), reason: "permission denied")))
        #expect(store.read()?.alertedAt == at(minutes: 61))
        // Inside the record's write throttle, and well past it: neither repeats.
        #expect(pass(at: 61.5, fails: true) == nil)
        #expect(pass(at: 600, fails: true) == nil)
        #expect(pass(at: 601, fails: false) == .posted(.recovered(failingSince: at(minutes: 1))))
        #expect(pass(at: 602, fails: false) == nil)
        #expect(notifier.posted == ["Notes have stopped syncing on this Mac", "Notes are syncing again"])

        // A new streak is a new notification.
        #expect(pass(at: 700, fails: true) == nil)
        #expect(pass(at: 760, fails: true) == .posted(.failing(since: at(minutes: 700), reason: "permission denied")))
    }

    @Test("An agent restarted mid-streak does not say it again")
    func restartRemembers() throws {
        let store = try store()
        store.recordFailure(at: at(minutes: 0), reason: "permission denied")
        let first = FailureAlerter(store: store, notifier: RecordingNotifier())
        #expect(first.check(before: nil, now: at(minutes: 60)) != nil)

        let notifier = RecordingNotifier()
        let restarted = FailureAlerter(store: store, notifier: notifier)
        let before = restarted.recordBeforePass()
        store.recordFailure(at: at(minutes: 65), reason: "permission denied")
        #expect(restarted.check(before: before, now: at(minutes: 65)) == nil)
        #expect(notifier.posted.isEmpty)
    }

    @Test("A notification that cannot be posted is reported, and not retried")
    func postingFails() throws {
        let store = try store()
        let alerter = FailureAlerter(store: store, notifier: RecordingNotifier(fails: true))
        store.recordFailure(at: at(minutes: 0), reason: "permission denied")

        guard case .notPosted = alerter.check(before: nil, now: at(minutes: 60)) else {
            Issue.record("expected a failure to post")
            return
        }
        #expect(alerter.check(before: store.read(), now: at(minutes: 70)) == nil)
    }

    @Test("A record from before alerts existed reads as not yet alerted")
    func olderRecordDecodes() throws {
        let store = try store()
        let old: [String: Any] = [
            "attemptedAt": at(minutes: 90), "failingSince": at(minutes: 0), "failure": "permission denied", "warnings": [String](),
        ]
        try PropertyListSerialization.data(fromPropertyList: old, format: .xml, options: 0).write(to: store.url)

        let record = try #require(store.read())
        #expect(record.alertedAt == nil)
        #expect(FailureAlert.notice(before: nil, after: record, now: at(minutes: 90)) != nil)
    }
}
