import CoreGraphics
import CryptoKit
import Foundation
import StickiesFormat
@testable import StickiesStore
import SyncEngine
import Testing

@testable import StickiesSyncKit

/// Two Macs, one shared folder, no direct contact. Everything here is a claim
/// about what the pair ends up agreeing on.
@Suite("Two Macs over a shared folder")
struct ConvergenceTests {
    /// Sync both Macs until neither has anything left to do. A single pass each
    /// is rarely enough: A publishes, B adopts and republishes, A adopts B's
    /// view of the merge.
    private func settle(_ a: SimulatedMac, _ b: SimulatedMac, rounds: Int = 4) throws {
        for _ in 0..<rounds {
            _ = try a.sync()
            _ = try b.sync()
        }
    }

    @Test("A note written on one Mac arrives on the other")
    func propagatesANewNote() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Buy milk")

            _ = try a.sync()
            let outcome = try b.sync()

            #expect(outcome.adopted.map(\.rawValue) == ["A0000000-0000-0000-0000-000000000001"])
            #expect(try b.text(of: "A0000000-0000-0000-0000-000000000001")?.contains("Buy milk") == true)
        }
    }

    @Test("The arriving note is byte-identical to the original")
    func propagatesExactly() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Exact",
                frame: CGRect(x: 400, y: 700, width: 360, height: 240),
                color: StickyColor(red: 0.6784, green: 0.8471, blue: 1)
            )
            try settle(a, b)

            let original = try #require(try a.notes().first)
            let arrived = try #require(try b.notes().first)

            #expect(arrived.package.files == original.package.files)
            #expect(arrived.windowState?.frame == CGRect(x: 400, y: 700, width: 360, height: 240))
            #expect(arrived.windowState?.palette.sticky == original.windowState?.palette.sticky)
        }
    }

    @Test("An edit on one Mac replaces the note on the other")
    func propagatesAnEdit() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "First")
            try settle(a, b)

            a.clock.advance()
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Second")
            try settle(a, b)

            #expect(try b.text(of: "A0000000-0000-0000-0000-000000000001")?.contains("Second") == true)
            #expect(try b.notes().count == 1)
        }
    }

    @Test("A deletion on one Mac removes the note on the other")
    func propagatesADeletion() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Temporary")
            // A second note keeps the container from emptying, which would be a
            // different case — see the empty-container tests below.
            try a.writeNote("A0000000-0000-0000-0000-000000000002", text: "Staying")
            try settle(a, b)
            #expect(try b.notes().count == 2)

            a.clock.advance()
            try a.deleteNote("A0000000-0000-0000-0000-000000000001")
            try settle(a, b)

            #expect(try a.texts().map { $0.contains("Staying") } == [true])
            #expect(try b.texts().map { $0.contains("Staying") } == [true])
            // The tombstone is retained on both, so the note stays recoverable
            // on the Mac that never deleted it.
            #expect(try b.replica.recoverableDeletedNotes().count == 1)
        }
    }

    @Test("A note this Mac cannot read is not deleted on the other one")
    func doesNotPropagateAFailedRead() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Still here")
            try settle(a, b)
            #expect(try b.notes().count == 1)

            // Observed on the live agent, 2026-08-19: one pass could not read a
            // package (`EINTR`), reported it deleted, published the tombstone,
            // and the note vanished on the other Mac until the next pass read it
            // again. A note that cannot be read is not a note that is gone.
            a.clock.advance()
            try a.makeNoteUnreadable("A0000000-0000-0000-0000-000000000001")
            let outcome = try a.sync()
            try settle(a, b)

            #expect(outcome.localChanges.isEmpty)
            #expect(outcome.warnings.contains { $0.contains("cannot read note") })
            #expect(try b.notes().count == 1)
            #expect(try b.text(of: "A0000000-0000-0000-0000-000000000001")?.contains("Still here") == true)
            #expect(try b.replica.recoverableDeletedNotes().isEmpty)
        }
    }

    @Test("An unreadable note does not stop a real deletion travelling")
    func stillPropagatesRealDeletionsAroundAnUnreadableNote() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Unreadable soon")
            try a.writeNote("A0000000-0000-0000-0000-000000000002", text: "Genuinely deleted")
            try settle(a, b)
            #expect(try b.notes().count == 2)

            // The narrow rule, per #16 and #24: one unreadable note costs that
            // note, never the pass.
            a.clock.advance()
            try a.makeNoteUnreadable("A0000000-0000-0000-0000-000000000001")
            try a.deleteNote("A0000000-0000-0000-0000-000000000002")
            try settle(a, b)

            #expect(try b.notes().map(\.id.rawValue) == ["A0000000-0000-0000-0000-000000000001"])
        }
    }

    @Test("Nothing happens on a pass with no changes")
    func quiescesWhenNothingChanges() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Settled")
            try settle(a, b)

            // The property that makes a background agent tolerable: a steady
            // state costs nothing and, in particular, never touches Stickies.
            #expect(try a.sync().didAnything == false)
            #expect(try b.sync().didAnything == false)
        }
    }

    @Test("Notes made on both Macs at once all survive")
    func mergesIndependentNotes() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "From A")
            try b.writeNote("B0000000-0000-0000-0000-000000000002", text: "From B")

            try settle(a, b)

            #expect(try a.texts().count == 2)
            #expect(try b.texts().count == 2)
            #expect(try a.texts() == b.texts())
        }
    }

    // MARK: - Conflicts

    @Test("The same note edited on both Macs keeps both versions")
    func conflictKeepsBothVersions() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Shared")
            try settle(a, b)

            // Both edit before either syncs: neither version descends the other.
            a.clock.advance(60)
            b.clock.advance(120)
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Edited on A")
            try b.writeNote("A0000000-0000-0000-0000-000000000001", text: "Edited on B")

            try settle(a, b)

            // Two notes on each Mac: the winner under the original identifier,
            // and the loser as a conflict copy.
            #expect(try a.notes().count == 2)
            #expect(try b.notes().count == 2)

            let onA = try a.texts()
            #expect(onA.contains { $0.contains("Edited on A") })
            #expect(onA.contains { $0.contains("Edited on B") })
        }
    }

    @Test("Both Macs derive the same conflict copy, so the pair converges")
    func conflictConvergesToTheSameState() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Shared")
            try settle(a, b)

            a.clock.advance(60)
            b.clock.advance(120)
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Edited on A")
            try b.writeNote("A0000000-0000-0000-0000-000000000001", text: "Edited on B")

            try settle(a, b, rounds: 6)

            // The claim the whole design rests on: two Macs that never spoke to
            // each other reached identical state. If the conflict copy's
            // identifier were derived from anything local — a fresh UUID, the
            // device doing the resolving — each Mac would make its own copy and
            // this would be four notes, then eight.
            let notesA = try a.notes().sorted { $0.id < $1.id }
            let notesB = try b.notes().sorted { $0.id < $1.id }

            #expect(notesA.map(\.id) == notesB.map(\.id))
            #expect(notesA.map(\.package.files) == notesB.map(\.package.files))
            #expect(notesA.count == 2)
        }
    }

    @Test("The later edit keeps the original identifier")
    func laterEditKeepsTheIdentifier() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Shared")
            try settle(a, b)

            a.clock.advance(60)
            b.clock.advance(600)  // B's edit is unambiguously later
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Earlier, from A")
            try b.writeNote("A0000000-0000-0000-0000-000000000001", text: "Later, from B")

            try settle(a, b, rounds: 6)

            let original = try #require(
                try a.notes().first { $0.id.rawValue == "A0000000-0000-0000-0000-000000000001" }
            )
            #expect(original.package.plainText?.contains("Later, from B") == true)
        }
    }

    @Test("A conflict copy is marked so it can be told apart on sight")
    func conflictCopyIsMarked() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Shared")
            try settle(a, b)

            a.clock.advance(60)
            b.clock.advance(120)
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Edited on A")
            try b.writeNote("A0000000-0000-0000-0000-000000000001", text: "Edited on B")
            try settle(a, b, rounds: 6)

            let copy = try #require(
                try a.notes().first { $0.id.rawValue != "A0000000-0000-0000-0000-000000000001" }
            )
            // Marked by appearance, never by editing the text — re-serializing
            // rich text would produce different bytes on each Mac and the copies
            // would then conflict with each other.
            #expect(copy.windowState?.palette.sticky == MergeDecision.conflictCopyColor)
            #expect(copy.package.plainText?.contains("Edited on") == true)
        }
    }

    @Test("Editing a note on one Mac while deleting it on the other keeps the edit")
    func editBeatsDelete() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Contested")
            // Keeps B's container from emptying when it deletes the other note,
            // which would be the empty-container case rather than this one.
            try a.writeNote("A0000000-0000-0000-0000-000000000002", text: "Bystander")
            try settle(a, b)

            a.clock.advance(60)
            b.clock.advance(60)
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Still wanted")
            try b.deleteNote("A0000000-0000-0000-0000-000000000001")

            try settle(a, b, rounds: 6)

            // SPEC.md's first principle: never lose a note. A tombstone has
            // nothing to preserve, so the edit wins outright and no copy is made.
            #expect(try a.notes().count == 2)
            #expect(try b.notes().count == 2)
            #expect(try b.text(of: "A0000000-0000-0000-0000-000000000001")?.contains("Still wanted") == true)
        }
    }

    // MARK: - Geometry stays where it belongs

    @Test("Moving a note on one Mac does not move it on the other")
    func geometryDoesNotTravel() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Placed",
                frame: CGRect(x: 100, y: 100, width: 300, height: 200)
            )
            try settle(a, b)

            // Exactly what Stickies does by itself on a smaller display: the
            // frame is rewritten to fit, with no user action at all.
            a.clock.advance()
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Placed",
                frame: CGRect(x: 8, y: 749, width: 300, height: 200)
            )
            try settle(a, b)

            let movedOnA = try a.notes().first?.windowState?.frame.origin.y
            let untouchedOnB = try b.notes().first?.windowState?.frame.origin.y
            #expect(movedOnA == 749)
            #expect(untouchedOnB == 100)
        }
    }

    @Test("A move produces no sync traffic at all")
    func aMoveIsNotPublished() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Placed")
            try settle(a, b)

            a.clock.advance()
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Placed",
                frame: CGRect(x: 900, y: 40, width: 300, height: 200)
            )

            let onA = try a.sync()
            #expect(onA.localChanges.allSatisfy { $0.isGeometryOnly })

            // The other Mac has nothing to do — which is the whole point. With
            // geometry inside the synced digest, opening Stickies on a laptop
            // rearranged the desktop Mac's notes.
            #expect(try b.sync().didAnything == false)
        }
    }

    @Test("A move writes nothing to the shared folder, not even a timestamp")
    func aMoveTouchesNoFiles() throws {
        try SimulatedMac.pair { a, b, folder in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Placed")
            try settle(a, b)

            let before = try Self.fileContents(of: folder)
            a.clock.advance()
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Placed",
                frame: CGRect(x: 900, y: 40, width: 300, height: 200)
            )
            _ = try a.sync()

            // Not merely "no note changes": no bytes at all. A syncing service
            // re-uploads anything whose mtime moved, and an agent polling every
            // thirty seconds would otherwise push thousands of near-identical
            // files a day and wake every other device for each one.
            #expect(try Self.fileContents(of: folder) == before)
        }
    }

    @Test("A move does not change which Mac would win a later conflict")
    func aMoveDoesNotShiftTheTiebreak() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Placed")
            try settle(a, b)

            let id = try #require(StickyID(rawValue: "A0000000-0000-0000-0000-000000000001"))
            let before = try #require(try a.replica.knownNote(id)).updatedAt

            a.clock.advance(3600)
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Placed",
                frame: CGRect(x: 900, y: 40, width: 300, height: 200)
            )
            _ = try a.sync()

            // The recorded time is the last-writer-wins tiebreak. Letting a
            // window move advance it would mean dragging a note decides a future
            // conflict over its *text*.
            #expect(try a.replica.knownNote(id)?.updatedAt == before)
        }
    }

    /// Every file in the folder, keyed by its path relative to the folder.
    ///
    /// Every file, not just the ones with an extension a test expects: a filter
    /// here is how a change in the layout quietly stops being covered, which is
    /// what happened when records became `.rec`. And keyed by *path*, because
    /// both Macs have a `manifest.plist` and keying by name let one hide the
    /// other.
    static func fileContents(of folder: URL) throws -> [String: Data] {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        else { return [:] }
        let root = folder.standardizedFileURL.path(percentEncoded: false)

        var files: [String: Data] = [:]
        for case let url as URL in walker {
            guard let data = try? Data(contentsOf: url) else { continue }
            let path = url.standardizedFileURL.path(percentEncoded: false)
            files[String(path.dropFirst(root.hasSuffix("/") ? root.count : root.count + 1))] = data
        }
        return files
    }

    /// Puts a captured set of files back, as anything with write access to the
    /// folder could.
    static func restore(_ files: [String: Data], into folder: URL) throws {
        for (path, data) in files {
            let url = folder.appending(path: path, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        }
    }

    @Test("An edit from the other Mac arrives without dragging its window position along")
    func adoptingAnEditKeepsLocalPlacement() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "First",
                frame: CGRect(x: 100, y: 100, width: 300, height: 200)
            )
            try settle(a, b)

            // B keeps its own layout, then A edits the words.
            b.clock.advance()
            try b.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "First",
                frame: CGRect(x: 700, y: 300, width: 300, height: 200)
            )
            try settle(a, b)

            a.clock.advance(600)
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Second",
                frame: CGRect(x: 100, y: 100, width: 300, height: 200)
            )
            try settle(a, b)

            let onB = try #require(try b.notes().first)
            #expect(onB.package.plainText?.contains("Second") == true)
            #expect(onB.windowState?.frame.origin == CGPoint(x: 700, y: 300))
        }
    }

    @Test("A note seen for the first time is placed where the sender had it")
    func newNotesAreSeededWithTheSendersPlacement() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Arriving",
                frame: CGRect(x: 640, y: 480, width: 360, height: 240)
            )
            try settle(a, b)

            // There is no local placement to preserve yet, so the sender's is
            // better than whatever corner Stickies would choose.
            let seeded = try b.notes().first?.windowState?.frame
            #expect(seeded == CGRect(x: 640, y: 480, width: 360, height: 240))
        }
    }

    @Test("Recolouring still travels, because a colour belongs to the note")
    func appearanceStillSyncs() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Colourful")
            try settle(a, b)

            a.clock.advance()
            try a.writeNote(
                "A0000000-0000-0000-0000-000000000001",
                text: "Colourful",
                color: StickyColor(red: 0.68, green: 0.85, blue: 1)
            )
            try settle(a, b)

            let arrived = try b.notes().first?.windowState?.palette.sticky
            #expect(arrived == StickyColor(red: 0.68, green: 0.85, blue: 1))
        }
    }

    // MARK: - Relaying

    @Test("A note relayed onward keeps the Mac it came from as its origin")
    func relayingPreservesOrigin() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "From A")
            try settle(a, b)

            let id = try #require(StickyID(rawValue: "A0000000-0000-0000-0000-000000000001"))
            let onB = try #require(try b.replica.knownNote(id))

            // If B re-attributed the note to itself, its counter would climb on
            // every pass and A would keep seeing "new" versions of its own note.
            #expect(onB.origin == a.replica.deviceID)
            #expect(onB.version[a.replica.deviceID] == 1)
            #expect(onB.version[b.replica.deviceID] == 0)
        }
    }

    @Test("Adopting a note does not make the adopting Mac claim the change")
    func adoptionDoesNotBumpTheLocalCounter() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "From A")
            try settle(a, b)

            // The Milestone 3 limitation this milestone exists to fix: a scan
            // after adopting must see nothing, or the two Macs bounce the same
            // note back and forth forever.
            #expect(try b.replica.reconcile(with: try b.notes()).isEmpty)
            #expect(try b.sync().didAnything == false)
        }
    }

    // MARK: - What the folder gives away, and what it will believe

    @Test("Nothing in the folder can be read as a note")
    func theFolderIsOpaque() throws {
        try SimulatedMac.pair { a, b, folder in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Dentist at four")
            try settle(a, b)

            let files = try Self.fileContents(of: folder)
            #expect(!files.isEmpty)

            // Asserted against what is actually on disk, and against the sealed
            // payload inside each file. Checking only the file would prove
            // nothing about the note's text: the payload rides in a `<data>`
            // element, so it is base64 either way. The identifier and the Macs'
            // names are the opposite case — a plaintext record put those in the
            // folder as plain strings for anyone holding it.
            for (path, data) in files {
                #expect(!data.contains(Data("A0000000-0000-0000-0000-000000000001".utf8)), "\(path)")
                #expect(!data.contains(Data("mac-a".utf8)), "\(path)")

                guard let payload = Self.sealedPayload(of: data) else {
                    Issue.record("\(path) is not a sealed envelope")
                    continue
                }
                #expect(!payload.contains(Data("Dentist".utf8)), "\(path)")
                #expect(!payload.contains(Data("rtf1".utf8)), "\(path)")
            }
        }
    }

    @Test("A subtree published without the vault key is refused, not applied")
    func aForgedSubtreeIsRefused() throws {
        try SimulatedMac.pair { a, b, folder in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Real note")
            try settle(a, b)

            // Anything that can write to the folder can invent a device and
            // publish under it. Before this milestone it would have been
            // believed, and its note applied straight into Stickies.
            let intruder = DeviceID(rawValue: "EEEEEEEE-0000-0000-0000-00000000000E")
            try Self.publish(
                note: "E0000000-0000-0000-0000-00000000000E",
                text: "Injected",
                as: intruder,
                named: "not-your-mac",
                sealedWith: Vault.generate(),
                into: folder
            )

            let outcome = try b.sync()

            #expect(outcome.adopted.isEmpty)
            #expect(!outcome.peerNames.contains("not-your-mac"))
            #expect(outcome.unopenedPeers == [intruder])
            #expect(outcome.warnings.contains { $0.contains(intruder.rawValue) })
            #expect(try b.texts().count == 1)
            #expect(try b.text(of: "E0000000-0000-0000-0000-00000000000E") == nil)
        }
    }

    @Test("A Mac still publishing unencrypted records is refused by name")
    func plaintextPeersAreRefused() throws {
        try SimulatedMac.pair { a, b, folder in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Sealed")
            try settle(a, b)

            // What a Mac that has not been updated yet looks like from here. It
            // must be named rather than believed: accepting plaintext would mean
            // anything able to write to the folder can inject a note.
            let old = DeviceID(rawValue: "0D000000-0000-0000-0000-00000000000D")
            let directory = folder.appending(path: "devices/\(old.rawValue)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try DeviceManifest(device: old, deviceName: "not-updated", entries: [])
                .serialized()
                .write(to: directory.appending(path: "manifest.plist", directoryHint: .notDirectory))

            let outcome = try b.sync()

            #expect(!outcome.peerNames.contains("not-updated"))
            #expect(
                outcome.warnings.contains {
                    $0.contains(old.rawValue) && $0.contains("before encryption")
                }
            )
        }
    }

    @Test("An old record put back into the folder does not undo the edit that replaced it")
    func replayingAnOldRecordChangesNothing() throws {
        try SimulatedMac.pair { a, b, folder in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "First")
            try settle(a, b)
            let stale = try Self.fileContents(of: folder)

            a.clock.advance()
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Second")
            try settle(a, b)
            #expect(try b.text(of: "A0000000-0000-0000-0000-000000000001")?.contains("Second") == true)

            // Sealing cannot help here — these bytes really were written by mac-a
            // under the real key. What makes a replay inert is that the vectors
            // only ever move forward.
            try Self.restore(stale, into: folder)
            let outcome = try b.sync()

            #expect(outcome.adopted.isEmpty)
            #expect(try b.text(of: "A0000000-0000-0000-0000-000000000001")?.contains("Second") == true)
        }
    }

    @Test("A Mac holding the wrong key adopts nothing and says so")
    func aWrongKeyAdoptsNothing() throws {
        try SimulatedMac.pair(vaults: { (Vault.generate(), Vault.generate()) }) { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Not for you")
            try settle(a, b)

            let outcome = try b.sync()

            // The failure has to be loud: a Mac in this state runs, logs, and
            // syncs nothing, which looks exactly like having nothing to do.
            #expect(outcome.adopted.isEmpty)
            #expect(try b.notes().isEmpty)
            #expect(outcome.peerNames.isEmpty)
            // Not merely "no peers": this Mac has to be able to tell the two
            // apart, or a wrong key reads as an idle folder.
            #expect(outcome.unopenedPeers == [a.replica.deviceID])
            #expect(outcome.warnings.contains { $0.contains("sealed under vault") })
        }
    }

    @Test("A Mac that pairs its way in can read everything that is already there")
    func pairingLetsANewMacIn() throws {
        let vault = Vault.generate()
        let joiner = Curve25519.KeyAgreement.PrivateKey()
        let joining = DeviceID(rawValue: "BBBBBBBB-0000-0000-0000-000000000002")

        // The key mac-b syncs with is the one the pairing protocol handed it,
        // not one the test handed both Macs.
        let granted = try Pairing.accept(
            try Pairing.grant(
                vault,
                to: PairingRequest(
                    device: joining,
                    deviceName: "mac-b",
                    publicKey: joiner.publicKey.rawRepresentation,
                    requestedAt: Date(timeIntervalSince1970: 1_770_000_000)
                ),
                from: DeviceID(rawValue: "AAAAAAAA-0000-0000-0000-000000000001"),
                named: "mac-a",
                using: Curve25519.KeyAgreement.PrivateKey()
            ),
            as: joining,
            using: joiner
        )

        try SimulatedMac.pair(vaults: { (vault, granted) }) { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Waiting for you")
            try settle(a, b)

            #expect(try b.text(of: "A0000000-0000-0000-0000-000000000001")?.contains("Waiting") == true)

            // And back the other way, so the pairing is not one-directional.
            try b.writeNote("B0000000-0000-0000-0000-000000000002", text: "Reply")
            try settle(a, b)
            #expect(try a.text(of: "B0000000-0000-0000-0000-000000000002")?.contains("Reply") == true)
        }
    }

    /// The sealed blob out of the envelope around it.
    static func sealedPayload(of file: Data) -> Data? {
        guard let object = try? PropertyListSerialization.propertyList(from: file, format: nil),
              let plist = try? PlistValue(propertyList: object),
              case .data(let payload)? = plist.dictionaryValue?["Sealed"]
        else { return nil }
        return payload
    }

    /// Publishes one note as some other device entirely, sealed with whatever
    /// key the caller chooses — an intruder, or a Mac paired to a different set.
    private static func publish(
        note raw: String,
        text: String,
        as device: DeviceID,
        named name: String,
        sealedWith vault: Vault,
        into folder: URL
    ) throws {
        guard let id = StickyID(rawValue: raw) else {
            throw FixtureError(description: "\(raw) is not a usable sticky identifier")
        }
        let record = SyncRecord(
            id: id,
            origin: device,
            version: VersionVector(counters: [device: 1]),
            isDeletion: false,
            note: StickyNote(
                id: id,
                package: try NotePackage(files: [NotePackage.richTextEntryName: SimulatedMac.richText(text)]),
                windowState: nil
            ),
            recordedAt: Date(timeIntervalSince1970: 1_770_000_000)
        )
        try SealedChannel(
            transport: FolderTransport(root: folder, device: device),
            vault: vault,
            device: device
        )
        .publish(
            manifest: DeviceManifest(
                device: device,
                deviceName: name,
                entries: [.init(id: id, version: record.version, isDeletion: false)]
            ),
            records: [record]
        )
    }

    @Test("Each Mac writes only inside its own area of the shared folder")
    func writesAreDisjoint() throws {
        try SimulatedMac.pair { a, b, folder in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "From A")
            try b.writeNote("B0000000-0000-0000-0000-000000000002", text: "From B")
            try settle(a, b)

            // The property that keeps iCloud Drive and Syncthing from inventing
            // their own conflict copies underneath us.
            let devices = folder.appending(path: "devices", directoryHint: .isDirectory)
            let names = try FileManager.default.contentsOfDirectory(atPath: devices.path(percentEncoded: false))
            #expect(Set(names) == [a.replica.deviceID.rawValue, b.replica.deviceID.rawValue])
        }
    }

    // MARK: - A container that reads as empty

    @Test("A container that reads as empty deletes nothing on the other Mac")
    func emptyContainerDoesNotPropagate() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "One")
            try a.writeNote("A0000000-0000-0000-0000-000000000002", text: "Two")
            try settle(a, b)
            #expect(try b.notes().count == 2)

            // Indistinguishable, from inside the pass, from a container this
            // process can no longer see.
            a.clock.advance()
            try a.deleteNote("A0000000-0000-0000-0000-000000000001")
            try a.deleteNote("A0000000-0000-0000-0000-000000000002")

            #expect(throws: Replica.ReconcileRefusal.containerReadAsEmpty(liveNotes: 2)) {
                try a.sync()
            }
            _ = try b.sync()

            #expect(try b.notes().count == 2)
            #expect(try b.replica.recoverableDeletedNotes().isEmpty)
        }
    }

    @Test("Deleting the last note propagates once it is confirmed")
    func confirmedEmptyContainerPropagates() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("A0000000-0000-0000-0000-000000000001", text: "Last one")
            try settle(a, b)

            a.clock.advance()
            try a.deleteNote("A0000000-0000-0000-0000-000000000001")
            _ = try a.service.syncOnce(confirmingLargeChange: true)
            try settle(a, b)

            #expect(try b.notes().isEmpty)
            // And later passes on the emptied Mac are ordinary again.
            #expect(try a.sync().didAnything == false)
        }
    }

    // MARK: - A change too large to be an edit

    @Test("A restored container does not put older text over newer on the other Mac")
    func restoreDoesNotPropagate() throws {
        try SimulatedMac.pair { a, b, _ in
            let ids = (1...6).map { "A0000000-0000-0000-0000-00000000000\($0)" }
            for id in ids { try a.writeNote(id, text: "Old \(id.suffix(1))") }
            try settle(a, b)

            // Edited the way a person does with the agent running: one note,
            // then a pass. All six at once would itself be refused.
            for id in ids {
                a.clock.advance()
                try a.writeNote(id, text: "New \(id.suffix(1))")
                _ = try a.sync()
            }
            try settle(a, b)
            #expect(try b.texts().allSatisfy { $0.hasPrefix("New") })

            // Time Machine puts the old container back on A.
            a.clock.advance()
            for id in ids { try a.writeNote(id, text: "Old \(id.suffix(1))") }

            #expect(throws: Replica.ReconcileRefusal.self) {
                try a.sync()
            }
            _ = try b.sync()

            #expect(try b.texts().allSatisfy { $0.hasPrefix("New") })
        }
    }

    // MARK: - A replica lost, restored or moved

    private let lostNote = "B0000000-0000-0000-0000-000000000001"

    private func replicaFiles(of home: URL) -> [URL] {
        let database = ContainerLocator.applicationSupportDirectory(homeDirectory: home)
            .appending(path: "replica.sqlite3", directoryHint: .notDirectory)
            .path(percentEncoded: false)
        return ["", "-wal", "-shm"].map { URL(filePath: database + $0) }
    }

    /// The same Mac, opening its replica afresh — after whatever was done to
    /// the file underneath it.
    private func reopen(
        _ mac: SimulatedMac,
        in folder: URL,
        storage: any FolderStorage = FileProviderStorage()
    ) throws -> SimulatedMac {
        try SimulatedMac(
            name: mac.name,
            root: folder.deletingLastPathComponent(),
            syncFolder: folder,
            vault: mac.vault,
            clock: mac.clock,
            storage: storage
        )
    }

    private func backUpReplica(of mac: SimulatedMac, to backup: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: backup, withIntermediateDirectories: true)
        for file in replicaFiles(of: mac.home) where fileManager.fileExists(atPath: file.path(percentEncoded: false)) {
            try fileManager.copyItem(at: file, to: backup.appending(path: file.lastPathComponent))
        }
    }

    private func restoreReplica(of mac: SimulatedMac, from backup: URL) throws {
        let fileManager = FileManager.default
        for file in replicaFiles(of: mac.home) { try? fileManager.removeItem(at: file) }
        for file in try fileManager.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil) {
            try fileManager.copyItem(
                at: file,
                to: replicaFiles(of: mac.home)[0].deletingLastPathComponent()
                    .appending(path: file.lastPathComponent)
            )
        }
    }

    @Test("A deleted replica comes back as a new device without duplicating a single note")
    func lostReplicaDoesNotDuplicate() throws {
        try SimulatedMac.pair { a, b, folder in
            let ids = (1...3).map { "B0000000-0000-0000-0000-00000000000\($0)" }
            for id in ids { try a.writeNote(id, text: "Note \(id.suffix(1))") }
            try settle(a, b)

            for file in replicaFiles(of: a.home) { try? FileManager.default.removeItem(at: file) }
            let reborn = try reopen(a, in: folder)
            reborn.clock.advance()
            try settle(reborn, b)

            // Measured before the fix: three notes became six, on both Macs.
            #expect(reborn.replica.deviceID != a.replica.deviceID)
            #expect(try reborn.texts().sorted() == ["Note 1", "Note 2", "Note 3"])
            #expect(try b.texts().sorted() == ["Note 1", "Note 2", "Note 3"])
        }
    }

    @Test("A restored replica whose notes are untouched catches up and keeps its identifier")
    func restoredReplicaCatchesUpSilently() throws {
        try SimulatedMac.pair { a, b, folder in
            let backup = folder.deletingLastPathComponent().appending(path: "backup", directoryHint: .isDirectory)
            try a.writeNote(lostNote, text: "v0")
            try settle(a, b)
            try backUpReplica(of: a, to: backup)
            for version in 1...2 {
                a.clock.advance()
                try a.writeNote(lostNote, text: "v\(version)")
                _ = try a.sync()
            }
            try settle(a, b)

            try restoreReplica(of: a, from: backup)
            let restored = try reopen(a, in: folder)
            restored.clock.advance()
            let outcome = try restored.sync()

            #expect(outcome.fork == nil)
            #expect(outcome.caughtUp == [try #require(StickyID(rawValue: lostNote))])
            #expect(outcome.localChanges.isEmpty && outcome.conflicts.isEmpty)
            #expect(restored.replica.deviceID == a.replica.deviceID)

            // And it goes on syncing: the next edit is numbered past what it
            // had already published, so the other Mac takes it.
            restored.clock.advance()
            try restored.writeNote(lostNote, text: "After the restore")
            try settle(restored, b)
            #expect(try b.texts() == ["After the restore"])
        }
    }

    @Test("A caught-up version outranks the older ones the restored replica still holds")
    func caughtUpVersionIsNewest() throws {
        try SimulatedMac.pair { a, b, folder in
            let backup = folder.deletingLastPathComponent().appending(path: "backup", directoryHint: .isDirectory)
            // Within one second, on purpose: a published record's time travels
            // as an XML property-list date, which keeps whole seconds only.
            // Found end to end: stamped with that time, the caught-up version
            // sorted below the older one, and the older text was republished
            // under the newer vector.
            a.clock.set(Date(timeIntervalSince1970: 1_770_000_000.6))
            try a.writeNote(lostNote, text: "v0")
            _ = try a.sync()
            try backUpReplica(of: a, to: backup)
            a.clock.set(Date(timeIntervalSince1970: 1_770_000_000.8))
            try a.writeNote(lostNote, text: "v1")
            _ = try a.sync()

            try restoreReplica(of: a, from: backup)
            let restored = try reopen(a, in: folder)
            restored.clock.set(Date(timeIntervalSince1970: 1_770_000_000.9))
            #expect(try restored.sync().caughtUp.count == 1)

            let id = try #require(StickyID(rawValue: lostNote))
            let newest = try #require(try restored.replica.newestRecoverableVersion(of: id)?.note)
            #expect(newest.package.files == (try restored.notes().first?.package.files))
            _ = try b.sync()
            #expect(try b.texts() == ["v1"])
        }
    }

    @Test(
        "An edit made after a replica restore reaches the other Mac, and nothing is lost",
        arguments: [1, 2]
    )
    func editAfterRestoreSurvives(versionsBehind: Int) throws {
        try SimulatedMac.pair { a, b, folder in
            let backup = folder.deletingLastPathComponent().appending(path: "backup", directoryHint: .isDirectory)
            try a.writeNote(lostNote, text: "v0")
            try settle(a, b)
            try backUpReplica(of: a, to: backup)
            for version in 1...versionsBehind {
                a.clock.advance()
                try a.writeNote(lostNote, text: "v\(version)")
                _ = try a.sync()
            }
            try settle(a, b)

            try restoreReplica(of: a, from: backup)
            let restored = try reopen(a, in: folder)
            restored.clock.advance()
            try restored.writeNote(lostNote, text: "Latest")
            let first = try restored.sync()
            try settle(restored, b)

            // Measured before the fix: one version behind, "Latest" stayed on
            // this Mac only; two behind, this Mac's own older publication came
            // back and overwrote it. No Mac can tell whether "Latest" was
            // written on top of the restored text or the published one, so
            // both are kept.
            #expect(first.fork?.reason == .behindItsPublication)
            #expect(try b.texts().contains("Latest"))
            #expect(try b.texts().contains("v\(versionsBehind)"))
            #expect(try Set(restored.texts()) == Set(b.texts()))
        }
    }

    @Test(
        "A whole-disk restore takes back the versions only this Mac had published",
        arguments: [false, true]
    )
    func wholeDiskRestoreRecovers(peerSawThem: Bool) throws {
        try SimulatedMac.pair { a, b, folder in
            let fileManager = FileManager.default
            let backup = folder.deletingLastPathComponent().appending(path: "backup-home", directoryHint: .isDirectory)
            try a.writeNote(lostNote, text: "v0")
            try settle(a, b)
            try fileManager.copyItem(at: a.home, to: backup)
            for version in 1...2 {
                a.clock.advance()
                try a.writeNote(lostNote, text: "v\(version)")
                _ = try a.sync()
            }
            if peerSawThem { _ = try b.sync() }

            try fileManager.removeItem(at: a.home)
            try fileManager.copyItem(at: backup, to: a.home)
            let restored = try reopen(a, in: folder)
            restored.clock.advance()
            let first = try restored.sync()
            try settle(restored, b)

            // Measured before the fix, with the other Mac offline: v1 and v2
            // were gone from every Mac, because this Mac ignored its own
            // publication and then wrote over it.
            #expect(try restored.texts() == ["v2"])
            #expect(try b.texts() == ["v2"])
            // Its own past is not another Mac.
            #expect(first.peerNames == ["mac-b"])
        }
    }

    @Test("A replica copied to another Mac forks, and both Macs go on syncing")
    func copiedReplicaForks() throws {
        try SimulatedMac.pair { a, b, folder in
            let root = folder.deletingLastPathComponent()
            try a.writeNote(lostNote, text: "Before the move")
            try settle(a, b)

            // Migration Assistant: the whole home, replica included, on new
            // hardware — while the old Mac carries on.
            try FileManager.default.copyItem(at: a.home, to: root.appending(path: "mac-c", directoryHint: .isDirectory))
            let c = try SimulatedMac(
                name: "mac-c", root: root, syncFolder: folder, vault: a.vault, clock: a.clock, host: "new-hardware"
            )
            #expect(c.replica.deviceID != a.replica.deviceID)

            c.clock.advance()
            try c.writeNote(lostNote, text: "Edited on the new Mac")
            let first = try c.sync()
            #expect(first.fork?.reason == .openedOnAnotherMac)
            #expect(Set(first.peerNames) == ["mac-a", "mac-b"])
            for _ in 0..<3 { _ = try a.sync(); _ = try b.sync(); _ = try c.sync() }
            #expect(try a.texts() == ["Edited on the new Mac"])
            #expect(try b.texts() == ["Edited on the new Mac"])

            a.clock.advance()
            try a.writeNote(lostNote, text: "Edited on the old Mac")
            for _ in 0..<3 { _ = try a.sync(); _ = try b.sync(); _ = try c.sync() }
            #expect(try c.texts() == ["Edited on the old Mac"])
            #expect(try b.texts() == ["Edited on the old Mac"])
        }
    }

    @Test("A Mac that cannot read back its own publication does not publish over it")
    func unreadableOwnPublicationIsNotOverwritten() throws {
        try SimulatedMac.pair { a, b, folder in
            try a.writeNote(lostNote, text: "Published")
            try settle(a, b)

            let manifest = folder.appending(path: "devices/\(a.replica.deviceID.rawValue)/manifest.plist")
            let before = try Data(contentsOf: manifest)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: manifest.path(percentEncoded: false))
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o644], ofItemAtPath: manifest.path(percentEncoded: false)
                )
            }

            a.clock.advance()
            try a.writeNote(lostNote, text: "Edited")
            let held = try a.sync()
            #expect(!held.published)
            #expect(held.localChanges.isEmpty)
            #expect(held.warnings.contains { $0.hasPrefix("cannot read back what this Mac last published") })

            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path(percentEncoded: false))
            #expect(try Data(contentsOf: manifest) == before)
            #expect(try a.sync().published)
            _ = try b.sync()
            #expect(try b.texts() == ["Edited"])
        }
    }

    // MARK: - Files a file provider has evicted

    private func pairInTheCloud(
        _ body: (SimulatedMac, SimulatedMac, URL, SimulatedCloud, SimulatedCloud) throws -> Void
    ) throws {
        let cloudA = SimulatedCloud()
        let cloudB = SimulatedCloud()
        let shared = Vault.generate()
        try SimulatedMac.pair(vaults: { (shared, shared) }, storage: (cloudA, cloudB)) { a, b, folder in
            try body(a, b, folder, cloudA, cloudB)
        }
    }

    @Test("An evicted record is asked for and reported as downloading, then arrives")
    func evictedRecordIsFetched() throws {
        try pairInTheCloud { a, b, _, _, cloudB in
            try a.writeNote(lostNote, text: "In the cloud")
            _ = try a.sync()

            cloudB.evict("/devices/\(a.replica.deviceID.rawValue)/records/")
            let first = try b.sync()

            // Measured: under launchd an evicted file cannot be read at all,
            // and read with `try?` it was a note that never arrived.
            #expect(first.adopted.isEmpty)
            #expect(first.warnings.contains { $0.contains("is not downloaded to this Mac yet; asked for it") })
            #expect(cloudB.downloadsRequested.count == 1)

            cloudB.landDownloads()
            _ = try b.sync()
            #expect(try b.texts() == ["In the cloud"])
        }
    }

    @Test("An evicted manifest is reported, not taken for a Mac that does not exist")
    func evictedPeerManifestIsFetched() throws {
        try pairInTheCloud { a, b, _, _, cloudB in
            try a.writeNote(lostNote, text: "Behind an evicted manifest")
            _ = try a.sync()

            cloudB.evict("/devices/\(a.replica.deviceID.rawValue)/manifest.plist")
            let first = try b.sync()

            #expect(first.peerNames.isEmpty)
            #expect(first.warnings.contains {
                $0.contains("published is not downloaded to this Mac; asked for it")
            })
            #expect(cloudB.downloadsRequested.count == 1)

            cloudB.landDownloads()
            let second = try b.sync()
            #expect(second.peerNames == ["mac-a"])
            #expect(try b.texts() == ["Behind an evicted manifest"])
        }
    }

    @Test("An evicted publication of this Mac's own stops the pass until it arrives, and loses nothing")
    func evictedOwnManifestWaits() throws {
        try pairInTheCloud { a, b, folder, cloudA, _ in
            try a.writeNote(lostNote, text: "Published")
            try settle(a, b)

            let manifest = folder.appending(path: "devices/\(a.replica.deviceID.rawValue)/manifest.plist")
            let before = try Data(contentsOf: manifest)
            cloudA.evict("/devices/\(a.replica.deviceID.rawValue)/manifest.plist")
            a.clock.advance()
            try a.writeNote(lostNote, text: "Edited while it was away")
            let waiting = try a.sync()

            // Found while building this: with #66 alone, an evicted own
            // manifest read as unreadable on every pass under launchd, and the
            // agent would never have published again.
            #expect(!waiting.published)
            #expect(waiting.localChanges.isEmpty)
            #expect(waiting.warnings.contains { $0.hasPrefix("what this Mac last published is not downloaded") })
            #expect(try Data(contentsOf: manifest) == before)

            cloudA.landDownloads()
            let resumed = try a.sync()
            #expect(resumed.published && resumed.localChanges.count == 1)
            _ = try b.sync()
            #expect(try b.texts() == ["Edited while it was away"])
        }
    }

    @Test("A restore whose evidence is evicted waits for it rather than forking")
    func evictedEvidenceDoesNotFork() throws {
        try pairInTheCloud { a, b, folder, _, _ in
            let backup = folder.deletingLastPathComponent().appending(path: "backup", directoryHint: .isDirectory)
            try a.writeNote(lostNote, text: "v0")
            try settle(a, b)
            try backUpReplica(of: a, to: backup)
            a.clock.advance()
            try a.writeNote(lostNote, text: "v1")
            try settle(a, b)

            try restoreReplica(of: a, from: backup)
            let cloud = SimulatedCloud()
            cloud.evict("/devices/\(a.replica.deviceID.rawValue)/records/")
            let restored = try reopen(a, in: folder, storage: cloud)
            restored.clock.advance()

            let waiting = try restored.sync()
            #expect(waiting.fork == nil && !waiting.published)
            #expect(waiting.warnings.contains { $0.hasPrefix("a version this Mac published") })

            cloud.landDownloads()
            let caughtUp = try restored.sync()
            #expect(caughtUp.fork == nil)
            #expect(caughtUp.caughtUp.count == 1)
            #expect(restored.replica.deviceID == a.replica.deviceID)
        }
    }

    @Test("A file the provider will not fetch is reported as unreadable, never as absent")
    func unfetchableFileIsUnreadable() throws {
        try pairInTheCloud { a, b, _, _, cloudB in
            try a.writeNote(lostNote, text: "Unreachable")
            _ = try a.sync()

            cloudB.evict("/devices/\(a.replica.deviceID.rawValue)/records/")
            cloudB.refuseDownloads()
            let outcome = try b.sync()

            #expect(outcome.adopted.isEmpty)
            #expect(outcome.warnings.contains { $0.contains("unreadably — not on this Mac, and asking for it failed") })
        }
    }

    // MARK: - Two processes on one Mac

    @Test("A pass waits for another process changing this Mac's notes, and does nothing if it never finishes")
    func passRespectsTheWriterLock() throws {
        try SimulatedMac.pair { a, b, folder in
            try b.writeNote(lostNote, text: "From B")
            _ = try b.sync()
            let published = folder.appending(path: "devices/\(a.replica.deviceID.rawValue)")

            // Stands in for a hand-run `stickiesctl import` mid-apply.
            let other = WriterLock(url: WriterLock.forHome(a.home).url, patience: 0)
            try other.holding {
                #expect(throws: WriterLock.Busy.self) { try a.sync() }
            }
            #expect(try a.texts().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: published.path(percentEncoded: false)))

            _ = try a.sync()
            #expect(try a.texts() == ["From B"])
        }
    }

    @Test("Each Mac has its own lock: a pass on one never waits for the other")
    func locksArePerMac() throws {
        try SimulatedMac.pair { a, b, _ in
            try b.writeNote(lostNote, text: "Independent")
            try WriterLock.forHome(a.home).holding {
                _ = try b.sync()
            }
            _ = try a.sync()
            #expect(try a.texts() == ["Independent"])
        }
    }

    // MARK: - An apply the process did not live through

    /// B takes eight edits from A in one apply and dies after six packages: what
    /// it leaves is rebuilt exactly — the replica as before the pass, the
    /// container from the apply's own backup with six packages written over it,
    /// and, unless `recorded` is false, the record #70 writes before the quit.
    private func interruptedApply(
        recorded: Bool,
        _ body: (SimulatedMac, SimulatedMac, URL) throws -> Void
    ) throws {
        try SimulatedMac.pair { a, b, folder in
            let ids = (1...8).map { "C0000000-0000-0000-0000-00000000000\($0)" }
            for id in ids { try a.writeNote(id, text: "v0 \(id.suffix(1))") }
            try settle(a, b)
            for id in ids {
                a.clock.advance()
                try a.writeNote(id, text: "v1 \(id.suffix(1))")
                _ = try a.sync()
            }

            // A process that dies mid-apply never reaches its publish, so B's
            // subtree in the folder goes back too.
            let fileManager = FileManager.default
            let replicaBackup = folder.deletingLastPathComponent().appending(path: "b-replica", directoryHint: .isDirectory)
            let published = folder.appending(path: "devices/\(b.replica.deviceID.rawValue)", directoryHint: .isDirectory)
            let publishedBackup = folder.deletingLastPathComponent().appending(path: "b-published", directoryHint: .isDirectory)
            try backUpReplica(of: b, to: replicaBackup)
            try fileManager.copyItem(at: published, to: publishedBackup)
            #expect(try b.sync().adopted.count == 8)

            try restoreReplica(of: b, from: replicaBackup)
            try fileManager.removeItem(at: published)
            try fileManager.copyItem(at: publishedBackup, to: published)
            let containerBackups = ContainerBackupStore.forHome(b.home)
            let backup = try #require(try containerBackups.backups().first)
            let root = ContainerLocator.stickiesDirectory(homeDirectory: b.home).root
            try containerBackups.restore(backup, to: root)
            let incoming = try a.notes().filter { ids.contains($0.id.rawValue) }
            let state = try StickiesReader.forHome(b.home).read().savedState
            try ContainerWriter.forHome(b.home).apply(notes: Array(incoming.prefix(6)), removing: [], mergingInto: state)
            if recorded {
                try ApplyJournal.forHome(b.home).write(ApplyJournal.Entry(
                    startedAt: Date(), pid: 99999, command: "stickiesctl sync --watch",
                    quitStickies: false, backupName: backup.name,
                    writing: Dictionary(uniqueKeysWithValues: incoming.map { ($0.id.rawValue, ApplyJournal.digest($0.package)) }),
                    removing: []
                ))
            }
            try body(a, try reopen(b, in: folder), folder)
        }
    }

    @Test("Without a record, the six notes a dead apply wrote read as this Mac's own edit, and sync stops")
    func unrecordedInterruptionLooksLikeAnEdit() throws {
        try interruptedApply(recorded: false) { _, b, _ in
            #expect(throws: Replica.ReconcileRefusal.self) { try b.sync() }
        }
    }

    @Test("With the record, the next pass puts the container back, applies again, and converges")
    func recordedInterruptionIsRolledBack() throws {
        try interruptedApply(recorded: true) { a, b, _ in
            let resumed = try b.sync()
            #expect(resumed.warnings.first?.contains("did not finish") == true)
            #expect(resumed.warnings.first?.contains("put back") == true)
            #expect(resumed.localChanges.isEmpty)
            #expect(resumed.adopted.count == 8)
            try settle(a, b)
            #expect(try b.texts() == (1...8).map { "v1 \($0)" })
            #expect(try a.texts() == (1...8).map { "v1 \($0)" })
        }
    }

    @Test("A pass that fails after settling an interrupted apply still says what it found")
    func interruptionIsSaidEvenIfThePassFails() throws {
        try interruptedApply(recorded: true) { _, b, _ in
            // An edit here too, so the container no longer matches what the
            // apply was making: left as it is, and #64 then refuses the pass.
            try b.writeNote("C0000000-0000-0000-0000-000000000008", text: "by hand")
            let error = #expect(throws: InterruptedThenFailed.self) { try b.sync() }
            guard case .leftAsIs(.changedSince, _) = error?.interrupted.action else {
                Issue.record("\(String(describing: error))"); return
            }
            #expect(error?.failure is Replica.ReconcileRefusal)
            #expect(try ApplyJournal.forHome(b.home).read() == nil)
        }
    }

    // MARK: - Saying that syncing happens (#71)

    @Test("A pass leaves a record here and a sealed heartbeat in the folder, rewritten once an hour")
    func passLeavesEvidence() throws {
        try SimulatedMac.pair { a, b, folder in
            a.clock.set(Date(timeIntervalSince1970: 1_770_002_400))  // 20 past an hour
            try a.writeNote(lostNote, text: "Alive")
            _ = try a.sync()

            #expect(PassRecordStore.forHome(a.home).read()?.succeededAt == a.clock.now())

            let fromB = SealedChannel(
                transport: FolderTransport(root: folder, device: b.replica.deviceID),
                vault: b.vault, device: b.replica.deviceID
            )
            #expect(fromB.heartbeat(of: a.replica.deviceID) == .at(Date(timeIntervalSince1970: 1_770_001_200)))
            #expect(fromB.heartbeat(of: b.replica.deviceID) == SealedChannel.Heartbeat.none)

            let file = folder.appending(path: "devices/\(a.replica.deviceID.rawValue)/heartbeat.plist")
            let modified = { try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.modificationDate] as? Date }
            let first = try modified()
            Thread.sleep(forTimeInterval: 1.1)
            a.clock.advance(30 * 60)
            _ = try a.sync()
            #expect(try modified() == first)

            a.clock.advance(30 * 60)
            _ = try a.sync()
            #expect(try modified() != first)
            #expect(fromB.heartbeat(of: a.replica.deviceID) == .at(Date(timeIntervalSince1970: 1_770_004_800)))
        }
    }

    @Test("A heartbeat moved into another Mac's subtree does not open")
    func heartbeatIsBoundToItsMac() throws {
        try SimulatedMac.pair { a, b, folder in
            _ = try a.sync()
            let devices = folder.appending(path: "devices")
            let bDir = devices.appending(path: b.replica.deviceID.rawValue)
            try FileManager.default.createDirectory(at: bDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(
                at: devices.appending(path: "\(a.replica.deviceID.rawValue)/heartbeat.plist"),
                to: bDir.appending(path: "heartbeat.plist")
            )
            let channel = SealedChannel(
                transport: FolderTransport(root: folder, device: a.replica.deviceID), vault: a.vault, device: a.replica.deviceID
            )
            guard case .unreadable = channel.heartbeat(of: b.replica.deviceID) else {
                Issue.record("a forged heartbeat opened"); return
            }
        }
    }

    @Test("A pass that fails is recorded as failing")
    func failedPassIsRecorded() throws {
        try SimulatedMac.pair { a, _, _ in
            _ = try a.sync()
            try WriterLock(url: WriterLock.forHome(a.home).url, patience: 0).holding {
                _ = try? a.sync()
            }
            let record = try #require(PassRecordStore.forHome(a.home).read())
            #expect(record.failure?.contains("has not finished") == true)
            #expect(record.succeededAt != nil)
        }
    }

    // MARK: - What had never been exercised (task 10)

    @Test("A Mac whose clock is days behind keeps both edits of a conflict, the same on both Macs")
    func clockSkewConverges() throws {
        try SimulatedMac.pair { a, b, _ in
            let id = "D0000000-0000-0000-0000-000000000001"
            try a.writeNote(id, text: "Shared")
            try settle(a, b)

            // A's clock is three days slow. A edits after B in real time but
            // before it by every timestamp either Mac will ever see.
            a.clock.advance(-3 * 86400)
            b.clock.advance(60)
            try b.writeNote(id, text: "Edited on B")
            try a.writeNote(id, text: "Edited on A, later")
            try settle(a, b, rounds: 6)

            // Found by this test: A's edit used to be lost everywhere, the
            // conflict copy holding "Shared" instead (#72).
            #expect(try a.texts() == ["Edited on A, later", "Edited on B"])
            #expect(try b.texts() == ["Edited on A, later", "Edited on B"])

            // Same words, different colours: no copy, one colour, the same on both.
            a.clock.advance(60)
            b.clock.advance(60)
            try a.writeNote(id, text: "Same words", color: StickyColor(red: 0.6, green: 0.9, blue: 1))
            try b.writeNote(id, text: "Same words", color: StickyColor(red: 1, green: 0.7, blue: 0.8))
            try settle(a, b, rounds: 6)
            let colourA = try a.notes().first { $0.id.rawValue == id }?.windowState?.palette
            let colourB = try b.notes().first { $0.id.rawValue == id }?.windowState?.palette
            #expect(colourA == colourB)
            #expect(try a.texts() == ["Edited on A, later", "Same words"])
            #expect(try b.texts() == ["Edited on A, later", "Same words"])
        }
    }

    // Passes with or without #72, since a pass stamps what it adopts with this
    // Mac's own time; kept so that stays true.
    @Test("An edit made after adopting a version from a Mac whose clock runs ahead is the one published")
    func peerClockAheadDoesNotBuryLocalEdit() throws {
        try SimulatedMac.pair { a, b, _ in
            let id = "D0000000-0000-0000-0000-000000000004"
            b.clock.advance(86400)  // B is a day fast
            try b.writeNote(id, text: "From B")
            try settle(a, b)

            a.clock.advance(60)
            try a.writeNote(id, text: "Then edited on A")
            try settle(a, b)
            #expect(try b.texts() == ["Then edited on A"])
            #expect(try a.texts() == ["Then edited on A"])
        }
    }

    @Test("A clock stepped back on one Mac does not bring back that Mac's older text")
    func clockSteppedBack() throws {
        try SimulatedMac.pair { a, b, _ in
            let id = "D0000000-0000-0000-0000-000000000005"
            try a.writeNote(id, text: "Before the correction")
            try settle(a, b)

            a.clock.advance(-3600)  // an NTP correction, or a hand-set clock
            try a.writeNote(id, text: "After the correction")
            try settle(a, b)
            #expect(try b.texts() == ["After the correction"])
            #expect(try a.replica.newestRecoverableVersion(of: try #require(StickyID(rawValue: id)))?.note?.package.plainText
                == "After the correction")
        }
    }

    /// Two Macs that each see their own copy of the folder, and a "syncer" that
    /// carries A's files to B's copy one at a time, in whatever order a test
    /// chooses — what iCloud Drive or Syncthing may do.
    private func separatedPair(
        _ body: (SimulatedMac, SimulatedMac, _ carry: (_ what: String) throws -> Void, _ snapshot: (String) throws -> Void) throws -> Void
    ) throws {
        let root = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "StickiesSyncApart-\(UUID().uuidString)", directoryHint: .isDirectory)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }
        let folderA = root.appending(path: "FolderA", directoryHint: .isDirectory)
        let folderB = root.appending(path: "FolderB", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: folderA, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: folderB, withIntermediateDirectories: true)
        let vault = Vault.generate()
        let a = try SimulatedMac(name: "mac-a", root: root, syncFolder: folderA, vault: vault)
        let b = try SimulatedMac(name: "mac-b", root: root, syncFolder: folderB, vault: vault)
        let subtree = "devices/\(a.replica.deviceID.rawValue)"

        // "manifest", "records", or "<snapshot>/manifest" and "<snapshot>/records".
        func carry(_ what: String) throws {
            let parts = what.split(separator: "/").map(String.init)
            let source = parts.count == 2 ? root.appending(path: "snap-\(parts[0])/\(subtree)") : folderA.appending(path: subtree)
            let destination = folderB.appending(path: subtree)
            try fileManager.createDirectory(at: destination.appending(path: "records"), withIntermediateDirectories: true)
            switch parts.last {
            case "manifest":
                try? fileManager.removeItem(at: destination.appending(path: "manifest.plist"))
                try fileManager.copyItem(at: source.appending(path: "manifest.plist"), to: destination.appending(path: "manifest.plist"))
            default:
                for name in try fileManager.contentsOfDirectory(atPath: source.appending(path: "records").path(percentEncoded: false)) {
                    let target = destination.appending(path: "records/\(name)")
                    try? fileManager.removeItem(at: target)
                    try fileManager.copyItem(at: source.appending(path: "records/\(name)"), to: target)
                }
            }
        }
        func snapshot(_ name: String) throws {
            let target = root.appending(path: "snap-\(name)/\(subtree)")
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.copyItem(at: folderA.appending(path: subtree), to: target)
        }
        try body(a, b, carry, snapshot)
    }

    @Test("A manifest that arrives before its records is waited out, then followed")
    func manifestBeforeRecords() throws {
        try separatedPair { a, b, carry, _ in
            try a.writeNote(lostNote, text: "Arriving")
            _ = try a.sync()

            try carry("manifest")
            let early = try b.sync()
            #expect(early.adopted.isEmpty)
            #expect(early.warnings.contains { $0.contains("has not arrived yet") })

            try carry("records")
            _ = try b.sync()
            #expect(try b.texts() == ["Arriving"])
        }
    }

    @Test("A newer record ahead of its manifest, or an older one behind it, ends on the newest either way")
    func recordsAndManifestOutOfStep() throws {
        try separatedPair { a, b, carry, snapshot in
            try a.writeNote(lostNote, text: "v0")
            _ = try a.sync()
            try carry("manifest"); try carry("records")
            _ = try b.sync()

            a.clock.advance()
            try a.writeNote(lostNote, text: "v1")
            _ = try a.sync()
            try snapshot("v1")
            a.clock.advance()
            try a.writeNote(lostNote, text: "v2")
            _ = try a.sync()
            try snapshot("v2")

            // The v1 manifest with the v2 record already landed.
            try carry("v1/manifest"); try carry("v2/records")
            _ = try b.sync()
            #expect(try b.texts() == ["v2"])

            // Then, worse: the v2 manifest arrives, and the syncer briefly puts
            // the v1 record back (a delayed copy finishing late).
            try carry("v2/manifest"); try carry("v1/records")
            _ = try b.sync()
            #expect(try b.texts() == ["v2"])

            try carry("v2/records")
            _ = try b.sync()
            #expect(try b.texts() == ["v2"])
        }
    }

    @Test("A publish that fails loses nothing: what was taken in and edited goes out on the next pass")
    func failedPublishLosesNothing() throws {
        try SimulatedMac.pair { a, b, folder in
            _ = try a.sync()
            try b.writeNote("D0000000-0000-0000-0000-000000000002", text: "From B")
            _ = try b.sync()
            try a.writeNote("D0000000-0000-0000-0000-000000000003", text: "From A")

            // Its own subtree read-only: a full disk or a locked folder.
            let subtree = folder.appending(path: "devices/\(a.replica.deviceID.rawValue)")
            let paths = [subtree, subtree.appending(path: "records")].map { $0.path(percentEncoded: false) }
            for path in paths { try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path) }
            defer { for path in paths { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) } }

            #expect(throws: (any Error).self) { try a.sync() }
            #expect(try a.texts() == ["From A", "From B"])

            for path in paths { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
            _ = try a.sync()
            _ = try b.sync()
            #expect(try b.texts() == ["From A", "From B"])
        }
    }
}
