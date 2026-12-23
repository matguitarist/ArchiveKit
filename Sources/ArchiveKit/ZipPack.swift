import Foundation
import ProcessKit

extension Zip {
    // MARK: Packing

    /// Zips `source` into `zip`, written beside it first and moved into place when whole.
    /// - Parameters:
    ///   - items: names inside `source` to put in the zip, at the same path ("Saves/Slot 1" keeps its
    ///     "Saves" folder); nil for all of it. Names that aren't there are skipped.
    ///   - keepParent: the folder itself as the zip's top entry (like the Finder's Compress); false puts
    ///     its content at the top. A file is always at the top.
    ///   - macMetadata: true keeps resource forks, extended attributes and ACLs (ditto --sequesterRsrc);
    ///     false makes a plain zip every tool reads the same.
    ///   - level: zlib compression level, 0 to 9; nil for ditto's default.
    ///   - replacing: false throws `.exists` when `zip` is there; true puts what was there to `replaced`.
    ///   - folderEntries: false leaves out the entries for folders (zip -D), as arcade romsets want.
    ///   - dropsDSStore: true leaves out the Finder's .DS_Store files.
    ///   - cancel: stops it from code that has no task to cancel; nothing is left behind.
    @discardableResult
    public static func pack(
        _ source: URL, to zip: URL, items: [String]? = nil, keepParent: Bool = false,
        macMetadata: Bool = true, level: Int? = nil, replacing: Bool = false, replaced: Disposal = .delete,
        folderEntries: Bool = true, dropsDSStore: Bool = false, cancel: Shell.CancelFlag? = nil
    ) async throws -> URL {
        let options = PackOptions(macMetadata: macMetadata, level: level, replacing: replacing, replaced: replaced,
                                  folderEntries: folderEntries, dropsDSStore: dropsDSStore)
        return try await Work.run(cancel) { stop in try pack(source, zip, items, keepParent, options, stop) }
    }

    /// `pack` on the calling thread.
    @discardableResult
    public static func packSync(
        _ source: URL, to zip: URL, items: [String]? = nil, keepParent: Bool = false,
        macMetadata: Bool = true, level: Int? = nil, replacing: Bool = false, replaced: Disposal = .delete,
        folderEntries: Bool = true, dropsDSStore: Bool = false, cancel: Shell.CancelFlag? = nil
    ) throws -> URL {
        let options = PackOptions(macMetadata: macMetadata, level: level, replacing: replacing, replaced: replaced,
                                  folderEntries: folderEntries, dropsDSStore: dropsDSStore)
        return try pack(source, zip, items, keepParent, options, Work.Stop(cancel))
    }

    /// Zips files from anywhere side by side at the top of the zip, like `zip -j` (a problem report: logs,
    /// settings, about.txt). Two with the same name become "name" and "name 2". Missing files are skipped.
    @discardableResult
    public static func pack(
        files: [URL], to zip: URL, macMetadata: Bool = false, level: Int? = nil, replacing: Bool = false,
        replaced: Disposal = .delete, cancel: Shell.CancelFlag? = nil
    ) async throws -> URL {
        let entries = topLevel(files)
        return try await pack(entries: entries, to: zip, macMetadata: macMetadata, level: level, replacing: replacing,
                              replaced: replaced, folderEntries: false, cancel: cancel)
    }

    /// `pack(files:)` on the calling thread.
    @discardableResult
    public static func packSync(
        files: [URL], to zip: URL, macMetadata: Bool = false, level: Int? = nil, replacing: Bool = false,
        replaced: Disposal = .delete, cancel: Shell.CancelFlag? = nil
    ) throws -> URL {
        try packSync(entries: topLevel(files), to: zip, macMetadata: macMetadata, level: level, replacing: replacing,
                     replaced: replaced, folderEntries: false, cancel: cancel)
    }

    /// Zips files and folders from anywhere under the names given: `["about.txt": about,
    /// "roms/mslug.bin": part]`. Names are checked like an unpacked zip's ("..", absolute paths refused
    /// with `.unsafeEntry`). Missing sources are skipped; `.nothingToBackUp` when none is there.
    @discardableResult
    public static func pack(
        entries: [String: URL], to zip: URL, macMetadata: Bool = false, level: Int? = nil, replacing: Bool = false,
        replaced: Disposal = .delete, folderEntries: Bool = true, dropsDSStore: Bool = false, cancel: Shell.CancelFlag? = nil
    ) async throws -> URL {
        let options = PackOptions(macMetadata: macMetadata, level: level, replacing: replacing, replaced: replaced,
                                  folderEntries: folderEntries, dropsDSStore: dropsDSStore)
        return try await Work.run(cancel) { stop in try pack(entries, zip, options, stop) }
    }

    /// `pack(entries:)` on the calling thread.
    @discardableResult
    public static func packSync(
        entries: [String: URL], to zip: URL, macMetadata: Bool = false, level: Int? = nil, replacing: Bool = false,
        replaced: Disposal = .delete, folderEntries: Bool = true, dropsDSStore: Bool = false, cancel: Shell.CancelFlag? = nil
    ) throws -> URL {
        let options = PackOptions(macMetadata: macMetadata, level: level, replacing: replacing, replaced: replaced,
                                  folderEntries: folderEntries, dropsDSStore: dropsDSStore)
        return try pack(entries, zip, options, Work.Stop(cancel))
    }

    struct PackOptions: Sendable {
        var macMetadata: Bool
        var level: Int?
        var replacing: Bool
        var replaced: Disposal
        var folderEntries: Bool
        var dropsDSStore: Bool
    }

    /// Each file under its own name, "name 2" for a second one (compared without case or Unicode composition,
    /// as APFS does, so gathering never collides).
    private static func topLevel(_ files: [URL]) -> [String: URL] {
        var entries: [String: URL] = [:]
        var taken: Set<String> = []
        for file in files {
            let (stem, ext) = UniqueName.split(file.lastPathComponent)
            var name = file.lastPathComponent
            var number = 2
            while !taken.insert(Safety.key([name])).inserted {
                name = "\(stem) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
                number += 1
            }
            entries[name] = file
        }
        return entries
    }

    private static func pack(_ source: URL, _ zip: URL, _ items: [String]?, _ keepParent: Bool, _ options: PackOptions,
                             _ stop: Work.Stop) throws -> URL {
        let files = FileManager.default
        if !options.replacing, Staging.exists(zip) { throw ArchiveError.exists(zip) }
        var isFolder: ObjCBool = false
        guard files.fileExists(atPath: source.path, isDirectory: &isFolder) else { throw ArchiveError.nothingToBackUp }
        guard let items else {
            return try write(source, keepParent: keepParent && isFolder.boolValue, to: zip, options, stop)
        }
        // ditto zips one folder: the items go in one, as clones on APFS.
        let present = items.filter { !Safety.isUnsafe($0) && files.fileExists(atPath: source.appending(path: $0).path) }
        guard !present.isEmpty else { throw ArchiveError.nothingToBackUp }
        return try gathered(present.map { ($0, source.appending(path: $0)) }, beside: zip, stop) { folder in
            try write(folder, keepParent: false, to: zip, options, stop)
        }
    }

    private static func pack(_ entries: [String: URL], _ zip: URL, _ options: PackOptions, _ stop: Work.Stop) throws -> URL {
        let files = FileManager.default
        if !options.replacing, Staging.exists(zip) { throw ArchiveError.exists(zip) }
        if let bad = entries.keys.sorted().first(where: Safety.isUnsafe) { throw ArchiveError.unsafeEntry(bad) }
        let present = entries.sorted { $0.key < $1.key }.filter { files.fileExists(atPath: $0.value.path) }
        guard !present.isEmpty else { throw ArchiveError.nothingToBackUp }
        // Deduplicate case-/composition-insensitive collisions so APFS staging never collides.
        var taken: Set<String> = []
        var unique: [(String, URL)] = []
        for (rawName, source) in present {
            var parts = Safety.parts(rawName)
            guard let last = parts.popLast() else { continue }
            let (stem, ext) = UniqueName.split(last, isFolder: Staging.isFolder(source))
            var candidate = last
            var number = 2
            while !taken.insert(Safety.key(parts + [candidate])).inserted {
                candidate = "\(stem) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
                number += 1
            }
            unique.append(((parts + [candidate]).joined(separator: "/"), source))
        }
        guard !unique.isEmpty else { throw ArchiveError.nothingToBackUp }
        return try gathered(unique, beside: zip, stop) { folder in
            try write(folder, keepParent: false, to: zip, options, stop)
        }
    }

    /// Copies (clones on APFS) each source to its name in a hidden folder beside `zip`, runs `body` on it,
    /// then removes it.
    private static func gathered(_ items: [(name: String, source: URL)], beside zip: URL, _ stop: Work.Stop,
                                 _ body: (URL) throws -> URL) throws -> URL {
        let files = FileManager.default
        let folder = try Staging.folder(beside: zip, purpose: "gathering")
        defer { try? files.removeItem(at: folder) }
        for item in items {
            try Work.check(stop)
            let target = folder.appending(path: item.name)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: item.source, to: target)
        }
        return try body(folder)
    }

    /// ditto writes the zip beside `zip`; folder entries and .DS_Store come out after when asked; then it
    /// moves into place.
    private static func write(_ input: URL, keepParent: Bool, to zip: URL, _ options: PackOptions, _ stop: Work.Stop) throws -> URL {
        var arguments = ["-c", "-k"] + (options.macMetadata ? ["--sequesterRsrc"] : ["--norsrc", "--noextattr", "--noacl"])
        if let level = options.level { arguments += ["--zlibCompressionLevel", String(min(max(level, 0), 9))] }
        if keepParent { arguments.append("--keepParent") }
        let partial = try Staging.file(beside: zip, purpose: "partial")
        do {
            let output = try Tool.run("/usr/bin/ditto", arguments + [input.path, partial.path], Shell.Options(stdout: .discard), stop: stop)
            guard output.succeeded else { throw ArchiveError.toolFailed(failure(output)) }
            var patterns: [String] = []
            if !options.folderEntries { patterns.append("*/") }
            if options.dropsDSStore { patterns += [".DS_Store", "*/.DS_Store", "._.DS_Store", "*/._.DS_Store"] }
            if !patterns.isEmpty { try remove(patterns, from: partial, stop) }
            try Work.check(stop)
            try Staging.swap(partial, into: zip, replacing: options.replacing, dispose: options.replaced.callAsFunction)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        return zip
    }

    /// zip -d: the entries matching `patterns` come out. Its temporary file goes in a hidden folder.
    private static func remove(_ patterns: [String], from zip: URL, _ stop: Work.Stop) throws {
        let temporary = try Staging.folder(beside: zip, purpose: "temp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let output = try Tool.run("/usr/bin/zip", ["-q", "-b", temporary.path, "-d", zip.path] + patterns, Shell.Options(stdout: .discard), stop: stop)
        // 12: nothing matched, nothing to do.
        guard output.succeeded || output.status == 12 else { throw ArchiveError.toolFailed(failure(output)) }
        // zip removes a zip left empty.
        guard FileManager.default.fileExists(atPath: zip.path) else { throw ArchiveError.nothingToBackUp }
    }
}
