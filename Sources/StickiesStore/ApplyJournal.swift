import CryptoKit
import Foundation
import StickiesFormat

/// A record, on disk, of an apply that has started and not yet finished (#70).
///
/// `ApplyCoordinator`'s rollback and relaunch happen inside its process, so they
/// hold only while that process lives. Killed, crashed, logged out or powered
/// off between quitting Stickies and relaunching it, it used to leave a
/// container written partway, a backup nobody would restore, and Stickies quit
/// with nothing saying who had quit it. The record is written before the quit,
/// names the backup once there is one, and is removed after the relaunch; the
/// next process to take the `WriterLock` finds it and deals with it first.
///
/// Only ever read or written by a holder of the `WriterLock`.
public struct ApplyJournal: Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var startedAt: Date
        public var pid: Int32
        public var command: String
        /// Whether that apply quit Stickies, and so owes it a relaunch.
        public var quitStickies: Bool
        /// Set once the container has been copied, which is before anything in
        /// it is written. `nil` means nothing was written.
        public var backupName: String?
        /// Each note being written, with a digest of the package it was to get.
        public var writing: [String: String]
        public var removing: [String]

        public var label: String {
            "an apply begun \(startedAt.formatted(date: .abbreviated, time: .standard)) by \(command) (pid \(pid))"
        }
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public static func forHome(_ home: URL = ContainerLocator.currentHomeDirectory) -> ApplyJournal {
        ApplyJournal(
            url: ContainerLocator.applicationSupportDirectory(homeDirectory: home)
                .appending(path: "apply-in-progress.plist", directoryHint: .notDirectory)
        )
    }

    public struct UnreadableRecord: Error, CustomStringConvertible {
        public let reason: String
        public var description: String { "a record of an unfinished apply is there but cannot be read: \(reason)" }
    }

    /// `nil` when no apply is unfinished.
    public func read() throws -> Entry? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        do {
            return try PropertyListDecoder().decode(Entry.self, from: data)
        } catch {
            throw UnreadableRecord(reason: error.localizedDescription)
        }
    }

    func begin(quitting: Bool, _ request: ApplyRequest) throws -> Entry {
        let entry = Entry(
            startedAt: Date(),
            pid: getpid(),
            command: currentCommandLine(),
            quitStickies: quitting,
            backupName: nil,
            writing: Dictionary(
                request.notes.map { ($0.id.rawValue, Self.digest($0.package)) },
                uniquingKeysWith: { _, last in last }
            ),
            removing: request.removing.map(\.rawValue)
        )
        try write(entry)
        return entry
    }

    func write(_ entry: Entry) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try encoder.encode(entry).write(to: url, options: .atomic)
    }

    public func clear() throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {}
    }

    /// Over every file in the package, in name order, so the same package
    /// always gives the same digest.
    static func digest(_ package: NotePackage) -> String {
        var hash = SHA256()
        for name in package.files.keys.sorted() {
            hash.update(data: Data(name.utf8))
            hash.update(data: Data([0]))
            let contents = package.files[name] ?? Data()
            hash.update(data: Data(String(contents.count).utf8))
            hash.update(data: Data([0]))
            hash.update(data: contents)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// What the next process found, and did, about an apply that never finished.
public struct InterruptedApply: Hashable, Sendable, CustomStringConvertible {
    public enum Action: Hashable, Sendable {
        /// The container was put back from that apply's backup.
        case rolledBack(backup: String)
        /// It ended before writing anything.
        case nothingWritten
        /// Left exactly as that apply left it.
        case leftAsIs(LeftBecause, backup: String?)
        /// A dry run: found, and not acted on.
        case pending
    }

    public enum LeftBecause: Hashable, Sendable {
        /// Stickies is running, so it may hold edits made since; putting the
        /// container back could lose them.
        case stickiesOpenedSince
        /// The container differs from before the apply in ways the apply did
        /// not make.
        case changedSince
        case backupGone
    }

    public let entry: ApplyJournal.Entry
    public let action: Action
    /// Set when it had quit Stickies and Stickies was reopened now.
    public var relaunched = false
    public var relaunchFailure: String?

    public var description: String {
        var sentence = "\(entry.label) did not finish — the process ended between quitting Stickies and reopening it. "
        let backups = "~/Library/Application Support/StickiesSync/Backups/"
        switch action {
        case .rolledBack(let backup):
            sentence += "The container was put back as it was before it, from backup \(backup), and any notes it was writing are applied again by this pass."
        case .nothingWritten:
            sentence += "It had not written anything."
        case .leftAsIs(let reason, let backup):
            switch reason {
            case .stickiesOpenedSince:
                sentence += "Stickies has been opened since, so the container is left as that apply left it, which sync repairs."
            case .changedSince:
                sentence += "The container has changed since in ways that apply did not make, so it is left as it is, which sync repairs."
            case .backupGone:
                sentence += "Its backup is gone, so the container is left as that apply left it, which sync repairs."
            }
            if let backup, reason != .backupGone {
                sentence += " The container from before it is backup \(backup) in \(backups)."
            }
        case .pending:
            sentence += "A real pass deals with it before anything else."
        }
        if relaunched {
            sentence += " Stickies, which it had quit, was reopened."
        } else if let relaunchFailure {
            sentence += " It had quit Stickies, and reopening it failed: \(relaunchFailure)."
        }
        return sentence
    }
}

/// `stickiesctl sync --watch`, as the process was started, for a person to
/// recognise later.
func currentCommandLine() -> String {
    let arguments = ProcessInfo.processInfo.arguments
    return ([URL(filePath: arguments.first ?? "?").lastPathComponent] + arguments.dropFirst())
        .joined(separator: " ")
}
