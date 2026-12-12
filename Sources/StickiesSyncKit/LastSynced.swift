import Foundation
import StickiesFormat
import StickiesStore
import SyncEngine

/// Putting the container back to what this Mac last synced — the remedy for a
/// container restored or replaced behind StickiesSync's back (#74).
///
/// Every note the replica holds as live is written back where the container
/// differs from it, and every note the replica holds as deleted is removed if
/// the container has it again. A note the replica has never seen is left alone:
/// it was made since, and is the next pass's to record. So is a note that
/// could not be read, which cannot be compared.
///
/// It has to happen in one apply. The large-change guard refuses a pass only
/// while more than half the notes are at stake, so putting notes back one at a
/// time hands the next pass the rest once they are a minority — and that pass
/// records their older text as fresh edits and sends it to every Mac. Measured
/// in a two-Mac test before this existed.
public enum LastSynced {
    public static func request(restoring snapshot: StickiesSnapshot, from replica: Replica) throws -> ApplyRequest {
        let present = Dictionary(snapshot.notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var request = ApplyRequest()
        for record in try replica.localRecords() where !snapshot.unreadableNoteIDs.contains(record.id) {
            if record.isDeletion {
                if present[record.id] != nil { request.removing.append(record.id) }
            } else if let note = record.note, present[record.id] != note {
                request.notes.append(note)
            }
        }
        return request
    }
}
