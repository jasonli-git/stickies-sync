import CoreGraphics
import Foundation
import StickiesFormat
import Testing

@testable import StickiesStore

/// A `FileManager` that fails where it is told to, with the errno a real disk
/// would give. Every disk access in the store goes through an injected one
/// except whole-file reads and writes, which is why the faults below are placed
/// where they are.
final class FaultyFileManager: FileManager, @unchecked Sendable {
    /// Fails `copyItem` — how a backup is taken, and how one is restored.
    var copyFails: POSIXErrorCode?
    /// Called before each `copyItem`, before any failure.
    var onCopy: (() -> Void)?
    /// Lets this many replacements or moves through, then fails every one.
    var replacementsAllowed = Int.max
    var replacementFails: POSIXErrorCode = .ENOSPC
    /// Fails listing any directory whose path ends with this.
    var listingFails: (suffix: String, code: POSIXErrorCode)?

    private func fail(_ code: POSIXErrorCode) -> Error { POSIXError(code) }

    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        onCopy?()
        if let copyFails { throw fail(copyFails) }
        try super.copyItem(at: srcURL, to: dstURL)
    }

    // The Objective-C method underneath `replaceItemAt`, which is a Swift
    // extension and cannot itself be overridden.
    override func replaceItem(
        at originalItemURL: URL, withItemAt newItemURL: URL, backupItemName: String?,
        options: FileManager.ItemReplacementOptions = [],
        resultingItemURL resultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?
    ) throws {
        try spendReplacement()
        try super.replaceItem(
            at: originalItemURL, withItemAt: newItemURL, backupItemName: backupItemName,
            options: options, resultingItemURL: resultingURL
        )
    }

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        try spendReplacement()
        try super.moveItem(at: srcURL, to: dstURL)
    }

    override func contentsOfDirectory(atPath path: String) throws -> [String] {
        if let listingFails, path.hasSuffix(listingFails.suffix) || path.hasSuffix(listingFails.suffix + "/") { throw fail(listingFails.code) }
        return try super.contentsOfDirectory(atPath: path)
    }

    private func spendReplacement() throws {
        guard replacementsAllowed > 0 else { throw fail(replacementFails) }
        replacementsAllowed -= 1
    }
}

@Suite("Faults while reading and writing the container")
struct FaultInjectionTests {
    private func note(_ raw: String, _ text: String) throws -> StickyNote {
        let rtf = Data(#"{\rtf1\ansi\ansicpg1252\cocoartf2870 {\fonttbl\f0\fswiss\fcharset0 Helvetica;}\f0\fs28 TEXT}"#
            .replacingOccurrences(of: "TEXT", with: text).utf8)
        return StickyNote(
            id: try #require(StickyID(rawValue: raw)),
            package: try NotePackage(files: [NotePackage.richTextEntryName: rtf]),
            windowState: try makeWindowState(raw)
        )
    }

    /// Three notes on disk; returns the container's bytes.
    private func seeded(_ home: SyntheticHome) throws -> [String: Data] {
        try home.createContainer()
        try home.writer().apply(
            notes: try ["11", "12", "13"].map { try note($0, "original \($0)") },
            removing: [],
            mergingInto: SavedStickiesState(notes: [])
        )
        return try home.containerContents()
    }

    private var incoming: ApplyRequest {
        get throws { ApplyRequest(notes: try ["11", "12", "13"].map { try note($0, "incoming \($0)") }) }
    }

    @Test("The disk fills while the backup is taken: nothing is written, and Stickies is put back")
    func diskFullDuringBackup() throws {
        try SyntheticHome.run { home in
            let before = try seeded(home)
            let faulty = FaultyFileManager()
            faulty.copyFails = .ENOSPC
            let control = FakeProcessControl(state: .running(frontmost: false))

            #expect(throws: POSIXError.self) {
                try home.coordinator(
                    processControl: control,
                    backups: ContainerBackupStore.forHome(home.root, fileManager: faulty),
                    journal: home.journal()
                ).apply(try incoming)
            }

            #expect(try home.containerContents() == before)
            #expect(control.quitCallCount == 1 && control.launchCallCount == 1)
            #expect(try home.journal().read() == nil)
        }
    }

    @Test("The disk fills partway through the write: every note is put back exactly")
    func diskFullMidWrite() throws {
        try SyntheticHome.run { home in
            let before = try seeded(home)
            let faulty = FaultyFileManager()
            faulty.replacementsAllowed = 2  // two packages land, the third and the state file do not
            let control = FakeProcessControl(state: .running(frontmost: false))

            let refusal = #expect(throws: ApplyRefusal.self) {
                try home.coordinator(
                    processControl: control,
                    writer: ContainerWriter.forHome(home.root, fileManager: faulty),
                    journal: home.journal()
                ).apply(try incoming)
            }

            guard case .rolledBack(let underlying, _)? = refusal else { Issue.record("\(String(describing: refusal))"); return }
            #expect(underlying.contains("No space left"))
            #expect(try home.containerContents() == before)
            #expect(control.launchCallCount == 1)
        }
    }

    @Test("A container that cannot be written to is left as it was, and the refusal does not cry wolf")
    func readOnlyContainer() throws {
        try SyntheticHome.run { home in
            let before = try seeded(home)
            let root = home.stickiesDirectory.root.path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root) }

            let refusal = #expect(throws: ApplyRefusal.self) {
                try home.coordinator(processControl: FakeProcessControl(), journal: home.journal()).apply(try incoming)
            }

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root)
            #expect(try home.containerContents() == before)
            // Nothing had changed, so there was nothing to fail to restore.
            guard case .rolledBack? = refusal else { Issue.record("\(String(describing: refusal))"); return }
        }
    }

    @Test("A read interrupted by EINTR — the fault behind #53 — makes one note unreadable, not missing")
    func interruptedRead() throws {
        try SyntheticHome.run { home in
            _ = try seeded(home)
            let id = try #require(StickyID(rawValue: "12"))
            let faulty = FaultyFileManager()
            faulty.listingFails = (home.stickiesDirectory.packageURL(for: id).lastPathComponent, .EINTR)

            let snapshot = try StickiesReader.forHome(home.root, fileManager: faulty).read()
            #expect(snapshot.notes.map(\.id.rawValue).sorted() == ["11", "13"])
            #expect(snapshot.unreadableNoteIDs == [id])

            // And an apply that would write over it refuses rather than destroy it.
            #expect(throws: ApplyRefusal.self) {
                try ApplyCoordinator(
                    directory: home.stickiesDirectory,
                    reader: StickiesReader.forHome(home.root, fileManager: faulty),
                    writer: home.writer(),
                    backups: home.backupStore(),
                    processControl: FakeProcessControl()
                ).apply(try incoming)
            }
        }
    }

    @Test("Stickies opened by hand after the quit, before the write: nothing is left written under it")
    func stickiesOpenedMidApply() throws {
        try SyntheticHome.run { home in
            let before = try seeded(home)
            let control = FakeProcessControl(state: .running(frontmost: false))
            let faulty = FaultyFileManager()
            // While the backup is taken, someone clicks Stickies in the Dock. It
            // reads the container as it is, and will write that back over
            // anything this apply puts there.
            faulty.onCopy = { control.set(.running(frontmost: false)) }

            let refusal = #expect(throws: ApplyRefusal.self) {
                try home.coordinator(
                    processControl: control,
                    backups: ContainerBackupStore.forHome(home.root, fileManager: faulty),
                    journal: home.journal()
                ).apply(try incoming)
            }

            #expect(refusal == .stickiesOpenedDuringApply)
            #expect(try home.containerContents() == before)
            // It is running, opened by someone else: not ours to relaunch.
            #expect(control.launchCallCount == 0)
            #expect(try home.journal().read() == nil)
        }
    }
}
