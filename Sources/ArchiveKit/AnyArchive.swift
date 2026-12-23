import CryptoKit
import Foundation
import os
import ProcessKit

/// Any archive macOS's tar (bsdtar, libarchive) reads: 7z, RAR (RAR4 and RAR5, not encrypted), tar with gzip,
/// bzip2, xz, zstd, lz4 or lzma, cpio, xar, ISO 9660 disc images, cab, LHA, and zip too. No third-party tool. Names are checked before anything is written, and unpacking happens beside
/// the target, moved into place when whole, then checked again for links pointing out.
/// Every call has a `Sync` twin for code that isn't async, and takes a `cancel` flag.
public enum AnyArchive {
    /// The extensions worth trying: zip goes through `Zip` for its macOS metadata. A double extension is
    /// matched by its last part ("game.tar.zst" by "zst"); `isArchive` does that for a URL.
    public static let extensions: Set<String> = [
        "7z", "rar", "tar", "tgz", "gz", "bz2", "tbz", "tbz2", "xz", "txz", "zip",
        "zst", "tzst", "lz4", "lzma", "tlz", "cpio", "xar", "iso", "cab", "lha", "lzh",
    ]

    /// Whether the file's extension is one of `extensions`, in any case ("Game.TAR.ZST").
    public static func isArchive(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    // MARK: Listing

    /// The names inside, as tar lists them (folders end with "/").
    public static func names(_ archive: URL, cancel: Shell.CancelFlag? = nil) async throws -> [String] {
        try await Work.run(cancel) { stop in try names(archive, stop) }
    }

    /// `names` on the calling thread.
    public static func namesSync(_ archive: URL, cancel: Shell.CancelFlag? = nil) throws -> [String] {
        try names(archive, Work.Stop(cancel))
    }

    private static func names(_ archive: URL, _ stop: Work.Stop) throws -> [String] {
        let output = try Tool.run("/usr/bin/tar", ["-tf", archive.path], stop: stop)
        guard output.succeeded else { throw ArchiveError.toolFailed(Zip.failure(output)) }
        return parseNames(output.stdout)
    }

    static func parseNames(_ stdout: Data) -> [String] {
        // Split strictly on LF (0x0A) so macOS "Icon\r" filenames aren't split or stripped.
        stdout.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) }.filter { !$0.isEmpty }
    }

    // MARK: Reading entries

    /// One entry's bytes, read into memory; `.tooLarge` past `limit` bytes.
    public static func read(_ entry: String, from archive: URL, limit: Int, cancel: Shell.CancelFlag? = nil) async throws -> Data {
        try await Work.run(cancel) { stop in try read(entry, archive, limit, stop) }
    }

    /// `read` on the calling thread.
    public static func readSync(_ entry: String, from archive: URL, limit: Int, cancel: Shell.CancelFlag? = nil) throws -> Data {
        try read(entry, archive, limit, Work.Stop(cancel))
    }

    /// The archive's own spelling of each name, from one listing: "é" can be one character or two (an ISO made
    /// on a Mac), and tar matches bytes. `.missingEntry` for the first that isn't there.
    private static func spellings(_ wanted: [String], _ archive: URL, _ stop: Work.Stop) throws -> [String] {
        let all = try names(archive, stop)
        return try wanted.map { name in
            guard let found = all.first(where: { $0 == name }) else { throw ArchiveError.missingEntry(name) }
            return found
        }
    }

    /// One entry's bytes to stdout (`options` says where), in one pass over the archive: a .tar.gz is
    /// decompressed once. -n keeps a folder's name from pulling in its files, -v has tar say what it wrote.
    /// Only when tar finds nothing is the archive listed, for the archive's own spelling of the name.
    /// tar's -v lines go to a file of their own, read back whole: ProcessKit bounds a captured stderr by
    /// `outputLimit` (keeping its end), which would cut "x name" off a read whose limit is shorter than the line.
    private static func extractOne(_ name: String, _ archive: URL, _ options: Shell.Options, _ stop: Work.Stop) throws -> Shell.Output {
        guard !name.hasSuffix("/") else { throw ArchiveError.missingEntry(name) }
        let said = FileManager.default.temporaryDirectory.appending(path: "ArchiveKit-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: said) }
        var options = options
        options.stderr = .file(said)
        options.readsBackStderr = true
        var spelling = name
        while true {
            let output = try Tool.run("/usr/bin/tar", ["-xvnOf", archive.path, "--", tarPattern(spelling)], options, stop: stop)
            if output.truncated { return output }
            if output.succeeded {
                // Only a folder of that name: no file came out.
                let written = output.stderr.split(separator: 0x0A)
                    .map { String(decoding: $0, as: UTF8.self) }
                    .filter { $0.hasPrefix("x ") }
                guard written.contains(where: { !$0.hasSuffix("/") }) else { throw ArchiveError.missingEntry(name) }
                return output
            }
            let stored = try spellings([name], archive, stop)[0]
            guard !stored.utf8.elementsEqual(spelling.utf8) else { throw ArchiveError.toolFailed(Zip.failure(output)) }
            spelling = stored
        }
    }

    private static func read(_ name: String, _ archive: URL, _ limit: Int, _ stop: Work.Stop) throws -> Data {
        guard limit >= 0 else { throw ArchiveError.tooLarge }
        let output = try extractOne(name, archive, Shell.Options(outputLimit: limit), stop)
        if output.truncated { throw ArchiveError.tooLarge }
        return output.stdout
    }

    /// Hands one entry's bytes to `chunk`, 1 MB at most at a time, on the calling thread, streaming straight
    /// from `tar -xOf` stdout with bounded buffering instead of staging multi-GB files to `/tmp`.
    public static func stream(_ entry: String, from archive: URL, cancel: Shell.CancelFlag? = nil, chunk: (Data) throws -> Void) throws {
        try stream(entry, archive, Work.Stop(cancel), chunk)
    }

    private static func stream(_ name: String, _ archive: URL, _ stop: Work.Stop, _ chunk: (Data) throws -> Void) throws {
        try Work.check(stop)
        guard !name.hasSuffix("/") else { throw ArchiveError.missingEntry(name) }
        let channel = ChunkChannel()
        let done = DispatchSemaphore(value: 0)
        var options = Shell.Options(stdout: .capture, keepsLast: 0)
        options.onChunk = { data in channel.push(data) }
        let streamOptions = options
        Thread.detachNewThread {
            do {
                _ = try extractOne(name, archive, streamOptions, stop)
                channel.finish(nil)
            } catch {
                channel.finish(error)
            }
            done.signal()
        }
        do {
            while let data = channel.pop() {
                try Work.check(stop)
                try chunk(data)
            }
        } catch {
            channel.cancelConsumer()
            stop.stopTool()
            done.wait()
            throw error
        }
        done.wait()
        if let error = channel.error { throw error }
    }

    /// One entry's hash (`Insecure.MD5.self`, `SHA256.self`…), lowercase hex.
    public static func hash<H: HashFunction>(_ entry: String, from archive: URL, using function: H.Type, cancel: Shell.CancelFlag? = nil) async throws -> String {
        try await Work.run(cancel) { stop in try hash(entry, archive, H.self, stop) }
    }

    /// `hash` on the calling thread.
    public static func hashSync<H: HashFunction>(_ entry: String, from archive: URL, using function: H.Type, cancel: Shell.CancelFlag? = nil) throws -> String {
        try hash(entry, archive, H.self, Work.Stop(cancel))
    }

    private static func hash<H: HashFunction>(_ entry: String, _ archive: URL, _ function: H.Type, _ stop: Work.Stop) throws -> String {
        var hasher = H()
        try stream(entry, archive, stop) { hasher.update(data: $0) }
        return Zip.hex(hasher.finalize())
    }

    /// Writes one entry to `file` with its permissions (an executable stays executable). A file there is replaced;
    /// a folder there is refused with `.exists`.
    public static func extract(_ entry: String, from archive: URL, to file: URL, cancel: Shell.CancelFlag? = nil) async throws {
        try await Work.run(cancel) { stop in try extract(entry, archive, file, stop) }
    }

    /// `extract` on the calling thread.
    public static func extractSync(_ entry: String, from archive: URL, to file: URL, cancel: Shell.CancelFlag? = nil) throws {
        try extract(entry, archive, file, Work.Stop(cancel))
    }

    /// Unpacked by tar into a hidden folder beside `file`, so it keeps its permissions (an executable stays one).
    private static func extract(_ name: String, _ archive: URL, _ file: URL, _ stop: Work.Stop) throws {
        try extract([name: file], archive, stop)
    }

    /// Writes several entries, each to its file (`["AM2R_11/data.win": …, "AM2R_11/AM2R.exe": …]`), in one
    /// pass over the archive: a solid 7z is decompressed once, not once per entry. Nothing is replaced
    /// until every one is written whole.
    public static func extract(_ entries: [String: URL], from archive: URL, cancel: Shell.CancelFlag? = nil) async throws {
        try await Work.run(cancel) { stop in try extract(entries, archive, stop) }
    }

    /// The same on the calling thread.
    public static func extractSync(_ entries: [String: URL], from archive: URL, cancel: Shell.CancelFlag? = nil) throws {
        try extract(entries, archive, Work.Stop(cancel))
    }

    private static func extract(_ wanted: [String: URL], _ archive: URL, _ stop: Work.Stop) throws {
        let sorted = wanted.sorted { $0.key < $1.key }
        guard let first = sorted.first else { return }
        if let bad = sorted.first(where: { Safety.isUnsafe($0.key) }) { throw ArchiveError.unsafeEntry(bad.key) }
        if let folder = sorted.first(where: { $0.key.hasSuffix("/") }) { throw ArchiveError.missingEntry(folder.key) }
        try Staging.refuseFolders(sorted.map(\.value))
        let staging = try Staging.folder(beside: first.value, purpose: "extracting")
        defer { try? FileManager.default.removeItem(at: staging) }
        // One pass; the archive is listed only when tar misses a name, for its own spelling.
        var spellings = sorted.map(\.key)
        while true {
            let output = try Tool.run("/usr/bin/tar", ["-xnf", archive.path, "-C", staging.path, "--"] + spellings.map(tarPattern),
                                      Shell.Options(stdout: .discard), stop: stop)
            if output.succeeded { break }
            let stored = try self.spellings(sorted.map(\.key), archive, stop)
            guard !zip(stored, spellings).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else {
                throw ArchiveError.toolFailed(Zip.failure(output))
            }
            spellings = stored
        }
        if let bad = Safety.escapingLink(in: staging) { throw ArchiveError.unsafeEntry(bad) }
        for (spelling, item) in zip(spellings, sorted) {
            let values = try? staging.appending(path: spelling).resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { throw ArchiveError.missingEntry(item.key) }
        }
        try Work.check(stop)
        let pairs = zip(spellings, sorted).map { (staging.appending(path: $0), $1.value) }
        try Staging.swap(pairs, beside: first.value, dispose: Disposal.delete.callAsFunction)
    }

    // MARK: Unpacking

    /// Unpacks `archive` into `folder`, like `Zip.unpack`: names checked first, a hidden folder beside
    /// `folder`, moved into place when whole. A symbolic link pointing out refuses the whole archive.
    /// `dropsQuarantine` leaves the downloaded-file mark off what comes out (tar copies it from the archive).
    @discardableResult
    public static func unpack(
        _ archive: URL, into folder: URL, replacing: Bool = false, replaced: Disposal = .trash,
        dropsQuarantine: Bool = false, cancel: Shell.CancelFlag? = nil,
        progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> URL {
        try await Work.run(cancel) { stop in try unpack(archive, folder, replacing, replaced, dropsQuarantine, stop, progress) }
    }

    /// `unpack` on the calling thread.
    @discardableResult
    public static func unpackSync(
        _ archive: URL, into folder: URL, replacing: Bool = false, replaced: Disposal = .trash,
        dropsQuarantine: Bool = false, cancel: Shell.CancelFlag? = nil,
        progress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) throws -> URL {
        try unpack(archive, folder, replacing, replaced, dropsQuarantine, Work.Stop(cancel), progress)
    }

    private static func unpack(_ archive: URL, _ folder: URL, _ replacing: Bool, _ replaced: Disposal, _ dropsQuarantine: Bool,
                               _ stop: Work.Stop, _ progress: (@Sendable (Int64, Int64?) -> Void)?) throws -> URL {
        let entryNames = try names(archive, stop)
        if let bad = Zip.unsafeEntry(entryNames) { throw ArchiveError.unsafeEntry(bad) }
        if !replacing, Staging.exists(folder) { throw ArchiveError.exists(folder) }
        let total = Int64(entryNames.count)
        let reported = OSAllocatedUnfairLock(initialState: (completed: Int64(0), last: Int64(-1)))
        if let progress {
            reported.withLock { $0.last = 0 }
            progress(0, total)
        }
        let staging = try Staging.folder(beside: folder, purpose: "unpacking")
        do {
            let arguments = [progress != nil ? "-xvf" : "-xf", archive.path, "-C", staging.path]
            var options = Shell.Options(stdout: .discard)
            if let progress {
                options.stdout = .capture
                options.stderr = .merged
                options.keepsLast = 64 << 10
                options.onLine = { line in
                    guard line.hasPrefix("x ") else { return }
                    let next: Int64? = reported.withLock { state in
                        state.completed += 1
                        let clamped = min(state.completed, total)
                        guard clamped > state.last else { return nil }
                        state.last = clamped
                        return clamped
                    }
                    if let next { progress(next, total) }
                }
            }
            // Without -P, bsdtar also refuses "..", absolute paths and writing through a link.
            let output = try Tool.run("/usr/bin/tar", arguments, options, stop: stop)
            guard output.succeeded else { throw ArchiveError.toolFailed(Zip.failure(output)) }
            if let bad = Safety.escapingLink(in: staging) { throw ArchiveError.unsafeEntry(bad) }
            if dropsQuarantine { Staging.dropQuarantine(in: staging) }
            try Work.check(stop)
            try Staging.swap(staging, into: folder, replacing: replacing, dispose: replaced.callAsFunction)
            if let progress {
                let needsFinal = reported.withLock { state in
                    guard state.last < total else { return false }
                    state.last = total
                    return true
                }
                if needsFinal { progress(total, total) }
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return folder
    }

    /// tar reads * ? [ ] \\ in a name as a pattern: escaped, the exact entry is read.
    static func tarPattern(_ name: String) -> String {
        var pattern = ""
        for character in name {
            if "*?[]\\".contains(character) { pattern.append("\\") }
            pattern.append(character)
        }
        return pattern
    }
}

/// Bounded producer-consumer queue connecting ProcessKit's `onChunk` thread to the calling thread.
private final class ChunkChannel: @unchecked Sendable {
    private let condition = NSCondition()
    private var queue: [Data] = []
    private var finished = false
    private var producerError: (any Error)?
    private var consumerCancelled = false
    private let maxBuffered = 16

    func push(_ data: Data) {
        guard !data.isEmpty else { return }
        condition.lock()
        while queue.count >= maxBuffered && !consumerCancelled {
            condition.wait()
        }
        if !consumerCancelled {
            queue.append(data)
            condition.signal()
        }
        condition.unlock()
    }

    func finish(_ error: (any Error)?) {
        condition.lock()
        producerError = error
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    func cancelConsumer() {
        condition.lock()
        consumerCancelled = true
        queue.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    func pop() -> Data? {
        condition.lock()
        while queue.isEmpty && !finished {
            condition.wait()
        }
        if !queue.isEmpty {
            let chunk = queue.removeFirst()
            condition.signal()
            condition.unlock()
            return chunk
        }
        condition.unlock()
        return nil
    }

    var error: (any Error)? {
        condition.lock()
        defer { condition.unlock() }
        return producerError
    }
}
