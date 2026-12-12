import Foundation

/// When a watching agent interrupts a person, rather than writing to a log
/// nobody reads (#76).
///
/// The mini's agent failed every pass for three months in 2026 and the only
/// thing that said so was the log. `doctor` (#71) answers the question once
/// someone asks it; this is for the months when nobody does. It is a macOS
/// notification, posted twice at most per failing streak: once when passes have
/// failed for `threshold`, and once when one completes again. Nothing for
/// warnings, which `doctor` and the log carry, and nothing while a failure
/// merely persists — a notification that repeats is one people learn to
/// dismiss unread, which is the log's problem again.
///
/// Judged from the `PassRecord` rather than the agent's memory, so the hour is
/// counted from when passes really started failing, across a reboot or a crash,
/// and "said once" holds across them too. "Failing" means what `doctor` means:
/// a pass that threw, or one that completed without publishing.
public enum FailureAlert {
    /// An hour clears the ten-minute ceiling of a failing agent's backoff (#61)
    /// several times over, and the transient failures seen in practice — a
    /// writer lock held through a long pass, a folder briefly absent while
    /// iCloud catches up — end well inside it. Against three months unread,
    /// an hour late is not late.
    public static let threshold: TimeInterval = 3600

    public enum Notice: Equatable, Sendable {
        case failing(since: Date, reason: String)
        case recovered(failingSince: Date?)
    }

    /// `before` is the record as a pass found it, `after` as it left it.
    public static func notice(before: PassRecord?, after: PassRecord?, now: Date) -> Notice? {
        if let after, let reason = after.failure, let since = after.failingSince {
            guard after.alertedAt == nil, now.timeIntervalSince(since) >= threshold else { return nil }
            return .failing(since: since, reason: reason)
        }
        guard let before, before.alertedAt != nil, let after, after.failure == nil else { return nil }
        return .recovered(failingSince: before.failingSince)
    }
}

extension FailureAlert.Notice {
    public var title: String { "StickiesSync" }

    public var subtitle: String {
        switch self {
        case .failing: "Notes have stopped syncing on this Mac"
        case .recovered: "Notes are syncing again"
        }
    }

    /// The reason is the record's own, already one line (`PassRecordStore.describe`);
    /// shortened here because Notification Center shows a few lines at most and
    /// `doctor` has the rest.
    public var body: String {
        switch self {
        case .failing(let since, let reason):
            let short = reason.count > 160 ? reason.prefix(159) + "…" : Substring(reason)
            return "Every pass since \(Self.when(since)) has failed: \(short) "
                + "Run `stickiesctl doctor` for more."
        case .recovered(let since):
            guard let since else { return "Passes on this Mac are succeeding again." }
            return "Passes on this Mac are succeeding again, after failing since \(Self.when(since))."
        }
    }

    /// With the date, because a recovery can come days after the failure began.
    private static func when(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Somewhere a notice can be shown. A protocol so tests never post to the
/// Notification Center of the Mac running them, and so the Milestone 6 menu bar
/// app can post its own way.
public protocol Notifying: Sendable {
    func post(title: String, subtitle: String, body: String) throws
}

/// Posts through `osascript`'s `display notification`.
///
/// Measured on 2026-12-12 under macOS 27: from a launchd job in the user's
/// session it appeared both times it was tried, with no permission prompt.
/// The alternative, `UNUserNotificationCenter`, needs an app
/// bundle to own the permission, which a bare executable in `~/bin` is not.
/// The text travels as arguments rather than inside the script, so nothing in a
/// failure reason can be read as AppleScript.
public struct ScriptNotifier: Notifying {
    public struct Failed: Error, CustomStringConvertible {
        public let status: Int32
        public var description: String { "osascript exited with status \(status)" }
    }

    public static let osascript = URL(filePath: "/usr/bin/osascript")

    public init() {}

    public func post(title: String, subtitle: String, body: String) throws {
        let process = Process()
        process.executableURL = Self.osascript
        process.arguments = [
            "-e", "on run argv",
            "-e", "display notification (item 1 of argv) with title (item 2 of argv) subtitle (item 3 of argv)",
            "-e", "end run",
            body, title, subtitle,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failed(status: process.terminationStatus) }
    }
}

/// Reads the record a pass left, posts what `FailureAlert` decides, and marks
/// the record so it is not posted again.
public struct FailureAlerter: Sendable {
    public enum Event: Equatable, Sendable {
        case posted(FailureAlert.Notice)
        case notPosted(FailureAlert.Notice, reason: String)
    }

    private let store: PassRecordStore
    private let notifier: any Notifying

    public init(store: PassRecordStore, notifier: any Notifying) {
        self.store = store
        self.notifier = notifier
    }

    /// The record as it stood before the pass, to be handed to `check`.
    public func recordBeforePass() -> PassRecord? { store.read() }

    /// After a pass. A notice that fails to post is still marked as said:
    /// retrying it every pass would only repeat the failure into the log, and
    /// the caller says it once there instead.
    public func check(before: PassRecord?, now: Date) -> Event? {
        guard let notice = FailureAlert.notice(before: before, after: store.read(), now: now) else { return nil }
        if case .failing = notice { store.markAlerted(at: now) }
        do {
            try notifier.post(title: notice.title, subtitle: notice.subtitle, body: notice.body)
            return .posted(notice)
        } catch {
            return .notPosted(notice, reason: PassRecordStore.describe(error))
        }
    }
}
