import Foundation
import ProcessKit

/// A folder of zipped backups: "2026-11-24 14.05.09 - Before restore.zip". Backing up writes beside
/// the target and moves the zip into place; restoring unpacks beside the folder and swaps it in, so a
/// failed restore leaves the current files as they were.
public struct BackupFolder: Sendable {
    /// One backup zip.
    public struct Backup: Sendable, Hashable, Identifiable {
        public let url: URL
        /// When it was written.
        public let date: Date
        /// Bytes on disk.
        public let size: Int64
        public var id: URL { url }
        /// The file name without ".zip".
        public var name: String { url.deletingPathExtension().lastPathComponent }
        /// What follows " - " in the name ("Before restore", "World 3"), as it was given. A same-second twin
        /// gets its number before the " - " ("… 14.05.09 2 - Before restore"), so a label ending in a number stays whole.
        public var label: String? {
            guard let range = name.range(of: " - ") else { return nil }
            return String(name[range.upperBound...])
        }

        /// The number a same-second twin got: 2 for "… 14.05.09 2 - Auto" and for "… 14.05.09 2"; 1 otherwise.
        var twin: Int {
            guard let range = name.range(of: " - ") else { return UniqueName.number(in: name) }
            return UniqueName.number(in: String(name[..<range.lowerBound]))
        }
    }

    /// Which of a backup's file dates is its `date`.
    public enum Dating: Sendable {
        /// When the zip was last written (the default).
        case modified
        /// When it was made: stays the same when the zip is copied, touched or synced (a backup
        /// folder in iCloud Drive or on another disk). The modification date when there is none.
        case created
    }

    public let root: URL
    /// What happens to pruned backups and to the files a restore replaces.
    public let disposal: Disposal
    public let dating: Dating

    public init(root: URL, disposal: Disposal = .trash, dating: Dating = .modified) {
        self.root = root
        self.disposal = disposal
        self.dating = dating
    }

    /// "2026-11-24 14.05.09", sorting as text in date order.
    public static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter.string(from: date)
    }

    // MARK: Backing up

    /// Zips `folder` into a new backup and returns it.
    /// - Parameters:
    ///   Names that aren't there are skipped; items keep their path at the top of the zip.
    ///   - keepParent: the folder itself as the zip's top entry; false puts its content at the top.
    ///   - items: names inside `folder` to back up, hidden ones too (".config"); nil for everything in it.
    ///   - name: the file name without ".zip"; nil for the date stamp. " 2", " 3" follow it when it's taken,
    ///     then " - label".
    ///   - date: the backup's date: its name's stamp when `name` is nil, and the zip's creation and
    ///     modification dates either way, so `list()` sorts and shows it by this date.
    ///   - macMetadata: false for a plain zip other tools (and other systems) read the same.
    ///   - cancel: stops it from code that has no task to cancel; nothing is left behind.
    /// Throws `.nothingToBackUp` when there's nothing but hidden files to back up.
    @discardableResult
    public func backUp(
        from folder: URL, items: [String]? = nil, keepParent: Bool = false,
        name: String? = nil, label: String? = nil, date: Date = .now, macMetadata: Bool = true,
        cancel: Shell.CancelFlag? = nil
    ) async throws -> Backup {
        let files = FileManager.default
        // Hidden files are left out of "everything", never out of the names the app asked for (".config").
        let present = (items ?? ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") })
            .filter { files.fileExists(atPath: folder.appending(path: $0).path) }
        guard !present.isEmpty else { throw ArchiveError.nothingToBackUp }
        try files.createDirectory(at: root, withIntermediateDirectories: true)

        let base = clean(name ?? Self.stamp(date))
        let suffix = label.map { $0.isEmpty ? "" : " - " + clean($0) } ?? ""
        var number = 1
        for _ in 0..<32 {
            var zip: URL
            repeat {
                let stem = number == 1 ? base : "\(base) \(number)"
                zip = root.appending(path: stem + suffix + ".zip")
                number += 1
            } while Staging.exists(zip)
            do {
                try await Zip.pack(folder, to: zip, items: items == nil ? nil : present, keepParent: keepParent, macMetadata: macMetadata, cancel: cancel)
                try? files.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: zip.path)
                return try backup(at: zip)
            } catch ArchiveError.exists {
                continue
            }
        }
        let zip = root.appending(path: "\(base) \(number)\(suffix).zip")
        try await Zip.pack(folder, to: zip, items: items == nil ? nil : present, keepParent: keepParent, macMetadata: macMetadata, cancel: cancel)
        try? files.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: zip.path)
        return try backup(at: zip)
    }

    // MARK: Listing

    /// Every backup, newest first. Hidden files (a backup being written) are left out.
    public func list() -> [Backup] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "zip" }
            .compactMap { try? backup(at: $0, fresh: false) }
            .sorted(by: Self.newerFirst)
    }

    /// Newest first; two made in the same second by the number the second one got.
    static func newerFirst(_ a: Backup, _ b: Backup) -> Bool {
        if a.date != b.date { return a.date > b.date }
        let numberA = a.twin, numberB = b.twin
        if numberA != numberB { return numberA > numberB }
        return a.name > b.name
    }

    /// The backup a zip in this folder is.
    public func backup(at url: URL) throws -> Backup {
        try backup(at: url, fresh: true)
    }

    private func backup(at url: URL, fresh: Bool) throws -> Backup {
        var url = url
        if fresh { url.removeAllCachedResourceValues() }
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .fileSizeKey])
        let modified = values.contentModificationDate ?? .distantPast
        let date = dating == .created ? (values.creationDate ?? modified) : modified
        return Backup(url: url, date: date, size: Int64(values.fileSize ?? 0))
    }

    // MARK: Restoring

    /// Puts a backup in place of `folder`'s content, or of only `items` in it.
    ///
    /// The zip is checked and unpacked beside `folder` first. Without `items`, its content (its top, or
    /// its only folder when it holds one folder) replaces `folder` in one move, and the old folder goes
    /// to `disposal`. With `items`, those names replace the ones in `folder` all together: when one can't be
    /// moved, those already moved go back and nothing changes. The others stay. Make a "Before restore" backup first when the current files matter.
    /// - Parameters:
    ///   - keepsTopFolder: the zip's top folder is restored as itself: a backup of "Mats_391030616" (made
    ///     with `keepParent`) replaces `folder`/Mats_391030616 and the other saves stay. With `items`
    ///     nil, every name at the top of the zip is restored that way. `accept` sees the zip's top.
    ///   - accept: the app's check that the content is a backup of its files (a saves folder);
    ///     when it says no, `.notABackup` is thrown and nothing changes.
    ///   - cancel: stops it from code that has no task to cancel; nothing changes.
    public func restore(_ backup: Backup, into folder: URL, items: [String]? = nil, keepsTopFolder: Bool = false,
                        accept: (@Sendable (URL) -> Bool)? = nil, cancel: Shell.CancelFlag? = nil) async throws {
        let files = FileManager.default
        let staging = try Staging.file(beside: folder, purpose: "restoring")
        defer { try? files.removeItem(at: staging) }
        do {
            try await Zip.unpack(backup.url, into: staging, cancel: cancel)
        } catch let error as ArchiveError {
            switch error {
            case .notAZip, .damaged: throw ArchiveError.notABackup
            default: throw error
            }
        }
        var content = keepsTopFolder ? staging : Zip.contentFolder(staging)
        if let accept, content != staging, accept(staging) { content = staging }
        if let accept, !accept(content) { throw ArchiveError.notABackup }
        if cancel?.isCancelled == true { throw CancellationError() }
        try Task.checkCancellation()

        var items = items
        if keepsTopFolder, items == nil {
            items = ((try? files.contentsOfDirectory(atPath: staging.path)) ?? []).filter { !$0.hasPrefix(".") && $0 != "__MACOSX" }.sorted()
        }
        if let items {
            let present = items.filter { !Safety.isUnsafe($0) && files.fileExists(atPath: content.appending(path: $0).path) }
            guard !present.isEmpty else { throw ArchiveError.notABackup }
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Staging.swap(present.map { (content.appending(path: $0), folder.appending(path: $0)) }, beside: folder,
                             dispose: disposal.callAsFunction)
        } else {
            try Staging.swap(content, into: folder, dispose: disposal.callAsFunction)
        }
    }

    // MARK: Pruning

    /// Keeps the newest `keep` backups that `matching` picks (all by default) and disposes of the rest.
    /// Returns those removed.
    @discardableResult
    public func prune(keep: Int, matching: (Backup) -> Bool = { _ in true }) throws -> [Backup] {
        let old = Array(list().filter(matching).dropFirst(max(keep, 0)))
        for backup in old { try disposal(backup.url) }
        return old
    }

    /// Disposes of one backup.
    public func delete(_ backup: Backup) throws {
        try disposal(backup.url)
    }

    /// "/" and ":" can't be in a file name.
    private func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }
}
