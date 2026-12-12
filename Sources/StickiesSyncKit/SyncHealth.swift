import Foundation
import StickiesStore
import SyncEngine

/// Whether syncing is happening, as opposed to merely not failing (#71).
///
/// Judged here rather than in the CLI for #8's reason: `doctor` and a future
/// menu bar app must reach the same verdict from the same facts.
public enum SyncHealth {
    /// A pass runs at least every thirty seconds while the agent is up, and
    /// at most every ten minutes while it is failing (#61). Past this, nothing
    /// is running.
    public static let staleAfter: TimeInterval = 15 * 60

    /// A peer this long without a completed pass is worth a word: it may be
    /// asleep or off, or its agent may have stopped, and only that Mac knows.
    public static let quietPeerAfter: TimeInterval = 24 * 3600

    /// This Mac's own syncing, from its `PassRecord`.
    public static func judge(
        _ record: PassRecord?,
        agentInstalled: Bool,
        lastWake: Date?,
        now: Date
    ) -> Diagnostic {
        let name = "syncing here"
        guard let record else {
            return agentInstalled
                ? Diagnostic(name: name, status: .warning, detail: "no pass recorded yet; the agent keeps a record from this version on")
                : Diagnostic(name: name, status: .ok, detail: "no pass recorded, and no agent installed: this Mac syncs only by hand")
        }

        let sinceAttempt = now.timeIntervalSince(record.attemptedAt)
        // Asleep, nothing runs; just woken, the next pass is seconds away.
        let wokeSince = lastWake.map { $0 > record.attemptedAt && now.timeIntervalSince($0) < staleAfter } ?? false
        let stale = sinceAttempt > staleAfter && !wokeSince

        if let failure = record.failure, let since = record.failingSince {
            var detail = "passes have failed since \(clock(since)) (\(ago(since, now))): \(failure)"
            if let succeeded = record.succeededAt {
                detail += "; the last that completed was \(ago(succeeded, now))"
            }
            if stale { detail += "; and none has been tried for \(duration(sinceAttempt))" }
            return Diagnostic(name: name, status: .failure, detail: detail)
        }

        let last = record.succeededAt ?? record.attemptedAt
        if stale {
            return agentInstalled
                ? Diagnostic(
                    name: name, status: .failure,
                    detail: "no pass for \(duration(sinceAttempt)) — the agent does not seem to be running; `stickiesctl agent status` says more"
                )
                : Diagnostic(name: name, status: .ok, detail: "last pass \(ago(last, now)), by hand; no agent installed")
        }
        if let first = record.warnings.first {
            return Diagnostic(
                name: name, status: .warning,
                detail: "last pass \(ago(last, now)), with \(record.warnings.count) warning(s): \(first)"
            )
        }
        return Diagnostic(name: name, status: .ok, detail: "last pass \(ago(last, now))")
    }

    public struct Peer: Sendable {
        public let device: DeviceID
        public let name: String
        public let heartbeat: SealedChannel.Heartbeat

        public init(device: DeviceID, name: String, heartbeat: SealedChannel.Heartbeat) {
            self.device = device
            self.name = name
            self.heartbeat = heartbeat
        }
    }

    /// One line per other Mac. Never a failure: a Mac that is switched off is
    /// not broken, and only it can say whether it is.
    public static func judge(peers: [Peer], now: Date) -> [Diagnostic] {
        // A Mac that lost its sync database publishes under a new identifier
        // and leaves the old subtree behind; its name is the giveaway.
        var newest: [String: Date] = [:]
        for peer in peers {
            if case .at(let date) = peer.heartbeat { newest[peer.name] = max(newest[peer.name] ?? date, date) }
        }

        return peers.map { peer in
            let name = "peer \(peer.name)"
            switch peer.heartbeat {
            case .at(let date):
                if let latest = newest[peer.name], latest > date {
                    return Diagnostic(
                        name: name, status: .ok,
                        detail: "an earlier identity of \(peer.name) (\(peer.device)), no longer in use"
                    )
                }
                let age = now.timeIntervalSince(date)
                if age > quietPeerAfter {
                    return Diagnostic(
                        name: name, status: .warning,
                        detail: "last completed a pass \(ago(date, now)) — asleep or switched off, or its agent has stopped; `stickiesctl doctor` on it says which"
                    )
                }
                return Diagnostic(
                    name: name, status: .ok,
                    detail: age < 3600 ? "completed a pass within the last hour" : "last completed a pass \(ago(date, now))"
                )
            case .none:
                return Diagnostic(
                    name: name, status: .warning,
                    detail: "has never said when it last synced — it runs a version from before this check, or has not completed a pass since upgrading"
                )
            case .downloading:
                return Diagnostic(name: name, status: .ok, detail: "its heartbeat is not downloaded to this Mac yet; asked for it")
            case .unreadable(let reason):
                return Diagnostic(name: name, status: .warning, detail: "cannot read its heartbeat: \(reason)")
            }
        }
    }

    /// The time of the most recent wake from sleep, from `kern.waketime`.
    public static func lastWake() -> Date? {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.waketime", &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000)
    }

    static func ago(_ date: Date, _ now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        return seconds < 60 ? "just now" : "\(duration(seconds)) ago"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        switch seconds {
        case ..<60: "\(Int(seconds)) s"
        case ..<7200: "\(Int(seconds / 60)) min"
        case ..<172_800: "\(Int(seconds / 3600)) h"
        default: "\(Int(seconds / 86400)) days"
        }
    }

    private static func clock(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}
