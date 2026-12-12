import Foundation
import StickiesFormat

/// Notes to install and notes to delete.
public struct ApplyRequest: Hashable, Sendable {
    public var notes: [StickyNote]
    public var removing: [StickyID]

    public init(notes: [StickyNote] = [], removing: [StickyID] = []) {
        self.notes = notes
        self.removing = removing
    }

    public var isEmpty: Bool {
        notes.isEmpty && removing.isEmpty
    }
}

/// What an apply did, including the parts a caller has to be told about rather
/// than infer: whether Stickies was interrupted, and whether it came back.
public struct ApplyOutcome: Hashable, Sendable {
    public var written: [StickyID] = []
    public var removed: [StickyID] = []
    public var backupName: String?
    public var didQuitStickies = false
    public var didRelaunchStickies = false
    public var warnings: [String] = []
    public var wasDryRun = false
}

public enum ApplyRefusal: Error, Equatable, CustomStringConvertible {
    /// Stickies is in front and this Mac was used within `inUseWindow`: the
    /// user may be typing in it. Nothing was done (#78).
    case stickiesInUse
    /// The request would write over or delete a note whose existing package
    /// could not be read — content we would destroy without ever having seen it.
    /// Nothing was written; Stickies is as it was.
    case wouldTouchUnreadableNotes([String])
    case stickiesWouldNotQuit(timeout: TimeInterval)
    /// The write failed and the container was put back from its backup.
    case rolledBack(underlying: String, backupName: String)
    /// The write failed and so did the restore. The backup is still on disk and
    /// is named here, because at this point a person has to look.
    case rollbackFailed(underlying: String, rollbackError: String, backupName: String)
    /// Stickies was started again — by hand, or by something else — after it
    /// was quit and before the write had finished. It read the container as it
    /// was and will save that back over anything written now, so nothing is
    /// left written; the next pass tries again (#73).
    case stickiesOpenedDuringApply
    /// Stickies has never run on this Mac, so its container does not exist.
    /// macOS creates it on the app's first launch, and one made by hand is a
    /// guess at what that launch would have made; so nothing is written until
    /// the person opens Stickies once. Nothing was done.
    case stickiesNeverOpened

    public var description: String {
        switch self {
        case .stickiesInUse:
            "Stickies is in front and this Mac is in use — you may be typing in it, so nothing was changed; "
                + "it goes ahead once the Mac has been idle for \(Int(ApplyCoordinator.inUseWindow / 60)) minutes "
                + "or Stickies is not in front"
        case .wouldTouchUnreadableNotes(let reasons):
            "these notes cannot be read, so overwriting or deleting them would destroy "
                + "content never seen; nothing was written:\n  " + reasons.joined(separator: "\n  ")
        case .stickiesWouldNotQuit(let timeout):
            "Stickies did not quit within \(timeout)s — it may have an unsaved note or a sheet open"
        case .rolledBack(let underlying, let backupName):
            "the write failed (\(underlying)); the container was restored from backup \(backupName)"
        case .rollbackFailed(let underlying, let rollbackError, let backupName):
            "the write failed (\(underlying)) AND the restore failed (\(rollbackError)). "
                + "The container may be inconsistent. The backup is intact at \(backupName)"
        case .stickiesOpenedDuringApply:
            "Stickies was opened while notes were being written into it, so nothing was left written; "
                + "the next pass tries again"
        case .stickiesNeverOpened:
            "Stickies has never been opened on this Mac, so there is nowhere to put notes yet; "
                + "open Stickies once, and the next pass brings them in"
        }
    }
}

/// Puts notes into the Stickies container safely.
///
/// The order of operations is the whole design, and it is not the obvious one.
/// Stickies autosaves as it quits, so the container is only current *after* it
/// has gone — which means reading and backing up have to happen after the quit,
/// not before. Only the in-use check runs first, because it is the one
/// refusal worth making without disturbing anything.
///
/// ```
/// in use?     -> refuse, nothing touched
/// quit Stickies (it flushes its notes on the way out)
/// read + validate  -> refuse: relaunch first, leave the Mac as we found it
/// back up the container
/// write            -> on failure: restore, relaunch, report the rollback
/// relaunch, but only if we were the one who quit it
/// ```
public struct ApplyCoordinator {
    public static let defaultQuitTimeout: TimeInterval = 10

    /// How recently the keyboard or mouse must have been used for a frontmost
    /// Stickies to count as in use (#78). Long enough to cover a pause to think
    /// mid-sentence; short enough that a Mac left with Stickies in front
    /// receives notes within minutes rather than never.
    public static let inUseWindow: TimeInterval = 120

    /// Whether quitting Stickies now would interrupt someone using it. Front
    /// and recently used, or front and the idle time unreadable — the old rule,
    /// kept as the fallback because it can only ever wait too long.
    public static func isInUse(_ state: StickiesRunState, secondsSinceInput: TimeInterval?) -> Bool {
        guard case .running(frontmost: true) = state else { return false }
        guard let idle = secondsSinceInput else { return true }
        return idle < inUseWindow
    }
    public static let defaultBackupRetention = 10

    private let directory: StickiesDirectory
    private let reader: StickiesReader
    private let writer: ContainerWriter
    private let backups: ContainerBackupStore
    private let processControl: any StickiesProcessControlling
    private let quitTimeout: TimeInterval
    private let backupRetention: Int
    /// `nil` only in tests that are not about interruption.
    private let journal: ApplyJournal?

    public init(
        directory: StickiesDirectory,
        reader: StickiesReader,
        writer: ContainerWriter,
        backups: ContainerBackupStore,
        processControl: any StickiesProcessControlling,
        quitTimeout: TimeInterval = defaultQuitTimeout,
        backupRetention: Int = defaultBackupRetention,
        journal: ApplyJournal? = nil
    ) {
        self.journal = journal
        self.directory = directory
        self.reader = reader
        self.writer = writer
        self.backups = backups
        self.processControl = processControl
        self.quitTimeout = quitTimeout
        self.backupRetention = backupRetention
    }

    public static func forHome(
        _ homeDirectory: URL = ContainerLocator.currentHomeDirectory,
        processControl: any StickiesProcessControlling = StickiesProcessControl(),
        fileManager: FileManager = .default
    ) -> ApplyCoordinator {
        ApplyCoordinator(
            directory: ContainerLocator.stickiesDirectory(homeDirectory: homeDirectory),
            reader: StickiesReader.forHome(homeDirectory, fileManager: fileManager),
            writer: ContainerWriter.forHome(homeDirectory, fileManager: fileManager),
            backups: ContainerBackupStore.forHome(homeDirectory, fileManager: fileManager),
            processControl: processControl,
            journal: .forHome(homeDirectory)
        )
    }

    /// A dry run reads and validates but neither quits Stickies nor writes. It
    /// therefore reports against the container as it stands right now, which is
    /// not quite what a real apply will see if Stickies is running — the outcome
    /// says so in a warning rather than leaving the caller to work it out.
    public func apply(_ request: ApplyRequest, dryRun: Bool = false) throws -> ApplyOutcome {
        var outcome = ApplyOutcome(wasDryRun: dryRun)
        guard !request.isEmpty else { return outcome }
        if reader.stickiesNeverOpened { throw ApplyRefusal.stickiesNeverOpened }

        if dryRun {
            let snapshot = try reader.read()
            try validate(snapshot, against: request)
            outcome.warnings += warnings(for: snapshot, request: request)
            if processControl.runState().isRunning {
                outcome.warnings.append(
                    "Stickies is running: a real apply would quit it first and re-read the container"
                )
            }
            outcome.written = request.notes.map(\.id)
            outcome.removed = request.removing
            return outcome
        }

        if Self.isInUse(processControl.runState(), secondsSinceInput: processControl.secondsSinceInput()) {
            throw ApplyRefusal.stickiesInUse
        }

        // Ownership: only relaunch what we quit, so an app the user closed
        // deliberately stays closed.
        let wasRunning = processControl.runState().isRunning

        // Recorded before the quit, so a process that dies anywhere from here
        // to the relaunch leaves word of it (#70). Cleared on every path that
        // finishes in this process, since each relaunches what it quit.
        var entry = try journal?.begin(quitting: wasRunning, request)
        do {
            let finished = try applyRecorded(request, wasRunning: wasRunning, entry: &entry, into: &outcome)
            try? journal?.clear()
            return finished
        } catch {
            try? journal?.clear()
            throw error
        }
    }

    private func applyRecorded(
        _ request: ApplyRequest,
        wasRunning: Bool,
        entry: inout ApplyJournal.Entry?,
        into outcome: inout ApplyOutcome
    ) throws -> ApplyOutcome {
        if wasRunning {
            guard processControl.quit(within: quitTimeout) else {
                throw ApplyRefusal.stickiesWouldNotQuit(timeout: quitTimeout)
            }
            outcome.didQuitStickies = true
        }

        let snapshot: StickiesSnapshot
        do {
            snapshot = try reader.read()
            try validate(snapshot, against: request)
        } catch {
            // We interrupted the user for nothing; put Stickies back before
            // surfacing why.
            relaunchIfNeeded(wasRunning, into: &outcome)
            throw error
        }
        outcome.warnings += warnings(for: snapshot, request: request)

        let backup: ContainerBackupStore.Backup
        do {
            backup = try backups.makeBackup(of: directory.root)
            if var recorded = entry {
                recorded.backupName = backup.name
                try journal?.write(recorded)
                entry = recorded
            }
        } catch {
            relaunchIfNeeded(wasRunning, into: &outcome)
            throw error
        }
        outcome.backupName = backup.name

        // Stickies opened since the quit has read the container and will save
        // its copy back over whatever is written now — after which the next
        // reconcile would take the old text for a fresh edit here and send it
        // everywhere. Checked before writing, so usually nothing is written,
        // and after, for a launch during the write itself.
        if processControl.runState().isRunning {
            throw ApplyRefusal.stickiesOpenedDuringApply
        }

        do {
            try writer.apply(
                notes: request.notes,
                removing: request.removing,
                mergingInto: snapshot.savedState
            )
            if processControl.runState().isRunning {
                throw ApplyRefusal.stickiesOpenedDuringApply
            }
        } catch {
            let refusal: ApplyRefusal
            do {
                // A write that failed before changing anything — a read-only
                // container, say — has nothing to undo, and a restore that
                // then fails would report damage that never happened.
                if try !backups.matches(backup, directory.root) {
                    try backups.restore(backup, to: directory.root)
                }
                refusal = error as? ApplyRefusal ?? .rolledBack(
                    underlying: String(describing: error),
                    backupName: backup.name
                )
            } catch let rollbackError {
                refusal = .rollbackFailed(
                    underlying: String(describing: error),
                    rollbackError: String(describing: rollbackError),
                    backupName: backup.name
                )
            }
            if refusal != .stickiesOpenedDuringApply {
                relaunchIfNeeded(wasRunning, into: &outcome)
            }
            throw refusal
        }

        outcome.written = request.notes.map(\.id)
        outcome.removed = request.removing
        relaunchIfNeeded(wasRunning, into: &outcome)

        // Pruning is housekeeping: failing it must not fail an apply that
        // already succeeded.
        do {
            try backups.prune(keeping: backupRetention)
        } catch {
            outcome.warnings.append("could not prune old backups: \(error)")
        }

        return outcome
    }

    /// Refuses precisely where a write could destroy something: a note whose
    /// existing package could not be read and which this request would overwrite
    /// or delete.
    ///
    /// The broader "refuse if anything in the container is unreadable" rule was
    /// tried first and is wrong. An unparseable *state entry* is written back
    /// verbatim (ARCHITECTURE #16), so writing cannot damage it, and refusing
    /// over one would disable sync entirely for a single odd entry — the failure
    /// mode #16 exists to avoid. An unreadable package the request does not touch
    /// is likewise left exactly as it is.
    private func validate(_ snapshot: StickiesSnapshot, against request: ApplyRequest) throws {
        let touched = Set(request.notes.map(\.id)).union(request.removing)
        let blocking = snapshot.unreadableNotes.filter { touched.contains($0.id) }
        guard blocking.isEmpty else {
            throw ApplyRefusal.wouldTouchUnreadableNotes(
                blocking.map { "note \($0.id): \($0.reason)" }
            )
        }
    }

    /// Everything tolerated rather than refused. Each of these is a place the
    /// write deliberately leaves the container alone, and saying so is what
    /// keeps that from looking like an oversight.
    private func warnings(for snapshot: StickiesSnapshot, request: ApplyRequest) -> [String] {
        let touched = Set(request.notes.map(\.id)).union(request.removing)
        return snapshot.unreadableNotes
            .filter { !touched.contains($0.id) }
            .map { "leaving unreadable note \($0.id) alone: \($0.reason)" }
            + snapshot.unreadableStateEntries.map {
                "keeping a window-state entry this version cannot parse, verbatim: \($0)"
            }
            + snapshot.unrecognizedEntries.map {
                "leaving unrecognised container entry alone: \($0)"
            }
    }

    /// Looks for an apply that a process began and never finished (#70), and
    /// settles it before anything else reads or writes the container. Call it
    /// holding the `WriterLock`.
    ///
    /// The record is only ever left by a process that died between quitting
    /// Stickies and relaunching it, and every caller integrates into its
    /// replica only after `apply` returns. So the replica has taken nothing
    /// from that apply, and its backup — the container as Stickies left it on
    /// quitting — is exactly what the replica believes, plus any edits a later
    /// reconcile will record. Putting it back is therefore safe, provided
    /// nothing has touched the container since; the next pass then applies the
    /// same notes again, properly. Where something might have — Stickies is
    /// open, or a note differs in a way the apply would not have made it — the
    /// container is left alone and the backup named. Sync repairs a partial
    /// apply by itself: each note was replaced whole, never halfway.
    ///
    /// Throws, keeping the record, when the container cannot be read or put
    /// back, so the next attempt tries again.
    public func recoverInterruptedApply(dryRun: Bool = false) throws -> InterruptedApply? {
        guard let journal, let entry = try readJournal(journal) else { return nil }
        if dryRun { return InterruptedApply(entry: entry, action: .pending) }

        var found: InterruptedApply
        var mayRelaunch = false
        if processControl.runState().isRunning {
            found = InterruptedApply(entry: entry, action: .leftAsIs(.stickiesOpenedSince, backup: entry.backupName))
        } else if let name = entry.backupName {
            guard let backup = try backups.backups().first(where: { $0.name == name }) else {
                found = InterruptedApply(entry: entry, action: .leftAsIs(.backupGone, backup: name))
                try journal.clear()
                return found
            }
            if try onlyChangedBy(entry, since: backup) {
                try backups.restore(backup, to: directory.root)
                found = InterruptedApply(entry: entry, action: .rolledBack(backup: name))
                mayRelaunch = true
            } else {
                found = InterruptedApply(entry: entry, action: .leftAsIs(.changedSince, backup: name))
            }
        } else {
            found = InterruptedApply(entry: entry, action: .nothingWritten)
            mayRelaunch = true
        }

        // What that process would have done had it lived. Not where anything
        // else could have closed Stickies on purpose since.
        if mayRelaunch, entry.quitStickies {
            do {
                try processControl.launch()
                found.relaunched = true
            } catch {
                found.relaunchFailure = String(describing: error)
            }
        }
        try journal.clear()
        return found
    }

    /// A record that cannot be decoded can still be reported; it is removed,
    /// since nothing more can be done with it.
    private func readJournal(_ journal: ApplyJournal) throws -> ApplyJournal.Entry? {
        do {
            return try journal.read()
        } catch let unreadable as ApplyJournal.UnreadableRecord {
            try journal.clear()
            throw unreadable
        }
    }

    /// Whether every difference between the container now and the backup is
    /// one the interrupted apply was making: a note holding exactly the package
    /// it was writing, or a note it was removing, gone.
    private func onlyChangedBy(_ entry: ApplyJournal.Entry, since backup: ContainerBackupStore.Backup) throws -> Bool {
        // Gone altogether: a restore of our own that was itself interrupted.
        guard FileManager.default.fileExists(atPath: directory.root.path(percentEncoded: false)) else {
            return true
        }
        let now = try reader.read()
        let before = try StickiesReader(directory: StickiesDirectory(root: backup.url)).read()

        let nowNotes = Dictionary(now.notes.map { ($0.id, $0.package) }, uniquingKeysWith: { a, _ in a })
        let beforeNotes = Dictionary(before.notes.map { ($0.id, $0.package) }, uniquingKeysWith: { a, _ in a })
        let ids = Set(nowNotes.keys).union(beforeNotes.keys)
            .union(now.unreadableNoteIDs).union(before.unreadableNoteIDs)

        for id in ids {
            let unreadableNow = now.unreadableNoteIDs.contains(id)
            if unreadableNow != before.unreadableNoteIDs.contains(id) { return false }
            if unreadableNow || nowNotes[id] == beforeNotes[id] { continue }
            if let package = nowNotes[id], entry.writing[id.rawValue] == ApplyJournal.digest(package) { continue }
            if nowNotes[id] == nil, entry.removing.contains(id.rawValue) { continue }
            return false
        }
        return true
    }

    /// A failed relaunch is a warning, not a failure: the notes are already
    /// written, and reporting the apply as failed would invite a retry that
    /// changes nothing.
    private func relaunchIfNeeded(_ wasRunning: Bool, into outcome: inout ApplyOutcome) {
        guard wasRunning else { return }
        do {
            try processControl.launch()
            outcome.didRelaunchStickies = true
        } catch {
            outcome.warnings.append("could not relaunch Stickies: \(error)")
        }
    }
}
