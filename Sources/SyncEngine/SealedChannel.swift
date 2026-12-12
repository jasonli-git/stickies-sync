import Foundation
import StickiesFormat

/// Notes in, blobs out. The only path from the sync logic to a transport.
///
/// Encryption is not a mode this can be run without: a channel cannot be built
/// without a `Vault`, and `SyncService` cannot reach a transport except through
/// a channel. SPEC.md F13 asks that a transport the user does not control never
/// sees plaintext, and the type system is a better place to keep that promise
/// than a flag someone forgets to set.
///
/// It is also where an unopenable peer stops. Sealed bytes that were not written
/// under this vault's key fail to open, so a `devices/` subtree published by
/// anything that lacks the key is reported and skipped rather than believed —
/// which is the second half of what this milestone is for. Such a peer cannot
/// even tell us its name: the name is inside the ciphertext.
public struct SealedChannel: Sendable {
    /// Why a peer's published bytes were not usable.
    public struct Unopened: Hashable, Sendable {
        public let device: DeviceID
        public let reason: String
    }

    public struct PeerReading: Sendable {
        public var manifests: [DeviceManifest] = []
        /// Read, and not sealed under this vault.
        public var unopened: [Unopened] = []
        /// Not on this Mac yet; a download has been asked for.
        public var downloading: [DeviceID] = []
        /// There, and would not read at all.
        public var unreadable: [Unopened] = []
    }

    /// What this Mac finds when it reads back its own last publication.
    public enum OwnPublication: Sendable {
        /// It has never published, under this identifier.
        case none
        case opened(DeviceManifest)
        /// Not on this Mac; a download has been asked for.
        case downloading
        /// On disk, and the bytes would not read.
        case unreadable(String)
        /// The bytes read but did not open under this vault — sealed before a
        /// `vault rotate`, or not written by this Mac at all.
        case unopenable(String)
    }

    /// What came back for one advertised record.
    public enum Fetched: Sendable {
        case arrived(SyncRecord)
        /// Advertised but not on disk yet — normal while the folder is copying.
        case notLandedYet
        /// On disk by name only; a download has been asked for.
        case downloading
        case unreadable(String)
    }

    private let transport: any SyncTransport
    private let vault: Vault
    private let device: DeviceID

    public init(transport: any SyncTransport, vault: Vault, device: DeviceID) {
        self.transport = transport
        self.vault = vault
        self.device = device
    }

    public var vaultID: String { vault.keyID }

    /// The same channel, speaking for `device` — after a fork.
    public func publishing(as device: DeviceID) -> SealedChannel {
        device == self.device
            ? self
            : SealedChannel(transport: transport.publishing(as: device), vault: vault, device: device)
    }

    public func publish(manifest: DeviceManifest, records: [SyncRecord]) throws {
        var sealed: [RecordName: Data] = [:]
        for record in records {
            sealed[vault.name(of: record.id)] = try vault.seal(record: record, publishedBy: device)
        }
        try transport.publish(
            manifest: try vault.seal(manifest: manifest, publishedBy: device),
            records: sealed
        )
    }

    /// What a device's heartbeat says.
    public enum Heartbeat: Hashable, Sendable {
        /// The hour of its last completed pass.
        case at(Date)
        /// It has written none: a version from before #71, or it has not
        /// completed a pass since.
        case none
        case downloading
        case unreadable(String)
    }

    /// Says this Mac completed a pass. Rounded down to the hour, so it changes
    /// — and the folder carries it to every other Mac — once an hour at most.
    public func beat(at time: Date) throws {
        let hour = Date(timeIntervalSince1970: (time.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
        try transport.publish(heartbeat: try vault.seal(heartbeat: hour, publishedBy: device))
    }

    public func heartbeat(of peer: DeviceID) -> Heartbeat {
        switch transport.heartbeat(of: peer) {
        case .absent: return .none
        case .downloading: return .downloading
        case .unreadable(let reason): return .unreadable(reason)
        case .data(let bytes):
            do {
                return .at(try vault.open(heartbeat: bytes, publishedBy: peer))
            } catch {
                return .unreadable(String(describing: error))
            }
        }
    }

    /// Every peer's manifest that this vault can open, and every one it cannot.
    ///
    /// One peer failing never stops the others: a Mac that has not been paired
    /// yet, or one still publishing the plaintext records that predate
    /// encryption, must not take the rest of the folder down with it.
    public func peerManifests() throws -> PeerReading {
        var reading = PeerReading()
        for published in try transport.peerManifests(excluding: device) {
            let bytes: Data
            switch published.contents {
            case .data(let read):
                bytes = read
            case .absent:
                continue
            case .downloading:
                reading.downloading.append(published.device)
                continue
            case .unreadable(let reason):
                reading.unreadable.append(Unopened(device: published.device, reason: reason))
                continue
            }
            do {
                reading.manifests.append(
                    try vault.open(manifest: bytes, publishedBy: published.device)
                )
            } catch {
                reading.unopened.append(
                    Unopened(device: published.device, reason: String(describing: error))
                )
            }
        }
        return reading
    }

    /// Read back, so a replica can tell whether it has forgotten anything it
    /// already told the other Macs.
    public func ownPublication() -> OwnPublication {
        let bytes: Data
        switch transport.ownManifest() {
        case .data(let read): bytes = read
        case .absent: return .none
        case .downloading: return .downloading
        case .unreadable(let reason): return .unreadable(reason)
        }
        do {
            return .opened(try vault.open(manifest: bytes, publishedBy: device))
        } catch {
            return .unopenable(String(describing: error))
        }
    }

    public func record(_ id: StickyID, from peer: DeviceID) throws -> Fetched {
        let name = vault.name(of: id)
        let data: Data
        switch transport.record(name, from: peer) {
        case .data(let read): data = read
        case .absent: return .notLandedYet
        case .downloading: return .downloading
        case .unreadable(let reason): return .unreadable(reason)
        }
        do {
            return .arrived(try vault.open(record: data, publishedBy: peer, named: name))
        } catch {
            return .unreadable(String(describing: error))
        }
    }
}
