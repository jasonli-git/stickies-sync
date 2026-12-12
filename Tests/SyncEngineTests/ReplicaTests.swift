import CoreGraphics
import Foundation
import StickiesFormat
import Testing

@testable import SyncEngine

@Suite("Replica")
struct ReplicaTests {
    /// A clock the tests advance by hand, so retained versions get distinct,
    /// ordered timestamps without any sleeping.
    final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_770_000_000)

        func now() -> Date { lock.withLock { current } }

        func advance(_ seconds: TimeInterval = 1) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }
    }

    private func makeReplica(
        database: Database? = nil,
        clock: TestClock = TestClock(),
        versionRetention: Int = Replica.defaultVersionRetention
    ) throws -> Replica {
        try Replica(
            database: try database ?? Database.inMemory(),
            deviceName: "test-mac",
            versionRetention: versionRetention,
            now: clock.now
        )
    }

    // MARK: - Identity and migration

    @Test("A replica keeps one device identity across reopens")
    func deviceIdentityIsStable() throws {
        let database = try Database.inMemory()
        let first = try Replica(database: database, deviceName: "test-mac")
        let second = try Replica(database: database, deviceName: "renamed")

        // Every version vector already written refers to it, so it must not be
        // regenerated.
        #expect(second.deviceID == first.deviceID)
        #expect(second.deviceName == "test-mac")
    }

    @Test("Migrating an already-migrated database is a no-op")
    func migrationIsIdempotent() throws {
        let database = try Database.inMemory()
        _ = try Replica(database: database)
        _ = try Replica(database: database)

        // Every migration applied exactly once, however many there are.
        #expect(
            try database.query("PRAGMA user_version").first?.integer("user_version")
                == Schema.migrations.count
        )
    }

    @Test("Notes predating the origin column are attributed to this Mac on open")
    func backfillsOriginForOlderRows() throws {
        let database = try Database.inMemory()
        let replica = try makeReplica(database: database)
        _ = try replica.reconcile(with: [try note("17")])

        // Exactly what a replica built before Milestone 4 looks like: the column
        // exists with its empty default and nothing has rewritten it.
        try database.run("UPDATE notes SET origin_device = ''")

        let reopened = try Replica(database: database, deviceName: "test-mac")
        let known = try #require(try reopened.knownNote(try stickyID("17")))

        // Left empty, this Mac publishes records with no origin, and the
        // receiving Mac files every version under sequence zero, each
        // overwriting the last.
        #expect(known.origin == reopened.deviceID)
        #expect(try reopened.localRecords().first?.origin == reopened.deviceID)
    }

    // MARK: - Classification

    @Test("A container seen for the first time reports every note as added")
    func firstScanReportsAdditions() throws {
        let replica = try makeReplica()

        let changes = try replica.reconcile(with: [try note("17"), try note("18")])

        #expect(changes.map(\.kind) == [.added, .added])
        #expect(changes.map(\.id.rawValue) == ["17", "18"])
        #expect(changes.allSatisfy { $0.version[replica.deviceID] == 1 })
    }

    @Test("Scanning an unchanged container reports nothing")
    func unchangedContainerReportsNothing() throws {
        let replica = try makeReplica()
        let notes = [try note("17"), try note("18")]
        _ = try replica.reconcile(with: notes)

        // The property the watcher depends on: FSEvents fires for reasons that
        // are not edits, and a scan must be free to run at any time.
        #expect(try replica.reconcile(with: notes).isEmpty)
        #expect(try replica.reconcile(with: notes).isEmpty)
    }

    @Test("Editing the text reports a content change and bumps the version")
    func detectsAContentEdit() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17", text: "Milk")])
        clock.advance()

        let changes = try replica.reconcile(with: [try note("17", text: "Milk and eggs")])

        let change = try #require(changes.first)
        #expect(change.kind == .edited)
        #expect(change.contentChanged)
        #expect(change.geometryChanged == false)
        #expect(change.version[replica.deviceID] == 2)
    }

    @Test("Moving a window is recorded here and never published")
    func detectsAWindowMove() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17")])
        clock.advance()
        let versionsBefore = try replica.versions(of: try stickyID("17")).count

        let moved = try note("17", state: try windowState("17", frame: CGRect(x: 900, y: 40, width: 300, height: 200)))
        let change = try #require(try replica.reconcile(with: [moved]).first)

        #expect(change.isGeometryOnly)
        #expect(change.contentChanged == false)

        // The counter does not advance and no version is retained, so nothing
        // about the move can reach another Mac. Stickies rewrites frames by
        // itself whenever a note does not fit the screen.
        #expect(change.version[replica.deviceID] == 1)
        #expect(try replica.knownNote(try stickyID("17"))?.version[replica.deviceID] == 1)
        #expect(try replica.versions(of: try stickyID("17")).count == versionsBefore)

        // Recorded all the same, so the next scan is quiet.
        #expect(try replica.reconcile(with: [moved]).isEmpty)
    }

    @Test("A note that disappears is tombstoned, once")
    func detectsADeletion() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17"), try note("18")])
        clock.advance()

        let changes = try replica.reconcile(with: [try note("17")])

        #expect(changes.map(\.kind) == [.deleted])
        #expect(changes.first?.id.rawValue == "18")
        #expect(try replica.knownNote(try stickyID("18"))?.isDeleted == true)

        // Reported once: a tombstoned note stays tombstoned rather than being
        // rediscovered on every later scan.
        clock.advance()
        #expect(try replica.reconcile(with: [try note("17")]).isEmpty)
    }

    @Test("A note that is on disk but unreadable is not mistaken for a deletion")
    func doesNotTombstoneAnUnreadableNote() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17"), try note("18")])
        clock.advance()

        // 18 is still on disk; this pass simply could not read it.
        let changes = try replica.reconcile(
            with: [try note("17")],
            presentButUnreadable: [try stickyID("18")]
        )

        #expect(changes.isEmpty)
        #expect(try replica.knownNote(try stickyID("18"))?.isDeleted == false)

        // Nothing new to say about it, so its published record is untouched:
        // still content, still version 1. Publishing a tombstone here is what
        // deleted a live note on the other Mac.
        let record = try #require(try replica.localRecord(try stickyID("18")))
        #expect(record.isDeletion == false)
        #expect(record.note != nil)
        #expect(record.version[replica.deviceID] == 1)
    }

    @Test("An unreadable note does not stop a real deletion being recorded")
    func tombstonesRealDeletionsAlongsideAnUnreadableNote() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17"), try note("18"), try note("19")])
        clock.advance()

        let changes = try replica.reconcile(
            with: [try note("17")],
            presentButUnreadable: [try stickyID("18")]
        )

        // 19 really is gone. The exemption is per-note, not a reason to stop
        // recording deletions.
        #expect(changes.map(\.id.rawValue) == ["19"])
        #expect(changes.map(\.kind) == [.deleted])
    }

    @Test("A deleted note that comes back is distinguished from a new one")
    func detectsAReappearance() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17")])
        clock.advance()
        // The only note going is the empty-container case; confirmed, as a person would.
        _ = try replica.reconcile(with: [], confirmingLargeChange: true)
        clock.advance()

        let change = try #require(try replica.reconcile(with: [try note("17")]).first)

        #expect(change.kind == .reappeared)
        #expect(try replica.knownNote(try stickyID("17"))?.isDeleted == false)
    }

    @Test("A note both edited and moved reports both")
    func detectsBothAtOnce() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17", text: "Milk")])
        clock.advance()

        let changed = try note(
            "17",
            text: "Bread",
            state: try windowState("17", frame: CGRect(x: 500, y: 500, width: 300, height: 200))
        )
        let change = try #require(try replica.reconcile(with: [changed]).first)

        #expect(change.contentChanged)
        #expect(change.geometryChanged)
        #expect(change.isGeometryOnly == false)
        // Content moved too, so this one does publish.
        #expect(change.version[replica.deviceID] == 2)
    }

    // MARK: - History

    @Test("Every change retains a version, newest first")
    func retainsVersions() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17", text: "One")])
        clock.advance()
        _ = try replica.reconcile(with: [try note("17", text: "Two")])
        clock.advance()
        _ = try replica.reconcile(with: [try note("17", text: "Three")])

        let versions = try replica.versions(of: try stickyID("17"))

        #expect(versions.count == 3)
        #expect(versions.map(\.seq) == [3, 2, 1])
        #expect(versions.first?.note?.package.plainTextForTesting?.contains("Three") == true)
        #expect(versions.last?.note?.package.plainTextForTesting?.contains("One") == true)
    }

    @Test("A retained version reproduces the note's bytes exactly")
    func retainedVersionsAreFaithful() throws {
        let replica = try makeReplica()
        let original = try note("17", text: "Milk", attachments: ["photo.png": Data([0x89, 0x50])])
        _ = try replica.reconcile(with: [original])

        let restored = try #require(try replica.versions(of: try stickyID("17")).first?.note)

        #expect(restored == original)
        #expect(restored.package.files == original.package.files)
    }

    @Test("Only the newest versions are retained")
    func prunesOldVersions() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock, versionRetention: 3)

        for index in 1...6 {
            _ = try replica.reconcile(with: [try note("17", text: "Version \(index)")])
            clock.advance()
        }

        let versions = try replica.versions(of: try stickyID("17"))
        #expect(versions.count == 3)
        #expect(versions.map(\.seq) == [6, 5, 4])
    }

    // MARK: - Deletion and recovery

    @Test("A deletion is recorded as a tombstone with no content of its own")
    func deletionRecordsATombstone() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17", text: "Do not lose me")])
        clock.advance()
        // The only note going is the empty-container case; confirmed, as a person would.
        _ = try replica.reconcile(with: [], confirmingLargeChange: true)

        let versions = try replica.versions(of: try stickyID("17"))

        #expect(versions.first?.isDeletion == true)
        #expect(versions.first?.note == nil)
        #expect(versions.count == 2)
    }

    @Test("A deleted note can still be recovered from the version before it")
    func recoversADeletedNote() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        let original = try note("17", text: "Do not lose me")
        _ = try replica.reconcile(with: [original])
        clock.advance()
        // The only note going is the empty-container case; confirmed, as a person would.
        _ = try replica.reconcile(with: [], confirmingLargeChange: true)

        // SPEC.md F8: a deletion is a tombstone with recoverable content, not an
        // erasure.
        let recoverable = try #require(try replica.newestRecoverableVersion(of: try stickyID("17")))
        #expect(recoverable.note == original)
        #expect(try replica.recoverableDeletedNotes().map(\.id.rawValue) == ["17"])
    }

    @Test("An empty container on the very first scan reports nothing")
    func emptyFirstScanIsQuiet() throws {
        #expect(try makeReplica().reconcile(with: []).isEmpty)
    }

    // MARK: - A container that reads as empty

    @Test("A container that reads as empty is refused while notes are live, and nothing is recorded")
    func emptyContainerIsRefused() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17"), try note("18")])
        let before = try replica.knownNotes()
        clock.advance()

        // A read that succeeds and finds nothing — what a macOS that gates the
        // container with an empty listing would hand over. Recording it would
        // publish two deletions, and every other Mac would obey.
        #expect(throws: Replica.ReconcileRefusal.containerReadAsEmpty(liveNotes: 2)) {
            try replica.reconcile(with: [])
        }
        #expect(try replica.knownNotes() == before)
        #expect(try replica.versions(of: try stickyID("17")).count == 1)
    }

    @Test("Confirming an empty container records every live note as deleted")
    func confirmedEmptyContainerIsRecorded() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17"), try note("18")])
        clock.advance()

        let changes = try replica.reconcile(with: [], confirmingLargeChange: true)

        #expect(changes.map(\.kind) == [.deleted, .deleted])
        #expect(try replica.recoverableDeletedNotes().count == 2)
    }

    @Test("An empty container is not refused once every known note is already deleted")
    func emptyAfterDeletionsIsQuiet() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17")])
        clock.advance()
        _ = try replica.reconcile(with: [], confirmingLargeChange: true)
        clock.advance()

        // Nothing live is at stake, so there is nothing to refuse — otherwise a
        // Mac that emptied its container once would need confirming forever.
        #expect(try replica.reconcile(with: []).isEmpty)
    }

    @Test("Notes that are present but unreadable are not an empty container")
    func unreadableNotesAreNotEmptiness() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17"), try note("18")])
        clock.advance()

        // #53's case, for every note at once: the container is there and listed,
        // it just could not be read. Left alone, and not refused — refusing would
        // turn a transient read failure into a stopped pass.
        let changes = try replica.reconcile(
            with: [],
            presentButUnreadable: [try stickyID("17"), try stickyID("18")]
        )
        #expect(changes.isEmpty)
        #expect(try replica.knownNotes().allSatisfy { !$0.isDeleted })
    }

    // MARK: - Which Mac a replica belongs to

    @Test("A replica reopened on the same Mac keeps its identifier")
    func sameMacKeepsIdentity() throws {
        let database = try Database.inMemory()
        let first = try Replica(database: database, deviceName: "mini", host: "host-1")
        let again = try Replica(database: database, deviceName: "mini", host: "host-1")

        #expect(again.deviceID == first.deviceID)
        #expect(again.takeUnreportedFork() == nil)
        #expect(try again.formerIdentities().isEmpty)
    }

    @Test("A replica from before host binding adopts the Mac it is opened on, without forking")
    func unboundReplicaAdoptsItsMac() throws {
        let database = try Database.inMemory()
        let old = try Replica(database: database, deviceName: "mini", host: nil)
        let adopted = try Replica(database: database, deviceName: "mini", host: "host-1")
        let reopened = try Replica(database: database, deviceName: "mini", host: "host-1")

        #expect(adopted.deviceID == old.deviceID)
        #expect(reopened.deviceID == old.deviceID)
        #expect(adopted.takeUnreportedFork() == nil)
    }

    @Test("A replica opened on another Mac forks before anything is stamped, keeping what it knows")
    func movedReplicaForks() throws {
        let clock = TestClock()
        let database = try Database.inMemory()
        let original = try Replica(database: database, deviceName: "old-mac", host: "host-1", now: clock.now)
        _ = try original.reconcile(with: [try note("1", text: "Kept")])
        clock.advance()

        let moved = try Replica(database: database, deviceName: "new-mac", host: "host-2", now: clock.now)

        #expect(moved.deviceID != original.deviceID)
        #expect(moved.deviceName == "new-mac")
        #expect(try moved.formerIdentities() == [original.deviceID: .openedOnAnotherMac])
        let fork = try #require(moved.takeUnreportedFork())
        #expect(fork == Replica.Fork(former: original.deviceID, successor: moved.deviceID, reason: .openedOnAnotherMac))
        #expect(moved.takeUnreportedFork() == nil)

        // The old identifier is now a foreign counter, and the next edit is
        // stamped with the new one only.
        let changes = try moved.reconcile(with: [try note("1", text: "Edited on the new Mac")])
        #expect(changes.first?.version == VersionVector(counters: [original.deviceID: 1, moved.deviceID: 1]))
    }

    @Test("Forking keeps every note, vector and version, and the next open keeps the new identifier")
    func forkIsDurable() throws {
        let clock = TestClock()
        let database = try Database.inMemory()
        let replica = try Replica(database: database, deviceName: "mini", host: "host-1", now: clock.now)
        _ = try replica.reconcile(with: [try note("1", text: "One"), try note("2", text: "Two")])
        let before = try replica.knownNotes()
        let former = replica.deviceID

        let fork = try replica.fork(because: .behindItsPublication)

        #expect(fork.former == former && fork.successor == replica.deviceID)
        #expect(try replica.knownNotes() == before)
        #expect(try replica.versions(of: try stickyID("1")).count == 1)
        let reopened = try Replica(database: database, deviceName: "mini", host: "host-1", now: clock.now)
        #expect(reopened.deviceID == fork.successor)
        #expect(try reopened.formerIdentities() == [former: .behindItsPublication])
    }

    // MARK: - A change too large to be an edit

    /// Stands in for AppKit's RTF reader, which this target cannot load: the
    /// rich text's bytes are the text. A note whose package gains an attachment
    /// therefore changes its bytes without changing its text — the shape of
    /// Stickies re-saving a note it was handed.
    private let readText: (NotePackage) -> String? = { String(decoding: $0.richText, as: UTF8.self) }

    private func ids(_ range: ClosedRange<Int>) -> [String] { range.map(String.init) }

    private func seeded(_ count: Int, clock: TestClock) throws -> Replica {
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: try ids(1...count).map { try note($0, text: "v1 \($0)") })
        clock.advance()
        return replica
    }

    @Test("Rewriting the text of more than half the notes is refused, and nothing is recorded")
    func wholesaleRewriteIsRefused() throws {
        let clock = TestClock()
        let replica = try seeded(8, clock: clock)
        let before = try replica.knownNotes()

        // What a Time Machine restore of the container reads as: every note
        // edited at once, to older text.
        let restored = try ids(1...5).map { try note($0, text: "older \($0)") }
            + ids(6...8).map { try note($0, text: "v1 \($0)") }

        #expect(
            throws: Replica.ReconcileRefusal.changeTooLarge(
                overwriting: try ids(1...5).map(stickyID),
                deleting: [],
                liveNotes: 8
            )
        ) {
            try replica.reconcile(with: restored, readingText: readText)
        }
        #expect(try replica.knownNotes() == before)
        #expect(try replica.versions(of: try stickyID("1")).count == 1)
    }

    @Test("Exactly half is not more than half")
    func halfIsAllowed() throws {
        let clock = TestClock()
        let replica = try seeded(10, clock: clock)

        let edited = try ids(1...5).map { try note($0, text: "v2 \($0)") }
            + ids(6...10).map { try note($0, text: "v1 \($0)") }

        #expect(try replica.reconcile(with: edited, readingText: readText).count == 5)
    }

    @Test("Below the minimum nothing is refused, however large the share")
    func smallContainersAreNeverStopped() throws {
        let clock = TestClock()
        let replica = try seeded(4, clock: clock)

        // Every note in a four-note container: all of it, and still just
        // someone editing.
        let edited = try ids(1...4).map { try note($0, text: "v2 \($0)") }

        #expect(try replica.reconcile(with: edited, readingText: readText).count == 4)
    }

    @Test("Deletions count toward the share alongside rewrites")
    func deletionsAndRewritesAddUp() throws {
        let clock = TestClock()
        let replica = try seeded(10, clock: clock)

        // Three rewritten, three gone, four untouched: six of ten.
        let after = try ids(1...3).map { try note($0, text: "v2 \($0)") }
            + ids(7...10).map { try note($0, text: "v1 \($0)") }

        #expect(
            throws: Replica.ReconcileRefusal.changeTooLarge(
                overwriting: try ids(1...3).map(stickyID),
                deleting: try ids(4...6).map(stickyID),
                liveNotes: 10
            )
        ) {
            try replica.reconcile(with: after, readingText: readText)
        }
    }

    @Test("A package re-saved with the same text does not count")
    func resavesAreNotRewrites() throws {
        let clock = TestClock()
        let replica = try seeded(6, clock: clock)

        let resaved = try ids(1...6).map {
            try note($0, text: "v1 \($0)", attachments: ["resaved": Data("by Stickies".utf8)])
        }

        // Still recorded as edits — the bytes did change — but not as a
        // wholesale rewrite, which is what a first pairing would otherwise
        // trip over on the Mac that just received everything.
        #expect(try replica.reconcile(with: resaved, readingText: readText).count == 6)
    }

    @Test("Without a text reader any byte change counts, which refuses more and never less")
    func noReaderIsTheStricterReading() throws {
        let clock = TestClock()
        let replica = try seeded(6, clock: clock)

        let resaved = try ids(1...6).map {
            try note($0, text: "v1 \($0)", attachments: ["resaved": Data("by Stickies".utf8)])
        }

        #expect(throws: Replica.ReconcileRefusal.self) {
            try replica.reconcile(with: resaved)
        }
    }

    @Test("New notes do not count: adding overwrites nothing anywhere")
    func additionsAreNotAtStake() throws {
        let clock = TestClock()
        let replica = try seeded(2, clock: clock)

        let grown = try ids(1...12).map { try note($0, text: "v1 \($0)") }

        #expect(try replica.reconcile(with: grown, readingText: readText).count == 10)
    }

    @Test("A confirmed large change is recorded in full")
    func confirmedLargeChangeIsRecorded() throws {
        let clock = TestClock()
        let replica = try seeded(8, clock: clock)

        let edited = try ids(1...8).map { try note($0, text: "v2 \($0)") }
        let changes = try replica.reconcile(
            with: edited,
            confirmingLargeChange: true,
            readingText: readText
        )

        #expect(changes.count == 8)
        #expect(try replica.versions(of: try stickyID("1")).count == 2)
    }

    @Test("Confirming an empty container of many notes is not then refused as too large")
    func confirmationCoversBothRefusals() throws {
        let clock = TestClock()
        let replica = try seeded(8, clock: clock)

        // The empty container is the large change's special case, so one
        // confirmation has to answer both — otherwise it could never be given.
        let changes = try replica.reconcile(with: [], confirmingLargeChange: true, readingText: readText)

        #expect(changes.count == 8)
        #expect(changes.allSatisfy { $0.kind == .deleted })
    }

    @Test("Deleting some notes but not all is an ordinary pass")
    func partialDeletionIsUnaffected() throws {
        let clock = TestClock()
        let replica = try makeReplica(clock: clock)
        _ = try replica.reconcile(with: [try note("17"), try note("18")])
        clock.advance()

        let changes = try replica.reconcile(with: [try note("18")])

        #expect(changes.map(\.id.rawValue) == ["17"])
        #expect(changes.map(\.kind) == [.deleted])
    }
}

extension NotePackage {
    /// The reader's `plainText` lives in StickiesStore, which SyncEngine
    /// deliberately does not depend on; these tests only need to see the text
    /// they wrote.
    var plainTextForTesting: String? {
        String(data: richText, encoding: .utf8)
    }
}
