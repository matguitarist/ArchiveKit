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
}
