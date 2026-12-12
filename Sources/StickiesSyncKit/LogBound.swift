import Foundation

/// Keeps the agent's log under a size limit, by copying it aside and truncating
/// it in place.
///
/// The `launchd` job opens `~/Library/Logs/StickiesSync.log` once, for the life
/// of the process, as its stdout and stderr. Nothing else ever bounded it, and on
/// 2026-12-12 it was 131 MB. Two ways to bound it were rejected:
///
/// - **A `newsyslog.d` drop-in.** It needs root to install, which nothing else
///   in this project does, and it rotates by renaming. A rename moves the open
///   file with it, so the agent would go on writing into the rotated copy and
///   the fresh file would stay empty until the next restart.
/// - **Rotating by rename from inside the agent.** The same problem: the
///   descriptors are `launchd`'s, opened before this process existed, and there
///   is no reopening them onto a new file.
///
/// What works is truncation, which keeps the file and so keeps the descriptor.
/// `launchd` opens with `O_APPEND`, so the next write after a truncation lands at
/// the new end, offset zero. That is what restored the real log by hand on
/// 2026-12-12; this type does it on purpose, after first copying the contents to
/// `previousURL` so that one generation of history survives.
///
/// The cost is a window between the copy and the truncation in which a line
/// written would be lost. Only the agent writes this file, and it calls this
/// between passes on its one serial queue, so nothing is writing then.
public struct LogBound: Sendable {
    /// Room for months of an agent that only speaks when something happens,
    /// which since #61 includes a failure that lasts for months.
    public static let defaultLimit = 5 * 1024 * 1024

    public let url: URL
    public let limit: Int

    public init(url: URL, limit: Int = LogBound.defaultLimit) {
        self.url = url
        self.limit = limit
    }

    /// `StickiesSync.log.1` — the one previous generation kept.
    public var previousURL: URL {
        url.deletingLastPathComponent().appending(
            path: url.lastPathComponent + ".1",
            directoryHint: .notDirectory
        )
    }

    /// A bound that was applied: how big the log had grown.
    public struct Rotation: Equatable, Sendable {
        public let bytes: Int
    }

    /// Whether `descriptor` is open on this very file.
    ///
    /// The guard that keeps a `sync --watch` run from a terminal, or redirected
    /// somewhere the user chose, from having its output truncated: only the
    /// process writing *this* file through that descriptor bounds it. Compared by
    /// device and inode rather than by path, because a descriptor has no
    /// trustworthy path and a path can name a different file than the one open.
    public func isWritten(through descriptor: Int32) -> Bool {
        var open = stat()
        var named = stat()
        guard fstat(descriptor, &open) == 0,
            stat(url.path(percentEncoded: false), &named) == 0
        else { return false }
        return open.st_dev == named.st_dev && open.st_ino == named.st_ino
    }

    /// Copies the log to `previousURL`, replacing what was there, and truncates
    /// it to empty — but only once it has grown past `limit`. Returns what was
    /// done, or `nil` if nothing needed doing.
    public func enforce(fileManager: FileManager = .default) throws -> Rotation? {
        let path = url.path(percentEncoded: false)
        guard fileManager.fileExists(atPath: path) else { return nil }

        let bytes = (try fileManager.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        guard bytes > limit else { return nil }

        if fileManager.fileExists(atPath: previousURL.path(percentEncoded: false)) {
            try fileManager.removeItem(at: previousURL)
        }
        try fileManager.copyItem(at: url, to: previousURL)

        // Truncated through a handle on the same file, never replaced: the
        // descriptor `launchd` holds has to go on pointing at it.
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)

        return Rotation(bytes: bytes)
    }
}
