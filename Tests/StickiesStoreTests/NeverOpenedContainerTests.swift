import Foundation
import Testing
import StickiesFormat
@testable import StickiesStore

@Suite("A container Stickies has never created")
struct NeverOpenedContainerTests {
    @Test("An absent container reads as no notes, and says it was never opened")
    func absentReadsAsEmpty() throws {
        try SyntheticHome.run { home in
            let reader = home.reader()
            #expect(reader.stickiesNeverOpened)
            let snapshot = try reader.read()
            #expect(snapshot.notes.isEmpty)
            #expect(snapshot.isFullyUnderstood)

            try home.createContainer()
            #expect(!reader.stickiesNeverOpened)
        }
    }

    @Test("A container that exists but cannot be listed is not mistaken for one never opened")
    func unlistableIsNotAbsent() throws {
        try SyntheticHome.run { home in
            try home.createContainer()
            let root = home.stickiesDirectory.root.path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root) }

            #expect(!home.reader().stickiesNeverOpened)
            #expect(throws: (any Error).self) { try home.reader().read() }
        }
    }

    @Test("An apply into it is refused before anything happens: no quit, no backup, nothing created")
    func applyIsRefusedUntouched() throws {
        try SyntheticHome.run { home in
            let control = FakeProcessControl()
            let rtf = Data(#"{\rtf1\ansi \f0 Hello}"#.utf8)
            let note = StickyNote(
                id: try #require(StickyID(rawValue: "C0000000-0000-0000-0000-000000000001")),
                package: try NotePackage(files: [NotePackage.richTextEntryName: rtf]),
                windowState: nil
            )
            let coordinator = home.coordinator(processControl: control, journal: home.journal())

            #expect(throws: ApplyRefusal.stickiesNeverOpened) { try coordinator.apply(ApplyRequest(notes: [note])) }
            #expect(throws: ApplyRefusal.stickiesNeverOpened) { try coordinator.apply(ApplyRequest(notes: [note]), dryRun: true) }
            #expect(control.quitCallCount == 0 && control.launchCallCount == 0)
            #expect(try home.backupStore().backups().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: home.root.appending(path: "Library/Containers").path(percentEncoded: false)))
            #expect(try home.journal().read() == nil)
        }
    }
}
