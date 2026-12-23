import Compression
import Foundation
import Testing
@testable import ArchiveKit

/// Zips made to crash a reader: ZIP64 numbers near 2^64 that wrap around when added, sizes that overflow
/// when summed. Each must throw `.damaged`, never stop the app.
@Suite struct ZipHostileTests {
    func expectDamaged(_ maker: ZipMaker, zip64: Bool = true, recordOffset: UInt64? = nil, directoryOffset: UInt64? = nil,
                       directorySize: UInt64? = nil) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appending(path: "hostile.zip")
        try maker.write(to: zip, zip64: zip64, recordOffset: recordOffset, directoryOffset: directoryOffset, directorySize: directorySize)
        #expect(throws: ArchiveError.self) { try Zip.entries(zip) }
        do { _ = try Zip.entries(zip) } catch {
            guard case .damaged = error else { Issue.record("\(error)"); return }
        }
        #expect(throws: ArchiveError.self) { try Zip.unpackSync(zip, into: root.appending(path: "out")) }
        #expect(contents(root) == ["hostile.zip"])
    }

    @Test func aZip64RecordOffsetNear2To64IsDamaged() throws {
        var maker = ZipMaker()
        maker.file("a.txt", "hello")
        try expectDamaged(maker, recordOffset: .max)
        try expectDamaged(maker, recordOffset: .max - 40)
    }

    @Test func aZip64DirectoryThatWrapsAroundIsDamaged() throws {
        var maker = ZipMaker()
        maker.file("a.txt", "hello")
        try expectDamaged(maker, directoryOffset: .max - 4, directorySize: 100)
        try expectDamaged(maker, directoryOffset: 0, directorySize: .max)
    }

    @Test func aLinkWhoseLocalHeaderIsNear2To64IsDamaged() throws {
        var maker = ZipMaker()
        maker.items.append(.init(name: "up", data: Data("a".utf8), mode: 0o120777, zip64Offset: .max - 10))
        try expectDamaged(maker)
    }

    @Test func aFileWhoseLocalHeaderIsPastTheEndIsDamaged() throws {
        var maker = ZipMaker()
        maker.items.append(.init(name: "a.txt", data: Data("a".utf8), zip64Offset: .max - 10))
        try expectDamaged(maker)
        var far = ZipMaker()
        far.items.append(.init(name: "a.txt", data: Data("a".utf8), zip64Offset: 1 << 40))
        try expectDamaged(far)
    }

    @Test func sizesThatOverflowWhenSummedAreDamaged() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.items.append(.init(name: "a", data: Data("a".utf8), zip64Size: .max / 2 + 1))
        maker.items.append(.init(name: "b", data: Data("b".utf8), zip64Size: .max / 2 + 1))
        let zip = root.appending(path: "huge.zip")
        try maker.write(to: zip)
        #expect(try Zip.entries(zip).count == 2)
        #expect(throws: ArchiveError.damaged("sizes past 2^64")) { try Zip.uncompressedSize(zip) }
        #expect(throws: ArchiveError.damaged("sizes past 2^64")) {
            try Zip.unpackSync(zip, into: root.appending(path: "out"), maxBytes: 1 << 30)
        }
        #expect(contents(root) == ["huge.zip"])
    }

    // MARK: Local headers that disagree with the central directory

    /// Unpacks `maker`'s zip and expects `error`, with nothing written beside the target.
    func expectRefused(_ maker: ZipMaker, _ error: ArchiveError) async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appending(path: "two-faced.zip")
        try maker.write(to: zip)
        let work = root.appending(path: "work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        await #expect(throws: error) { try await Zip.unpack(zip, into: work.appending(path: "out/in")) }
        #expect(contents(work).isEmpty)
        #expect(contents(root).sorted() == ["two-faced.zip", "work"])
    }

    @Test func aLocalNameThatDiffersFromTheDirectorysIsRefused() async throws {
        var maker = ZipMaker()
        maker.file("readme.txt", "fine")
        maker.items.append(ZipMaker.Item(name: "safe.txt", data: Data("evil".utf8), localName: Data("../../evil.txt".utf8)))
        try await expectRefused(maker, .unsafeEntry("safe.txt"))
    }

    @Test func anEntryTheDirectoryDoesntListIsRefused() async throws {
        var maker = ZipMaker()
        maker.file("readme.txt", "fine")
        maker.items.append(ZipMaker.Item(name: "../../evil.txt", data: Data("evil".utf8), listed: false))
        maker.file("other.txt", "fine")
        try await expectRefused(maker, .damaged("an entry the directory doesn't list"))
    }

    @Test func entriesThatOverlapAreRefused() async throws {
        var maker = ZipMaker()
        maker.file("a.txt", "fine")
        maker.file("b.txt", "fine")
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appending(path: "overlap.zip")
        try maker.write(to: zip)
        // Point the second record's local header at the first: two names, one set of bytes.
        var bytes = try Data(contentsOf: zip)
        let central = try #require(bytes.lastRange(of: Data([0x50, 0x4B, 0x01, 0x02])))
        bytes.replaceSubrange((central.lowerBound + 42)..<(central.lowerBound + 46), with: Data(count: 4))
        try bytes.write(to: zip)
        await #expect(throws: ArchiveError.damaged("entries overlap")) { try await Zip.unpack(zip, into: root.appending(path: "out")) }
        #expect(contents(root) == ["overlap.zip"])
    }

    /// An Info-ZIP Unicode Path that names a safe file, on raw bytes that climb out: the raw name counts too.
    @Test func aSafeUnicodePathOverAnUnsafeRawNameIsRefused() async throws {
        let raw = Data("../../evil.txt".utf8)
        var field = Data([1])
        field.le32(ZipMaker.crc32(raw))
        field.append(Data("good.txt".utf8))
        var extra = Data()
        extra.le16(UInt16(0x7075)); extra.le16(UInt16(field.count)); extra.append(field)
        var maker = ZipMaker()
        maker.items.append(ZipMaker.Item(name: "../../evil.txt", data: Data("evil".utf8), utf8Flag: false, extra: extra))
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appending(path: "u.zip")
        try maker.write(to: zip)
        #expect(try Zip.names(zip) == ["good.txt"])
        try await expectRefused(maker, .unsafeEntry("good.txt"))
    }

    @Test func anEntryThroughASymlinkUnderDifferentCaseIsRefused() async throws {
        var maker = ZipMaker()
        maker.items.append(.init(name: "dir", data: Data("sub".utf8), mode: 0o120777))
        maker.file("DIR/payload.txt", "evil")
        try await expectRefused(maker, .unsafeEntry("DIR/payload.txt"))
    }

    @Test func aCraftedEntryCountLargerThanDirectoryIsDamaged() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("a.txt", "hello")
        let zip = root.appending(path: "many.zip")
        try maker.write(to: zip)
        var bytes = try Data(contentsOf: zip)
        // EOCD is the last 22 bytes; total entries is at offset +10 (2 bytes).
        let eocd = bytes.count - 22
        bytes[eocd + 10] = 0xFF
        bytes[eocd + 11] = 0xFF
        try bytes.write(to: zip)
        #expect(throws: ArchiveError.damaged("more entries than directory")) { try Zip.entries(zip) }
    }

    @Test func truncatedZip64ExtraFieldDoesNotReadNextFieldAndUnresolvedSentinelIsDamaged() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        // Build a central directory entry whose size and compressedSize are 0xFFFF_FFFF,
        // with a ZIP64 extra field (0x0001) of length 8 (only size, missing compressedSize),
        // followed by an Info-ZIP Unicode Path extra field (0x7075).
        let raw = Data("a.txt".utf8)
        var zip64 = Data()
        zip64.le16(UInt16(0x0001)); zip64.le16(UInt16(8)); zip64.le64(UInt64(5))
        var upath = Data([1])
        upath.le32(ZipMaker.crc32(raw))
        upath.append(Data("a.txt".utf8))
        var extra = zip64
        extra.le16(UInt16(0x7075)); extra.le16(UInt16(upath.count)); extra.append(upath)

        var body = Data()
        body.le32(UInt32(0x0403_4b50)); body.le16(UInt16(20)); body.le16(UInt16(0x0800)); body.le16(UInt16(0)); body.le16(UInt16(0)); body.le16(UInt16(0x21))
        body.le32(ZipMaker.crc32(Data("hello".utf8))); body.le32(UInt32(5)); body.le32(UInt32(5))
        body.le16(UInt16(raw.count)); body.le16(UInt16(0)); body.append(raw); body.append(Data("hello".utf8))

        var central = Data()
        central.le32(UInt32(0x0201_4b50)); central.le16(UInt16(0x0314)); central.le16(UInt16(20)); central.le16(UInt16(0x0800)); central.le16(UInt16(0))
        central.le16(UInt16(0)); central.le16(UInt16(0x21)); central.le32(ZipMaker.crc32(Data("hello".utf8)))
        central.le32(UInt32(0xFFFF_FFFF)); central.le32(UInt32(0xFFFF_FFFF))
        central.le16(UInt16(raw.count)); central.le16(UInt16(extra.count)); central.le16(UInt16(0)); central.le16(UInt16(0)); central.le16(UInt16(0))
        central.le32(UInt32(0o100644 << 16)); central.le32(UInt32(0)); central.append(raw); central.append(extra)

        var end = Data()
        end.le32(UInt32(0x0605_4b50)); end.le16(UInt16(0)); end.le16(UInt16(0)); end.le16(UInt16(1)); end.le16(UInt16(1))
        end.le32(UInt32(central.count)); end.le32(UInt32(body.count)); end.le16(UInt16(0))

        let zip = root.appending(path: "trunc-z64.zip")
        try (body + central + end).write(to: zip)
        #expect(throws: ArchiveError.damaged("incomplete ZIP64 record")) { try Zip.entries(zip) }

        // Unresolved 0xFFFF_FFFF sentinel with no ZIP64 extra field at all.
        var noExtraCentral = Data()
        noExtraCentral.le32(UInt32(0x0201_4b50)); noExtraCentral.le16(UInt16(0x0314)); noExtraCentral.le16(UInt16(20)); noExtraCentral.le16(UInt16(0x0800)); noExtraCentral.le16(UInt16(0))
        noExtraCentral.le16(UInt16(0)); noExtraCentral.le16(UInt16(0x21)); noExtraCentral.le32(ZipMaker.crc32(Data("hello".utf8)))
        noExtraCentral.le32(UInt32(0xFFFF_FFFF)); noExtraCentral.le32(UInt32(5))
        noExtraCentral.le16(UInt16(raw.count)); noExtraCentral.le16(UInt16(0)); noExtraCentral.le16(UInt16(0)); noExtraCentral.le16(UInt16(0)); noExtraCentral.le16(UInt16(0))
        noExtraCentral.le32(UInt32(0o100644 << 16)); noExtraCentral.le32(UInt32(0)); noExtraCentral.append(raw)
        var noExtraEnd = Data()
        noExtraEnd.le32(UInt32(0x0605_4b50)); noExtraEnd.le16(UInt16(0)); noExtraEnd.le16(UInt16(0)); noExtraEnd.le16(UInt16(1)); noExtraEnd.le16(UInt16(1))
        noExtraEnd.le32(UInt32(noExtraCentral.count)); noExtraEnd.le32(UInt32(body.count)); noExtraEnd.le16(UInt16(0))
        let missingZ64 = root.appending(path: "missing-z64.zip")
        try (body + noExtraCentral + noExtraEnd).write(to: missingZ64)
        #expect(throws: ArchiveError.damaged("incomplete ZIP64 record")) { try Zip.entries(missingZ64) }
    }

    @Test func eocdCommentContainingSignatureStillReadsCleanly() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("hello.txt", "world")
        let zip = root.appending(path: "comment.zip")
        try maker.write(to: zip)
        // Append a zip comment containing PK\5\6 (0x0605_4b50) and set the EOCD comment length.
        var bytes = try Data(contentsOf: zip)
        var comment = Data("before ".utf8)
        comment.le32(UInt32(0x0605_4b50))
        comment.append(Data(" after".utf8))
        let eocd = bytes.count - 22
        bytes[eocd + 20] = UInt8(comment.count & 0xFF)
        bytes[eocd + 21] = UInt8((comment.count >> 8) & 0xFF)
        bytes.append(comment)
        try bytes.write(to: zip)

        #expect(try Zip.names(zip) == ["hello.txt"])
        #expect(try Zip.readSync("hello.txt", from: zip, limit: 10) == Data("world".utf8))
        let out = try await Zip.unpack(zip, into: root.appending(path: "out"))
        #expect(readText(out.appending(path: "hello.txt")) == "world")
    }

    @Test func symlinkWithLyingDeflateOrStoredSizeOrTrailingSlashIsRefused() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Deflate symlink claiming size=3 ("sub") whose DEFLATE stream actually decodes to "/etc".
        let realTarget = Array("/etc".utf8)
        var compressed = [UInt8](repeating: 0, count: 128)
        let compressedCount = compression_encode_buffer(&compressed, compressed.count, realTarget, realTarget.count, nil, COMPRESSION_ZLIB)
        #expect(compressedCount > 0)
        let payload = Data(compressed.prefix(compressedCount))
        let name = Data("link".utf8)

        var body = Data()
        body.le32(UInt32(0x0403_4b50)); body.le16(UInt16(20)); body.le16(UInt16(0x0800)); body.le16(UInt16(8)); body.le16(UInt16(0)); body.le16(UInt16(0x21))
        body.le32(ZipMaker.crc32(Data(realTarget))); body.le32(UInt32(payload.count)); body.le32(UInt32(3))
        body.le16(UInt16(name.count)); body.le16(UInt16(0)); body.append(name); body.append(payload)

        var central = Data()
        central.le32(UInt32(0x0201_4b50)); central.le16(UInt16(0x0314)); central.le16(UInt16(20)); central.le16(UInt16(0x0800)); central.le16(UInt16(8))
        central.le16(UInt16(0)); central.le16(UInt16(0x21)); central.le32(ZipMaker.crc32(Data(realTarget)))
        central.le32(UInt32(payload.count)); central.le32(UInt32(3))
        central.le16(UInt16(name.count)); central.le16(UInt16(0)); central.le16(UInt16(0)); central.le16(UInt16(0)); central.le16(UInt16(0))
        central.le32(UInt32(0o120777 << 16)); central.le32(UInt32(0)); central.append(name)

        var end = Data()
        end.le32(UInt32(0x0605_4b50)); end.le16(UInt16(0)); end.le16(UInt16(0)); end.le16(UInt16(1)); end.le16(UInt16(1))
        end.le32(UInt32(central.count)); end.le32(UInt32(body.count)); end.le16(UInt16(0))

        let deflateLie = root.appending(path: "deflate-lie.zip")
        try (body + central + end).write(to: deflateLie)
        let deflatedEntries = try Zip.entries(deflateLie)
        #expect(deflatedEntries[0].isSymlink)
        #expect(deflatedEntries[0].linkTarget == nil)
        #expect(Zip.unsafeEntry(deflatedEntries) == "link")
        await #expect(throws: ArchiveError.unsafeEntry("link")) {
            try await Zip.unpack(deflateLie, into: root.appending(path: "out1"))
        }

        // 2. Stored symlink with compressedSize != size.
        var storedMaker = ZipMaker()
        storedMaker.link("slink", to: "safe")
        let storedZip = root.appending(path: "stored-mismatch.zip")
        try storedMaker.write(to: storedZip)
        var bytes = try Data(contentsOf: storedZip)
        let cdir = try #require(bytes.lastRange(of: Data([0x50, 0x4B, 0x01, 0x02])))
        // Set uncompressed size (offset +24) to 2 while compressed size (+20) is 4.
        bytes[cdir.lowerBound + 24] = 2
        try bytes.write(to: storedZip)
        let storedEntries = try Zip.entries(storedZip)
        #expect(storedEntries[0].linkTarget == nil)
        #expect(Zip.unsafeEntry(storedEntries) == "slink")

        // 3. Symlink named "docs/" (trailing slash) must have isSymlink == true and isDirectory == false.
        var slashMaker = ZipMaker()
        slashMaker.link("docs/", to: "/etc")
        let slashZip = root.appending(path: "slash-link.zip")
        try slashMaker.write(to: slashZip)
        let slashEntries = try Zip.entries(slashZip)
        #expect(slashEntries[0].isSymlink)
        #expect(!slashEntries[0].isDirectory)
        #expect(Zip.unsafeEntry(slashEntries) == "docs/")
    }
}
