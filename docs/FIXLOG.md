# Fix log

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
