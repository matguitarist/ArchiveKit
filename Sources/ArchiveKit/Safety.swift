import Foundation

/// The Zip Slip rules, shared by zips and other archives.
enum Safety {
    /// Whether a name inside an archive could land outside the folder it's unpacked into:
    /// empty, absolute ("/" or "\\"), a drive letter ("C:"), a NUL, or any ".." part.
    static func isUnsafe(_ name: String) -> Bool {
        if name.isEmpty || name.hasPrefix("/") || name.hasPrefix("\\") || name.contains("\0") { return true }
        let scalars = Array(name.unicodeScalars)
        if scalars.count >= 2, scalars[1] == ":", CharacterSet.letters.contains(scalars[0]) { return true }
        return parts(name).contains("..")
    }

    /// The parts of a path, split at "/" and "\\", without "." and empty ones.
    static func parts(_ name: String) -> [String] {
        name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init).filter { $0 != "." }
    }

    /// Whether a symbolic link at `name` pointing at `target` leads outside the root, spelled out alone.
    static func linkEscapes(_ name: String, target: String?) -> Bool {
        linkEscapes(name, target: target, links: [:])
    }

    /// Whether a symbolic link at `name` pointing at `target` leads outside the root once the other links
    /// (`links`: `key(name)` → target) are followed the way the system follows them: "d/x/../.." climbs two
    /// folders above wherever d/x points. A loop, or more than 64 hops, counts as leading out.
    static func linkEscapes(_ name: String, target: String?, links: [String: String?]) -> Bool {
        guard let target, isRelativeTarget(target) else { return true }
        var hops = 0
        return resolve(Array(parts(name).dropLast()), parts(target), links: links, hops: &hops) == nil
    }

    private static func isRelativeTarget(_ target: String) -> Bool {
        !target.isEmpty && !target.hasPrefix("/") && !target.hasPrefix("\\") && !target.contains("\0")
    }

    /// The key a path is known by on a Mac disk: APFS and HFS+ ignore case and Unicode composition by default.
    static func key(_ parts: some Sequence<String>) -> String {
        parts.joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Walks `rest` from `start` (parts under the root), following the links met on the way. Nil when
    /// it climbs above the root, a link points to an absolute path, or the links loop.
    private static func resolve(_ start: [String], _ rest: [String], links: [String: String?], hops: inout Int) -> [String]? {
        var path = start
        for part in rest {
            if part == ".." {
                guard !path.isEmpty else { return nil }
                path.removeLast()
                continue
            }
            path.append(part)
            guard !links.isEmpty, let link = links[key(path)] else { continue }
            hops += 1
            guard hops <= 64, let target = link, isRelativeTarget(target) else { return nil }
            path.removeLast()
            guard let resolved = resolve(path, parts(target), links: links, hops: &hops) else { return nil }
            path = resolved
        }
        return path
    }

    /// The first unsafe entry: a bad name, a link pointing out, or an entry inside a link
    /// (a link to a folder, then a file written through it, is the classic escape).
    static func firstUnsafe(_ entries: [Zip.Entry]) -> String? {
        var links: Set<String> = []
        var targets: [String: String?] = [:]
        for entry in entries where entry.isSymlink {
            links.insert(parts(entry.name).joined(separator: "/"))
            targets[key(parts(entry.name))] = entry.linkTarget
        }
        for entry in entries {
            if isUnsafe(entry.name) { return entry.name }
            if entry.isSymlink, linkEscapes(entry.name, target: entry.linkTarget, links: targets) { return entry.name }
            let path = parts(entry.name)
            if path.count > 1, !links.isEmpty {
                for length in 1..<path.count where links.contains(path[0..<length].joined(separator: "/")) { return entry.name }
            }
        }
        return nil
    }

    /// After unpacking: the first symbolic link under `folder` that points outside it, as a path
    /// relative to it. A second guard behind the checks made before: each link is resolved on disk, through
    /// every link it meets (realpath), and compared with the folder's own real path. A link to nothing is
    /// followed as far as the disk goes, then spelled out, so writing through it later can't land outside.
    static func escapingLink(in folder: URL) -> String? {
        guard let root = realPath(folder.path) else { return nil }
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return nil }
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true else { continue }
            let relative = String(url.path.dropFirst(folder.path.count + 1))
            var hops = 0
            guard let resolved = realPath(url.path) ?? physicalPath(root + "/" + relative, hops: &hops) else { return relative }
            if resolved != root, !resolved.hasPrefix(root == "/" ? "/" : root + "/") { return relative }
        }
        return nil
    }

    /// realpath(3): every link followed, nil when something on the way is missing or loops.
    static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// Like realpath, for a path whose end isn't there: links followed while the disk has them, the rest
    /// spelled out. Nil for a loop.
    private static func physicalPath(_ path: String, hops: inout Int) -> String? {
        var resolved: [String] = []
        var rest = Array(parts(path).reversed())
        var onDisk = true
        while let part = rest.popLast() {
            if part == ".." { if !resolved.isEmpty { resolved.removeLast() }; continue }
            resolved.append(part)
            guard onDisk else { continue }
            let current = "/" + resolved.joined(separator: "/")
            var info = stat()
            guard lstat(current, &info) == 0 else { onDisk = false; continue }
            guard info.st_mode & S_IFMT == S_IFLNK else { continue }
            hops += 1
            guard hops <= 64, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else { return nil }
            resolved.removeLast()
            if target.hasPrefix("/") { resolved = [] }
            rest.append(contentsOf: parts(target).reversed())
        }
        return "/" + resolved.joined(separator: "/")
    }
}
