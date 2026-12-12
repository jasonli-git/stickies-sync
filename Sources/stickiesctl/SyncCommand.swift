import ArgumentParser
import Foundation
import StickiesFormat
import StickiesStore
import StickiesSyncKit
import SyncEngine

struct SyncCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Exchange notes with the other Macs using the shared folder.",
        discussion: """
            Set the folder once with --folder and it is remembered. Point every \
            Mac at the same folder — an iCloud Drive or Syncthing directory, or \
            a mounted share — and each writes only its own subtree of it, so the \
            service moving the files never has to resolve anything.

            One pass by default. --watch keeps running, syncing when notes change \
            here, when the folder changes, and on a timer as a backstop.
            """
    )

    @OptionGroup var container: ContainerOptions

    @Option(
        name: .long,
        help: ArgumentHelp("Shared folder to sync through. Remembered for next time.", valueName: "path")
    )
    var folder: String?

    @Flag(name: .long, help: "Keep running and sync as things change.")
    var watch = false

    @Flag(name: .long, help: "Report what would happen without changing anything.")
    var dryRun = false

    @Option(name: .long, help: ArgumentHelp("Seconds between backstop passes when watching.", valueName: "seconds"))
    var interval: Double = 30

    @Flag(name: .long, help: "Confirm a change too large to look like editing — an emptied container, or most notes rewritten at once.")
    var confirmLargeChange = false

    func validate() throws {
        // Only a person can say the container really was emptied, and only about
        // the container in front of them now. A watching agent holding this would
        // accept every future empty read too — the case the refusal exists for.
        if confirmLargeChange && watch {
            throw ValidationError("--confirm-large-change confirms one pass and cannot be combined with --watch")
        }
    }

    func run() throws {
        let syncFolder = try resolveFolder()
        let vault = try container.requireVault()
        let replica = try container.openReplica()
        let service = SyncService.forHome(
            container.home,
            syncFolder: syncFolder,
            replica: replica,
            vault: vault
        )

        guard watch else {
            let outcome = try reportingRefusal(command: "sync") {
                try service.syncOnce(
                    dryRun: dryRun,
                    confirmingLargeChange: confirmLargeChange,
                    whileWaiting: announceWaiting
                )
            }
            print(Self.render(outcome, replica: replica))
            // Warnings were only ever printed by the watching loop, which left a
            // one-shot pass silent about the things most worth knowing: a note it
            // could not read, and a peer it could not open.
            for warning in outcome.warnings {
                printError(warning)
            }
            return
        }

        // Same reasoning as `watch`: a redirected log must show each pass as it
        // happens, and the agent's log is redirected by definition.
        setvbuf(stdout, nil, _IOLBF, 0)

        // Bounded only when this process's output really is the agent's log, so
        // a run from a terminal, or redirected anywhere else, is never truncated.
        let bound = LogBound(url: AgentCommand.logURL(home: container.home))
        let runner = SyncRunner(
            service: service,
            replica: replica,
            interval: interval,
            logBound: bound.isWritten(through: STDOUT_FILENO) ? bound : nil,
            // Not for a dry run: its passes record nothing, so it would only
            // ever be judging a record some earlier process left behind.
            alerter: dryRun ? nil : FailureAlerter(store: .forHome(container.home), notifier: ScriptNotifier())
        )
        // Before the banner, so a log already past the limit — one left by an
        // agent from before the bound existed — is set aside first, and the
        // banner is the first thing in the fresh one.
        runner.boundLog()

        print("Syncing \(ContainerLocator.stickiesDirectory(homeDirectory: container.home).root.path(percentEncoded: false))")
        print("through \(syncFolder.path(percentEncoded: false))")
        print("as \(replica.deviceName) (\(replica.deviceID)). Ctrl-C to stop.")

        // Stated in the banner because this is the first thing anyone reads in
        // the log after a reboot, and it is the question a launchd job cannot
        // answer in advance: did it inherit enough access to do anything?
        let report = ContainerProbe.forHome(container.home).run()
        let readable = report.access == ContainerReport.Access.readable
        print("container: \(readable ? "readable" : "NOT READABLE")")
        print("vault:     \(vault.keyID)")
        for failure in report.diagnostics() where failure.status == .failure {
            printError("\(failure.name): \(failure.detail)")
        }
        print("")

        runner.run(label: "initial pass")

        // Three triggers into one serial queue: notes changing here, records
        // arriving in the folder, and a timer in case the folder's own syncing
        // lands files without FSEvents noticing.
        let containerWatcher = ContainerWatcher.forHome(container.home)
        try containerWatcher.start { runner.run(label: nil) }
        defer { containerWatcher.stop() }

        let folderWatcher = ContainerWatcher(directory: syncFolder, coalescingWindow: 1)
        try folderWatcher.start { runner.run(label: nil) }
        defer { folderWatcher.stop() }

        let timer = DispatchSource.makeTimerSource(queue: runner.queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { runner.run(label: nil) }
        timer.resume()
        defer { timer.cancel() }

        RunLoop.main.run()
    }

    private func resolveFolder() throws -> URL {
        var configuration = SyncConfiguration.load(home: container.home)

        if let folder {
            let url = URL(filePath: folder, directoryHint: .isDirectory)
                .absoluteURL.standardizedFileURL
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            configuration.syncFolder = url
            try configuration.save(home: container.home)
        }

        guard let syncFolder = configuration.syncFolder else {
            throw ValidationError(
                "no sync folder configured — run `stickiesctl sync --folder <path>` once to set one"
            )
        }
        guard FileManager.default.fileExists(atPath: syncFolder.path(percentEncoded: false)) else {
            throw ValidationError(
                "the configured sync folder \(syncFolder.path(percentEncoded: false)) does not exist"
            )
        }
        return syncFolder
    }

    static func render(_ outcome: SyncOutcome, replica: Replica) -> String {
        var lines: [String] = []

        if outcome.wasDryRun {
            lines.append("Dry run: nothing was changed.")
        }
        if let fork = outcome.fork {
            lines.append("  ! Sync database: \(fork).")
        }
        if !outcome.caughtUp.isEmpty {
            lines.append(
                "  = \(outcome.caughtUp.count) note(s) the sync database had forgotten were taken back "
                    + "from what this Mac last published; the notes themselves were already current"
            )
        }
        for change in outcome.localChanges {
            lines.append("  \(change.glyph) \(change) (here)")
        }
        for id in outcome.adopted {
            lines.append("  < \(id) taken from a peer")
        }
        for id in outcome.removed {
            lines.append("  - \(id) deleted by a peer")
        }
        for conflict in outcome.conflicts {
            lines.append(
                "  ! \(conflict.id) was edited in two places — "
                    + "\(conflict.remoteKeptOriginal ? "the other Mac's" : "this Mac's") version kept the note, "
                    + "the other is now \(conflict.copyID)"
            )
        }

        // Not after a pass that stopped to wait: nothing was compared, so
        // nothing is known to be up to date.
        if outcome.published || outcome.wasDryRun, lines.isEmpty || (outcome.wasDryRun && lines.count == 1) {
            lines.append("Up to date.")
        }

        let peers =
            if !outcome.peerNames.isEmpty {
                "peers: \(outcome.peerNames.joined(separator: ", "))"
            } else if outcome.unopenedPeers.isEmpty {
                "no other Macs have published yet"
            } else {
                // "None have published" and "none I can read" are different
                // facts and must not share a sentence.
                "no other Macs this vault can read"
            }
        lines.append("")
        if outcome.published || outcome.wasDryRun {
            lines.append("\(outcome.publishedRecords) record(s) published as \(replica.deviceName); \(peers).")
        } else {
            lines.append("Nothing published as \(replica.deviceName) this pass; \(peers).")
        }

        // Said here rather than left to the warnings, because this is the one
        // state that otherwise reads as "nothing to do": a Mac publishing under
        // a key this one does not hold is invisible except as an absence.
        if !outcome.unopenedPeers.isEmpty {
            lines.append(
                "\(outcome.unopenedPeers.count) Mac(s) published something this vault cannot open — "
                    + "nothing from them was applied. `stickiesctl vault status` says which."
            )
        }

        return lines.joined(separator: "\n")
    }
}

/// Serializes every trigger onto one queue, so two overlapping passes can never
/// both decide to write to Stickies.
private final class SyncRunner: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.stickiessync.sync")

    private let service: SyncService
    private let replica: Replica
    /// Both mutated only from `queue`, which is serial, so the pass that decides
    /// what to log, or whether to run at all, is never racing another one.
    private var reporter = PassReporter()
    private var backoff: RetryBackoff
    /// `nil` when the output is not the agent's log, or once bounding it has
    /// failed — said once, and then the log is left to grow rather than the
    /// failure repeating into it.
    private var logBound: LogBound?
    /// Posts a notification when passes have failed for an hour, and when
    /// they recover (#76).
    private let alerter: FailureAlerter?

    init(service: SyncService, replica: Replica, interval: TimeInterval, logBound: LogBound?, alerter: FailureAlerter?) {
        self.service = service
        self.replica = replica
        self.backoff = RetryBackoff(base: interval)
        self.logBound = logBound
        self.alerter = alerter
    }

    /// Applies the bound now, waiting for any pass in progress to finish first.
    func boundLog() {
        queue.sync { enforceLogBound(at: Date()) }
    }

    func run(label: String?) {
        queue.async { [self] in
            let explicit = label != nil
            let now = Date()
            // A pass someone asked for by name runs whatever the last ones did.
            // Every other trigger waits out the backoff, and is dropped rather
            // than deferred: the timer will offer another before long.
            guard explicit || backoff.allowsAttempt(at: now) else { return }

            // Judged on every pass that runs, reported or not: an hour of
            // failure is reached by a pass the log is deliberately silent about.
            let before = alerter?.recordBeforePass()
            defer { alert(before: before, at: now) }

            do {
                let outcome = try service.syncOnce()
                let streak = backoff.recordSuccess()
                let decision = reporter.decide(outcome, explicit: explicit)
                guard decision.shouldReport else { return }

                if let label { print("[\(label)]") }
                if decision.failureCleared {
                    print(Self.recoveryLine(streak, at: now))
                }
                print(SyncCommand.render(outcome, replica: replica))
                for warning in outcome.warnings {
                    printError(warning)
                }
                if decision.warningsCleared {
                    print("The warnings above this line no longer apply.")
                }
                enforceLogBound(at: now)
            } catch {
                // A folder that has gone away — an unmounted share, iCloud
                // evicting a directory — must not end a long-running sync. Nor
                // may it fill the log: the failure is stated when it starts and
                // when its cause changes, and the recovery line closes it.
                backoff.recordFailure(at: now)
                guard reporter.decide(failure: error, explicit: explicit).shouldReport else { return }

                printError("\(Self.timestamp(now)) sync pass failed, still running: \(PassRecordStore.describe(error, withPath: true))")
                if let refusal = error.reconcileRefusal {
                    printError(refusal.remedy(command: "sync"))
                }
                printError(
                    "Said once, not on every pass. Retrying with backoff, at most every "
                        + "\(Self.minutes(backoff.ceiling)); a line will say when a pass succeeds."
                )
                enforceLogBound(at: now)
            }
        }
    }

    private func alert(before: PassRecord?, at now: Date) {
        guard let event = alerter?.check(before: before, now: now) else { return }
        switch event {
        case .posted(.failing):
            print("\(Self.timestamp(now)) Posted a notification that passes have failed for over an hour; none more until one succeeds.")
        case .posted(.recovered):
            print("\(Self.timestamp(now)) Posted a notification that passes are succeeding again.")
        case .notPosted(_, let reason):
            printError("\(Self.timestamp(now)) could not post a notification, and will not retry it: \(reason)")
        }
        enforceLogBound(at: now)
    }

    /// Checked after a pass has written something, since only then can the log
    /// have grown. Runs on `queue`, between passes, so nothing is writing while
    /// the file is copied and truncated.
    private func enforceLogBound(at now: Date) {
        guard let bound = logBound else { return }
        fflush(stdout)
        do {
            guard let rotation = try bound.enforce() else { return }
            print(
                "\(Self.timestamp(now)) The log reached "
                    + "\(ByteCountFormatter.string(fromByteCount: Int64(rotation.bytes), countStyle: .file)); "
                    + "everything before this line is in \(bound.previousURL.lastPathComponent)."
            )
        } catch {
            logBound = nil
            printError("could not bound the log, so it will grow from here: \(PassRecordStore.describe(error, withPath: true))")
        }
    }

    private static func recoveryLine(_ streak: RetryBackoff.Streak?, at now: Date) -> String {
        guard let streak else {
            return "\(timestamp(now)) Sync passes are succeeding again."
        }
        return "\(timestamp(now)) Sync passes are succeeding again, after \(streak.failures) failed "
            + "attempt(s) since \(timestamp(streak.since))."
    }

    /// Absolute and zoned, because the log has no other timestamps and a reader
    /// of a months-old line has to be able to tell that it is months old.
    private static func timestamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .current))
    }

    private static func minutes(_ interval: TimeInterval) -> String {
        interval >= 120 ? "\(Int(interval / 60)) minutes" : "\(Int(interval)) seconds"
    }
}
