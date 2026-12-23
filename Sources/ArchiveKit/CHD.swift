import Foundation
import os
import ProcessKit

/// MAME's CHD (Compressed Hunks of Data): one compressed, lossless file per disc or disk, read by MAME, RetroArch,
/// DuckStation, PCSX2, PPSSPP, Flycast… Not an archive: it holds one image, not files.
///
/// The header is read here, in Swift, without chdman. Making, checking and unpacking one goes through MAME's
/// `chdman` (Homebrew's `rom-tools`), with the kit's rules: the output is written into a hidden folder beside
/// the target and moved into place only when whole (and verified, for `create`); the source is never touched,
/// so deleting it is the caller's choice. Every call has a `Sync` twin and takes a `cancel` flag.
public enum CHD {
    /// What a CHD holds.
    public enum Kind: Sendable, Equatable {
        /// A CD (CHT2, CHTR or CHCD metadata): back to a .cue with its .bin.
        case cd
        /// A Dreamcast GD-ROM (CHGD): back to a .gdi with its tracks.
        case gdrom
        /// A DVD (PS2, PSP, Xbox): back to an .iso.
        case dvd
        /// A hard disk (GDDD): back to a raw .img.
        case hardDisk
        /// Raw data, a laserdisc, or metadata this reader doesn't know.
        case other
    }

    /// What a CHD file says about itself (version 5, what chdman has written since 2012).
    public struct Header: Sendable, Equatable {
        public let kind: Kind
        /// The image's size unpacked.
        public let logicalBytes: UInt64
        /// The codecs used, by their chdman names ("cdlz", "cdzl", "cdfl", "lzma", "zlib"…).
        public let codecs: [String]
        /// Tracks of a CD or GD-ROM; nil for other kinds.
        public let tracks: Int?
        /// SHA-1 of the data and metadata, as `chdman info` shows it ("SHA1").
        public let sha1: String
        /// SHA-1 of the data alone ("Data SHA1").
        public let dataSHA1: String
        /// Bytes per hunk, the unit chdman compresses (2048 for a PSP disc made for PPSSPP).
        public let hunkBytes: UInt32
        public let unitBytes: UInt32
        /// A delta CHD that needs its parent to be read.
        public let hasParent: Bool
    }

    // MARK: Reading the header

    /// The header of `url`, or nil when it isn't a CHD version 5 or its header doesn't add up. Reads the first
    /// 124 bytes and 16 bytes per metadata entry (1000 at most), only inside the file: a hostile header can't
    /// make it read far, loop or crash.
    public static func header(_ url: URL) -> Header? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil,
              let first = try? handle.read(upToCount: 124), first.count == 124 else { return nil }
        return parse(first, fileSize: size) { offset, count in
            guard (try? handle.seek(toOffset: offset)) != nil else { return nil }
            return try? handle.read(upToCount: count)
        }
    }

    /// `header` is the file's first 124 bytes; `read` gives `count` bytes at an offset.
    static func parse(_ header: Data, fileSize: UInt64, read: (UInt64, Int) -> Data?) -> Header? {
        let bytes = [UInt8](header)
        guard bytes.count >= 124, bytes[0..<8].elementsEqual("MComprHD".utf8),
              integer(bytes, 8, 4) == 124, integer(bytes, 12, 4) == 5 else { return nil }

        var codecs: [String] = []
        for index in 0..<4 {
            let code = bytes[(16 + index * 4)..<(20 + index * 4)]
            guard code.contains(where: { $0 != 0 }) else { continue }
            // chdman's codecs are four printable characters; anything else isn't a CHD it wrote.
            guard code.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
            codecs.append(String(decoding: code, as: UTF8.self))
        }
        let hunkBytes = UInt32(integer(bytes, 56, 4)), unitBytes = UInt32(integer(bytes, 60, 4))
        guard hunkBytes > 0, unitBytes > 0 else { return nil }

        // Metadata entries: a tag, flags and length, the next entry's offset, then the data. Each must sit
        // past the header and inside the file; a loop or out-of-bounds offset fails parsing.
        var tags: [String] = []
        var offset = integer(bytes, 48, 8)
        var seen = Set<UInt64>()
        while offset != 0, tags.count < 1000 {
            guard seen.insert(offset).inserted,
                  offset >= 124, offset < fileSize, fileSize - offset >= 16,
                  let entry = read(offset, 16).map([UInt8].init), entry.count == 16
            else { return nil }
            tags.append(String(decoding: entry[0..<4], as: UTF8.self))
            offset = integer(entry, 8, 8)
        }

        let kind: Kind
        if tags.contains("CHGD") {
            kind = .gdrom
        } else if tags.contains(where: { ["CHT2", "CHTR", "CHCD"].contains($0) }) {
            kind = .cd
        } else if tags.contains("DVD ") {
            kind = .dvd
        } else if tags.contains("GDDD") {
            kind = .hardDisk
        } else {
            kind = .other
        }
        let trackCount = tags.filter { ["CHT2", "CHTR", "CHGD"].contains($0) }.count
        return Header(kind: kind, logicalBytes: integer(bytes, 32, 8), codecs: codecs,
                      tracks: (kind == .cd || kind == .gdrom) && trackCount > 0 ? trackCount : nil,
                      sha1: Zip.hex(bytes[84..<104]), dataSHA1: Zip.hex(bytes[64..<84]), hunkBytes: hunkBytes, unitBytes: unitBytes,
                      hasParent: bytes[104..<124].contains { $0 != 0 })
    }

    /// A big-endian integer.
    private static func integer(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> UInt64 {
        bytes[offset..<(offset + count)].reduce(0) { $0 << 8 | UInt64($1) }
    }

    // MARK: Finding chdman

    /// Where `chdman` is: the app's PATH, then Homebrew's folders (`/opt/homebrew/bin`, `/usr/local/bin`), where
    /// `brew install rom-tools` puts it. Nil when it isn't installed.
    public static func findCHDMan(path: String? = nil) -> URL? {
        Shell.locate("chdman", path: path)
    }

    // MARK: Creating

    /// Makes `chd` from a disc or disk image, checks it with `chdman verify`, and only then moves it into place.
    /// `source` is left as it is.
    /// - Parameters:
    ///   - kind: what to make; nil picks by `source`'s extension: .cue, .gdi, .toc a CD (`createcd`), .iso a DVD
    ///     (`createdvd`), anything else a hard disk (`createhd`). A PlayStation or 3DO .iso is a CD: pass `.cd`.
    ///   - hunkBytes: chdman's hunk size, when not its own (2048 for PSP discs, which PPSSPP reads much faster).
    ///   - chdman: the tool; nil finds it (`.missingTool("chdman")` when it isn't there).
    ///   - replacing: false throws `.exists` when `chd` is there; true hands what was there to `replaced`.
    @discardableResult
    public static func create(from source: URL, to chd: URL, kind: Kind? = nil, hunkBytes: Int? = nil, chdman: URL? = nil,
                              replacing: Bool = false, replaced: Disposal = .delete, cancel: Shell.CancelFlag? = nil,
                              progress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws -> URL {
        try await Work.run(cancel) { stop in try create(source, chd, kind, hunkBytes, chdman, replacing, replaced, stop, progress) }
    }

    /// `create` on the calling thread. Never on the main thread: a disc takes minutes.
    @discardableResult
    public static func createSync(from source: URL, to chd: URL, kind: Kind? = nil, hunkBytes: Int? = nil, chdman: URL? = nil,
                                  replacing: Bool = false, replaced: Disposal = .delete, cancel: Shell.CancelFlag? = nil,
                                  progress: (@Sendable (Int64, Int64?) -> Void)? = nil) throws -> URL {
        try create(source, chd, kind, hunkBytes, chdman, replacing, replaced, Work.Stop(cancel), progress)
    }

    /// The kind a source file makes by its extension.
    public static func kind(forSource source: URL) -> Kind {
        switch source.pathExtension.lowercased() {
        case "cue", "toc": .cd
        case "gdi": .gdrom
        case "iso": .dvd
        default: .hardDisk
        }
    }

    private static func create(_ source: URL, _ chd: URL, _ kind: Kind?, _ hunkBytes: Int?, _ chdman: URL?, _ replacing: Bool,
                               _ replaced: Disposal, _ stop: Work.Stop, _ progress: (@Sendable (Int64, Int64?) -> Void)?) throws -> URL {
        let tool = try locate(chdman)
        guard FileManager.default.isReadableFile(atPath: source.path) else { throw ArchiveError.unreadable(source) }
        if !replacing, Staging.exists(chd) { throw ArchiveError.exists(chd) }
        let command = switch kind ?? self.kind(forSource: source) {
        case .cd, .gdrom: "createcd"
        case .dvd: "createdvd"
        case .hardDisk, .other: "createhd"
        }
        let tracker = progress.map { ProgressTracker($0) }
        tracker?.report(0)
        let staging = try Staging.folder(beside: chd, purpose: "chd")
        defer { try? FileManager.default.removeItem(at: staging) }
        let partial = staging.appending(path: chd.lastPathComponent)
        let hunk = hunkBytes.map { ["-hs", String($0)] } ?? []
        try run(tool, [command, "-i", source.path, "-o", partial.path] + hunk, stop: stop,
                progress: tracker?.stage(scale: 9, offset: 0))
        try run(tool, ["verify", "-i", partial.path], stop: stop,
                progress: tracker?.stage(scale: 1, offset: 900))
        try Work.check(stop)
        try Staging.swap(partial, into: chd, replacing: replacing, dispose: replaced.callAsFunction)
        tracker?.finish()
        return chd
    }

    // MARK: Verifying

    /// Checks every hunk of `chd` against its SHA-1 (`chdman verify`). Throws `.toolFailed` with chdman's words
    /// when it's damaged.
    public static func verify(_ chd: URL, chdman: URL? = nil, cancel: Shell.CancelFlag? = nil,
                              progress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws {
        try await Work.run(cancel) { stop in try verify(chd, chdman, stop, progress) }
    }

    /// `verify` on the calling thread.
    public static func verifySync(_ chd: URL, chdman: URL? = nil, cancel: Shell.CancelFlag? = nil,
                                  progress: (@Sendable (Int64, Int64?) -> Void)? = nil) throws {
        try verify(chd, chdman, Work.Stop(cancel), progress)
    }

    private static func verify(_ chd: URL, _ chdman: URL?, _ stop: Work.Stop, _ progress: (@Sendable (Int64, Int64?) -> Void)?) throws {
        let tool = try locate(chdman)
        guard FileManager.default.isReadableFile(atPath: chd.path) else { throw ArchiveError.unreadable(chd) }
        let tracker = progress.map { ProgressTracker($0) }
        tracker?.report(0)
        try run(tool, ["verify", "-i", chd.path], stop: stop,
                progress: tracker?.stage(scale: 10, offset: 0))
        tracker?.finish()
    }

    // MARK: Extracting

    /// The file a CHD turns back into, beside it: "Game.cue" for a CD, ".gdi" for a GD-ROM, ".iso" for a DVD,
    /// ".img" for a hard disk. Nil for other kinds.
    public static func extractedFile(for chd: URL, kind: Kind) -> URL? {
        let stem = chd.deletingPathExtension()
        switch kind {
        case .cd: return stem.appendingPathExtension("cue")
        case .gdrom: return stem.appendingPathExtension("gdi")
        case .dvd: return stem.appendingPathExtension("iso")
        case .hardDisk: return stem.appendingPathExtension("img")
        case .other: return nil
        }
    }

    /// Turns `chd` back into its original kind of files: a .cue with one .bin (`extractcd`), a .gdi with its
    /// tracks, an .iso (`extractdvd`) or a raw .img (`extracthd`). They're written into a hidden folder beside
    /// `output` and moved into place together when chdman has finished. `chd` is left as it is.
    /// - Parameters:
    ///   - output: the .cue, .gdi, .iso or .img to write; nil for `extractedFile(for:kind:)`, beside the CHD.
    ///   - replacing: false throws `.exists` when any file it writes is there; true hands those to `replaced`.
    /// - Returns: the files written, the .cue, .gdi, .iso or .img first. `.notACHD` when `chd` isn't one this
    ///   reads, or holds something chdman can't turn back into files.
    @discardableResult
    public static func extract(_ chd: URL, to output: URL? = nil, chdman: URL? = nil, replacing: Bool = false,
                               replaced: Disposal = .delete, cancel: Shell.CancelFlag? = nil,
                               progress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws -> [URL] {
        try await Work.run(cancel) { stop in try extract(chd, output, chdman, replacing, replaced, stop, progress) }
    }

    /// `extract` on the calling thread.
    @discardableResult
    public static func extractSync(_ chd: URL, to output: URL? = nil, chdman: URL? = nil, replacing: Bool = false,
                                   replaced: Disposal = .delete, cancel: Shell.CancelFlag? = nil,
                                   progress: (@Sendable (Int64, Int64?) -> Void)? = nil) throws -> [URL] {
        try extract(chd, output, chdman, replacing, replaced, Work.Stop(cancel), progress)
    }

    private static func extract(_ chd: URL, _ output: URL?, _ chdman: URL?, _ replacing: Bool, _ replaced: Disposal,
                                _ stop: Work.Stop, _ progress: (@Sendable (Int64, Int64?) -> Void)?) throws -> [URL] {
        let tool = try locate(chdman)
        guard FileManager.default.isReadableFile(atPath: chd.path) else { throw ArchiveError.unreadable(chd) }
        guard let header = header(chd), let main = output ?? extractedFile(for: chd, kind: header.kind) else { throw ArchiveError.notACHD }
        let command: String
        switch header.kind {
        case .cd, .gdrom: command = "extractcd"
        case .dvd: command = "extractdvd"
        case .hardDisk: command = "extracthd"
        case .other: throw ArchiveError.notACHD
        }
        if !replacing, Staging.exists(main) { throw ArchiveError.exists(main) }
        let tracker = progress.map { ProgressTracker($0) }
        tracker?.report(0)
        let folder = main.deletingLastPathComponent()
        let staging = try Staging.folder(beside: main, purpose: "extracting")
        defer { try? FileManager.default.removeItem(at: staging) }
        var arguments = [command, "-i", chd.path, "-o", main.lastPathComponent]
        // A CD becomes one .bin named after its .cue; a GD-ROM keeps one file per track, named by chdman.
        if header.kind == .cd { arguments += ["-ob", main.deletingPathExtension().appendingPathExtension("bin").lastPathComponent] }
        try run(tool, arguments, in: staging, stop: stop,
                progress: tracker?.stage(scale: 10, offset: 0))
        try Work.check(stop)

        let written = ((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted { ($0 == main.lastPathComponent ? 0 : 1, $0) < ($1 == main.lastPathComponent ? 0 : 1, $1) }
        guard written.first == main.lastPathComponent else {
            throw ArchiveError.toolFailed(ArchiveError.isFrench(ArchiveError.appLanguage)
                ? "chdman n’a pas écrit «\u{00A0}\(main.lastPathComponent)\u{00A0}»."
                : "chdman didn't write “\(main.lastPathComponent)”.")
        }
        let targets = written.map { folder.appending(path: $0) }
        if !replacing, let there = targets.first(where: { Staging.exists($0) }) { throw ArchiveError.exists(there) }
        try Staging.swap(zip(written.map { staging.appending(path: $0) }, targets).map { ($0, $1) }, beside: main,
                         replacing: replacing, dispose: replaced.callAsFunction)
        tracker?.finish()
        return targets
    }

    // MARK: Running chdman

    private static func locate(_ chdman: URL?) throws -> URL {
        if let chdman {
            guard FileManager.default.isExecutableFile(atPath: chdman.path) else { throw ArchiveError.missingTool("chdman") }
            return chdman
        }
        guard let found = findCHDMan() else { throw ArchiveError.missingTool("chdman") }
        return found
    }

    /// chdman with its progress (stdout) dropped and its last words (stderr) kept for the error.
    private static func run(_ tool: URL, _ arguments: [String], in folder: URL? = nil, stop: Work.Stop,
                            progress: (@Sendable (Double) -> Void)? = nil) throws {
        var options = Shell.Options(directory: folder, stdout: .discard, stderr: .capture)
        if let progress {
            options.stdout = .capture
            options.stderr = .merged
            options.keepsLast = 64 << 10
            options.onLine = { line in
                if let percent = parsePercent(line) { progress(percent) }
            }
        }
        let output = try Tool.run(tool.path, arguments, options, stop: stop)
        guard output.succeeded else { throw ArchiveError.toolFailed(Zip.failure(output)) }
    }

    private static func parsePercent(_ line: String) -> Double? {
        guard let marker = line.range(of: "% complete") else { return nil }
        var start = marker.lowerBound
        while start > line.startIndex {
            let prev = line.index(before: start)
            let ch = line[prev]
            guard ch.isNumber || ch == "." else { break }
            start = prev
        }
        guard start < marker.lowerBound, let value = Double(line[start..<marker.lowerBound]) else { return nil }
        return min(max(value, 0), 100)
    }

    private final class ProgressTracker: Sendable {
        private let callback: @Sendable (Int64, Int64?) -> Void
        private let last = OSAllocatedUnfairLock(initialState: Int64(-1))
        private let total: Int64 = 1000

        init(_ callback: @escaping @Sendable (Int64, Int64?) -> Void) {
            self.callback = callback
        }

        func report(_ raw: Int64) {
            let clamped = min(max(raw, 0), total)
            let shouldSend = last.withLock { state in
                guard clamped > state else { return false }
                state = clamped
                return true
            }
            if shouldSend { callback(clamped, total) }
        }

        func stage(scale: Double, offset: Int64) -> @Sendable (Double) -> Void {
            { pct in self.report(offset + Int64((pct * scale).rounded())) }
        }

        func finish() {
            report(total)
        }
    }
}
