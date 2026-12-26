import Foundation

/// Work beside the target, on the same disk, so the last step is a rename.
enum Staging {
    /// A new hidden folder beside `target`: ".<name>.<purpose>-<id>".
    static func folder(beside target: URL, purpose: String) throws -> URL {
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appending(path: ".\(target.lastPathComponent).\(purpose)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// A path beside `target` for a file not made yet.
    static func file(beside target: URL, purpose: String) throws -> URL {
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        return parent.appending(path: ".\(target.lastPathComponent).\(purpose)-\(UUID().uuidString)")
    }

    /// Puts `incoming` at `target`. What was there is moved aside first, into a hidden folder under its own
    /// name (so it reaches the Trash as "Saves", not as a hidden work name), and handed to `dispose` only
    /// once `incoming` is in place; when the move fails, it goes back.
    static func swap(_ incoming: URL, into target: URL, replacing: Bool = true, dispose: (URL) throws -> Void) throws {
        let files = FileManager.default
        if !replacing {
            try moveNew(incoming, to: target)
            return
        }
        guard files.fileExists(atPath: target.path) || isLink(target) else {
            try files.moveItem(at: incoming, to: target)
            return
        }
        let holder = try folder(beside: target, purpose: "old")
        let old = holder.appending(path: target.lastPathComponent)
        do {
            try files.moveItem(at: target, to: old)
        } catch {
            try? files.removeItem(at: holder)
            throw error
        }
        do {
            try files.moveItem(at: incoming, to: target)
        } catch {
            try? files.moveItem(at: old, to: target)
            try? files.removeItem(at: holder)
            throw error
        }
        // The new one is in place: when the old one can't go (the Trash refused), it stays beside it, hidden,
        // rather than being deleted or failing a swap that worked.
        guard (try? dispose(old)) != nil else { return }
        if (try? files.contentsOfDirectory(atPath: holder.path))?.isEmpty == true { try? files.removeItem(at: holder) }
    }

    /// Puts each `incoming` at its `target`, all or none: what was there is moved aside first (into a hidden
    /// folder beside `anchor`, under its own name), then the new ones go in. When any move fails, the new
    /// ones go back to where they came from and the old ones to their places, and the error is thrown.
    /// The old ones go to `dispose` only once every new one is in place.
    static func swap(_ pairs: [(incoming: URL, target: URL)], beside anchor: URL, replacing: Bool = true,
                     dispose: (URL) throws -> Void) throws {
        let files = FileManager.default
        guard !pairs.isEmpty else { return }
        let holder = try folder(beside: anchor, purpose: "old")
        var asideOld: [(old: URL, target: URL)] = []
        var placed: [(incoming: URL, target: URL)] = []
        var madeFolders: [URL] = []
        do {
            for (index, pair) in pairs.enumerated() {
                let parent = pair.target.deletingLastPathComponent()
                var missing: [URL] = []
                var cursor = parent
                while cursor.path != "/", !exists(cursor) {
                    missing.append(cursor)
                    cursor = cursor.deletingLastPathComponent()
                }
                if !missing.isEmpty {
                    try files.createDirectory(at: parent, withIntermediateDirectories: true)
                    madeFolders.append(contentsOf: missing.reversed())
                }
                guard replacing else {
                    if exists(pair.target) { throw ArchiveError.exists(pair.target) }
                    continue
                }
                guard exists(pair.target) else { continue }
                let slot = holder.appending(path: String(index), directoryHint: .isDirectory)
                try files.createDirectory(at: slot, withIntermediateDirectories: false)
                let old = slot.appending(path: pair.target.lastPathComponent)
                try files.moveItem(at: pair.target, to: old)
                asideOld.append((old, pair.target))
            }
            for pair in pairs {
                if replacing {
                    try files.moveItem(at: pair.incoming, to: pair.target)
                } else {
                    try moveNew(pair.incoming, to: pair.target)
                }
                placed.append(pair)
            }
        } catch {
            for pair in placed.reversed() { try? files.moveItem(at: pair.target, to: pair.incoming) }
            for item in asideOld.reversed() { try? files.moveItem(at: item.old, to: item.target) }
            for made in madeFolders.reversed() { _ = rmdir(made.path) }
            try? files.removeItem(at: holder)
            throw error
        }
        var kept = false
        for item in asideOld where (try? dispose(item.old)) == nil { kept = true }
        if !kept { try? files.removeItem(at: holder) }
    }

    /// Takes the downloaded-file mark off everything in `folder`.
    static func dropQuarantine(in folder: URL) {
        removexattr(folder.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        let walker = FileManager.default.enumerator(atPath: folder.path)
        while let relative = walker?.nextObject() as? String {
            removexattr(folder.appending(path: relative).path, "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }

    /// A real folder (not a link to one): never the target of a file's swap, which would delete it.
    static func isFolder(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }

    /// `.exists` for the first target that is a folder.
    static func refuseFolders(_ targets: some Sequence<URL>) throws {
        if let folder = targets.first(where: isFolder) { throw ArchiveError.exists(folder) }
    }

    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) || isLink(url)
    }

    /// Atomically moves `incoming` to `target` only if `target` does not exist; throws `.exists` otherwise.
    private static func moveNew(_ incoming: URL, to target: URL) throws {
        if renamex_np(incoming.path, target.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        if code == EEXIST { throw ArchiveError.exists(target) }
        if code != ENOTSUP { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        if exists(target) { throw ArchiveError.exists(target) }
        do {
            try FileManager.default.moveItem(at: incoming, to: target)
        } catch CocoaError.fileWriteFileExists {
            throw ArchiveError.exists(target)
        }
    }

    static func isLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }
}

/// What happens to a file or folder ArchiveKit replaces or prunes.
public enum Disposal: Sendable {
    /// Removed at once.
    case delete
    /// Moved to the Trash, where it can come back from.
    case trash
    /// The app's own way (a Trash that tests can watch, a recycle folder). The URL it gets has the
    /// replaced item's own name ("Saves", "report.zip"), in a hidden folder beside the target.
    case custom(@Sendable (URL) throws -> Void)

    /// Moved to the Trash under its own name, then `moved` is told where it went (to offer Put Back or Undo).
    public static func trash(reporting moved: @escaping @Sendable (_ inTrash: URL) -> Void) -> Disposal {
        .custom { url in moved(try moveToTrash(url)) }
    }

    /// Moves `url` to the Trash and returns where it is there. When two threads make a process's first moves at the same
    /// moment, macOS refuses one ("Directory not found") though the file is there, so moves take turns here. An app that
    /// also moves its own files to the Trash calls this instead of `trashItem`, to share the turn.
    @discardableResult
    public static func moveToTrash(_ url: URL) throws -> URL {
        try takingTurns {
            var inTrash: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &inTrash)
            return inTrash as URL? ?? url
        }
    }

    /// One at a time in the whole process. The lock is on `FileManager.default` because PictureKit (0.5.2 or later) takes
    /// its turn there too, and neither kit knows the other: a lock of our own wouldn't stop its moves.
    static func takingTurns<Result>(_ move: () throws -> Result) rethrows -> Result {
        let turn = FileManager.default
        objc_sync_enter(turn)
        defer { objc_sync_exit(turn) }
        return try move()
    }

    func callAsFunction(_ url: URL) throws {
        switch self {
        case .delete: try FileManager.default.removeItem(at: url)
        case .trash: try Self.moveToTrash(url)
        case .custom(let dispose): try dispose(url)
        }
    }
}
