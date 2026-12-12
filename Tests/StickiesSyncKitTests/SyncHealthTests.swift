import Foundation
@testable import StickiesStore
import SyncEngine
import Testing

@testable import StickiesSyncKit

@Suite("Whether syncing is happening")
struct SyncHealthTests {
    private let now = Date(timeIntervalSince1970: 1_770_000_000)
    private func minutes(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }

    // MARK: - This Mac

    @Test("No record: a warning with an agent installed, nothing to say without one")
    func noRecord() {
        #expect(SyncHealth.judge(nil, agentInstalled: true, lastWake: nil, now: now).status == .warning)
        #expect(SyncHealth.judge(nil, agentInstalled: false, lastWake: nil, now: now).status == .ok)
    }

    @Test("A pass a minute ago is syncing; one with warnings says the first")
    func recentPass() {
        let clean = SyncHealth.judge(PassRecord(succeededAt: minutes(1), attemptedAt: minutes(1)), agentInstalled: true, lastWake: nil, now: now)
        #expect(clean.status == .ok && clean.detail == "last pass 1 min ago")

        let warned = SyncHealth.judge(
            PassRecord(succeededAt: minutes(1), warnings: ["cannot read the manifest X published"], attemptedAt: minutes(1)),
            agentInstalled: true, lastWake: nil, now: now
        )
        #expect(warned.status == .warning && warned.detail.contains("1 warning(s): cannot read the manifest"))
    }

    @Test("Failing passes are a failure, saying since when, why, and when one last completed")
    func failing() {
        let verdict = SyncHealth.judge(
            PassRecord(succeededAt: minutes(60 * 24 * 90), attemptedAt: minutes(1), failingSince: minutes(60 * 24 * 89), failure: "permission denied"),
            agentInstalled: true, lastWake: nil, now: now
        )
        #expect(verdict.status == .failure)
        #expect(verdict.detail.contains("permission denied"))
        #expect(verdict.detail.contains("89 days ago"))
        #expect(verdict.detail.contains("the last that completed was 90 days ago"))
    }

    @Test("Nothing tried for a while with an agent installed: it is not running")
    func stopped() {
        let record = PassRecord(succeededAt: minutes(40), attemptedAt: minutes(40))
        let verdict = SyncHealth.judge(record, agentInstalled: true, lastWake: nil, now: now)
        #expect(verdict.status == .failure && verdict.detail.contains("does not seem to be running"))
        #expect(SyncHealth.judge(record, agentInstalled: false, lastWake: nil, now: now).status == .ok)
    }

    @Test("Just woken from sleep: an old last pass is not yet a stopped agent")
    func justWoken() {
        let record = PassRecord(succeededAt: minutes(600), attemptedAt: minutes(600))
        #expect(SyncHealth.judge(record, agentInstalled: true, lastWake: minutes(0.2), now: now).status == .ok)
        #expect(SyncHealth.judge(record, agentInstalled: true, lastWake: minutes(30), now: now).status == .failure)
    }

    // MARK: - Other Macs

    private func peer(_ name: String, _ heartbeat: SealedChannel.Heartbeat, id: String = UUID().uuidString) -> SyncHealth.Peer {
        SyncHealth.Peer(device: DeviceID(rawValue: id), name: name, heartbeat: heartbeat)
    }

    @Test("A peer is quiet after a day, and never a failure")
    func peerAges() {
        let verdicts = SyncHealth.judge(peers: [
            peer("recent", .at(minutes(20))),
            peer("hours", .at(minutes(300))),
            peer("off", .at(minutes(60 * 24 * 3))),
        ], now: now)
        #expect(verdicts.map(\.status) == [.ok, .ok, .warning])
        #expect(verdicts[0].detail == "completed a pass within the last hour")
        #expect(verdicts[1].detail == "last completed a pass 5 h ago")
        #expect(verdicts[2].detail.contains("3 days ago"))
    }

    @Test("A Mac's abandoned earlier identity is not a quiet peer")
    func supersededIdentity() {
        let verdicts = SyncHealth.judge(peers: [
            peer("laptop", .at(minutes(60 * 24 * 30)), id: "OLD"),
            peer("laptop", .at(minutes(10)), id: "NEW"),
        ], now: now)
        #expect(verdicts.map(\.status) == [.ok, .ok])
        #expect(verdicts[0].detail.contains("earlier identity"))
    }

    @Test("No heartbeat, one downloading, and one unreadable")
    func otherHeartbeats() {
        let verdicts = SyncHealth.judge(peers: [
            peer("old version", .none),
            peer("evicted", .downloading),
            peer("broken", .unreadable("no")),
        ], now: now)
        #expect(verdicts.map(\.status) == [.warning, .ok, .warning])
    }

    // MARK: - The record

    private func withStore(_ body: (PassRecordStore) throws -> Void) throws {
        let directory = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "PassRecord-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(PassRecordStore(url: directory.appending(path: "last-pass.plist")))
    }

    @Test("Passes that say nothing new are written once a minute, not every time")
    func throttled() throws {
        try withStore { store in
            store.recordSuccess(at: now, warnings: [])
            store.recordSuccess(at: now.addingTimeInterval(30), warnings: [])
            #expect(store.read()?.attemptedAt == now)
            store.recordSuccess(at: now.addingTimeInterval(61), warnings: [])
            #expect(store.read()?.attemptedAt == now.addingTimeInterval(61))
            store.recordSuccess(at: now.addingTimeInterval(62), warnings: ["new"])
            #expect(store.read()?.warnings == ["new"])
        }
    }

    @Test("A failing streak keeps its start, takes the latest reason, and a success ends it")
    func failureStreak() throws {
        try withStore { store in
            store.recordSuccess(at: now, warnings: [])
            store.recordFailure(at: now.addingTimeInterval(30), reason: "first")
            store.recordFailure(at: now.addingTimeInterval(60), reason: "second")
            let failing = try #require(store.read())
            #expect(failing.failingSince == now.addingTimeInterval(30))
            #expect(failing.failure == "second")
            #expect(failing.succeededAt == now)

            store.recordSuccess(at: now.addingTimeInterval(90), warnings: [])
            let recovered = try #require(store.read())
            #expect(recovered.failure == nil && recovered.failingSince == nil)
            #expect(recovered.succeededAt == now.addingTimeInterval(90))
        }
    }

    @Test("A failure is kept as one readable line, not a Foundation error's dump")
    func failureIsReadable() {
        let denied = CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: "/x/Stickies"])
        let line = PassRecordStore.describe(denied)
        #expect(!line.contains("UserInfo") && !line.contains("\n"))
        #expect(line.contains("permission"))
        #expect(PassRecordStore.describe(WriterLock.Busy(holder: nil, waited: 30)).hasPrefix("another process"))
    }

    @Test("The log's line names the file, still on one line; doctor's does not")
    func logLineNamesThePath() {
        // The shape the installed agent logged on 2026-12-12: a folder read
        // refused, with the POSIX cause nested inside.
        let denied = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue, userInfo: [
            NSFilePathErrorKey: "/Users/you/Library/Containers/com.apple.Stickies/Data/Library/Stickies",
            NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 1),
        ])
        let logged = PassRecordStore.describe(denied, withPath: true)
        #expect(logged.hasSuffix("(/Users/you/Library/Containers/com.apple.Stickies/Data/Library/Stickies)"))
        #expect(logged.contains("permission"))
        #expect(!logged.contains("UserInfo") && !logged.contains("\n") && !logged.contains("NSUnderlyingError"))
        #expect(!PassRecordStore.describe(denied).contains("/Users/you"))

        let byURL = CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: URL(filePath: "/tmp/gone.plist")])
        #expect(PassRecordStore.describe(byURL, withPath: true).hasSuffix("(/tmp/gone.plist)"))
        #expect(PassRecordStore.describe(WriterLock.Busy(holder: nil, waited: 30), withPath: true).hasPrefix("another process"))
    }
}
