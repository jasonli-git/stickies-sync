import CryptoKit
import Foundation

/// Which Mac this is, as far as a replica needs to know.
///
/// A replica is bound to the Mac it was created on so that a copy of it —
/// Migration Assistant, a cloned disk, a home folder restored onto new
/// hardware — cannot go on syncing under the same device identifier as the
/// original. Two Macs issuing sequence numbers for one device is the failure
/// version vectors cannot survive: each would publish different content under
/// numbers the other also uses, and every peer would believe whichever it read
/// first.
public enum HostIdentity {
    /// A digest of the hardware UUID, or `nil` when macOS will not say.
    ///
    /// Digested rather than stored as-is because the replica is a file people
    /// copy into bug reports, and the raw value identifies the machine to
    /// anyone; equality is all a replica needs from it.
    public static func current() -> String? {
        var id: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var wait = timespec(tv_sec: 1, tv_nsec: 0)
        let status = withUnsafeMutablePointer(to: &id) {
            $0.withMemoryRebound(to: UInt8.self, capacity: 16) { gethostuuid($0, &wait) }
        }
        guard status == 0 else { return nil }
        let seed = "StickiesSync host v1:\(UUID(uuid: id).uuidString)"
        return SHA256.hash(data: Data(seed.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
