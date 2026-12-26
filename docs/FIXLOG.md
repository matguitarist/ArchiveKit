# Fix log

## 2026-12-26 A replaced archive or an old backup sometimes never reached the Trash

Symptom: with two moves to the Trash at the same moment, one could be refused: a replaced folder stayed hidden beside the
new one, a pruned backup stayed in its folder. Found from the same bug in PictureKit.
Cause: when two threads make a process's first moves to the Trash at the same moment, macOS refuses one of them
(`NSCocoaErrorDomain 512`), though the file is there. A lock in each kit isn't enough: a probe with two locks still lost
10 moves in 100 runs, one shared lock lost none.
Fix: `Disposal.moveToTrash` lets one move through at a time, locked on `FileManager.default`, as PictureKit 0.5.2 does.
Tests: `TrashTurnTests`.
Rule: Kits that don't know each other share a turn through an object of the system's, never a lock of their own.

## 2026-12-21 Encrypted zip hung unzip on /dev/tty

Symptom: `Zip.readSync` and `Zip.testSync` on an encrypted zip hung indefinitely with `unzip` stopped by `SIGTTIN`
when run from a terminal session.
Cause: `/usr/bin/unzip` without `-P ""` opens `/dev/tty` to prompt for a password when an entry's encrypted flag is set.
Fix: Pass `"-P", ""` to `/usr/bin/unzip` in `Zip.streamWithUnzip` and `Zip.test`, so encrypted zips fail immediately
instead of prompting.
Rule: Never invoke an interactive CLI tool without disabling its password/TTY prompt.

## 2026-12-21 Symlink directory check and pack(files:) were case-sensitive on APFS

Symptom: A zip with symlink `dir -> sub` and entry `DIR/payload.txt` passed `Safety.firstUnsafe`; `Zip.pack(files:)`
with `a/Report.log` and `b/report.log` failed with `fileWriteFileExists` while staging on APFS.
Cause: `Safety.firstUnsafe` checked prefix links against a case-sensitive `Set` while `targets` already used
`Safety.key`; `Zip.topLevel` deduplicated file names with a case-sensitive dictionary key.
Fix: `Safety.firstUnsafe` checks `targets[key(path[0..<length])]`; `Zip.topLevel` tracks taken names with `Safety.key`.
Tests: `anEntryThroughASymlinkUnderDifferentCaseIsRefused`, `filesFromSeveralFoldersSideBySide`.
Rule: Any path deduplication or prefix lookup on macOS must compare with `Safety.key` (case- and composition-folded),
matching APFS.

## 2026-12-09 Reading an entry with a small limit said it wasn't there

Symptom: with ProcessKit 0.3.0, `AnyArchive.read("Mod/data [v2].pak", from:, limit: 10)` threw
`.missingEntry("Mod/data [v2].pak")` for a file that is in the archive (tar, cpio, xar, ISO, accented names too). The
same tests passed in the kit's own folder, whose `.swiftpm` mirror and ignored Package.resolved still pinned
ProcessKit 0.2.3; a fresh clone resolved 0.3.0.
Cause: `extractOne` learns that a file came out from tar's -v line "x name" on stderr. ProcessKit 0.3.0 bounds a
captured stderr by `outputLimit` too, keeping its end, so a limit shorter than that line left "v2].pak" and no "x ".
Fix: `AnyArchive.extractOne` sends tar's stderr to a temporary file with `readsBackStderr`, so the -v lines are read
whole whatever the limit. Test: `aLimitShorterThanTheNameStillReadsTheEntry`.
Rule: Don't read a tool's answer from a stream whose bound is set for another one: give it its own destination. And
test a kit against what a fresh clone resolves (`swift package update`), not only a pinned or mirrored dependency.

## 2026-12-09 A French app showed a tool's English error

Symptom: in French, a failed unpack showed "ditto: Couldn't read PKZip signature" alone; a missing tool showed
ProcessKit's "… isn't installed on this Mac."
Cause: `Zip.failure` passed the tool's own words through as the whole message, translated only the fallback, and
`Tool.run` let ProcessKit's `ShellError` (English only) escape.
Fix: `Zip.failure(_:language:)` wraps the words in French: "ditto a échoué : …". `Tool.run` turns `ShellError.notFound`
and `.couldNotStart` into `ArchiveError.missingTool`, and a timeout or failure into `.toolFailed`.
Rule: Text from another layer (a tool, another kit) is a quote: put it inside a sentence in the app's language, and
convert another kit's errors at the boundary.

## 2026-12-09 maxBytes let through a zip that lied about its sizes

Symptom: a zip declaring 1000 bytes for an entry whose deflated data holds 1 MB passed `Zip.unpack(…, maxBytes: 2000)`
and ditto wrote the whole 1 MB (exit 0). An entry read through unzip (deflate64, bzip2) was written to a temporary file
with no limit at all.
Cause: `maxBytes` summed the sizes the zip declares; ditto and unzip write what the data inflates to. Only the
Swift reader stopped at the declared size.
Fix: with `maxBytes`, `Zip.unpack` inflates and counts every entry before ditto (`Zip.stream` throws `.damaged` past
the declared size); `Tool.run(_:_:to:limit:stop:)` writes a tool's stdout to a file through a counted pipe and stops
the tool at the limit, used for unzip.
Rule: A size an archive declares is a claim: limit the bytes that actually come out, at the point they come out.

## 2026-12-09 A zip whose local headers disagree with its directory passed the checks

Symptom: zips that tell two stories unpacked without a refusal: a local header named "../../evil.txt" under a
directory record named "safe.txt"; a local entry the directory doesn't list; two records pointing at the same bytes;
an Info-ZIP Unicode Path saying "good.txt" over raw bytes saying "../../evil.txt".
Cause: `Zip.unsafeEntry` judged the names of the central directory (the Unicode Path one when there), while ditto
may unpack from the local headers and their raw names. Nothing compared the two.
Fix: `Zip.checkedEntries`, run by `Zip.unpack` before ditto: each local header's name bytes must equal its record's,
every reading of a name (raw, UTF-8, Unicode Path) must be safe and the Unicode Path must name the same entry, no
local header may sit outside the listed entries, and entries may not overlap. `.unsafeEntry` or `.damaged`.
Rule: When the checker and the tool can read different copies of the same fact, check that the copies agree before
trusting the one you checked.

## 2026-12-09 A game's executable came out of the zip not executable

Symptom: `Zip.extract("Game/run.sh", …)` and `AnyArchive.extract("Game/run.sh", …)` wrote `-rw-r--r--` for a file
stored as `-rwxr-xr-x`; launching it failed with "permission denied".
Cause: both wrote the entry's bytes to a new file (streamed, or tar -O to stdout), which gets the default mode; the
mode stored in the archive was never read.
Fix: `Zip.Entry.permissions` reads the Unix mode from the external attributes; `Zip.Opened.extract` sets it (the
rwx bits only, owner read and write always). `AnyArchive.extract` of one entry goes through tar -x into a folder
beside the target, as several entries do, so tar sets it.
Rule: Writing a file's bytes is not extracting it: carry its permissions over too, minus setuid, setgid and sticky.

## 2026-12-09 Extracting a file onto a folder deleted the folder

Symptom: `Zip.extract("data.win", from: zip, to: Saves)` with `Saves` an existing folder returned without error;
`Saves` and every save in it were gone, a file named `Saves` in their place. The same with `AnyArchive.extract`.
Cause: the written file was swapped in with `Disposal.delete`, which is right for an old copy of the same file but
removed whatever stood at the target, a whole folder included.
Fix: `Staging.refuseFolders` throws `.exists(folder)` before anything is written, in `Zip.Opened.extract` (so
`Zip.extract`) and both `AnyArchive.extract` calls.
Rule: Code that replaces a target without asking may only replace the kind of thing it writes: a file for a file.
Anything else at the target is the person's, and is refused, not disposed of.

## 2026-12-09 Reading a folder's name from a tarball returned its files glued together

Symptom: `AnyArchive.read("Mod/", from: mod.tar.gz, …)` returned 8 bytes, "pak" and "café" one after the other,
instead of `.missingEntry`; `extract` wrote them to one file.
Cause: tar treats a name as a prefix: "Mod/" matches the folder and everything under it, and -O writes them all to
stdout. The listing done first only checked that the name was there, and a folder is.
Fix: `AnyArchive.extractOne` runs `tar -xvnOf` (-n: no recursion) and needs a file in tar's -v report, else
`.missingEntry`; the several-entry `extract` uses -n too. The same change reads one entry in one pass: the archive
is listed only when tar misses the name, to find its own spelling.
Rule: When a tool matches names as patterns or prefixes, turn the matching off (-n, escaping) and check what the tool
says it wrote, not just that the name exists.

## 2026-12-09 A restore of several items that failed halfway

Symptom: `BackupFolder.restore(_:into:items:)` with two items, the second unmovable, left the first restored and
the second old: a mix of two save states.
Cause: each item was swapped on its own, one after the other, with nothing to undo the earlier ones.
Fix: `Staging.swap(_:beside:dispose:)` moves every old item aside, then every new one in, and puts everything back
when any move fails; the old ones are disposed of only after all succeed.
Rule: A change made of several moves is one change: move everything aside first, roll every step back on
failure, and dispose of nothing until the last move succeeded.

## 2026-12-09 A backup labelled "World 3" read back as "World"

Symptom: `Backup.label` returned "World" for "… - World 3.zip".
Cause: the same-second twin number was added after the label, so a label ending in a number and a twin couldn't be
told apart.
Fix: `BackupFolder.backUp` puts the twin number before " - " ("… 14.05.09 2 - World 3"); `label` returns the rest
as it is.
Rule: Never put a counter where free text can end the same way; put it in a part of the name you control.

## 2026-12-09 A link chain wrote outside the folder

Symptom: a zip with `d/x -> ..` and `y -> d/x/../..` passed `Zip.unsafeEntry` and unpacked; `y` pointed at the
grandparent of the folder.
Cause: each link target was checked alone, as text: "d/x/../.." reads as "." but the system follows `d/x` first, so
the two ".." climb from wherever `d/x` points. The check after unpacking used the same spelled-out reading.
Fix: `Safety.linkEscapes(_:target:links:)` follows the zip's other links (case and composition ignored, as APFS does,
loops refused); `Safety.escapingLink(in:)` resolves each unpacked link on disk with realpath (a dangling one as far as
the disk goes) and compares it with the folder's own realpath.
Rule: Never judge a path by its spelling when links can sit on the way: follow the links (or ask the disk with
realpath), then compare real paths.

## 2026-12-09 A crafted ZIP64 zip stopped the app

Symptom: opening a 54-byte zip whose ZIP64 locator points at offset 2^64 - 1 crashed with an arithmetic overflow
trap in `Zip.entries`.
Cause: offsets and sizes read from the file were added (`record + 56`, `directoryOffset + directorySize`,
`localHeader + 30`, the sum of every entry's size) before being compared, and Swift traps when a UInt64 sum wraps.
Fix: `Zip.readDirectory` compares by subtracting from the file's size and refuses a local header past the end;
`Zip.totalSize` adds with `addingReportingOverflow`; `Zip.stream` does too. All throw `.damaged`.
Rule: A number read from a file is hostile: compare it with what you know (`n <= count && count - n >= k`) or add
with overflow reporting; never `a + b` on values a file chose.
