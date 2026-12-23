import Compression
import Foundation

extension Zip {
    /// One entry of a zip, read from its central directory without unpacking anything.
    public struct Entry: Sendable, Hashable {
        /// The path inside the zip, with "/" between folders ("Game/game/script.rpy"; "Game/" for a folder).
        public let name: String
        /// Uncompressed size in bytes.
        public let size: UInt64
        public let compressedSize: UInt64
        /// 0 stored, 8 deflate; others are read by unzip.
        public let method: UInt16
        public let crc32: UInt32
        public let isDirectory: Bool
        public let isSymlink: Bool
        /// Where a symbolic link points, as stored in the zip.
        public let linkTarget: String?
        /// Where its local header starts, and its general-purpose flags (bit 0: encrypted).
        var offset: UInt64 = 0
        var flags: UInt16 = 0
        /// The Unix mode bits (0o755) from the external attributes, when a Unix or macOS tool made the zip.
        var mode: UInt32? = nil
        /// The name's bytes as stored in the directory.
        var rawName = Data()
        /// The permission bits the zip gives the file (0o755 for an executable), when a Unix or macOS tool made
        /// it; nil for a zip from Windows, which keeps none.
        public var permissions: Int? { mode.map { Int($0 & 0o7777) } }
        /// Made by macOS for a resource fork or Finder info (__MACOSX/, ._name).
        public var isMacMetadata: Bool {
            name.hasPrefix("__MACOSX/") || name.split(separator: "/").last?.hasPrefix("._") == true
        }
    }

    /// Reads the central directory (ZIP64 too) of a zip file.
    static func readDirectory(_ url: URL) throws(ArchiveError) -> [Entry] {
        try readDirectory(mappedZip(url)).entries
    }

    /// The file, mapped: only the pages read come off the disk.
    static func mapped(_ url: URL) throws(ArchiveError) -> Data {
        do { return try Data(contentsOf: url, options: .alwaysMapped) } catch { throw .unreadable(url) }
    }

    /// The entries, and where the central directory starts.
    static func readDirectory(_ data: Data) throws(ArchiveError) -> (entries: [Entry], directoryOffset: UInt64) {
        guard data.count >= 4, data[data.startIndex] == 0x50, data[data.startIndex + 1] == 0x4B else {
            throw .notAZip(size: Int64(data.count))
        }
        guard data.count >= 22 else { throw .damaged("too short") }

        // The end record is in the last 64 KB (a comment is at most that).
        var end = data.count - 22
        let floor = max(0, data.count - 22 - 65_535)
        while end >= floor {
            if data.le32(end) == 0x0605_4b50, end + 22 + Int(data.le16(end + 20)) == data.count { break }
            end -= 1
        }
        guard end >= floor else { throw .damaged("no end record") }
        var count = UInt64(data.le16(end + 10))
        var directorySize = UInt64(data.le32(end + 12))
        var directoryOffset = UInt64(data.le32(end + 16))
        // ZIP64: saturated fields, and a locator 20 bytes before the end record.
        let locator = end - 20
        let hasLocator = locator >= 0 && data.le32(locator) == 0x0706_4b50
        if directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF, !hasLocator { throw .damaged("no ZIP64 locator") }
        if hasLocator, count == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
            let record = data.le64(locator + 8)
            // Every number here comes from the file: compared without adding, so nothing near 2^64 wraps around.
            guard record <= UInt64(data.count), UInt64(data.count) - record >= 56, data.le32(Int(record)) == 0x0606_4b50 else { throw .damaged("no ZIP64 record") }
            count = data.le64(Int(record) + 32)
            directorySize = data.le64(Int(record) + 40)
            directoryOffset = data.le64(Int(record) + 48)
        }
        guard directoryOffset <= UInt64(data.count), directorySize <= UInt64(data.count) - directoryOffset else {
            throw .damaged("directory past the end")
        }
        // Every central directory record is at least 46 bytes: refuse a crafted count before allocating.
        guard count <= directorySize / 46 else { throw .damaged("more entries than directory") }

        var entries: [Entry] = []
        entries.reserveCapacity(Int(min(count, 1_000_000)))
        var at = Int(directoryOffset)
        for _ in 0..<count {
            guard at + 46 <= data.count, data.le32(at) == 0x0201_4b50 else { throw .damaged("bad directory record") }
            let madeBy = data[data.startIndex + at + 5]
            let flags = data.le16(at + 8)
            let method = data.le16(at + 10)
            let crc = data.le32(at + 16)
            var compressed = UInt64(data.le32(at + 20))
            var size = UInt64(data.le32(at + 24))
            let nameLength = Int(data.le16(at + 28))
            let extraLength = Int(data.le16(at + 30))
            let commentLength = Int(data.le16(at + 32))
            let external = data.le32(at + 38)
            var local = UInt64(data.le32(at + 42))
            guard at + 46 + nameLength + extraLength + commentLength <= data.count else { throw .damaged("record past the end") }
            let nameStart = data.startIndex + at + 46
            let nameBytes = data[nameStart..<(nameStart + nameLength)]
            var name = Self.name(nameBytes, isUTF8: flags & 0x0800 != 0)
            // ZIP64 extra field: only the saturated values, in this order.
            var needSize = size == 0xFFFF_FFFF
            var needCompressed = compressed == 0xFFFF_FFFF
            var needLocal = local == 0xFFFF_FFFF
            var x = at + 46 + nameLength
            let extraEnd = x + extraLength
            while x + 4 <= extraEnd {
                let id = data.le16(x), length = Int(data.le16(x + 2))
                let fieldEnd = min(x + 4 + length, extraEnd)
                if id == 0x0001 {
                    var q = x + 4
                    if needSize, q + 8 <= fieldEnd { size = data.le64(q); needSize = false; q += 8 }
                    if needCompressed, q + 8 <= fieldEnd { compressed = data.le64(q); needCompressed = false; q += 8 }
                    if needLocal, q + 8 <= fieldEnd { local = data.le64(q); needLocal = false }
                }
                // Info-ZIP Unicode Path: version 1, the CRC-32 of the name it stands for, the name in UTF-8. A
                // CRC that doesn't match means a tool renamed the entry without updating it: the field is stale.
                if id == 0x7075, length >= 5, x + 4 + length <= extraEnd, data[data.startIndex + x + 4] == 1 {
                    var crc = CRC32()
                    crc.update(nameBytes)
                    if data.le32(x + 5) == crc.value {
                        let start = data.startIndex + x + 9
                        name = String(decoding: data[start..<(data.startIndex + x + 4 + length)], as: UTF8.self)
                    }
                }
                x += 4 + length
            }
            guard !needSize, !needCompressed, !needLocal else { throw .damaged("incomplete ZIP64 record") }
            // A local header must start inside the file: past it, every later sum would be past 2^64 or nowhere.
            guard local < UInt64(data.count) else { throw .damaged("entry past the end") }
            // Unix (3) and macOS (19) keep the file type in the top half of the external attributes.
            let unixMode: UInt32? = (madeBy == 3 || madeBy == 19) && external >> 16 != 0 ? external >> 16 : nil
            let mode = (unixMode ?? 0) & 0o170000
            let isSymlink = mode == 0o120000
            let isDirectory = !isSymlink && (name.hasSuffix("/") || name.hasSuffix("\\") || mode == 0o040000)
            let target = isSymlink ? linkTarget(in: data, localHeader: local, method: method, compressedSize: compressed, size: size) : nil
            entries.append(Entry(name: name, size: size, compressedSize: compressed, method: method, crc32: crc,
                                 isDirectory: isDirectory, isSymlink: isSymlink, linkTarget: target, offset: local, flags: flags,
                                 mode: unixMode, rawName: Data(nameBytes)))
            at = extraEnd + commentLength
        }
        return (entries, directoryOffset)
    }

    /// Whether `data` starts with a PK\3\4, PK\5\6, or PK\7\8 signature.
    static func isZipHeader(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let i = data.startIndex
        return data[i] == 0x50 && data[i + 1] == 0x4B
            && ((data[i + 2] == 0x03 && data[i + 3] == 0x04)
                || (data[i + 2] == 0x05 && data[i + 3] == 0x06)
                || (data[i + 2] == 0x07 && data[i + 3] == 0x08))
    }

    /// Maps `url` after verifying it starts like a zip, throwing `.unreadable` or `.notAZip` otherwise.
    static func mappedZip(_ url: URL) throws(ArchiveError) -> Data {
        let data = try mapped(url)
        guard isZipHeader(data) else { throw .notAZip(size: Int64(data.count)) }
        return data
    }

    /// The directory's entries, checked against what a tool that reads the local headers would see (ditto
    /// may): every local header must carry the same name bytes as its directory record, every name must be
    /// safe however it's read (raw bytes, Info-ZIP Unicode Path), no local header may hide between or before
    /// the listed ones, and no two entries may share bytes. `.unsafeEntry` or `.damaged` otherwise.
    static func checkedEntries(_ url: URL) throws(ArchiveError) -> [Entry] {
        let data = try mappedZip(url)
        let (entries, directoryOffset) = try readDirectory(data)
        try verifyLocalHeaders(entries, directoryOffset: directoryOffset, in: data)
        return entries
    }

    static func verifyLocalHeaders(_ entries: [Entry], directoryOffset: UInt64, in data: Data) throws(ArchiveError) {
        let size = UInt64(data.count)
        let hidden = ArchiveError.damaged("an entry the directory doesn't list")
        var end: UInt64 = 0
        for entry in entries.sorted(by: { $0.offset < $1.offset }) {
            guard entry.offset >= end else { throw .damaged("entries overlap") }
            if containsLocalHeader(data, from: end, to: entry.offset) { throw hidden }
            // readDirectory made sure the offset is inside the file.
            guard size - entry.offset >= 30, data.le32(Int(entry.offset)) == 0x0403_4b50 else { throw .damaged("no local header for \(entry.name)") }
            let local = Int(entry.offset)
            let flags = data.le16(local + 6)
            let nameLength = UInt64(data.le16(local + 26)), extraLength = UInt64(data.le16(local + 28))
            guard size - entry.offset - 30 >= nameLength + extraLength else { throw .damaged("no local header for \(entry.name)") }
            let nameStart = data.startIndex + local + 30
            let raw = data[nameStart..<(nameStart + Int(nameLength))]
            guard raw.elementsEqual(entry.rawName) else { throw .unsafeEntry(entry.name) }
            let localName = name(raw, isUTF8: flags & 0x0800 != 0)
            let unicodeName = unicodePath(data, from: local + 30 + Int(nameLength), length: Int(extraLength), for: raw)
            for spelling in [name(raw, isUTF8: true), localName, unicodeName ?? localName] where Safety.isUnsafe(spelling) {
                throw .unsafeEntry(entry.name)
            }
            if let unicodeName, unicodeName != entry.name { throw .unsafeEntry(entry.name) }
            let dataStart = entry.offset + 30 + nameLength + extraLength
            guard size - dataStart >= entry.compressedSize else { throw .damaged("\(entry.name) is cut short") }
            end = dataStart + entry.compressedSize
        }
        guard directoryOffset >= end else { throw .damaged("entries overlap") }
        if containsLocalHeader(data, from: end, to: directoryOffset) { throw hidden }
    }

    private static let localHeaderSignature = Data([0x50, 0x4B, 0x03, 0x04])

    /// Whether PK\3\4 starts anywhere in [from, to): a data descriptor may sit there, never another entry.
    private static func containsLocalHeader(_ data: Data, from: UInt64, to: UInt64) -> Bool {
        guard to > from, to - from >= 4, to <= UInt64(data.count) else { return false }
        let start = data.startIndex + Int(from)
        let end = data.startIndex + Int(to)
        return data.range(of: localHeaderSignature, in: start..<end) != nil
    }

    /// The name an Info-ZIP Unicode Path extra field gives, when it's there and its CRC matches `raw`.
    private static func unicodePath(_ data: Data, from start: Int, length: Int, for raw: Data) -> String? {
        var x = start
        let end = start + length
        while x + 4 <= end {
            let id = data.le16(x), size = Int(data.le16(x + 2))
            if id == 0x7075, size >= 5, x + 4 + size <= end, data[data.startIndex + x + 4] == 1 {
                var crc = CRC32()
                crc.update(raw)
                if data.le32(x + 5) == crc.value {
                    return String(decoding: data[(data.startIndex + x + 9)..<(data.startIndex + x + 4 + size)], as: UTF8.self)
                }
            }
            x += 4 + size
        }
        return nil
    }

    /// An entry's name: UTF-8 when the zip says so (flag bit 11). Without the flag, the zip standard says IBM code
    /// page 437 (Windows' built-in zip, old tools), but macOS's ditto and zip write UTF-8 and don't set it: bytes
    /// that are valid UTF-8 are read as UTF-8 (CP437 names with accents almost never are), the rest as CP437.
    static func name(_ bytes: Data, isUTF8: Bool) -> String {
        if isUTF8 { return String(decoding: bytes, as: UTF8.self) }
        if let utf8 = String(bytes: bytes, encoding: .utf8) { return utf8 }
        var name = String.UnicodeScalarView()
        for byte in bytes {
            name.append(byte < 0x80 ? Unicode.Scalar(byte) : cp437[Int(byte - 0x80)])
        }
        return String(name)
    }

    /// Code page 437 from 0x80 to 0xFF.
    private static let cp437: [Unicode.Scalar] = Array(
        "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{00A0}".unicodeScalars
    )

    /// A symbolic link's target: its entry's data, stored or deflated. Nil when it can't be read,
    /// which counts as unsafe.
    private static func linkTarget(in data: Data, localHeader: UInt64, method: UInt16, compressedSize: UInt64, size: UInt64) -> String? {
        guard size <= 4096, compressedSize <= 64 * 1024, localHeader <= UInt64(data.count), UInt64(data.count) - localHeader >= 30 else { return nil }
        let local = Int(localHeader)
        guard data.le32(local) == 0x0403_4b50 else { return nil }
        let start = local + 30 + Int(data.le16(local + 26)) + Int(data.le16(local + 28))
        guard start + Int(compressedSize) <= data.count else { return nil }
        let bytes = data[(data.startIndex + start)..<(data.startIndex + start + Int(compressedSize))]
        switch method {
        case 0:
            guard compressedSize == size else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        case 8:
            // Allocate size + 1 so a DEFLATE stream longer than the declared size is caught immediately.
            var output = [UInt8](repeating: 0, count: Int(size) + 1)
            let source = [UInt8](bytes)
            // COMPRESSION_ZLIB is raw DEFLATE, what zip's method 8 stores.
            let written = compression_decode_buffer(&output, output.count, source, source.count, nil, COMPRESSION_ZLIB)
            guard written == Int(size) else { return nil }
            return String(decoding: output.prefix(written), as: UTF8.self)
        default:
            return nil
        }
    }
}

extension Data {
    func le16(_ i: Int) -> UInt16 { UInt16(self[startIndex + i]) | UInt16(self[startIndex + i + 1]) << 8 }
    func le32(_ i: Int) -> UInt32 { UInt32(le16(i)) | UInt32(le16(i + 2)) << 16 }
    func le64(_ i: Int) -> UInt64 { UInt64(le32(i)) | UInt64(le32(i + 4)) << 32 }
}
