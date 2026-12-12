# StickiesSync — Architecture

How the system is built and why. [SPEC.md](SPEC.md) is the source of truth for
what it should do; this document covers the structure chosen to do it, the
decisions behind that structure, and what is known to be wrong or unproven. As
of Milestone 5 notes move between Macs over a shared folder with conflicts
resolved into visible copies, and nothing in that folder is readable or
believable without the vault key. Everything below distinguishes what exists from
what is designed but not yet written.

## System Shape

A local-first, single-user macOS background utility that replicates note
objects between a person's own Macs.

- **Runtime:** a `launchd` agent plus a `stickiesctl` command-line tool, both
  built from a SwiftPM package. Swift 6 language mode, deployment target
  macOS 14. No GUI is required for the product to be complete.
- **Storage:** the user's notes stay where Stickies keeps them. StickiesSync's
  own state — the replica database and container backups — lives under
  `~/Library/Application Support/StickiesSync/`, and is disposable: deleting it
  costs sync history, never notes.
- **Boundaries:** four of them. `StickiesFormat` knows the on-disk format and
  nothing about the filesystem. `StickiesStore` knows this Mac and nothing about
  synchronization. `SyncEngine` knows about replication and transports, and
  nothing about Macs or containers. `StickiesSyncKit` is the only place the
  middle two meet.
- **External dependencies:** exactly one, `swift-argument-parser`. Everything
  else is Foundation, AppKit, CoreServices, SQLite3 and CryptoKit.
- **Permissions:** grant Full Disk Access to whatever runs `stickiesctl` (#51); macOS 27
  requires it (#60).
  Whether the container strictly requires it varies between Macs in a way this
  project cannot yet explain — one reads it with no grant at all, another was
  denied until the grant was added. The Mac App Store is closed off regardless,
  by the sandbox rather than by TCC.

Future shapes stay cheap because the pieces that would change are already named
as seams. A LAN, object-store, or self-hosted backend replaces one conformance
to `SyncTransport` and touches no note-handling code. A different conflict
policy replaces `MergeDecision`. A macOS release that changes the
Stickies format changes `StickiesFormat` alone, and the versioned record codec
keeps an updated Mac talking to one that has not updated yet.

## Decisions Log

| # | Decision | Rationale |
|---|----------|-----------|
| 1 | Swift 6 + SwiftPM, with all logic in library targets and executables kept thin | The project has to touch AppKit, `NSRunningApplication`, RTFD, and property lists — all of which are native and would be fought through any other language. Library-first means the sync logic is testable without a GUI, a window server, or the user's real notes; an Xcode project was rejected because it would make `make check` depend on a full Xcode install, which this Mac does not have (see #11) |
| 2 | A note's identity is a validated string, not a `UUID` | Stickies names new packages with UUIDs, but its legacy-database importer emits decimal names (`%lu.rtfd` in the app binary) and `.SavedStickiesState` keys off whichever string the package uses. A `UUID`-typed identifier would silently drop every note carried over from a pre-sandbox Mac. `StickyID` validates against path escapes instead, and exposes `uuid` for the common case |
| 3 | Remote changes are applied by quitting Stickies, writing, and relaunching it | Stickies holds every note open as an autosaving `NSDocument` (`autosavesInPlace` in the binary) and never reloads from disk, so a file written underneath it is overwritten by the next autosave. Deferring writes until the user happens to quit was rejected: a Mac left with Stickies open all day would never receive anything. Driving the UI through the Accessibility API was rejected as a primary path — it cannot faithfully apply rich formatting and breaks on any macOS release. The cost is a visible ~1s blink, mitigated by batching all pending changes into one cycle |
| 4 | Ordering between Macs comes from per-note version vectors, never wall-clock timestamps | Two Macs' clocks always disagree by some amount, and timestamp-comparison conflict resolution silently destroys the loser's work whenever the skew exceeds the edit interval. A version vector costs one small table and removes the entire class of bug. Arrives in Milestone 3 |
| 5 | Divergent versions produce a visible conflict copy, not an automatic merge | Rich text is not plain text; a character-level CRDT over RTF is a research project, and a heuristic merge that is right 95% of the time fails silently in the other 5%. `ConflictPolicy` is the seam where a real text merge slots in once the format layer can diff RTF meaningfully |
| 6 | The first transport is a shared directory in which no device ever writes outside its own subtree (`devices/<device-id>/…`) | One implementation covers iCloud Drive, Syncthing, Dropbox, and an SMB share with no code change, and needs no networking code in v1. The write-disjoint layout matters because both iCloud Drive and Syncthing handle two devices writing one file badly; keeping writes disjoint means the underlying syncer never sees a conflict and all reconciliation happens where we control it. Bonjour and object-store transports are deferred behind `SyncTransport` — to Milestone 7 and Milestone 11 respectively, since only the first opens a listener |
| 7 | Non-sandboxed, Developer ID-less, built from source; no Mac App Store — *superseded in part by #19* | Reading `~/Library/Containers/com.apple.Stickies/…` requires Full Disk Access, which a sandboxed app cannot hold. Since the App Store is closed off regardless, v1 also drops signing, notarization, an updater, and an onboarding flow as scope that buys nothing for a personal tool |
| 8 | `ContainerProbe` reports facts; `ContainerReport.diagnostics()` judges them | The judgement — is an empty container a problem? is a frontmost Stickies? — is the part that has to stay consistent between the CLI and the Milestone 6 menu bar app. Keeping it in `StickiesStore` rather than the CLI means both render the same list rather than each inventing its own opinion |
| 9 | Directory entries that cannot be classified are collected and reported, never skipped | The format is private, undocumented, and Apple's to change. A tool that silently ignores what it does not recognise will one day write a confident, wrong file into someone's notes. SPEC.md F14 makes refusal the required behavior; `StickiesDirectory.Contents.unrecognized` is the mechanism |
| 10 | `swift-argument-parser` is the only third-party dependency | Apple-maintained, and the alternative is hand-rolling flag parsing that grows worse with every subcommand. It is confined to the `stickiesctl` target, so no library code depends on it |
| 11 | Tests run through `make test`, which injects toolchain paths, rather than bare `swift test` | This Mac has Command Line Tools and no Xcode. XCTest is absent from CLT entirely, and while swift-testing *is* present, SwiftPM does not wire up its framework, macro plugin, or interop dylib without a full Xcode. The Makefile adds the three paths only when the CLT layout is the active one, so installing Xcode makes the workaround disappear rather than conflict. Rejected: hardcoding the paths into `Package.swift`, which would break the moment Xcode is installed; and writing a hand-rolled assertion library, which throws away tooling to solve a path problem |
| 12 | Only modules with real content exist; planned modules are named in ROADMAP.md, not stubbed | An empty `SyncEngine` target that compiles is indistinguishable from a finished one at a glance. The layout below is what is built, not what is intended |
| 13 | A note's content is held as the package's raw bytes, never as an `NSAttributedString` | Reading RTFD into an attributed string and writing it back produces *different bytes* for the same document — fonts resolve, attribute runs coalesce, the colour table is rebuilt — and SPEC.md F4/F5 require a note to survive a round trip unchanged. Bytes also mean an attachment format this tool has never heard of replicates correctly, and give Milestone 3 something stable to hash. Rejected: an attributed-string model, which would have been friendlier to work with and quietly lossy |
| 14 | Window state is parsed into typed fields, but every key this version does not know is retained verbatim and written back | The format is Apple's to extend. `MultiScreenFrame` is the live example: the binary references it, but it has never been observed on a single-display Mac, so its value shape is unknown. A model that dropped it would silently destroy a two-display Mac's per-screen positions on the first write. Rejected: parsing into a fixed struct and discarding the remainder |
| 15 | Only `UUID`, `Frame`, and `StickyColor` are required in a state entry; every other key is optional, and an absent optional is not written back | `ZOrder` is genuinely absent on a Mac with one note, so requiring it would fail on ordinary input; inventing a default for a key a future macOS stops writing is the silent guess SPEC.md F14 forbids. Not writing an absent key leaves Stickies to supply its own default instead of having us assert one |
| 16 | A state entry that fails to parse costs that one note, not the read | An all-or-nothing parse means one odd entry hides the other forty notes. `SavedStickiesState.Entry.unreadable` keeps the raw value so the entry is both reported *and* written back untouched. Rejected: throwing on first bad entry, which would make a single unknown note disable sync entirely |
| 17 | The export archive is an XML property list, not JSON | A note's window state already *is* a plist dictionary, unknown keys included; JSON would mean inventing a mapping for plist types and hoping it is lossless. As a plist, fidelity is structural rather than conventional, and package bytes ride in `<data>` with no base64 hand-rolling. `formatVersion` lets a newer StickiesSync refuse an archive it would misread. Rejected: JSON, which is more universal and buys nothing for a macOS-only tool |
| 18 | Geometry strings are parsed strictly, by matching a punctuation skeleton | `NSRectFromString` answers malformed input with `NSZeroRect`, indistinguishable from a genuine zero rect. A first attempt here counted braces and numbers instead, and accepted `{{8, 1110} {300, 200}}` with the separating comma missing; comparing the punctuation shape against `{{#,#},{#,#}}` rejects anything merely plausible |
| 19 | Reading the Stickies container needs no TCC permission. **Supersedes the Full Disk Access premise of #7** | Measured on macOS 26.6.1: a process denied both `~/Library/Application Support/com.apple.TCC/TCC.db` and `~/Library/Safari` — so demonstrably without Full Disk Access — reads the Stickies container and other app containers without error. Apple protects specific applications' data, and Stickies is not among them. #7's conclusion survives: the Mac App Store stays closed, because the *sandbox* forbids reading another app's container whatever TCC says. What changes is that v1 needs no permission onboarding at all |
| 20 | `.DS_Store` is the one package entry excluded from replication | Finder metadata is machine-local by definition and never part of an RTFD document, so carrying it between Macs is noise that would also register as a spurious change in Milestone 3. Every other file in a package, recognised or not, is carried verbatim |
| 21 | Property-list values are modelled as a `PlistValue` enum rather than `[String: Any]` | `Any` is neither `Sendable` nor `Equatable`, and every read of it is an unchecked cast — untenable for a value that gets compared, hashed, carried across concurrency domains, and written back. The cost is one conversion at each filesystem boundary |
| 22 | Reading a note's text lives in `StickiesStore`, not `StickiesFormat` | RTF parsing is an AppKit facility, and `StickiesFormat` deliberately imports nothing but Foundation and CoreGraphics so that the byte-level format layer stays free of UI frameworks. `StickiesStore` already imports AppKit for run-state detection, so the extension sits there |
| 23 | An apply quits Stickies **before** reading the container or taking a backup | The obvious order — validate, back up, quit, write — is wrong, because Stickies autosaves as it quits. Anything read beforehand is stale the moment the quit lands, and a backup taken beforehand would restore a container missing the user's last few keystrokes. Only the frontmost check runs first, since it is the one refusal worth making without disturbing anything |
| 24 | A write is refused only where it would overwrite or delete a note whose existing package could not be read | The first implementation refused whenever *anything* in the container was unreadable, and a test caught that as over-strict. Unparseable state entries are written back verbatim (#16), so writing cannot damage them; an unreadable package the request never touches is likewise left alone. Refusing over either would disable sync entirely for one odd note — the failure mode #16 exists to avoid. Everything tolerated is reported as a warning naming what was left alone |
| 25 | Safety comes from a full backup and restore, not from transactional writes | A directory tree cannot be written atomically, and a container of notes is kilobytes, so copying it before every write is cheap and total. Individual packages still go in through a scratch directory and `replaceItemAt`, so a note is never observably half-written; the backup covers the gap between them. Rejected: a journal or write-ahead log, which is real machinery for a problem a copy solves |
| 26 | The scratch directory lives under Application Support, not inside the container | A staging file that outlived a crash would otherwise sit in the container forever, reported as an entry nothing recognises and confusing every later read. It has to be on the same volume for the atomic replace to work, which both paths under `~/Library` satisfy |
| 27 | An incoming note with no window state keeps whatever entry the container already had | An archive that carries no position is not a statement that the note should lose the one it has. Rejected: writing a default frame, which would move the user's note for no reason |
| 28 | A failed relaunch is a warning on a successful apply, not a failure | The notes are already written by that point. Reporting the apply as failed would invite a retry that changes nothing and quits Stickies a second time |
| 29 | `SyncEngine` depends on `StickiesFormat` only, never on `StickiesStore` | The engine replicates notes; it must not learn what a Mac, a container, or a network is, or Milestone 4's transport work would have to reach through it. It is handed `[StickyNote]` and returns what changed. The CLI is the only place the store and the engine meet, in `ContainerOptions.reconcile` — a join of about four lines, which is the right size for that seam |
| 30 | SQLite is used through a hand-written wrapper over the system library, not a package | The schema is four tables and roughly twenty statements. GRDB and SQLite.swift were both considered and rejected: they are good libraries, but this would be a dependency the project leans on permanently to save ~180 lines, and `swift-argument-parser` staying the only third-party package is worth more than the saving (#10). `Database` is the seam if that ever stops being true |
| 31 | A note has two digests — content and window state — not one | Stickies moves windows and renumbers z-order on its own, so a single digest would report a note as edited every time its window shifted, and a sync driven by that would ship the note's whole content because the user dragged it. Two digests let `NoteChange.isWindowStateOnly` exist, so Milestone 4 can price a move differently from an edit. Costs one extra column and one extra hash per note |
| 32 | Hashing goes through a canonical byte encoding of the property list, not `Hashable` or a serialized plist | Swift's `Hashable` is seeded per process, so a digest stored today would not match the same value hashed tomorrow — a replica that reported every note as edited on every launch. A serialized plist is not canonical either, since dictionary key order follows the hash table's layout. `PlistValue.canonicalBytes` sorts keys and length-prefixes every string and blob, so no two distinct values can collide by running together at a boundary |
| 33 | `reconcile` detects and records in one transaction; there is no "just tell me what changed" | A caller that could ask without committing would eventually ask twice and act twice. Observing a change exactly once is the property the whole replica exists to provide, and making it optional would put that property in every caller's hands |
| 34 | A retained version is stored as a single-note `NoteArchive` blob | Reuses the format layer's codec instead of inventing a second serialization for the same data, so history automatically gains anything the archive gains — and a version restored from history is byte-identical to one restored from an exported file, because it is the same bytes through the same decoder |
| 35 | The schema is a numbered list of migrations, applied on every open | The replica is a cache the user carries across versions of this tool, but it is the *only* home of the version history, so rebuilding it from scratch on a schema change would destroy the thing it exists to hold. Migrations are append-only and `user_version` records progress |
| 37 | Every choice in `MergeDecision` is a pure function of the two records | Two Macs never talk to each other: each sees the same pair and decides alone. A conflict copy named with a fresh UUID, or a winner chosen by "whoever is resolving", makes the two Macs disagree permanently — each creating conflict copies of the other's conflict copies. So the winner comes from `(recordedAt, origin device)` and the copy's identifier is a SHA-256 of the original identifier and the losing vector. Both Macs compute the same answers from the same inputs |
| 38 | A conflict copy carries the *loser's* vector, not a fresh one | Each Mac creates the copy independently. If each stamped it with its own new version the two copies would be concurrent and would immediately conflict with each other, forever. Carrying the loser's vector makes the two copies identical, so they compare equal and settle |
| 39 | A conflict copy is marked by colour and offset, never by editing the note | SPEC.md requires the copy be marked. Prepending a "CONFLICT COPY" line was rejected: building it means re-serializing rich text, which produces different bytes on different Macs (#13) — so the two copies would differ and conflict with each other. A colour and a frame offset are exact numbers both Macs write identically, and they are visible the moment the note appears |
| 40 | An edit always beats a deletion | A tombstone has nothing to preserve, so this is not a conflict worth showing anyone and no copy is made. It does mean deleting a note on one Mac while editing it on another resurrects the note; that is the direction SPEC.md's first principle says to fail in |
| 41 | `SyncService` lives in a new `StickiesSyncKit`, not in the CLI | It is the only code that needs both halves — the container and the replica — and putting it in the executable would make it untestable and unavailable to the Milestone 6 app. Everything below it stays ignorant of the other half (#29) |
| 42 | `integrate` records a history version only when there is content to retain | Found by the convergence test, not by reading the code. A resolution that keeps local content and only advances the vector was writing a history row with a NULL archive — onto the key `(note, device, seq)` that already held that content, erasing it. The Mac then published an older version and quietly overwrote the peer's correct text with stale text. A pass that changes no content now writes no version |
| 43 | The origin column is backfilled when a replica opens, not by its migration | `ALTER TABLE … DEFAULT ''` leaves every pre-existing row empty, and the migration cannot fill it because it runs before the device row exists. Rows left empty publish records with no origin, and the receiving Mac then files every version of that note under sequence zero, each overwriting the last. Caught by inspecting the first records actually written to iCloud Drive, not by any test |
| 44 | Window geometry is machine-local: it never bumps a version and is never published | Measured across two real Macs. A frame is a function of the display it was placed on, and Stickies rewrites out-of-bounds frames by itself, so replicating geometry makes every Mac's layout collapse to the smallest screen in the set — merely opening Stickies on a laptop rearranged the desktop Mac's notes. Colour, translucency and floating still travel, because those describe the note rather than the screen. Rejected: suppressing only the *publish* of a move, which leaves geometry riding inside the record so the next content edit drags it across anyway; and per-device geometry maps, which preserve more but cost a bigger record, garbage collection per departed device, and merge surface that two Macs do not need |
| 45 | A note arriving for the first time is seeded with the sender's placement | There is no local placement to preserve yet, and the sender's frame is better information than whatever corner Stickies would otherwise choose. From then on the placement belongs to the receiving Mac |
| 46 | Placement is preserved by `SyncService`, not by `MergeDecision` | The first attempt put it in the merge rules, where `local.note` comes from the replica's newest *retained* version — and since a move deliberately retains no version, that geometry is stale by design. It reinstated the very positions it was meant to protect. Placement lives in the container, and the service is the only layer that can see it; the engine decides which content wins and nothing about where it goes |
| 47 | Migration 3 recomputes digests from retained history at open, rather than leaving them stale | Splitting geometry out of the appearance digest invalidates every stored hash. Left stale, the first scan reports every note as edited, and two Macs both doing that bump their own counter on every note and then conflict over all of them at once — a conflict copy of the entire container, on upgrade |
| 48 | A geometry-only change does not stamp the note's `updated_at` | That timestamp is the last-writer-wins tiebreak, so advancing it would let dragging a window decide a future conflict over the note's *text* — a change that does not travel silently influencing one that does. It is also what makes a republished record differ from the last one, so leaving it alone is what makes a move cost zero bytes on the wire |
| 49 | The manifest is rewritten only when its entries change, never merely because it was republished | A manifest carries a publication time, so serializing it afresh each pass rewrites the file each pass, and a syncing service re-uploads anything whose mtime moved. An agent polling every thirty seconds would push thousands of identical manifests a day and wake every other device for each. Measured on the real iCloud folder: three idle passes now write nothing at all |
| 50 | Authorship transferred by pre-0.5.1 geometry publishes is left as it stands, not unwound | Every note in the shared folder now names the laptop as origin, including three the desktop Mac wrote — because before geometry was made machine-local, those window-only publishes were *genuine authored versions*, so the attribution is accurate to what happened. It is also harmless: `origin`'s two load-bearing uses, the conflict tiebreak and the conflict-copy identifier, need only to be deterministic and identical on both Macs, which they are. This does not contradict the relay rule in migration 2 — relaying preserves origin, and a Mac publishing its own new version is not relaying. Rewriting history to say otherwise would be inventing a past |
| 51 | Assume nothing about whether reading the container needs a TCC grant. **Supersedes #19.** Grant Full Disk Access to whatever runs `stickiesctl`, and make a denial say so | #19 claimed no permission is needed, inferred from a process that was denied `TCC.db` and `~/Library/Safari` yet read the container. The inference does not hold: a second Mac lost container *and* iCloud-folder access mid-session with `Operation not permitted` — Unix permissions and the sandbox both ruled out — and regained it only when Full Disk Access was granted. Re-measuring on this Mac with the sandbox disabled shows the pattern is not uniform either: Stickies, Calculator and Preview containers read fine while **Notes**, Safari, Mail and Messages are denied in the same run, so Apple gates *specific* applications rather than containers as a class. The two Macs cannot both be explained by any rule this project understands, so the code stops asserting one: `doctor` now names the grant as the remedy instead of calling a denial "unexpected", and `agent install` refuses to install against an unreadable container |
| 52 | `agent install` preflights the container, and `sync --watch` states readability in its opening banner | An agent that cannot read the container still launches, still logs, and syncs nothing — failing every thirty seconds into a file nobody opens. Failing once, loudly, in front of whoever typed the command is worth more than any amount of logging. The banner exists because after a reboot the log's first lines are the only evidence available, and "did this job inherit enough access to do anything" is precisely what a `launchd` job cannot answer in advance |
| 53 | A note that is on disk but unreadable is not a deletion. `reconcile` is told which identifiers were present but unread, and leaves them alone | A package that cannot be read is absent from the snapshot's notes, and absence is precisely what the replica reads as a deletion — so one failed read publishes a tombstone and every other Mac deletes a live note. Not hypothetical: on 2026-08-19 the mini's agent hit a transient `EINTR` reading a package, reported `deleted (here)`, published the tombstone, and reported `reappeared` on the next pass. The container-access lapse seen on the laptop fails *every* read at once, which would have tombstoned the whole container on the peer. Rejected: failing the whole pass when anything is unreadable — the over-strict rule #24 already rejected for writes, where one odd note would stop every other note syncing. `StickiesSnapshot.unreadableNoteIDs` is what a caller hands over; the parameter defaults to empty so a caller with no such concept behaves as before, which is a knowingly accepted hazard — the two callers that can tell the difference pass it explicitly |
| 54 | One symmetric vault key shared by all of the user's Macs, in an owner-only file rather than the Keychain | Sealing each record to each device's public key would mean N wrapped copies of every record and a re-publish of everything whenever a Mac joins, and it buys revocation worth nothing here: a Mac that leaves already holds every note in plaintext on its own disk. Per-record keys wrapped per device is the seam if notes are ever shared between *people*, which SPEC.md lists as a non-goal. As for the file: anything able to read it can already read the plaintext notes it protects, since Stickies' own container is two directories away and nobody encrypts it — so a file is not a weaker position than the thing being protected. The Keychain would be stronger only against a threat that is not in the model, and it costs real breakage: an unsigned command-line tool's Keychain access is bound to the binary, so every rebuild can raise an authorization prompt, including for the background agent where there is nobody to answer it. `VaultStore` is the protocol if that trade ever changes |
| 55 | `SyncTransport` carries opaque bytes under opaque names, not `SyncRecord` and `DeviceManifest` | Encryption has to sit *above* the transport, or every future transport reimplements it and each one has to be trusted. Moving the seam down to bytes is also what SPEC.md principle 5 already said a transport is — "any medium that can carry opaque files" — so this repairs a drift rather than inventing a layer. `SealedChannel` is now the only path from `SyncService` to a transport, which makes encryption structural: there is no code path that reaches a transport without a `Vault`. Rejected: sealing inside `FolderTransport`, which leaves every later transport to repeat it; and sealing in `SyncService`, which would blur the boundary #29 and #41 exist to hold |
| 56 | Sealing is deterministic — the nonce is derived from what is being sealed, not random | Nothing to do with secrecy: #48 and #49 were measured against a real iCloud folder and require that an unchanged note re-publishes to *byte-identical* bytes, because a syncing service re-uploads anything whose mtime moved. A random nonce reseals differently every pass, so an agent polling every thirty seconds would push the whole folder daily and wake every other Mac for it — silently undoing both. The synthetic-IV construction (nonce = HMAC over the context and the plaintext) keeps identical inputs identical while giving distinct inputs distinct nonces, which is what AES-GCM actually requires. Conceded: an observer can tell that a record did not change, which its modification time already told them |
| 57 | Encryption is mandatory; there is no unencrypted mode | SPEC.md F13 asks that a transport the user does not control never sees plaintext, and principle 6 says to degrade to inaction. A "just this once" flag is exactly the kind that stays on. Enforced by the type system rather than a check: `SealedChannel` cannot be built without a `Vault`. The cost is a migration with an order to it — every Mac needs the key before it can sync again — and it is paid once, loudly, with the remedy named in the refusal |
| 58 | Pairing is verified by a code the user carries between the two Macs, not by anything in the folder | Anything with write access to the folder can publish a pairing request of its own and be handed the vault, so the folder cannot establish who is asking. A person standing at both Macs can. Twelve characters rather than eight, because the attack is grinding a keypair whose code matches the one about to be read out, and 40 bits of that is hours of GPU time where 60 bits is not. The reverse direction is deliberately unverified: an attacker who replaces the *grant* cannot produce the vault key, so the joining Mac ends up unable to open anything — a denial of service, not a compromise, provided it is loud, which is why `pair complete` and `vault status` count what actually opens |
| 36 | A tombstone row carries no content of its own | The version recorded before the deletion already holds it, and duplicating it would double the storage for every deleted note. `newestRecoverableVersion` skips deletions to find it |
| 59 | The recovery procedure is a section of [README.md](README.md), not a seventh document | The doc set is six files, each answering one question, and a `RUNBOOK.md` would answer "how do I run it" alongside the file that already does. What a person needs when syncing has gone wrong is also what they need when setting it up — which Mac holds the key, what `vault status` means, what a conflict copy is — so the remedies belong next to the commands rather than in a document nobody opens until the bad day. Rejected: this file, because a decisions log explains why the system is shaped as it is and interleaving step-by-step recovery would wreck that; and [TODO.md](TODO.md), which is a worklist and would make the procedure disappear when the work closed |
| 60 | On macOS 27, reading the Stickies container requires Full Disk Access. **Refines #51** for 27 onward; #51's "assume nothing" still stands for earlier releases | Measured on the Mac mini, 2026-12-12. On 26 this Mac read Stickies' container with no grant (#51's re-measurement), and its agent synced from 2026-08-19 until a last publish at 20:49 on 2026-09-14; macOS 27 installed at 21:13 that evening, and every agent start after it logged `container: NOT READABLE` through 27.0.1 and 27.2.1. On 2026-12-12 the system TCC database held no Full Disk Access entry for `~/bin/stickiesctl`, and the binary was unchanged since 2026-08-19, so a rebuild does not explain it. Granting Full Disk Access and restarting the agent restored reads on the next start. The denial surfaced as `Operation not permitted`, not as an empty listing, so the code needs no change: `doctor`, the banner and the per-pass error already name the remedy. What failed was that nobody read them for three months — see [ROADMAP.md](ROADMAP.md) Milestone 8, *Keep the instrument readable*. Rejected: treating this as settling #51 for every release; the laptop's mid-session lapse on 26 is still unexplained |
| 61 | A pass that throws goes through `PassReporter` like any other, and a watching agent backs off while passes keep failing (`RetryBackoff`: from the backstop interval, doubling, to a ten-minute ceiling) | The runner used to catch the error and print it on every trigger, before any outcome existed to compare — 253,880 copies of one denial in three months (#60). A failure is now reported when it starts, again if its cause changes, and closed by a timestamped line giving the streak's length and start, which is the fact that had to be reconstructed from file dates the one time it mattered. Failures are compared by domain, code and localized message, because a Cocoa error's description includes the underlying error's address and would make every repeat look new. Backoff and reporting are separate types: one decides whether to *try*, the other what to *say*, and both live in the library for #8's reason. A pass the user asks for by name — the initial pass, a one-shot `sync` — is never gated. The ceiling bounds how long a fixed cause goes unnoticed without a restart. Rejected: a periodic "still failing" reminder, since the onset line is timestamped and nothing follows it until recovery, so a reader can tell it is current; and leaving the retry rate alone once the log was quiet, since a process that knows it is failing should ask less often |
| 62 | The agent bounds its own log: past 5 MB it copies `StickiesSync.log` to `StickiesSync.log.1`, replacing any older copy, and truncates the original in place (`LogBound`) | `launchd` opens the log once, with `O_APPEND`, as the job's stdout and stderr, and those descriptors outlive any rename. Truncation keeps the file and so keeps the descriptor, and `O_APPEND` puts the next write at offset zero. A test holds that property directly, and it is what restored the real 131 MB log by hand on 2026-12-12. The bound applies only when the process's stdout is the same file as the agent's log, compared by device and inode, so a terminal run or a redirect the user chose is never truncated. It is checked before the banner, so a log an older agent left oversized is set aside on the first start, and after every pass that wrote something. If bounding fails it says so once and stops trying. Rejected: a `newsyslog.d` drop-in, which needs root and rotates by renaming, leaving the agent writing into the renamed file until it restarts; renaming from inside the agent, which fails the same way; and more than one previous generation, since a log that only speaks when something happens takes months to fill 5 MB |
| 63 | `Replica.reconcile` refuses a container that reads as wholly empty — no notes read and none present-but-unreadable — while the replica holds live notes (`ReconcileRefusal.containerReadAsEmpty`); a person confirms a real emptying once with `sync --confirm-large-change` or `scan --confirm-large-change` | #53 stopped one unreadable note being recorded as deleted; nothing stopped all of them. A read that *succeeds* and returns nothing would record every note as deleted, and the next publish would have every peer delete them. The refusal is a thrown error, so the agent reports it as a failed pass — once, with backoff and a recovery line (#61) — and nothing is recorded, applied or published. It sits in `reconcile` rather than `SyncService` because `scan` records deletions too, and the next `sync` publishes whatever was recorded. `--confirm-large-change` cannot be combined with `--watch`: an agent holding it would accept every future empty read, which is the case being refused. The cost falls on a user who deletes their last note, who now has to confirm it once. Rejected: treating a present, valid, empty `.SavedStickiesState` as proof of a deliberate emptying, since Stickies' own migration or a reset could write one and principle 3 says do not write when in doubt; accepting after a run of empty reads, since a container gated for good is exactly that run; and refusing only above a share of notes, which is the next Milestone 8 item and needs a threshold this guard does not |
| 64 | `Replica.reconcile` refuses a pass that would rewrite the text of, or delete, more than half the live notes it began with, and at least `largeChangeMinimum` (5) of them (`ReconcileRefusal.changeTooLarge`). The one confirmation, `--confirm-large-change`, answers this and #63 | A Time Machine restore of the container does not read as empty: it reads as an edit to every note, and publishing it puts older text over newer on every Mac. The share and the minimum were the user's call (2026-12-12): five keeps a person editing three of four notes from ever being stopped. The whole pass is computed and the transaction rolled back, so the refusal names every note at stake and records none of it. Only text counts, read through a `readingText` reader the caller supplies, because the engine cannot parse RTF without AppKit; Stickies re-saving a note it was handed changes bytes and not text (one note, 400 to 392 bytes, 2026-12-12), and a batch of those after a first pairing would otherwise look like a restore. With no reader any byte change counts, which refuses more and never less. Additions and reappearances do not count, since neither overwrites anything on another Mac; appearance changes do not either. One confirmation, not two: an emptied container is also more than half deleted, so separate flags could never be satisfied together, and #63's `--accept-empty` was renamed before it shipped. The cost is that a batch of real edits between passes — most notes edited while the agent was stopped — needs confirming once. Rejected: weighting by note size or age, which would need a model of what matters; and reading timestamps to tell a restore from an edit, which principle 4 rules out |
| 65 | Concurrent versions with byte-identical content merge their vectors and make no copy; if only their colour differs, the later side's colour is kept (`MergeDecision.resolveConcurrent`) | Nothing is lost by keeping one of two identical texts, and a copy of a note beside itself is noise the user has to clean up. Measured 2026-12-12: a Mac whose replica was deleted comes back as a new device, stamps every note as its own, and before this three notes became six on both Macs. Both Macs compare the same bytes and break a colour tie with the same `isLater`, so the rule is as deterministic as the rest of the merge. Content is compared by `NoteDigest.content` (package bytes), not by text: the engine cannot parse RTF, and identical text in different bytes still becomes a copy, which is the safe side |
| 66 | Every pass reads back this Mac's own last publication before `reconcile` stamps anything. A note the publication is ahead on is taken back into the replica where the container holds exactly what was published; where it does not and this Mac's own counter is involved, the replica forks to a new `DeviceID` (`Replica.fork(because: .behindItsPublication)`) and its old subtree is read like another Mac's. A publication that exists and cannot be read holds the publish for that pass | Supersedes the roadmap's sketch of an incarnation value plus a high-water mark stored outside the database: the sync folder already is that store, since a replica restore cannot reach it, and comparing per note needs no new field. Measured before the fix: a replica restored one version behind kept the next edit on this Mac only; two or more behind, its own older publication overwrote the edit; a whole-disk restore with the other Mac offline lost every version only this Mac had published, because `peerManifests` excludes this Mac and the next publish wrote over them. Catching up covers the common case (database restored, notes untouched) with no trace; where container and publication disagree, nothing can say which is newer — the container may have been restored with the replica, or edited since — so the replica stops extending a history it has partly forgotten and the ordinary merge decides: newer versions come back, a note changed on both sides keeps both. Caught-up versions are stamped with this Mac's clock, as every adopted version is; the record's own time travels as an XML plist date at whole-second precision, and found end to end, an older version recorded in the same second then outranked it and was republished under the newer vector. A publication sealed under another key (`vault rotate`) is simply replaced. No change to the shared folder's format, so an older build on another Mac keeps working. Rejected: recovering a deleted replica's old identifier by publishing a hardware fingerprint and searching for it — more machinery to save one stale subtree, and it turns a clean new device into the ambiguous catch-up case |
| 67 | A replica records a digest of the Mac's hardware UUID (`HostIdentity`, via `gethostuuid`); opened on a different Mac it forks before anything is stamped (`.openedOnAnotherMac`). Replicas from before this adopt the first Mac that opens them | Migration Assistant, a cloned disk, or a home folder restored onto new hardware copies `replica.sqlite3` with its `DeviceID`, and if the old Mac carries on, two Macs issue sequence numbers for one device — the failure vectors cannot survive, and #66's catch-up would make it worse by taking one Mac's publication as the other's memory. Digested because the replica is a file people attach to bug reports. Former identifiers are kept with their reason in `former_identities`: after a restore the old subtree is this Mac's own past and is not named as a peer, after a copy it is the original Mac, alive and syncing — which Milestone 10's `forget-device` needs to tell apart |
| 68 | Every read of the sync folder answers one of four things (`FolderRead`): data, absent, downloading, unreadable. A file whose contents a file provider has evicted is recognised by the `SF_DATALESS` flag, a download is requested (`startDownloadingUbiquitousItem`) without waiting, and the file reads as downloading. If this Mac's own publication is downloading or unreadable, the pass records, applies and publishes nothing; a peer's evicted manifest or record is reported and picked up by a later pass | Measured 2026-12-12 on macOS 27.2.1, iCloud Drive, Optimize Mac Storage on: an evicted file is a dataless file, listed under its own name and size, not an `.icloud` placeholder. From a shell started by an app, a read faulted it in (0.9 s for 1 KB). From a `launchd` job with the agent's plist it failed at once with `EDEADLK`, because the system default policy does not materialise dataless files and the plist does not set `MaterializeDatalessFiles` — so the agent, reading with `try?`, saw an evicted record as a note that never arrived and an evicted manifest as a Mac that did not exist. Asked for from a `launchd` job, the file was on disk within half a second — from a binary macOS had allowed to use iCloud Drive files. One it had not was refused at once with `NSFileReadNoPermissionError` (257), and listing the folder from it raised a consent prompt; the file then reads as unreadable with that reason, never as absent. The installed agent holds Full Disk Access (#60), which is expected to cover the request; not yet measured. Supersedes #66's "holds the publish": with only the publish held, an evicted own manifest read as unreadable on every pass under `launchd` and the agent would never have published again, and recording edits while the evidence is away could stamp numbers already spent. Waiting for the evidence never forks on it either: missing is not contrary. In watch mode the folder watcher is expected to start the next pass when a requested file lands; not yet measured, because the watch-mode check ran a fresh build macOS had not allowed. Rejected: `URLUbiquitousItemDownloadingStatusKey`, measured stale (it still said not downloaded after the contents had arrived); letting reads fault files in, through `MaterializeDatalessFiles` or `setiopolicy_np`, which blocks a pass on the network one file at a time, needs every installed agent's plist rewritten, and fails the same way offline |
| 69 | One process at a time changes a Mac's notes or its sync database: `WriterLock`, an advisory `flock(2)` on `~/Library/Application Support/StickiesSync/writer.lock`. A sync pass takes it inside `SyncService.syncOnce`, dry runs included, and `scan`, `import`, `restore` and each of `watch`'s scans take it in the CLI. A waiter waits up to 30 s, then refuses, naming the holder's command and pid, which the holder writes into the file on acquiring and clears on release. The agent's refusal is a failed pass, reported once (#61) | Every guard `ApplyCoordinator` has works within one process, so a hand-run `import` and the agent could both quit Stickies and write, and a scan could read a container another process was halfway through writing and record it as an edit; stopping the agent first was a procedure, not a guard. `flock` is released by the kernel however the holder ends, so there is no stale lock to clear; 30 s covers a pass's ten-second quit wait and relaunch, and a hung holder is named rather than waited on for ever. Held per pass, never for a `watch`'s lifetime, so a hand-run command waits seconds, not until the agent stops. Rejected: `O_EXCL` pidfiles, which go stale when a process is killed and need a liveness check that races; making the agent the only writer, which would route every hand-run command through it; taking the lock inside `ApplyCoordinator`, which would leave the read and reconcile before an apply unguarded. Read-only commands — `list`, `export`, `history`, `doctor` — do not take it: a report read mid-write is wrong for a moment, never written back |
| 70 | Every apply writes `apply-in-progress.plist` in Application Support before quitting Stickies — who began it, whether it quit Stickies, and a digest of each package it is writing and each note it is removing — adds the backup's name once taken, and removes it after relaunching, on every path that ends in-process. The next holder of the `WriterLock` (#69) deals with a record it finds before reading the container. Stickies not running and every difference from the backup one the apply was making: the backup is restored, Stickies reopened if that apply quit it, and the pass applies the same notes again. Stickies running, or a note changed some other way: the container is left and the backup named. A dry run only reports. Either way the record is said once and removed; a pass that then fails carries the sentence in its error (`InterruptedThenFailed`), since nothing else will say it | The rollback in `ApplyCoordinator` lives in the process, so a SIGKILL, crash, log-out or power cut between quit and relaunch left a container written partway, an unrestored backup and Stickies quit by nobody on record. Measured in a two-Mac test: eight peer edits interrupted after six packages read on the next pass as six edits made here, which #64 refuses as too large, so sync stops until someone confirms a change they never made. Restoring is safe because every caller integrates into the replica only after `apply` returns, so the replica has taken nothing from the dead apply and the backup is exactly the container it believes in, plus edits Stickies flushed on quitting, which the next reconcile records. Restoring under a running Stickies is not, since it may hold edits made since, and it rewrites the container from memory anyway. A separate file rather than the lock file itself: the lock file is emptied on release, and this must outlive its writer. Rejected: rolling forward from the record, which would need the packages themselves; restoring unconditionally, which can lose an edit made after a relaunch by hand |
| 71 | Syncing is asserted, not inferred from a quiet log. Every non-dry pass writes `last-pass.plist` in Application Support — the last completed pass, its warnings, the last attempt, and the failing streak if any — rewritten only when that changes or once a minute. Every completed pass then writes a sealed `heartbeat.plist` beside its manifest, holding the hour of the pass. `doctor` judges both (`SyncHealth`): passes failing, or none tried for 15 minutes with an agent installed, is a failure (unless the Mac woke within that time); a peer whose heartbeat is over a day old, or that has none, is a warning; nothing about a peer is a failure | The mini's agent failed every pass from 2026-09-14 to 2026-12-12 and nothing said so anywhere a person looks; once #61 made the log quiet, a quiet log meant nothing either way. The manifest cannot carry the time: #49 keeps it byte-identical while nothing changes, and an idle, healthy Mac would look exactly like a dead one by its manifest's age. A separate file keeps the manifest stable, and sealing is deterministic (#56), so rounding to the hour makes it byte-identical within the hour: one upload an hour per Mac, and one wake-up for each other Mac. Sealed and bound to its Mac like everything else, so it cannot be moved into another subtree to vouch for it. 15 minutes clears the ten-minute ceiling of a failing agent's backoff. A peer is never a failure: a laptop switched off for a weekend is not broken, and only it knows whether it is. Rejected: the manifest file's modification time, which an idle Mac never moves and a file provider may not carry; a timestamp in the manifest, which undoes #49 |
| 72 | A note's retained versions are ordered by when they were recorded here — SQLite `rowid` — not by `recorded_at`, for history, pruning, and the content a Mac publishes | Found by the first clock-skew test (task 10): with a Mac's clock stepped back three days, its new edit sorted below the version it replaced, so it published the old text under the new version vector and the edit was lost on both Macs, the conflict copy holding the text from before either edit. Any backward step does it — an NTP correction, a hand-set clock — and it is the same class of bug as the catch-up timestamp in #66, found the same way. A new row's rowid is one above the largest in the table and pruning removes only the oldest, so rowid order is recording order. `recorded_at` is kept for display. Rejected: looking the current content up by the note's (origin, sequence), which has no row to find after a merge that only advances the vector |
| 73 | An apply re-checks that Stickies is still closed after taking its backup and again after writing; if it has been opened, nothing is left written (the backup is put back if the write had begun), Stickies is not relaunched, and the refusal says the next pass tries again. A write that fails without changing anything is not "restored" | Stickies opened by hand between the quit and the write reads the container as it was and saves that back later, after which the next reconcile takes the old text for a fresh edit here and sends it everywhere — the hazard the spec's write-path paragraph is about, until now covered by nothing between the quit and the relaunch. A read-only container used to end in `rollbackFailed`, "the container may be inconsistent", when nothing had been touched: the restore removes the directory first, and that failed too. Comparing the container with the backup byte for byte first tells the two apart |
| 74 | `restore --all` puts every note back as this Mac last synced it, in one apply: live notes where the container differs from the replica, removal of notes the replica holds as deleted, and nothing for a note the replica has never seen or could not read. The large-change refusal names it as the remedy for a restored or replaced container | Found while writing the recovery section (#59): the refusal used to say to put notes back with `restore <id>`, one at a time. The guard refuses only while more than half the notes are at stake, so once the notes not yet put back were a minority, the next pass — the agent's, or `restore`'s own — recorded their older text as fresh edits and sent it to every Mac. Measured in a two-Mac test, kept as `oneAtATimeIsTheTrap`. One apply under the writer lock leaves no pass in between. Lives in `StickiesSyncKit` (`LastSynced`) because it joins the replica to the container. Rejected: a persisted "held change" that a later command undoes, which is more state to go stale for the same result |
| 75 | A Stickies container that does not exist reads as no notes, so a Mac that has never opened Stickies syncs: it publishes, and an apply into it is refused with `stickiesNeverOpened` — a warning, before any quit or backup — until the person opens Stickies once. Absence is told by the listing's error (`fileReadNoSuchFile` or `ENOENT`), never by `fileExists`; a container that exists and cannot be listed still throws. `doctor` calls it a warning, and `agent install` installs with a note instead of refusing | Pairing a fresh Mac is ordinary since Milestone 5, and every pass on one failed with "The folder “Stickies” doesn’t exist". Reading absence as empty is safe here because the empty-container guard (#63) still refuses if this Mac had recorded notes before. The container is not created by hand: macOS makes it on the app's first launch, with metadata a hand-made directory would lack, and a guess at that is a write the project cannot vouch for (SPEC principle 6). Rejected: launching Stickies to make macOS create it, which opens an app on a Mac whose owner has never chosen to |
| 76 | A watching agent posts a macOS notification when passes have failed for an hour, and once more when one completes; nothing for warnings, nothing while a failure persists. Judged from `last-pass.plist` (`FailureAlert`), which gains `alertedAt`, so the hour runs from the streak's real start and "said once" outlives a restart. Posted with `osascript`'s `display notification`, the text passed as arguments. Not in a dry run | The open question #71 left: on 2026-12-12 the log had gone unread for three months, and `doctor` answers only when asked. Measured the same day under macOS 27 from a `launchd` job in the user's session: the notification appeared both times, with no permission prompt. An hour clears the ten-minute backoff ceiling (#61) several times, so a lock held through a long pass or a folder briefly absent never posts. "Failing" means what `doctor` means, so the two never disagree. A notice that cannot be posted is still marked as said and logged once, since retrying every pass would only repeat the failure into the log. Rejected: `UNUserNotificationCenter`, which needs an app bundle to hold the permission; a notification at install time to prove the channel, which the measurement made unnecessary; notifying on a quiet peer, deferred (TODO.md) because it needs a threshold a closed laptop does not trip |
| 77 | A conflict copy is coloured with Stickies' own Pink, all four colours of it — note, title strip (`SpineColor`), controls (`ControlColor`) and highlight — as Stickies wrote them on macOS 27 for a note set to Color → Pink. **Amends #39**, whose colour was (1, 0.6, 0.6) for the note alone | Found on 2026-12-12 on the mini: both conflict copies had no visible title strip and no close, zoom or collapse controls, even when active. #39 set only `StickyColor`; Stickies filled the three missing colours in as transparent black and saved them, so the controls were there but drawn invisibly. The values were read from the two copies after the user recoloured them in Stickies — a palette Stickies itself produced, not one derived here, for SPEC F14's reason. The cost: a copy is now the same colour as a note a person made Pink by hand, so the offset is what tells them apart. Both Macs must run the same version, or the two copies of one conflict differ in colour and conflict again — already the rule under README's "Update every Mac together". Copies made before this keep their invisible controls until recoloured in Stickies. Rejected: keeping the old note colour and deriving the other three, which invents colours no Mac has shown to work |
| 78 | An apply waits only while Stickies is *in use*: frontmost and the keyboard or mouse used within the last 120 s (`ApplyCoordinator.isInUse`). Frontmost on a Mac idle that long is written to; frontmost with the idle time unreadable still waits. Idle time is the I/O Registry's `HIDIdleTime` on `IOHIDSystem`. SPEC.md's "The blink never interrupts" was changed to say so, at the user's request | Found on 2026-12-12: the MacBook took nothing from the mini for as long as Stickies stayed the last app clicked there — its log held eight onsets of "nothing applied: Stickies is frontmost", and quitting Stickies let everything through. Frontmost was standing in for "typing", but an app stays frontmost on a Mac nobody touches, and looking at Stickies to see whether a note arrived is exactly what blocked it. Two minutes covers a pause mid-sentence; an apply then costs a blink while someone reads without touching anything, which is the trade accepted. `HIDIdleTime` needs no privacy grant and was measured readable from a `launchd` job under macOS 27 (98.4 s, matching the terminal). Asked through `StickiesProcessControlling` so tests never read the real Mac's input. Rejected: watching key events in Stickies, which needs Input Monitoring; waiting for Stickies to leave the front, which is the bug; a shorter window, which risks quitting under someone who stopped typing to think |

## Module Layout

```
Sources/
  StickiesFormat/         The on-disk format. No I/O of any kind.
    StickyID.swift           Note identity; package-filename conversion.
    StickiesDirectory.swift  Path arithmetic over a container root; entry classification.
    PlistValue.swift         Typed property-list value (#21).
    PlistValue+Canonical.swift  A deterministic byte encoding, for hashing.
    GeometryString.swift     Strict {{x, y}, {w, h}} and {w, h} parsing (#18).
    StickyWindowState.swift  One .SavedStickiesState entry: geometry, flags, palette (#14, #15).
    SavedStickiesState.swift The state document: parse, look up, serialize (#16).
    NotePackage.swift        An .rtfd package as its constituent bytes (#13).
    StickyNote.swift         Identity + package + window state.
    NoteArchive.swift        Versioned portable archive of whole notes (#17).
  StickiesStore/          This Mac: where the container is, and what state it is in.
    ContainerLocator.swift   Container, legacy database, and app-support paths from a home dir.
    StickiesApp.swift        Whether Stickies is running, and whether it is frontmost.
    ContainerProbe.swift     Reads observable facts into a ContainerReport.
    Diagnostics.swift        Judges a ContainerReport into pass/warn/fail diagnostics.
    StickiesReader.swift     Reads a container into a StickiesSnapshot.
    NoteText.swift           Plain text and title line from rich text (#22).
    StickiesProcessControl.swift  Run state, quit-and-wait, launch, idle time, behind a protocol.
    ContainerBackupStore.swift    Timestamped container copies; restore and prune (#25).
    ContainerWriter.swift    Installs packages and merges the state file (#25, #26).
    ApplyCoordinator.swift   Orders the quit, validate, back up, write, relaunch (#23);
                             settles an apply a dead process left (#70).
    ApplyJournal.swift       The on-disk record of an apply in flight (#70).
    ContainerWatcher.swift   FSEvents over the container subtree.
    WriterLock.swift         One process at a time changes this Mac's notes (#69).
  SyncEngine/             Replication. Knows nothing of Macs or containers (#29).
    Database.swift           Thin wrapper over the system SQLite (#30).
    Schema.swift             Numbered, append-only migrations (#35).
    NoteDigest.swift         Separate content and window-state digests (#31).
    VersionVector.swift      Per-note causality; ordering without clocks (#4).
    Replica.swift            Reconciles notes against belief; history, tombstones, integration.
    HostIdentity.swift       A stable, hashed identifier for the Mac a replica runs on (#67).
    SyncRecord.swift         One note version as it travels.
    DeviceManifest.swift     What a Mac claims to hold, without the content.
    SyncTransport.swift      The transport seam, carrying bytes, and FolderTransport (#6, #55).
    SealedChannel.swift      Notes in, sealed blobs out; the only route to a transport (#55).
    Vault.swift              The shared key, its subkeys, and deterministic sealing (#54, #56).
    VaultStore.swift         The key and this Mac's identity keypair, owner-only (#54).
    Pairing.swift            Codes, X25519 grants, and the folder's pairing area (#58).
    MergeDecision.swift      Deterministic resolution and conflict copies (#37-#40, #77).
  StickiesSyncKit/        Composition root: the only place store and engine meet (#41).
    SyncConfiguration.swift  Persisted sync-folder setting.
    SyncService.swift        One pass: read, reconcile, pull, apply, integrate, publish.
    PassReporter.swift       Which passes, warnings and failures are worth logging (#61).
    RetryBackoff.swift       Spacing out passes while they keep failing (#61).
    LogBound.swift           Keeps the agent's log under 5 MB, one generation back (#62).
    LastSynced.swift         What puts the container back as last synced (#74).
    PassRecord.swift         This Mac's last pass, kept for doctor (#71).
    SyncHealth.swift         Judges whether this Mac and each peer are syncing (#71).
    FailureAlert.swift       When a failing agent posts a notification, and posting it (#76).
  stickiesctl/            CLI. Presentation only — no logic worth testing lives here.
    StickiesCTL.swift        Command tree.
    CLISupport.swift         Shared --home option, table rendering, stderr reporting.
    DoctorCommand.swift      Text and JSON rendering of a ContainerReport and SyncHealth.
    ListCommand.swift        One row per note.
    ExportCommand.swift      Writes a NoteArchive.
    ImportCommand.swift      Applies a NoteArchive; --replace and --dry-run.
    ScanCommand.swift        One reconcile, printing what changed.
    WatchCommand.swift       The same, driven by the watcher, until interrupted.
    HistoryCommand.swift     Retained versions, deleted notes included.
    RestoreCommand.swift     Puts a retained version back through the apply path.
    SyncCommand.swift        One pass or a watching loop over the shared folder.
    VaultCommand.swift       status, init, reset.
    PairCommand.swift        request, list, approve, complete.
    AgentCommand.swift       Installs, removes, and reports on the launchd agent.
Tests/
  StickiesFormatTests/    Unit and golden-file tests; Fixtures/ holds real captured files.
  StickiesStoreTests/     Probe, reader, writer, and watcher tests against a synthetic home.
  SyncEngineTests/        Digest, vector, and replica tests against an in-memory database.
  StickiesSyncKitTests/   Two simulated Macs over one shared folder; convergence.
```

**Dependency rule:** `StickiesFormat` imports nothing but Foundation and
CoreGraphics. `StickiesStore` imports `StickiesFormat`, AppKit, and CoreServices.
`SyncEngine` imports `StickiesFormat`, SQLite3, and CryptoKit — **not**
`StickiesStore` (#29). `stickiesctl` imports all three plus `ArgumentParser`.
Nothing imports upward, and no library target imports `ArgumentParser`.

The store and the engine never meet except in the CLI, where
`ContainerOptions.reconcile` reads a snapshot from one and hands its notes to the
other. That join is four lines, and keeping it that small is what will let
Milestone 4's agent drive the same two halves from a transport.

`StickiesFormat` performs no filesystem access at all, which is why
`StickiesDirectory` takes a root `URL` rather than hiding behind a filesystem
protocol: tests hand it a fixture path and production hands it the real
container, and neither needs a test double.

The modules named in [ROADMAP.md](ROADMAP.md) — the sync engine, the transport,
the crypto layer, the menu-bar app — do not exist yet and have no placeholder
targets (#12).

## The Stickies data format

Established by inspecting Stickies 10.3 on macOS 26.6.1 — the application
binary's symbol and string tables, its `Info.plist`, its entitlements — and then
by observing a real container: launching Stickies, hand-writing a note package
and a state entry, and watching what the app did with them. None of it is
documented by Apple.

```
~/Library/Containers/com.apple.Stickies/Data/Library/Stickies/
  <UUID>.rtfd/
    TXT.rtf              the note's rich text
    <attachments>        images and files embedded in the note, flat, no subdirectories
  .SavedStickiesState    XML plist, an array of per-note dictionaries
```

A state entry as Stickies writes it, with every key and type observed on a real
Mac:

| Key | Type | Notes |
|-----|------|-------|
| `UUID` | String | Matches the package base name |
| `Frame` | String | `"{{8, 1110}, {300, 200}}"` — screen position and size |
| `ExpandedSize` | String | `"{300, 200}"` — size to restore when un-collapsed |
| `ExpandFrameY` | Number | Y coordinate to restore when un-collapsed |
| `Floating` | Boolean | Note floats above other windows |
| `Translucent` | Boolean | Per-note translucency |
| `SpellCheckingTypes` | Integer | `NSTextCheckingTypes` mask; observed `9191` |
| `ZOrder` | Integer | **Written only when the Mac has more than one note** |
| `StickyColor` | Dictionary | `{Red, Green, Blue, Alpha}` reals, 0…1 |
| `SpineColor`, `ControlColor`, `HighlightColor` | Dictionary | Shades Stickies derives from `StickyColor`, but stores |
| `MultiScreenFrame` | *unknown* | Referenced by the binary; never observed on this single-display Mac, so preserved unparsed (#14) |

Verified from the binary:

| Fact | Evidence in the binary |
|------|------------------------|
| One `.rtfd` package per note, named by UUID | `generateUniqueUUIDAtPath:`, literal UUID filenames |
| Legacy migrated notes may be named `%lu.rtfd` instead | the `%lu.rtfd` format string |
| Window state is keyed by that same identifier | `savedStateForUUID:`, `removeSavedStateForUUID:` |
| State keys are `Frame`, `MultiScreenFrame`, `ExpandedSize`, `ZOrder`, `SpellCheckingTypes` | string table; `setWindowFrame:expanded:expandFrameY:forUUID:`, `setWindowZOrder:forUUID:` |
| Notes are `NSDocument`s (`SNDocument`) that autosave in place | `Info.plist` `NSDocumentClass`; `autosavesInPlace`, `setAutosavingDelay:` |
| Per-note colour and translucency exist as note properties | `setSpineColor:stickyColor:`, `isTranslucent`, `colorFromDictionaryRepresentation:` |
| Stickies has no iCloud sync | links only Foundation, CoreFoundation, AppKit, Cocoa, CoreServices, QuartzCore, UniformTypeIdentifiers — no CloudKit, no networking |
| Stickies has no AppleScript dictionary | no scripting keys in `Info.plist`; only the required Apple Event suite, which is enough to send `quit` |
| Stickies is itself sandboxed | `com.apple.security.app-sandbox` in its entitlements |

The five questions Milestone 0 left open, and what measurement showed:

| Question | Answer |
|----------|--------|
| Internal layout of an `.rtfd` package | Flat: `TXT.rtf` plus attachment files, no subdirectories |
| Where per-note colour lives | **In `.SavedStickiesState`, not the RTF.** Colour, translucency, and geometry are all readable without parsing rich text at all |
| Exact state key spellings and types | The table above |
| Is the state file written live or only at quit? | **Live.** Creating a note wrote the file immediately while Stickies ran, and quitting afterwards changed nothing. The quit cycle is therefore needed for writes only — Milestone 3's watcher can read freely |
| Is Full Disk Access required? | **On macOS 27, yes** (#60). On 26 it varied between Macs (#51); the original "no" (#19) came from a process denied both `TCC.db` and `~/Library/Safari` that still read the container |

One measurement is still missing: whether a window *move or resize* is flushed
immediately or on a delay. Note creation was flushed at once, and the binary has
`setAutosavingDelay:`, so a short debounce is likely. It matters only for how
promptly Milestone 3 notices a dragged window, not for correctness.

Two things a hand-written note proved, both of which de-risk Milestone 2: Stickies
loaded a package and state entry it had not written, honouring the frame, colour,
floating and translucent flags exactly; and it left the rich text byte-identical,
having no reason to rewrite a document nobody edited.

## Health check pipeline

```
ContainerLocator      home directory      -> container, legacy DB, app-support paths
        |
ContainerProbe.run()  filesystem + AppKit -> ContainerReport   (facts; never throws)
        |
report.diagnostics()  interpretation      -> [Diagnostic]      (ok / warning / failure)
        |
DoctorCommand         presentation        -> text or JSON, exit 1 on failure
```

`ContainerProbe.run()` does not throw. An unreadable container is a fact doctor
exists to report, not an error that should abort the report — a Mac missing Full
Disk Access must still get the other seven diagnostics, one of which tells it
how to fix the first. Warnings never fail the run: an empty Stickies and a
frontmost Stickies are ordinary states.

The run-state observer is injected as a closure so tests never touch AppKit or
depend on what happens to be running on the machine. `StickiesApp.runState()`
returns `.notRunning` rather than failing when there is no window server, so a
Mac reached over SSH degrades to the same answer it would give with Stickies
quit.

## Reading a container

```
StickiesDirectory.classify()  listing        -> notes | state file | unrecognised
        |
SavedStickiesState(data:)     state file     -> [.note | .unreadable]  per entry (#16)
        |
StickiesReader.readPackage()  each .rtfd     -> NotePackage            bytes (#13)
        |
StickiesReader.read()         join by id     -> StickiesSnapshot
        |
ListCommand / ExportCommand   presentation   -> table, or a NoteArchive (#17)
```

`read()` throws only when the container listing or the state *file* cannot be
read at all — a failure the caller cannot work around. Everything else is
collected into the snapshot, in five separate fields, because each awkward case
means something different:

| Field | What it means |
|-------|---------------|
| `notes` | Read completely. Safe to replicate |
| `stateWithoutPackage` | Window state for a note that is not on disk. Stickies mid-write, or a stale entry |
| `unreadableNotes` | A package exists but did not validate. **Data we would silently drop** |
| `unreadableStateEntries` | An entry the format layer could not parse. Note syncs without position or colour |
| `unrecognizedEntries` | Something in the container that is neither a note nor the state file |

`isFullyUnderstood` is true only when the last three are all empty — the
precondition SPEC.md F14 requires before Milestone 2 writes anything anywhere.
`hasUnreadableData` is the narrower test the CLI fails a command on: an entry we
merely do not *recognise* is reported and tolerated, while a note we could not
*read* is not.

## The write path

Stickies reads its directory at launch and writes over it thereafter, from
memory, with no file-presenter behavior that would let it notice an external
edit. Anything written while it runs is lost at the next autosave, and a
concurrent write to `.SavedStickiesState` can corrupt state for every note at
once. `ApplyCoordinator` exists to make writing safe in spite of that.

```
request empty?          -> nothing at all: no quit, no backup
Stickies in use?        -> refuse. The user may be typing; nothing is touched (#78)
quit Stickies              (it autosaves on the way out — #23)
read + validate         -> refuse: relaunch first, leave the Mac as we found it
back up the container      (#25)
write packages, then the state file
  on failure            -> restore the backup, relaunch, report the rollback
relaunch                   only if we were the one who quit it
prune old backups          failure here is a warning, not a failed apply
```

The order is the design, and it is not the obvious one. Quitting comes *before*
reading and backing up, because Stickies flushes its notes as it quits: anything
read earlier is stale, and a backup taken earlier would restore a container
missing the user's last keystrokes (#23).

Three guards, each of which has a test:

| Guard | Behaviour |
|-------|-----------|
| In use | Refuses outright while Stickies is in front and the keyboard or mouse was used in the last two minutes, or in front with the idle time unreadable (#78) |
| Ownership | Relaunches only if the coordinator was the one that quit Stickies, so an app the user closed deliberately stays closed |
| Unreadable notes | Refuses when the request would overwrite or delete a note whose existing package could not be read (#24) |

Writes go through `ContainerWriter`, which stages each package in a scratch
directory outside the container and then `replaceItemAt`s it into place, so a note
is never observably half-written. The state file is merged rather than
regenerated: entries for notes the request does not touch keep their positions in
the array, and entries this version cannot parse are written back verbatim.

Rollback is a full restore from the backup taken moments earlier — replacing the
container directory rather than merging into it, so files a failed write created
are removed too. If the restore *also* fails, the error names the backup, because
at that point a person has to look.

## Fidelity of a write

Measured by importing into the real Stickies repeatedly and reading back what it
left on disk after loading and quitting.

Preserved exactly, every time: note text and rich formatting (byte-identical
package contents), attachments, all four colours, window size, floating, and
translucency.

**Window position and z-order are best-effort, and the trigger is now known.**
Milestone 2 recorded this as "seen once, not reproducible" — that was wrong, and
only looked random because a second Mac was not yet in play. Measured on
2026-08-18 across a 2560×1440 Mac and a 1512×982 one: opening Stickies on the
smaller display clamps notes whose frames lie outside it, and **rewrites some of
them to disk** — `{{8, 1110}}` became `{{8, 749}}` while `{{2000, 1000}}` was left
alone, and z-orders shifted. A partial, inconsistent rewrite rather than a uniform
clamp.

The consequence was not cosmetic. Those rewrites read as ordinary window-only
changes, so they replicated: the larger Mac adopted the smaller Mac's clamped
layout, and since the clamped frames fit the larger screen nothing bounced back.
The steady state was that every Mac's layout collapsed to the smallest display in
the set, re-triggered whenever a note was repositioned on a larger one — merely
opening Stickies on a laptop rearranged the desktop Mac's notes.

That is why geometry is now machine-local (#44). Stickies still rewrites frames
whenever it likes; the difference is that nothing downstream cares.

## The replica

`~/Library/Application Support/StickiesSync/replica.sqlite3`, in WAL mode with
foreign keys on. Disposable in the sense that deleting it loses sync history and
version history but never a note — the notes live in Stickies.

```sql
device             (singleton, device_id, name, host)      -- one row, ever
former_identities  (device_id PK, reason, retired_at)      -- #66, #67
notes              (sticky_id PK, content_hash, appearance_hash, geometry_hash,
                    is_deleted, updated_at, origin_device)
version_vectors    (sticky_id, device_id, seq)             -- PK (sticky_id, device_id)
note_versions      (sticky_id, device_id, seq, archive,
                    is_deletion, recorded_at)              -- PK (sticky_id, device_id, seq)
```

Key properties the schema encodes:

- **Content and appearance are hashed separately** (#31), which is what makes
  "this note only moved" expressible at all.
- **`device_id` changes only by forking** (#66, #67). A fork keeps every vector:
  the old identifier stays in them as one more foreign device, so what was
  published under it orders exactly as before, and it is recorded in
  `former_identities` with the reason. Regenerating it any other way would
  orphan the history.
- **Vectors and versions cascade from `notes`**, so a note cannot leave history
  or counters behind.
- **`archive` is NULL exactly for a deletion** (#36). Recovery walks back to the
  newest version that has one.
- **`updated_at` is informational.** Ordering between Macs comes from vectors,
  never from these timestamps (#4). They order the history *within* one Mac,
  which is why they are ISO 8601 strings that sort lexicographically.

## Detecting a change

```
ContainerWatcher       FSEvents on the subtree  -> "something changed" (coalesced)
        |
StickiesReader.read()  container                -> StickiesSnapshot
        |
Replica.reconcile()    snapshot.notes           -> [NoteChange], recorded atomically
        |
ScanCommand / WatchCommand                      -> one line per change
```

The watcher reports only *that* something changed, never what. Working out what
changed needs the whole container anyway, so per-file event details would be
effort spent on information the next stage discards.

`reconcile` classifies each note by comparing digests against the replica's
belief:

| Situation | Reported as |
|-----------|-------------|
| Not in the replica | `.added` |
| Digests both match | nothing — the scan is silent |
| Content digest differs | `.edited`, `contentChanged` |
| Only the state digest differs | `.edited`, `isWindowStateOnly` |
| In the replica, tombstoned, now on disk | `.reappeared` |
| In the replica, not on disk, not yet tombstoned | `.deleted` |

Every reported change bumps this Mac's counter in the note's vector and appends a
retained version, inside one transaction with the classification. Milestone 3
only ever increments the local counter, since every change it can see originated
here; merging a peer's vector is Milestone 4.

A tombstoned note stays tombstoned rather than being rediscovered on every later
scan — the deletion is reported exactly once.

## Syncing between Macs

Each Mac writes only its own subtree, so the service moving the files never has
to resolve anything (#6):

```
<sync folder>/devices/<device-id>/manifest.plist          sealed
<sync folder>/devices/<device-id>/heartbeat.plist         sealed; the hour of its last pass (#71)
<sync folder>/devices/<device-id>/records/<name>.rec      sealed
<sync folder>/pairing/<device-id>/request.plist           not sealed; carries no secret
<sync folder>/pairing/<device-id>/grants/<device-id>.plist   the vault key, wrapped
```

The manifest lists every note the Mac holds with its version vector but no
content, so a peer reads one small file and fetches only the records it is behind
on. Records are written before the manifest, so a peer reading mid-publish never
sees a manifest promising a record that has not landed.

`<name>` is `HMAC(name subkey, sticky id)`, so both Macs derive the same filename
without exchanging it and the folder does not list the user's note identifiers.

One pass of `SyncService.syncOnce`:

```
read the container      -> StickiesReader
reconcile               -> Replica: record what this Mac did since last time
for each peer manifest
  for each entry        -> compare vectors; fetch the record only if behind
                        -> MergeDecision.resolve  (pure; both Macs agree)
apply everything at once -> ApplyCoordinator: ONE quit/relaunch of Stickies
integrate               -> Replica: adopt peers' versions under THEIR identity
publish                 -> transport
```

Two orderings matter. Applying is a single batch, so ten notes arriving cause one
blink rather than ten — the coalescing SPEC.md promises. And integration happens
only *after* the container has taken the write, so a refused or failed apply
never leaves the replica claiming notes that were never written.

### Resolving one note

| Vectors | Outcome |
|---------|---------|
| Never seen | Adopt the peer's record as-is |
| Equal, or local descends remote | Nothing |
| Local is an ancestor | Adopt; the note takes the remote vector |
| Concurrent, one side a deletion | The edit wins, no copy (#40) |
| Concurrent, identical content | Merged vector, no copy; if only the colour differs, the later side's (#65) |
| Concurrent, both have content | Later writer keeps the identifier; the loser becomes a conflict copy (#37, #38, #39) |

Whatever is adopted keeps *this* Mac's window placement (#44, #46). Only a note
arriving for the first time takes the sender's frame, because there is nothing
local to preserve (#45).

### What makes an attribute machine-local

Not "is it about the window" — floating and translucency are about the window and
they sync. The test that actually separates them is:

1. **Is it derived from the display's dimensions?** A frame is; a colour is not.
2. **Does Stickies rewrite it without the user doing anything?** It rewrites
   out-of-bounds frames and renumbers z-order on its own. It has never been
   observed changing a colour, a float flag or a translucency flag by itself.

Geometry fails both and is therefore local. Float-on-top and translucency pass
both and therefore travel: toggling either propagates, which is predictable
precisely because nothing but the user ever changes them. The debatable case is a
note pinned above everything on a 27-inch display and merely in the way on a
laptop — real, but a preference rather than the silent drift geometry produced.

On any concurrent resolution the surviving note takes the *merged* vector. That
is what stops the two Macs from rediscovering the same conflict on every pass.

## Encryption

The sync folder is the untrusted part; the Mac is not (#54). Everything below
follows from that.

| Threat | Answer |
|--------|--------|
| Reading the folder | Records and manifests are sealed with AES-GCM under a key the transport never sees |
| Publishing a `devices/` subtree and being believed | The same seal is the authenticator — bytes not written under the key fail to open, are named, and are skipped |
| Moving a sealed file to another note or another Mac's subtree | The ciphertext is bound to (format, vault, publishing device, name) as associated data |
| Replaying an old record | Inert: version vectors only move forward, so an old vector is an ancestor and is ignored |
| Deleting files from the folder | Not addressed. Denial of service, and no encryption prevents it |
| Note count, sizes, and timing | Not addressed. Padding and decoy records are the seam, not this milestone |

One vault key per set of Macs, 256 bits, with HKDF subkeys per purpose — record,
manifest, name, nonce — so no two uses share key material. The key's first four
bytes of SHA-256 are published in the clear on every sealed file as the vault
identifier, so a Mac holding the wrong key says exactly that instead of reporting
corruption.

**Sealing is deterministic** (#56), and this is the part that is easy to get
wrong. The nonce is `HMAC(nonce subkey, context ‖ plaintext)` rather than random,
so an unchanged record seals to the same bytes and the transport's "skip an
identical rewrite" comparison still holds. With a random nonce the folder would
be rewritten in full on every pass.

**A note's record is never confused with its absence.** A record that fails to
open is a warning and a skip, not a deletion — the same rule as #53, arrived at
by the same reasoning.

### Pairing

The joining Mac publishes an X25519 public key and shows a twelve-character code
derived from it. The Mac that holds the vault refuses to grant unless that code
is typed back, then wraps the key to the public key it verified.

```
mac-b$ stickiesctl pair request           -> publishes a request, prints SJWG-TBRP-JCFF
mac-a$ stickiesctl pair list              -> shows the request and its code
mac-a$ stickiesctl pair approve mac-b --code SJWG-TBRP-JCFF
mac-b$ stickiesctl pair complete          -> unwraps, stores, and proves it can read
```

The code is the whole of it (#58): without it, anything that can write to the
folder substitutes its own public key and is handed the vault. Everything else in
the exchange is arithmetic an attacker can also do.

## Known limitations

- **`swift test` does not work on this Mac; `make test` does.** The Command Line
  Tools ship swift-testing but SwiftPM does not wire it up, and XCTest is absent
  altogether (#11). Anyone running the bare command sees `no such module
  'Testing'`. Installing Xcode fixes it and makes the Makefile's injected flags
  drop out on their own.
- **Only macOS 26.6.1 has been verified.** The package's deployment target is
  macOS 14 because nothing built so far needs anything newer, but that is a
  compile-time floor, not a statement about the format. No older release has
  been tested against. macOS 27.2.1 runs in the field without being verified:
  on 2026-12-12 `doctor` reported ok (no unrecognised entries, state and notes
  agreeing) and passes applied in both directions, but the goldens are still
  the ones captured on 26.6.1.
- **A TCC denial may be indistinguishable from an empty directory.** Denials
  normally surface as `NSFileReadNoPermission`, which the probe reports
  precisely. If a future macOS gates app containers and returns an empty listing
  instead, doctor would report "no notes" on a Mac that has plenty. macOS 27's
  new gating surfaced as `Operation not permitted` (#60), so this has still not
  been observed. If it happens, a sync or scan refuses rather than recording
  every note as deleted (#63); `doctor` would still say "no notes".
- **Whether the container needs a Full Disk Access grant depends on the
  release.** macOS 27 requires it (#60). On 26 two Macs disagreed and the
  difference is not explained (#51). Grant it and the question goes away; the
  code still claims neither answer.
- **The agent survives a reboot** — verified 2026-08-18 on the laptop. A cold
  `launchd` start at login, with no terminal and no granted process anywhere in
  the chain, logged `container: readable`, completed its initial pass and resolved
  its peer. The prediction that it would fail was wrong twice: first that it would
  not work at all, then that it only worked by inheriting from the process that
  bootstrapped it.
- **Container access was observed to lapse once, mid-session, unexplained.** On
  the laptop, reads began failing with `Operation not permitted` with nobody
  touching System Settings, and recovered when Full Disk Access was granted.
  Neither Mac can reconstruct the transition. The reboot result does not rule this
  out recurring — it only shows the agent starts correctly. If it does recur the
  agent keeps running and keeps failing, and the per-pass errors in
  `~/Library/Logs/StickiesSync.log` are the only thing that will say so. Silence
  in that log is not proof of syncing; the absence of errors is — which is why
  `doctor` now asserts it instead (#71), on demand. A second loss of
  access, on the mini, had a cause: the upgrade to macOS 27 on 2026-09-14 (#60).
  It went unnoticed until 2026-12-12 — exactly the consequence described here —
  while the agent logged the same error every thirty seconds. The laptop's
  mid-session lapse on 26 is still unexplained.
- **Doctor counts state entries without reading them.** It checks only that
  `.SavedStickiesState` parses as an array; the entries themselves are parsed by
  `StickiesReader`, so `list` and `export` will report a malformed entry that
  `doctor` calls healthy.
- **Only one attachment shape has been exercised.** Packages carrying real
  images, and notes above a few hundred bytes, have not been read from a
  Stickies-authored container — the test Mac has no such notes. Attachments are
  carried as opaque bytes, so the risk is in the assumption that the package
  stays flat, not in the copying.
- **`.DS_Store` inside a package is dropped, not replicated** (#20). Deliberate,
  but it does mean a package is not reproduced byte-for-byte in the pathological
  case where someone has browsed into it with Finder.
- **A note with no window state syncs without position or colour.** It is
  reported on stderr rather than failing the read, because the note's text is
  still worth replicating. Milestone 4 has to decide what position a note like
  that lands in on the receiving Mac.
- **Window position is not guaranteed across a write**, as described under
  "Fidelity of a write" above. Observed once, cause unknown, not reproducible.
- **`ApplyOutcome.written` counts everything requested, not everything that
  changed.** A note written identically to what was already on disk is still
  reported as written, because nothing yet compares the two. Milestone 3's
  content hashing is what makes "actually changed" answerable, and until then an
  import's summary overstates what it did.
- **An import applies the whole archive every time.** There is no batching or
  debouncing yet, so ten archives imported in a row quit and relaunch Stickies
  ten times. The coalescing SPEC.md promises belongs to the Milestone 4 agent,
  which is the first component with a queue to coalesce.
- **Backups are pruned by count, not by age or size** — the newest ten are kept.
  A Mac that syncs heavily therefore retains a shorter history than a quiet one.
  The same is true of retained note versions, at twenty per note.
- **A window move still costs a full retained version.** `isWindowStateOnly`
  distinguishes the change for a caller, but the version row stores the whole
  note either way, so a note dragged around repeatedly consumes its twenty
  versions on positions rather than edits. Storing state-only deltas would fix it
  and is not worth the complexity until something demonstrates the need.
- **An import does not update the replica; the next scan does.** `restore` and
  `sync` both reconcile themselves, but `import` does not, so a change applied by
  `import` is attributed to this Mac when the next scan notices it. Correct for a
  hand-run import, which really did originate here.
- **A sync pass reads and rewrites every record it publishes.** There is no
  incremental publish: a Mac with a thousand notes serializes a thousand records
  each pass, even though the transport skips writing the unchanged ones. Fine at
  the scale Stickies is used at, and the place to fix it is `localRecords`.
- **Encryption protects the transport, not the Mac.** The replica, the container
  backups and the vault key itself are all plaintext on disk, deliberately (#54):
  Stickies' own notes are plaintext two directories away, so encrypting the cache
  would protect nothing. Anyone with your logged-in user account has your notes.
- **The folder still gives away shape.** How many Macs, how many notes, how big
  each is, and when each changed are all visible to whoever holds the folder.
  Note identifiers, note contents, and the Macs' names are not. Padding and decoy
  records would close the rest and are not built.
- **A Mac that leaves keeps the key.** There is no revocation and no forward
  secrecy: a Mac that is paired can read anything published afterwards until
  `vault reset` and a re-pair of everything else. It also still holds every note
  it ever synced, in Stickies, in the clear.
- **Anything that can write to the folder can still delete from it.** Encryption
  makes a forged record unbelievable; it does nothing about an emptied directory.
  The notes survive because Stickies is where they live, and a peer republishes
  on its next pass.
- **Losing the vault key on every Mac makes the folder unreadable.** The notes
  are unaffected — they are in Stickies — but the folder's contents are lost, and
  `vault reset --force` plus re-pairing is the only way forward.
- **A peer that vanishes is never forgotten.** Its `devices/<id>/` subtree stays
  in the folder and its counters stay in every vector. Harmless but untidy, and
  there is no `forget-device` command.
- **Fetching an evicted file depends on a permission, and is measured on iCloud
  Drive only, online only.** On macOS 27 a program under `launchd` may ask iCloud
  for a file only if macOS has allowed it to use iCloud Drive files; otherwise
  the request is refused (257) and the file reads as unreadable, with the reason,
  until someone grants it. Full Disk Access counts: on 2026-12-12 the installed
  1.0.0-rc.1 binary, holding it and run under `launchd`, read an evicted file in
  an unpinned iCloud folder as downloading, asked for it without a refusal or a
  consent prompt, and had it within 5 seconds; a watching agent's next pass ran
  within 2 seconds of it landing and cleared the warning. A folder set to "Keep
  Downloaded" never reaches this path at all: iCloud brought an evicted file in
  the real, pinned sync folder back within 5 seconds, unasked. #68 was measured
  against iCloud Drive with a network. Another file provider that keeps
  dataless files (Dropbox, OneDrive) may refuse `startDownloadingUbiquitousItem`;
  the file then reads as unreadable, with the reason, and never as absent — but
  nothing fetches it, so its notes do not arrive until "Keep Downloaded" or a
  read from Finder brings it down. Offline, a requested download simply does not
  land, and the file stays reported as downloading; a Mac whose own publication
  is evicted while offline therefore syncs nothing until it is back online,
  which is the intended direction to fail in. Two reads still take `try?` and
  are not covered: the pairing files (`PairCommand`), which are seconds old when
  read, and the byte comparison before publishing over this Mac's own files,
  which treats an evicted one as different and rewrites it — one upload, then it
  is local again.
- **Convergence is verified between two simulated Macs and, since 2026-08-18,
  between two real ones** over iCloud Drive, in both directions and through a
  display-configuration change. Since 2026-12-12 the simulated pair also covers
  a Mac whose clock is days slow or steps back (which found #72), files arriving
  out of order between two separate copies of the folder, a publish that fails,
  and Stickies opened partway through an apply (#73); and faults are injected
  into the store — a full disk while backing up and while writing, a read-only
  container, and the `EINTR` behind #53. Still unexercised: Syncthing as the
  underlying transport at all, real file-provider timing rather than a test
  carrying files across, and the real `StickiesProcessControl` quitting and
  relaunching the real app, which no test can do without closing the
  developer's own notes. A full disk or a failure inside SQLite is not
  injected either; the replica's writes are transactional, which is the
  argument, not a test.
- **A note that stays unreadable keeps publishing its last good version.** Since
  an unreadable note is no longer treated as deleted (#53), a package that is
  permanently broken sits in the folder as whatever was last read successfully,
  and the only signal is one warning per pass in the log. That is the intended
  direction to fail in, but it does mean silence in the log is what tells you a
  note is healthy, not the note's presence in the folder.
- **Only a running agent whose passes fail posts a notification.** #76 covers
  passes that throw or complete without publishing. An agent that is not
  running — unloaded, failing before its first pass (a missing vault or sync
  folder), or in a crash loop — posts nothing, nor does a peer that has gone
  quiet; those are still silent until a person runs `doctor` on this Mac or a
  peer. The notification is shown once: under Focus or Do Not Disturb it waits
  in Notification Center, and if it is dismissed unread nothing repeats it. A
  clock stepped back during a streak delays it by the step. A peer's heartbeat
  is to the hour, so "within the last hour" is as fine as it gets, and a peer
  on a version before #71 has none at all and is reported as such until it is
  upgraded.
- **The writer lock is advisory, and binds only this tool.** #69 keeps
  `stickiesctl` processes from overlapping; nothing stops another program, or a
  person in Finder, from changing the container mid-pass, and Stickies itself is
  kept out by quitting it, as before. A different `--home` is a different lock,
  which is right for synthetic homes and means nothing for the real one. A
  holder that hangs blocks every other writer for as long as it lives; waiters
  give up after 30 s and name its pid.
- **`watch` holds one replica for its lifetime and reopens nothing.** If the
  database is deleted or replaced underneath a running watch, it keeps writing to
  the old file handle until restarted.
- **The FSEvents tests are the only timing-dependent tests in the suite.** They
  wait on a semaphore with a ten-second deadline rather than sleeping, but they
  do depend on a real system service delivering events.
- **A lost or restored replica is survived through the sync folder, and only
  that.** #66 compares the replica against this Mac's own publication, so it
  notices nothing if the folder was rolled back along with the database — iCloud
  Drive's server copy prevents that; a local or network folder restored from the
  same backup would not. `stickiesctl scan` does not read the folder, so a scan
  run on a restored replica stamps edits with numbers already spent; the next
  `sync` catches up over them, but the scan's versions stay in local history
  under those numbers. A deleted replica still comes back as a new device, with
  only the current version of each note (#65 keeps that from duplicating
  anything), and every fork leaves its old subtree in the folder, read on every
  pass until Milestone 10's `forget-device`. An edit made in the window after a
  restore is kept as a conflict copy even when it was written on top of the
  published text: from the container, the two cases look the same.
- **A wholesale container substitution is caught only by its size.** #64 refuses
  a pass that would rewrite or delete more than half the notes, at least five,
  and asks a person; it cannot tell a Time Machine restore from someone who
  really did edit most of their notes, so the second is asked too. A restore that
  touches fewer notes than that — one note, or two of ten — reconciles as an
  ordinary edit and puts older text over newer on every Mac.
- **An interrupted apply is settled only when the next writer runs, and rolled
  back only if Stickies stayed closed.** #70 finds the record on the next pass or
  writing command — within 30 s for the agent, which `launchd` restarts, but not
  until next login after a power cut. If Stickies has been opened in between, by
  a person or by macOS restoring windows at login, the partial container is left
  for sync to repair, which it does note by note but may first stop at #64's
  large-change refusal, now with a sentence in the log saying why. A launch and
  quit of Stickies in between whose only changes were to notes the apply was
  writing is not detected, and the restore loses them. The real
  `StickiesProcessControl` asks about the system's Stickies whatever `--home`
  says, so a synthetic home was checked end to end only on the "Stickies open"
  path; the rollback paths are covered by tests with a fake.
- **The agent's log keeps one previous generation, and loses a line only in
  theory.** The `launchd` job sends stdout and stderr to
  `~/Library/Logs/StickiesSync.log` (`AgentCommand.swift:81`). `PassReporter`
  states every warning and failed pass once (#61), and past 5 MB the agent copies
  the file to `StickiesSync.log.1` and truncates it (#62), so the two together
  hold at most about 10 MB. Anything older than the previous generation is gone.
  A line written between the copy and the truncation would be lost too; nothing
  writes then, since both happen between passes on the runner's one queue, but
  that is an argument about this process, not a lock. A `sync --watch` whose
  output is anywhere else is never bounded.
- **The vault key has no second copy anywhere.** It exists as a file on each
  paired Mac and nowhere else: there is no escrow, no printed recovery code, and
  no way to produce one. Losing it on every Mac loses the folder's contents, which
  is above; the nearer case is the Mac that held it dying, because `pair approve`
  has to run on a Mac that still has the key, so pairing cannot rebuild what no
  surviving Mac can read. `vault export`/`vault import` is Milestone 10.
- **Nothing records which macOS build the format was verified against.** The
  goldens were captured on macOS 26.6.1 and that number appears in this document
  and nowhere in the code. F14's refusals are all per-entry and per-key at read
  time; none of them notices that the platform underneath changed, so an OS update
  that moves the format is detected only if it happens to move it in a way a
  parser rejects. Milestone 15.
- **The suite is run by hand, on one Mac, and injects no faults.** 225 tests
  behind `make check`, invoked manually, on the Mac whose CLT-only toolchain the
  Makefile works around (#11); nothing runs them on a schedule, and the second Mac
  — the only other machine with a real container — runs them never. There is also
  no fault injection: `ENOSPC` while the container backup is taken, a read-only
  volume, and the `EINTR` that actually happened and produced #53 are all
  reachable through the `FileManager` seam `--home` already uses, and none is
  exercised.
- **Two Macs on different versions of StickiesSync is handled but undocumented.**
  `SyncRecord` and `DeviceManifest` both refuse a `FormatVersion` above their own
  and the refusal is reported by name, which is the correct behaviour and was
  watched working during the 0.6.0 migration. What is missing is the procedure:
  nothing tells the user to update every Mac together, or what the resulting
  "cannot open" lines mean while one is still behind, and the asymmetry is easy to
  misread — the older Mac is the one that goes quiet, not the one that was
  updated.
