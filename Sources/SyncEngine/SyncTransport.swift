import Foundation
import StickiesFormat

/// What reading one file in the shared folder found.
///
/// Four answers rather than "bytes or nil", because a file provider can hold a
/// file without its contents being on this Mac. iCloud Drive's Optimize Mac
/// Storage does exactly that, and on macOS 27 the result is a *dataless* file:
/// listed under its own name and size, with nothing behind it. Measured
/// 2026-12-12: a process under `launchd` — the agent — cannot read one at all
/// (`EDEADLK`, at once), because the system's default policy does not fault
/// dataless files in; a shell started from an app may, and then reads it
/// transparently. Read with `try?`, the agent saw every evicted file as absent.
public enum FolderRead: Hashable, Sendable {
    case data(Data)
    case absent
    /// Held by the file provider but not on this Mac. A download has been asked
    /// for; the next pass will find it.
    case downloading
    /// There, and could not be read for some other reason.
    case unreadable(String)
}

/// One Mac's published manifest, as it was read, with the Mac that published it.
public struct PublishedManifest: Hashable, Sendable {
    public let device: DeviceID
    /// Never `.absent`: a device directory with no manifest yet is mid-copy and
    /// is not listed at all.
    public let contents: FolderRead

    public init(device: DeviceID, contents: FolderRead) {
        self.device = device
        self.contents = contents
    }
}

/// How a file in the folder can be away from this Mac, and how to fetch it.
///
/// A seam for the tests as much as anything: the kernel sets the dataless flag
/// and only a file provider can clear it, so nothing in a temporary directory
/// can be made evicted for real.
public protocol FolderStorage: Sendable {
    /// Present by name, contents not on this Mac.
    func isEvicted(_ url: URL) -> Bool
    /// Asks the file provider to bring the contents down, without waiting.
    func requestDownload(_ url: URL) throws
}

/// The real thing: the dataless flag, and iCloud's download request.
///
/// The flag rather than `URLUbiquitousItemDownloadingStatusKey`, which was
/// measured going stale: it still said "not downloaded" after the contents had
/// arrived. A download is asked for rather than the read allowed to fault the
/// file in (`MaterializeDatalessFiles` in the agent's plist, or
/// `setiopolicy_np` in the process), because a faulting read blocks the pass on
/// the network one file at a time, and a requested download does not block at
/// all. Measured from a `launchd` job: asked for, a 1 KB record was on disk
/// within half a second.
public struct FileProviderStorage: FolderStorage {
    public init() {}

    public func isEvicted(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0 else { return false }
        return info.st_flags & UInt32(SF_DATALESS) != 0
    }

    public func requestDownload(_ url: URL) throws {
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
    }
}

/// Moving opaque blobs between Macs.
///
/// The seam named in ARCHITECTURE #6, and since #55 it carries *bytes* rather
/// than notes — which is what SPEC.md principle 5 says a transport is: "any
/// medium that can carry opaque files between two Macs". A transport cannot
/// read what it moves, so it cannot be trusted with anything, and encryption
/// composes with every future one for free rather than being reimplemented in
/// each. `SealedChannel` is the only thing above it that turns blobs back into
/// notes.
///
/// The protocol is deliberately dumb — publish what this Mac holds, list who
/// else is out there, fetch one blob — because anything cleverer would push
/// merge policy into the transport.
public protocol SyncTransport: Sendable {
    /// Replaces this device's published state. Implementations must write only
    /// within their own device's area.
    func publish(manifest: Data, records: [RecordName: Data]) throws

    /// Every other device's manifest. One that cannot be read is skipped rather
    /// than failing the pass, so a single corrupt peer cannot stop the rest.
    func peerManifests(excluding device: DeviceID) throws -> [PublishedManifest]

    /// Fetches one blob. `.absent` when the peer's manifest advertises a record
    /// that has not landed yet — normal on a folder the underlying syncer is
    /// still copying.
    func record(_ name: RecordName, from device: DeviceID) -> FolderRead

    /// This device's own manifest as it last published it. `.absent` when it
    /// has never published, which is not the same thing as any of the others
    /// and must not be treated as them.
    func ownManifest() -> FolderRead

    /// The same place, publishing as `device` — what a replica needs after it
    /// forks to a new identifier.
    func publishing(as device: DeviceID) -> any SyncTransport

    /// This device's sign of life (#71), beside its manifest and never in it,
    /// so an idle Mac's manifest stays byte-identical. Not rewritten when
    /// unchanged.
    func publish(heartbeat: Data) throws

    /// A device's heartbeat as it last wrote it.
    func heartbeat(of device: DeviceID) -> FolderRead
}

/// A shared directory in which no device ever writes outside its own subtree.
///
/// ```
/// <root>/devices/<device-id>/manifest.plist
/// <root>/devices/<device-id>/records/<name>.rec
/// ```
///
/// The write-disjoint layout is the whole point (#6). iCloud Drive, Syncthing and
/// Dropbox all handle two devices writing the same file badly — producing their
/// own conflict copies, silently, outside our control. If each device only ever
/// writes its own subtree, the underlying syncer never sees a write-write
/// conflict and every reconciliation happens where this project can reason about
/// it.
///
/// Record names are opaque (`Vault.name(of:)`), so the folder does not list the
/// user's note identifiers either.
public struct FolderTransport: SyncTransport {
    public enum TransportError: Error, CustomStringConvertible {
        case rootUnavailable(path: String, underlying: String)

        public var description: String {
            switch self {
            case .rootUnavailable(let path, let underlying):
                "cannot use \(path) as a sync folder: \(underlying)"
            }
        }
    }

    static let recordExtension = "rec"
    static let manifestName = "manifest.plist"
    static let heartbeatName = "heartbeat.plist"

    private let root: URL
    private let device: DeviceID
    private let storage: any FolderStorage

    public init(root: URL, device: DeviceID, storage: any FolderStorage = FileProviderStorage()) {
        self.root = root
        self.device = device
        self.storage = storage
    }

    /// `FileManager.default` rather than an injected one: the transport has to
    /// be `Sendable` to cross a queue, `FileManager` is not, and no test has
    /// ever needed to substitute it — these tests use a real temporary folder,
    /// which is the thing being tested anyway.
    private var fileManager: FileManager { .default }

    var devicesDirectory: URL {
        root.appending(path: "devices", directoryHint: .isDirectory)
    }

    private func directory(for device: DeviceID) -> URL {
        devicesDirectory.appending(path: device.rawValue, directoryHint: .isDirectory)
    }

    private func manifestURL(for device: DeviceID) -> URL {
        directory(for: device).appending(path: Self.manifestName, directoryHint: .notDirectory)
    }

    private func recordsDirectory(for device: DeviceID) -> URL {
        directory(for: device).appending(path: "records", directoryHint: .isDirectory)
    }

    private func recordURL(_ name: RecordName, from device: DeviceID) -> URL {
        recordsDirectory(for: device)
            .appending(path: "\(name.rawValue).\(Self.recordExtension)", directoryHint: .notDirectory)
    }

    /// Records first, manifest last. A peer that reads mid-publish must never
    /// see a manifest advertising a record that has not landed — the other order
    /// would make `record(_:from:)` return nil for something the manifest
    /// promised, on every single pass.
    public func publish(manifest: Data, records: [RecordName: Data]) throws {
        let directory = recordsDirectory(for: device)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw TransportError.rootUnavailable(
                path: root.path(percentEncoded: false),
                underlying: error.localizedDescription
            )
        }

        var expected: Set<String> = []
        for (name, data) in records {
            let url = recordURL(name, from: device)
            expected.insert(url.lastPathComponent)

            // Skipping an identical rewrite keeps the underlying file syncer
            // idle when nothing has actually changed. iCloud Drive and Syncthing
            // both re-transfer a file whose mtime moved, content or not. Sealing
            // is deterministic precisely so that this comparison still works
            // (#56).
            if let existing = try? Data(contentsOf: url), existing == data { continue }
            try data.write(to: url, options: .atomic)
        }

        // A record for a note this Mac no longer knows about is dead weight, and
        // on a synced folder it is dead weight every peer keeps a copy of. This
        // is also what clears out the plaintext records written before
        // encryption: every name changed, so none of them is expected any more.
        let present = (try? fileManager.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for name in present where !expected.contains(name) && !name.hasPrefix(".") {
            try? fileManager.removeItem(
                at: directory.appending(path: name, directoryHint: .notDirectory)
            )
        }

        // Byte-identical manifests are not rewritten, for the same reason: an
        // agent polling every thirty seconds would otherwise push thousands of
        // identical files a day and wake every other device for each one (#49).
        let url = manifestURL(for: device)
        if let existing = try? Data(contentsOf: url), existing == manifest { return }
        try manifest.write(to: url, options: .atomic)
    }

    public func peerManifests(excluding device: DeviceID) throws -> [PublishedManifest] {
        guard fileManager.fileExists(atPath: devicesDirectory.path(percentEncoded: false)) else {
            return []
        }
        let names = try fileManager.contentsOfDirectory(
            atPath: devicesDirectory.path(percentEncoded: false)
        )

        return names.sorted()
            .filter { !$0.hasPrefix(".") && $0 != device.rawValue }
            .compactMap { name in
                // A manifest not there yet is mid-copy and skipped; one that is
                // there but evicted or unreadable is reported as such, never
                // left out as though the Mac did not exist. Whether its
                // *contents* make sense is the channel's business.
                let peer = DeviceID(rawValue: name)
                let contents = read(manifestURL(for: peer))
                return contents == .absent ? nil : PublishedManifest(device: peer, contents: contents)
            }
    }

    public func record(_ name: RecordName, from device: DeviceID) -> FolderRead {
        read(recordURL(name, from: device))
    }

    public func ownManifest() -> FolderRead {
        read(manifestURL(for: device))
    }

    public func publish(heartbeat: Data) throws {
        let url = directory(for: device).appending(path: Self.heartbeatName, directoryHint: .notDirectory)
        if let existing = try? Data(contentsOf: url), existing == heartbeat { return }
        try fileManager.createDirectory(at: directory(for: device), withIntermediateDirectories: true)
        try heartbeat.write(to: url, options: .atomic)
    }

    public func heartbeat(of device: DeviceID) -> FolderRead {
        read(directory(for: device).appending(path: Self.heartbeatName, directoryHint: .notDirectory))
    }

    public func publishing(as device: DeviceID) -> any SyncTransport {
        FolderTransport(root: root, device: device, storage: storage)
    }

    /// Every read of the folder goes through here, so no caller can mistake a
    /// file that is away from this Mac for one that does not exist.
    private func read(_ url: URL) -> FolderRead {
        guard fileManager.fileExists(atPath: url.path(percentEncoded: false)) else { return .absent }
        if storage.isEvicted(url) { return requestDownload(url) }
        do {
            return .data(try Data(contentsOf: url))
        } catch {
            // Evicted between the check and the read.
            if storage.isEvicted(url) { return requestDownload(url) }
            return .unreadable(error.localizedDescription)
        }
    }

    private func requestDownload(_ url: URL) -> FolderRead {
        do {
            try storage.requestDownload(url)
            return .downloading
        } catch {
            return .unreadable("not on this Mac, and asking for it failed: \(error.localizedDescription)")
        }
    }
}
