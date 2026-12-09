# Fix log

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
