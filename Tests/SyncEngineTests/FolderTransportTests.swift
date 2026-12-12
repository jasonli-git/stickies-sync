import Foundation
import Testing

@testable import SyncEngine

/// A file provider that has evicted everything whose path contains a fragment.
private final class EvictingStorage: FolderStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var evicted: [String] = []
    private var requests: [String] = []
    private var refusing = false

    func evict(_ fragment: String) { lock.withLock { evicted.append(fragment) } }
    func refuse() { lock.withLock { refusing = true } }
    var requested: [String] { lock.withLock { requests } }

    func isEvicted(_ url: URL) -> Bool {
        let path = url.path(percentEncoded: false)
        return lock.withLock { evicted.contains { path.contains($0) } }
    }

    func requestDownload(_ url: URL) throws {
        try lock.withLock {
            if refusing { throw CocoaError(.ubiquitousFileUnavailable) }
            requests.append(url.lastPathComponent)
        }
    }
}

@Suite("FolderTransport reads")
struct FolderTransportTests {
    private let mine = DeviceID(rawValue: "MINE-device")
    private let theirs = DeviceID(rawValue: "THEIRS-device")
    private let name = RecordName(derived: "0123456789abcdef")

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let root = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "FolderTransport-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func publish(_ device: DeviceID, in root: URL) throws {
        try FolderTransport(root: root, device: device)
            .publish(manifest: Data("manifest of \(device)".utf8), records: [name: Data("record".utf8)])
    }

    @Test("Present, absent and never-published read as themselves")
    func plainReads() throws {
        try withFolder { root in
            let transport = FolderTransport(root: root, device: mine)
            #expect(transport.ownManifest() == .absent)
            #expect(transport.record(name, from: theirs) == .absent)

            try publish(theirs, in: root)
            #expect(transport.record(name, from: theirs) == .data(Data("record".utf8)))
            #expect(try transport.peerManifests(excluding: mine)
                == [PublishedManifest(device: theirs, contents: .data(Data("manifest of \(theirs)".utf8)))])
        }
    }

    @Test("An evicted file is asked for and reads as downloading, never as absent")
    func evictedReadsAsDownloading() throws {
        try withFolder { root in
            try publish(theirs, in: root)
            try publish(mine, in: root)
            let storage = EvictingStorage()
            storage.evict("/devices/")
            let transport = FolderTransport(root: root, device: mine, storage: storage)

            #expect(transport.record(name, from: theirs) == .downloading)
            #expect(transport.ownManifest() == .downloading)
            #expect(try transport.peerManifests(excluding: mine)
                == [PublishedManifest(device: theirs, contents: .downloading)])
            #expect(storage.requested == ["\(name.rawValue).rec", "manifest.plist", "manifest.plist"])
        }
    }

    @Test("An evicted file the provider will not fetch reads as unreadable")
    func refusedDownloadIsUnreadable() throws {
        try withFolder { root in
            try publish(theirs, in: root)
            let storage = EvictingStorage()
            storage.evict("/records/")
            storage.refuse()
            let transport = FolderTransport(root: root, device: mine, storage: storage)

            guard case .unreadable(let reason) = transport.record(name, from: theirs) else {
                Issue.record("expected unreadable")
                return
            }
            #expect(reason.hasPrefix("not on this Mac, and asking for it failed"))
        }
    }

    @Test("A manifest that is there but will not read is reported, not skipped; one mid-copy is skipped")
    func unreadableManifestIsListed() throws {
        try withFolder { root in
            try publish(theirs, in: root)
            let manifest = root.appending(path: "devices/\(theirs.rawValue)/manifest.plist")
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: manifest.path(percentEncoded: false))
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o644], ofItemAtPath: manifest.path(percentEncoded: false)
                )
            }
            // A device directory with no manifest yet: still copying.
            try FileManager.default.createDirectory(
                at: root.appending(path: "devices/ARRIVING-device/records"), withIntermediateDirectories: true
            )

            let read = try FolderTransport(root: root, device: mine).peerManifests(excluding: mine)
            #expect(read.map(\.device) == [theirs])
            guard case .unreadable = read.first?.contents else {
                Issue.record("expected unreadable, got \(String(describing: read.first?.contents))")
                return
            }
        }
    }

    @Test("A real file in a plain folder is never taken for evicted")
    func plainFilesAreNotEvicted() throws {
        try withFolder { root in
            try publish(theirs, in: root)
            let manifest = root.appending(path: "devices/\(theirs.rawValue)/manifest.plist")
            #expect(!FileProviderStorage().isEvicted(manifest))
            #expect(!FileProviderStorage().isEvicted(root.appending(path: "does-not-exist")))
        }
    }

    @Test("Retargeting keeps the storage, so a forked Mac still asks for evicted files")
    func retargetingKeepsStorage() throws {
        try withFolder { root in
            try publish(theirs, in: root)
            let storage = EvictingStorage()
            storage.evict("/records/")
            let forked = FolderTransport(root: root, device: mine, storage: storage).publishing(as: theirs)
            #expect(forked.ownManifest() == .data(Data("manifest of \(theirs)".utf8)))
            #expect(forked.record(name, from: theirs) == .downloading)
        }
    }
}
