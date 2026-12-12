# StickiesSync — TODO

Working list for the current milestone. Longer-horizon items live in
[ROADMAP.md](ROADMAP.md).

## Now

Milestone 8 — Trustworthy unattended — released as 1.0.0-rc.1 and installed on
both Macs (2026-12-12). Current focus: the field run below, which gates 1.0.0.
Five changes have landed since the candidate and ship in the 1.0.0 build: the
one-line log reason, syncing on a Mac that has never opened Stickies (#75), the
failure notification (#76), conflict copies with visible controls (#77), and
applying while Stickies is in front on an idle Mac (#78). To resume: check
`doctor` on both Macs, make an edit on each, and once a few days have passed
unattended, build 1.0.0 and reinstall it on both (re-granting Full Disk
Access).

## Open

### Milestone 8 — Trustworthy unattended

Each item's reasoning is in [ROADMAP.md](ROADMAP.md) under the bullet named in
italics; it is not repeated here.

- [x] **Report a failed pass once, and back off while it keeps failing.** A pass
      that throws is printed on every trigger and never reaches `PassReporter`
      (*Keep the instrument readable*). Stated at onset with a timestamp and when
      it clears with how long it lasted; attempts back off to a ceiling while it
      persists. Done 2026-12-12 (#61): `PassReporter.decide(failure:)`,
      `RetryBackoff`, 18 tests, 243 in total. Checked end to end against a
      synthetic home whose container was made unreadable for 16 seconds: one
      failure line and one recovery line, four attempts at 1, 2, 4 and 8 seconds.
- [x] **Bound the log** — a `newsyslog.d` drop-in or a cap the agent applies
      itself (*Keep the instrument readable*). Done 2026-12-12 (#62): the agent
      copies the log aside and truncates it past 5 MB, only when its stdout is
      that file. `LogBound`, 8 tests, 251 in total.
- [x] **Refuse to tombstone a container that read as empty** (*Refuse to
      tombstone…*). Done 2026-12-12 (#63): `Replica.reconcile` throws
      `ReconcileRefusal.containerReadAsEmpty`; `sync`/`scan --confirm-large-change` confirms
      a real emptying. 7 tests, 258 in total; three older tests that deleted a
      replica's only note now confirm it or keep a second note.
- [x] **Refuse a change too large to be an edit** — the share is a judgement call
      to propose, not to guess (*Refuse a change too large…*). Done 2026-12-12
      (#64): more than half the live notes and at least 5, counting text rewrites
      and deletions; the threshold was the user's call. `--accept-empty` became
      `--confirm-large-change`, which answers both refusals. 10 tests, 268 in total.
- [x] **Survive the loss or rollback of the replica** — an incarnation in the
      manifest, and a published high-water mark a database restore cannot rewind
      (*Survive the loss…*). Done 2026-12-12 (#65–#67), as the user approved: the
      sync folder is the high-water mark, and no incarnation was needed. Identical
      content merges without a copy; each pass reads back its own publication,
      catches up where the container matches it and forks where it cannot; a
      replica opened on another Mac forks. No folder-format change. 14 tests, 282
      in total.
      Note: an own manifest that exists and will not read holds the publish
      (#66), but one that reads as *absent* is taken as never published — task 6
      must make sure an evicted own manifest is never read as absent. Resolved by
      #68: evicted reads as downloading, and the pass waits for it.
- [x] **Tell an evicted iCloud file from a missing one** (*Tell an evicted…*).
      Done 2026-12-12 (#68). Measured first: on macOS 27 an evicted file is
      dataless under its own name, and the agent under `launchd` could not read
      one at all. Every folder read now says data, absent, downloading or
      unreadable; evicted files are asked for; this Mac's own publication away
      makes the pass wait. Checked under `launchd` against real iCloud. 11 tests,
      293 in total.
- [ ] **Run 1.0.0-rc.1 unattended on both Macs** before calling it 1.0.0. Install
      it on each (re-granting Full Disk Access to the new binary), then check
      `doctor` on both shows this Mac and the peer syncing, and that an edit on
      each arrives on the other. Mixed 0.6.1/rc operation is expected to work
      while the second Mac waits: formats are unchanged and 0.6.1 ignores
      `heartbeat.plist`. Installed on both Macs 2026-12-12 (mini 14:35, MacBook
      14:39); `doctor` on the mini reads ok for both. Still to see: an edit each
      way, and a few days unattended.
      Note: the install showed the agent logging a failed pass as Foundation's
      multi-line error dump. Fixed on `fix/log-failure-reason`: the log, `watch`
      and the log-bound warning now print the one-line reason `doctor` uses, plus
      the file's full path. It ships in the next build; 1.0.0's CHANGELOG entry
      should name it.
- [x] **Measure #68 with the installed agent** — that Full Disk Access lets
      `~/bin/stickiesctl` request downloads under `launchd` (a fresh build without
      it was refused with 257, and listing raised a consent prompt), and how soon
      watch mode's folder watcher starts the next pass once a file lands. Done
      2026-12-12 on the mini, with two synthetic homes over an unpinned scratch
      iCloud folder, since the real one is pinned and iCloud re-fetches evicted
      files in it within 5 s by itself. Under `launchd` the installed binary
      asked for an evicted manifest with no 257 and no prompt, and it landed
      within 5 s. A watching agent's next pass ran within 2 s of it landing.
      Recorded under #68's limitation in ARCHITECTURE.
- [x] **Lock the container between processes** (*Lock the container…*).
      Done 2026-12-12 (#69). `WriterLock`, a `flock` in Application Support, held
      per sync pass and by `scan`, `import`, `restore` and each `watch` scan;
      waiters wait 30 s, then refuse naming the holder. Checked with real
      processes: two `sync`s at once, a `scan` behind a held lock, a hung holder,
      and the agent's watch loop failing once and recovering. 6 tests, 299 in
      total.
- [x] **Notice an interrupted apply** — a sentinel sharing the lock (*Notice an
      apply…*). Done 2026-12-12 (#70), as a file of its own beside the lock,
      since the lock file is emptied on release. Rolls back from the apply's
      backup when nothing else has touched the container, otherwise leaves it
      and names the backup. Without it, a two-Mac test showed an interrupted
      apply stopping sync at the large-change guard. 15 tests, 314 in total.
- [x] **Assert that syncing is current** — a `doctor` check on the age of the
      last successful pass and of each peer's manifest (*Say that syncing is
      working…*). Done 2026-12-12 (#71). A peer's manifest age turned out to be
      useless — an idle Mac never rewrites it — so each Mac writes a sealed,
      hourly heartbeat beside it instead; this Mac's passes are kept in
      `last-pass.plist`. 15 tests, 328 in total.
- [x] **Exercise what has never been exercised** — fault injection and the
      replica-loss paths as tests (*Exercise what…*). Done 2026-12-12. The
      replica-loss paths were already tests from task 5. Added: a full disk
      while backing up and while writing, a read-only container, `EINTR` on
      read, Stickies opened mid-apply, a failed publish, clock skew, and files
      arriving out of order. Found and fixed two bugs: a clock stepped back lost
      the edit made after it on every Mac (#72), and Stickies opened mid-apply
      was written under (#73); also a read-only container no longer reports a
      failed restore. Syncthing and the real app's quit and relaunch stay
      untested. 11 tests, 339 in total.
- [x] **A recovery section in README** (#59) (*Write down what to do…*). Done
      2026-12-12: README's *When something goes wrong*, covering each refusal in
      the order a person meets them. Writing it found the large-change remedy
      unsafe one note at a time; `restore --all` replaces it (#74). 3 tests, 342
      in total.

### Other

- [x] **`sync` fails outright on a Mac that has never opened Stickies** —
      `The folder "Stickies" doesn't exist`. Found in Milestone 5 by pairing a
      synthetic Mac with no container; still present on 2026-12-12, since
      `StickiesReader.read` lists the container with `contentsOfDirectory`, which
      throws on an absent directory. Pairing a fresh Mac is a normal thing to do
      since Milestone 5. The fix is narrow — distinguish "the directory is
      absent" (a Mac that has never run Stickies, so an empty snapshot) from
      "cannot list it" (a permission denial, which must keep throwing, per the
      limitation that a TCC denial can look like an empty directory). The write
      path would need to create the container too. Fixed 2026-12-12 (#75), on
      `fix/sync-without-stickies`: an absent container reads as no notes and the
      Mac publishes; applying waits, with a warning, until Stickies has been
      opened once, rather than creating the container by hand. 8 tests, 351 in
      total. Ships in the next build, with the log fix.
- [x] **Tell a person when the agent has stopped syncing** — decided 2026-12-12
      from the parked question below: a macOS notification. Measured first: a
      `launchd` job in the user's session posting through `osascript`'s `display
      notification` appeared both times it was tried, with no permission prompt.
      Done 2026-12-12 (#76), on `feature/failure-notification`: one notification
      when passes have failed for an hour, one when they succeed again, nothing
      for warnings and nothing repeated; judged from `last-pass.plist`, so a
      restart neither resets the hour nor repeats it. 8 tests. Ships in the next
      build, with the log fix.

- [x] **Conflict copies have no title strip or controls** — found 2026-12-12 on
      the mini: both pink copies showed no close, zoom or collapse controls, even
      when active. The copy set only the note colour and Stickies filled the
      other three in as transparent black. Fixed 2026-12-12 (#77), on
      `fix/conflict-copy-palette`: copies use Stickies' own Pink, all four
      colours, read from the two copies after recolouring them in Stickies. 1
      new test, 2 tightened. Ships in the next build.
- [x] **A Mac with Stickies in front receives nothing** — found 2026-12-12: the
      MacBook took none of the mini's changes until Stickies was quit; its log
      held eight onsets of "nothing applied: Stickies is frontmost". Frontmost
      was standing in for "typing", and Stickies stays in front on an idle Mac.
      Fixed 2026-12-12 (#78), on `fix/idle-not-frontmost`, with SPEC.md's blink
      rule changed at the user's request: an apply waits only while Stickies is
      in front and the Mac was used in the last two minutes. 3 new tests.
      Ships in the next build.

### After 1.0.0

- [ ] **Notify when a peer has gone quiet.** #76 covers this Mac's own failing
      passes only; a Mac whose agent has stopped altogether, or that is off,
      posts nothing, and the peer that could notice says it only in `doctor`.
      Needs a threshold that does not fire for a laptop closed over a weekend —
      `SyncHealth.quietPeerAfter` (a day) is the starting point. Deferred on
      2026-12-12 to keep 1.0.0 to what has been measured.

## Milestone 0 — Scaffolding ✅

- [x] SwiftPM package targeting macOS 14+, Swift 6 language mode, with
      `StickiesFormat`, `StickiesStore`, and the `stickiesctl` executable
- [x] `.gitignore` and a `Makefile` exposing `make build`, `make test`,
      `make check`, and `make doctor`
- [x] `StickyID` — an identifier that tolerates both the modern UUID package
      names and the legacy numeric ones, with package-filename conversion
- [x] `StickiesDirectory` — pure path arithmetic over a container root, with no
      filesystem access, so tests can point it at a fixture directory
- [x] `ContainerLocator` — resolves the real container and legacy database paths
      from a home directory
- [x] `StickiesApp` — reports whether Stickies is running and whether it is
      frontmost
- [x] `ContainerProbe` — produces a `ContainerReport` of observable facts:
      readability, note count, unrecognised directory entries, state-file
      shape, legacy database presence, run state
- [x] `ContainerReport.diagnostics()` — turns facts into pass/warn/fail
      diagnostics, reusable by a future menu-bar app
- [x] `stickiesctl doctor` with human-readable and `--json` output, and a
      non-zero exit code on failure
- [x] Tests for identifier round-tripping, path arithmetic, probing a synthetic
      container, and diagnostic interpretation — 24 tests, all passing
- [x] The six project documents

- Note: `swift test` fails outright on a Command Line Tools-only Mac —
  swift-testing ships but SwiftPM does not wire up its framework, macro plugin,
  or interop dylib, and XCTest is absent entirely. `make test` injects the three
  paths, conditionally on the CLT layout being active, so installing Xcode makes
  the workaround drop out. Recorded as ARCHITECTURE #11. Revisit if Xcode ever
  gets installed for the Milestone 6 app bundle.
- Note: this Mac has no stickies at all, so doctor has only ever been exercised
  against an empty container and synthetic fixtures. Milestone 1 must start by
  creating real notes and re-running doctor — a populated container is what
  will reveal whether `.SavedStickiesState` tracks the note packages live or
  only at quit.
- Note: `StickiesDirectory.packageURL` returns a URL with a trailing slash,
  since an RTFD package genuinely is a directory. Harmless for path
  construction, but string comparisons against it need to expect it.

## Milestone 1 — Read-only fidelity ✅

- [x] Measure the real format on macOS 26.6.1: package layout, where colour
      lives, exact state keys and value types, and write cadence
- [x] `PlistValue` — a typed, `Sendable`, `Equatable` property-list value, so a
      state entry can be carried around and compared without `Any`
- [x] `GeometryString` — strict parsing and formatting of the `{{x, y}, {w, h}}`
      and `{w, h}` strings Stickies stores, rejecting malformed input instead of
      silently yielding a zero rect
- [x] `StickyColor` and `StickyPalette` — the four `{Red, Green, Blue, Alpha}`
      dictionaries
- [x] `StickyWindowState` — typed frame, expanded size, z-order, floating,
      translucency, spell-checking mask, and the palette, retaining the entry's
      unrecognised keys verbatim so a future macOS key survives a read/write
      cycle
- [x] `SavedStickiesState` — parse and serialize the plist array, look entries
      up by identifier, keep unparseable entries verbatim
- [x] `NotePackage` — the `.rtfd` payload as its constituent files, kept as
      bytes rather than a re-serialized `NSAttributedString`, because Milestone
      2 requires a bit-faithful round trip
- [x] `StickyNote` — identity, package, and window state
- [x] `NoteArchive` — versioned portable archive; the shape Milestone 2's
      `import` and Milestone 4's record codec reuse
- [x] `StickiesReader` — reads a container into a snapshot of notes, state
      entries with no package, packages that would not validate, unparseable
      state entries, and unrecognised directory entries
- [x] `stickiesctl list` — one row per note with size, position, colour,
      z-order, flags, and first line of text
- [x] `stickiesctl export` — writes a `NoteArchive`, verified byte-identical to
      the container it came from
- [x] Golden-file tests against a real `.SavedStickiesState` captured from this
      Mac, plus round-trip and reader tests — 78 tests, all passing

- Note: two bugs were found by tests rather than by reading the code, both in
  `GeometryString`. The first miscounted braces and rejected every real frame;
  the second accepted `{{8, 1110} {300, 200}}` with the separating comma
  missing. The parser now matches a punctuation skeleton (ARCHITECTURE #18).
  Lenient geometry parsing is worth distrusting on sight.
- Note: UI scripting is unavailable — `osascript` has no Accessibility grant on
  this Mac, so notes could not be created through the Stickies interface. The
  format was measured by hand-writing packages instead, which incidentally
  proved Stickies accepts foreign notes. If Milestone 2 wants UI-driven test
  fixtures, that grant has to be given first.
- Note: the two test notes created during this milestone are still in the real
  container. They are useful for Milestone 2's round-trip work; delete them from
  Stickies when they stop being useful.
- Note: the `ExpandFrameY` value is written back as an integer when whole. It is
  a y coordinate and could in principle be fractional, in which case it is
  written as a real. Nothing depends on this beyond keeping a rewritten state
  file diffable against one Stickies wrote.

## Milestone 2 — Safe apply ✅

- [x] `StickiesProcessControlling` — run state, quit-and-wait, launch, behind a
      protocol so tests never quit the real Stickies
- [x] `ContainerBackupStore` — copy the container to a timestamped backup,
      restore from one, prune old ones
- [x] `ContainerWriter` — write note packages and merge `.SavedStickiesState`
      via a scratch directory and an atomic replace, preserving entries for notes
      the write does not touch, including ones this version cannot parse
- [x] `ApplyCoordinator` — quit, then validate, back up, write, roll back on
      failure, relaunch only what it quit
- [x] `StickiesSnapshot` carries the parsed `SavedStickiesState`, so the writer
      merges against the document the validation already read
- [x] `stickiesctl import` with `--replace` and `--dry-run`
- [x] Tests: the three guards, rollback on a failed write, state-file merge
      including unparseable entries, and a bit-faithful export→wipe→import round
      trip — 101 tests, all passing
- [x] End-to-end runs against the real Stickies, quitting and relaunching it

- Note: the first draft of the coordinator refused to write whenever *anything*
  in the container was unreadable. A test caught that as over-strict: the writer
  keeps unparseable state entries verbatim, so writing cannot damage them, and
  refusing would disable sync over one odd entry. The rule is now narrow —
  refuse only where the request would overwrite or delete a note whose package
  could not be read (ARCHITECTURE #24).
- Note: **Stickies may move a note's window and renumber z-order after loading
  what we wrote.** Seen once, on an import that introduced a brand-new note:
  two notes ended up repositioned and their z-orders swapped. Six later imports,
  including ones performed while Stickies was running, honoured written frames
  exactly, so it is not reproducible on demand. Content, colour, size, floating
  and translucency were preserved every time. Recorded as a limitation; position
  is best-effort because the final say belongs to Stickies.
- Note: the real container now holds three test notes, one of them created by
  `import` rather than by Stickies. Useful for Milestone 3's watcher; delete them
  when they stop being useful.
- Note: `ApplyOutcome` reports `written` as everything requested rather than
  everything that changed — a note written identically to what was already there
  still counts. Milestone 3's change detection is what makes "actually changed"
  answerable.

## Milestone 3 — Change detection ✅

- [x] `SyncEngine` module, depending on `StickiesFormat` only — it must not learn
      what a Mac or a network is
- [x] `Database` — a thin wrapper over the system SQLite, so the dependency count
      stays at one
- [x] Schema and migrations: `device`, `notes`, `version_vectors`,
      `note_versions`
- [x] `PlistValue.canonicalBytes` — a deterministic encoding, since Swift's own
      hashing is not stable across runs
- [x] `NoteDigest` — separate content and window-state digests, so a note that
      only moved can be told apart from one that was edited
- [x] `VersionVector` — per-note, per-device counters; ordering without clocks
- [x] `Replica.reconcile(with:)` — classify what changed, bump vectors, append
      history, record tombstones, all in one transaction
- [x] `ContainerWatcher` — FSEvents over the container, debounced
- [x] `stickiesctl scan` — one reconcile, printing what changed
- [x] `stickiesctl watch` — the same, continuously
- [x] `stickiesctl history` — versions retained per note, deleted notes included
- [x] `stickiesctl restore` — put a retained version back through the apply
      coordinator
- [x] Tests: digest stability, vector increments, each change classification,
      tombstones and recovery, and no change reported for a container that has
      not changed — 135 tests, all passing

- Note: `watch` printed nothing to a redirected log at first. stdout is
  block-buffered when it is not a terminal, so every report sat in the buffer and
  was lost on Ctrl-C — while the replica recorded the changes correctly, making
  the bug invisible to the tests and visible only when watching a log file.
  Fixed with line buffering. Worth remembering for the Milestone 4 agent, which
  will log to a file by definition.
- Note: an `import` does not update the replica, so the next scan attributes the
  imported change to this Mac. Harmless now — every change really does originate
  here — but Milestone 4 must record an arriving note under the *originating*
  Mac's version instead, or two Macs will keep re-stamping each other's edits and
  never converge. This is the single most important thing to get right next.
- Note: a window move retains a full note version, same as an edit. Twenty
  versions of a note that was only dragged around is a waste, but storing
  state-only deltas is not worth the complexity yet.
- Note: the three test notes are still in the real container and the replica now
  has history for them, including one delete-and-restore cycle. Useful for
  Milestone 4's two-Mac work.

## Milestone 4 — Two Macs sync ✅

- [x] `SyncRecord` — one note version as it travels: content, full version
      vector, origin device, tombstone flag
- [x] `DeviceManifest` — what one Mac claims to hold, so a peer fetches only the
      records it lacks
- [x] `SyncTransport` protocol and `FolderTransport` — write-disjoint layout,
      each device writing only under `devices/<its own id>/`
- [x] `Replica.integrate(_:)` — adopt a remote version **without** bumping the
      local counter, which is the Milestone 3 limitation this milestone exists to
      fix
- [x] `Replica.localRecords()` — everything this Mac knows, as publishable
      records
- [x] `MergePlan` — pure decision logic over local and remote vectors: adopt,
      publish, ignore, or conflict
- [x] Deterministic conflict copies — both Macs must derive the same winner and
      the same new identifier, or each creates its own copy and they never
      converge
- [x] `StickiesSyncKit` composition root with `SyncService`: read, reconcile,
      pull, apply, integrate, publish
- [x] `stickiesctl sync` with `--folder`, `--once`, `--dry-run`
- [x] Persisted configuration so the agent runs without arguments
- [x] `launchd` agent, installable from the CLI
- [x] Tests: merge decisions, deterministic conflict identity, and a full
      two-replica convergence test over one shared folder
- [x] Local end-to-end with two simulated Macs before touching real hardware —
      149 tests, plus the same thing driven through the real CLI with two
      `--home` directories and one shared folder

- Note: the convergence test found a bug that review did not. Integrating a
  resolution that kept local content wrote an empty history row onto the key
  already holding that content, erasing it; the Mac then published an older
  version and overwrote its peer's correct text with stale text. Two-Mac
  behaviour is not reviewable by reading — it needed the pair harness.
- Note: **verification between two real Macs is partly done** (2026-08-18,
  mac-mini.local → jasons-macbook-pro.local over iCloud Drive). Confirmed on real
  hardware: iCloud delivered the folder unprompted, the peer resolved by name,
  three records arrived and applied, Stickies rendered all three correctly, and a
  note created on the second Mac published back. Records relayed onward kept the
  originating Mac in `Origin`, against real bytes rather than a stub. A second
  round after 0.5.1 confirmed the geometry fix on the laptop: `make check` at 170
  tests, migration 3 applied, and the first scan on a replica whose history was
  built independently of the mini's reported `No changes.` — the digest backfill
  holds where the histories differ, which is the case the mini alone could not
  test. Still untested: clock skew changing the conflict tiebreak, a sync landing
  while Stickies is running on the receiving Mac, and delivery through Syncthing.
- Note: **a smaller display rewrites geometry, and the drift syncs back.** The
  mini's notes carry frames from its larger screen; two of the three sat outside
  the laptop's 1512×982 desktop (`2000,1000` and `8,1110`). Stickies drew both
  clamped on screen, and on quit had rewritten one of them to `8,749` while
  leaving the other at `2000,1000` — a partial, inconsistent rewrite, not a
  uniform clamp. Z-orders shifted too. The next `sync` then classified all three
  of the peer's notes as `edited: window only (here)` and published them, so
  simply opening Stickies on the second Mac moves the first Mac's notes. This
  makes the "seen once, not reproducible" window-move note under Milestone 2
  reproducible: mismatched display sizes are the trigger. `window only` is
  currently just a label in `Replica.swift`; there is no way to keep
  geometry-only changes local, and that is the obvious fix to consider.
  **Fixed in 0.5.1** by hashing geometry separately and never travelling it.
  Verified on the laptop: moving a note reports `moved (stays on this Mac)`,
  `sync` then says `Up to date.`, and a re-scan says `No changes.` — the move is
  absorbed exactly once. On the wire the manifest is byte-identical apart from
  `PublishedAt`, and the note's record differs only in `RecordedAt`; frame,
  digests and version vector are unchanged. An idle sync rewrites nothing at all,
  so the agent will not churn iCloud on its backstop timer.
- Note: **the pre-0.5.1 drift left permanent residue in `Origin`.** Those spurious
  `window only` publishes were genuine authored versions at the time, so the
  laptop became the origin of all three of the mini's notes; every record in both
  subtrees now reads `8C9EF3BF…` (the laptop), where before the drift the mini's
  own three read `8120F0D9…`. Stopping the geometry travelling does not unwind
  attribution already written. This is not cosmetic: `MergeDecision` uses `origin`
  as the last-writer-wins tiebreak and seeds `conflictCopyID` from it, so a future
  tie on these notes resolves differently than it would have, and it contradicts
  the intent stated in `Schema.swift` that a note keep its originating device
  rather than be re-attributed. Harmless here because these are test notes with no
  contested history; worth deciding before real notes accumulate, since there is
  currently no way to re-attribute a note short of re-authoring it.
- Note: nothing on the wire is encrypted. Anything with read access to the sync
  folder can read every note, and could publish a `devices/` subtree of its own
  and be believed. Milestone 5 closes both.
- Note: the first records published to the real iCloud folder carried an *empty*
  origin. `ALTER TABLE … DEFAULT ''` left every Milestone 3 row blank, and the
  migration could not fill it because it runs before the device row exists. Now
  backfilled on open (ARCHITECTURE #43). No test caught this — only looking at
  the bytes that actually landed in the folder did.
- Note: a peer that goes away is never forgotten — its subtree stays in the
  folder and its counters stay in every vector. Harmless, untidy, and there is
  no `forget-device` command.
- [x] **Fixed in 0.5.5.** `Replica.reconcile` now takes `presentButUnreadable` and
      leaves those notes exactly as it already believed them (ARCHITECTURE #53);
      `StickiesSnapshot.unreadableNoteIDs` is what the two real callers hand it.
      Four tests, all four verified failing before the change — the convergence
      one reproduces the log line for line, down to the tombstone landing in the
      peer's recoverable list.
- Note: **a note that cannot be read is published as a deletion.** Observed on the
  mini's live agent, 2026-08-19, in `~/Library/Logs/StickiesSync.log`: one pass
  reported `- 53975D6B… deleted (here)` and published the tombstone, and the
  warning printed with it names the cause — `NSPOSIXErrorDomain Code=4`,
  "Interrupted system call", a transient EINTR reading the package. The next pass
  read it fine and reported `^ … reappeared`, so the note blinked out and back on
  the peer. `StickiesReader` keeps unreadable notes out of `snapshot.notes`,
  `Replica.reconcile` treats any note missing from the snapshot as deleted, and
  `SyncService` publishes that. One flaky read costs one note; the container-access
  lapse seen on the laptop fails *every* read at once, which would tombstone the
  whole container on the peer. Recoverable through history (F8), but it is SPEC
  principle 1 failing in the field. Fix: `reconcile` has to be told which
  identifiers exist-but-were-not-read and must not tombstone them — narrow, in the
  spirit of #16 and #24, so one bad note still costs only that note.
- Note: nothing locks the container between processes. A hand-run `stickiesctl`
  command and the installed agent can both be inside `ApplyCoordinator` at once,
  each having quit Stickies and each writing. Not observed; avoided by hand here
  by stopping the agent before deleting the test notes, which is not a guarantee.

- [x] **The agent survives a reboot** — verified on the laptop 2026-08-18: cold
      `launchd` start at login, new pid, no granted ancestor, `container:
      readable`, initial pass completed, peer resolved, and zero occurrences of
      `denied`, `permission` or `NOT READABLE` in the whole log. Milestone 4's last
      open question, closed.
- Note: the prediction that the agent would fail was wrong twice over — first
  that it would not work at all, then that it only worked by inheriting from the
  process that bootstrapped it. What survived was the request behind it rather
  than the diagnosis: the install preflight and the `container:` banner line exist
  because of it, and they turn this from an afternoon of probing into a one-glance
  check.
- Note: container access lapsed once mid-session on the laptop with nobody
  touching System Settings, and neither Mac can reconstruct why. Today's green
  result does not rule out a recurrence; it only shows the agent starts correctly.
  Worth glancing at `~/Library/Logs/StickiesSync.log` occasionally rather than
  assuming silence means syncing.
- [x] ~~Confirm the agent survives a reboot.~~ Installing it inside a session that
      already holds Full Disk Access proves nothing: `launchd` starting the job at
      login, with no granted process anywhere in the chain, is the case that could
      fail. Reinstall, reboot, read the first lines of
      `~/Library/Logs/StickiesSync.log` — the banner now states container
      readability there precisely so this is a one-glance check. Milestone 4 is not
      closed until one Mac has done it.
- Note: my own "no Full Disk Access needed" measurement was the weakest link in
  the project and stood for three milestones. It inferred an absent grant from two
  denials without checking what caused them; two Macs and a sandbox-disabled
  re-run were needed to break it. Worth distrusting any conclusion of the form
  "X is not required" that rests on a negative observation from a single machine.

## Milestone 5 — End-to-end encryption ✅

Deliverable: nothing readable, and nothing believable, in the sync folder. Every
record and manifest is sealed under a key the transport never sees; a subtree
published by anything that lacks the key is refused rather than applied.

- [x] `Vault` — the vault key, its identifier, HKDF subkeys per purpose, and
      deterministic AEAD sealing
- [x] `VaultStore` protocol and `FileVaultStore` — the key and this Mac's
      identity keypair in a 0600 file; Keychain stays a later conformance
- [x] `SyncTransport` reshaped to opaque bytes under opaque names, which is what
      SPEC.md principle 5 says a transport is; `FolderTransport` loses its plist
      knowledge
- [x] `RecordName` — a validated filename, derived by HMAC from the note's
      identifier so both Macs name the same record the same thing
- [x] `SealedChannel` — seals, opens, names, and reports what it could not open;
      the only path from `SyncService` to a transport
- [x] Sealed envelope codec: `FormatVersion 2`, key identifier in the clear, AAD
      binding a record to its note, its publisher and its name
- [x] A v1 plaintext record is refused by name, never believed
- [x] Pairing — X25519 identity keys, request/grant/complete over the folder,
      with a code the user carries between the two Macs by hand
- [x] `stickiesctl vault status|init|reset` and `pair request|list|approve|complete`
- [x] `doctor` and the `sync --watch` banner report vault state; `agent install`
      preflights it the way it already preflights the container
- [x] Tests: pair-then-converge end to end, no plaintext anywhere in the folder's
      bytes, a forged subtree, a wrong vault key, a replayed stale record, and an
      idle pass still writing zero bytes — 216 tests
- [x] The whole flow driven through the real CLI with two synthetic Macs,
      including the wrong-code refusal
- [x] Verified across the two real Macs, 2026-08-19, over the real iCloud folder.
      The mini ran `vault init` and republished its four records as sealed `.rec`
      files under opaque names, its plaintext `.plist` records pruned by that same
      first publish. The laptop was paired through the folder: `pair request` on
      it, `pair approve --code SEBP-3FG3-6BZA` on the mini with the code read off
      the laptop's screen, `pair complete` back on the laptop, which cleaned up its
      own `pairing/` subtree. Both then reported `4 record(s) readable` of each
      other, exit 0.
- Note: the migration window behaved exactly as designed, and it was visible.
  Between `pair complete` and the laptop's agent restarting, the laptop still had
  0.5.4 running from the old inode and was still publishing plaintext; the mini
  reported `CANNOT OPEN: this is not sealed data — it looks like a record from
  before encryption`, named the device, and applied none of it. It cleared itself
  when the laptop's agent came up on 0.6.0 and resealed. A peer that cannot be
  authenticated is refused and *named*, which is the behaviour the milestone
  exists for.
- Note: replacing `~/bin/stickiesctl` does not replace the *running* agent — it
  keeps executing the old inode until `launchctl bootout`/`bootstrap`. Cost an
  afternoon of confusion twice over: once when a `cp` over the running binary made
  every new exec die with SIGKILL (fixed by `rm` first, so the copy lands on a
  fresh inode), and once when a Mac looked unmigrated because its agent was still
  the old build. Any install instructions have to end with restarting the agent.
- [x] Watched a note travel sealed between the two Macs, both directions,
      2026-08-19. One note authored on each; both Macs ended holding both, six
      records each, agreeing. Milestone 5 is verified on real hardware end to end.
- Note: **iCloud delivered the manifest about three minutes before the record.**
  The mini logged `jasons-macbook-pro.local lists 20C5F129 but its record has not
  arrived yet` and adopted the note on the pass after it landed. The publish order
  (records first, manifest last) is what keeps that survivable, but it only governs
  the order of *writes* — what iCloud does with them afterwards is its own affair,
  and a manifest can outrun its records by minutes. Worth remembering before
  diagnosing a note that "has not synced": give it a few minutes first.
- Note: relaunching Stickies after an apply repositioned the local note
  (`8,1110` → `706,1101`) and the next pass reported
  `~ moved (stays on this Mac)` without publishing anything. #44 working
  unprompted on real hardware, in the exact scenario that motivated it.
- Note: **"Keep Downloaded" is now set on the sync folder on both Macs.** iCloud's
  Optimize Mac Storage was on, and an evicted file is indistinguishable from an
  absent one to `FolderTransport` — an evicted manifest would make a peer vanish
  silently. Recorded as a limitation in [ARCHITECTURE.md](ARCHITECTURE.md); the
  real fix is for the transport to ask whether a file is merely undownloaded and
  request it, rather than treating every unreadable file as missing.
- [x] **Fixed in 0.6.1** by `PassReporter` in `StickiesSyncKit`, which reports a
      pass that says something the last reported one did not — so a standing
      warning is stated at onset and again when it clears, never every thirty
      seconds. In the library rather than the CLI for #8's reason: the menu bar
      app needs the same judgement. Nine tests, 225 in total.
- [x] ~~**A pass that only warns is logged as nothing at all.**~~ `SyncRunner.run`
      guards on `outcome.didAnything || label != nil`, and `didAnything` counts
      adopted notes and local changes but not warnings — so a pass that finds a
      peer it cannot open, or has its apply refused because Stickies is frontmost,
      prints nothing. Found by watching the log stay silent for three minutes while
      a note was waiting on iCloud. Same fault as the one-shot `sync` path fixed in
      0.6.0, in the path that was not checked. The fix has to log a *change* in the
      warning set rather than every pass, or a permanently unpaired peer would
      write a line every thirty seconds forever.

- Note: the code is twelve characters, not the eight first sketched. The attack
  it defends against is grinding a keypair whose code matches the one about to be
  read out; forty bits of that is hours of GPU time, sixty is not. Copying twelve
  characters costs nothing extra when they are pasted.
- Note: `DeviceManifest` lost its `PublishedAt`. It was never read, and once the
  manifest is sealed there is no way to compare "what it says" without
  decrypting — so a timestamp nobody reads would have rewritten the file every
  pass and undone #49. The file's own modification time answers the same question.
- Note: `ConvergenceTests.fileContents` was keyed by filename and filtered to
  `.plist`, so it silently stopped covering records the moment they became `.rec`,
  and both Macs' `manifest.plist` collided under one key. Now keyed by relative
  path with no filter. Worth distrusting any test helper that narrows what it
  looks at.
- Note: the first "no plaintext in the sealed bytes" test could not have failed.
  It searched the envelope for the note's words, and the payload rides in a
  `<data>` element, so an entirely unsealed record would have been base64 by then
  and matched nothing either. It now searches the decoded payload. A test that
  cannot fail is worse than no test, because it is counted.
- Note: a one-shot `sync` printed no warnings at all — they were only ever
  emitted by the watching loop. Found by running the CLI after a `vault reset`:
  the pass said `Up to date.` and `no other Macs have published yet` while a peer
  sat in the folder that it could not open, which is precisely the silent failure
  this milestone introduces. Warnings now print on both paths, and the summary
  distinguishes "none have published" from "none this vault can read".

## Parked / needs user input

- Done 2026-12-12: **How should a failing agent reach a human?** A macOS
  notification from the agent, decided after measuring that one reaches the
  user from a `launchd` job. Built as #76; the quiet-peer half is under **After
  1.0.0** in Open.

- Done 2026-08-18: F2 split into F2 (replicated: text, formatting, attachments,
  colour, translucency, float-on-top) and F2a (captured but machine-local: frame,
  expanded state, multi-screen frames, z-order). The vision paragraph and a new
  user-experience bullet say the same. The "vanish and reappear in place" line was
  left alone on inspection — it describes the receiving Mac, where a note now
  reappears in place more reliably than before, so it was never wrong.

- Done 2026-08-18 (0.5.3, 0.5.4): [SPEC.md](SPEC.md)'s two Full Disk Access
  sentences were corrected. It now says the requirement has been observed both
  ways and that the utility checks rather than assumes, and it rests the Mac App
  Store exclusion on the sandbox. macOS 27 has since made the grant required
  (ARCHITECTURE #60); SPEC's wording still holds, so nothing further is asked
  of it.
