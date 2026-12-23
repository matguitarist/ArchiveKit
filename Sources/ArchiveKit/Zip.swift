import CryptoKit
import Foundation
import os
import ProcessKit

/// Zip files, safely. Entries are read from the zip's own directory, every one is checked before
/// anything is written (Zip Slip: absolute paths, "..", drive letters, symbolic links pointing out),
/// and unpacking and packing happen beside the target, moved into place only when whole.
/// Unpacking and packing use ditto, like the Finder, so names, permissions and macOS metadata survive.
public enum Zip {
    // MARK: Reading the directory

    /// Whether the file starts like a zip (PK\3\4, or PK\5\6 for an empty one).
    public static func isZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        return isZipHeader(head)
    }

    /// Every entry, from the zip's central directory (ZIP64 too). Reads only the directory.
    public static func entries(_ zip: URL) throws(ArchiveError) -> [Entry] {
        try readDirectory(mappedZip(zip)).entries
    }

    /// The names inside the zip, folders included ("Game/").
    public static func names(_ zip: URL) throws(ArchiveError) -> [String] {
        try entries(zip).map(\.name)
    }

    /// The total uncompressed size, to show before unpacking.
    public static func uncompressedSize(_ zip: URL) throws(ArchiveError) -> UInt64 {
        try totalSize(entries(zip))
    }

    /// The sizes added up; `.damaged` when a zip claims more than 2^64 bytes in all.
    static func totalSize(_ entries: [Entry]) throws(ArchiveError) -> UInt64 {
        var total: UInt64 = 0
        for entry in entries {
            let (sum, wrapped) = total.addingReportingOverflow(entry.size)
            guard !wrapped else { throw .damaged("sizes past 2^64") }
            total = sum
        }
        return total
    }

    /// The first entry that would land outside the folder it's unpacked into, or nil when all are safe:
    /// a bad name, a symbolic link pointing out, or an entry inside a symbolic link.
    public static func unsafeEntry(_ entries: [Entry]) -> String? {
        Safety.firstUnsafe(entries)
    }

    /// The same check on names alone (from another tool's listing): absolute, drive letter, or "..".
    public static func unsafeEntry(_ names: [String]) -> String? {
        names.first(where: Safety.isUnsafe)
    }

    /// The names at the top of the zip ("Saves", "config.ini"), macOS metadata left out.
    public static func topLevelNames(_ entries: [Entry]) -> [String] {
        var seen: [String] = []
        var names: Set<String> = []
        for entry in entries where !entry.isMacMetadata {
            if let first = Safety.parts(entry.name).first, names.insert(first).inserted { seen.append(first) }
        }
        return seen
    }

    // MARK: Unpacking

    /// Unpacks `zip` into `folder`. Every entry is checked first; then it unpacks into a hidden folder
    /// beside `folder` and moves it into place when whole, so a failure, a refusal or a cancel leaves
    /// nothing half-written. Returns `folder`.
    /// - Parameters:
    ///   - replacing: false throws `.exists` when `folder` is there; true swaps it out, and what was
    ///     there goes to `replaced` once the new one is in place.
    ///   - dropsQuarantine: true leaves the downloaded-file mark off what comes out (a game's executables).
    ///   - maxBytes, maxEntries: refuse a zip bigger than this, before anything is written. ditto writes what an
    ///     entry's data inflates to, whatever the zip declares, so with `maxBytes` every entry is first inflated
    ///     in memory and counted (one more pass over the zip, no disk used): one longer than its declared size is
    ///     `.damaged`. Without `maxBytes` nothing is counted, and a zip that lies about its sizes unpacks whole.
    ///   - cancel: stops it from code that has no task to cancel (a stop button's flag); it then throws
    ///     `CancellationError` and leaves nothing behind. Cancelling the task does the same.
    ///   - progress: called with `(completedBytes, totalBytes)` as entries unpack.
    @discardableResult
    public static func unpack(
        _ zip: URL, into folder: URL, replacing: Bool = false, replaced: Disposal = .trash,
        dropsQuarantine: Bool = false, maxBytes: UInt64? = nil, maxEntries: Int? = nil,
        cancel: Shell.CancelFlag? = nil, progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> URL {
        try await Work.run(cancel) { stop in
            try unpack(zip, folder, replacing, replaced, dropsQuarantine, maxBytes, maxEntries, stop, progress)
        }
    }

    /// `unpack` on the calling thread, for code that isn't async. Never on the main thread.
    @discardableResult
    public static func unpackSync(
        _ zip: URL, into folder: URL, replacing: Bool = false, replaced: Disposal = .trash,
        dropsQuarantine: Bool = false, maxBytes: UInt64? = nil, maxEntries: Int? = nil,
        cancel: Shell.CancelFlag? = nil, progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) throws -> URL {
        try unpack(zip, folder, replacing, replaced, dropsQuarantine, maxBytes, maxEntries, Work.Stop(cancel), progress)
    }

    private static func unpack(_ zip: URL, _ folder: URL, _ replacing: Bool, _ replaced: Disposal, _ dropsQuarantine: Bool,
                               _ maxBytes: UInt64?, _ maxEntries: Int?, _ stop: Work.Stop,
                               _ progress: (@Sendable (Int64, Int64?) -> Void)?) throws -> URL {
        // Map and read the directory once; verify local headers after the fast directory checks.
        let data = try mappedZip(zip)
        let (entries, directoryOffset) = try readDirectory(data)
        if let bad = unsafeEntry(entries) { throw ArchiveError.unsafeEntry(bad) }
        if let maxEntries, entries.count > maxEntries { throw ArchiveError.tooLarge }
        let declaredBytes = try totalSize(entries)
        if let maxBytes, declaredBytes > maxBytes { throw ArchiveError.tooLarge }
        // ditto may unpack from the local headers: they must say what the directory says.
        try verifyLocalHeaders(entries, directoryOffset: directoryOffset, in: data)
        // ditto writes what the data holds, whatever the zip declares: with a limit, every entry is inflated and
        // counted first (no disk used), and one longer than its declared size is refused.
        if maxBytes != nil {
            for entry in entries where !entry.isDirectory && !entry.isSymlink {
                try stream(entry, in: data, zip: zip, stop: stop, nil)
            }
        }
        if !replacing, Staging.exists(folder) { throw ArchiveError.exists(folder) }

        let totalBytes = Int64(min(declaredBytes, UInt64(Int64.max)))
        let reported = OSAllocatedUnfairLock(initialState: (completed: Int64(0), last: Int64(-1)))
        if let progress {
            reported.withLock { $0.last = 0 }
            progress(0, totalBytes)
        }

        let staging = try Staging.folder(beside: folder, purpose: "unpacking")
        do {
            var arguments = ["-x", "-k"]
            if progress != nil { arguments.append("-V") }
            if dropsQuarantine { arguments.append("--noqtn") }
            arguments += [zip.path, staging.path]
            var options = Shell.Options(stdout: .discard)
            if let progress {
                options.stdout = .capture
                options.stderr = .merged
                options.keepsLast = 64 << 10
                options.onLine = { line in
                    guard let space = line.firstIndex(of: " "),
                          line[space...].hasPrefix(" bytes for "),
                          let bytes = Int64(line[..<space]) else { return }
                    let next: Int64? = reported.withLock { state in
                        state.completed += bytes
                        let clamped = min(state.completed, totalBytes)
                        guard clamped > state.last else { return nil }
                        state.last = clamped
                        return clamped
                    }
                    if let next { progress(next, totalBytes) }
                }
            }
            let output = try Tool.run("/usr/bin/ditto", arguments, options, stop: stop)
            guard output.succeeded else { throw ArchiveError.toolFailed(failure(output)) }
            if let bad = Safety.escapingLink(in: staging) { throw ArchiveError.unsafeEntry(bad) }
            try Work.check(stop)
            try Staging.swap(staging, into: folder, replacing: replacing, dispose: replaced.callAsFunction)
            if let progress {
                let needsFinal = reported.withLock { state in
                    guard state.last < totalBytes else { return false }
                    state.last = totalBytes
                    return true
                }
                if needsFinal { progress(totalBytes, totalBytes) }
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return folder
    }

    /// The folder that holds an unpacked zip's content: its only folder when it holds one folder and
    /// nothing else (a zipped folder), else itself. Hidden files and __MACOSX don't count.
    public static func contentFolder(_ folder: URL) -> URL {
        let items = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "__MACOSX" }
        if items.count == 1, (try? items[0].resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { return items[0] }
        return folder
    }

    // MARK: Reading one entry

    /// One entry's bytes, read into memory. Throws `.tooLarge` past `limit` bytes, `.missingEntry` when
    /// there is no such file, `.damaged` when its bytes don't match its CRC.
    public static func read(_ entry: String, from zip: URL, limit: Int, cancel: Shell.CancelFlag? = nil) async throws -> Data {
        try await Work.run(cancel) { stop in try read(entry, zip, limit, stop) }
    }

    /// `read` on the calling thread (a game starting, a scan that isn't async).
    public static func readSync(_ entry: String, from zip: URL, limit: Int, cancel: Shell.CancelFlag? = nil) throws -> Data {
        try read(entry, zip, limit, Work.Stop(cancel))
    }

    private static func read(_ name: String, _ zip: URL, _ limit: Int, _ stop: Work.Stop) throws -> Data {
        let opened = try open(zip)
        return try opened.read(opened.file(named: name), limit, stop)
    }

    /// Hands one entry's bytes to `chunk`, 1 MB at most at a time, on the calling thread: a 4 GB disc image
    /// is never held in memory nor written anywhere. Checked against the entry's CRC at the end (`.damaged`), and
    /// never more than the size the zip declares: an entry whose data holds more is `.damaged` at that point.
    public static func stream(_ entry: String, from zip: URL, cancel: Shell.CancelFlag? = nil, chunk: (Data) throws -> Void) throws {
        try stream(open(zip).file(named: entry), in: zip, stop: Work.Stop(cancel), chunk)
    }

    /// One entry's hash, streamed: `Insecure.MD5.self`, `SHA256.self`… Lowercase hex.
    public static func hash<H: HashFunction>(_ entry: String, from zip: URL, using function: H.Type, cancel: Shell.CancelFlag? = nil) async throws -> String {
        try await Work.run(cancel) { stop in try hash(entry, zip, H.self, stop) }
    }

    /// `hash` on the calling thread.
    public static func hashSync<H: HashFunction>(_ entry: String, from zip: URL, using function: H.Type, cancel: Shell.CancelFlag? = nil) throws -> String {
        try hash(entry, zip, H.self, Work.Stop(cancel))
    }

    private static func hash<H: HashFunction>(_ name: String, _ zip: URL, _ function: H.Type, _ stop: Work.Stop) throws -> String {
        let opened = try open(zip)
        return try opened.hash(opened.file(named: name), H.self, stop)
    }

    /// Writes one entry to `file`, streaming: nothing is held in memory. A file there is replaced; a folder
    /// there is refused with `.exists`, never deleted.
    public static func extract(_ entry: String, from zip: URL, to file: URL, cancel: Shell.CancelFlag? = nil) async throws {
        try await Work.run(cancel) { stop in try extract([entry: file], zip, stop) }
    }

    /// `extract` on the calling thread.
    public static func extractSync(_ entry: String, from zip: URL, to file: URL, cancel: Shell.CancelFlag? = nil) throws {
        try extract([entry: file], zip, Work.Stop(cancel))
    }

    /// Writes several entries, each to its file (`["AM2R_11/data.win": work/data.win, …]`), reading the
    /// directory once. Nothing is replaced until every one is written whole.
    public static func extract(_ entries: [String: URL], from zip: URL, cancel: Shell.CancelFlag? = nil) async throws {
        try await Work.run(cancel) { stop in try extract(entries, zip, stop) }
    }

    /// The same on the calling thread.
    public static func extractSync(_ entries: [String: URL], from zip: URL, cancel: Shell.CancelFlag? = nil) throws {
        try extract(entries, zip, Work.Stop(cancel))
    }

    private static func extract(_ wanted: [String: URL], _ zip: URL, _ stop: Work.Stop) throws {
        let opened = try open(zip)
        let items = try wanted.sorted(by: { $0.key < $1.key }).map { (entry: try opened.file(named: $0.key), file: $0.value) }
        try opened.extract(items, stop)
    }

    /// Checks every entry's data against its CRC (unzip -t). Throws `.toolFailed` when one is damaged.
    public static func test(_ zip: URL, cancel: Shell.CancelFlag? = nil) async throws {
        try await Work.run(cancel) { stop in try test(zip, stop) }
    }

    /// `test` on the calling thread.
    public static func testSync(_ zip: URL, cancel: Shell.CancelFlag? = nil) throws {
        try test(zip, Work.Stop(cancel))
    }

    private static func test(_ zip: URL, _ stop: Work.Stop) throws {
        // -P "" keeps unzip from opening /dev/tty to prompt for a password on an encrypted zip.
        let output = try Tool.run("/usr/bin/unzip", ["-P", "", "-tqq", zip.path], stop: stop)
        guard output.succeeded else { throw ArchiveError.toolFailed(failure(output)) }
    }

    // MARK: Helpers

    /// unzip reads [ * ? \ in a name as a pattern, and a leading - as an option: escaped, the exact entry is read.
    static func unzipPattern(_ name: String) -> String {
        var pattern = ""
        for character in name {
            switch character {
            case "-" where pattern.isEmpty: pattern += "[-]"
            case "[": pattern += "[[]"
            case "*": pattern += "[*]"
            case "?": pattern += "[?]"
            case "\\": pattern += "\\\\"
            default: pattern.append(character)
            }
        }
        return pattern
    }

    /// What `.toolFailed` says, in the app's language: the tool's own last words (English, from the tool), inside a
    /// French sentence naming the tool when the app runs in French; its exit status when it said nothing.
    static func failure(_ output: Shell.Output, language: String = ArchiveError.appLanguage) -> String {
        let french = ArchiveError.isFrench(language)
        guard output.message.isEmpty else { return french ? "\(output.name) a échoué\u{00A0}: \(output.message)" : output.message }
        return french
            ? "\(output.name) a échoué (code de sortie \(output.status))."
            : "\(output.name) failed (exit status \(output.status))."
    }
}
