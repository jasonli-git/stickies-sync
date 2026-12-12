import Foundation
import StickiesFormat
import StickiesStore
import SyncEngine
import Testing
@testable import StickiesSyncKit

@Suite("A Mac that has never opened Stickies")
struct NeverOpenedStickiesTests {
    /// Not even `~/Library/Containers/com.apple.Stickies`: macOS creates the
    /// container the first time the app runs, and not before.
    private func neverOpened(_ mac: SimulatedMac) throws {
        let container = mac.home.appending(path: "Library/Containers/com.apple.Stickies", directoryHint: .isDirectory)
        try FileManager.default.removeItem(at: container)
    }

    @Test("It syncs and says what it is waiting for, then takes the notes in once Stickies has been opened")
    func waitsForStickiesThenTakesNotesIn() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("F0000000-0000-0000-0000-000000000001", text: "From A")
            _ = try a.sync()
            try neverOpened(b)

            // The pass succeeds: it publishes, and only the apply waits.
            let waiting = try b.sync()
            #expect(waiting.warnings.contains { $0.contains("never been opened") })
            #expect(!FileManager.default.fileExists(atPath: b.home.appending(path: "Library/Containers/com.apple.Stickies").path(percentEncoded: false)))

            // Opening Stickies is what creates the container.
            try FileManager.default.createDirectory(
                at: ContainerLocator.stickiesDirectory(homeDirectory: b.home).root,
                withIntermediateDirectories: true
            )
            _ = try b.sync()
            #expect(try b.texts() == ["From A"])
            _ = try a.sync()
            #expect(try a.texts() == ["From A"])
        }
    }

    @Test("It still publishes, so the other Macs see it")
    func stillPublishes() throws {
        try SimulatedMac.pair { a, b, folder in
            try neverOpened(b)
            _ = try b.sync()
            let devices = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "devices").path(percentEncoded: false))
            #expect(devices.contains(b.replica.deviceID.rawValue))
            _ = try a.sync()
        }
    }

    @Test("With nothing to take in, a pass succeeds and publishes nothing")
    func nothingToTakeIn() throws {
        try SimulatedMac.pair { _, b, _ in
            try neverOpened(b)
            let outcome = try b.sync()
            #expect(outcome.adopted.isEmpty)
            #expect(try b.notes().isEmpty)
        }
    }

    @Test("A container that cannot be listed still fails: only absence reads as empty")
    func unlistableStillFails() throws {
        try SimulatedMac.pair { a, b, _ in
            try a.writeNote("F0000000-0000-0000-0000-000000000002", text: "From A")
            _ = try a.sync()
            let root = ContainerLocator.stickiesDirectory(homeDirectory: b.home).root.path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root) }
            #expect(throws: (any Error).self) { try b.sync() }
        }
    }
}
