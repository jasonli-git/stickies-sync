import ArgumentParser
import Foundation
import StickiesFormat
import StickiesStore
import StickiesSyncKit
import SyncEngine

struct DoctorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Report whether this Mac's Stickies data can be read, and whether it is syncing.",
        discussion: """
            Exits non-zero if any check fails — including an agent whose passes \
            are failing or have stopped. Warnings do not fail the run: an empty \
            Stickies, a frontmost Stickies, or another Mac that has been switched \
            off for a day is an ordinary state, not a broken Mac.
            """
    )

    @Flag(name: .long, help: "Emit the report as JSON instead of text.")
    var json = false

    @OptionGroup var container: ContainerOptions

    func run() throws {
        let report = ContainerProbe.forHome(container.home).run()
        let diagnostics = report.diagnostics()

        // Named here as well as in `vault status`, because doctor is what
        // someone runs when syncing has stopped and they do not yet know why —
        // and "no vault" is one of the two ways it stops silently, the other
        // being an unreadable container. It is not folded into `ContainerReport`:
        // that type answers questions about the *container*, and a key is not
        // one of them.
        let heldVault = try? container.vaultStore().vault()
        let vault = heldVault?.keyID

        // Whether syncing is happening, not merely failing to complain (#71).
        let now = Date()
        let syncing = [
            SyncHealth.judge(
                PassRecordStore.forHome(container.home).read(),
                agentInstalled: FileManager.default.fileExists(
                    atPath: AgentCommand.plistURL(home: container.home).path(percentEncoded: false)
                ),
                lastWake: SyncHealth.lastWake(),
                now: now
            ),
        ] + peerDiagnostics(vault: heldVault, now: now)

        let status = ([report.overallStatus] + syncing.map(\.status)).max() ?? .ok
        if json {
            print(try DoctorPayload(report: report, diagnostics: diagnostics + syncing, vault: vault, status: status).encodedJSON())
        } else {
            print(renderText(diagnostics: diagnostics, syncing: syncing, vault: vault, status: status))
        }

        if status == .failure {
            throw ExitCode.failure
        }
    }

    /// Each other Mac's heartbeat. Only where this Mac already syncs: doctor
    /// creates nothing, so no vault, no folder or no sync database means
    /// there is nothing to ask.
    private func peerDiagnostics(vault: Vault?, now: Date) -> [Diagnostic] {
        guard let vault,
              let folder = SyncConfiguration.load(home: container.home).syncFolder,
              FileManager.default.fileExists(atPath: container.replicaURL.path(percentEncoded: false))
        else { return [] }
        do {
            let replica = try container.openReplica()
            let channel = SealedChannel(
                transport: FolderTransport(root: folder, device: replica.deviceID),
                vault: vault,
                device: replica.deviceID
            )
            // This Mac's own retired identifiers are not peers (#66).
            let retired = Set(try replica.formerIdentities().filter { $0.value == .behindItsPublication }.keys)
            let reading = try channel.peerManifests()
            let peers = reading.manifests
                .filter { !retired.contains($0.device) }
                .map { SyncHealth.Peer(device: $0.device, name: $0.deviceName, heartbeat: channel.heartbeat(of: $0.device)) }
            return SyncHealth.judge(peers: peers, now: now)
                + reading.downloading.map {
                    Diagnostic(name: "peer \($0)", status: .ok, detail: "its manifest is not downloaded to this Mac yet; asked for it")
                }
                + (reading.unopened + reading.unreadable).map {
                    Diagnostic(name: "peer \($0.device)", status: .warning, detail: "cannot read what it published: \($0.reason)")
                }
        } catch {
            return [Diagnostic(name: "peers", status: .warning, detail: "could not read the sync folder: \(error)")]
        }
    }
}

// MARK: - Text rendering

private func renderText(diagnostics: [Diagnostic], syncing: [Diagnostic], vault: String?, status: Diagnostic.Status) -> String {
    let width = (diagnostics + syncing).map(\.name.count).max() ?? 0
    func row(_ diagnostic: Diagnostic) -> String {
        let name = diagnostic.name.padding(toLength: width, withPad: " ", startingAt: 0)
        return "  \(glyph(for: diagnostic.status))  \(name)   \(diagnostic.detail)"
    }
    let rows = diagnostics.map { diagnostic in
        let name = diagnostic.name.padding(toLength: width, withPad: " ", startingAt: 0)
        return "  \(glyph(for: diagnostic.status))  \(name)   \(diagnostic.detail)"
    }

    let vaultLine =
        "  \(vault == nil ? "!" : "✔")  "
        + "vault".padding(toLength: width, withPad: " ", startingAt: 0)
        + "   "
        + (vault.map { "\($0) — records are sealed with it" }
            ?? "none; this Mac cannot sync until `vault init` or `pair request`")

    return (["StickiesSync doctor", ""] + rows + [vaultLine] + syncing.map(row) + ["", "Result: \(status.rawValue)"])
        .joined(separator: "\n")
}

private func glyph(for status: Diagnostic.Status) -> String {
    switch status {
    case .ok: "✔"
    case .warning: "!"
    case .failure: "✘"
    }
}

// MARK: - JSON rendering

/// An explicit wire shape rather than a derived one: the report's enums carry
/// associated values that would encode as awkward nested objects, and this
/// output is a presentation concern belonging to the CLI.
private struct DoctorPayload: Encodable {
    struct Entry: Encodable {
        let name: String
        let status: String
        let detail: String
    }

    let status: String
    let container: String
    let access: String
    let accessDetail: String?
    let noteCount: Int
    let notes: [StickyID]
    let unrecognizedEntries: [String]
    let savedState: String
    let savedStateEntryCount: Int?
    let savedStateDetail: String?
    let legacyDatabasePresent: Bool
    let stateDirectory: String
    let stateDirectoryWritable: Bool
    let stickiesRunning: Bool
    let stickiesFrontmost: Bool
    /// The vault's identifier, or null on a Mac that has none and so cannot sync.
    let vault: String?
    let diagnostics: [Entry]

    init(report: ContainerReport, diagnostics: [Diagnostic], vault: String?, status: Diagnostic.Status) {
        let (access, accessDetail) = Self.describe(report.access)
        let (savedState, savedStateCount, savedStateDetail) = Self.describe(report.savedState)

        self.status = status.rawValue
        self.container = report.directory.path(percentEncoded: false)
        self.access = access
        self.accessDetail = accessDetail
        self.noteCount = report.notes.count
        self.notes = report.notes
        self.unrecognizedEntries = report.unrecognizedEntries
        self.savedState = savedState
        self.savedStateEntryCount = savedStateCount
        self.savedStateDetail = savedStateDetail
        self.legacyDatabasePresent = report.legacyDatabasePresent
        self.stateDirectory = report.applicationSupportDirectory.path(percentEncoded: false)
        self.stateDirectoryWritable = report.applicationSupportWritable
        self.stickiesRunning = report.runState.isRunning
        self.stickiesFrontmost = report.runState == .running(frontmost: true)
        self.vault = vault
        self.diagnostics = diagnostics.map {
            Entry(name: $0.name, status: $0.status.rawValue, detail: $0.detail)
        }
    }

    private static func describe(_ access: ContainerReport.Access) -> (String, String?) {
        switch access {
        case .readable: ("readable", nil)
        case .missing: ("missing", nil)
        case .notADirectory: ("notADirectory", nil)
        case .permissionDenied(let message): ("permissionDenied", message)
        case .failed(let message): ("failed", message)
        }
    }

    private static func describe(_ savedState: ContainerReport.SavedState) -> (String, Int?, String?) {
        switch savedState {
        case .missing: ("missing", nil, nil)
        case .parsed(let count): ("parsed", count, nil)
        case .unexpectedRoot(let type): ("unexpectedRoot", nil, type)
        case .unreadable(let message): ("unreadable", nil, message)
        }
    }

    func encodedJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}
