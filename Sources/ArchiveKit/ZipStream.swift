import Compression
import CryptoKit
import Foundation
import ProcessKit
import zlib

extension Zip {
    /// An entry's bytes in chunks of at most 1 MB, checked against its size and CRC at the end. Stored and
    /// deflated entries (nearly all) are read straight from the zip; other methods go through unzip.
    static func stream(_ entry: Entry, in zip: URL, stop: Work.Stop, _ chunk: (Data) throws -> Void) throws {
        guard entry.flags & 1 == 0, entry.method == 0 || entry.method == 8 else {
            try streamWithUnzip(entry, in: zip, stop: stop, chunk)
            return
        }
        let handle = try FileHandle(forReadingFrom: zip)
        defer { try? handle.close() }
        try handle.seek(toOffset: entry.offset)
        guard let header = try handle.read(upToCount: 30), header.count == 30, header.le32(0) == 0x0403_4b50 else {
            throw ArchiveError.damaged("no local header for \(entry.name)")
        }
        let (start, wrapped) = entry.offset.addingReportingOverflow(30 + UInt64(header.le16(26)) + UInt64(header.le16(28)))
        guard !wrapped, start <= UInt64(Int64.max) else { throw ArchiveError.damaged("no local header for \(entry.name)") }
        var crc = CRC32()
        var produced: UInt64 = 0
        func emit(_ raw: UnsafeRawBufferPointer) throws {
            produced += UInt64(raw.count)
            guard produced <= entry.size else { throw ArchiveError.damaged("\(entry.name) is longer than its size") }
            crc.update(raw)
            if let base = raw.baseAddress { try chunk(Data(bytes: base, count: raw.count)) }
        }
        if entry.method == 0 {
            try handle.seek(toOffset: start)
            var remaining = entry.compressedSize
            while remaining > 0 {
                try Work.check(stop)
                guard let data = try handle.read(upToCount: Int(min(remaining, 1 << 20))), !data.isEmpty else {
                    throw ArchiveError.damaged("\(entry.name) is cut short")
                }
                remaining -= UInt64(data.count)
                produced += UInt64(data.count)
                guard produced <= entry.size else { throw ArchiveError.damaged("\(entry.name) is longer than its size") }
                crc.update(data)
                try chunk(data)
            }
        } else {
            try inflate(handle, start: off_t(start), compressedSize: entry.compressedSize, name: entry.name, stop: stop, emit)
        }
        guard produced == entry.size, crc.value == entry.crc32 else { throw ArchiveError.damaged("\(entry.name) fails its CRC check") }
    }

    /// Streams or validates an entry directly from already-mapped `data` (avoiding per-entry open/close).
    /// When `chunk` is nil, validates size and CRC without allocating per-chunk `Data`.
    static func stream(_ entry: Entry, in data: Data, zip: URL, stop: Work.Stop, _ chunk: ((Data) throws -> Void)? = nil) throws {
        guard entry.flags & 1 == 0, entry.method == 0 || entry.method == 8 else {
            try streamWithUnzip(entry, in: zip, stop: stop) { if let chunk { try chunk($0) } }
            return
        }
        guard entry.offset <= UInt64(data.count), UInt64(data.count) - entry.offset >= 30,
              data.le32(Int(entry.offset)) == 0x0403_4b50 else {
            throw ArchiveError.damaged("no local header for \(entry.name)")
        }
        let local = Int(entry.offset)
        let (start, wrapped) = entry.offset.addingReportingOverflow(30 + UInt64(data.le16(local + 26)) + UInt64(data.le16(local + 28)))
        guard !wrapped, start <= UInt64(data.count), UInt64(data.count) - start >= entry.compressedSize else {
            throw ArchiveError.damaged("\(entry.name) is cut short")
        }
        var crc = CRC32()
        var produced: UInt64 = 0
        func emit(_ raw: UnsafeRawBufferPointer) throws {
            produced += UInt64(raw.count)
            guard produced <= entry.size else { throw ArchiveError.damaged("\(entry.name) is longer than its size") }
            crc.update(raw)
            if let chunk, let base = raw.baseAddress {
                try chunk(Data(bytes: base, count: raw.count))
            }
        }
        let payloadStart = data.startIndex + Int(start)
        let payloadEnd = payloadStart + Int(entry.compressedSize)
        if entry.method == 0 {
            var cursor = payloadStart
            while cursor < payloadEnd {
                try Work.check(stop)
                let sliceEnd = min(cursor + (1 << 20), payloadEnd)
                try data[cursor..<sliceEnd].withUnsafeBytes { try emit($0) }
                cursor = sliceEnd
            }
        } else {
            try data[payloadStart..<payloadEnd].withUnsafeBytes { raw in
                try inflate(raw, name: entry.name, stop: stop, emit)
            }
        }
        guard produced == entry.size, crc.value == entry.crc32 else { throw ArchiveError.damaged("\(entry.name) fails its CRC check") }
    }

    /// Raw DEFLATE (zip's method 8), what COMPRESSION_ZLIB decodes, directly from mapped memory.
    private static func inflate(_ source: UnsafeRawBufferPointer, name: String, stop: Work.Stop,
                                _ emit: (UnsafeRawBufferPointer) throws -> Void) throws {
        let cut = ArchiveError.damaged("\(name) is cut short")
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw cut }
        defer { compression_stream_destroy(stream) }
        let size = 1 << 20
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { output.deallocate() }
        var dummy: UInt8 = 0
        let base = source.bindMemory(to: UInt8.self).baseAddress
        if let base {
            stream.pointee.src_ptr = base
            stream.pointee.src_size = source.count
            _ = try drainOutput(stream, output: output, capacity: size, finalize: true, name: name, stop: stop, emit)
        } else {
            try withUnsafePointer(to: &dummy) { ptr in
                stream.pointee.src_ptr = ptr
                stream.pointee.src_size = 0
                _ = try drainOutput(stream, output: output, capacity: size, finalize: true, name: name, stop: stop, emit)
            }
        }
    }

    /// Raw DEFLATE (zip's method 8), what COMPRESSION_ZLIB decodes, streamed from a file handle.
    private static func inflate(_ handle: FileHandle, start: off_t, compressedSize: UInt64, name: String, stop: Work.Stop,
                                _ emit: (UnsafeRawBufferPointer) throws -> Void) throws {
        let cut = ArchiveError.damaged("\(name) is cut short")
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw cut }
        defer { compression_stream_destroy(stream) }
        let size = 1 << 20
        let input = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { input.deallocate() }
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { output.deallocate() }
        let fd = handle.fileDescriptor
        var fileOffset = start
        var remaining = compressedSize
        while true {
            try Work.check(stop)
            var count = 0
            if remaining > 0 {
                let toRead = Int(min(remaining, UInt64(size)))
                var n: Int
                repeat {
                    n = Darwin.pread(fd, input, toRead, fileOffset)
                } while n < 0 && errno == EINTR
                guard n > 0 else { throw cut }
                fileOffset += off_t(n)
                remaining -= UInt64(n)
                count = n
            }
            stream.pointee.src_ptr = UnsafePointer(input)
            stream.pointee.src_size = count
            let ended = try drainOutput(stream, output: output, capacity: size, finalize: remaining == 0, name: name, stop: stop, emit)
            if ended { return }
        }
    }

    private static func drainOutput(
        _ stream: UnsafeMutablePointer<compression_stream>,
        output: UnsafeMutablePointer<UInt8>,
        capacity: Int,
        finalize: Bool,
        name: String,
        stop: Work.Stop,
        _ emit: (UnsafeRawBufferPointer) throws -> Void
    ) throws -> Bool {
        let cut = ArchiveError.damaged("\(name) is cut short")
        while true {
            try Work.check(stop)
            stream.pointee.dst_ptr = output
            stream.pointee.dst_size = capacity
            let status = compression_stream_process(stream, finalize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
            if status == COMPRESSION_STATUS_ERROR { throw ArchiveError.damaged("\(name) can't be inflated") }
            let made = capacity - stream.pointee.dst_size
            if made > 0 { try emit(UnsafeRawBufferPointer(start: output, count: made)) }
            if status == COMPRESSION_STATUS_END { return true }
            if stream.pointee.src_size == 0, made < capacity {
                if !finalize { return false }
                if made == 0 { throw cut }
            }
        }
    }

    /// Other methods (deflate64, bzip2, an encrypted entry): unzip writes it to a temporary file, read back in chunks.
    private static func streamWithUnzip(_ entry: Entry, in zip: URL, stop: Work.Stop, _ chunk: (Data) throws -> Void) throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "ArchiveKit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        // -P "" keeps unzip from opening /dev/tty to prompt for a password on an encrypted entry.
        // unzip writes what the data holds: stopped past the entry's declared size.
        do {
            try Tool.run("/usr/bin/unzip", ["-P", "", "-p", zip.path, unzipPattern(entry.name)], to: temporary, limit: entry.size, stop: stop)
        } catch ArchiveError.tooLarge {
            throw ArchiveError.damaged("\(entry.name) is longer than its size")
        }
        let written = (try? temporary.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard UInt64(written) == entry.size else { throw ArchiveError.damaged("\(entry.name) fails its CRC check") }
        try streamFile(temporary, stop: stop, chunk)
    }

    /// A file's bytes in chunks of at most 1 MB.
    static func streamFile(_ file: URL, stop: Work.Stop, _ chunk: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        while true {
            try Work.check(stop)
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return }
            try chunk(data)
        }
    }

    /// Writes a stream of chunks to a new file.
    static func write(to file: URL, _ produce: ((Data) throws -> Void) throws -> Void) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path]) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try produce { try handle.write(contentsOf: $0) }
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    /// Lowercase hex, as shasum and md5 print it.
    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        var out: [UInt8] = []
        for byte in bytes {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// The CRC-32 zip stores for every entry, by zlib (macOS's libz: several bytes at a time, not a table lookup per byte).
struct CRC32 {
    private var state: uLong = 0

    mutating func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    mutating func update(_ raw: UnsafeRawBufferPointer) {
        guard var base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
        var remaining = raw.count
        while remaining > 0 {
            let count = min(remaining, 1 << 30)
            state = crc32(state, base, uInt(count))
            base += count
            remaining -= count
        }
    }

    var value: UInt32 { UInt32(truncatingIfNeeded: state) }
}
