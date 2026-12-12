import CoreGraphics
import Foundation
import StickiesFormat
import Testing

@testable import StickiesStore

/// A process that dies mid-apply cannot be produced inside a test, so these
/// leave behind exactly what one would: the record, the backup, and a container
/// written partway — each package replaced whole, the state file not yet.
@Suite("Interrupted applies")
struct InterruptedApplyTests {
    private func note(_ raw: String, _ text: String) throws -> StickyNote {
        let rtf = Data(#"{\rtf1\ansi\ansicpg1252\cocoartf2870 {\fonttbl\f0\fswiss\fcharset0 Helvetica;}\f0\fs28 TEXT}"#
            .replacingOccurrences(of: "TEXT", with: text).utf8)
        return StickyNote(
            id: try #require(StickyID(rawValue: raw)),
            package: try NotePackage(files: [NotePackage.richTextEntryName: rtf]),
            windowState: try makeWindowState(raw)
        )
    }

    /// Three notes, Stickies not running; then an apply of new text for all three
    /// that dies after writing `written` of them.
    private func interrupted(
        _ home: SyntheticHome,
        written: Int,
        quitStickies: Bool = true,
        removing: [StickyID] = [],
        backedUp: Bool = true
    ) throws -> (before: [String: Data], request: ApplyRequest) {
        try home.createContainer()
        let originals = try ["11", "12", "13"].map { try note($0, "original \($0)") }
        try home.writer().apply(notes: originals, removing: [], mergingInto: SavedStickiesState(notes: []))
        let before = try home.containerContents()

        let request = ApplyRequest(notes: try ["11", "12", "13"].map { try note($0, "incoming \($0)") }, removing: removing)
        var entry = try home.journal().begin(quitting: quitStickies, request)
        guard backedUp else { return (before, request) }
        entry.backupName = try home.backupStore().makeBackup(of: home.stickiesDirectory.root).name
        try home.journal().write(entry)

        let state = try home.reader().read().savedState
        for incoming in request.notes.prefix(written) {
            // The writer's own install, one package at a time; dying before the
            // state file is what leaves it partial.
            try home.writer().apply(notes: [incoming], removing: [], mergingInto: state)
        }
        for id in removing {
            try FileManager.default.removeItem(at: home.stickiesDirectory.packageURL(for: id))
        }
        return (before, request)
    }

    @Test("An apply records itself before quitting Stickies and clears the record after relaunching")
    func applyIsRecordedWhileInFlight() throws {
        try SyntheticHome.run { home in
            try home.createContainer()
            let control = FakeProcessControl(state: .running(frontmost: false))
            var duringQuit: ApplyJournal.Entry?
            control.onQuit = { duringQuit = try? home.journal().read() }

            let outcome = try home.coordinator(processControl: control, journal: home.journal())
                .apply(ApplyRequest(notes: [try note("17", "hello")]))

            #expect(duringQuit?.quitStickies == true)
            #expect(duringQuit?.writing.keys.sorted() == ["17"])
            #expect(outcome.didRelaunchStickies)
            #expect(try home.journal().read() == nil)
        }
    }

    @Test("An apply refused in-process leaves no record behind")
    func refusalClearsTheRecord() throws {
        try SyntheticHome.run { home in
            try home.createContainer()
            let control = FakeProcessControl(state: .running(frontmost: false), refusesToQuit: true)
            #expect(throws: ApplyRefusal.self) {
                try home.coordinator(processControl: control, journal: home.journal())
                    .apply(ApplyRequest(notes: [try note("17", "hello")]))
            }
            #expect(try home.journal().read() == nil)
        }
    }

    @Test("Found with Stickies still quit: the container is put back and Stickies reopened")
    func rollsBackAndRelaunches() throws {
        try SyntheticHome.run { home in
            let (before, _) = try interrupted(home, written: 2)
            #expect(try home.containerContents() != before)
            let control = FakeProcessControl(state: .notRunning)

            let found = try #require(
                try home.coordinator(processControl: control, journal: home.journal()).recoverInterruptedApply()
            )

            guard case .rolledBack = found.action else { Issue.record("\(found.action)"); return }
            #expect(try home.containerContents() == before)
            #expect(found.relaunched && control.launchCallCount == 1)
            #expect(try home.journal().read() == nil)
            #expect(found.description.contains("did not finish"))
        }
    }

    @Test("A removal it had made counts as its own, and is undone too")
    func removalIsRolledBack() throws {
        try SyntheticHome.run { home in
            let removed = try #require(StickyID(rawValue: "13"))
            let (before, _) = try interrupted(home, written: 1, removing: [removed])
            let found = try home.coordinator(processControl: FakeProcessControl(), journal: home.journal())
                .recoverInterruptedApply()
            guard case .rolledBack = found?.action else { Issue.record("\(String(describing: found))"); return }
            #expect(try home.containerContents() == before)
        }
    }

    @Test("Stickies was not running when it began, so it is not opened now")
    func doesNotOpenWhatItDidNotQuit() throws {
        try SyntheticHome.run { home in
            _ = try interrupted(home, written: 1, quitStickies: false)
            let control = FakeProcessControl()
            let found = try home.coordinator(processControl: control, journal: home.journal()).recoverInterruptedApply()
            #expect(found?.relaunched == false && control.launchCallCount == 0)
        }
    }

    @Test("Died before the backup: nothing was written, so nothing is put back")
    func diedBeforeWriting() throws {
        try SyntheticHome.run { home in
            let (before, _) = try interrupted(home, written: 0, backedUp: false)
            let control = FakeProcessControl()
            let found = try home.coordinator(processControl: control, journal: home.journal()).recoverInterruptedApply()
            #expect(found?.action == .nothingWritten)
            #expect(try home.containerContents() == before)
            #expect(control.launchCallCount == 1)
        }
    }

    @Test("Stickies open again: it may hold edits made since, so the container is left and the backup named")
    func leavesItWhenStickiesIsOpen() throws {
        try SyntheticHome.run { home in
            _ = try interrupted(home, written: 2)
            let partial = try home.containerContents()
            let control = FakeProcessControl(state: .running(frontmost: false))

            let found = try #require(
                try home.coordinator(processControl: control, journal: home.journal()).recoverInterruptedApply()
            )

            guard case .leftAsIs(.stickiesOpenedSince, let backup?) = found.action else {
                Issue.record("\(found.action)"); return
            }
            #expect(found.description.contains("backup \(backup)"))
            #expect(try home.containerContents() == partial)
            #expect(control.quitCallCount == 0 && control.launchCallCount == 0)
            #expect(try home.journal().read() == nil)
        }
    }

    @Test("A note changed in a way the apply would not have made it: left as it is")
    func leavesItWhenChangedSince() throws {
        try SyntheticHome.run { home in
            _ = try interrupted(home, written: 1)
            // Someone opened Stickies, edited a note the apply had not reached,
            // and quit it again.
            let state = try home.reader().read().savedState
            try home.writer().apply(notes: [try note("13", "edited by hand")], removing: [], mergingInto: state)
            let edited = try home.containerContents()
            let control = FakeProcessControl()

            let found = try home.coordinator(processControl: control, journal: home.journal()).recoverInterruptedApply()

            guard case .leftAsIs(.changedSince, _) = found?.action else { Issue.record("\(String(describing: found))"); return }
            #expect(try home.containerContents() == edited)
            #expect(control.launchCallCount == 0)
        }
    }

    @Test("The backup has been pruned or deleted: left as it is, and said")
    func backupGone() throws {
        try SyntheticHome.run { home in
            _ = try interrupted(home, written: 1)
            for backup in try home.backupStore().backups() {
                try FileManager.default.removeItem(at: backup.url)
            }
            let found = try home.coordinator(processControl: FakeProcessControl(), journal: home.journal())
                .recoverInterruptedApply()
            guard case .leftAsIs(.backupGone, _) = found?.action else { Issue.record("\(String(describing: found))"); return }
        }
    }

    @Test("A container that is not there at all was being put back by us, and is restored")
    func missingContainerIsRestored() throws {
        try SyntheticHome.run { home in
            let (before, _) = try interrupted(home, written: 3)
            try FileManager.default.removeItem(at: home.stickiesDirectory.root)
            let found = try home.coordinator(processControl: FakeProcessControl(), journal: home.journal())
                .recoverInterruptedApply()
            guard case .rolledBack = found?.action else { Issue.record("\(String(describing: found))"); return }
            #expect(try home.containerContents() == before)
        }
    }

    @Test("A dry run reports it and changes nothing, the record included")
    func dryRunOnlyReports() throws {
        try SyntheticHome.run { home in
            _ = try interrupted(home, written: 2)
            let partial = try home.containerContents()
            let found = try home.coordinator(processControl: FakeProcessControl(), journal: home.journal())
                .recoverInterruptedApply(dryRun: true)
            #expect(found?.action == .pending)
            #expect(try home.containerContents() == partial)
            #expect(try home.journal().read() != nil)
        }
    }

    @Test("A record that cannot be read is reported once and removed")
    func unreadableRecord() throws {
        try SyntheticHome.run { home in
            try home.createContainer()
            let journal = home.journal()
            try FileManager.default.createDirectory(
                at: journal.url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data("not a plist".utf8).write(to: journal.url)
            let coordinator = home.coordinator(processControl: FakeProcessControl(), journal: journal)
            #expect(throws: ApplyJournal.UnreadableRecord.self) { try coordinator.recoverInterruptedApply() }
            #expect(try coordinator.recoverInterruptedApply() == nil)
        }
    }
}
