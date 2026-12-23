import CryptoKit
import Foundation
import ProcessKit

extension Zip {
    /// A zip whose directory was read once: its entries, and each entry's bytes read, hashed, streamed or
    /// written by `Entry`, with no second look at the directory. For work over many entries (hashing every
    /// ROM of a set, extracting a few files), where the calls by name would read the directory each time.
    ///
    /// It holds the entries, not the file: each read opens the zip again, so a value can be kept and used from
    /// any thread. When the zip changes on disk after `open`, reads fail with `.damaged` rather than
    /// returning other bytes (each entry's local header and CRC are checked).
    public struct Opened: Sendable {
        /// The zip file.
        public let url: URL
        /// Every entry, in the directory's order (`Zip.entries`).
        public let entries: [Entry]
        /// The first file entry for each name, as `Zip.read` and the others pick it.
        private let files: [String: Int]

        init(url: URL, entries: [Entry]) {
            self.url = url
            self.entries = entries
            var files: [String: Int] = [:]
            for (index, entry) in entries.enumerated() where !entry.isDirectory && files[entry.name] == nil {
                files[entry.name] = index
            }
            self.files = files
        }

        /// The file entry with that name (not a folder), or nil.
        public func entry(named name: String) -> Entry? {
            files[name].map { entries[$0] }
        }

        /// The file entry with that name, or `.missingEntry`.
        func file(named name: String) throws(ArchiveError) -> Entry {
            guard let found = entry(named: name) else { throw .missingEntry(name) }
            return found
        }

        // MARK: By entry

        /// One entry's bytes, read into memory: `.tooLarge` past `limit` bytes, `.damaged` when they don't
        /// match its CRC.
        public func read(_ entry: Entry, limit: Int, cancel: Shell.CancelFlag? = nil) async throws -> Data {
            try await Work.run(cancel) { stop in try read(entry, limit, stop) }
        }

        /// `read` on the calling thread.
        public func readSync(_ entry: Entry, limit: Int, cancel: Shell.CancelFlag? = nil) throws -> Data {
            try read(entry, limit, Work.Stop(cancel))
        }

        /// Hands one entry's bytes to `chunk`, 1 MB at most at a time, on the calling thread; checked against
        /// its CRC at the end.
        public func stream(_ entry: Entry, cancel: Shell.CancelFlag? = nil, chunk: (Data) throws -> Void) throws {
            try Zip.stream(entry, in: url, stop: Work.Stop(cancel), chunk)
        }

        /// One entry's hash (`Insecure.MD5.self`, `SHA256.self`…), lowercase hex.
        public func hash<H: HashFunction>(_ entry: Entry, using function: H.Type, cancel: Shell.CancelFlag? = nil) async throws -> String {
            try await Work.run(cancel) { stop in try hash(entry, H.self, stop) }
        }

        /// `hash` on the calling thread.
        public func hashSync<H: HashFunction>(_ entry: Entry, using function: H.Type, cancel: Shell.CancelFlag? = nil) throws -> String {
            try hash(entry, H.self, Work.Stop(cancel))
        }

        /// Writes one entry to `file` (a file there is replaced; a folder there is refused with
        /// `.exists`, never deleted), streaming, with its permissions: an executable stays executable.
        public func extract(_ entry: Entry, to file: URL, cancel: Shell.CancelFlag? = nil) async throws {
            try await Work.run(cancel) { stop in try extract([(entry, file)], stop) }
        }

        /// `extract` on the calling thread.
        public func extractSync(_ entry: Entry, to file: URL, cancel: Shell.CancelFlag? = nil) throws {
            try extract([(entry, file)], Work.Stop(cancel))
        }

        // MARK: Bodies

        func read(_ entry: Entry, _ limit: Int, _ stop: Work.Stop) throws -> Data {
            guard limit >= 0, entry.size <= UInt64(limit) else { throw ArchiveError.tooLarge }
            var data = Data()
            data.reserveCapacity(Int(min(entry.size, 1_048_576)))
            try Zip.stream(entry, in: url, stop: stop) { chunk in
                guard data.count + chunk.count <= limit else { throw ArchiveError.tooLarge }
                data.append(chunk)
            }
            return data
        }

        func hash<H: HashFunction>(_ entry: Entry, _ function: H.Type, _ stop: Work.Stop) throws -> String {
            var hasher = H()
            try Zip.stream(entry, in: url, stop: stop) { hasher.update(data: $0) }
            return Zip.hex(hasher.finalize())
        }

        /// Writes each entry to its file beside it first; nothing is replaced until every one is written whole.
        func extract(_ wanted: [(entry: Entry, file: URL)], _ stop: Work.Stop) throws {
            try Staging.refuseFolders(wanted.map(\.file))
            var partials: [(partial: URL, file: URL)] = []
            do {
                for item in wanted {
                    let partial = try Staging.file(beside: item.file, purpose: "partial")
                    partials.append((partial, item.file))
                    try Zip.write(to: partial) { sink in try Zip.stream(item.entry, in: url, stop: stop, sink) }
                    if let permissions = item.entry.permissions {
                        // The read, write and execute bits only (no setuid), and the owner can always read and write.
                        try FileManager.default.setAttributes([.posixPermissions: permissions & 0o777 | 0o600], ofItemAtPath: partial.path)
                    }
                }
                try Work.check(stop)
                if let first = partials.first {
                    try Staging.swap(partials.map { ($0.partial, $0.file) }, beside: first.file, dispose: Disposal.delete.callAsFunction)
                }
            } catch {
                for item in partials { try? FileManager.default.removeItem(at: item.partial) }
                throw error
            }
        }
    }

    /// Reads the zip's directory once, for reading many entries by `Entry` (`Opened`).
    public static func open(_ zip: URL) throws(ArchiveError) -> Opened {
        Opened(url: zip, entries: try entries(zip))
    }
}
