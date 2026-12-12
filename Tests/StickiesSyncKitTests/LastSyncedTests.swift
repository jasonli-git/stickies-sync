import Foundation
import StickiesFormat
import StickiesStore
import SyncEngine
import Testing
@testable import StickiesSyncKit

@Suite("Putting the container back to what this Mac last synced")
struct LastSyncedTests {
    private static func id(_ n: Int) -> String { String(format: "E0000000-0000-0000-0000-%012d", n) }

    /// Ten notes edited from "old" to "new" and synced to B, then A's container
    /// put back to the "old" ones — a Time Machine restore.
    private func restoredBehindItsBack(_ body: (SimulatedMac, SimulatedMac) throws -> Void) throws {
        try SimulatedMac.pair { a, b, _ in
            for n in 1...10 { try a.writeNote(Self.id(n), text: "old \(n)") }
            try settle(a, b)
            // Edited a few at a time, as a person does; all ten at once would
            // be held back by the very guard this is about.
            for batch in [1...4, 5...8, 9...10] {
                a.clock.advance()
                for n in batch { try a.writeNote(Self.id(n), text: "new \(n)") }
                try settle(a, b)
            }
            for n in 1...10 { try a.writeNote(Self.id(n), text: "old \(n)") }
            #expect(throws: Replica.ReconcileRefusal.self) { try a.sync() }
            try body(a, b)
        }
    }

    private func settle(_ a: SimulatedMac, _ b: SimulatedMac, rounds: Int = 4) throws {
        for _ in 0..<rounds {
            _ = try a.sync()
            _ = try b.sync()
        }
    }

    private func apply(_ request: ApplyRequest, on mac: SimulatedMac) throws {
        _ = try ApplyCoordinator.forHome(mac.home, processControl: ClosedStickies()).apply(request)
    }

    @Test("Everything at once: every note comes back, and nothing old reaches the other Mac")
    func everythingAtOnce() throws {
        try restoredBehindItsBack { a, b in
            let snapshot = try StickiesReader.forHome(a.home).read()
            let request = try LastSynced.request(restoring: snapshot, from: a.replica)
            #expect(request.notes.count == 10)
            try apply(request, on: a)

            try settle(a, b)
            let expected = (1...10).map { "new \($0)" }.sorted()
            #expect(try a.texts() == expected)
            #expect(try b.texts() == expected)
        }
    }

    @Test("One at a time is the trap: the notes not yet put back go out as edits")
    func oneAtATimeIsTheTrap() throws {
        try restoredBehindItsBack { a, b in
            let snapshot = try StickiesReader.forHome(a.home).read()
            let all = try LastSynced.request(restoring: snapshot, from: a.replica)
            for note in all.notes.prefix(5) {
                try apply(ApplyRequest(notes: [note]), on: a)
                _ = try? a.sync()  // the agent, between two restores
            }
            try settle(a, b)
            // What README's recovery section warns against, and why `--all` exists.
            #expect(try b.texts().contains { $0.hasPrefix("old") })
        }
    }

    @Test("A note made since is left alone, and a deleted note that came back is removed")
    func leavesNewNotesAndRemovesResurrectedOnes() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote(Self.id(1), text: "kept")
            try a.writeNote(Self.id(2), text: "deleted later")
            try settle(a, b)
            try a.deleteNote(Self.id(2))
            try settle(a, b)

            try a.writeNote(Self.id(2), text: "deleted later")  // the restore brings it back
            try a.writeNote(Self.id(3), text: "made since")

            let snapshot = try StickiesReader.forHome(a.home).read()
            let request = try LastSynced.request(restoring: snapshot, from: a.replica)
            #expect(request.notes.isEmpty)
            #expect(request.removing.map(\.rawValue) == [Self.id(2)])
        }
    }
}
