# ArchiveKit

How my Mac apps unpack, pack and back up archives: Zip Slip checks before anything is written, work in a hidden
folder beside the target moved into place when whole, dated zip backups. Shared by RenChan, Kamiro, Starseed,
AM2R Launcher Plus, SMLauncher Plus, Tadpole, Attic and Hangar, and the next ones. Built on ProcessKit. A change
here reaches every app at its next package update, so keep the API stable and additive.

Shared rules for how every project is laid out and named:
@~/.claude/project-layout.md

## Layout

- `Sources/ArchiveKit/` Foundation only, macOS only (ditto, unzip, tar through ProcessKit 0.2.3 or later):
  - `Zip.swift`: `isZip`, `open`, `entries`, `names`, `uncompressedSize`, `unsafeEntry`, `topLevelNames`, `unpack`,
    `contentFolder`, `read`, `stream`, `hash`, `extract` (one or several), `test`, `pack` (a folder, `files:`,
    `entries:`); each with a `Sync` twin and a `cancel` flag.
  - `ZipOpened.swift`: `Zip.Opened`, a zip whose directory was read once: read, hash, stream, extract by `Entry`.
    The calls by name go through it; work over many entries must too (never re-read the directory per entry).
  - `ZipStream.swift`: an entry's bytes straight from the zip (stored, deflated) with its CRC checked, never past
    its declared size; unzip for other methods, its output counted and stopped at that size.
  - `Work.swift`: one sync body per call, run on a thread of its own for the async call; `Work.Stop` (the caller's
    flag and the task's stop, no polling thread: tools start with ProcessKit's `Shell.start` so a task cancel stops
    them through their handle); `Tool.run` (ProcessKit's errors turned into `ArchiveError`, output to a file capped).
  - `ZipDirectory.swift`: the central directory reader (ZIP64, symbolic links and their targets, CP437 and
    Info-ZIP Unicode Path names), and `checkedEntries`: the local headers compared with it before ditto runs. Every
    offset and size from the file is compared without adding (no overflow).
  - `Safety.swift`: the Zip Slip rules, before and after unpacking.
  - `AnyArchive.swift`: 7z, RAR, tar (zstd, lz4, lzma too), cpio, xar, ISO, cab, LHA through bsdtar.
  - `CHD.swift`: MAME's CHD images: the v5 header read in Swift (bounded reads, never trusting an offset), and
    create, verify, extract through chdman (found with ProcessKit's `Shell.locate`). Systems, playlists and
    gamelists stay in the apps (Attic).
  - `BackupFolder.swift`, `UniqueName.swift`, `Staging.swift` (hidden folders beside the target, the swap,
    `Disposal`), `ArchiveError.swift` (sentences in English and French).
- `Tests/ArchiveKitTests/` Swift Testing. Zips are made in code (`ZipMaker` writes the malicious ones no tool
  would), with ditto, zip, tar and hdiutil; no fixture files. CHD tests use a fake chdman script and headers made
  in code; one live test runs the real chdman when it's installed.

## Rules

- Check every entry before writing anything; check the links again after unpacking. A refusal writes nothing.
- A size or name the archive declares is a claim: limit the bytes that come out, and check that the copy a tool reads
  (local headers) says what the checked copy (central directory) says.
- A file written to a target replaces only a file; a folder there is refused, never disposed of.
- Unpack, pack and restore beside the target, on the same disk, and move into place only when whole. On any error or
  cancel, remove the work folder.
- What a swap replaces goes to the caller's `Disposal` only after the new one is in place; never delete what the
  person owns without being asked.
- Everything is safe from any thread and does no I/O on the main thread by itself.
- Temp files in tests only under `FileManager.default.temporaryDirectory`. Tests use `.delete` or `.custom`,
  never the real Trash.
- Add a test for every change, and a malicious zip for every new rule. `swift build && swift test` pass with no
  warnings, then CI on macOS.
- Release: tag `x.y.z` and push the tag; apps use `from:`.

## Git

Commit after each working change, with a message that says what an app can now do.
