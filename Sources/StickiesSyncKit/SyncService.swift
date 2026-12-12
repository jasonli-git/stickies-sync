import Foundation
import StickiesFormat
import StickiesStore
import SyncEngine

/// What one sync pass did.
public struct SyncOutcome: Sendable {
    public var localChanges: [NoteChange] = []
    public var adopted: [StickyID] = []
    public var removed: [StickyID] = []
    public var conflicts: [ConflictReport] = []
    public var peerNames: [String] = []
    /// Macs that published something this vault could not open. Reported
    /// separately from `warnings` because "there are no peers" and "there is a
    /// peer I cannot read" must never render the same way — the second is the
    /// silent failure encryption introduces, and it looks exactly like having
    /// nothing to do.
    public var unopenedPeers: [DeviceID] = []
    public var publishedRecords = 0
    /// False when nothing was published: this Mac's own last publication could
    /// not be read back, so the pass stopped before anything was recorded.
    public var published = true
    /// Notes the replica had forgotten and took back from this Mac's own
    /// publication, because the container already held exactly that.
    public var caughtUp: [StickyID] = []
    /// This pass, or the replica's opening, gave up the device identifier.
    public var fork: Replica.Fork?
    public var warnings: [String] = []
    public var wasDryRun = false

    public var didAnything: Bool {
        !localChanges.isEmpty || !adopted.isEmpty || !removed.isEmpty || !conflicts.isEmpty
            || !caughtUp.isEmpty || fork != nil
    }
}

public struct ConflictReport: Hashable, Sendable {
    public let id: StickyID
    public let copyID: StickyID
    /// True when the peer's version kept the original note and this Mac's
    /// version became the copy.
    public let remoteKeptOriginal: Bool
}

/// One pass of: look at this Mac, look at the peers, decide, write, publish.
///
/// The composition root. `StickiesStore` supplies the container and the safe
/// write path, `SyncEngine` supplies the replica and the merge rules, and
/// neither knows the other exists — this type is the only place they meet.
///
/// The pass is deliberately ordered so that every remote change becomes one
/// batch handed to `ApplyCoordinator`. Ten notes arriving from another Mac cause
/// one quit-and-relaunch of Stickies, which is the coalescing SPEC.md promises.
public struct SyncService {
    private let home: URL
    private let replica: Replica
    /// As constructed; use `channel`, which follows the replica through a fork.
    private let configuredChannel: SealedChannel
    private let reader: StickiesReader
    private let coordinator: ApplyCoordinator
    private let lock: WriterLock
    private let passRecords: PassRecordStore
    private let now: () -> Date

    public init(
        home: URL,
        replica: Replica,
        channel: SealedChannel,
        reader: StickiesReader,
        coordinator: ApplyCoordinator,
        lock: WriterLock? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.home = home
        self.passRecords = .forHome(home)
        self.lock = lock ?? .forHome(home)
        self.replica = replica
        self.configuredChannel = channel
        self.reader = reader
        self.coordinator = coordinator
        self.now = now
    }

    /// A vault is required rather than optional: there is no unencrypted mode to
    /// fall into (#57).
    public static func forHome(
        _ home: URL,
        syncFolder: URL,
        replica: Replica,
        vault: Vault,
        processControl: (any StickiesProcessControlling)? = nil
    ) -> SyncService {
        SyncService(
            home: home,
            replica: replica,
            channel: SealedChannel(
                transport: FolderTransport(root: syncFolder, device: replica.deviceID),
                vault: vault,
                device: replica.deviceID
            ),
            reader: StickiesReader.forHome(home),
            coordinator: processControl.map {
                ApplyCoordinator.forHome(home, processControl: $0)
            } ?? ApplyCoordinator.forHome(home)
        )
    }

    /// `confirmingLargeChange` says a change too large to look like editing — an
    /// emptied container, or most notes rewritten or deleted at once — really is
    /// what the user meant; see `Replica.reconcile`. Only a person can say that,
    /// so only a one-shot pass should ever pass it.
    ///
    /// The whole pass holds this Mac's `WriterLock` (#69), a dry run included,
    /// since it reads the container another process could be halfway through
    /// writing. `whileWaiting` is told, once, if another process has it.
    @discardableResult
    public func syncOnce(
        dryRun: Bool = false,
        confirmingLargeChange: Bool = false,
        whileWaiting: ((WriterLock.Holder?) -> Void)? = nil
    ) throws -> SyncOutcome {
        // Kept for `doctor` (#71), dry runs aside: they change nothing and
        // prove nothing about whether syncing works.
        do {
            let outcome = try lockedPass(dryRun: dryRun, confirmingLargeChange: confirmingLargeChange, whileWaiting: whileWaiting)
            if !dryRun {
                if outcome.published {
                    passRecords.recordSuccess(at: now(), warnings: outcome.warnings)
                } else {
                    passRecords.recordFailure(at: now(), reason: outcome.warnings.last ?? "nothing was published")
                }
            }
            return outcome
        } catch {
            if !dryRun { passRecords.recordFailure(at: now(), reason: PassRecordStore.describe(error)) }
            throw error
        }
    }

    private func lockedPass(
        dryRun: Bool,
        confirmingLargeChange: Bool,
        whileWaiting: ((WriterLock.Holder?) -> Void)?
    ) throws -> SyncOutcome {
        try lock.holding(whileWaiting: whileWaiting) {
            // First, before the container is read: an apply a dead process left
            // halfway is put right or reported (#70).
            let interrupted = try coordinator.recoverInterruptedApply(dryRun: dryRun)
            var outcome: SyncOutcome
            do {
                outcome = try pass(dryRun: dryRun, confirmingLargeChange: confirmingLargeChange)
            } catch {
                // The record is gone by now, so this is the only time it can
                // be said; it must not be lost with the pass.
                guard let interrupted else { throw error }
                throw InterruptedThenFailed(interrupted: interrupted, failure: error)
            }
            if let interrupted {
                outcome.warnings.insert(interrupted.description, at: 0)
            }
            return outcome
        }
    }

    private func pass(dryRun: Bool, confirmingLargeChange: Bool) throws -> SyncOutcome {
        var outcome = SyncOutcome(wasDryRun: dryRun)

        let snapshot = try reader.read()
        outcome.warnings += snapshot.problemWarnings

        // 0. Before anything is stamped with this Mac's counter, make sure the
        //    replica has not forgotten numbers it already spent. If that cannot
        //    be known this pass, nothing is recorded, applied or published.
        if !dryRun, case .wait(let reason) = try catchUpWithOwnPublication(snapshot, &outcome) {
            outcome.warnings.append(reason)
            outcome.published = false
            outcome.fork = replica.takeUnreportedFork()
            return outcome
        }
        outcome.fork = replica.takeUnreportedFork()

        // 1. Record what this Mac has done since the last pass, so what gets
        //    published and compared is current.
        outcome.localChanges =
            dryRun
            ? []
            : try replica.reconcile(
                with: snapshot.notes,
                presentButUnreadable: snapshot.unreadableNoteIDs,
                confirmingLargeChange: confirmingLargeChange,
                readingText: \.plainText
            )

        // 2. Decide, against every peer.
        let plan = try makePlan(&outcome, placedBy: snapshot)

        // 3. Write everything in one batch, then tell the replica what landed.
        if !dryRun {
            try apply(plan, into: &outcome)
            try publish(&outcome)
        } else {
            outcome.adopted = plan.notes.map(\.id)
            outcome.removed = plan.removals
        }

        return outcome
    }

    // MARK: - Remembering what was published

    /// The channel as it stands for the replica's current identifier, which a
    /// fork can change between one pass and the next — or within one.
    private var channel: SealedChannel {
        configuredChannel.publishing(as: replica.deviceID)
    }

    /// Compares the replica against this Mac's own last publication, which
    /// lives in the sync folder and so survives whatever happened to the
    /// replica's file.
    ///
    /// A replica restored from a backup has forgotten versions it already
    /// published. Left alone, it stamps the next edit of such a note with a
    /// sequence number it has already spent: one number behind and the other
    /// Mac ignores the edit as old news; two or more and this Mac's own older
    /// publication comes back and overwrites it. Both were measured.
    ///
    /// Each note the publication is ahead on is settled one of two ways. Where
    /// the container holds exactly what was published, the replica simply takes
    /// the published state: it forgot, nothing happened. Where it does not, no
    /// one can say which side is newer — the container may have been restored
    /// along with the replica, or edited since — and if this Mac's own counter
    /// is involved the replica forks to a new identifier. The old one's subtree
    /// is then read like another Mac's, so the ordinary merge decides: newer
    /// versions come back, and a note changed on both sides keeps both.
    ///
    /// Whether the pass can go on.
    private enum OwnPublicationCheck {
        case proceed
        /// The evidence is not readable this pass. Recording anything now could
        /// stamp an edit with a number already spent, and publishing would
        /// write over the only record of what was spent, so the pass stops.
        case wait(String)
    }

    /// Asks for the publication to be read back before anything else happens.
    /// When it cannot be — evicted by the file provider, or unreadable — the
    /// pass waits rather than guess. An evicted one has been asked for and is
    /// normally there by the next pass.
    private func catchUpWithOwnPublication(
        _ snapshot: StickiesSnapshot,
        _ outcome: inout SyncOutcome
    ) throws -> OwnPublicationCheck {
        // A read that found nothing proves nothing about any note, and
        // `reconcile` refuses it before anything is recorded.
        guard !snapshot.notes.isEmpty || !snapshot.unreadableNoteIDs.isEmpty else { return .proceed }

        let channel = self.channel
        let manifest: DeviceManifest
        switch channel.ownPublication() {
        case .none:
            return .proceed
        case .unopenable:
            // Sealed under a key this Mac no longer holds — a `vault rotate` —
            // so there is nothing to compare against, and the publish below
            // replaces it under the current one.
            return .proceed
        case .downloading:
            return .wait(
                "what this Mac last published is not downloaded to this Mac; asked for it, and "
                    + "nothing is recorded, applied or published until it arrives"
            )
        case .unreadable(let reason):
            return .wait(
                "cannot read back what this Mac last published, so nothing is recorded, applied or "
                    + "published until it can be — \(reason)"
            )
        case .opened(let opened):
            manifest = opened
        }

        let me = replica.deviceID
        let known = Dictionary(uniqueKeysWithValues: try replica.knownNotes().map { ($0.id, $0) })
        let onDisk = Dictionary(uniqueKeysWithValues: snapshot.notes.map { ($0.id, $0) })
        var unsettled = false

        for entry in manifest.entries {
            let held = known[entry.id]?.version ?? VersionVector()
            let ordering = held.ordering(against: entry.version)
            guard ordering == .ancestor || ordering == .concurrent else { continue }

            // Only this Mac's own counter can be spent twice. A note behind on
            // someone else's comes back from that Mac in the ordinary way.
            let spentHere = entry.version[me] > held[me]

            let fetched = try channel.record(entry.id, from: me)
            if case .downloading = fetched {
                // Missing evidence is not contrary evidence: forking on it would
                // retire this identifier for a file that arrives in a second.
                return .wait(
                    "a version this Mac published, and its sync database has forgotten, is not "
                        + "downloaded to this Mac; asked for it, and nothing is recorded, applied or "
                        + "published until it arrives"
                )
            }
            guard ordering == .ancestor, !snapshot.unreadableNoteIDs.contains(entry.id),
                  case .arrived(let record) = fetched,
                  record.version == entry.version,
                  Self.container(onDisk[entry.id], holds: record)
            else {
                if spentHere { unsettled = true }
                continue
            }

            // The container's own copy rather than the published one, so this
            // Mac's window placement is what the replica remembers and the next
            // scan has nothing to report. Stamped now, like every version taken
            // from a peer, and not with the record's own time: that travels as
            // an XML property-list date, whole seconds only, and found end to
            // end, an older version recorded within the same second then
            // outranked it — and was republished under the newer vector.
            try replica.integrate(
                id: entry.id,
                note: onDisk[entry.id],
                isDeleted: record.isDeletion,
                version: record.version,
                origin: record.origin
            )
            outcome.caughtUp.append(entry.id)
        }

        if unsettled {
            try replica.fork(because: .behindItsPublication)
        }
        return .proceed
    }

    /// Whether the container holds what `record` says, in the parts that
    /// travel. Geometry never does, so it never counts.
    private static func container(_ note: StickyNote?, holds record: SyncRecord) -> Bool {
        if record.isDeletion { return note == nil }
        guard let note, let published = record.note else { return false }
        return !NoteDigest(note).differsInSyncedPartsFrom(NoteDigest(published))
    }

    // MARK: - Deciding

    private struct Plan {
        var notes: [StickyNote] = []
        var removals: [StickyID] = []
        /// What to tell the replica once the container has actually taken it.
        var integrations: [(id: StickyID, note: StickyNote?, isDeleted: Bool, version: VersionVector, origin: DeviceID)] = []
    }

    private func makePlan(_ outcome: inout SyncOutcome, placedBy snapshot: StickiesSnapshot) throws -> Plan {
        // Where each note currently sits on *this* Mac. Taken from the container
        // rather than the replica: a note that has only been moved leaves no
        // retained version, by design, so the replica's copy of its geometry is
        // deliberately stale.
        let placement = Dictionary(
            uniqueKeysWithValues: snapshot.notes.map { ($0.id, $0.windowState) }
        )
        var plan = Plan()
        var localRecords = Dictionary(
            uniqueKeysWithValues: try replica.localRecords().map { ($0.id, $0) }
        )

        let reading = try channel.peerManifests()
        // This Mac's own past, after a fork: read for what it published, but
        // not another Mac, and not to be named as one. A replica that forked
        // because it was copied is different — its old identifier is the
        // original Mac, still very much a peer.
        let former = Set(try replica.formerIdentities().filter { $0.value == .behindItsPublication }.keys)
        for unopened in reading.unopened {
            // Nothing this Mac's vault can read, so it is not a peer as far as
            // this pass is concerned — it could be a Mac that has not been paired
            // yet, one still publishing the plaintext records that predate
            // encryption, or something that has no business writing here at all.
            // It cannot even name itself: the name is inside the ciphertext.
            outcome.unopenedPeers.append(unopened.device)
            outcome.warnings.append(
                "ignoring what \(unopened.device) published — \(unopened.reason)"
            )
        }
        // Before #68 these two were left out without a word, and a Mac whose
        // manifest had been evicted simply stopped being a peer.
        for device in reading.downloading {
            outcome.warnings.append(
                "the manifest \(device) published is not downloaded to this Mac; asked for it — "
                    + "that Mac is skipped until it arrives"
            )
        }
        for unreadable in reading.unreadable {
            outcome.warnings.append(
                "cannot read the manifest \(unreadable.device) published — \(unreadable.reason)"
            )
        }

        for manifest in reading.manifests {
            if !former.contains(manifest.device) {
                outcome.peerNames.append(manifest.deviceName)
            }

            for entry in manifest.entries {
                let local = localRecords[entry.id]

                // The manifest carries the vector, so a note we are level with
                // or ahead of never costs a record read at all.
                if let local, local.version.ordering(against: entry.version) != .ancestor,
                   local.version.ordering(against: entry.version) != .concurrent
                {
                    continue
                }

                let remote: SyncRecord
                switch try channel.record(entry.id, from: manifest.device) {
                case .arrived(let record):
                    remote = record
                case .notLandedYet:
                    // Advertised but not landed yet — normal while the folder is
                    // still copying. The next pass will find it.
                    outcome.warnings.append(
                        "\(manifest.deviceName) lists \(entry.id) but its record has not arrived yet"
                    )
                    continue
                case .downloading:
                    // In the folder by name, not on this Mac. Asked for; the
                    // folder watcher sees it land and starts the next pass.
                    outcome.warnings.append(
                        "\(manifest.deviceName)'s record of \(entry.id) is not downloaded to this Mac "
                            + "yet; asked for it"
                    )
                    continue
                case .unreadable(let reason):
                    // The manifest opened but this record did not: it was
                    // altered, truncated, or moved from somewhere else. Skipped,
                    // never guessed at, and above all not treated as an absence —
                    // that is the mistake #53 was about.
                    outcome.warnings.append(
                        "\(manifest.deviceName) published \(entry.id) unreadably — \(reason)"
                    )
                    continue
                }
                guard let resolution = MergeDecision.resolve(local: local, remote: remote) else {
                    continue
                }

                apply(
                    resolution.keepingPlacement(placement[entry.id], of: entry.id),
                    for: entry.id,
                    local: local,
                    into: &plan,
                    &outcome,
                    &localRecords
                )
            }
        }
        return plan
    }

    private func apply(
        _ resolution: Resolution,
        for id: StickyID,
        local: SyncRecord?,
        into plan: inout Plan,
        _ outcome: inout SyncOutcome,
        _ localRecords: inout [StickyID: SyncRecord]
    ) {
        let adopted = resolution.adopt

        if let adopted, adopted.isDeletion {
            plan.removals.append(id)
        } else if let note = adopted?.note {
            plan.notes.append(note)
        }

        plan.integrations.append(
            (
                id: id,
                note: adopted?.note,
                isDeleted: adopted?.isDeletion ?? (local?.isDeletion ?? false),
                version: resolution.version,
                origin: adopted?.origin ?? local?.origin ?? replica.deviceID
            )
        )

        // Keep the working copy current so a second peer advertising the same
        // note compares against what this pass has already decided, not against
        // what was on disk when the pass began.
        localRecords[id] = SyncRecord(
            id: id,
            origin: adopted?.origin ?? local?.origin ?? replica.deviceID,
            version: resolution.version,
            isDeletion: adopted?.isDeletion ?? (local?.isDeletion ?? false),
            note: adopted?.note ?? local?.note,
            recordedAt: adopted?.recordedAt ?? local?.recordedAt ?? now()
        )

        if let copy = resolution.conflictCopy, let note = copy.note {
            plan.notes.append(note)
            plan.integrations.append(
                (id: copy.id, note: note, isDeleted: false, version: copy.version, origin: copy.origin)
            )
            localRecords[copy.id] = copy
            outcome.conflicts.append(
                ConflictReport(id: id, copyID: copy.id, remoteKeptOriginal: adopted != nil)
            )
        }
    }

    // MARK: - Writing

    private func apply(_ plan: Plan, into outcome: inout SyncOutcome) throws {
        guard !plan.notes.isEmpty || !plan.removals.isEmpty else { return }

        let applied: ApplyOutcome
        do {
            applied = try coordinator.apply(
                ApplyRequest(notes: plan.notes, removing: plan.removals)
            )
        } catch let refusal as ApplyRefusal {
            // Refusing is a normal outcome — the user is typing in Stickies, or
            // a note here cannot be read. Local state is still published below,
            // and the next pass will try again.
            outcome.warnings.append("nothing applied: \(refusal)")
            return
        }

        outcome.adopted = applied.written
        outcome.removed = applied.removed
        outcome.warnings += applied.warnings

        // Only now that the container has taken them. Integrating first would
        // leave the replica claiming notes that a refused or failed apply never
        // wrote.
        for integration in plan.integrations {
            try replica.integrate(
                id: integration.id,
                note: integration.note,
                isDeleted: integration.isDeleted,
                version: integration.version,
                origin: integration.origin
            )
        }
    }

    private func publish(_ outcome: inout SyncOutcome) throws {
        let records = try replica.localRecords()
        try channel.publish(manifest: try replica.manifest(), records: records)
        outcome.publishedRecords = records.count
        // After everything else, so it never claims a pass that did not finish.
        try channel.beat(at: now())
    }
}

/// A pass that failed after settling an interrupted apply (#70): both are
/// said, the settling first, since nothing else will ever say it.
public struct InterruptedThenFailed: Error, CustomStringConvertible {
    public let interrupted: InterruptedApply
    public let failure: any Error

    public var description: String { "\(interrupted)\n\(failure)" }
}

extension Resolution {
    /// The peer's words and colour, at this Mac's placement.
    ///
    /// Adopting a peer's frame for a note already on screen here is what made
    /// opening Stickies on a laptop rearrange the desktop Mac's notes: the
    /// smaller display clamps out-of-bounds windows and writes the clamped
    /// frames back, and those then replicated. A note arriving for the *first*
    /// time has no local placement to keep, so it is seeded with the sender's.
    func keepingPlacement(_ local: StickyWindowState??, of id: StickyID) -> Resolution {
        guard let local = local.flatMap({ $0 }), var record = adopt, var note = record.note else {
            return self
        }
        note.windowState = note.windowState?.keepingGeometry(of: local)
        record.note = note

        var kept = self
        kept.adopt = record
        return kept
    }
}

extension StickiesSnapshot {
    /// The reader's findings as warnings, for a sync pass that must keep going
    /// regardless.
    var problemWarnings: [String] {
        unreadableNotes.map { "cannot read note \($0.id): \($0.reason) — it will not be synced" }
            + unreadableStateEntries.map { "cannot read a window-state entry: \($0)" }
    }
}
