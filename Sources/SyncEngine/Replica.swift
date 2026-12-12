import Foundation
import StickiesFormat

/// One difference between what the container holds and what the replica
/// believed.
public struct NoteChange: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: String, Sendable {
        case added
        case edited
        case deleted
        /// A note that had been tombstoned is on disk again.
        case reappeared
    }

    public let id: StickyID
    public let kind: Kind
    public let contentChanged: Bool
    /// Colour, translucency, floating — the parts of the window state that
    /// describe the note rather than the screen.
    public let appearanceChanged: Bool
    /// Frame, size, z-order. Recorded, never published.
    public let geometryChanged: Bool
    public let version: VersionVector

    /// The window moved or resized and nothing else changed.
    ///
    /// These never leave the Mac. Stickies rewrites frames by itself whenever a
    /// note does not fit the screen, so treating a move as a syncable edit drags
    /// every Mac's layout down to the smallest display in the set — measured,
    /// not hypothetical.
    public var isGeometryOnly: Bool {
        kind == .edited && !contentChanged && !appearanceChanged && geometryChanged
    }

    public var description: String {
        let detail =
            switch (kind, contentChanged, appearanceChanged, geometryChanged) {
            case (.edited, false, false, true): "moved (stays on this Mac)"
            case (.edited, true, _, _): "edited: text"
            case (.edited, false, true, _): "edited: appearance"
            default: kind.rawValue
            }
        return "\(id) \(detail)"
    }
}

/// What the replica believes about one note.
public struct KnownNote: Hashable, Sendable {
    public let id: StickyID
    public let digest: NoteDigest
    public let isDeleted: Bool
    public let updatedAt: Date
    public let version: VersionVector
    /// The Mac whose change produced this state. Not necessarily this Mac: a
    /// note adopted from a peer keeps that peer's identity, which is what stops
    /// a relayed note from being re-attributed on every hop.
    public let origin: DeviceID
}

/// One retained version of a note.
public struct RetainedVersion: Hashable, Sendable {
    public let id: StickyID
    public let deviceID: DeviceID
    public let seq: Int
    public let isDeletion: Bool
    public let recordedAt: Date
    /// The note as it was. `nil` for a deletion, whose content lives in the
    /// version recorded before it.
    public let note: StickyNote?
}

/// The local record of every note this Mac knows about: what it currently is,
/// how it came to be that way, and what it used to be.
///
/// Knows nothing about Macs, containers, or networks — it is handed
/// `[StickyNote]` and hands back what changed. That boundary is what lets
/// Milestone 4 drive it from a transport without the engine learning what a
/// transport is.
public final class Replica {
    /// Versions retained per note before the oldest are dropped. Twenty covers
    /// "I broke this note yesterday" without the database growing without bound.
    public static let defaultVersionRetention = 20

    /// This replica giving up one device identifier for a new one.
    public struct Fork: Hashable, Sendable, CustomStringConvertible {
        public enum Reason: String, Sendable {
            /// The replica was created on a different Mac: copied by Migration
            /// Assistant, a cloned disk, or a restore onto new hardware.
            case openedOnAnotherMac = "opened-on-another-mac"
            /// This Mac's own publication holds versions the replica does not —
            /// it was restored from a backup — and at least one note on disk
            /// cannot be matched to either.
            case behindItsPublication = "behind-its-publication"
        }

        public let former: DeviceID
        public let successor: DeviceID
        public let reason: Reason

        public var description: String {
            switch reason {
            case .openedOnAnotherMac:
                "this Mac's sync database was made on another Mac — copied by Migration Assistant, "
                    + "a cloned disk, or a restore onto new hardware. It now syncs as a new device "
                    + "(\(successor), was \(former)) so the two Macs never claim the same one. "
                    + "Nothing it held was discarded"
            case .behindItsPublication:
                "this Mac's sync database is older than what it last published, so it was restored "
                    + "from a backup, and some notes on disk match neither. It now syncs as a new "
                    + "device (\(successor), was \(former)), and what it published before is read "
                    + "like another Mac's: newer versions come back, and a note changed on both "
                    + "sides keeps both as a conflict copy. Nothing was discarded"
            }
        }
    }

    /// Changes only by `fork(because:)`. Every other write path treats it as
    /// fixed, and every vector in the history that names it stays valid after a
    /// fork: the old identifier becomes one more foreign device.
    public private(set) var deviceID: DeviceID
    public private(set) var deviceName: String

    /// A fork this process has not told anyone about yet; see
    /// `takeUnreportedFork()`.
    private var unreportedFork: Fork?

    private let database: Database
    private let versionRetention: Int
    private let now: () -> Date
    private let formatter: ISO8601DateFormatter

    /// `host` is this Mac as `HostIdentity` names it; `nil` skips the check
    /// that the replica belongs here, for a Mac that will not say.
    public init(
        database: Database,
        deviceName: String = ProcessInfo.processInfo.hostName,
        host: String? = HostIdentity.current(),
        versionRetention: Int = defaultVersionRetention,
        now: @escaping () -> Date = Date.init
    ) throws {
        self.database = database
        self.versionRetention = versionRetention
        self.now = now
        self.formatter = Self.makeFormatter()

        try Schema.migrate(database)

        // The device row changes only by forking, which keeps every vector in
        // the history valid: the old identifier becomes a foreign device.
        let existing = try database.query("SELECT device_id, name, host FROM device WHERE singleton = 0").first
        if let existing, let id = existing.text("device_id") {
            self.deviceID = DeviceID(rawValue: id)
            self.deviceName = existing.text("name") ?? deviceName

            let recorded = existing.text("host") ?? ""
            if let host, recorded.isEmpty {
                try database.run("UPDATE device SET host = ? WHERE singleton = 0", [.text(host)])
            } else if let host, recorded != host {
                // Before anything else can bump a counter under an identifier
                // the original Mac is still using.
                try fork(because: .openedOnAnotherMac, host: host, name: deviceName)
            }
        } else {
            let generated = DeviceID.generate()
            try database.run(
                "INSERT INTO device (singleton, device_id, name, host) VALUES (0, ?, ?, ?)",
                [.text(generated.rawValue), .text(deviceName), .text(host ?? "")]
            )
            self.deviceID = generated
            self.deviceName = deviceName
        }

        // Rows that predate the origin column carry its empty default. They can
        // only have originated here — the column arrived with syncing — but the
        // backfill has to happen after the device row exists, so the migration
        // itself cannot do it. Leaving them empty publishes records with no
        // origin, and the receiving Mac then files every version of that note
        // under sequence zero, each overwriting the last.
        try database.run(
            "UPDATE notes SET origin_device = ? WHERE origin_device = ''",
            [.text(deviceID.rawValue)]
        )
        try backfillDigests()
    }

    /// Recomputes the digests of rows written before geometry was split out of
    /// appearance.
    ///
    /// Those rows hashed both halves together, so their appearance digest cannot
    /// match what this version computes. Left alone, the next scan would report
    /// every note as edited — and two Macs both doing that would each bump their
    /// own counter on every note and then conflict over all of them at once.
    /// Recomputing from retained history is silent and changes no vectors.
    private func backfillDigests() throws {
        for row in try database.query("SELECT sticky_id FROM notes WHERE geometry_hash = ''") {
            guard let raw = row.text("sticky_id"), let id = StickyID(rawValue: raw),
                  let note = try newestRecoverableVersion(of: id)?.note
            else { continue }

            let digest = NoteDigest(note)
            try database.run(
                """
                UPDATE notes SET content_hash = ?, appearance_hash = ?, geometry_hash = ?
                WHERE sticky_id = ?
                """,
                [
                    .text(digest.content), .text(digest.appearance),
                    .text(digest.geometry), .text(id.rawValue),
                ]
            )
        }
    }

    public static func open(
        at url: URL,
        deviceName: String = ProcessInfo.processInfo.hostName,
        host: String? = HostIdentity.current(),
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init
    ) throws -> Replica {
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try Replica(
            database: try Database(path: url.path(percentEncoded: false)),
            deviceName: deviceName,
            host: host,
            now: now
        )
    }

    // MARK: - Reconciliation

    /// Why `reconcile` declined to record anything. When it throws one of these,
    /// the replica is exactly as it was.
    public enum ReconcileRefusal: Error, Equatable, CustomStringConvertible {
        /// The container read with no notes in it at all — none readable, none
        /// present-but-unreadable — while the replica holds `liveNotes` that are
        /// not deleted.
        case containerReadAsEmpty(liveNotes: Int)
        /// The pass would rewrite the text of `overwriting` and delete `deleting`
        /// — together more than half of the `liveNotes` it began with, and at
        /// least `Replica.largeChangeMinimum`.
        case changeTooLarge(overwriting: [StickyID], deleting: [StickyID], liveNotes: Int)

        public var description: String {
            switch self {
            case .containerReadAsEmpty(let liveNotes):
                "the Stickies container read as empty, but \(liveNotes) note(s) were in it at the last scan. "
                    + "Nothing was recorded as deleted and nothing was synced: a read that suddenly "
                    + "finds nothing is likelier to be a container this process can no longer see "
                    + "than a user who deleted everything"
            case .changeTooLarge(let overwriting, let deleting, let liveNotes):
                "this pass would change the text of \(overwriting.count) and delete \(deleting.count) "
                    + "of the \(liveNotes) note(s) this Mac knew about — more than half at once, which is "
                    + "what a restored or replaced container looks like rather than editing. Nothing was "
                    + "recorded and nothing was synced."
                    + Self.listing("Text changed", overwriting)
                    + Self.listing("Deleted", deleting)
            }
        }

        /// Names every note at stake, up to a point: the list is for checking
        /// what happened, and past ten the count says enough.
        private static func listing(_ heading: String, _ ids: [StickyID]) -> String {
            guard !ids.isEmpty else { return "" }
            let shown = ids.prefix(10).map(\.rawValue).joined(separator: ", ")
            let more = ids.count > 10 ? ", and \(ids.count - 10) more" : ""
            return "\n  \(heading): \(shown)\(more)"
        }
    }

    /// The smallest change `reconcile` will refuse as too large, however small
    /// the container. Below it a person editing a handful of notes is never
    /// stopped — three edits across four notes is more than half, and nothing
    /// like a restore.
    public static let largeChangeMinimum = 5

    /// Compares the container's notes against what the replica believed, records
    /// every difference, and returns them.
    ///
    /// Recording and reporting are one operation on purpose. A caller that could
    /// ask "what changed?" without committing the answer would eventually ask
    /// twice and act twice, and the whole point of the replica is that a change
    /// is observed exactly once.
    ///
    /// `presentButUnreadable` names the notes that are on disk but could not be
    /// read this pass. They are neither current nor absent, and conflating them
    /// with absent is data loss: absence means deleted, and a deletion is
    /// published. Seen in the field — one transient `EINTR` reading a package
    /// tombstoned a live note and sent the tombstone to the other Mac, which
    /// deleted it. A caller that knows the difference must say so; these are left
    /// exactly as the replica already believed them to be.
    ///
    /// A container that reads as wholly empty, while the replica holds live
    /// notes, is refused outright with `ReconcileRefusal.containerReadAsEmpty`.
    /// The guard above covers one unreadable note; this one covers all of them at
    /// once. Without it a read that succeeds and returns nothing — a macOS that
    /// gates the container with an empty listing instead of a denial, a container
    /// moved or reset underneath — would record every note as deleted, and the
    /// next publish would have every other Mac delete them too. It is blunt on
    /// purpose: it cannot tell that case from a user who really did delete their
    /// last note, so that user confirms it once with `confirmingLargeChange`. It
    /// lives here rather than in a caller because `scan` records deletions as
    /// surely as `sync` does, and the next `sync` publishes whatever was recorded.
    ///
    /// The empty container is the special case of a more general one: a pass
    /// that would rewrite the text of, or delete, more than half the live notes
    /// at once, and at least `largeChangeMinimum`, is refused with
    /// `ReconcileRefusal.changeTooLarge`. A Time Machine restore of the container
    /// does not read as empty; it reads as an edit to every note, and publishing
    /// it would put older text over newer on every Mac. So would any wholesale
    /// substitution. The whole pass is computed and then rolled back, so the
    /// refusal can name every note at stake and the replica is left as it was.
    ///
    /// Only *text* counts, read through `readingText`. A package whose bytes
    /// changed and whose text did not is Stickies re-saving a note it was just
    /// handed — observed on 2026-12-12, one note republished 400 bytes to 392
    /// after an apply — and a batch of those after a first pairing would
    /// otherwise look exactly like a restore. The engine cannot parse rich text
    /// itself (that needs AppKit), so the caller supplies the reader. Without
    /// one, any byte change counts, which refuses more and never less.
    @discardableResult
    public func reconcile(
        with notes: [StickyNote],
        presentButUnreadable: Set<StickyID> = [],
        confirmingLargeChange: Bool = false,
        readingText: ((NotePackage) -> String?)? = nil
    ) throws -> [NoteChange] {
        try database.transaction {
            let timestamp = now()
            var known = try knownNotesByID()
            var changes: [NoteChange] = []
            let liveBefore = known.values.filter { !$0.isDeleted }.count
            var overwriting: [StickyID] = []
            var deleting: [StickyID] = []

            if notes.isEmpty, presentButUnreadable.isEmpty, !confirmingLargeChange, liveBefore > 0 {
                throw ReconcileRefusal.containerReadAsEmpty(liveNotes: liveBefore)
            }

            for note in notes.sorted(by: { $0.id < $1.id }) {
                let digest = NoteDigest(note)
                let existing = known.removeValue(forKey: note.id)

                let kind: NoteChange.Kind
                let contentChanged: Bool
                let appearanceChanged: Bool
                let geometryChanged: Bool

                if let existing {
                    contentChanged = existing.digest.content != digest.content
                    appearanceChanged = existing.digest.appearance != digest.appearance
                    geometryChanged = existing.digest.geometry != digest.geometry
                    if existing.isDeleted {
                        kind = .reappeared
                    } else if !contentChanged && !appearanceChanged && !geometryChanged {
                        continue
                    } else {
                        kind = .edited
                    }
                } else {
                    kind = .added
                    contentChanged = true
                    appearanceChanged = note.windowState != nil
                    geometryChanged = note.windowState != nil
                }

                // A move is recorded so the replica stops noticing it, but it
                // does not advance the version and leaves no retained version,
                // so nothing about it can reach another Mac. Stickies rewrites
                // frames by itself whenever a note does not fit the screen, and
                // publishing that would drag every Mac's layout down to the
                // smallest display in the set.
                let syncable = kind != .edited || contentChanged || appearanceChanged
                guard syncable else {
                    // The new digest is stored so the next scan is quiet, but
                    // the note's recorded time is deliberately left alone. That
                    // timestamp is the conflict tiebreak, and it is also what
                    // makes a published record differ from the last one — so
                    // stamping it here would both let a window move decide a
                    // future *content* conflict and rewrite a file on the wire
                    // for a change that is not supposed to travel at all.
                    try upsertNote(
                        note.id,
                        digest: digest,
                        isDeleted: false,
                        origin: existing?.origin ?? deviceID,
                        at: existing?.updatedAt ?? timestamp
                    )
                    changes.append(
                        NoteChange(
                            id: note.id,
                            kind: .edited,
                            contentChanged: false,
                            appearanceChanged: false,
                            geometryChanged: true,
                            version: existing?.version ?? VersionVector()
                        )
                    )
                    continue
                }

                // Read before this pass records its own version, so "before" is
                // what the replica last held rather than what it is about to.
                if kind == .edited, contentChanged,
                   try textChanged(note, since: note.id, readingText: readingText)
                {
                    overwriting.append(note.id)
                }

                try upsertNote(note.id, digest: digest, isDeleted: false, origin: deviceID, at: timestamp)
                let version = try bumpVersion(of: note.id, from: existing?.version)
                try recordVersion(note.id, seq: version[deviceID], note: note, isDeletion: false, at: timestamp)

                changes.append(
                    NoteChange(
                        id: note.id,
                        kind: kind,
                        contentChanged: contentChanged,
                        appearanceChanged: appearanceChanged,
                        geometryChanged: geometryChanged,
                        version: version
                    )
                )
            }

            // Whatever is left in `known` was not among the notes read. A note
            // already tombstoned stays tombstoned rather than being reported
            // again, and one that is on disk but unreadable was never absent —
            // only unread, which is not something to tell another Mac about.
            for (id, existing) in known.sorted(by: { $0.key < $1.key })
            where !existing.isDeleted && !presentButUnreadable.contains(id) {
                try upsertNote(id, digest: existing.digest, isDeleted: true, origin: deviceID, at: timestamp)
                let version = try bumpVersion(of: id, from: existing.version)
                try recordVersion(id, seq: version[deviceID], note: nil, isDeletion: true, at: timestamp)
                deleting.append(id)

                changes.append(
                    NoteChange(
                        id: id,
                        kind: .deleted,
                        contentChanged: false,
                        appearanceChanged: false,
                        geometryChanged: false,
                        version: version
                    )
                )
            }

            // Thrown from inside the transaction, so everything above is rolled
            // back: the refusal names what the pass would have done, and none
            // of it is recorded.
            let atStake = overwriting.count + deleting.count
            if !confirmingLargeChange, atStake >= Self.largeChangeMinimum, atStake * 2 > liveBefore {
                throw ReconcileRefusal.changeTooLarge(
                    overwriting: overwriting,
                    deleting: deleting,
                    liveNotes: liveBefore
                )
            }

            for change in changes {
                try pruneVersions(of: change.id)
            }
            return changes
        }
    }

    /// Whether `note` says something different from the newest version the
    /// replica holds of it. With no reader, or no version to compare, or text
    /// that will not parse, the answer is yes: unsure counts as changed.
    private func textChanged(
        _ note: StickyNote,
        since id: StickyID,
        readingText: ((NotePackage) -> String?)?
    ) throws -> Bool {
        guard let readingText,
              let previous = try newestRecoverableVersion(of: id)?.note,
              let before = readingText(previous.package),
              let after = readingText(note.package)
        else { return true }
        return before != after
    }

    // MARK: - Integrating a peer's version

    /// Records a version that came from somewhere else, under *its* identity.
    ///
    /// This is the method Milestone 3 was missing, and the reason two Macs can
    /// converge at all. `reconcile` bumps this Mac's counter because everything
    /// it sees originated here; integration must do the opposite and take the
    /// vector wholesale. Bumping the local counter here would restamp every
    /// arriving note as a local edit, so each Mac would keep telling the other
    /// about changes the other had just made, and the two would never settle.
    ///
    /// `note` is `nil` to leave this Mac's content alone and only advance the
    /// vector — what a concurrent resolution needs when the local content won.
    public func integrate(
        id: StickyID,
        note: StickyNote?,
        isDeleted: Bool,
        version: VersionVector,
        origin: DeviceID,
        recordedAt: Date? = nil
    ) throws {
        try database.transaction {
            let timestamp = recordedAt ?? now()
            let existing = try knownNote(id)

            let digest: NoteDigest =
                if let note {
                    NoteDigest(note)
                } else if let existing {
                    existing.digest
                } else {
                    // Nothing to describe: a deletion for a note this Mac has
                    // never held. Recorded so the tombstone still propagates.
                    NoteDigest(content: "", appearance: "", geometry: "")
                }

            try upsertNote(id, digest: digest, isDeleted: isDeleted, origin: origin, at: timestamp)
            try replaceVersionVector(of: id, with: version)

            // Only when there is something to retain. A resolution that keeps
            // this Mac's content and merely advances the vector has no new
            // version to record — and writing one would be actively destructive,
            // because the history row it would land on is keyed by
            // (note, device, seq) and already holds that content. Recording an
            // empty version there erases it, and the Mac then publishes whatever
            // older version is left, quietly overwriting the peer's correct copy
            // with stale text.
            if note != nil || isDeleted {
                try recordVersion(
                    id,
                    device: origin,
                    seq: version[origin],
                    note: note,
                    isDeletion: isDeleted,
                    at: timestamp
                )
                try pruneVersions(of: id)
            }
        }
    }

    public func integrate(_ record: SyncRecord) throws {
        try integrate(
            id: record.id,
            note: record.note,
            isDeleted: record.isDeletion,
            version: record.version,
            origin: record.origin,
            recordedAt: record.recordedAt
        )
    }

    /// Everything this Mac knows, in publishable form.
    ///
    /// A note whose content is no longer retained is skipped rather than
    /// published as an empty one — publishing a note with no content would tell
    /// peers to overwrite theirs with nothing.
    public func localRecords() throws -> [SyncRecord] {
        try knownNotes().compactMap { known in
            let note = known.isDeleted ? nil : try newestRecoverableVersion(of: known.id)?.note
            guard known.isDeleted || note != nil else { return nil }
            return SyncRecord(
                id: known.id,
                origin: known.origin,
                version: known.version,
                isDeletion: known.isDeleted,
                note: note,
                recordedAt: known.updatedAt
            )
        }
    }

    public func localRecord(_ id: StickyID) throws -> SyncRecord? {
        try localRecords().first { $0.id == id }
    }

    public func manifest() throws -> DeviceManifest {
        DeviceManifest(
            device: deviceID,
            deviceName: deviceName,
            entries: try knownNotes().map {
                DeviceManifest.Entry(id: $0.id, version: $0.version, isDeletion: $0.isDeleted)
            }
        )
    }

    // MARK: - Identity

    /// Gives up this replica's device identifier for a new one, keeping every
    /// note, vector and retained version it holds.
    ///
    /// The one way out of a history this replica can no longer extend honestly.
    /// A replica restored from a backup has forgotten sequence numbers it
    /// already spent, and a replica copied to another Mac shares its counters
    /// with the original; either way, going on under the same identifier would
    /// publish different content under numbers some peer already holds, and
    /// that peer would ignore it — silently, until the note's next edit. A new
    /// identifier starts a new counter, and the old one stays in every vector
    /// as a foreign device, so what was published under it orders exactly as
    /// before. Its subtree in the folder is then read like any other Mac's.
    @discardableResult
    public func fork(because reason: Fork.Reason) throws -> Fork {
        try fork(because: reason, host: nil, name: nil)
    }

    @discardableResult
    private func fork(because reason: Fork.Reason, host: String?, name: String?) throws -> Fork {
        let fork = Fork(former: deviceID, successor: DeviceID.generate(), reason: reason)
        try database.transaction {
            try database.run(
                """
                INSERT INTO former_identities (device_id, reason, retired_at) VALUES (?, ?, ?)
                ON CONFLICT (device_id) DO NOTHING
                """,
                [.text(fork.former.rawValue), .text(reason.rawValue), .text(string(now()))]
            )
            try database.run(
                "UPDATE device SET device_id = ? WHERE singleton = 0",
                [.text(fork.successor.rawValue)]
            )
            if let host {
                try database.run("UPDATE device SET host = ? WHERE singleton = 0", [.text(host)])
            }
            if let name {
                try database.run("UPDATE device SET name = ? WHERE singleton = 0", [.text(name)])
            }
        }
        deviceID = fork.successor
        if let name { deviceName = name }
        unreportedFork = fork
        return fork
    }

    /// The fork this process made and has not reported, once. A fork can
    /// happen while the replica opens, before any pass exists to say so; the
    /// first pass that asks reports it.
    public func takeUnreportedFork() -> Fork? {
        defer { unreportedFork = nil }
        return unreportedFork
    }

    /// Identifiers this replica published under before a fork, and why it gave
    /// each up. The reason decides what the old subtree is: after
    /// `behindItsPublication` it is this Mac's own past, while after
    /// `openedOnAnotherMac` it is still the original Mac, alive and syncing.
    public func formerIdentities() throws -> [DeviceID: Fork.Reason] {
        var former: [DeviceID: Fork.Reason] = [:]
        for row in try database.query("SELECT device_id, reason FROM former_identities") {
            guard let id = row.text("device_id"),
                  let reason = row.text("reason").flatMap(Fork.Reason.init(rawValue:))
            else { continue }
            former[DeviceID(rawValue: id)] = reason
        }
        return former
    }

    // MARK: - Reading

    public func knownNotes() throws -> [KnownNote] {
        try database.query(
            """
            SELECT sticky_id, content_hash, appearance_hash, geometry_hash, is_deleted, updated_at, origin_device
            FROM notes ORDER BY sticky_id
            """
        )
        .compactMap { row in
            guard let raw = row.text("sticky_id"), let id = StickyID(rawValue: raw) else { return nil }
            return KnownNote(
                id: id,
                digest: NoteDigest(
                    content: row.text("content_hash") ?? "",
                    appearance: row.text("appearance_hash") ?? "",
                    geometry: row.text("geometry_hash") ?? ""
                ),
                isDeleted: row.bool("is_deleted"),
                updatedAt: date(row.text("updated_at")),
                version: try versionVector(of: id),
                origin: DeviceID(rawValue: row.text("origin_device") ?? deviceID.rawValue)
            )
        }
    }

    public func knownNote(_ id: StickyID) throws -> KnownNote? {
        try knownNotes().first { $0.id == id }
    }

    /// Newest first — newest *recorded here*, by insertion order (#72).
    ///
    /// Not by `recorded_at`. That is a wall-clock time, and once this Mac's
    /// clock stepped back — an NTP correction, a hand-set clock, a Mac whose
    /// clock had run fast — the edit made here a minute ago sorted below the
    /// version it replaced, and this Mac published the older text under the
    /// newer version: the edit lost on every Mac. Measured in a two-Mac test
    /// before this changed. `integrate(_:)` also stores the sending Mac's
    /// time, which would have done the same; nothing in the sync path calls it. SQLite gives a new row a rowid one
    /// above the largest in the table, and pruning only ever removes the
    /// oldest, so rowid order is the order versions were recorded.
    public func versions(of id: StickyID) throws -> [RetainedVersion] {
        try database.query(
            """
            SELECT sticky_id, device_id, seq, archive, is_deletion, recorded_at
            FROM note_versions WHERE sticky_id = ? ORDER BY rowid DESC
            """,
            [.text(id.rawValue)]
        )
        .compactMap { row in
            guard let raw = row.text("sticky_id"), let stickyID = StickyID(rawValue: raw),
                  let device = row.text("device_id"), let seq = row.integer("seq")
            else { return nil }

            let archive = row.blob("archive")
            return RetainedVersion(
                id: stickyID,
                deviceID: DeviceID(rawValue: device),
                seq: seq,
                isDeletion: row.bool("is_deletion"),
                recordedAt: date(row.text("recorded_at")),
                note: try archive.flatMap { try NoteArchive(data: $0).notes.first }
            )
        }
    }

    /// The newest retained version that has content — what "put this note back"
    /// means, including for a note that has been deleted.
    public func newestRecoverableVersion(of id: StickyID) throws -> RetainedVersion? {
        try versions(of: id).first { $0.note != nil }
    }

    /// Notes the replica has tombstoned and can still put back.
    public func recoverableDeletedNotes() throws -> [KnownNote] {
        try knownNotes().filter(\.isDeleted)
    }

    // MARK: - Writing helpers

    private func knownNotesByID() throws -> [StickyID: KnownNote] {
        Dictionary(uniqueKeysWithValues: try knownNotes().map { ($0.id, $0) })
    }

    private func versionVector(of id: StickyID) throws -> VersionVector {
        var counters: [DeviceID: Int] = [:]
        for row in try database.query(
            "SELECT device_id, seq FROM version_vectors WHERE sticky_id = ?",
            [.text(id.rawValue)]
        ) {
            guard let device = row.text("device_id"), let seq = row.integer("seq") else { continue }
            counters[DeviceID(rawValue: device)] = seq
        }
        return VersionVector(counters: counters)
    }

    /// Milestone 3 only ever increments this Mac's counter: every change it sees
    /// originated here. Merging a peer's vector is Milestone 4.
    private func bumpVersion(of id: StickyID, from existing: VersionVector?) throws -> VersionVector {
        var version = existing ?? VersionVector()
        version.increment(deviceID)
        try database.run(
            """
            INSERT INTO version_vectors (sticky_id, device_id, seq) VALUES (?, ?, ?)
            ON CONFLICT (sticky_id, device_id) DO UPDATE SET seq = excluded.seq
            """,
            [.text(id.rawValue), .text(deviceID.rawValue), .integer(version[deviceID])]
        )
        return version
    }

    /// Always called before `bumpVersion` and `recordVersion`: both reference
    /// this row, and the schema's foreign keys are checked per statement rather
    /// than deferred to the end of the transaction.
    /// Replaces every counter, which is what integrating a peer's version means:
    /// the peer's vector already includes whatever it knew of ours.
    private func replaceVersionVector(of id: StickyID, with version: VersionVector) throws {
        try database.run("DELETE FROM version_vectors WHERE sticky_id = ?", [.text(id.rawValue)])
        for (device, seq) in version.counters.sorted(by: { $0.key < $1.key }) {
            try database.run(
                "INSERT INTO version_vectors (sticky_id, device_id, seq) VALUES (?, ?, ?)",
                [.text(id.rawValue), .text(device.rawValue), .integer(seq)]
            )
        }
    }

    private func upsertNote(
        _ id: StickyID,
        digest: NoteDigest,
        isDeleted: Bool,
        origin: DeviceID,
        at timestamp: Date
    ) throws {
        try database.run(
            """
            INSERT INTO notes
                (sticky_id, content_hash, appearance_hash, geometry_hash,
                 is_deleted, updated_at, origin_device)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (sticky_id) DO UPDATE SET
                content_hash = excluded.content_hash,
                appearance_hash = excluded.appearance_hash,
                geometry_hash = excluded.geometry_hash,
                is_deleted = excluded.is_deleted,
                updated_at = excluded.updated_at,
                origin_device = excluded.origin_device
            """,
            [
                .text(id.rawValue), .text(digest.content), .text(digest.appearance),
                .text(digest.geometry), .integer(isDeleted ? 1 : 0), .text(string(timestamp)),
                .text(origin.rawValue),
            ]
        )
    }

    private func recordVersion(
        _ id: StickyID,
        device: DeviceID? = nil,
        seq: Int,
        note: StickyNote?,
        isDeletion: Bool,
        at timestamp: Date
    ) throws {
        let device = device ?? deviceID
        let archive = try note.map { try NoteArchive(notes: [$0]).serialized() }
        try database.run(
            """
            INSERT INTO note_versions (sticky_id, device_id, seq, archive, is_deletion, recorded_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT (sticky_id, device_id, seq) DO UPDATE SET
                archive = excluded.archive,
                is_deletion = excluded.is_deletion,
                recorded_at = excluded.recorded_at
            """,
            [
                .text(id.rawValue), .text(device.rawValue), .integer(seq),
                archive.map { Database.Value.blob($0) } ?? .null,
                .integer(isDeletion ? 1 : 0), .text(string(timestamp)),
            ]
        )
    }

    private func pruneVersions(of id: StickyID) throws {
        try database.run(
            """
            DELETE FROM note_versions
            WHERE sticky_id = ? AND rowid NOT IN (
                SELECT rowid FROM note_versions WHERE sticky_id = ?
                ORDER BY rowid DESC LIMIT ?
            )
            """,
            [.text(id.rawValue), .text(id.rawValue), .integer(versionRetention)]
        )
    }

    // MARK: - Timestamps

    /// ISO 8601 with fractional seconds, so the string sorts chronologically —
    /// which is what the history queries order by. The timestamps are
    /// informational; ordering between Macs comes from version vectors.
    ///
    /// An instance property rather than a static one: `ISO8601DateFormatter` is
    /// not `Sendable`, and a replica is single-threaded by construction, so
    /// owning one is honest where a shared global would not be.
    private static func makeFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    private func string(_ date: Date) -> String {
        formatter.string(from: date)
    }

    private func date(_ string: String?) -> Date {
        string.flatMap { formatter.date(from: $0) } ?? Date(timeIntervalSince1970: 0)
    }
}
