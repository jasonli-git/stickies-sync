import Foundation
import StickiesStore

/// What this Mac's last sync passes came to, kept where `doctor` can read it
/// (#71).
///
/// The agent's log says when something goes wrong and then, by design, says
/// nothing (#61): silence there is the absence of complaints, not evidence of
/// syncing. This file turns it into evidence — the last pass that completed,
/// the last attempt of any kind, and the failure in progress if there is one.
/// Rewritten only when what it says changes, or once a minute, so a pass every
/// thirty seconds does not mean a write every thirty seconds.
public struct PassRecord: Codable, Equatable, Sendable {
    /// The last pass that completed and published.
    public var succeededAt: Date?
    /// The warnings that pass carried.
    public var warnings: [String] = []
    /// The last pass of any outcome. A process that has stopped stops moving it.
    public var attemptedAt: Date
    /// Set while passes are failing: since when, and the latest reason.
    public var failingSince: Date?
    public var failure: String?
    /// When a notification said this failing streak had gone on too long
    /// (#76). Kept here rather than in the agent's memory so that an agent
    /// restarted mid-streak — a reboot, a crash — does not say it again.
    /// Cleared with the rest of the streak by the next completed pass; absent
    /// from records written before it existed, which decode as `nil`.
    public var alertedAt: Date?

    public init(
        succeededAt: Date? = nil,
        warnings: [String] = [],
        attemptedAt: Date,
        failingSince: Date? = nil,
        failure: String? = nil,
        alertedAt: Date? = nil
    ) {
        self.succeededAt = succeededAt
        self.warnings = warnings
        self.attemptedAt = attemptedAt
        self.failingSince = failingSince
        self.failure = failure
        self.alertedAt = alertedAt
    }
}

public struct PassRecordStore: Sendable {
    /// How stale `attemptedAt` may be allowed to get by the write throttle.
    public static let refreshInterval: TimeInterval = 60

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public static func forHome(_ home: URL) -> PassRecordStore {
        PassRecordStore(
            url: ContainerLocator.applicationSupportDirectory(homeDirectory: home)
                .appending(path: "last-pass.plist", directoryHint: .notDirectory)
        )
    }

    public func read() -> PassRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(PassRecord.self, from: data)
    }

    public func recordSuccess(at now: Date, warnings: [String]) {
        let next = PassRecord(succeededAt: now, warnings: warnings, attemptedAt: now)
        update(to: next, at: now) { old in old.failure == nil && old.warnings == warnings && old.succeededAt != nil }
    }

    /// One line a person can read. A Foundation error's own description is
    /// its whole userInfo dictionary, over several lines; its localized
    /// description is the sentence.
    ///
    /// `withPath` adds the file the error names, which the sentence gives only
    /// by its last component ("The file “Stickies” couldn’t be opened…"). The
    /// agent's log asks for it; `doctor`, whose line is already long, does not.
    public static func describe(_ error: any Error, withPath: Bool = false) -> String {
        let ns = error as NSError
        let foundation = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain].contains(ns.domain)
        var text = foundation ? ns.localizedDescription : String(describing: error)
        if withPath, foundation, let path = filePath(of: ns), !text.contains(path) {
            text += " (\(path))"
        }
        return text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private static func filePath(of error: NSError) -> String? {
        if let path = error.userInfo[NSFilePathErrorKey] as? String { return path }
        if let url = error.userInfo[NSURLErrorKey] as? URL, url.isFileURL { return url.path(percentEncoded: false) }
        return nil
    }

    public func recordFailure(at now: Date, reason: String) {
        let old = read()
        let next = PassRecord(
            succeededAt: old?.succeededAt,
            warnings: old?.warnings ?? [],
            attemptedAt: now,
            failingSince: old?.failingSince ?? now,
            failure: reason,
            alertedAt: old?.alertedAt
        )
        update(to: next, at: now) { old in old.failure == reason }
    }

    /// Notes that the failing streak in the record has been told to a person.
    /// Written whatever the throttle says: a second notification is the thing
    /// this exists to prevent.
    public func markAlerted(at now: Date) {
        guard var record = read(), record.failure != nil else { return }
        record.alertedAt = now
        write(record)
    }

    /// Never throws: failing to keep the record must not fail the pass it
    /// records. `doctor` then sees the record go stale, which is true.
    private func update(to next: PassRecord, at now: Date, sameAsBefore: (PassRecord) -> Bool) {
        if let old = read(), sameAsBefore(old), now.timeIntervalSince(old.attemptedAt) < Self.refreshInterval {
            return
        }
        write(next)
    }

    private func write(_ next: PassRecord) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        guard let data = try? encoder.encode(next) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
