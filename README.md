# StickiesSync

Automatic synchronization for Apple's Stickies app. Stickies has no sync of its
own — a note written on one Mac exists only on that Mac — so StickiesSync runs
as a background agent that keeps notes consistent across several Macs owned by
the same person, over a transport the user chooses and controls rather than a
proprietary cloud. It models each sticky as an individual object with an
identity and a history, which is what makes per-note conflict resolution and
deleted-note recovery possible where a directory copy would only overwrite.

Built for its author's own Macs. See [SPEC.md](SPEC.md) for what it is meant to
do and [ARCHITECTURE.md](ARCHITECTURE.md) for how it is built.

## Features

Milestones 0 through 5 are complete: notes sync between Macs over a shared
folder, encrypted end to end, with version history, deleted-note recovery, and
visible conflict copies. That is the whole of the v1 scope. What is scheduled
next is not more features but the hardening that a 1.0.0 release should stand
on, and it is tracked in [ROADMAP.md](ROADMAP.md).

- **Health check** *(built)* — `stickiesctl doctor` locates the Stickies
  container, reports whether it can be read, counts note packages, checks that
  the window-state file parses, flags entries it cannot classify, notices a
  surviving pre-sandbox database, and reports whether Stickies is running and
  frontmost. It also says whether syncing is actually happening: when this Mac
  last completed a pass, whether passes are failing and since when, and when
  each other Mac last completed one.
- **Reading notes** *(built)* — `stickiesctl list` shows every note with its
  size, screen position, colour, z-order, floating and translucency flags, and
  first line of text. Anything in the container that could not be read is
  reported rather than skipped.
- **Portable export** *(built)* — `stickiesctl export` writes a versioned
  archive carrying each note's package bytes and window state verbatim, verified
  byte-identical to the container it came from.
- **Per-note change detection** *(built)* — `stickiesctl watch` reports each
  note that is added, edited, moved, or deleted as it happens, telling a text
  edit apart from a window move. A change to one sticky is one change, not a
  whole-directory diff.
- **Version history and deleted-note recovery** *(built)* — every change retains
  a version; `stickiesctl history` lists them and `restore` puts one back, a
  deleted note included.
- **Safe write-back** *(built)* — `stickiesctl import` quits Stickies, writes,
  and relaunches it, because Stickies overwrites its files from memory while
  running. It waits while you are using Stickies — in front, with the keyboard
  or mouse used in the last two minutes — never relaunches an app you
  closed yourself, copies the container to a backup first, and restores that
  backup if the write fails.
- **Fidelity** *(built)* — text, rich formatting, embedded attachments, all four
  colours, floating and translucency all survive a write, and all of them sync.
- **Each Mac keeps its own layout** *(built)* — window positions and z-order are
  deliberately *not* synced. A frame that fits a 27-inch display is off the edge
  of a laptop, and Stickies rewrites frames it does not like; replicating that
  made every Mac's layout collapse to the smallest screen. A note arriving
  somewhere new is placed where the sender had it, and is yours to move after
  that.
- **Cross-Mac sync** *(built)* — `stickiesctl sync --watch` exchanges notes
  through a shared folder. Each Mac writes only its own subtree of it, so iCloud
  Drive or Syncthing never has to resolve anything itself.
- **Batching** *(built)* — every incoming change is applied in one batch, so ten
  arriving notes cause one blink rather than ten.
- **Conflict copies** *(built)* — when the same note changed on two Macs, the
  later edit keeps the note and the other becomes a second, pink sticky, set
  slightly down and to the right. Both Macs derive the same copy independently.
- **Runs in the background** *(built)* — `stickiesctl agent install` sets up a
  `launchd` job that syncs at login. If its passes fail for an hour it posts a
  notification, and another when they recover.
- **End-to-end encryption** *(built)* — every record and manifest in the sync
  folder is sealed with a key shared by your Macs and by nothing else, so iCloud
  Drive carries ciphertext it cannot read. A subtree published by anything without
  that key is refused rather than applied. What is still visible to whoever holds
  the folder: how many Macs, how many notes, how big each one is, and when it
  changed.
- **Pairing** *(built)* — `stickiesctl pair` moves the key to another Mac, checked
  by a code you carry between the two screens. Without that check, anything able to
  write to the folder could ask for the key and be given it.
- **Choice of transport** — a shared directory today, which covers iCloud Drive,
  Syncthing, Dropbox, or an SMB mount without code changes; LAN peer-to-peer and
  object stores later.

## Tech stack

- **Language and build:** Swift 6, SwiftPM, deployment target macOS 14.
  `swift-argument-parser` is the only third-party dependency.
- **Format layer:** Foundation and CoreGraphics — RTFD packages held as bytes,
  window state as XML property lists.
- **System integration:** AppKit for application run state and rich-text
  reading.
- **Local state:** SQLite (the system library, no wrapper package) at
  `~/Library/Application Support/StickiesSync/replica.sqlite3`; SHA-256 digests
  via CryptoKit; FSEvents for change notification.
- **Encryption:** CryptoKit — AES-GCM with HKDF-derived subkeys for sealing,
  X25519 for pairing. The vault key lives in an owner-only file beside the
  replica.
- **Tests:** swift-testing, 225 tests, including golden-file tests against a real
  `.SavedStickiesState`, a byte-for-byte export→wipe→import round trip, and two
  simulated Macs converging over one sealed folder.

## Setup

Requires macOS and the Swift 6 toolchain (Command Line Tools are enough; full
Xcode is not needed until the optional menu-bar app).

```bash
git clone https://github.com/jasonli-git/stickies-sync.git
cd stickies-sync
make check
make doctor
```

Run `make test` rather than `swift test` — on a Mac with Command Line Tools and
no Xcode, SwiftPM does not wire up swift-testing on its own, and the Makefile
injects the missing toolchain paths. See limitation #11 in
[ARCHITECTURE.md](ARCHITECTURE.md).

`stickiesctl doctor` output on a Mac with no stickies yet:

```
StickiesSync doctor

  ✔  Stickies container             /Users/you/Library/Containers/com.apple.Stickies/Data/Library/Stickies/
  !  Note packages                  none — there are no stickies to sync yet
  ✔  Unrecognised entries           none
  ✔  Saved window state             parses as a plist array of 0 entry/entries
  ✔  State/notes agreement          0 note(s), 0 state entry/entries
  ✔  Legacy Stickies database       not present
  ✔  Stickies process               not running — reads and writes are both safe
  ✔  StickiesSync state directory   writable at /Users/you/Library/Application Support/StickiesSync/
  !  vault                          none; this Mac cannot sync until `vault init` or `pair request`

Result: warning
```

Once a Mac syncs, doctor adds a line for this Mac's syncing and one per other
Mac:

```
  ✔  syncing here                   last pass 1 min ago
  ✔  peer MacBook-Pro.local         completed a pass within the last hour
```

Passes that are failing, or none tried for 15 minutes while the agent is
installed, fail the run. Another Mac that has not completed a pass for a day is a
warning, never a failure: it may simply be asleep or switched off, and doctor on
that Mac says which.

Add `--json` for machine-readable output. Warnings do not fail the run; failures
exit non-zero.

Listing, exporting, and importing notes:

```bash
swift run stickiesctl list
swift run stickiesctl export -o notes.plist
swift run stickiesctl import notes.plist --dry-run
swift run stickiesctl import notes.plist
```

`export` writes an XML property list holding every note's package bytes and
window state unchanged. `import` writes such an archive back: it quits Stickies
first, since Stickies overwrites its files from memory while running, then
relaunches it — but never while Stickies is in front and the Mac has been used in
the last two minutes, because you may be typing in it. The container is copied to
`~/Library/Application Support/StickiesSync/Backups/` before every write and
restored if the write fails. Add `--replace` to delete notes the archive does not
contain, or `--dry-run` to see what would change.

There is no need to stop the agent before running a command by hand. Commands
that change your notes or the sync database take turns: if the agent is
mid-pass, the command says it is waiting and goes ahead when the pass ends,
usually within seconds. After 30 seconds it gives up, changes nothing, and names
the process it was waiting for.

If the agent or a command is killed, crashes or loses power while writing to
Stickies, the next run says so. If Stickies has stayed closed since, it puts your
notes back exactly as they were before that write, reopens Stickies, and syncs
again; otherwise it leaves them and names the backup in
`~/Library/Application Support/StickiesSync/Backups/` that holds the earlier
copy.

All three commands report anything in the container they could not read on
standard error, and exit non-zero when that would mean losing a note.

Tracking changes and recovering notes:

```bash
swift run stickiesctl scan
swift run stickiesctl watch
swift run stickiesctl history
swift run stickiesctl restore <sticky-id>
```

`scan` records what changed since the last scan; `watch` does the same
continuously as you type in Stickies, telling a text edit apart from a window
move. `history` lists the versions retained per note, deleted ones included, and
`restore` puts one back through the same safe apply path as `import`.

Syncing with another Mac:

```bash
swift run stickiesctl sync --folder ~/Library/Mobile\ Documents/com~apple~CloudDocs/StickiesSync
swift run stickiesctl vault init
swift run stickiesctl sync --watch
swift run stickiesctl agent install
swift run stickiesctl agent status
```

Point every Mac at the same shared folder — any directory another service keeps
in step, such as iCloud Drive or a Syncthing folder. The folder is remembered
after the first `--folder`. Each Mac writes only its own subtree, so the service
moving the files never has to resolve anything itself.

The agent logs to `~/Library/Logs/StickiesSync.log`, and only when something
happens: a change, a warning, or a failed pass, each said once when it starts and
once when it clears. Past 5 MB the log is copied to `StickiesSync.log.1`, which
replaces any older copy, and emptied, so at most two files' worth is kept.

Two kinds of change are held back rather than synced, because they look like a
container that was replaced rather than edited:

- **The container suddenly reads as empty** while notes were there before. That
  is far more often a permission or a macOS change than a user deleting
  everything; `stickiesctl doctor` says which.
- **One pass would change the text of, or delete, more than half your notes** —
  at least five. That is what a Time Machine restore of the container looks
  like, and syncing it would put older text over newer on every other Mac. A
  Stickies re-save that leaves the text alone does not count.

Nothing is recorded or synced, and the message names every note at stake. If the
change really was yours, confirm it once:

```bash
stickiesctl sync --confirm-large-change
```

The running agent never confirms on its own, so editing most of your notes while
it is stopped needs this once too.

If the sync database (`replica.sqlite3`) is deleted, restored from a backup, or
copied to another Mac, the next sync notices by comparing it against what this
Mac last published to the sync folder, and says so. A restored database whose
notes are untouched simply catches up. Otherwise this Mac carries on as a new
device and nothing is discarded: a note changed both before and after the
restore keeps both versions, one as a conflict copy.

If that folder is in iCloud Drive with Optimize Mac Storage on — the default —
iCloud may remove files' contents from this Mac to save space. The agent notices,
asks iCloud for them, says so in its log, and uses them on a later pass. Asking
needs the same Full Disk Access as reading Stickies; if macOS refuses, the log
says so rather than treating the files as gone. Choosing "Keep Downloaded" on the
folder in Finder avoids the delay altogether, and is still worth doing with any
other sync service, where this has not been tested.

Nothing syncs until the Mac has a vault key. Create one on your first Mac with
`vault init`; every other Mac gets it by pairing, which takes three commands and
your being at both machines:

```bash
# on the new Mac
swift run stickiesctl pair request              # prints a code, e.g. SJWG-TBRP-JCFF

# on a Mac that is already syncing
swift run stickiesctl pair list
swift run stickiesctl pair approve <mac> --code SJWG-TBRP-JCFF

# back on the new Mac
swift run stickiesctl pair complete
swift run stickiesctl vault status
```

Read the code off the new Mac's screen rather than out of the folder. That check
is what pairing rests on: anything able to write to the shared folder can publish
a request of its own, and `approve` refusing a code that does not match is what
stops it being handed your key.

`vault status` reports which vault this Mac holds and how many of each peer's
records it can actually open — worth running when syncing has gone quiet, since a
Mac with the wrong key looks exactly like a Mac with nothing to do.

The key exists only as a file on the Macs that hold it. There is no escrow and no
recovery code, and `pair approve` has to run on a Mac that still has the key — so
if the only Mac holding it dies, its replacement cannot be paired and the folder's
contents are unreadable. The notes themselves are unaffected; they live in
Stickies on every Mac that was syncing. Until `vault export` exists
([ROADMAP.md](ROADMAP.md), Milestone 10), keeping a second Mac paired *is* the
backup of the key.

**Update every Mac together.** A record or manifest written by a newer
StickiesSync is refused by an older one — by name, with the version in the
message — rather than guessed at. The asymmetry is easy to misread: the Mac that
goes quiet is the one that is *behind*, not the one you updated. Rebuild it and
restart its agent, since replacing the binary does not replace the running agent
— it keeps executing the old inode until the job is reloaded. Reinstalling does
both, with whatever `--executable` you installed it with:

```bash
make release && swift run stickiesctl agent install --executable .build/release/stickiesctl
```

Every command takes `--home <path>` to read a synthetic container instead of the
real one, which is how the test suite exercises them.

**Grant Full Disk Access to whatever runs `stickiesctl`** — the terminal you use
it from, and the binary itself if you install the background agent. macOS 27
requires it to read Stickies' container; on macOS 26 it varied between Macs (see
decisions #51 and #60 in [ARCHITECTURE.md](ARCHITECTURE.md)). Granting it removes
the question. `doctor` tells you if it is missing, and `agent install` refuses
rather than installing a daemon that would read nothing. An agent installed
before an OS upgrade is not re-checked: after one, check that the latest
`container:` line in `~/Library/Logs/StickiesSync.log` says `readable`.

StickiesSync cannot be sandboxed or shipped through the Mac App Store, because the
sandbox forbids reading another application's container regardless of TCC.

## When something goes wrong

Start with `stickiesctl doctor` on the Mac that looks wrong. It says whether this
Mac can read Stickies, whether its passes are succeeding, and when each other Mac
last completed one. Then find what you see below. Your notes live in Stickies on
every Mac that syncs, so none of these remedies has to rescue them from the sync
folder.

**A notification says notes have stopped syncing on this Mac.** The agent posts
one when its passes have failed for an hour, and one more when they succeed
again; it says nothing in between, so the first is worth acting on. Its text is
the reason the last pass gave. Continue with the next item.

**Notes stopped arriving, and doctor says this Mac is not syncing.** Run
`stickiesctl agent status`, then read the end of `~/Library/Logs/StickiesSync.log`,
which says why the last pass failed. The usual causes:

- *Full Disk Access is missing,* commonly after a macOS upgrade: the log's latest
  `container:` line does not say `readable`. Grant it again to the installed
  `stickiesctl` in System Settings → Privacy & Security.
- *The agent runs an old binary:* reinstall it with the command under **Update
  every Mac together** above.
- *A held-back change:* see the next item. The agent keeps holding it until you
  answer.

**The log or a command says a change was held back.** It names every note at
stake. Decide which of three things happened:

- *You really did delete or rewrite those notes.* Run
  `stickiesctl sync --confirm-large-change` once.
- *The container was restored from Time Machine, or replaced.* Put every note
  back as this Mac last synced it, in one step:

  ```bash
  stickiesctl restore --all --dry-run
  stickiesctl restore --all
  ```

  Do not restore the notes one at a time with `restore <sticky-id>`. A change is
  held back only while it touches more than half your notes, so once the ones
  not yet put back are fewer than half, the next pass sends their older text to
  every Mac as an edit. Notes made since the restore are left alone.
- *The container reads as empty.* That is a permission far more often than a
  deletion; `doctor` says which.

**A pink note appeared next to one of yours.** It is a conflict copy: the same
note was edited on two Macs before either synced, and both versions are kept.
The copy is marked by colour and a small offset, never by changing its text.
Keep the version you want, and delete the other on any Mac; the deletion syncs.
Many copies at once usually follow a sync database that was restored or copied,
which keeps both versions of every note changed on both sides of it rather than
choosing. A copy made before 1.0.0 has no visible title strip or close, zoom
and collapse controls; select it and choose Color → Pink in Stickies to bring
them back.

**Another Mac's notes do not arrive, but this Mac is syncing.** Run
`stickiesctl vault status`, which lists every other Mac and whether its records
open:

- *`CANNOT OPEN … sealed under vault …` or `… could not be opened`:* that Mac
  holds a different vault key. Pair it again, as under **Nothing syncs until the
  Mac has a vault key** above.
- *`CANNOT OPEN … newer than the supported version`:* this Mac's StickiesSync is
  behind. Update it.
- *`CANNOT READ`:* the file is there but this Mac cannot read it, which is
  usually a permission, such as Full Disk Access.
- *`not downloaded to this Mac yet`:* iCloud Drive has not fetched those files;
  the next passes use them once it has.

If every Mac's line looks fine, run `stickiesctl doctor` on the quiet Mac itself.

**A command says it is waiting for another process.** The agent is mid-pass, so
let it finish. If the command gives up after 30 seconds, it names the process. If
that process is hung, stop it, and the command can run.

**A pass says an earlier write to Stickies was interrupted.** If Stickies stayed
closed since, the pass already put your notes back and synced. Otherwise it
names a backup. Backups are full copies of the Stickies container in
`~/Library/Application Support/StickiesSync/Backups/`, one per write, named by
the UTC time it began, and the newest 10 are kept. Each note in one is an `.rtfd`
file that TextEdit opens, so you can copy text out by hand. For one note's
earlier text, `stickiesctl history <sticky-id>` and
`stickiesctl restore <sticky-id> --version <seq>` are simpler.

**Setting up a Mac again from nothing.** Follow **Setup** and the pairing steps
above, and approve it from a Mac that still syncs. Open Stickies on it once if it
never has been: until then it syncs but has nowhere to put notes, and says so.
The new Mac then takes in every note. Anything already in its Stickies is kept and synced too. Restoring the Mac
from a backup or with Migration Assistant also copies the sync database, and
the first pass notices and carries on as a new device, keeping both versions
wherever they differ.

**No Mac holds the vault key any more.** Nothing can read the sync folder, but
your notes are unaffected. On one Mac, run `stickiesctl vault reset --force`,
then pair every other Mac with it again.

## Status

v1.0.0-rc.1 — the v1 scope is complete, and so is Milestone 8, which closes the
ways this could lose a note or fail quietly. Notes sync between Macs, verified
between two real ones, and the sync folder holds nothing readable. Both real
Macs were seen exchanging notes sealed in both directions over iCloud Drive on
2026-08-19, on 0.6.1. The release candidate has run only in tests and against
synthetic homes; it becomes 1.0.0 once it has run unattended on both Macs. Progress is in [ROADMAP.md](ROADMAP.md); what shipped is in
[CHANGELOG.md](CHANGELOG.md).
