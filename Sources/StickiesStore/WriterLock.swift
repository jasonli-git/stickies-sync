import Foundation

/// One process at a time may change this Mac's notes or its sync database.
///
/// Every guard `ApplyCoordinator` has — the frontmost check, quitting and
/// relaunching only what it quit — works within one process, so a hand-run
/// `stickiesctl import` and the installed agent could both be inside an apply at
/// once, each having quit Stickies and each writing. A scan reading the container
/// while another process writes it could also record a half-written container as
/// the user's edit. Until this lock, stopping the agent first was a procedure
/// rather than a guard (#69).
///
/// An advisory `flock(2)` on a file in Application Support. The kernel releases
/// it when the holder exits, however it exits, so there is never a stale lock to
/// clear by hand; the file itself is left in place and is empty between holders.
/// Two opens of the file conflict even within one process, since `flock` belongs
/// to the open file description — which is what lets the tests hold it.
public struct WriterLock: Sendable {
    /// Long enough for any pass, including a ten-second wait for Stickies to quit
    /// and its relaunch; short enough that a hung holder is reported rather than
    /// waited on forever.
    public static let defaultPatience: TimeInterval = 30

    /// Who holds the lock, as the holder wrote it on acquiring.
    public struct Holder: Hashable, Sendable, CustomStringConvertible {
        public let pid: Int32
        public let command: String
        public let since: Date

        public var description: String {
            "\(command) (pid \(pid)), since \(since.formatted(date: .omitted, time: .standard))"
        }
    }

    public struct Busy: Error, Hashable, CustomStringConvertible {
        public let holder: Holder?
        public let waited: TimeInterval

        public var description: String {
            let who = holder.map { "another process — \($0) —" } ?? "another process"
            return "\(who) is changing this Mac's notes or sync database and has not "
                + "finished after \(Int(waited)) s, so nothing was done"
                + (holder.map { "; if pid \($0.pid) is stuck, quitting it releases the lock" } ?? "")
        }
    }

    public let url: URL
    public let patience: TimeInterval

    public init(url: URL, patience: TimeInterval = defaultPatience) {
        self.url = url
        self.patience = patience
    }

    public static func forHome(_ home: URL = ContainerLocator.currentHomeDirectory) -> WriterLock {
        WriterLock(
            url: ContainerLocator.applicationSupportDirectory(homeDirectory: home)
                .appending(path: "writer.lock", directoryHint: .notDirectory)
        )
    }

    /// Runs `body` holding the lock, waiting up to `patience` for it.
    /// `whileWaiting` is called once, if the lock is held when asked for, so a
    /// person at a terminal knows why nothing is happening.
    public func holding<T>(
        whileWaiting: ((Holder?) -> Void)? = nil,
        _ body: () throws -> T
    ) throws -> T {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let fd = open(url.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSFilePathErrorKey: url.path(percentEncoded: false),
                NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO),
            ])
        }
        defer { close(fd) }

        try acquire(fd, whileWaiting: whileWaiting)
        defer {
            ftruncate(fd, 0)
            flock(fd, LOCK_UN)
        }
        record(in: fd)
        return try body()
    }

    private func acquire(_ fd: Int32, whileWaiting: ((Holder?) -> Void)?) throws {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return }
        guard errno == EWOULDBLOCK else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        whileWaiting?(Self.holder(in: fd))

        let start = Date()
        while Date().timeIntervalSince(start) < patience {
            Thread.sleep(forTimeInterval: 0.1)
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return }
        }
        throw Busy(holder: Self.holder(in: fd), waited: patience)
    }

    /// One line, `pid<TAB>seconds-since-1970<TAB>command`, for whoever is kept
    /// waiting to name.
    private func record(in fd: Int32) {
        let arguments = ProcessInfo.processInfo.arguments
        let command = ([URL(filePath: arguments.first ?? "?").lastPathComponent] + arguments.dropFirst())
            .joined(separator: " ")
        let line = "\(getpid())\t\(Int(Date().timeIntervalSince1970))\t\(command)\n"
        ftruncate(fd, 0)
        _ = line.withCString { pwrite(fd, $0, strlen($0), 0) }
    }

    static func holder(in fd: Int32) -> Holder? {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = pread(fd, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        let fields = String(decoding: buffer[..<count], as: UTF8.self)
            .trimmingCharacters(in: .newlines)
            .split(separator: "\t", maxSplits: 2)
        guard fields.count == 3, let pid = Int32(fields[0]), let seconds = TimeInterval(fields[1]) else {
            return nil
        }
        return Holder(pid: pid, command: String(fields[2]), since: Date(timeIntervalSince1970: seconds))
    }
}
